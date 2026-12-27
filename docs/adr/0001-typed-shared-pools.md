# ADR 0001: Typed Shared Pools and Explicit Credit Balances

- Status: Accepted (initial typed contract and `CreditBalance` foundation in 0.17.0)
- Date: 2026-12-26
- Scope: Collector data contract (`collector/lib/models.dart`, `collector/lib/schema_contracts.dart`, `collector/lib/mcp.dart`), routing core (`decision.dart`, `analysis.dart`, `registry.dart`), and future weighted-plan / paid-fallback providers.

## Context

quotabot started with time-windowed included coding subscriptions (`5h` and
`weekly` rolling or fixed resets reported as `windows` in `quotabot.v1`) plus
local always-available runtimes (`kind: "local"`). Extending coverage to
weighted coding plans (such as GLM DevPack and GitHub Copilot flex credits) and
credit-backed balances (such as OpenRouter keys, Codex prepaid credits, Grok
extra-usage credits, or Higgsfield Ultra media credits) introduces fundamentally
different semantics:

1. Multi-product or compute-weighted percentages are not linear counts of future
   coding prompts.
2. Purchased, prepaid, or non-coding media credit balances must never silently
   authorize paid overages or masquerade as included subscription quota.
3. Four capacity concepts must stay separate across storage, schemas, APIs, and
   human UI:
   - **Included subscription quota** (`QuotaWindow` entries in `windows`)
   - **Promotional resets** (`reset_credits_available`, such as Codex banked resets)
   - **Prepaid or media credits** (`CreditBalance` under `credit_balance`)
   - **Unbounded paid API access** (`paid_api` catalog routes, gated by explicit
     caller opt-in and spend bounds)

Without an explicit type boundary, adding a dollar balance or weighted pool to
`windows` or letting `headroom_percent` summarize purchased funds would cause
`suggest`, `quota_stretch`, and `alertsBelow` to overestimate included runway or
recommend surprise spend.

## Decision

1. **Introduce explicit typed-pool descriptors in `models.dart`:**
   - `PoolScope`: `account_wide`, `workspace_shared`, `model_scoped`,
     `key_scoped`, `device_local`, `unknown`
   - `PoolMeterType`: `rolling_window`, `calendar_window`,
     `weighted_shared_credits`, `prepaid_currency`, `media_credits`, `unknown`
   - `ConsumptionPredictability`: `linear`, `compute_weighted`, `variable`,
     `unknown`
   - `PaidContinuationMode`: `disabled`, `bounded_prepaid`,
     `unbounded_metered`, `unknown`

2. **Add fail-closed `CreditBalance` on `ProviderQuota` (`credit_balance`):**
   - Fields: non-negative finite `amount`, trimmed control-free `unit` (e.g.
     `"credits"` or `"USD"`), optional 3-letter uppercase ISO currency code
     (`currency`), `scope`, `meter_type`, `paid_continuation`, trimmed `source`,
     positive epoch `as_of`, optional positive `expires_at`, and `spend_class`
     (`status_only`, `prepaid_credits`, `paid_api`, `metered_overage`).
   - Boundary rule: `CreditBalance.tryFromJson` fails closed (returns `null`) on
     missing, negative, `NaN`, or infinite `amount`, blank or oversized strings,
     non-positive `as_of` / `expires_at`, or malformed `currency`. Unknown or
     missing enum fields decode to `.unknown`, never to `disabled` or a
     permissive default.
   - Local runtimes (`kind: "local"`) and self-reported manual rows
     (`source: "manual"`) cannot carry a provider `credit_balance`
     (`sourceClassViolation` rejects them).

3. **Keep `credit_balance` strictly isolated from included-quota routing:**
   - `credit_balance` never appends entries to `windows`, never feeds
     `headroom_percent`, `quota_stretch`, projected-waste calculations, or
     default / `budget: "quota"` routing (`decide()`, `suggestRoute()`,
     `suggest_model`).
   - Status-only adapters such as Higgsfield (`source_class: "status_only"`)
     attach `credit_balance` with `meter_type: "media_credits"`,
     `paid_continuation: "unknown"`, and `spend_class: "status_only"` while
     keeping `windows: []` and `available: false`.

## Consequences

- Future adapters for weighted coding plans (GLM, Copilot) and prepaid
  credit-backed APIs (OpenRouter, Codex `credits`, Grok `prepaidBalance`) must
  populate these explicit scope, meter, predictability, and paid-continuation
  types alongside sanitized fixtures covering zero, positive, expired,
  unbounded, and malformed states before admission.
- Existing `quotabot.v1` and MCP consumers remain 100% compatible because
  `credit_balance` is additive and optional.
