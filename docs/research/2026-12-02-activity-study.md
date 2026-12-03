# Reading daily activity beside the next route

December 2, 2026. The [feature and account comparison](2026-12-01-omarchy-activity.md)
describes stable Omarchy 4.5 and the activity commands shipped in quotabot
0.11.21. This follow-up covers changes in the preview and evidence for the
three open issues.

## Omarchy 4.6 RC3

RC3 arrived on December 2. The token aggregation and Claude, Codex and Grok
summary producers match RC2. Its account warning now follows the fullest
displayed window. A model tick attached to a general row can be exhausted
while the general row remains healthy. A scoped window displayed on its own
can still trigger the 90% warning. Preserve that distinction when comparing
the account card with availability for a particular model.
[Window fixtures](https://github.com/omacom/omarchy/blob/68a637db93ab5bdfcb839bff3005814445533ab4/test/shell.d/agents-panel-test.sh#L108-L125)
and [version comparison](https://github.com/omacom/omarchy/compare/c3bc97e5a35245fc57e81048227e214a1ca64ee5...68a637db93ab5bdfcb839bff3005814445533ab4).

RC3 also uses a model's explicit host RAM requirement when checking free
system memory for installation, exposes the remove control to keyboard
navigation and offers to launch the renewed account when it is selected.
The first change matters for discrete GPUs. The test includes a model
requiring 23.3 GiB of GPU memory and 4 GiB of host RAM on a machine with
12 GiB of RAM free.
[Memory fixtures](https://github.com/omacom/omarchy/blob/68a637db93ab5bdfcb839bff3005814445533ab4/test/shell.d/agents-panel-test.sh#L331-L355),
[keyboard controls](https://github.com/omacom/omarchy/commit/63ec59696e3ea1a643d84712dddc97b6a1c22767)
and [account notifications](https://github.com/omacom/omarchy/commit/a900c1f706e4b87bc901044e5e15c02fd521e720).

## Desktop evaluation

The candidate keeps the route, remaining percentage and binding reset in
view before anyone opens activity. Its optional table gives each producer
and scope a column on the same seven local dates. When text needs more
space, date groups repeat the provider and scope with each value. Missing
and reported-zero values have distinct labels. A source timestamp and
the reason for omitting an older capture appear above the figures.

The [standalone study](../../app/tool/activity_study.dart) has a synthetic
route and calls the CLI's activity projection on generated temporary records
on first disclosure. Reopening reuses the result. No quota refresh, login
or provider request is part of this entry point. The fixture includes a
month boundary, an omitted date, a reported zero, an eight-digit count,
machine and account scope and a previous-day source. The
[widget tests](../../app/test/activity_study_test.dart) check the projection,
lazy read, answer flow and keyboard focus. The installed app continues to
open its ordinary dashboard.

### What ran on Linux

Built the alternate entry point with Flutter 3.50.0 and Dart 3.14.0.
In a 1280 x 720 native GTK window on an isolated X11 display, keyboard
input completed both tasks at 100%, 150% and 200% text. Return opened
the table, Escape closed it, and Tab reached the answer field again.
At 100% the seven rows fit together. At 200% Page Down reached the
missing account value with its date, source and scope visible. The large
count and reported zero remained legible. The result screen scored both
answers correctly on each run. Scripted timings include automation waits
and supply no human first-answer measurements.

The earlier [Sway test of the released panel](https://github.com/blisspixel/quotabot/issues/245#issuecomment-7333977636)
left it open after Escape at 150%. On December 2 the 0.11.21 widget ran
on a separate 1280 x 720 virtual output owned by nested Hyprland 0.56.2-4.
It used Omarchy 4.5.0-3's installed KeyboardPanel and bar facade, a synthetic
display record and a virtual keyboard attached before each open. A separate
window received Escape at each scale. At Qt scales 100% and 150%, Escape
dismissed the widget twice at each scale. Its open state and screen captures
agreed, with the percentage still visible in the bar. Physical keyboard
behavior and first-use human times for the desktop trial remain unmeasured.
[Hyprland results](https://github.com/blisspixel/quotabot/issues/245#issuecomment-7362680631).

### Run a first-use session

Use the [pinned desktop build tools](../BUILDING.md). From `app/`, run the
following on Linux. The ordinary release target remains `lib/main.dart`.

```sh
flutter pub get --enforce-lockfile
CXXFLAGS=-Wno-error=deprecated-declarations flutter build linux --release --no-pub -t tool/activity_study.dart
build/linux/x64/release/bundle/quotabot
```

For a reproducible large-text trial, append `--text-scale=1.5` or
`--text-scale=2` to the last command. With no override, the study uses the
system's text scale. Ask a first-time participant to select **Start study**
and answer the two questions without coaching. Each timer starts after the
question's first frame and ends on the first submitted nonempty answer.
Restarting repeats the questions, so record repeated exposures separately.

Record platform, input method, scale, first exposure, the two elapsed times,
correctness and any point where the participant lost their place. The result
screen reports only elapsed milliseconds and correctness. No answers are
saved. Enter observations in [#245](https://github.com/blisspixel/quotabot/issues/245).
Use them to decide whether locating the count is worth the additional
navigation and whether people can still find the next route easily.
This single-layout trial measures absolute time. A claim of improvement
over the current dashboard would require a comparable baseline.

## Verifying portable account dates

The released Linux CLI returned the same seven provider dates, counts and
producer timestamp with the process timezone set to Pacific/Kiritimati and
Pacific/Pago_Pago. Neither timezone setting establishes where the provider
rolls over its day.

The Codex desktop Profile daily view in Linux builds 26.1120.50957 and
26.1123.92249 uses compact numbers and can render an absent day as zero.
A positive unabbreviated English tooltip from 1 through 999 permits an
exact display comparison. No current bucket on this Linux account met that
condition. Even matching two views of the same service only checks the
presentation. The source formats a supplied date in UTC. The service
does not declare its aggregation timezone.
[Profile documentation](https://learn.chatgpt.com/docs/reference/settings#profile)
and [desktop package versions](https://github.com/omacom/omarchy-pkgs/blob/8893a8411960a7b4565cd21468028e4e8d34e7eb/pkgbuilds/openai-codex-desktop/PKGBUILD#L66-L84).

For independent evidence, observe one naturally occurring Codex CLI session
on an otherwise idle account within one provider date. Capture the account
bucket before and after it settles. The CLI exit total excludes cached
input. Add its separately displayed cached input once for the inclusive
comparison. Record versions, elapsed interval, agreement and any ambiguity.
Exclude forks, resumed sessions and concurrent traffic from this check.
Signed-in Windows and macOS observations and the provider boundary are still
open in [#243](https://github.com/blisspixel/quotabot/issues/243).
[Exact CLI formatting](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/tui/src/token_usage.rs#L78-L103).

## Measured local model advice

At fitr revision `cb75d1d`, the retonr export carries a device fingerprint
and device key but lacks an artifact digest and measurement time. The
decision evaluation carries the task and artifact without expiry or a
privacy-preserving device match. The role status has a selection expiry,
runtime and local paths. Combining those records cannot establish the age
and ownership of a single measurement.

The smallest useful first case is one reasoning measurement for an exact
Ollama artifact, with independently matchable runtime and device evidence.
Quotabot currently uses the Ollama artifact digest in its metadata cache and
does not expose it on the normalized model. A producer contract and matching
positive fixture would make [#238](https://github.com/blisspixel/quotabot/issues/238)
implementable. A measured ranking must still pass all existing eligibility
gates. [fitr export](https://github.com/blisspixel/fitr/blob/cb75d1d07aa6a57768be348034c3f8d0701b7ece/internal/retonr/evidence.go#L28-L53),
[decision types](https://github.com/blisspixel/fitr/blob/cb75d1d07aa6a57768be348034c3f8d0701b7ece/internal/decision/types.go)
and [role status](https://github.com/blisspixel/fitr/blob/cb75d1d07aa6a57768be348034c3f8d0701b7ece/internal/role/lifecycle.go#L42-L86).
