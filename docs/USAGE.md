# Using quotabot

The widget, the CLI, and the machine interfaces in one place. For first-time
setup see [SETUP.md](SETUP.md); for agent integration see [AGENT-GUIDE.md](AGENT-GUIDE.md).

## Reported activity (0.11.21)

Run `quotabot activity` to see reported tokens today and over the last seven
local calendar dates. Each row gives the source's record time and, where
available, today's prompts and sessions. Machine and account rows have their
own subtotals. For a day-by-day breakdown or the reason a source is absent,
run `quotabot activity --json`. A same-day record may reuse older activity. A zero says the source reported
no tokens for that date; some sources fill unobserved dates with zeros.

The Linux reader opens fixed, existing Omarchy Agents summaries in
`$XDG_STATE_HOME/omarchy/agents/usage` (default `~/.local/state` for the
state root). It runs on explicit invocation and reads no transcripts. On a
host without summaries it returns an empty report. Quota percentages, burn
and routing remain available through the usual commands. Activity coverage
depends on what the upstream collectors attributed to the specified dates.
An account service can supply its own day boundaries, and some session-based
collectors assign usage to the day a session started.

For portable Codex account totals, run `quotabot activity --codex-account`
or add `--json`. This explicitly requests the account profile using the
file-backed Codex login. It works independently of Omarchy. The view ends
on the latest date the provider returned. Missing dates are unknown. A
weekly total requires seven consecutive observed dates and a response without
a provider-reported error. The CLI shows the provider stats timestamp when
available. Use your Codex account UI to cross-check the same provider date.

## Inspect saved Omarchy accounts

Run `quotabot omarchy-accounts` on Linux to inspect the latest saved Claude,
Codex and Grok multi-account summaries. Each account lists its own observed
UTC time, general windows, percentage used and future reset. `--json`
also distinguishes missing files, a valid summary with no multi-account
rows, and invalid records. Add `--show-aliases` to identify rows by the
local Omarchy slug. These aliases can contain part of an email address.
Selection and slot numbers describe the saved snapshot. A saved quota row
does not establish how many tokens that account used on this machine.

## The desktop widget

Version 0.11.11 shares recent provider-identified Claude captures across
CLI, desktop, HTTP, and MCP processes. The default Claude window is 20 minutes.
`live shared` preserves the original capture age and differs from stale cached
fallback. Set `QUOTABOT_MIN_LIVE_INTERVAL` to an integer from 0 through 60
seconds to override that window; 0 disables sharing, and invalid values use 30.
Other providers keep their 30 second reads. CLI quota commands accept `--fresh` to bypass successful
sharing; provider cooldowns still apply. `verify --require-live` accepts a trusted
shared capture produced by the selected adapter, with its original age visible.

Provider routing adds concrete local-model advice using a default 32K context
heuristic, then advisory hardware fit, declared tier, load state, and stable ID.
It explains a loaded model's smaller running context and a cold model's
advertised maximum separately. It never estimates load time without measurements.
A context shortfall is visible advice and does not change legacy provider
eligibility. Use `suggest --provider-route --min-context=65536` to explicitly gate
provider routes and fallback on 64K context. Existing `suggest --task=hard` and
other concrete-model policies retain their existing ordering.

- **Header buttons** (left to right): refresh now, open Quota Analytics
  (bar-chart icon), collapse, Settings, setup and help, and
  close. Hover for a tooltip on each.
- **Refresh:** completed quota reads update the cards and release the Refresh
  button before recent-usage analysis finishes. Repeated clicks during collection
  share that collection. The checked time records the completed attempt; each
  provider's capture age still identifies how old its evidence is. A failed
  read keeps last-known quota visibly stale and unavailable for advice.
  While matching analytics are pending or unavailable, the dashboard says so
  and explains that recent-usage and connection-history adjustments are absent.
  Active reservations still reduce headroom. Older analytics cannot replace a
  newer snapshot or restore an earlier profile selection.
  Low-quota notifications and configured webhooks still fire immediately;
  they omit the optional alternative account until matching analytics are ready.
  Completing those checks updates the in-app advice without repeating the alert.
- **Move it:** drag the header bar or the cards area (the control buttons on the
  right are excluded). The expanded window measures its rendered cards and
  grows without clipping them while staying inside the active display. The body
  shows a scrollbar only when the complete list cannot fit in that work area.
- **Collapse:** shrink to a compact strip that pins the next-route or
  no-safe-route control beside the provider logos and status dots; expand to
  restore the full view. The route control opens the shared decision details,
  and keyboard traversal reaches horizontally clipped provider chips in order.
- **Settings:** Cards, Window, Route, Alerts, and Updates sit in a section
  list, with a compact section menu in narrow windows. The header shows the
  installed build and Close. Navigation and Close stay reachable while the
  active section scrolls, and long action labels wrap. Cards shows or hides
  provider cards, sets their order, and toggles account names. Window sets
  always-on-top, taskbar visibility, text size, and theme. Route chooses the
  active profile and explains how that profile picks the next suggestion.
  Manage profiles and the alert webhook open on top of Settings and return to
  the same page. Alerts sets the refresh cadence and notifications. Connect
  stays on the provider card and in Setup and help. Collapsed quota cards keep
  the provider name; open a card to see its account. Duplicate emails can still
  appear on compact route, notifications, and group headers when account names
  are on. Single-account providers stay unlabeled at a glance, and credential
  digests never occupy the collapsed list. Local runtime cards show loaded,
  ready, unknown load state, or an inventory diagnostic, plus reported free
  VRAM when available; open the card for RAM, utilization, disk, and the
  Models list.
- **Updates:** The Updates page shows the installed build, the archive for
  this operating system, Check for updates, and Install latest update. Neither
  action opens a release page. "Check for updates" is a user-invoked GitHub
  read that shows the latest release candidate and stable release separately.
  When a newer release is on this install's channel, Install latest update
  runs the checksum-verified updater (`quotabot update`). It downloads the
  archive for this operating system, replaces the CLI, and replaces the managed
  tray app when one is already installed. A running tray closes during that
  swap and opens again afterward. A build that already matches its channel, or
  is newer than the published release, stays in place. A hand-extracted
  portable copy stays where it is. When its embedded version differs from the
  CLI, the update dialog names that version, path, and archive.
  GitHub is contacted only when you use one of those actions, never on launch.
- **Setup/help:** shows the current setup state for supported providers,
  including key-based providers hidden from the main quota view until they are
  configured. A provider that supports quotabot's own login (Grok, Antigravity)
  shows an inline Connect button for authentication or reconnection failures,
  so it can be reconnected from the app without a terminal. Automatic timeout,
  rate-limit, and service-error recovery does not show that action.
