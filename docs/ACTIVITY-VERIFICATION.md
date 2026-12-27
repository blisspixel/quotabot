# Compare account activity across a provider date change

This field check supports [#243](https://github.com/blisspixel/quotabot/issues/243).
It needs a signed-in, file-backed Codex account on native macOS. Use one
account throughout. Record the OS, CLI and provider app versions, the
observation interval and whether the provider display was exact. Skip the
check if the login is unavailable. Never copy credentials or transcripts.

From a source checkout with Python 3.11 or later, keep the reports in memory.
Use a private shell with command tracing disabled. Make the first observation
before a suspected change and the second afterward. Each explicit
`activity` command makes one account metadata read. Do not poll or send
a prompt to create activity.

```sh
before=$(quotabot activity --codex-account --json)
# Wait for the next provider date on the same account.
after=$(quotabot activity --codex-account --json)
printf '%s\n%s\n' "$before" "$after" | python3 tools/check_activity_evidence.py
```

The checker reads standard input only. It requires two complete reports
with increasing capture and provider timestamps, consecutive seven-date
series and exact weekly sums. It checks whether the latest date advanced
by one and flags revisions to older shared dates. The last previously
open date can still change. A date advance brackets a change in reported
coverage. Service lag or a missing day can obscure the actual boundary.
Do not infer a timezone or an exact reset time from this alone.

## Independent comparison

Use an exact positive count displayed separately by the provider for the
same account, date and second report's stats timestamp. Abbreviated
numbers, a missing day displayed as zero, a second copy of the report,
or a display with no comparable timestamp cannot establish agreement.
If no suitable value exists, leave the independent comparison open.

For an exact reading, run the following in the same shell. Paste one line
in the shape below at the read prompt using your independent observation.
The example is synthetic. Do not enter the value as a shell command.

```json
{"scope":"account","date_basis":"provider_date","stats_as_of":"2027-01-01T15:00:00Z","date":"2026-12-31","tokens":42}
```

```sh
IFS= read -r reference
printf '%s\n%s\n%s\n' "$before" "$after" "$reference" | python3 tools/check_activity_evidence.py
unset before after reference
```

Exit 2 means incomparable inputs. Exit 1 means an older date changed or
the reference disagreed. Exit 0 means supplied checks passed. A null
`reference_matches` leaves independent agreement untested. The checker cannot
establish platform, account continuity or source independence on its own.
Share only the bounded result, platform and versions, observation method
and remaining uncertainty. Keep raw dates, counts and identities private.
