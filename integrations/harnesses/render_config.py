"""Print advisory MCP configuration without changing a harness or reading secrets."""

from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HARNESS_IDS = ("opencode-1", "opencode-2", "openclaw", "hermes")
OPENCODE_IDS = frozenset({"opencode-1", "opencode-2"})
ADVISORY_TOOLS = (
    "decide_now",
    "list_quotas",
    "suggest_provider",
    "check_provider_availability",
    "list_models",
    "suggest_model",
)
MCP_URL = "http://127.0.0.1:8722/mcp"
TOKEN_ENV = "QUOTABOT_MCP_TOKEN"


def _fold_command(server: dict[str, object]) -> None:
    command = server["command"]
    arguments = server.pop("args")
    if not isinstance(command, str) or not isinstance(arguments, list):
        raise ValueError(  # noqa: TRY004 - preserves ValueError caller contract
            "A native launch requires a command and arguments"
        )
    server["command"] = [command, *arguments]


def _lease_denials() -> list[dict[str, str]]:
    """OpenCode 2 denies tools by normalized ``<server>_<tool>`` name."""
    return [
        {
            "action": "quotabot_reserve_provider",
            "resource": "*",
            "effect": "deny",
        },
        {
            "action": "quotabot_release_provider",
            "resource": "*",
            "effect": "deny",
        },
        {
            "action": "quotabot_renew_lease",
            "resource": "*",
            "effect": "deny",
        },
        {
            "action": "quotabot_report_outcome",
            "resource": "*",
            "effect": "deny",
        },
    ]


def existing_file(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser().resolve()
    if not path.is_file():
        raise ValueError(f"{label} must name an existing file")
    if any(ord(char) < 32 for char in str(path)):
        raise ValueError(f"{label} must not contain control characters")
    if any(marker in str(path) for marker in ("${", "{env:", "{file:")):
        raise ValueError(f"{label} must not contain harness substitution syntax")
    return path


def source_launch(collector: Path, dart: str | None) -> dict[str, object]:
    directory = collector.expanduser().resolve()
    existing_file(directory / "bin" / "mcp_server.dart", "MCP source")
    existing_file(directory / "pubspec.yaml", "Collector package")
    found = dart if dart is not None else shutil.which("dart")
    if not found:
        raise ValueError("Dart was not found; pass --dart with its executable path")
    executable = existing_file(found, "Dart executable")
    if executable.suffix.lower() in {".bat", ".cmd", ".ps1"}:
        raise ValueError("Pass the SDK's dart.exe directly, not a shell wrapper")
    return {
        "command": str(executable),
        "args": ["run", "--verbosity=error", "bin/mcp_server.dart"],
        "cwd": str(directory),
    }


def render_config(
    harness: str,
    transport: str,
    *,
    collector: Path = ROOT / "collector",
    dart: str | None = None,
    executable: str | None = None,
    quotabot: str | None = None,
) -> dict[str, object]:
    if harness not in HARNESS_IDS:
        raise ValueError("Unsupported harness configuration")
    if transport not in {"stdio", "http"}:
        raise ValueError("Transport must be stdio or http")
    launch_count = sum(value is not None for value in (dart, executable, quotabot))
    if transport == "http" and launch_count:
        raise ValueError("HTTP configuration does not launch Dart or an executable")
    if launch_count > 1:
        raise ValueError("Choose only one of --dart, --executable, or --quotabot")

    if transport == "http":
        substitution = (
            "{env:" + TOKEN_ENV + "}"
            if harness in OPENCODE_IDS
            else "${" + TOKEN_ENV + "}"
        )
        server: dict[str, object] = {
            "url": MCP_URL,
            "headers": {"Authorization": "Bearer " + substitution},
        }
    elif executable is not None or quotabot is not None:
        selected_path = quotabot if quotabot is not None else executable
        if selected_path is None:
            raise ValueError("A native executable path is required")
        selected = existing_file(
            selected_path,
            "quotabot CLI" if quotabot is not None else "Compiled MCP executable",
        )
        if selected.suffix.lower() in {".bat", ".cmd", ".ps1"}:
            raise ValueError("Pass a native executable, not a shell wrapper")
        server = {
            "command": str(selected),
            "args": ["mcp"] if quotabot is not None else [],
        }
    else:
        server = source_launch(collector, dart)

    if harness == "opencode-1":
        server["type"] = "local" if transport == "stdio" else "remote"
        server["enabled"] = True
        server["timeout"] = 30000
        if transport == "stdio":
            _fold_command(server)
        else:
            server["oauth"] = False
        return {
            "$schema": "https://opencode.ai/config.json",
            "mcp": {"quotabot": server},
            "tools": {
                "quotabot_reserve_provider": False,
                "quotabot_release_provider": False,
                "quotabot_renew_lease": False,
                "quotabot_report_outcome": False,
            },
        }

    if harness == "opencode-2":
        # Live V2 document (read 2026-11-02): names live under mcp.servers,
        # timeout is an object, and Code Mode defaults on. Pin legacy so this
        # fragment does not probe 2026-07-28. Leave timeout unset so a V1
        # number is not written into the object field.
        server["type"] = "local" if transport == "stdio" else "remote"
        server["protocol"] = "legacy"
        server["codemode"] = False
        if transport == "stdio":
            _fold_command(server)
        else:
            server["oauth"] = False
        return {
            "$schema": "https://opencode.ai/config.json",
            "mcp": {"servers": {"quotabot": server}},
            "permissions": _lease_denials(),
        }

    if harness == "openclaw":
        server["toolFilter"] = {"include": list(ADVISORY_TOOLS)}
        server["transport"] = "stdio" if transport == "stdio" else "streamable-http"
        server["connectionTimeoutMs"] = 30000
        server["requestTimeoutMs"] = 30000
        return {"mcp": {"servers": {"quotabot": server}}}

    server["tools"] = {
        "include": list(ADVISORY_TOOLS),
        "resources": False,
        "prompts": False,
    }
    server["protocol"] = "legacy"
    server["connect_timeout"] = 30
    server["timeout"] = 30
    server["sampling"] = {"enabled": False}
    return {"mcp_servers": {"quotabot": server}}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("harness", choices=HARNESS_IDS)
    parser.add_argument("--transport", choices=("stdio", "http"), default="stdio")
    parser.add_argument("--collector-dir", type=Path, default=ROOT / "collector")
    parser.add_argument(
        "--dart", help="Existing native Dart executable for source launch"
    )
    parser.add_argument(
        "--executable", help="Existing compiled MCP executable; keep its bundle intact"
    )
    parser.add_argument(
        "--quotabot",
        help="Existing native quotabot 0.11.0+ CLI with the mcp subcommand",
    )
    args = parser.parse_args(argv)
    try:
        result = render_config(
            args.harness,
            args.transport,
            collector=args.collector_dir,
            dart=args.dart,
            executable=args.executable,
            quotabot=args.quotabot,
        )
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2, ensure_ascii=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
