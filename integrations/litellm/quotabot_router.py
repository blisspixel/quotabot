"""Quota-aware routing for the LiteLLM proxy.

This plugin lets a LiteLLM proxy route each request to whichever AI subscription
still has budget, reading live headroom from a locally running quotabot. When
every metered subscription is low it can try a configured local-runtime
deployment. That request still depends on the backend being reachable and known
to execute locally; the plugin does not prove either property on its own.

It plugs into two LiteLLM extension points (see https://docs.litellm.ai):

  - ``async_pre_call_hook``: rewrites ``data["model"]`` to the best deployment
    before the call is made, based on quotabot headroom and per-agent rules.
  - ``async_log_success_event``: appends a routing/usage record so quotabot can
    later report how much work each provider actually served.

Design goals, in priority order:

  1. Avoid surprise paid API spend. Managed logical models fail closed when no
     allowed quota-plan or local route exists, while unmanaged model names still
     pass through unchanged.
  2. Reuse quotabot's decision logic. Availability and headroom come from
     quotabot's ``/suggest`` endpoint, so the binding-window rules live in one
     place (the Dart collector) rather than being reimplemented here. If
     quotabot is unavailable, a configured local candidate can be attempted as
     a fail-soft fallback, with reachability left to LiteLLM's backend call.
  3. Zero usage tokens to decide. quotabot may read local or provider metadata,
     but it makes no inference request and never receives the task content.

It is pure-stdlib apart from LiteLLM itself and PyYAML (already a LiteLLM
dependency), so it runs unchanged on Windows, macOS, and Linux.
"""

from __future__ import annotations

import asyncio
import csv
import datetime
import email.utils
import json
import logging
import math
import os
import re
import secrets
import stat
import subprocess
import time
from collections.abc import Mapping
from pathlib import Path
from typing import TYPE_CHECKING

from local_metadata import is_loopback_url as _is_loopback_url
from local_metadata import local_metadata_request as _local_metadata_request
from local_metadata import run_metadata_operation as _run_metadata_operation

if TYPE_CHECKING:

    class CustomLogger:
        """Minimal stand-in so strict type checking does not depend on optional LiteLLM."""
else:
    try:  # LiteLLM is present when this runs inside the proxy.
        from litellm.integrations.custom_logger import CustomLogger
    except Exception:  # noqa: BLE001 - allow importing/testing without litellm runtime

        class CustomLogger:
            """Minimal stand-in so the module imports without LiteLLM installed."""


_LOGGER = logging.getLogger(__name__)


def _expand(path: str) -> Path:
    return Path(os.path.expanduser(os.path.expandvars(path)))


def _default_metrics_dir() -> Path:
    return Path.home() / ".quotabot"


def _safe_metrics_path(raw: str | None) -> str | None:
    if not raw:
        return None
    try:
        base = _default_metrics_dir().resolve()
        path = _expand(raw)
        if not path.is_absolute():
            path = base / path
        path = path.resolve(strict=False)
        path.relative_to(base)
        return str(path)
    except (OSError, ValueError):
        return None


_WINDOWS_SID_PATTERN = re.compile(r"S-1-(?:\d+-)*\d+")


def _windows_system_executable(name: str) -> str:
    root = os.environ.get("SystemRoot") or os.environ.get("WINDIR") or r"C:\Windows"
    return str(Path(root) / "System32" / name)