- **Smart schedule:** the default leans gentle because quota moves slowly and a
  cloud read can be rate-limited. It refreshes fast only when a reset is imminent,
  settles around twenty minutes at the healthy baseline, and relaxes to as little
  as twice a day when everything is calm or a provider is spent with a far-off
  reset. A long-spent provider never pulls the fleet into fast polling. A provider
  that keeps pushing back backs the schedule off further each cycle - twenty
  minutes, then forty, then ninety - honoring any Retry-After, so quotabot stops
  checking a provider that is not ready. A request timeout reads as "provider
  slow" (recovery note: "quota check delayed"), HTTP 429 reads as "rate limited"
  ("quota check rate limited"), and HTTP 5xx reads as "provider error" ("quota
  service error"). Temporary provider pushback does not
  offer a reconnect action; HTTP 401 and 403 keep that repair path.
- **First run:** The provider dialog records completion when the user finishes
  it, and that choice of providers is saved. "Skip for now", and closing the
  window while the dialog is open, remember the dismissal. Later launches do
  not ask again. An install that already saved a window position, a hidden
  provider, or a delivered reset reminder does not ask either. Providers can
  still be shown or hidden from the Providers menu.
- **Route signal:** the expanded header shows the next recommended route in
  accent weight, or an amber no-safe-route fallback. Measured included quota
  reads as percent included; local fallback stays labeled local. Compact mode
  pins the same answer as a `Next` provider or `No route` control. Compact
  warnings share one focusable status control. Both work with pointer
  or keyboard and
  open the shared reason, evidence freshness and scope, spend class, fallback,
  and selectable decision id. Material burn adjustments and confidence remain
  in this detail instead of crowding the glance line. Account names appear only
  when needed to distinguish multiple accounts.
- **Reset countdowns** appear beside usage. Common window names and complete far
  reset times wrap at narrow widths, and at large text the label and reset reflow
  above a full-width meter so the actionable time is not cut off. An unusual
  provider-supplied label keeps its complete tooltip and assistive text.
- **Trust line:** the tight card keeps the always-actionable signals - a failed
  live read, provider drift, and the last-known label on the bar. Expanding a
  card reveals the full provenance line: live, cached, or provider-drift state,
  normalized source class, spend class, and capture age, so the number is not
  separated from where it came from. The desktop source labels are
  `scope: whole account`, `this-machine fallback`, `passive local`,
  `local runtime`, `status only`, and `manual`; `scope: whole account` is its
  plain-language rendering of the `authoritative_live` wire class. Drift adds a
  visible, screen-reader-announced
  warning and suppresses forecasts from stale evidence.
- **Forecast:** expanding a card shows a plain-language line on the binding
  window when a provider is visibly burning ("about an hour of usage left", or
  "likely to run out before it resets" once that risk is material), the same
  forecast `quotabot top` shows. It appears only with a real burn signal.
- **Local models:** the **Models** control on an Ollama, LM Studio, or Lemonade
  card opens every model in that card's displayed snapshot. It shows loaded,
  cold, or unknown load state, the reported context, quantization, capabilities,
  model size, GPU residency, and advisory memory fit when the evidence supports them.
  Unknown values remain unknown. Stale, unavailable, embedding, cloud-offloaded,
  and upstream-configured entries explain their routing exclusions. Upstream
  models show no advisory host fit or promise of free local execution. The computer's
  memory and GPU activity appear once, without attributing shared load to a
  model. Opening this view does not refresh the runtime or load a model.
  Inventory alone cannot certify on-device execution, and reported context can
  mean a configured limit or a model maximum. Keyboard activation and Close
  return focus to the Models control. Unknown load-state display and model
  search were added in 0.11.8.
  **Find model** filters names and IDs without changing the captured snapshot
  or its order. Matching counts distinguish a filtered view from an empty
  runtime inventory; **Clear search** restores every reported entry. The search
  is kept only while the dialog is open. Search and Close remain accessible in
  short windows while the title and capture details scroll with the inventory.
- **Tight by default, tap to expand:** each card defaults to its window bars,
  including Claude Fable when that plan-gated pool exists, and reset
  countdowns. Codex Spark stays off the collapsed card. Tapping a card expands
  it to reveal Spark when present, the provenance line, the model-specific
  spend caption, the recent "usually ~X% free" line, and the insights panel
  - a headroom sparkline, the p10/p50/p90 distribution, how often it is usable,
  any trend, and the tightest hour of day.
- Your hidden providers, compact/expanded state, cadence, always-on-top, taskbar,
  notifications, account-names, active profile, and window position persist
  across restarts. Hidden providers for the default view live on the default
  profile and are mirrored into desktop prefs so CLI and tray stay in sync.
  Non-default profiles keep their own hidden-provider, sort, and theme
  preferences.

The header shows a radial "pool gauge" next to the "Quota" wordmark: it fills to
the average remaining headroom across visible providers and uses the same smooth
headroom palette as the terminal truecolor view.

<p align="center">
  <a href="screenshot-local-models.png"><img src="screenshot-local-models.png" alt="Local-model detail dialog with name and ID search, loaded and cold models, reported capabilities, and advisory memory fit with synthetic data" width="340"></a>
</p>

<p align="center"><sub>The real desktop detail renderer using synthetic inventory and hardware data.</sub></p>

## Quota Analytics

Open it from the bar-chart button in the header. The analytics body replaces the
quota body under the same header and menu. A short content-hugged quota window
grows to a useful size bounded by the current display, while dimensions you
already enlarged are preserved when they fit. If needed, the window shifts only
far enough to keep the resized view inside the display's work area. The body
keeps a visible scrollbar when more content remains, card headings stack at
large text sizes, and the header's Back to quotas control resumes content-hugged
quota sizing, or compact-strip sizing if Analytics was opened from compact mode.
The view is switchable by time range:

- **Now:** pool-free and most-headroom chips, ranked headroom per provider with
  reset countdowns, a consumption-share donut, and LiteLLM routed-request totals
  when the proxy writes `~/.quotabot/litellm-metrics.jsonl`. Providers with no
  live data are listed so they do not silently disappear.
- **7d / 90d:** the free-% distribution (p10-p90 with a median tick), reliability
  and per-day trend, sampled-day streaks, a contribution calendar, and a
  best-time-to-run weekday-by-hour heatmap with a short best-sampled-window
  summary plus a reset-aware next-slot hint when one of the strong historical
  windows starts before the active reset.

(There is also one small easter egg in the header, derived from the fleet's own
numbers. Hover it.)

The same numbers are on the command line:

```bash
quotabot stats          # human-readable analytics per provider
quotabot stats --json   # the same numbers for scripts
quotabot report         # weekly quota-health markdown for sharing
```

quotabot keeps two tiers of local history, both zero-token: a short raw buffer of
recent checks (the "usually ~X% free" line and sparkline) and compact hourly
buckets retained 90 days (the analytics, sampled-day streaks, and contribution
calendar, best-time windows, and reset-aware schedule hints). No raw points are
kept long term. Those history files store quota metadata only, never prompts or
code; other bounded local stores such as grants, profiles, and leases are
documented below.

Account-scoped analytics use collision-resistant canonical filenames. At the
first canonical write, quotabot records a best-effort owner-only, versioned
checkpoint of
any exact-account legacy history and bucket baseline. If an older process later
writes a separate legacy generation, quotabot preserves both generations and
fails closed for only the affected history tier. It does not merge an ambiguous
delta or let divergent legacy data influence routing. Burn estimation retains
the frozen canonical account baseline or its validated pre-divergence
checkpoint. If neither exists, an already eligible provider-only series remains
usable only for an unambiguous single-account snapshot. Its conflict burn uses
the more conservative post-pooling result from both possible hourly cutoff sets,
while healthy providers keep the result for the actual current hour offset.
This prevents quarantine from improving that provider's relative rank as time
passes. The desktop 7d/90d ranges show an accessible amber notice for any
affected tier; only a bucket conflict replaces the bucket view's warming copy.
An incomplete incident scan replaces warming copy with an unknown status rather
than implying that analytics are clean. `doctor` prints every current affected
tier, and `stats --json` adds `storage_notice` when the row's hourly bucket tier
is affected.
The **Now** view and current quota evidence are unchanged. Close all older
quotabot processes immediately to prevent further divergence. Closing them does
not restore quarantined history.

The default unfiltered `quotabot --json` snapshot includes
`analytics_incident_inventory`. `complete` proves that its bounded scan verified
every marker it inspected; `partial` means its incident list may be incomplete,
and `suppressed` is used by deterministic simulation. Current incidents carry a
`provider_row_index` that joins safely to the `providers` array. Unavailable
incidents expose no account or digest. Profile and exclusion views inspect only
their visible identities, so they do not reintroduce hidden provider metadata.

`doctor` prints an inspection template for each current affected tier. Obtain
the exact account value from the matching current provider row, then run the
template without `--yes` for a read-only plan:

```bash
quotabot verify --recover-analytics=PROVIDER --account=EXACT_ACCOUNT --tier=history
quotabot verify --recover-analytics=PROVIDER --account=EXACT_ACCOUNT --tier=buckets --json
```

If the incident account is not in the current snapshot, reconnect it and rerun
`doctor` first. With several current accounts for one provider, use
`provider_row_index` rather than guessing. The incident reference is correlation
metadata, not recovery authority, and cannot replace the exact account.

The inspection makes no provider or model call and creates no recovery lock or
bundle. It reports the active tiers, whether the target is ready, and whether
raw history or aggregate buckets have one exact checkpoint-proven merge or
require restart. After every older process is stopped, add `--yes` to archive
and recover only the selected tier:

```bash
quotabot verify --recover-analytics=PROVIDER --account=EXACT_ACCOUNT --tier=history --yes
```

Confirmed recovery holds both the exact provider/account evidence lock and the
lossy legacy lock domain, accepts only bounded regular files, and caps archived
evidence at 16 MiB. It moves selected canonical and legacy data into a unique
owner-only bundle, copies the migration marker, and verifies each SHA-256
digest. Raw history is exactly merged only when both files contain valid trusted
rows for the exact identity, each branch has one unique ordered-checkpoint
suffix overlap and monotonic time, and enough baseline remains to reconstruct
the 200-row cap. Aggregate buckets are exactly merged only when each checkpoint
and branch row has a unique aligned start and valid bounded count, histogram,
moment, exhausted-count, and extrema fields. Retained checkpoint rows must form
a complete suffix whose additive fields remain present in each branch. The
installed aggregate is canonical plus legacy minus the shared checkpoint once,
bounded to the newest 90-day series. Each installed merge is digest-verified
before the marker admits an empty legacy checkpoint. Unprovable evidence
restarts the selected tier empty. A legacy bucket file must have exact ownership
evidence; shared colliding legacy evidence is refused. The JSON
receipt is `quotabot.analytics-recovery.v1`; its evidence manifest is
`quotabot.analytics-recovery-evidence.v1` and contains fixed file roles and the
opaque account digest, never the raw account or source path. Current quota,
credentials, profiles, preferences, manual entries, leases, alerts, every other
identity, provider-only compatibility analytics, and the unselected tier remain
unchanged. If the other tier is also conflicted it remains quarantined until it
is recovered separately. A failure before checkpoint admission retains
quarantine. If manifest finalization fails after admission, the command returns
`recovered_receipt_incomplete`, the retained bundle, and exit 65. Retrying a
complete recovery returns `already_recovered` with its original bundle receipt.
A late legacy writer immediately re-triggers quarantine. Recovery never merges
ambiguous generations. Portable desktop bundles cannot perform this repair;
install the CLI if needed. Backup and
rollback tradeoffs are documented in [SETUP.md](SETUP.md#roll-back).

For an explicit tier-fit check, pass candidate plan caps as percentages of your
current plan. Prices are optional and caller-supplied:

```bash
quotabot stats --tier-plan=Lite:50:10,Current:100:20 --current-price=20
```

The result estimates observed breach probability from local history and, when
prices are supplied, the monthly delta. quotabot does not infer provider prices,
write a spend ledger, or change routing from this advisory.

## CLI reference

Run `quotabot help` for the full live list. `quotabot <command> --help` and
`quotabot help <command>` print that command's options and do not read quota.
`suggest` and `models` include the provider-versus-model mode switch, policy
conflicts, budget defaults, model filters, and examples. Quota and routing reads
cost no usage tokens. Most providers read local files; live providers may call
their own metadata endpoint with an existing local token or key. Login, logout,
manual-entry, cache/history, preference, and lease operations can write bounded
local metadata. Add `--json` to a read command that has machine output. `top`
rejects `--json`.

| Command                | What it does                                          |
|------------------------|-------------------------------------------------------|
| `status` (or `doctor`) | Every provider, its windows, and resets (the default). Doctor also adds `failure_category`, `pipe_penalty_percent`, and any Claude session projection. |
| `connect [harness]`    | Print read-only MCP and content-free outcome hook configs for installed harnesses; `--verify` runs an in-memory MCP self-check. |
| `lease [action]`       | List, reserve, renew, or release local routing leases (`list`, `reserve`, `renew`, `release`). |
| `claude-status` | Project a Claude Code status-line payload from stdin into a local file. `--show` prints the stored file. |
| `update` | Check or install the newest checksum-verified release for the selected channel. |
| `top`                  | Live dashboard that redraws in place (q quit, r now, s sort, m models, c copy/compare). |
| `watch`                | Stream threshold, projected-waste, and opt-in restore alerts (`--once`, `--json`, `--on-restore`, `--webhook`). |
| `wait <provider>`      | Block on adaptive cooldown-aware cadence until confirmed capacity restores (`0`/`64`/`69`). |
| `models`               | Catalogued models ordered by routability, with explicit availability and caps. |
| `calibration`          | Forecast reliability from recorded history.          |
| `manual`               | List, set, or remove self-reported quota entries (`--plan` optional). |
| `check <provider>`     | Collect and check one provider; optional exact `--account`. |
| `suggest`              | Which subscription to use next, ranked (`--tuned-burn`, `--cost-weight`, `--risk`). |
| `stats [provider]`     | 90-day analytics: distribution, best windows, pace (`--tier-plan`, `--tier-risk`). |
| `report`               | Weekly quota-health markdown export, or JSON with `--json`. |
| `activity`             | Reported local token activity (`--codex-account` for provider-date Codex usage). |
| `omarchy-accounts`     | Inspect saved Omarchy multi-account windows on Linux. |
| `hide` / `unhide` / `hidden` | Hide or restore providers/accounts on the default profile. |
| `theme`                | List, apply, or install local user themes. |
| `mcp`                  | Run the built-in MCP server (`quotabot mcp`, `--http`, `--full-schemas`). |
| `verify`               | Honesty checks over one read; `--require-live` also gates adapter health. |
| `explain`              | Dry-run manifest of local reads and network hosts.    |
| `json`                 | Full snapshot as `quotabot.v1` JSON.                  |
| `login <provider>`     | Connect claude, codex, grok, or antigravity for refreshable reads. |
| `logout <provider>`    | Disconnect in quotabot without changing host credentials. |
| `help`, `version`      | `help` and `<command> --help` print that command's options (`--verbose`, `--version` also supported). Unknown version flags are a usage error. |

Color follows the terminal (honors `NO_COLOR`, `CLICOLOR`, `--color/--no-color`).
Human `doctor` rows include a compact provenance tag with read state, spend
class, normalized source class, real account identity when the provider exposes
one, and capture age. The source class already communicates machine scope,
manual origin, or runtime classification, so those ideas are not repeated as
separate tags.
The frozen `quotabot.v1` contract is documented in [SCHEMA.md](SCHEMA.md).

`quotabot claude-status` reads a Claude Code status-line payload from stdin.
It stores only the documented five-hour and seven-day plan windows in a
quotabot-owned file. Doctor shows that file when it is present. Suggest,
snapshots, and MCP routing do not. The command does not write `~/.claude` or
launch claude. Exit 1 means the payload or stored file could not be used.

Logout is provider-wide, including named accounts. It removes quotabot-owned
grants and installs a local disconnect marker, so adapters ignore otherwise
valid host credentials instead of reconnecting on the next read. Host files are
never changed. Only a successful explicit `quotabot login PROVIDER` clears the
marker; a failed or cancelled login keeps the provider disconnected.
An unreadable or non-regular entry at the exact marker path also fails closed,
so damaged local state cannot silently re-enable host credentials.

### Deterministic simulation

For tests and reproducible integration checks, every quota-reading CLI command
can use one synthetic provider snapshot instead of real adapters:

```bash
quotabot --json --mock-provider claude --state exhausted
quotabot check claude --json --mock-provider=claude --state=blocked
quotabot suggest --json --mock-provider claude --state healthy
```

Simulations respect the active profile, exclusions and saved hidden providers.
A filtered simulation explains the empty result. Versioned JSON includes
`simulation_notice`. Run `quotabot unhide PROVIDER` to restore a hidden provider.

Supported states are `healthy`, `low`, `exhausted`, `blocked`, `signed-out`,
`stale`, `provider-drift`, and `metadata`. `blocked` is specifically for the
binding-window rule: the short window looks healthy, but the longer window is
spent, so the provider is unavailable. `provider-drift` exposes stale
last-trusted windows plus a rejected-observation diagnostic; `metadata` exposes
a truthful status-only provider with no quota window.
Simulation mode is separate from `QUOTABOT_DEMO=1`: it returns one exact provider
state for assertions, skips live adapter calls, and ignores real burn history,
analytics buckets, active route leases, and passive installed-tool detection.
Human output begins with `SIMULATION - synthetic provider evidence`; terminal
`top` keeps `SIMULATION` in its frame. Snapshot JSON adds
`snapshot_source: "simulation"`, and routing receipts use the same source.
A healthy mock is synthetic and therefore does not satisfy
`verify --require-live`, which requires an accepted adapter read.

### Verification (`quotabot verify`)

`quotabot verify` runs the honesty checks quotabot holds itself to over one
read: every window percentage finite and in bounds, every snapshot
carrying a sane capture time, every failure carrying a plain reason, cached
data labeled stale with a note, reset times plausible, provider/account pairs
unique, every source class allowed by its adapter and consistent with the data
shape, the emitted snapshot conforming to the frozen `quotabot.v1` contract,
and the runtime access boundary staying free of prompts, source code, token
spend, and generation endpoints. A provider that is out of quota, signed out,
or not running still passes the default honesty check when it says so
truthfully; the failure mode `verify` hunts is a lying or silent number, not an
empty one. Each JSON provider row also has `live_read_succeeded`, and the
envelope has `all_live_reads_succeeded`, so a truthful cached fallback cannot
be mistaken for a healthy adapter read.

The provider-level `source_class` check validates the six-value contract from
[DATA_SOURCES.md](DATA_SOURCES.md#source-classes). It rejects an authoritative
read marked machine-scoped; a measured machine fallback or passive local read
without `per_machine`; a local runtime with subscription kind or quota windows;
a status-only record with quota windows; a manual record without the legacy
`source: "manual"` marker; or any class not allowed by the provider registry.
Such evidence is also unavailable to routing and measured history. The human
verification line shows the concise source label; `verify --json` emits the
exact wire value on each detected provider record. Exit code `65` covers a
failed `source_class` check just like any other honesty failure.

Provider drift is a distinct failing check, not a new value in the stable
`state` enum. Its verification record remains `state: "cached"` when the
reported windows are stale last-trusted evidence, and adds `drift_reason` and
`drift_observed_at`. An upgraded legacy `suspect` cache cannot prove a trusted
baseline, so that record uses the existing `error` state and exposes no windows
or headroom until every retained quota reset advances or the evidence class
changes. The human view
labels either form `PROVIDER DRIFT` and identifies the `provider_drift` failure.
The provider stays unavailable to routing, and no new measured analytics sample
is recorded until recovery. Earlier trusted history remains intact.

If a provider has intentionally changed its quota shape and clean reads cannot
advance the quarantined baseline automatically, use the explicit targeted
recovery mode. Obtain the exact `account` value from `quotabot verify --json`,
then name both identity dimensions and confirm noninteractively:

```bash
quotabot verify --recover-drift=codex --account=EXACT_ACCOUNT --yes
quotabot verify --recover-drift=codex --account=EXACT_ACCOUNT --yes --json
```

Recovery is not a general cache clear. Before contacting the provider, it
requires an active drift or legacy quarantine for that exact identity. It
invokes only the selected provider adapter, requires one exact account row to
pass full live verification plus the stricter quota trust boundary, and refuses
failed, stale, malformed, expired, future-dated, duplicate, or wrong-account
evidence. `--profile`, `--exclude`, and simulation flags are rejected so they
cannot make the target ambiguous. `--yes` is mandatory and no interactive
prompt is used, which makes the confirmation safe for scripts. A successful
transaction replaces only the exact snapshot baseline and its older matching
drift diagnostic. It leaves history, analytics, profiles, preferences, leases,
credentials, and every other account unchanged. A concurrent newer cache or
drift observation wins and makes recovery fail instead of being overwritten.
The JSON result is `quotabot.drift-recovery.v1`. Exit code is `0` only when the
baseline was replaced, `64` for invalid or unconfirmed usage, and `65` when live
verification or the safe transaction does not recover it.

```bash
quotabot verify           # human summary, one line per provider
quotabot verify --json    # quotabot.verify.v1 record for scripts and archives
quotabot verify --require-live  # exit 65 unless every selected read is fresh and accepted
```

Exit code is `0` when every snapshot is reading correctly or failing with a
plain reason, and `65` when any honesty check fails. With `--require-live`, 65
also means at least one selected provider did not produce a fresh accepted
adapter read, or the filters selected no provider adapter at all. Each record
also names the provider's own usage surface (for example
`/usage` in Claude Code) so you can confirm the numbers by hand; the mechanical
checks cannot know the provider's side of the conversation. Undetected local
runtimes are reported as truthful absences, not failures. `--profile`,
`--exclude`, and simulation flags narrow the read as usual; the
claimed-provider coverage check then reports itself skipped instead of
misreading the filter. An unfiltered `--require-live` run selects the whole
built-in adapter fleet, including local runtimes; use a profile or exclusions
when the strict gate should cover only a subset. Provider-level profile and
exclusion rules are applied before adapter I/O, so unselected adapters are not
contacted. Account allowlists and hidden account targets are applied after the
selected multi-account adapter returns. Manual entries are not adapter reads; a
strict scope containing only manual rows fails because it selected no adapter.

`verify --json` includes `runtime_access`, a `quotabot.explain.v1` object for
the collection. For real reads it is `mode: "runtime_access_observation"` and
marks provider rows whose adapters were invoked. For simulations it remains a
manifest with `collection_executed: false`. For filtered real verification, its
provider rows are the exact adapter set invoked. The top level also includes
`selected_adapter_count` and `live_read_scope_valid`, so an empty or mistyped
automation scope cannot look green.

### Runtime access manifest (`quotabot explain`)

`quotabot explain --reads --network` emits the local trust-boundary manifest for
the current OS and profile without contacting providers or reading secret file
contents. It names the credential files, quota caches, local IDE databases,
passive OS/GPU memory commands, loopback runtime endpoints, and provider metadata
hosts quotabot may use during a normal read. The JSON shape is
`quotabot.explain.v1`; every network record states
the method, host, path, data class, and the invariant that it sends no prompts,
source code, model outputs, or generation requests and spends zero tokens.
Shared local metadata records include cache and history writes, because a normal
live read can persist fresh quota metadata locally. Provider-specific records
can include credential reads and rotated OAuth grant writes, but still never
include prompt/code content or model-generation calls.

Use `--reads` or `--network` alone to narrow the manifest. `--profile` and
`--exclude` filter provider rows the same way quota commands do. This is a
dry-run manifest, not a replacement for `verify`: `verify` proves the snapshot is
honest and attaches the invoked-adapter observation, while `explain` proves what
local paths and hosts are in the runtime boundary before a read is run.

### Manual quota entries

For a tool quotabot does not read yet, add a local self-reported window:

```bash
quotabot manual set z-ai --display-name "Z.ai" --used 12 --limit 50 --reset 2027-01-01T00:00:00Z --window monthly
quotabot manual list
quotabot manual remove z-ai
```

`manual set` is an upsert, so rerun it with a new `--used` value whenever you
want to refresh the entry. `--used` is a number greater than or equal to 0 and
cannot be higher than `--limit`. `--limit` must be greater than 0. `--reset`
accepts `YYYY-MM-DD` (midnight UTC), an ISO-8601 date-time such as
`2027-01-01T00:00:00Z`, or a Unix epoch in seconds. A reset that is already in
the past is saved and named as past; it does not ask for a live refresh.
These entries are stored only on your machine under
quotabot's config directory, appear in `status`, `json`, `top`, the widget, and
`suggest`, and carry `source_class: "manual"` plus the legacy
`source: "manual"` hint in JSON. They are intentionally marked as self-reported:
quotabot does not record them into measured analytics history, and routing
confidence is lower than for live provider telemetry.

### Live view (`quotabot top`)

`quotabot top` is the htop view of your plans: one bar per rolling window for
every provider, each colored on the headroom scale (green healthy, amber
tightening, orange low, red spent) with a live reset countdown, your local
runtimes as reachable fallback candidates (leading with loaded model and free
VRAM; select a local row for running context, GPU-resident bytes, host RAM,
optional host GPU utilization, installed inventory, and disk detail), and a
route line that names where to send the next request. When
recent history shows a window being drawn down, the binding window also carries a
forward-looking note:
a strand probability (the chance it is spent before it resets) when that is
material, otherwise a time-to-empty estimate. It redraws in place on the alternate
screen and repaints countdowns every second.
Each provider row also carries a compact trust tag with live, cached, or
provider-drift state, normalized source class, spend class, stale age when
relevant, and account identity when needed to disambiguate duplicate providers.
On a terminal 100 columns or wider, a row with nothing unusual to disclose drops
that tag so the meter can use the width: repeating "(live, authoritative, quota
plan)" down every healthy row buries the rows that need attention. Cached,
drifted, this-machine, passive, status-only, and failed rows always keep their
tag, and a narrower terminal keeps every tag. Nothing is lost either way - the
same provenance is on the selected row and in `quotabot doctor`.

Rows are grouped by what you can act on. Live usable routes lead, evidence that
is not a live route follows (a spent window, cached last-known values, or
quarantined drift), and providers with no live quota - a passively detected tool
with no quota API, or one that is not configured - collapse to one compact row
each at the bottom. The group headings appear only when more than one group is
present, so a fleet that is entirely live still reads as a plain list. A failed
read, quarantined evidence, or a provider that answered with an HTTP error or a
retry pushback is never treated as idle: it keeps its full row with the error and
its recovery hint, because that is the most actionable thing on screen. Long
detail text yields at a word boundary with an ellipsis instead of clipping
mid-word, and the complete hint stays available from `quotabot doctor`.

Because a live fleet read contacts every provider, it can take tens of seconds.
An interactive run prints a progress line per provider as it lands, with a
running count, elapsed time, and which providers are still outstanding, so a slow
read is visibly working rather than indistinguishable from a hang. That display
goes to standard error, and only when standard error is a terminal: piping
standard output keeps the data clean while you still watch the read work, and
redirecting standard error silences it. This applies to every command that
performs a fleet read, not only `top`, which draws its own loading frame.

```bash
quotabot top                # adaptive refresh (the default)
quotabot top --interval=2   # pin a fixed rate (2..3600, clamped)
quotabot top --truecolor    # force 24-bit gradient meters
quotabot top --sort=headroom  # order providers by a routing metric
```

By default, current live quota is checked within five minutes, including plans
with only a weekly window. An imminent reset gets a shorter check, followed by a
bounded confirmation period if the provider still reports the old window.
quotabot never assumes a refill from the clock alone. Provider cooldowns remain
in force: covered Claude, Codex and Grok usage reads defer independently, while
other throttled transports retain a fleet-wide backoff. Passive-only or failed
fleets can use longer intervals. The footer shows the capture time.
`--interval` pins a fixed rate but does not bypass a covered usage cooldown.
It must be an integer number of seconds. Values outside 2..3600 are clamped.
A non-integer exits with usage status 64.

Press `q` (or Ctrl-C) to quit, `r` to refresh immediately, and `s` to cycle the
ordering: `default` (collection order), `headroom` (most free first), `burn`
(fastest-burning first), `strand` (most likely to run out before reset), and
`reset` (soonest reset first). The active mode shows in the footer; `--sort=NAME`
(or `QUOTABOT_SORT`) sets the starting order.

Navigate and act with the keyboard: `j`/`k` (or the up/down arrows) move the
cursor, `x` (or `h`) hides the selected provider on the same durable list as
`quotabot hide`, `u` restores what you hid this session, `c` copies the
recommended route (the provider to send the next request to) to your clipboard
via the terminal, so you can paste it straight into a tool, and `m` inspects
models for the selected local runtime. That inspect list uses the same registry
order as the desktop Models dialog: loaded first, then installed, with reported
context, capabilities, and why a model is eligible or excluded. Host RAM and GPU
stay on the selected row. A large inventory shows eight models and a remainder.
The footer shows the hidden count and a brief "copy requested" status because
OSC 52 does not report whether the terminal accepted it.
To drop a subscription you no longer pay for, `quotabot hide kiro` writes that
provider off the default view until `quotabot unhide kiro`. Either command
without that provider exits 64 and leaves the list unchanged. A name that is
not a known provider or a saved manual entry also exits 64 and prints the
known list. `unhide` of a provider that is not hidden says so and does not
change the list. `quotabot hidden`
lists the durable set, including leftovers still stored in desktop prefs.
An empty fleet's route line names `quotabot login claude` unless that
provider is hidden, then the next named login, and `<provider>` only when
every named login is hidden.
Desktop hide uses the same list.

Claude Fable shows as its own bar under the shared 5h and weekly windows.
Codex Spark waits for a selected row, an opened card, or JSON; the default
`doctor` line does not headline it. Hidden tools are omitted from the
installed-tool footnote. Last-known remaining still uses the
green-to-red scale, so a cached weekly pool at 6% free reads red rather than
grey.

A spent longer window collapses its
provider to one line, the same binding-window rule the widget uses. Piped or on a dumb terminal it prints a single plain frame and
exits, so `quotabot top | cat` still gives you a snapshot. With no `--theme`, bars use the terminal's own ANSI colors, including on a
truecolor terminal. `--theme=<name>` and `--truecolor` opt into 24-bit
gradients. `--truecolor` forces 24-bit where detection cannot.

`quotabot top` follows the terminal theme. `--theme=light` and `--theme=dark`
do not change colors. Retired names (`green`, `matrix`, `synthwave`,
`rainbow`) do not change colors either. The built-in 24-bit palettes are the
schemes people already theme with, and none of them use a magenta, pink,
purple, or neon accent:

| Palette | Look |
|---|---|
| `default` | the shipped green-to-red headroom scale, only with `--truecolor` |
| `gruvbox`, `nord`, `dracula`, `catppuccin`, `tokyonight` | match a riced terminal |

`quotabot top --help` lists whatever the build actually ships, which is the
authoritative set. Roll your own in one line with
`--theme=custom:HEALTHY-TIGHT-LOW-SPENT[-ACCENT]`, each a 6-digit hex color from
most free to least, e.g. `--theme=custom:3fb950-d29922-db6d28-f85149-58a6ff`.

Palettes need 24-bit color. On a terminal that genuinely cannot, the standard
headroom colors are used and every palette looks the same, which is the signal
that the gradient is unavailable rather than the theme being ignored.

## Desktop color themes

The desktop app opens in Dark on a first run. An explicit System or Light
choice stays. Built-in themes are Dark, Light, and Green Screen. A user theme
is a small toml file in the platform themes directory. `quotabot theme list`
shows the files that loaded. `quotabot theme install <git-url>` and
`quotabot theme update <git-url>` shallow-clone that url with hooks disabled,
copy only regular `*.toml` files, and refuse a file that is not strict
`#rrggbb` or that fails the contrast check. The current theme stays when a
file is refused. `quotabot theme remove <slug>` deletes that one user theme
file and does not change a built-in theme.

## Named profiles

CLI quota-reading commands accept `--profile=NAME` to view and route within an
existing local profile. The profile filters the already-normalized snapshot by
provider, account, hidden providers, and routing policy before status, JSON,
`suggest`, `models`, `check`, `stats`, `watch`, or `top` render anything. The
implicit `default` profile keeps the zero-config fleet unchanged.

The desktop widget can create, edit, delete, and select the same profiles from
its menu. A profile can choose providers, specific accounts where quotabot has
account evidence, routing policy, and theme (`System`, `Light`, `Dark`, or
`Green Screen`). Profile selection changes the
displayed providers, low-quota notifications, webhook alerts, and analytics
view. Hiding providers and choosing sort order are scoped to the active
non-default profile; the default profile keeps the app's legacy global
preferences.

The profile editor exposes `Cloud first, local fallback`, `Stretch quota, then
local`, and `Local only`. They serialize as `balanced`, `quotaStretch`, and
`localOnly` in `quotabot.profile.v1`. A quota-stretch profile uses the same
default 25 percent reserve; a CLI `--stretch-threshold=N` can override it for one
provider suggestion.

## Proactive alerts (quotabot watch)

`quotabot watch` polls quota on the same adaptive cadence as `top` and raises a
low-quota alert the first time a provider's binding window crosses into red
(spent or nearly so), naming where to route next. It is edge-triggered: it fires
once per crossing and re-arms only after the window recovers, so a steady spent
window never spams. Alerts carry quota metadata only, never prompts or content.
Add `--on-restore` to also emit a `capacity_restored` alert (once per reset
boundary) when fresh, trusted, authoritative live evidence confirms headroom has
recovered to at least 10 percent free after a depleted observation. Stale,
drifted, early-reset-pending, missing-window, or non-authoritative readings
hold state unchanged without firing falsely.
Add `--waste-threshold=N` to also alert when the recent burn pace projects that
at least N percent of a paid window will expire unused at reset.
Human alert lines include the same compact provenance tags as `doctor`: live
state, normalized source class, spend class, true account identity when safe,
and capture age. When a provider exposes account identity, both low-quota and
projected-waste alerts are keyed and serialized by that provider/account pair,
including same-provider sibling routes. Machine-readable alerts carry
`source_class` for the threshold observation and `route_source_class` when a
route is named. Stale, failed, drifted, or source-class-invalid evidence does
not fire an alert.

`--interval` must be an integer number of seconds; malformed values exit with
usage status 64 instead of silently selecting a different cadence. Values
outside 2..86400 are clamped. Continuous
watch mode reports one failure edge to standard error, increases its bounded
retry backoff while collection remains unavailable, and reports one recovery
edge when collection succeeds again. JSON standard output remains reserved for
`quotabot.alert.v1` records.

```bash
quotabot watch                                   # print alerts, adaptive cadence
quotabot watch --once                            # a single pass (cron-friendly)
quotabot watch --json                            # one quotabot.alert.v1 per line
quotabot watch --on-restore                      # also emit confirmed capacity_restored alerts
quotabot watch --interval=120                    # pin the poll rate (seconds)
quotabot watch --waste-threshold=35              # use paid quota before it expires
quotabot watch --webhook http://127.0.0.1:9000/quota   # POST each alert
quotabot wait claude --min-free=15 --deadline=2h --json
```

`quotabot wait <provider>` blocks on the same adaptive cooldown-aware cadence
until fresh authoritative live evidence confirms capacity at or above
`--min-free` (default `10`, exit `0`), or until `--deadline` (default `30m`, up
to `7d`) expires or the source cannot confirm live recovery (exit `69`). Pass
`--account=EXACT` when a provider has multiple accounts. With `--json`, `wait`
prints a `quotabot.wait.v1` object including `alternative_route` when waiting
did not restore capacity.

The `--webhook` URL must be loopback unless you add `--allow-external`, so an
alert can never reach an external service (Slack, Discord, a remote box) by
accident; a stray or stale URL is refused rather than silently sent. Alert
webhooks also reject URLs with embedded credentials (`userInfo`), bypass
ambient HTTP proxy settings for loopback delivery, and never follow HTTP
redirects (even with `--allow-external`). The desktop
widget raises the same low-quota alerts (as a notification) and can POST to the
same kind of webhook, set from its menu under "Alert webhook"; loopback is the
default there too, with an explicit "allow external host" checkbox.
CLI rejection and startup diagnostics describe webhook delivery state without
echoing the configured URL, whose path or query may contain a bearer secret.

Beyond low-quota alerts, the desktop widget raises two more local notifications.
A "Quota reset soon" reminder is scheduled for 15 minutes before a heavily used
trusted window resets. If the app first sees that window inside the 15-minute
lead, it delivers the reminder immediately. A "Reset available" notification
appears the moment a provider offers a redeemable off-cycle reset (Codex reset
credits today), edge-triggered so it fires once and re-arms only after the reset
is gone. The same reset shows as a prominent green "N banked reset(s) available ...
redeem now" line in `doctor` and `top` and a green banner on the desktop card.
These reset notifications are local only, never sent to the webhook.

Scheduled reset reminders carry the exact private payload
`quotabot.reset-reminder.v1`. Reconciliation and notification disablement cancel
only pending requests with that payload; unrelated pending notifications are
left untouched. Scheduling, account-privacy reconciliation, and disablement use
one serialized notification flight, so disabling notifications while a schedule
call is in progress removes the just-created request before the flight settles.
Turning "Show account names" off immediately replaces each owned pending reset
reminder whose body could contain an account label.

After a reset reminder is successfully scheduled or delivered immediately, the
app stores its numeric notification ID and reset epoch in a 128-entry local
ledger. That record prevents a delivered OS schedule from being repeated as an
immediate alert, including after temporary ineligibility or an app restart, and
expires at the reset boundary. If the app itself cancels a still-future schedule
because it became ineligible or notifications were disabled, it removes that
record so a newly eligible window can be scheduled again rather than missed.

Native low-quota and reset notification bodies, including the Windows subtitle,
follow the desktop "Show account names" preference. Even when enabled, an
account appears only when duplicate accounts for that provider need
disambiguation. Alert webhook JSON retains its exact account metadata contract
and is not rewritten by this display preference.

## Updating the CLI

`quotabot update --check` reads bounded public GitHub release metadata and
reports the selected channel without changing the installation. Stable
selection uses GitHub's dedicated Latest endpoint; preview selection uses small
bounded release pages. `quotabot update` then invokes the installer carried
inside the current verified archive, downloads one exact published tag and
checksum sidecar, activates it transactionally, and verifies the new stable
executable's version. An already installed managed desktop app is downloaded
and activated for that same tag. A machine without that app stays CLI-only.
A hand-extracted desktop bundle on a different version is named with its path,
archive, and checksum steps, and is left in place. `quotabot doctor` prints
the same notice. `--json` adds `portable_desktop` only when a difference is
present.
Stable builds follow stable releases; release candidates follow previews. Use
`--preview` or `--stable` to change channel, or `--target=TAG` to select one
exact published tag. A newer exact target installs without `--force`; add
`--force` only to reinstall the current target or roll back. `--json` emits
`quotabot.update.v1`.

## Exit codes

The CLI uses stable exit codes so a shell or agent can branch without parsing
output:

- `0` success: the command ran, and (for `check` and a piped `top`) at least one
  provider is usable right now.
- `64` usage error: a bad argument, unknown provider name, filtered target, or
  requested account that is not present in the current view.
- `65` verification failure: a `verify` run found at least one snapshot failing
  its honesty checks (a lying number, provider drift, a silent failure, or
  contract drift), or `--require-live` found a selected provider adapter that
  did not return a fresh accepted read or selected no adapter.
- `69` unavailable: the named provider (`check`), or the whole fleet (piped
  `top`), has no usable quota at the moment. `check` also uses this code when a
  known provider adapter returns no current row, or for provider-drift evidence
  because last-trusted headroom is not current capacity.
- `74` I/O failure: an explicitly requested `update` could not complete release
  discovery, start or finish its packaged installer, or verify the installed
  version.

For metered providers, `available` means more than the practical spent floor is
left. Quotabot treats 1.5% or less remaining headroom as unavailable so
near-zero provider reads that round to `1% free` do not route work into an
already exhausted cap.

Exit 69 means the named provider has no usable capacity from current evidence.
Do not use a bare shell `||` as a spent-only branch unless the script separately
handles exit 64, because invalid, filtered, and missing account targets are
usage errors rather than quota exhaustion.

`check` resolves the named built-in provider before I/O and invokes no unrelated
built-in adapter. Add `--account=EXACT_ACCOUNT` to select one returned account;
without it, the best current account wins deterministically. The human line
names that account when several match and appends one concise provenance label
such as `(authoritative)` or `(this-machine fallback)`. Its JSON form emits the
exact `source_class`, matched-account count, selection mode, evidence capture
time and age, simulation origin, live-read result, bounded degraded transport
detail, and scoped `runtime_access`. The normalized source label is not another
freshness state: `cached` and `provider drift` can apply independently.

### Models, calibration, and risk

`quotabot models` lists models for providers represented in the current registry,
ordered by routability. Within a provider that has a quota window or a local
inventory, known entries can retain explicit `available: false` state when their
budget is unavailable. A non-local provider with no quota windows is omitted, so
absence can still mean that its snapshot or catalog entry is unavailable. Each
row carries the budget that gates it
(headroom, window, reset), capability hints (context window, tools, vision,
reasoning), and the provider's own tier (light/standard/flagship). Local-runtime
models are read live; cloud capability hints come from a refreshable catalog.
Human `models` and
task-profiled `suggest` rows label live versus cached reads, spend class, real
account identity when the provider exposes one, source class, and capture age;
JSON carries `source_class` and `local_readiness` (`loaded` or `cold`).
Version 0.11.8 adds `loaded_state_known`; version 0.11.7 does not emit it.
Its normalized outputs expose readiness only when load state is known.
Failed or incomplete load metadata stays unknown in its model detail and
cannot satisfy `--min-context` or establish a memory-fit estimate. General
inventory advice remains available; it does not claim a model is cold.
Concrete model suggestions prefer loaded
local models before installed-but-cold local models when both meet the requested
profile. Cold on-device models then rank by passive `hardware_fit`:
`comfortable`, `tight`, `unknown`, then `constrained`. The human provenance tag
shows that state (plus estimated memory and target context when KV-cache fit is
active), while JSON includes `hardware_fit_estimate_basis`
(`weights_and_kv_cache` or `size_only`), `hardware_fit_context_tokens`,
estimated bytes, chosen RAM or GPU pool, current and total capacity, and
observation time. When Ollama architecture KV metadata and a context target are
present, the estimate sums installed weights, F16 KV cache at the target
context, and 64 MiB runtime overhead; otherwise it adds a conservative runtime
reserve to installed size. It never loads a model or runs a
performance probe, never turns a reachable model unavailable, and may be
conservative when a runtime can split a model across RAM and VRAM.

Filter to what a task needs with a coarse `--task=simple|standard|hard|reasoning` profile (`complex` is accepted as an alias of `hard`) or
explicit flags: `--min-context=200k`, `--require-tools`, `--require-vision`,
`--require-reasoning`, `--tier-floor=standard`, `--tier-ceiling=standard`. quotabot
never sees the task; you supply the requirements, and it returns the models that
meet them with budget. Local models are filtered on the capabilities their own
runtime declares, so `--require-tools --budget=local` returns the on-device
models the runtime says can call tools. Ollama models with an explicit
`thinking` declaration can satisfy `--require-reasoning --budget=local` or
`--task=reasoning --budget=local`. This is declared capability, not a model
quality score; it cannot override context, embedding, freshness, or spend gates.
Ollama reads that `thinking` declaration from `POST /api/show`. Its published
`GET /api/tags` summary, rechecked 2026-11-17, does not establish capabilities.
LM Studio reasoning is not admitted. Rechecked the same day, its model list
still has no producer-device field, so `capabilities.reasoning` does not
satisfy `--require-reasoning`. A model whose `type` is `decision` stays listed
and is excluded from generation routes.
A capability the runtime never declared
is never assumed, so a runtime that publishes only model names has nothing a
capability filter can admit. A tier floor still excludes local models, whose
tier is unknown, so `--task=hard` continues to prefer a cloud model. A model the
runtime declares as an embedding model is listed with an `embedding` label but
is never suggested as a route, since it cannot serve a generation request. A
stated decision type is a non-text deployment. A runtime that states no kind
keeps its models routable. The same filters are arguments on the MCP `list_models`
tool. Tiers are the providers' own product tiers, not a quotabot quality ranking.
`quotabot models` and MCP `list_models` default to `budget=any` for inspection.
Concrete CLI suggestions and MCP `suggest_model` default to `budget=quota`, which
allows on-device local runtimes plus measured built-in quota plans while
excluding self-reported, credit-backed, and paid API candidates. Add
`--budget=local` for a hard cap to models classified as local-runtime. Pass
`--budget=any` explicitly on a concrete suggestion to admit unrestricted catalog
entries; its reason states when included quota is not proven. `quota` is not permission to use
request-metered paid APIs; those remain blocked by the LiteLLM guardrails unless
explicitly enabled in that integration. Providers that expose availability but
no measured quota windows, such as NVIDIA NIM trial access, stay visible in
status views but do not become `models` candidates. If a provider model is only
temporarily included in a plan, quotabot marks it quota-backed only until the
documented cutoff; after that point `--budget=quota` excludes it rather than
drifting into credit-backed usage.
Fable 5 and 5.1 have no temporary catalog cutoff. Beginning July 20, 2026,
Anthropic says they use up to 50% of the regular shared weekly limit for Max,
Team Premium, and premium legacy seat-based Enterprise; Pro, Team Standard,
Enterprise Standard, and usage-based Enterprise use pay-as-you-go credits. That
dated policy does not reveal a current balance. quotabot admits Fable as
quota-backed only when the provider response contains a current scoped Fable row
and current provider metadata from `/api/oauth/usage` or the same-credential
companion `/api/oauth/profile` read, captured on or after July 20, 2026 UTC,
confirms a supported exact entitlement. Max and Team Premium are supported
today; generic Enterprise remains fail-closed because the profile metadata does
not reliably distinguish premium from standard. The profile call is zero-token
metadata, not a model request. Before that effective boundary, the row remains
available for inspection but included quota is not proven.
The Max or Team Premium label in a local Claude credential can outlive a plan
change, so it is exposed as host-credential provenance but never proves included
spend. Positive included-quota and credit-backed labels both require current
provider plan metadata from one of those two provider reads. Valid profile
account and optional organization IDs are irreversibly hashed for live
subscription-pool deduplication; the raw IDs are not stored or output. When
several credential reads succeed but any pool identity is unknown, only one
success remains routable. A successful profile identity becomes the stable
opaque account key used by cache, drift, leases, and routing. The credential
fingerprint remains the fail-closed account-key fallback when profile identity
is unavailable. Pro, Team Standard, host-label-only, and plan-unknown Fable
rows stay visible under `--budget=any` but are excluded from `--budget=quota`. Doctor and
the desktop scoped row say `included quota`, `credit-backed availability`, or
`included quota not proven`. The effective budget uses the tighter of the
scoped row and the shared Claude window, and Fable exhaustion never blocks
unrelated Claude models. See Anthropic's
[July 17 announcement](https://x.com/claudeai/status/2078302415804379218).
Codex `additional_rate_limits` are also sparse overlays. A named pool such as
GPT-5.3-Codex-Spark is preserved as model quota evidence. When the matching model
is represented in the catalog, it must have current scoped evidence and is gated
by the tighter of that pool and the shared Codex window; ordinary unmatched
Codex models keep using the shared account budget.
Ollama can expose cloud-offloaded models through its local daemon with a `-cloud`
tag suffix, such as `qwen3-coder:480b-cloud`. Lemonade can expose configured
cloud-provider routes with `recipe: "cloud"`. quotabot flags both forms
`cloud_offloaded` and excludes them from `--budget=local` and free budgets. They
stay listed only under `--budget=any` and never prove local-only or free
execution. Lemonade `rocmfpx`, `halogen`, and `gufo` are local container
recipes. A complete composite that uses them stays eligible, with
`execution_location: unknown`. That container format is not an on-device claim.
An Ollama alias can also declare an upstream without a `-cloud` suffix.
`upstream_routing: "declared"` identifies that configuration without claiming
the destination is public cloud, paid, or free. It is inspectable under `any`
but excluded from local and quota advice. An unresolved upstream declaration
remains unavailable for every budget. Its reported loaded state does not prove
local readiness, and the model detail explains why host fit is unavailable.
Local models also publish `execution_location`. `remote` repeats a cloud or
upstream veto. `unknown` keeps the loopback safety net and is not an on-device
claim. Loaded state, localhost, and a host GPU counter do not change it.
For a task-profiled `suggest`, add `--use-expiring-quota` when you explicitly
want soon-resetting included quota to beat a local model. The signal is bounded:
it uses only local burn analytics, only measured quota-backed providers, and only
when at least 35 percent of included quota is projected to expire unused within
24 hours. When a provider exposes account identity, burn history is scoped to
that provider/account pair; legacy provider-only history is used only for an
unambiguous single-account snapshot. MCP `suggest_model` exposes the same policy
as `use_expiring_quota: true`.

For one-off provider avoidance, add `--exclude=codex,grok` to quota-reading CLI
commands (`status`, `doctor`, `json`, `check`, `top`, `watch`, `stats`,
`report`, `calibration`, `models`, `verify`, or `suggest`). The filter applies after
`--profile`, so you can temporarily ignore a provider without changing named
profiles. MCP routing and model tools accept the same idea as
`exclude: ["codex", "grok"]`, and the loopback HTTP server supports
`GET /suggest?exclude=codex,grok`.

To express a preferred order among providers, add `--prefer=codex,claude` to
`suggest` (most-preferred first). The preference applies only among candidates
that are already viable - available and above the comfort threshold - so it can
never revive an unavailable, spent, or spend-blocked route; it just breaks the
choice among options already worth picking, and the reason then reads "first by
your preference". Unlike `--exclude`, which removes providers, `--prefer` only
reorders. The preference also persists per profile as `preference_order` in the
profile JSON; an explicit `--prefer` overrides the active profile's saved order
for that run. MCP `suggest_provider` and `decide_now` apply the same saved
`preference_order` when you pass `profile`, so CLI and agent paths agree.
The saved order also governs the recommendation shown by human `doctor`,
`top`, `watch`, and `report` surfaces, so selecting a profile does not silently
change meaning between interactive and automated views.
For cost-sensitive dispatch, `quotabot suggest --local-first` keeps the normal
provider ranking visible but recommends a local runtime before subscription quota
when one is available. MCP `suggest_provider` and `decide_now` accept
`local_first: true`; the loopback HTTP equivalent is
`GET /suggest?local_first=true`.
To preserve a low included-quota reserve without forcing local execution from the
start, use `quotabot suggest --quota-stretch`. Fresh measured included quota stays
ahead of local capacity at or above 25 percent effective headroom; immediately
below that boundary a reachable on-device runtime can win. A loaded runtime wins
before an otherwise equivalent cold runtime. `--stretch-threshold=N` accepts an
explicit reserve from 20 through 50. MCP uses `quota_stretch: true` plus optional
`quota_stretch_threshold_percent`; loopback HTTP uses
`GET /suggest?quota_stretch=true` plus the same optional threshold query field.
`local_first` and `quota_stretch` are mutually exclusive on public transports.
Manual, non-quota metered, stale, drifted, and cloud-offloaded candidates cannot
satisfy quota stretch. If no on-device runtime is available, the policy fails
soft to the best usable measured included-quota route below the reserve.
Provider-route suggestions use an agentic-coding floor by default. When a caller
still wants a provider-level answer for a different task, pass explicit route
context: `quotabot suggest --provider-route --task=simple`, MCP
`suggest_provider`/`decide_now` arguments such as `{"task": "simple"}` or
`{"require_vision": true}`, or loopback HTTP
`GET /suggest?task=simple`. The provider route then gates providers by that
caller-supplied model requirement instead of the default floor while still
returning `quotabot.suggest.v1`, not a concrete model pick.
The human `quotabot suggest` view labels each candidate with live/cached state,
provider-drift state, source class, spend class, account identity when it is a
real account, and capture age, so a route is never just a bare provider name.
Machine-readable provider and model candidates carry `source_class`, and carry
`drift_reason` and `drift_observed_at` when
their budget evidence was rejected; those candidates are unavailable.
When a caller has its own relative cost policy, provider suggestions also accept
explicit cost penalties such as `quotabot suggest --cost-penalty=codex:2`.
MCP uses `cost_penalties: {"codex": 2}` and optional `cost_weight`, while
loopback HTTP uses `GET /suggest?cost_penalty=codex:2`. These numbers are
caller-supplied penalty units, not prices inferred by quotabot; they never enable
request-metered paid API routes.

### Routing intent matrix

| Intent | CLI trigger | Output | Default ordering | Spend envelope |
|---|---|---|---|---|
| Choose a provider | `suggest` | provider recommendation and ranked alternatives | measured subscription runway, then reachable local fallback | does not enable catalogued paid API routes |
| Prefer local execution | `suggest --local-first` | provider recommendation and ranked alternatives | reachable local runtime before subscriptions | does not enable catalogued paid API routes; cloud-offloaded Ollama and Lemonade models stay out of local and free budgets |
| Preserve a low included-quota reserve | `suggest --quota-stretch` | provider recommendation and ranked alternatives | fresh measured included quota at or above 25 percent effective headroom, then loaded and cold on-device runtimes | threshold override is bounded from 20 through 50; manual, paid, stale, drifted, and cloud-offloaded candidates cannot satisfy the policy |
| Inspect model candidates | `models` | matching entries represented by the current snapshot and catalog | most routable first; known unavailable entries remain explicit within represented providers | defaults to unrestricted `any` for inspection; `quota_backed` stays explicit |
| Choose one model | `suggest --task=PROFILE` or capability flags | concrete model recommendation | available first; on-device local runtime, loaded, lighter provider tier, then headroom | defaults to safe `quota`; `--use-expiring-quota` may let measured included quota beat local |
| Require local-runtime classification | add `--budget=local` to a model command | filtered list or concrete model | local readiness, loaded before cold when otherwise equivalent | excludes catalogued cloud, manual, and cloud-offloaded Ollama or Lemonade entries |
| Restrict a listing to quota-plan and runtime classes | add `--budget=quota` to `models` | filtered list | local-runtime entries plus measured included quota | excludes catalogued manual, status-only, credit-backed, and paid API classes; cloud-offloaded local-daemon models stay out of local and free budgets |
| Opt into unrestricted model selection | add `--budget=any` to a model suggestion | concrete model recommendation | normal model ranking across all represented spend classes | may include credit-backed or paid catalog entries; the reason warns when included quota is not proven |
| Keep model requirements but return a provider | add `--provider-route` | `quotabot.suggest.v1` provider result | provider ranking after the caller-supplied capability gate | does not enable catalogued paid API routes; cloud-offloaded local-daemon models stay out of local and free budgets |

MCP `suggest_provider`, `list_models`, and `suggest_model` expose the same
policies through explicit arguments. The plain loopback HTTP surface exposes the
provider subset only. Budget policy constrains eligibility; it does not grant
permission to spend.

For catalog maintenance, run the audit tool from the collector package:

```bash
cd collector
dart run bin/catalog_audit.dart --json
```

It calls provider-owned model-list endpoints only when the matching API key is in
the environment (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `XAI_API_KEY`, or
`GEMINI_API_KEY` / `GOOGLE_API_KEY`) and otherwise marks that provider skipped.
The output is a diff of model ids only; capability fields stay curated. Add
`--fail-on-drift` or `--fail-on-error` when using it as a maintenance CI gate.
The repository's Currency workflow runs the drift, catalog, and no-surprise
endpoint tests plus this audit daily and on manual dispatch, with read-only
repository permissions. Set the same optional secrets in GitHub Actions when you
want the hosted gate to check live provider catalogs; unconfigured providers
continue to skip without making a network call. Hosted runs use `--summary` so
logs expose counts and status without publishing account-scoped model ids.

`quotabot calibration` grades quotabot's own strand predictions against your
recorded history and reports a Brier score, expected calibration error, and a
reliability diagram. Its calibration-agreement percentage is `1 - ECE`, not the
fraction of individual forecasts that were right, and the text headline waits
for 40 resolved forecasts, at least 5 exhaustion events, and positive Brier
skill over the base rate. JSON retains provisional scores with exact sample
counts. Burn-lookback self-tuning fits on earlier history, leaves a forecast
horizon gap, and must improve on a later 25 percent holdout before it is accepted.

To check how well the lookback choice held up over time, run
`quotabot calibration --json` and read `rolling_origin`. Each entry in
`folds` grades one completed UTC day using a choice made from earlier days.
A positive `brier_improvement` means lower average error than the default
on those same forecasts. A negative value means the default did better.
An empty `folds` list means there is too little eligible history to compare.
The sibling `rolling_origin_policies` section compares paired routing policies
(`balanced`, `balanced_risk_z128`, `quota_stretch`, and `local_first`) across
the same embargoed UTC days on stalls, fallback use, and stranded quota.
This [offline comparison](ROUTING-MATH.md#rolling-evaluation) changes no
settings or routes.

`quotabot report` prints a privacy-safe weekly quota-health Markdown report with
the current recommendation, decision id, evidence source, provider headroom,
reset times, seven-day history
metrics, current sampled-day usable/spent streaks, and a compact sampled-day
calendar where enough local history exists. Calendar markers are ASCII: `#`
heavy use, `*` moderate-high, `+` moderate, `.` light, `!` mixed, and `x`
spent. Reliability rates are conservatively shrunk toward the current fleet
usable rate when a provider/account has thin local history. It also lists the
best local weekday/hour windows with sample counts and, when enough neighboring
history exists, a smoothed free-percent score so a lone quiet hour does not
outrank a supported quiet pattern. Best-time window JSON also includes
`usable_rate`, shrunk `shrunk_usable_rate`, and a reliability-weighted
`scheduling_score`, so sparse quiet cells with spent samples are ranked below
consistently usable windows. Add `--json` for the structured `quotabot.report.v1`
shape. Markdown anonymizes account labels by default while keeping multiple
accounts distinguishable. Add `--include-accounts` only when the local Markdown
must show provider-visible account labels. JSON always keeps exact account
identities for matching and adds the winning account, decision code, decision
id, complete content-blind receipt, capture time and age, machine scope, stale
state, and bounded failure or drift evidence. Review JSON before sharing it. It
is still local metadata only.

The desktop analytics screen also reads optional LiteLLM proxy metrics from
`~/.quotabot/litellm-metrics.jsonl`, the default path used by the shipped
LiteLLM router. It summarizes request attempts, routed attempts, tokens, tracked
cost, spend-class counts, top successfully served models, pipe health,
throttled/failed requests, Retry-After delays, callback latency, and the last
request age. The file is local JSONL only; quotabot reads a bounded tail of it
and never reads prompts, response content, exception messages, or source code.
Recent LiteLLM failures, throttles, and native adapter pipe diagnostics also
feed back into local route ranking as a bounded `pipe_discount_percent`, keyed
by provider/account when available. Raw quota availability stays unchanged; the
discount only helps avoid a route that looks funded but is currently failing.
The router treats request-metered API keys as `spend: paid_api` and skips them
unless `allow_paid_api: true` is set. Use `spend: quota_plan` only for included
quota plans with overages disabled, and set `overages_disabled: true` or
`overages: disabled` so the router can enforce that claim. Managed logical
models fail closed when no safe route exists.

`quotabot suggest --risk=Z` opts into risk-adjusted ranking (the default `Z=0` is
the plain mean): a higher `Z` prefers providers whose recent burn is more certain.
Before ranking, recent burn estimates from thin local histories are conservatively
shrunk within their matching binding window class (short, daily, weekly, or
monthly) when at least three peers exist in that class, so a two-sample spike
does not dominate the route.
The suggestion JSON carries, per candidate, `effective_headroom_percent`,
`source_class`, `runway_hours`, `routing_score`, `confidence`,
`strand_probability`, and, when
  measurable, `projected_waste_percent` plus `waste_boost`, and, when the caller
  supplies a cost policy, `cost_penalty` plus `cost_discount`. Candidates may also
  include `pipe_discount_percent` when recent local LiteLLM or native pipe health
  down-ranks a provider/account, `capability_limited` when no catalog model meets
  the default agentic-coding floor, or `capability_budget_limited` when a capable
  model exists but its model gate has no budget now. A drifted candidate includes
  `drift_reason` and `drift_observed_at`; its last-trusted headroom is diagnostic
  only, or null when a migrated legacy quarantine has no trusted baseline. For a
  `capability_budget_limited` candidate, `resets_at` is the earliest known reset
  of a matching model gate. Top-level provenance includes
  `routing_policy` (`balanced`, `local_first`, or `quota_stretch`),
`quota_stretch_threshold_percent`, `waste_weight`, `waste_threshold_percent`,
`waste_max_hours`, and `cost_weight`. The score is a
confidence-weighted runway index with a modest use-it-or-lose-it multiplier and
an opt-in caller cost discount, so a slower-burning provider can rank ahead of
one with more instantaneous headroom but a much shorter projected runway,
measured included quota near reset can win a close tie before it expires unused,
  recent proxy failures can steer traffic away from a still-funded but unhealthy
  route, the default provider route avoids a provider whose capable model pool is
  exhausted, and a caller can down-rank a provider it knows is more expensive
  without turning quotabot into a spend ledger.

Every provider suggestion also carries `decision_code`, a complete
plain-language `explanation`, and a nested `quotabot.receipt.v1` receipt. The
receipt gives the decision a deterministic id and records the snapshot source
and age, active policy, binding pool, spend classification, raw and effective
headroom, all applied adjustments, confidence reasons, winner qualification,
each alternative's rejection verdict, and the fallback. It is intentionally
content-blind: no task text, prompt, source code, model response, credential, or
exception can enter the receipt. `decide_now` uses the same receipt shape and
stamps it with the cached snapshot source and age.

For `this_machine_fallback` and `passive_local_evidence`, routing multiplies the
normal freshness and sample-adequacy confidence by `0.7`. This provenance factor
does not alter raw or effective headroom. It reflects the narrower observation
scope, not a measured probability that the provider value is correct.

Pass a task profile to `suggest` and it recommends a concrete model instead of a
provider: `quotabot suggest --task=hard` (or any of the `--require-*`/`--tier-*`/
`--min-context`/`--budget` filters) returns an available qualifying model,
preferring local-runtime entries, loaded readiness, the provider-declared lighter
tier, and then headroom. Add `--provider-route` when you want those same
filters to keep provider-level output instead. With `--use-expiring-quota`, a qualifying measured
quota-backed model may outrank local when the reset is soon and the included
quota would otherwise expire unused. The MCP `suggest_model` tool does the same
for agents. For providers that meter individual models or model families,
quotabot uses the matched model gate as the model's headroom rather than
assuming the whole provider account can serve every catalog model.

## Routing over MCP

The collector runs as an MCP server so agents can query quota as a primitive. It
speaks MCP over stdio by default, can opt into MCP Streamable HTTP on loopback,
and exposes nine tools plus two resources:

Version 0.11.13 caps incoming stdio frames at 256 KiB of UTF-8 before each
newline. Overflow closes the connection even for an incomplete frame. The
limit applies per message, not to total connection traffic. The server accepts
MCP `2026-07-28` beside legacy initialization through `2025-11-25`. A
connection that calls `initialize` stays on that legacy path. A request that
carries `2026-07-28` metadata can call tools, read resources, and open
`subscriptions/listen` without a session. Quota list and read results use
private cache scope and a zero TTL. Installed harness clients were not
retested. Schema-invalid tool arguments return a tool result with
`isError: true` before the handler performs work.

- `list_quotas` - the full normalized snapshot for every provider.
- `provider_with_most_headroom` - the account with the most remaining budget.
- `suggest_provider` - the provider to route the next request to, with ranked
  alternatives and a local fallback when subscriptions are low. Pass
  `local_first: true` to prefer a local runtime before subscription quota. Pass
  `quota_stretch: true` to preserve the default 25 percent included-quota
  reserve, and optionally set `quota_stretch_threshold_percent` from 20 through
  50. Pass `cost_penalties` only when the caller already has an explicit cost
  policy.
- `decide_now` - the same routing decision from the latest cached snapshot,
  with explicit snapshot source, age, and whole-snapshot staleness scope after
  any profile, account, and exclude filters. It never forces a live collect and
  accepts the same `local_first`, `quota_stretch`, threshold, and explicit cost
  policies. Ranked candidates carry their own provider-level stale flags.
- `reserve_provider` - create a short local quota lease for a cloud provider
  before dispatching parallel work, reducing later effective headroom.
- `renew_lease` - extend an active local routing lease's TTL while keeping its
  provider, account, weight, and client unchanged.
- `release_provider` - idempotently release a local routing lease when the
  caller finishes or abandons the dispatch.
- `check_provider_availability` - whether a named provider is usable now, plus
  the plain live-read failure when it is showing stale last-known evidence.
- `list_models` - matching models (cloud + local) for providers represented in
  the current registry, ordered by routability with explicit availability,
  gating budget, and capability hints.
- `suggest_model` - one concrete model that meets the supplied capability filter
  and has budget. Add `use_expiring_quota: true` to let soon-resetting included
  quota outrank local capacity when projected waste is high.
- Resource `quotas://current` - the same unfiltered live snapshot.
- Resource `quotas://alerts` - the last MCP quota alerts fired by the
  subscription loop.

Snapshot-backed read, routing, reservation, and model tools accept an optional
`profile` argument to filter the snapshot through a local named profile before
routing or model selection, an optional exact `account` argument to route inside
one account after profile filtering, and an `exclude` provider-id list for
one-request routing decisions after profile and account filtering.
`check_provider_availability` answers for one named provider and accepts
`profile` plus `account`, not `exclude`. Missing profiles or malformed
exclusions fail soft: the tool returns a structured `error` field with an empty
provider list instead of throwing. Resources remain unfiltered snapshots for
clients that only consume MCP resources.

`suggest_provider` and `decide_now` include active local leases in the response
and expose each candidate's `lease_discount_percent` when a concurrent caller has
reserved the same provider/account. `reserve_provider` selects its target from a
live metadata collection, which may contact provider quota endpoints, refresh
local cache or OAuth state, and perform Antigravity onboarding; the resulting
lease write is local. `renew_lease` and `release_provider` only update the
local lease ledger.
Neither operation calls a model, reads prompts, or enters the request data path.
Both routing responses include `routing_policy` and
`quota_stretch_threshold_percent`, so clients can verify whether a decision used
the default `balanced` mode, opt-in `local_first`, or opt-in `quota_stretch` and
its exact reserve.

MCP clients can subscribe to `quotas://alerts` with standard
`resources/subscribe`. The MCP subscription loop fires on amber and red
crossings. `quotabot watch` defaults to red only unless you pass a waste
threshold. When an alert fires, the server sends
`notifications/resources/updated` for `quotas://alerts`, and the client can read
that resource to get `quotabot.alerts.v1` with the fired `quotabot.alert.v1`
metadata. Subscribing to `quotas://current` sends resource-updated notifications
after live subscription-loop reads.

Run the built-in MCP server over stdio with `quotabot mcp` (add
`--full-schemas` for verbose tool descriptions, or run from source with
`dart run bin/mcp_server.dart` inside `collector/`):

```bash
quotabot mcp
```

Run MCP Streamable HTTP only when a client cannot use stdio:

```bash
export QUOTABOT_MCP_TOKEN="$(python -c 'import secrets; print(secrets.token_urlsafe(32))')"
quotabot mcp --http --port 8722 --path /mcp --token-env QUOTABOT_MCP_TOKEN
```

The HTTP transport binds only to `localhost`, `127.0.0.1`, or `::1`, enables
DNS-rebinding host/origin checks, rejects batch JSON-RPC payloads, and uses the
same tool/resource factory as stdio. `--token-file PATH`, `--token-env NAME`, or
`--token TOKEN` is required, and the resolved token must contain at least 32
and at most 4096 characters. Token files are limited to 4 KiB and must be
regular files. Linux rejects group or other permission bits; Windows applies a
checked owner-only DACL and macOS removes extended ACL entries before the read.
Prefer a local owner-only token file for normal use. A literal
`--token TOKEN` can be exposed through shell history or process inspection, so
reserve it for ephemeral local testing. POST bodies must declare `Content-Length`
and cannot exceed 256 KiB; the supported MCP clients do this automatically. The
server rejects missing credentials before reading the body, applies a 15-second
body deadline, admits at most 128 concurrent requests, and retains at most 64
active sessions. Early rejections flush and close incomplete request bodies
without waiting for the sender. The endpoint is MCP Streamable HTTP, not the
plain JSON endpoint below.

See [AGENT-GUIDE.md](AGENT-GUIDE.md) for the routing contract and a decision recipe,
`collector/bin/example_routing_agent.dart` for a Dart routing example, and
[../integrations/mcp_clients/](../integrations/mcp_clients/) for Python and
TypeScript MCP client snippets covering stdio and Streamable HTTP.

## Local HTTP endpoint

An optional loopback server for non-MCP consumers:

```bash
cd collector
dart run bin/local_server.dart [port]   # defaults to 8721
```

`GET /` returns the snapshot as JSON. `GET /?exclude=codex,grok` omits those
providers from the snapshot; unknown query parameters are rejected. `GET
/suggest` returns the routing recommendation,
`GET /suggest?exclude=codex,grok` ignores those providers for that
recommendation, `GET /suggest?local_first=true` prefers local capacity,
`GET /suggest?quota_stretch=true` preserves the default 25 percent
included-quota reserve, and
`GET /suggest?quota_stretch=true&quota_stretch_threshold_percent=30` selects an
explicit bounded reserve. `GET /suggest?cost_penalty=codex:2` applies an
explicit caller cost penalty.
The server also exposes authenticated `POST /leases/reserve`,
`POST /leases/renew`, and `POST /leases/release` for the bundled LiteLLM router. Startup creates a stable
owner-only bearer token under the local quotabot HTTP directory; the token is
never printed or returned. Mutation bodies are capped at 32 KiB of quota target
metadata, use one 15-second wall-clock read deadline, and never contain prompts
or code. Errors decided before body parsing flush and close without waiting for
an unread sender, and read endpoints reject request bodies. Read
endpoints remain unauthenticated, but replace email-shaped account labels with
stable keyed pseudonyms. Supplying the owner-only bearer token on a read returns
exact labels for local integrations that need account-specific routing. The
bundled LiteLLM integration first requests a nonce proof at `GET /auth/prove`
and verifies it against the exact loopback peer. It sends the bearer only on
that same connection, after proof, so a different process that bound the
configured port cannot receive the credential.

Browser requests must use a loopback `Origin`. When a browser omits `Origin`,
Fetch Metadata rejects same-site and cross-site subresource requests before any
provider collection. Normal non-browser clients that send no Fetch Metadata and
explicit user-activated top-level navigations remain supported.

The server binds to loopback and spends zero usage tokens. Snapshots can still
include bounded non-email account identifiers, so treat the port as trusted
local metadata: run it only on a machine whose local processes you trust, and
stop it when it is not needed.

## Demo mode

Launch the widget with `QUOTABOT_DEMO=1` to populate it with synthetic,
account-free data covering every supported service. Nothing real is read and no
provider is contacted; it is meant for previews and screenshots.
