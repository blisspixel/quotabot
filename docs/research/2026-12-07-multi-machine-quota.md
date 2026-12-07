# Multi-machine quota collection review

Date: 2026-12-07. Evidence note comparing current provider quota surfaces and
architectural patterns for developers running AI coding subscriptions across
more than one machine. Dated evidence only; [ROADMAP.md](../../ROADMAP.md#next)
owns the execution queue.

## Core finding

When a user works across multiple machines (workstation, laptop, Linux/Windows
dual-host, or WSL + Windows), two failure modes break naive quota monitoring:

1. **OAuth refresh-token rotation collisions.** Both Anthropic (Claude Code)
   and OpenAI (Codex ChatGPT OAuth) rotate single-use refresh tokens. Syncing,
   copying, or symlinking `~/.claude/.credentials.json` or `~/.codex/auth.json`
   across active hosts (or between Windows and WSL) causes concurrent refreshes
   against the same token family, triggering `invalid_grant` /
   `refresh_token_invalidated` revocations that log out every host.
2. **Shared source-IP rate limiting on metadata endpoints.** Anthropic's
   `GET https://api.anthropic.com/api/oauth/usage` enforces tight limits per
   source IP / account pool. Multiple machines behind the same NAT polling
   independently create synchronized `429 Too Many Requests` storms even when
   each machine respects a local interval.

## Per-provider multi-machine surface matrix (checked 2026-12-07)

| Provider | Best current metadata read | Account-wide on idle machine? | Multi-machine caveat |
|---|---|---|---|
| Claude | `GET https://api.anthropic.com/api/oauth/usage` (`anthropic-beta: oauth-2025-04-20`, `User-Agent: claude-code/2.1`), plus opt-in Claude Code status-line `rate_limits` stdin projection (`quotabot claude-status`) | Endpoint is account-wide when a valid credential exists; status-line projection is session-fed only (not idle-machine fresh) | Refresh-token rotation forbids syncing `.credentials.json` across hosts; source-IP rate limits punish independent multi-host polling. Policy confirmation for third-party grant discovery remains open in `ROADMAP.md#next`. |
| Codex (ChatGPT subscription) | `codex app-server` JSON-RPC `account/rateLimits/read` (live primary/secondary rolling windows) and `account/usage/read` (provider-dated daily token buckets); file-backed ChatGPT OAuth | Yes - account-wide across machines when signed in separately per host | Single-use OAuth refresh token rotation breaks shared `auth.json` across machines or Windows + WSL. Keep per-machine logins isolated; for remote execution, `codex app-server --listen` + `codex --remote` centralizes one host. Direct API keys use RPM/TPM tiers, not subscription windows. |
| Antigravity / Gemini | `/v1internal:retrieveUserQuotaSummary` on `daily-cloudcode-pa.googleapis.com` using Antigravity OAuth session | Yes - account-wide grouped model pools (Gemini, Claude, GPT) | Must query the active `daily-cloudcode-pa.googleapis.com` host that `agy` spends rather than the non-prefixed host, which can report full unused balances after consumption. |
| Grok / xAI | Consumer billing metadata (existing quotabot Grok adapter) vs xAI Console Usage Explorer for direct API keys | Consumer subscription balance is account-wide when signed in | Direct xAI API (`api.x.ai/v1`) has no public consumer quota-balance REST endpoint; usage tracking lives in xAI Console. |
| Cursor | Web dashboard / Enterprise Admin API; no documented individual seat-quota REST API | Local passive plan detection only; cannot route on remaining headroom | Multi-machine seat quota is not persisted in supported local files. |
| Windsurf / Devin | In-editor meter / Cascade stats; Enterprise SCIM/admin only | Local passive state only | No public per-user remaining-quota API for individual plans. |
| Kiro | In-IDE tracking; Enterprise S3 / OpenTelemetry per-user activity exports and AWS Service Quotas | No individual programmatic balance API | Activity exports are delayed analytics, not live routing headroom. |
| LM Studio (LM Link) | `GET /api/v1/models` on localhost (`127.0.0.1:1234`); `lms link status` for peer node inspection | Aggregates models across Tailscale-linked LM Link peers on localhost | Localhost API hides which physical node executes the model; `execution_location` stays `unknown` until the model list publishes an explicit producer-device field. |

## Best multi-machine patterns today

1. **Isolate host credentials per machine.** Never sync `~/.codex/auth.json` or
   `~/.claude/.credentials.json` across machines or share them between Windows
   and WSL. Let each host maintain its own independent sign-in (and for
   quotabot, never write host-owned credential files).
2. **Avoid N-machine polling storms with a single-poller hub.** When several
   machines share a home/office NAT or Tailscale tailnet, the cleanest way to
   get fresh account-wide quota without triggering `/api/oauth/usage` 429s is
   running one collector host (`quotabot mcp --http` or loopback HTTP behind
   an authenticated SSH tunnel / private tailnet with bearer auth) with
   quotabot's existing 20-minute Claude capture sharing and jittered refresh,
   while peer machines read cached snapshots (`decide_now` / `GET /suggest`)
   instead of polling provider endpoints independently.
3. **Keep scopes separate.** Always display and route account-wide provider
   headroom separately from machine-local token activity (`quotabot activity`)
   and session-fed status-line snapshots (`quotabot claude-status`).
4. **Coordinate parallel agents with leases.** Because concurrent agents on
   multiple machines draw from the same account pool, callers fanning out work
   should reserve capacity (`reserve_provider` / `POST /leases/reserve`) on the
   shared advisor instance so parallel tasks do not dogpile one provider window.

## Implications for quotabot

- Keep independent per-machine grant isolation and read-only host credential
  semantics as hard invariants.
- Keep Claude credential-discovery expansion deferred until a supported
  metadata authentication path or provider confirmation exists.
- Consider an opt-in, authenticated read-only peer snapshot / single-poller
  relay design (loopback-over-SSH or explicit bearer-authenticated private
  endpoint, zero credentials exported, strict `as_of` provenance preserved) as
  a future candidate once the current 1.0 acceptance gates close.