def _windows_acl_principal() -> str | None:
    try:
        result = subprocess.run(
            [_windows_system_executable("whoami.exe"), "/user", "/fo", "csv"],
            check=False,
            capture_output=True,
            text=True,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    for row in csv.reader(result.stdout.splitlines()):
        if len(row) >= 2 and _WINDOWS_SID_PATTERN.fullmatch(row[1]):
            return f"*{row[1]}"
    return None


def _restrict_owner_only_file(path: Path) -> None:
    try:
        if os.name == "nt":
            principal = _windows_acl_principal()
            if not principal:
                return
            icacls = _windows_system_executable("icacls.exe")
            subprocess.run(
                [icacls, str(path), "/inheritance:r"],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
            subprocess.run(
                [icacls, str(path), "/grant:r", f"{principal}:F"],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
        else:
            path.chmod(0o600)
    except (OSError, subprocess.SubprocessError):
        return


def _restrict_owner_only_directory(path: Path) -> None:
    try:
        path.mkdir(parents=True, exist_ok=True)
        if os.name == "nt":
            principal = _windows_acl_principal()
            if not principal:
                return
            icacls = _windows_system_executable("icacls.exe")
            subprocess.run(
                [icacls, str(path), "/inheritance:r"],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
            subprocess.run(
                [icacls, str(path), "/grant:r", f"{principal}:(OI)(CI)F"],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
        else:
            path.chmod(0o700)
    except (OSError, subprocess.SubprocessError):
        return


_SPEND_METADATA_KEY = "quotabot_spend"
_PROVIDER_METADATA_KEY = "quotabot_provider"
_ACCOUNT_METADATA_KEY = "quotabot_account"
_DECISION_METADATA_KEY = "quotabot_decision_id"
_LEASE_METADATA_KEY = "quotabot_lease_id"
_ROUTE_METADATA_KEY = "quotabot_routed"
_ORIGINAL_MODEL_METADATA_KEY = "quotabot_original_model"
_RESERVED_METADATA_KEYS = {
    _SPEND_METADATA_KEY,
    _PROVIDER_METADATA_KEY,
    _ACCOUNT_METADATA_KEY,
    _DECISION_METADATA_KEY,
    _LEASE_METADATA_KEY,
    _ROUTE_METADATA_KEY,
    _ORIGINAL_MODEL_METADATA_KEY,
}
_SUGGEST_SCHEMA = "quotabot.suggest.v1"
_MAX_SUGGEST_RESPONSE_BYTES = 4 * 1024 * 1024
_MAX_LEASE_RESPONSE_BYTES = 256 * 1024
_UNAVAILABLE_RETRY_SECONDS = 5.0
_LEASE_ID_PATTERN = re.compile(r"^[A-Za-z0-9_-]{8,96}$")


def _default_http_token_path() -> Path:
    configured = os.environ.get("QUOTABOT_HTTP_TOKEN_FILE")
    if configured:
        return _expand(configured)
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        return Path(local_app_data) / "quotabot" / "http" / "mutation_token"
    config_home = os.environ.get("XDG_CONFIG_HOME")
    base = Path(config_home) if config_home else Path.home() / ".config"
    return base / "quotabot" / "http" / "mutation_token"


def _load_local_http_token() -> str | None:
    supplied = _optional_text(os.environ.get("QUOTABOT_HTTP_TOKEN"))
    if supplied:
        return supplied if re.fullmatch(r"[A-Za-z0-9_-]{32,128}", supplied) else None
    fd: int | None = None
    try:
        path = _default_http_token_path()
        if path.is_symlink():
            return None
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(path, flags)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > 4096:
            return None
        raw = os.read(fd, 4097)
        if len(raw) > 4096:
            return None
        token = raw.decode("utf-8").strip()
        if not re.fullmatch(r"[A-Za-z0-9_-]{32,128}", token):
            return None
        return token
    except (OSError, UnicodeError):
        return None
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass


class _Availability(list[dict[str, object]]):
    """Ranked candidates plus the receipt id from the same atomic response."""

    def __init__(
        self,
        entries: list[dict[str, object]],
        decision_id: str | None,
    ) -> None:
        super().__init__(entries)
        self.decision_id = decision_id


class _MutationResult:
    """Internal mutation evidence and its credential for owned-lease cleanup."""

    __slots__ = ("response", "token")

    def __init__(self, response: dict[str, object] | None, token: str) -> None:
        self.response = response
        self.token = token


class _LeaseChoice:
    """One atomically reserved remote candidate."""

    __slots__ = ("candidate", "decision_id", "info", "lease_id")

    def __init__(
        self,
        candidate: Candidate,
        info: dict[str, object],
        lease_id: str,
        decision_id: str | None,
    ) -> None:
        self.candidate = candidate
        self.info = info
        self.lease_id = lease_id
        self.decision_id = decision_id


class UnsafeRouteError(RuntimeError):
    """Raised when a managed logical model has no no-surprise-billing route."""


class Candidate:
    """One deployment a logical model may route to.

    ``deployment`` is a ``model_name`` defined in the LiteLLM proxy config.
    ``provider`` is the quotabot provider id whose headroom gates this candidate
    (codex, claude, grok, antigravity, ...). ``account`` optionally narrows that
    gate to one quotabot account for multi-account setups. ``local`` marks an
    configured local-runtime candidate that is not quota-gated. The router does
    not preflight its backend, so reachability is determined by the LiteLLM call.
    ``spend`` is a safety label: ``quota_plan`` means an included quota plan;
    ``overages_disabled`` is the separate proof bit that lets that plan route.
    ``paid_api`` means request-metered API spend that must be explicitly enabled.
    """

    __slots__ = (
        "account",
        "deployment",
        "local",
        "overages_disabled",
        "provider",
        "spend",
    )

    def __init__(
        self,
        deployment: str,
        provider: str | None = None,
        account: str | None = None,
        local: bool = False,
        spend: str | None = None,
        overages_disabled: bool = False,
    ) -> None:
        self.deployment = deployment
        self.provider = _optional_text(provider)
        self.account = _optional_text(account)
        if account is not None and self.account is None:
            raise ValueError("candidate account must be a nonempty account label")
        normalized_spend = "local" if local else _normalize_spend(spend)
        self.local = local or normalized_spend == "local"
        self.spend = "local" if self.local else normalized_spend
        self.overages_disabled = overages_disabled is True if not self.local else True


def _optional_text(value: object) -> str | None:
    if isinstance(value, str) and value.strip():
        return value.strip()
    return None


def _normalize_spend(value: str | None) -> str:
    normalized = (value or "paid_api").strip().lower().replace("-", "_")
    if normalized in {"quota", "quota_plan", "subscription", "subscription_quota"}:
        return "quota_plan"
    if normalized in {"local", "free"}:
        return "local"
    return "paid_api"


def _bounded_int(
    value: object,
    *,
    default: int,
    minimum: int,
    maximum: int,
    name: str,
) -> int:
    if value is None:
        return default
    try:
        if not isinstance(value, bool) and isinstance(value, (int, float, str)):
            parsed = int(value)
        else:
            raise TypeError("unsupported integer value")
    except (TypeError, ValueError) as exc:
        raise ValueError(
            f"{name} must be an integer from {minimum} through {maximum}"
        ) from exc
    if parsed < minimum or parsed > maximum:
        raise ValueError(f"{name} must be {minimum} through {maximum}")
    return parsed


def _bounded_float(
    value: object,
    *,
    default: float,
    minimum: float,
    maximum: float,
    name: str,
) -> float:
    if value is None:
        return default
    try:
        if not isinstance(value, bool) and isinstance(value, (int, float, str)):
            parsed = float(value)
        else:
            raise TypeError("unsupported float value")
    except (TypeError, ValueError) as exc:
        raise ValueError(
            f"{name} must be a number from {minimum} through {maximum}"
        ) from exc
    if not math.isfinite(parsed) or parsed < minimum or parsed > maximum:
        raise ValueError(f"{name} must be {minimum} through {maximum}")
    return parsed


def _bool_value(value: object, default: bool) -> bool:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        normalized = value.strip().lower()
        if normalized in {"1", "true", "yes", "on"}:
            return True
        if normalized in {"0", "false", "no", "off"}:
            return False
    return default


def _overages_disabled_value(value: object, overages: object = None) -> bool:
    if value is not None:
        return _bool_value(value, False)
    if isinstance(overages, bool):
        return not overages
    if isinstance(overages, str):
        normalized = overages.strip().lower().replace("-", "_")
        return normalized in {"0", "false", "no", "off", "disabled", "none"}
    return False


class AgentRule:
    """How to route a named agent. ``pin`` forces a concrete deployment and
    skips headroom routing after spend-policy checks; ``model`` redirects the
    agent to a logical model that is then routed normally."""

    __slots__ = ("model", "pin", "pin_overages_disabled", "pin_spend")

    def __init__(
        self,
        pin: str | None = None,
        model: str | None = None,
        pin_spend: str | None = None,
        pin_overages_disabled: bool = False,
    ) -> None:
        self.pin = pin
        self.model = model
        self.pin_spend = _normalize_spend(pin_spend) if pin else None
        self.pin_overages_disabled = pin_overages_disabled is True if pin else False


class Policy:
    default_quotabot_url = "http://127.0.0.1:8721"
    default_snapshot_ttl_seconds = 45.0
    default_comfort_threshold = 15.0
    default_allow_paid_api = False
    default_block_unsafe_passthrough = True
    default_lease_seconds = 120
    default_lease_weight_percent = 15.0

    def __init__(
        self,
        quotabot_url: str = default_quotabot_url,
        snapshot_ttl_seconds: float = default_snapshot_ttl_seconds,
        comfort_threshold: float = default_comfort_threshold,
        allow_paid_api: bool = default_allow_paid_api,
        block_unsafe_passthrough: bool = default_block_unsafe_passthrough,
        lease_seconds: int = default_lease_seconds,
        lease_weight_percent: float = default_lease_weight_percent,
        metrics_path: str | None = None,
        models: dict[str, list[Candidate]] | None = None,
        agents: dict[str, AgentRule] | None = None,
    ) -> None:
        self.quotabot_url = quotabot_url
        self.snapshot_ttl_seconds = snapshot_ttl_seconds
        self.comfort_threshold = comfort_threshold
        self.allow_paid_api = _bool_value(allow_paid_api, self.default_allow_paid_api)
        self.block_unsafe_passthrough = _bool_value(
            block_unsafe_passthrough,
            self.default_block_unsafe_passthrough,
        )
        self.lease_seconds = _bounded_int(
            lease_seconds,
            default=self.default_lease_seconds,
            minimum=15,
            maximum=3600,
            name="lease_seconds",
        )
        self.lease_weight_percent = _bounded_float(
            lease_weight_percent,
            default=self.default_lease_weight_percent,
            minimum=1.0,
            maximum=50.0,
            name="lease_weight_percent",
        )
        self.metrics_path = _safe_metrics_path(metrics_path)
        self.models = models or {}
        self.agents = agents or {}

        if not _is_loopback_url(self.quotabot_url):
            self.quotabot_url = self.default_quotabot_url
        self.snapshot_ttl_seconds = max(
            1.0, min(float(self.snapshot_ttl_seconds), 3600.0)
        )
        self.comfort_threshold = max(0.0, min(float(self.comfort_threshold), 100.0))

    @classmethod
    def load(cls, path: Path) -> Policy:
        import yaml  # Local import: only needed when a policy file is used.

        raw = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        models: dict[str, list[Candidate]] = {}
        for name, spec in (raw.get("models") or {}).items():
            cands = []
            for c in spec.get("candidates", []):
                cands.append(
                    Candidate(
                        deployment=c["deployment"],
                        provider=c.get("provider"),
                        account=c.get("account"),
                        local=_bool_value(c.get("local"), False),
                        spend=c.get("spend"),
                        overages_disabled=_overages_disabled_value(
                            c.get("overages_disabled"),
                            c.get("overages"),
                        ),
                    )
                )
            models[name] = cands
        agents = {
            name: AgentRule(
                pin=rule.get("pin"),
                model=rule.get("model"),
                pin_spend=rule.get("pin_spend"),
                pin_overages_disabled=_overages_disabled_value(
                    rule.get("pin_overages_disabled"),
                    rule.get("pin_overages"),
                ),
            )
            for name, rule in (raw.get("agents") or {}).items()
        }
        return cls(
            quotabot_url=raw.get("quotabot_url", cls.default_quotabot_url),
            snapshot_ttl_seconds=float(
                raw.get("snapshot_ttl_seconds", cls.default_snapshot_ttl_seconds)
            ),
            comfort_threshold=float(
                raw.get("comfort_threshold", cls.default_comfort_threshold)
            ),
            allow_paid_api=_bool_value(
                raw.get("allow_paid_api"),
                cls.default_allow_paid_api,
            ),
            block_unsafe_passthrough=_bool_value(
                raw.get("block_unsafe_passthrough"),
                cls.default_block_unsafe_passthrough,
            ),
            lease_seconds=int(raw.get("lease_seconds", cls.default_lease_seconds)),
            lease_weight_percent=float(
                raw.get(
                    "lease_weight_percent",
                    cls.default_lease_weight_percent,
                )
            ),
            metrics_path=raw.get("metrics_path"),
            models=models,
            agents=agents,
        )


class QuotabotRouter(CustomLogger):
    """LiteLLM logger/hook that routes by live quota headroom.

    Register it in the proxy config (config.yaml)::

        litellm_settings:
          callbacks: quotabot_router.proxy_handler_instance

    The policy file location defaults to ``quotabot-routing.yaml`` next to this
    module and can be overridden with the ``QUOTABOT_ROUTING`` env var.
    """

    def __init__(self, policy_path: str | None = None) -> None:
        configured_path = policy_path or os.environ.get("QUOTABOT_ROUTING")
        path = _expand(
            configured_path or str(Path(__file__).with_name("quotabot-routing.yaml"))
        )
        self._policy_load_failed = False
        try:
            if path.exists():
                self.policy = Policy.load(path)
            elif configured_path:
                # An explicitly configured path is part of the billing policy.
                # Treat a missing file like a parse failure rather than silently
                # turning every intended managed model into passthrough.
                self.policy = Policy()
                self._policy_load_failed = True
            else:
                self.policy = Policy()
        except Exception:  # noqa: BLE001 - fail closed into rejecting managed routes
            # Keep the proxy importable, but reject requests because an empty
            # policy would make intended managed names look unmanaged.
            self.policy = Policy()
            self._policy_load_failed = True
        # Cached ranked candidate dicts from /suggest.
        self._cache = _Availability([], None)
        # None until the first fetch. Freshness is tracked here, not by the
        # list's truthiness: a legitimately empty ranked list (e.g. only local
        # runtimes connected) must still be cached for the TTL, or every request
        # would trigger a fresh synchronous loopback fetch.
        self._cache_at: float | None = None
        # Briefly cache an unavailable or invalid response as well. Without a
        # negative cache, every managed request can block on the same two-second
        # loopback timeout during an outage, defeating the local fail-soft path.
        self._unavailable_at: float | None = None
        self._lock = asyncio.Lock()

    # -- routing ------------------------------------------------------------

    async def async_pre_call_hook(
        self,
        user_api_key_dict: object,
        cache: object,
        data: dict[str, object],
        call_type: str,
    ) -> dict[str, object] | None:
        # Request metadata is client-controlled in many LiteLLM deployments.
        # Remove our reserved analytics keys before routing so a passthrough
        # request cannot claim that paid API traffic was local or quota-backed.
        self._clear_route_metadata(data)
        raw_requested = data.get("model")
        requested = raw_requested if isinstance(raw_requested, str) else None
        managed = self._request_is_managed(requested, data, user_api_key_dict)
        if managed:
            # Reject unusable client metadata before any provider reservation
            # is written, so a malformed request cannot fill the lease ledger.
            metadata = data.get("metadata")
            if metadata is not None and not isinstance(metadata, dict):
                raise UnsafeRouteError("metadata must be an object for a managed route")
        try:
            chosen = await self._route(requested, data, user_api_key_dict)
            if chosen and chosen != requested:
                self._managed_metadata(data)[_ORIGINAL_MODEL_METADATA_KEY] = requested
                data["model"] = chosen
        except UnsafeRouteError:
            raise
        except Exception as error:
            if managed:
                raise UnsafeRouteError(
                    f'quotabot could not safely route managed model "{requested}"'
                ) from error
            # Unmanaged names retain the fail-soft passthrough contract.
            return data
        return data

    async def _route(
        self,
        requested: str | None,
        data: dict[str, object],
        key: object,
    ) -> str | None:
        if self._policy_load_failed:
            raise UnsafeRouteError("quotabot routing policy could not be loaded safely")

        agent = self._agent_id(data, key)
        rule = self.policy.agents.get(agent) if agent else None

        # An agent pinned to a concrete deployment skips headroom routing, but
        # still must satisfy the spend policy.
        if rule and rule.pin:
            if self._spend_allowed(rule.pin_spend, rule.pin_overages_disabled):
                self._mark_route(data, spend=rule.pin_spend)
                return rule.pin
            return self._unsafe_passthrough(requested)

        # An agent may redirect to a different logical model, then route it.
        logical = (rule.model if rule and rule.model else requested) or ""
        candidates = self.policy.models.get(logical)
        if candidates is None:
            if (rule and rule.model) or logical in self.policy.models:
                return self._unsafe_passthrough(requested)
            return requested  # not a managed model; pass through unchanged
        if not candidates:
            # Declared in the policy but with no candidate route. This is a
            # managed model, so it must fail closed rather than fall through to
            # the caller's original model and risk paid spend.
            return self._unsafe_passthrough(requested)

        allowed = [c for c in candidates if self._candidate_allowed(c)]
        if not allowed:
            return self._unsafe_passthrough(requested)

        avail = await self._availability()
        if avail is None:
            for c in allowed:
                if c.local:
                    self._mark_route(data, candidate=c)
                    return c.deployment
            return self._unsafe_passthrough(requested)

        ranked = _ranked_infos(avail)
        decision_id = _availability_decision_id(avail)
        local = next((c for c in allowed if c.local), None)
        if allowed[0].local:
            self._mark_route(
                data,
                candidate=allowed[0],
                decision_id=decision_id,
            )
            return allowed[0].deployment

        remote_candidates = [candidate for candidate in allowed if not candidate.local]
        reservation = await self._reserve_remote(
            remote_candidates,
            ranked,
            self.policy.comfort_threshold,
            decision_id,
        )
        if reservation:
            self._mark_route(
                data,
                candidate=reservation.candidate,
                info=reservation.info,
                decision_id=reservation.decision_id,
                lease_id=reservation.lease_id,
            )
            return reservation.candidate.deployment
        if local:
            self._mark_route(
                data,
                candidate=local,
                decision_id=decision_id,
            )
            return local.deployment

        reservation = await self._reserve_remote(
            remote_candidates,
            ranked,
            0.5,
            decision_id,
        )
        if reservation:
            self._mark_route(
                data,
                candidate=reservation.candidate,
                info=reservation.info,
                decision_id=reservation.decision_id,
                lease_id=reservation.lease_id,
            )
            return reservation.candidate.deployment
        return self._unsafe_passthrough(requested)

    @staticmethod
    def _mark_route(
        data: dict[str, object],
        candidate: Candidate | None = None,
        info: dict[str, object] | None = None,
        spend: str | None = None,
        decision_id: str | None = None,
        lease_id: str | None = None,
    ) -> None:
        meta = QuotabotRouter._managed_metadata(data)
        meta[_ROUTE_METADATA_KEY] = True
        if spend is not None:
            route_spend = spend
        elif candidate:
            route_spend = candidate.spend
        else:
            route_spend = None
        if route_spend:
            meta[_SPEND_METADATA_KEY] = _normalize_spend(route_spend)
        provider = _string_field(info, "provider") or (
            candidate.provider if candidate else None
        )
        if provider:
            meta[_PROVIDER_METADATA_KEY] = provider
        account = candidate.account if candidate else None
        account = account or _string_field(info, "account")
        if account:
            meta[_ACCOUNT_METADATA_KEY] = account
        if _valid_decision_id(decision_id):
            meta[_DECISION_METADATA_KEY] = decision_id
        if _valid_lease_id(lease_id):
            meta[_LEASE_METADATA_KEY] = lease_id

    @staticmethod
    def _managed_metadata(data: dict[str, object]) -> dict[str, object]:
        metadata = data.get("metadata")
        if metadata is None:
            new_metadata: dict[str, object] = {}
            data["metadata"] = new_metadata
            return new_metadata
        if not isinstance(metadata, dict):
            raise UnsafeRouteError("metadata must be an object for a managed route")
        return metadata

    @staticmethod
    def _clear_route_metadata(data: dict[str, object]) -> None:
        metadata = data.get("metadata")
        if not isinstance(metadata, dict):
            return
        for key in _RESERVED_METADATA_KEYS:
            metadata.pop(key, None)

    def _request_is_managed(
        self,
        requested: str | None,
        data: dict[str, object],
        key: object,
    ) -> bool:
        if self._policy_load_failed:
            return True
        agent = self._agent_id(data, key)
        rule = self.policy.agents.get(agent) if agent else None
        return bool(rule and (rule.pin or rule.model)) or (
            isinstance(requested, str) and requested in self.policy.models
        )

    def _candidate_allowed(self, candidate: Candidate) -> bool:
        return candidate.local or self._spend_allowed(
            candidate.spend,
            candidate.overages_disabled,
        )

    def _spend_allowed(
        self,
        spend: str | None,
        overages_disabled: bool = False,
    ) -> bool:
        if spend == "local":
            return True
        if spend == "quota_plan":
            return overages_disabled
        return self.policy.allow_paid_api

    def _unsafe_passthrough(self, requested: str | None) -> str | None:
        if self.policy.block_unsafe_passthrough:
            raise UnsafeRouteError(
                f'quotabot has no safe no-surprise-billing route for "{requested}"'
            )
        return requested

    @staticmethod
    def _agent_id(data: dict[str, object], key: object) -> str | None:
        """Best-effort identity for per-agent rules.

        Only LiteLLM key identity is trusted for per-agent rules. Request
        metadata is client-controlled in many proxy setups, so it cannot select
        pinned or redirected deployments.
        """
        for attr in ("key_alias", "user_id"):
            value = getattr(key, attr, None)
            if isinstance(value, str) and value:
                return value
        return None

    # -- quotabot snapshot --------------------------------------------------

    async def _availability(self) -> list[dict[str, object]] | None:
        """Returns ranked candidate info from quotabot's /suggest, cached for
        ``snapshot_ttl_seconds``. None when quotabot is unreachable."""
        async with self._lock:
            current = time.monotonic()
            if (
                self._cache_at is not None
                and (current - self._cache_at) < self.policy.snapshot_ttl_seconds
            ):
                return self._cache
            if self._unavailable_at is not None and (
                current - self._unavailable_at
            ) < min(self.policy.snapshot_ttl_seconds, _UNAVAILABLE_RETRY_SECONDS):
                return None
            payload = await _run_metadata_operation(self._fetch_suggest)
            if payload is None:
                self._unavailable_at = time.monotonic()
                return None
            if (
                not isinstance(payload, dict)
                or payload.get("schema") != _SUGGEST_SCHEMA
            ):
                self._unavailable_at = time.monotonic()
                return None
            ranked = payload.get("ranked")
            if not isinstance(ranked, list):
                self._unavailable_at = time.monotonic()
                return None
            receipt = payload.get("receipt")
            versioned_receipt = (
                receipt
                if isinstance(receipt, dict)
                and receipt.get("schema") == "quotabot.receipt.v1"
                else None
            )
            candidate_id = _string_field(versioned_receipt, "decision_id")
            decision_id = candidate_id if _valid_decision_id(candidate_id) else None
            self._cache = _Availability(
                [
                    c
                    for c in ranked
                    if isinstance(c, dict) and _string_field(c, "provider")
                ],
                decision_id,
            )
            self._cache_at = time.monotonic()
            self._unavailable_at = None
            return self._cache

    def _fetch_suggest(self) -> dict[str, object] | None:
        if not _is_loopback_url(self.policy.quotabot_url):
            return None
        raw = _local_metadata_request(
            self.policy.quotabot_url,
            "/suggest",
            _load_local_http_token(),
            maximum=_MAX_SUGGEST_RESPONSE_BYTES,
        )
        if raw is None:
            return None
        try:
            decoded = json.loads(raw.decode("utf-8"))
            return decoded if isinstance(decoded, dict) else None
        except (UnicodeError, ValueError, RecursionError):
            return None

    async def _reserve_remote(
        self,
        candidates: list[Candidate],
        ranked: list[dict[str, object]],
        floor: float,
        prior_decision_id: str | None,
    ) -> _LeaseChoice | None:
        """Atomically chooses and leases one eligible remote candidate.

        The local server evaluates the complete candidate set while holding the
        lease ledger lock. A cached ``/suggest`` result can therefore provide
        display metadata without letting parallel requests dogpile its winner.
        """
        bound_candidates = _reservation_candidates(candidates, ranked)
        targets: list[dict[str, str]] = []
        seen: set[tuple[str, str | None]] = set()
        for candidate in bound_candidates:
            provider = candidate.provider
            if not provider:
                continue
            key = (provider, candidate.account)
            if key in seen:
                continue
            seen.add(key)
            target = {"provider": provider}
            if candidate.account:
                target["account"] = candidate.account
            targets.append(target)
        if not targets:
            return None
        idempotency_key = secrets.token_urlsafe(18)
        payload = {
            "targets": targets,
            "minimum_effective_headroom": floor,
            "lease_seconds": self.policy.lease_seconds,
            "weight_percent": self.policy.lease_weight_percent,
            "client": "litellm",
            "idempotency_key": idempotency_key,
        }
        mutation = await _run_metadata_operation(
            self._post_local_mutation,
            "/leases/reserve",
            payload,
        )
        if mutation is None:
            return None
        response = mutation.response
        token = mutation.token
        if not isinstance(response, dict):
            return None
        if response.get("schema") != "quotabot.reserve.v1":
            return None
        if response.get("reserved") is not True:
            return None
        lease = response.get("lease")
        selected = response.get("selected")
        if not isinstance(lease, dict) or not isinstance(selected, dict):
            return None
        lease_id = _string_field(lease, "id")
        owns_lease = (
            _valid_lease_id(lease_id)
            and _string_field(lease, "client") == "litellm"
            and _string_field(lease, "idempotency_key") == idempotency_key
        )

        async def reject_reserved_lease() -> None:
            if owns_lease:
                await _run_metadata_operation(
                    self._post_mutation,
                    "/leases/release",
                    {"lease_id": lease_id},
                    token,
                )

        provider = _string_field(lease, "provider")
        account = _string_field(lease, "account")
        if not owns_lease or lease_id is None or not provider or not account:
            await reject_reserved_lease()
            return None
        reused = response.get("reused")
        created_at = _non_negative_int(lease.get("created_at"))
        expires_at = _non_negative_int(lease.get("expires_at"))
        weight = _non_negative_float(lease.get("weight_percent"))
        if (
            not isinstance(reused, bool)
            or created_at is None
            or expires_at is None
            or expires_at <= created_at
            or weight is None
            or not 1 <= weight <= 50
        ):
            await reject_reserved_lease()
            return None
        stale = selected.get("stale")
        selected_local = selected.get("local")
        if (
            provider != _string_field(selected, "provider")
            or account != _string_field(selected, "account")
            or selected.get("available") is not True
            or (stale is not None and (not isinstance(stale, bool) or stale))
            or (
                selected_local is not None
                and (not isinstance(selected_local, bool) or selected_local)
            )
            or selected.get("drift_reason") is not None
        ):
            await reject_reserved_lease()
            return None
        headroom = _effective_headroom(selected)
        if headroom is None or headroom < floor:
            await reject_reserved_lease()
            return None
        reserved_candidate = _candidate_for_reserved_target(
            bound_candidates, provider, account
        )
        if reserved_candidate is None:
            await reject_reserved_lease()
            return None
        info = dict(selected)
        info["provider"] = provider
        info["account"] = account
        decision_id = _string_field(response, "decision_id")
        if not _valid_decision_id(decision_id):
            await reject_reserved_lease()
            return None
        return _LeaseChoice(reserved_candidate, info, lease_id, decision_id)

    def _post_local_mutation(
        self,
        path: str,
        payload: dict[str, object],
    ) -> _MutationResult | None:
        if not _is_loopback_url(self.policy.quotabot_url):
            return None
        token = _load_local_http_token()
        if token is None:
            return None
        return _MutationResult(self._post_mutation(path, payload, token), token)

    def _post_mutation(
        self,
        path: str,
        payload: dict[str, object],
        token: str,
    ) -> dict[str, object] | None:
        if not _is_loopback_url(self.policy.quotabot_url):
            return None
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        raw = _local_metadata_request(
            self.policy.quotabot_url,
            path,
            token,
            method="POST",
            body=body,
            maximum=_MAX_LEASE_RESPONSE_BYTES,
        )
        try:
            if raw is None:
                return None
            decoded = json.loads(raw.decode("utf-8"))
            return decoded if isinstance(decoded, dict) else None
        except (UnicodeError, ValueError, RecursionError):
            return None

    async def _release_route_lease(self, route_meta: dict[str, object]) -> None:
        lease_id = _string_field(route_meta, _LEASE_METADATA_KEY)
        if not _valid_lease_id(lease_id):
            return
        await _run_metadata_operation(
            self._post_local_mutation,
            "/leases/release",
            {"lease_id": lease_id},
        )

    # -- metrics ------------------------------------------------------------

    async def async_log_success_event(
        self,
        kwargs: dict[str, object],
        response_obj: object,
        start_time: object,
        end_time: object,
    ) -> None:
        route_meta = self._route_metadata(kwargs)
        try:
            if self.policy.metrics_path:
                prompt_tokens, completion_tokens = _usage_counts(
                    response_obj,
                    kwargs,
                )
                record = {
                    "at": int(time.time()),
                    "event": "success",
                    "provider": route_meta.get(_PROVIDER_METADATA_KEY),
                    "account": route_meta.get(_ACCOUNT_METADATA_KEY),
                    "requested_model": route_meta.get(_ORIGINAL_MODEL_METADATA_KEY),
                    "served_model": kwargs.get("model"),
                    "spend": route_meta.get(_SPEND_METADATA_KEY),
                    "decision_id": route_meta.get(_DECISION_METADATA_KEY),
                    "prompt_tokens": prompt_tokens,
                    "completion_tokens": completion_tokens,
                    "cost": _metric_cost(kwargs),
                    "latency_ms": _latency_ms(start_time, end_time),
                }
                await asyncio.to_thread(self._append_metric, record)
        except Exception:  # noqa: BLE001 - routing callbacks must remain fail-soft
            _LOGGER.warning("quotabot metrics write failed; routing callback continued")
        finally:
            try:
                await self._release_route_lease(route_meta)
            except Exception:  # noqa: BLE001 - routing callbacks must remain fail-soft
                _LOGGER.warning(
                    "quotabot lease release failed; lease will expire by TTL"
                )

    async def async_log_failure_event(
        self,
        kwargs: dict[str, object],
        response_obj: object,
        start_time: object,
        end_time: object,
    ) -> None:
        route_meta = self._route_metadata(kwargs)
        try:
            if self.policy.metrics_path:
                exception = kwargs.get("exception")
                prompt_tokens, completion_tokens = _usage_counts(
                    response_obj,
                    kwargs,
                )
                record = {
                    "at": int(time.time()),
                    "event": "failure",
                    "provider": route_meta.get(_PROVIDER_METADATA_KEY),
                    "account": route_meta.get(_ACCOUNT_METADATA_KEY),
                    "requested_model": route_meta.get(_ORIGINAL_MODEL_METADATA_KEY),
                    "served_model": kwargs.get("model"),
                    "spend": route_meta.get(_SPEND_METADATA_KEY),
                    "decision_id": route_meta.get(_DECISION_METADATA_KEY),
                    "prompt_tokens": prompt_tokens,
                    "completion_tokens": completion_tokens,
                    "cost": _metric_cost(kwargs),
                    "latency_ms": _latency_ms(start_time, end_time),
                    "http_status": _extract_http_status(
                        kwargs,
                        response_obj,
                        exception,
                    ),
                    "retry_after_seconds": _extract_retry_after_seconds(
                        kwargs,
                        response_obj,
                        exception,
                    ),
                    "error_type": _error_type(exception),
                }
                await asyncio.to_thread(self._append_metric, record)
        except Exception:  # noqa: BLE001 - routing callbacks must remain fail-soft
            _LOGGER.warning("quotabot metrics write failed; routing callback continued")
        finally:
            try:
                await self._release_route_lease(route_meta)
            except Exception:  # noqa: BLE001 - routing callbacks must remain fail-soft
                _LOGGER.warning(
                    "quotabot lease release failed; lease will expire by TTL"
                )

    @staticmethod
    def _route_metadata(kwargs: dict[str, object]) -> dict[str, object]:
        raw_params = kwargs.get("litellm_params")
        params = raw_params if isinstance(raw_params, dict) else {}
        raw_meta = params.get("metadata")
        meta = raw_meta if isinstance(raw_meta, dict) else {}
        return meta if meta.get(_ROUTE_METADATA_KEY) is True else {}

    def _append_metric(self, record: dict[str, object]) -> None:
        if not self.policy.metrics_path:
            return
        path = Path(self.policy.metrics_path)
        if path.is_symlink():
            return
        _restrict_owner_only_directory(path.parent)
        flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0)
        opened_fd = os.open(path, flags, 0o600)
        fd: int | None = opened_fd
        try:
            st = os.fstat(opened_fd)
            if not stat.S_ISREG(st.st_mode):
                return
            if os.name != "nt" and hasattr(os, "fchmod"):
                try:
                    os.fchmod(opened_fd, 0o600)
                except OSError:
                    # Best-effort mode hardening on filesystems that reject fchmod.
                    pass
            with os.fdopen(opened_fd, "a", encoding="utf-8") as fh:
                fd = None
                fh.write(json.dumps(record) + "\n")
        finally:
            if fd is not None:
                os.close(fd)
        if os.name == "nt":
            _restrict_owner_only_file(path)


def _ranked_infos(value: object) -> list[dict[str, object]]:
    if value is None:
        return []
    if isinstance(value, list):
        return [entry for entry in value if isinstance(entry, dict)]
    if isinstance(value, dict):
        ranked = value.get("ranked")
        if isinstance(ranked, list):
            return [entry for entry in ranked if isinstance(entry, dict)]
        return [entry for entry in value.values() if isinstance(entry, dict)]
    return []


def _best_ranked_candidate(
    candidates: list[Candidate],
    ranked: list[dict[str, object]],
    floor: float,
) -> tuple[Candidate, dict[str, object]] | None:
    for info in ranked:
        # Routing is a billing boundary. Accept only the exact versioned field
        # types the quotabot contract emits so malformed values such as the
        # string "false", NaN, or contradictory stale evidence fail closed.
        if info.get("available") is not True:
            continue
        stale = info.get("stale")
        if stale is not None and (not isinstance(stale, bool) or stale):
            continue
        if info.get("drift_reason") is not None:
            continue
        headroom = _effective_headroom(info)
        if headroom is None or headroom < floor:
            continue
        for candidate in candidates:
            if _candidate_matches_info(candidate, info):
                return candidate, info
    return None


def _candidate_matches_info(candidate: Candidate, info: dict[str, object]) -> bool:
    if candidate.local:
        return False
    provider = _string_field(info, "provider")
    if not candidate.provider or candidate.provider != provider:
        return False
    account = _string_field(info, "account")
    return candidate.account is None or candidate.account == account


def _reservation_candidates(
    candidates: list[Candidate],
    ranked: list[dict[str, object]],
) -> list[Candidate]:
    """Bind implicit single-account deployments before asking for a lease.

    A lease cannot change the credentials of a fixed LiteLLM deployment. When
    more than one account is observed, the policy must explicitly map it. Even
    the single-account convenience sends an exact account target so a newer
    server snapshot cannot silently reserve another account.
    """
    explicit: list[Candidate] = []
    inferred: list[Candidate] = []
    for candidate in candidates:
        if candidate.local or not candidate.provider:
            continue
        if candidate.account is not None:
            explicit.append(candidate)
            continue
        accounts = {
            _string_field(info, "account")
            for info in ranked
            if _string_field(info, "provider") == candidate.provider
        }
        if None in accounts or len(accounts) != 1:
            continue
        account = next(iter(accounts))
        if account is None:
            continue
        inferred.append(
            Candidate(
                deployment=candidate.deployment,
                provider=candidate.provider,
                account=account,
                spend=candidate.spend,
                overages_disabled=candidate.overages_disabled,
            )
        )
    # An explicit deployment mapping wins over a single-account convenience.
    return explicit + inferred


def _candidate_for_reserved_target(
    candidates: list[Candidate],
    provider: str,
    account: str,
) -> Candidate | None:
    # Reservation targets must already bind one deployment to one account.
    for candidate in candidates:
        if (
            not candidate.local
            and candidate.provider == provider
            and candidate.account == account
        ):
            return candidate
    return None


def _metric_info_for_candidate(
    info: dict[str, object],
    ranked: list[dict[str, object]],
    candidate: Candidate,
) -> dict[str, object]:
    out = dict(info)
    if candidate.account:
        out["account"] = candidate.account
        return out
    accounts = set()
    provider = _string_field(info, "provider")
    for entry in ranked:
        if provider != _string_field(entry, "provider"):
            continue
        account = _string_field(entry, "account")
        if account:
            accounts.add(account)
    if len(accounts) != 1:
        out.pop("account", None)
    return out


def _effective_headroom(info: dict[str, object]) -> float | None:
    value = info.get("effective_headroom_percent")
    if value is None:
        value = info.get("headroom_percent")
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    parsed = float(value)
    return parsed if math.isfinite(parsed) and 0 <= parsed <= 100 else None


def _string_field(source: dict[str, object] | None, key: str) -> str | None:
    if not source:
        return None
    value = source.get(key)
    if isinstance(value, str) and value.strip():
        return value.strip()
    return None


def _valid_decision_id(value: str | None) -> bool:
    if value is None:
        return False
    parts = value.split("-")
    return (
        len(parts) == 3
        and parts[0] == "qb"
        and 1 <= len(parts[1]) <= 20
        and parts[1].isdigit()
        and len(parts[2]) == 16
        and all(char in "0123456789abcdef" for char in parts[2])
    )


def _valid_lease_id(value: str | None) -> bool:
    return value is not None and _LEASE_ID_PATTERN.fullmatch(value) is not None


def _availability_decision_id(value: object) -> str | None:
    decision_id = getattr(value, "decision_id", None)
    return (
        decision_id
        if isinstance(decision_id, str) and _valid_decision_id(decision_id)
        else None
    )


def _usage_counts(*sources: object) -> tuple[int | None, int | None]:
    for source in sources:
        usage = _usage_source(source)
        if usage is None:
            continue
        prompt = _non_negative_int(
            _field(usage, "prompt_tokens"),
            _field(usage, "input_tokens"),
        )
        completion = _non_negative_int(
            _field(usage, "completion_tokens"),
            _field(usage, "output_tokens"),
        )
        if prompt is not None or completion is not None:
            return prompt, completion
    return None, None


def _usage_source(value: object) -> object:
    if value is None:
        return None
    usage = _field(value, "usage")
    if usage is not None:
        return usage
    if isinstance(value, dict):
        response = value.get("response_obj") or value.get("response")
        usage = _field(response, "usage") if response is not None else None
        if usage is not None:
            return usage
        for key in ("usage_object", "usage"):
            if value.get(key) is not None:
                return value[key]
    return None


def _metric_cost(kwargs: dict[str, object]) -> float | None:
    for key in ("response_cost", "cost"):
        parsed = _non_negative_float(kwargs.get(key))
        if parsed is not None:
            return parsed
    return None


def _non_negative_int(*values: object) -> int | None:
    for value in values:
        if isinstance(value, bool):
            continue
        if isinstance(value, int) and value >= 0:
            return value
        if isinstance(value, float) and value.is_integer() and value >= 0:
            return int(value)
    return None


def _non_negative_float(value: object) -> float | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        parsed = float(value)
        if math.isfinite(parsed) and parsed >= 0:
            return parsed
    return None


def _latency_ms(start_time: object, end_time: object) -> int | None:
    start = _timestamp_seconds(start_time)
    end = _timestamp_seconds(end_time)
    if start is None or end is None:
        return None
    delta = end - start
    if delta < 0 or delta > 86400:
        return None
    return round(delta * 1000)


def _timestamp_seconds(value: object) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        parsed = float(value)
        return parsed if parsed >= 0 else None
    timestamp = getattr(value, "timestamp", None)
    if callable(timestamp):
        try:
            raw_ts = timestamp()
            if isinstance(raw_ts, (int, float, str)):
                parsed = float(raw_ts)
                return parsed if parsed >= 0 else None
            return None
        except (OSError, OverflowError, TypeError, ValueError):
            return None
    return None


def _status_code(value: object) -> int | None:
    if isinstance(value, int) and not isinstance(value, bool):
        return value if 100 <= value <= 599 else None
    if isinstance(value, float) and value.is_integer():
        parsed = int(value)
        return parsed if 100 <= parsed <= 599 else None
    return None


def _field(value: object, name: str) -> object:
    if isinstance(value, dict):
        return value.get(name)
    return getattr(value, name, None)


def _extract_http_status(*sources: object) -> int | None:
    for source in sources:
        if source is None:
            continue
        for name in ("status_code", "status", "http_status", "code"):
            parsed = _status_code(_field(source, name))
            if parsed is not None:
                return parsed
        response = _field(source, "response")
        if response is not None:
            parsed = _extract_http_status(response)
            if parsed is not None:
                return parsed
    return None


def _headers(value: object) -> dict[object, object]:
    if value is None:
        return {}
    headers = _field(value, "headers")
    if isinstance(headers, Mapping):
        return {k: v for k, v in headers.items()}
    if headers is None:
        return {}
    try:
        items_attr = getattr(headers, "items", None)
        if callable(items_attr):
            raw_items = items_attr()
            if isinstance(raw_items, (list, tuple)):
                return {
                    item[0]: item[1]
                    for item in raw_items
                    if isinstance(item, tuple) and len(item) == 2
                }
        if isinstance(headers, (list, tuple)):
            return {
                item[0]: item[1]
                for item in headers
                if isinstance(item, tuple) and len(item) == 2
            }
        return {}
    except (TypeError, ValueError):
        return {}


def _extract_retry_after_seconds(*sources: object) -> int | None:
    for source in sources:
        candidates = [_headers(source)]
        response = _field(source, "response") if source is not None else None
        if response is not None:
            candidates.append(_headers(response))
        for headers in candidates:
            for key, value in headers.items():
                if str(key).lower() != "retry-after":
                    continue
                parsed = _retry_after_seconds(value)
                if parsed is not None:
                    return parsed
    return None


def _retry_after_seconds(value: object) -> int | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        parsed = float(value)
        if not math.isfinite(parsed):
            return None
        seconds = int(parsed)
        return seconds if seconds >= 0 else None
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    try:
        parsed = float(text)
        if not math.isfinite(parsed):
            return None
        seconds = int(parsed)
        return seconds if seconds >= 0 else None
    except (ValueError, OverflowError):
        pass
    try:
        dt = email.utils.parsedate_to_datetime(text)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.UTC)
        delta = dt - datetime.datetime.now(datetime.UTC)
        seconds = round(delta.total_seconds())
        return max(0, seconds)
    except (OSError, OverflowError, TypeError, ValueError):
        return None


def _error_type(value: object) -> str | None:
    if value is None:
        return None
    name = type(value).__name__.strip()
    if not name or name == "NoneType":
        return None
    allowed = []
    for char in name[:80]:
        if char.isalnum() or char in {"_", "."}:
            allowed.append(char)
    parsed = "".join(allowed)
    return parsed or None


# The proxy references this instance by attribute path in config.yaml.
proxy_handler_instance = QuotabotRouter()
