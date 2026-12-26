import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/drift.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/provider_ids.dart';
import 'package:test/test.dart';

const _now = 1782000000;

ProviderQuota _q(
  String id,
  List<QuotaWindow> windows, {
  bool stale = false,
  ProviderQuotaKind kind = ProviderQuotaKind.subscription,
  String? source,
  ProviderSourceClass? sourceClass,
  int asOf = _now,
  bool? perMachine,
  String? pipeHealth,
  int? retryAfterSeconds,
  String? suspect,
  String? driftReason,
  int? driftObservedAt,
}) =>
    ProviderQuota(
      provider: id,
      displayName: id,
      account: 'a',
      asOf: asOf,
      windows: windows,
      stale: stale,
      kind: kind,
      source: source,
      sourceClass: sourceClass,
      perMachine:
          perMachine ?? const {'cursor', 'windsurf', 'kiro'}.contains(id),
      pipeHealth: pipeHealth,
      retryAfterSeconds: retryAfterSeconds,
      suspect: suspect,
      driftReason: driftReason,
      driftObservedAt: driftObservedAt,
    );

// A local runtime carries no quota windows. Availability also requires at least
// one represented model that executes on-device.
ProviderQuota _local(
  String id, {
  List<ModelInfo> models = const [ModelInfo(id: 'local-model', local: true)],
  String? error,
}) =>
    ProviderQuota(
      provider: id,
      displayName: id,
      account: 'local',
      asOf: _now,
      kind: ProviderQuotaKind.local,
      models: models,
      error: error,
    );

void main() {
  test('a long Antigravity table names usage the account window omitted', () {
    final quota = ProviderQuota(
      provider: 'antigravity',
      displayName: 'Antigravity',
      account: 'a',
      asOf: _now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 0, resetsAt: _now + 86400),
      ],
      modelQuotas: [
        for (var i = 0; i < 11; i++)
          ModelQuota(
            model: 'gemini-$i',
            usedPercent: 85,
            resetsAt: _now + 86400,
          ),
      ],
    );
    expect(
      crowdedModelUsageGlance(quota, _now),
      '11 models are about 85% used, tighter than the account window',
    );
    expect(disagreementModelQuotas(quota, _now), isEmpty);
  });

  group('disagreementModelQuotas', () {
    ProviderQuota split({
      required List<ModelQuota> modelQuotas,
      double accountUsed = 100,
    }) =>
        ProviderQuota(
          provider: 'antigravity',
          displayName: 'Antigravity',
          account: 'a',
          asOf: _now,
          windows: [
            QuotaWindow(
              label: '5h',
              usedPercent: 0,
              resetsAt: _now + 3 * 3600,
            ),
            QuotaWindow(
              label: 'weekly',
              usedPercent: accountUsed,
              resetsAt: _now + 5 * 86400,
            ),
          ],
          modelQuotas: modelQuotas,
        );

    const gemini = ModelQuota(
      model: 'Gemini Models',
      usedPercent: 100,
      resetsAt: _now + 5 * 86400,
      windowLabel: 'weekly',
    );
    const claude = ModelQuota(
      model: 'Claude and GPT models',
      usedPercent: 0,
      resetsAt: _now + 6 * 86400,
      windowLabel: 'weekly',
    );

    test('shows both spent pools when they reopen at different times', () {
      final quota = split(modelQuotas: const [
        gemini,
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 100,
          resetsAt: _now + 3600,
          windowLabel: '5h',
        )
      ]);
      final rows = disagreementModelQuotas(quota, _now);
      expect(rows, hasLength(2));
      expect(
          disagreementPoolSummary(rows,
              spentReset: (reset) => '${reset - _now}s'),
          'Claude and GPT models 5h: spent (3600s); Gemini Models weekly: spent (432000s)');
    });

    test('names a short split and hides a single row or a long table', () {
      final quota = split(modelQuotas: const [claude, gemini]);
      final rows = disagreementModelQuotas(quota, _now);
      expect(rows.map((row) => row.model).toList(), [
        'Gemini Models',
        'Claude and GPT models',
      ]);
      expect(
        disagreementPoolSummary(rows),
        'Gemini Models weekly: spent; '
        'Claude and GPT models weekly: 100% left',
      );
      expect(
        modelBudgetRouteClause(
          quota: quota,
          routeHeadroom: 100,
          accountHeadroom: 0,
          now: _now,
        ),
        'Claude and GPT models weekly: 100% left. '
        'Gemini Models weekly is spent',
      );
      expect(
        modelBudgetRouteClause(
          quota: quota,
          routeHeadroom: 0,
          accountHeadroom: 0,
          now: _now,
        ),
        isNull,
      );
      expect(
        modelBudgetRouteClause(
          quota: quota,
          routeHeadroom: 100,
          accountHeadroom: 0,
          now: _now,
          openSuffix: ', ~90% after burn',
        ),
        'Claude and GPT models weekly: 100% left, ~90% after burn. '
        'Gemini Models weekly is spent',
      );
      expect(
        disagreementModelQuotas(
          split(modelQuotas: const [gemini]),
          _now,
        ),
        isEmpty,
      );
      final noted = split(modelQuotas: const [
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 30.9,
          resetsAt: _now + 1800,
          windowLabel: '5h',
          note: 'weekly 79% left',
        ),
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 100,
          resetsAt: _now + 3600,
          windowLabel: 'weekly',
          note: 'ignored spent note',
        ),
      ]);
      expect(
        disagreementPoolSummary(disagreementModelQuotas(noted, _now)),
        'Claude and GPT models weekly: spent; Gemini Models 5h: 69% left (weekly 79% left)',
      );
      expect(
        disagreementPoolSummary(
          orderedDisagreementPoolsForDisplay(
              disagreementModelQuotas(noted, _now)),
        ),
        'Gemini Models 5h: 69% left (weekly 79% left); Claude and GPT models weekly: spent',
      );
      expect(
        orderedDisagreementPoolsForDisplay(const [
          ModelQuota(model: 'Pool A', usedPercent: 60, windowLabel: 'weekly'),
          ModelQuota(model: 'Pool B', usedPercent: 10, windowLabel: 'weekly'),
          ModelQuota(model: 'Pool C', usedPercent: 100, windowLabel: 'weekly'),
        ]).map((r) => r.model).toList(),
        ['Pool B', 'Pool A', 'Pool C'],
      );
      expect(
        disagreementModelQuotas(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'a',
            asOf: _now,
            windows: [QuotaWindow(label: 'weekly', usedPercent: 10)],
            modelQuotas: const [gemini, claude],
          ),
          _now,
        ),
        isEmpty,
      );
      expect(
        disagreementModelQuotas(
          split(
            modelQuotas: [
              for (var i = 0; i < 9; i++)
                ModelQuota(
                  model: 'model $i',
                  usedPercent: i * 10,
                  resetsAt: _now + 3600,
                ),
            ],
          ),
          _now,
        ),
        isEmpty,
      );
      expect(
        modelBudgetRouteClause(
          quota: split(
            modelQuotas: [
              for (var i = 0; i < 9; i++)
                ModelQuota(
                  model: 'model $i',
                  usedPercent: i == 0 ? 0 : 100,
                  resetsAt: _now + 3600,
                ),
            ],
          ),
          routeHeadroom: 100,
          accountHeadroom: 0,
          now: _now,
        ),
        'an open model pool has 100% left; the account card is tighter',
      );
    });

    test('a pool within a point of its sibling is not a split', () {
      expect(
        disagreementModelQuotas(
          split(
            accountUsed: 50,
            modelQuotas: const [
              ModelQuota(
                model: 'Gemini Models',
                usedPercent: 50,
                resetsAt: _now + 3600,
                windowLabel: 'weekly',
              ),
              ModelQuota(
                model: 'Claude and GPT models',
                usedPercent: 50.4,
                resetsAt: _now + 3600,
                windowLabel: 'weekly',
              ),
            ],
          ),
          _now,
        ),
        isEmpty,
      );
    });

    test('openDisagreementPoolHeadroom detects an open Antigravity pool', () {
      expect(
        openDisagreementPoolHeadroom(
          split(modelQuotas: const [claude, gemini]),
          _now,
        ),
        100.0,
      );
      expect(
        openDisagreementPoolHeadroom(
          split(modelQuotas: const [
            gemini,
            ModelQuota(
              model: 'Claude and GPT models',
              usedPercent: 100,
              resetsAt: _now + 6 * 86400,
              windowLabel: '5h',
            ),
          ]),
          _now,
        ),
        isNull,
      );
      expect(
        openDisagreementPoolHeadroom(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'a',
            asOf: _now,
            windows: [QuotaWindow(label: 'weekly', usedPercent: 100)],
            modelQuotas: const [gemini, claude],
          ),
          _now,
        ),
        isNull,
      );
    });
  });

  group('sparseScopedModelQuotas', () {
    test('glance keeps Fable and hides Codex Spark', () {
      final claude = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'a',
        asOf: _now,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
        modelQuotas: [
          ModelQuota(model: 'Fable', usedPercent: 40),
        ],
      );
      final codex = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'a',
        asOf: _now,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
        modelQuotas: [
          ModelQuota(model: 'GPT-5.3-Codex-Spark', usedPercent: 0),
        ],
      );

      expect(sparseScopedModelQuotas(claude).single.model, 'Fable');
      expect(sparseScopedModelQuotas(codex), isEmpty);
      expect(
        sparseScopedModelQuotas(codex, glance: false).single.model,
        'GPT-5.3-Codex-Spark',
      );
      expect(doctorVisibleModelQuotas(claude).single.model, 'Fable');
      expect(doctorVisibleModelQuotas(codex), isEmpty);
      final antigravity = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'a',
        asOf: _now,
        windows: [QuotaWindow(label: '5h', usedPercent: 100)],
        modelQuotas: [
          ModelQuota(model: 'Gemini Models', usedPercent: 100),
        ],
      );
      expect(doctorVisibleModelQuotas(antigravity), isEmpty);
    });

    test('glance and doctor hide Fable when the shared weekly is spent', () {
      final claude = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'a',
        asOf: _now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 0),
          QuotaWindow(
            label: 'weekly',
            usedPercent: 100,
            resetsAt: _now + 2 * 86400,
          ),
        ],
        modelQuotas: [
          ModelQuota(
            model: 'Fable',
            usedPercent: 100,
            resetsAt: _now + 2 * 86400,
            windowLabel: 'weekly',
          ),
        ],
      );
      expect(sparseScopedModelQuotas(claude, now: _now), isEmpty);
      expect(doctorVisibleModelQuotas(claude, now: _now), isEmpty);
      expect(
        sparseScopedModelQuotas(claude, glance: false, now: _now),
        isEmpty,
      );
    });

    test('spent 5h still shows Fable while weekly has room', () {
      final claude = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'a',
        asOf: _now,
        windows: [
          QuotaWindow(
            label: '5h',
            usedPercent: 100,
            resetsAt: _now + 3600,
          ),
          QuotaWindow(
            label: 'weekly',
            usedPercent: 42,
            resetsAt: _now + 2 * 86400,
          ),
        ],
        modelQuotas: [
          ModelQuota(
            model: 'Fable',
            usedPercent: 26,
            resetsAt: _now + 2 * 86400,
            windowLabel: 'weekly',
          ),
        ],
      );
      expect(
        sparseScopedModelQuotas(claude, now: _now).single.model,
        'Fable',
      );
    });

    test('doctor skips hidden and already-shown detected tools', () {
      final antigravity = _q('antigravity', [
        QuotaWindow(label: 'weekly', usedPercent: 50),
      ]);
      expect(
        doctorPassiveDetectedTools(
          detected: {'kiro', 'windsurf', 'antigravity'},
          shown: [antigravity],
          hidden: {'kiro', 'windsurf'},
        ),
        isEmpty,
      );
      expect(
        doctorPassiveDetectedTools(
          detected: {'kiro', 'cursor'},
          shown: [antigravity],
          hidden: {'kiro'},
        ),
        {'cursor'},
      );
    });

    test('human status puts ready locals above idle cloud', () {
      final claude = _q('claude', [
        QuotaWindow(label: 'weekly', usedPercent: 20),
      ]);
      final cursor = _q('cursor', const []);
      final ollama = _q(
        'ollama',
        const [],
        kind: ProviderQuotaKind.local,
      );
      expect(
        orderProvidersForHumanStatus([cursor, ollama, claude])
            .map((quota) => quota.provider),
        ['claude', 'ollama', 'cursor'],
      );
    });
  });

  test('providerHeadroom is governed by the most constrained window', () {
    final q = _q('codex', [
      QuotaWindow(label: '5h', usedPercent: 10),
      QuotaWindow(label: 'weekly', usedPercent: 70),
    ]);
    expect(providerHeadroom(q, _now), 30); // 100 - 70
  });

  test('visibleWindows hides a fully-available short window when one is used',
      () {
    final windows = [
      QuotaWindow(label: '5h', usedPercent: 0), // fully available: no signal
      QuotaWindow(label: 'weekly', usedPercent: 30), // the real constraint
    ];
    expect(visibleWindows(windows, _now).map((w) => w.label), ['weekly']);
  });

  test('visibleWindows shows every window when none has been used', () {
    final windows = [
      QuotaWindow(label: '5h', usedPercent: 0),
      QuotaWindow(label: 'weekly', usedPercent: 0),
    ];
    expect(visibleWindows(windows, _now), hasLength(2));
  });

  group('provider preference', () {
    QuotaWindow win(double used) =>
        QuotaWindow(label: 'weekly', usedPercent: used, resetsAt: _now + 86400);

    test('preferredViableCandidate picks the earliest-ranked viable provider',
        () {
      final suggestion = suggestRoute(
        [
          _q('codex', [win(10)]),
          _q('claude', [win(20)])
        ],
        _now,
      );
      final viable = suggestion.ranked;
      // No preference: null, caller keeps its score pick.
      expect(preferredViableCandidate(viable, const []), isNull);
      // Preference names claude first, so claude wins even though codex has more
      // headroom (would otherwise score first).
      expect(
        preferredViableCandidate(viable, const ['claude', 'codex'])?.provider,
        'claude',
      );
      // A preference naming none of the viable providers yields null.
      expect(preferredViableCandidate(viable, const ['grok']), isNull);
    });

    test('preference reorders viable candidates and says so in the reason', () {
      // codex has more free headroom and would score first; the user prefers
      // claude, which is also viable, so claude leads and the reason names it.
      final s = suggestRoute(
        [
          _q('codex', [win(10)]),
          _q('claude', [win(20)])
        ],
        _now,
        preferenceOrder: const ['claude', 'codex'],
      );
      expect(s.recommended?.provider, 'claude');
      expect(s.reason, contains('first by your preference'));
    });

    test('shared explanation uses just now when evidence age is zero', () {
      final s = suggestRoute(
        [
          _q('claude', [win(20)]),
        ],
        _now,
      );
      expect(s.explanation, contains('just now'));
      expect(s.explanation, isNot(contains('captured 0s ago')));
      expect(s.explanation, contains('Fallback:'));
    });

    test('preference is not claimed when it agrees with the top score', () {
      // codex has more free headroom and is the score-based pick; preferring
      // codex changes nothing, so the reason must not credit the preference.
      final s = suggestRoute(
        [
          _q('codex', [win(10)]),
          _q('claude', [win(20)])
        ],
        _now,
        preferenceOrder: const ['codex', 'claude'],
      );
      expect(s.recommended?.provider, 'codex');
      expect(s.reason, isNot(contains('preference')));
    });

    test('preference never overrides availability', () {
      // The preferred provider is spent; preference must not revive it. The one
      // viable provider wins, and the reason does not claim a preference choice.
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'weekly', usedPercent: 100)]),
          _q('claude', [win(20)]),
        ],
        _now,
        preferenceOrder: const ['codex', 'claude'],
      );
      expect(s.recommended?.provider, 'claude');
      expect(s.reason, isNot(contains('preference')));
    });

    test('a lone viable candidate is not claimed as a preference choice', () {
      final s = suggestRoute(
        [
          _q('claude', [win(20)])
        ],
        _now,
        preferenceOrder: const ['claude'],
      );
      expect(s.recommended?.provider, 'claude');
      expect(s.reason, isNot(contains('preference')));
    });
  });

  test('anyProviderUsable reflects whether there is anywhere to route', () {
    expect(anyProviderUsable(const [], _now), isFalse);
    final spent = _q('codex', [QuotaWindow(label: '5h', usedPercent: 100)]);
    expect(anyProviderUsable([spent], _now), isFalse);
    final healthy =
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]);
    expect(anyProviderUsable([spent, healthy], _now), isTrue);
    // A running local runtime with a represented model is a usable fallback.
    expect(anyProviderUsable([spent, _local('ollama')], _now), isTrue);
    final cached = _q('grok', [QuotaWindow(label: 'weekly', usedPercent: 20)],
        stale: true);
    expect(anyProviderUsable([cached], _now), isFalse);

    final staleLocal = _local('ollama').asStale('runtime not rechecked');
    expect(anyProviderUsable([staleLocal], _now), isFalse);
    expect(suggestRoute([staleLocal], _now).recommended, isNull);
  });

  test('non-positive and future snapshot timestamps cannot route directly', () {
    for (final invalidAsOf in [
      -1,
      0,
      _now + kQuotaEvidenceClockSkewSeconds + 1,
    ]) {
      final quota = _q(
        'codex',
        [QuotaWindow(label: 'weekly', usedPercent: 5)],
        asOf: invalidAsOf,
      );

      expect(providerAvailability(quota, _now).available, isFalse);
      expect(providerWithMostHeadroom([quota], _now), isNull);
      final suggestion = suggestRoute([quota], _now);
      expect(suggestion.recommended, isNull);
      expect(suggestion.ranked, isEmpty);
      expect(suggestion.reason, contains('No live quota data'));
    }
  });

  test('window helpers expose reset timing without inventing capacity', () {
    final w = QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now);
    expect(windowHasRolledOver(w, _now), isTrue);
    expect(windowUsedPercent(w, _now), 100);
    expect(windowHeadroom(w, _now), 0);
  });

  test('providerHeadroom never infers capacity from a passed reset', () {
    final q = _q('codex', [
      QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now),
    ]);
    expect(providerHeadroom(q, _now), 0);
    final availability = providerAvailability(q, _now);
    expect(availability.available, isFalse);
    expect(bindingWindow(q, _now), same(q.windows.single));
  });

  test('stale quota keeps last-known headroom after its reset passes', () {
    final window =
        QuotaWindow(label: 'weekly', usedPercent: 80, resetsAt: _now - 60);
    final q = _q('claude', [window], stale: true, asOf: _now - 86400);

    expect(windowHasRolledOver(window, _now), isTrue);
    expect(quotaWindowHasRolledOver(q, window, _now), isFalse);
    expect(quotaWindowUsedPercent(q, window, _now), 80);
    expect(quotaWindowHeadroom(q, window, _now), 20);
    expect(providerHeadroom(q, _now), 20);
    expect(bindingWindow(q, _now), same(window));

    final availability = providerAvailability(q, _now);
    expect(availability.available, isFalse);
    expect(availability.headroom, 20);

    final suggestion = suggestRoute([q], _now);
    expect(suggestion.recommended, isNull);
    expect(suggestion.ranked.single.headroom, 20);
    expect(suggestion.reason, contains('last-known headroom was 20%'));
    expect(suggestion.reason, isNot(contains('100%')));
  });

  test('providerHeadroom is null without windows', () {
    expect(providerHeadroom(_q('grok', const []), _now), isNull);
  });

  test('providerHeadroom is null when a binding percentage is unknown', () {
    final quota = _q('codex', [
      QuotaWindow(label: '5h', usedPercent: 20),
      QuotaWindow(label: 'weekly', resetsAt: _now + 3600),
    ]);
    expect(providerHeadroom(quota, _now), isNull);
    expect(providerAvailability(quota, _now).available, isFalse);
    expect(bindingWindow(quota, _now), isNull);
  });

  test('providerWithMostHeadroom picks the freest live provider', () {
    final best = providerWithMostHeadroom([
      _q('codex', [QuotaWindow(label: 'w', usedPercent: 90)]),
      _q('claude', [QuotaWindow(label: 'w', usedPercent: 20)]),
      _q('grok', const []), // no live data, ignored
    ], _now);
    expect(best?.provider, 'claude');
  });

  test('providerWithMostHeadroom is null when none are live', () {
    expect(providerWithMostHeadroom([_q('grok', const [])], _now), isNull);
  });

  test('providerAvailability reports usable and binding reset', () {
    final q = _q('codex', [
      QuotaWindow(label: '5h', usedPercent: 30, resetsAt: _now + 3600),
      QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now + 86400),
    ]);
    final a = providerAvailability(q, _now);
    expect(a.available, isFalse); // weekly is spent
    expect(a.headroom, 0);
    expect(a.resetsAt, _now + 86400);
  });

  test('providerAvailability treats rounded-one-percent headroom as spent', () {
    final q = _q('claude', [
      QuotaWindow(label: '5h', usedPercent: 98.6, resetsAt: _now + 3600),
    ]);
    final a = providerAvailability(q, _now);

    expect(a.available, isFalse);
    expect(a.headroom, closeTo(1.4, 1e-9));
    expect(bindingWindow(q, _now)?.label, '5h');
    expect(anyProviderUsable([q], _now), isFalse);
  });

  test('providerAvailability handles no windows', () {
    final a = providerAvailability(_q('grok', const []), _now);
    expect(a.available, isFalse);
    expect(a.headroom, isNull);
  });

  test(
      'providerCheckAvailability exposes open partial pool without breaking strict availability',
      () {
    final partial = ProviderQuota(
      provider: antigravityProviderId,
      displayName: 'Antigravity',
      account: 'a@example.com',
      asOf: _now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 2, resetsAt: _now + 3600),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 100,
          resetsAt: _now + 3 * 86400,
        ),
      ],
      modelQuotas: const [
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 100,
          resetsAt: _now + 3 * 86400,
          windowLabel: 'weekly',
        ),
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 2,
          resetsAt: _now + 3600,
          windowLabel: '5h',
        ),
      ],
    );

    expect(providerAvailability(partial, _now).available, isFalse);
    final check = providerCheckAvailability(partial, _now);
    expect(check.available, isTrue);
    expect(check.partialPool, isTrue);
    expect(check.headroom, 98.0);
    expect(check.resetsAt, _now + 3600);
    expect(providerWithMostHeadroom([partial], _now)?.provider, 'antigravity');
    expect(anyProviderUsable([partial], _now), isTrue);
  });

  group('bestProviderAccountForCheck', () {
    ProviderQuota account(
      String account,
      double usedPercent, {
      bool stale = false,
    }) =>
        ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: account,
          asOf: _now,
          stale: stale,
          windows: [
            QuotaWindow(label: 'weekly', usedPercent: usedPercent),
          ],
        );

    test('a later live account wins over the first spent account', () {
      final selected = bestProviderAccountForCheck(
        [account('spent', 100), account('live', 20)],
        _now,
      );

      expect(selected?.account, 'live');
    });

    test('equal accounts use their stable account key independent of order',
        () {
      final alpha = account('alpha', 20);
      final zeta = account('zeta', 20);

      expect(
        bestProviderAccountForCheck([zeta, alpha], _now)?.account,
        'alpha',
      );
      expect(
        bestProviderAccountForCheck([alpha, zeta], _now)?.account,
        'alpha',
      );
    });

    test(
        'an exact account remains exact even when another account is healthier',
        () {
      final selected = bestProviderAccountForCheck(
        [account('spent', 100), account('live', 20)],
        _now,
        account: 'spent',
      );

      expect(selected?.account, 'spent');
      expect(providerAvailability(selected!, _now).available, isFalse);
    });

    test('fresh spent evidence wins over a fuller stale account', () {
      final selected = bestProviderAccountForCheck(
        [account('stale', 1, stale: true), account('spent', 100)],
        _now,
      );

      expect(selected?.account, 'spent');
    });
  });

  group('secondaryVisibleWindow', () {
    test('surfaces the longer window when a short window is spent', () {
      final q = _q('codex', [
        QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 42, resetsAt: _now + 5 * 86400),
      ]);
      // The card collapses on the spent 5h; the healthy weekly is the constraint
      // the user still faces after 3h, so it must stay visible.
      expect(bindingWindow(q, _now)?.label, '5h');
      expect(secondaryVisibleWindow(q, _now)?.label, 'weekly');
    });

    test('surfaces weekly after spent 5h even when weekly resets sooner', () {
      final q = _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 4 * 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 42, resetsAt: _now + 2 * 3600),
      ]);
      expect(bindingWindow(q, _now)?.label, '5h');
      expect(secondaryVisibleWindow(q, _now)?.label, 'weekly');
    });

    test('hides a healthy short window under a spent long window', () {
      final q = _q('codex', [
        QuotaWindow(label: '5h', usedPercent: 20, resetsAt: _now + 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 100, resetsAt: _now + 2 * 86400),
      ]);
      // A green 5h under a spent weekly is unusable; do not resurface it.
      expect(bindingWindow(q, _now)?.label, 'weekly');
      expect(secondaryVisibleWindow(q, _now), isNull);
    });

    test('hides leftover 5h even when it resets after a spent weekly', () {
      final q = _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 9, resetsAt: _now + 4 * 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 100, resetsAt: _now + 2 * 3600),
      ]);
      expect(bindingWindow(q, _now)?.label, 'weekly');
      expect(secondaryVisibleWindow(q, _now), isNull);
    });

    test('returns null when both windows are spent', () {
      final q = _q('codex', [
        QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 3600),
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now + 86400),
      ]);
      expect(secondaryVisibleWindow(q, _now), isNull);
    });

    test('returns null while the provider still has headroom', () {
      final q = _q('codex', [
        QuotaWindow(label: '5h', usedPercent: 30, resetsAt: _now + 3600),
        QuotaWindow(label: 'weekly', usedPercent: 42, resetsAt: _now + 86400),
      ]);
      expect(secondaryVisibleWindow(q, _now), isNull);
    });
  });

  group('doctorVisibleWindows', () {
    test('hides leftover 5h under a spent weekly', () {
      final q = _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 9, resetsAt: _now + 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 100, resetsAt: _now + 2 * 86400),
      ]);
      expect(
        doctorVisibleWindows(q, _now).map((window) => window.label),
        ['weekly'],
      );
    });

    test('hides leftover 5h that resets after a spent weekly', () {
      final q = _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 9, resetsAt: _now + 4 * 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 100, resetsAt: _now + 2 * 3600),
      ]);
      expect(
        doctorVisibleWindows(q, _now).map((window) => window.label),
        ['weekly'],
      );
    });

    test('hides an unused 5h with no reset under a spent weekly', () {
      final q = _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 0),
        QuotaWindow(
            label: 'weekly', usedPercent: 100, resetsAt: _now + 2 * 86400),
      ]);
      expect(
        doctorVisibleWindows(q, _now).map((window) => window.label),
        ['weekly'],
      );
    });

    test('keeps weekly next to a spent 5h that still has room later', () {
      final q = _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 42, resetsAt: _now + 5 * 86400),
      ]);
      expect(
        doctorVisibleWindows(q, _now).map((window) => window.label),
        ['5h', 'weekly'],
      );
    });

    test('hides an unused 5h when weekly is in use', () {
      final q = _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 0),
        QuotaWindow(label: 'weekly', usedPercent: 30, resetsAt: _now + 86400),
      ]);
      expect(
        doctorVisibleWindows(q, _now).map((window) => window.label),
        ['weekly'],
      );
    });
  });

  test('providerAvailability keeps stale headroom but marks it unavailable',
      () {
    final q = _q(
      'grok',
      [QuotaWindow(label: 'weekly', usedPercent: 66)],
      stale: true,
    );
    final a = providerAvailability(q, _now);
    expect(a.available, isFalse);
    expect(a.headroom, 34);
  });

  test('integrity-marked evidence is unavailable even if not marked stale', () {
    final suspect = _q(
      'codex',
      [QuotaWindow(label: 'weekly', usedPercent: 10)],
      suspect: 'legacy provider drift',
    );

    expect(providerAvailability(suspect, _now).available, isFalse);
    expect(anyProviderUsable([suspect], _now), isFalse);
    expect(providerWithMostHeadroom([suspect], _now), isNull);
    final suggestion = suggestRoute([suspect], _now);
    expect(suggestion.recommended, isNull);
    expect(suggestion.ranked, isEmpty);
    expect(suggestion.reason, contains('No live quota data'));
  });

  test('bindingWindow returns the most constrained window', () {
    final q = _q('codex', [
      QuotaWindow(label: '5h', usedPercent: 10),
      QuotaWindow(label: 'weekly', usedPercent: 80),
    ]);
    final b = bindingWindow(q, _now);
    expect(b?.label, 'weekly');
  });

  test('bindingWindow returns null with no windows', () {
    expect(bindingWindow(_q('grok', const []), _now), isNull);
  });

  test('a spent provider is bound by the window that clears last', () {
    // Both windows are spent with different resets. The provider is usable
    // again only when the later one (weekly) rolls over, not the sooner (5h).
    final q = _q('claude', [
      QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 7200),
      QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now + 432000),
    ]);
    expect(bindingWindow(q, _now)?.label, 'weekly');
    final a = providerAvailability(q, _now);
    expect(a.available, isFalse);
    expect(a.resetsAt, _now + 432000);
  });

  test('a spent window with an unknown reset is treated as furthest out', () {
    final q = _q('claude', [
      QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 7200),
      QuotaWindow(label: 'weekly', usedPercent: 100),
    ]);
    expect(bindingWindow(q, _now)?.label, 'weekly');
    // Its clear time is genuinely unknown, so do not promise a reset.
    expect(providerAvailability(q, _now).resetsAt, isNull);
  });

  test('providerWithMostHeadroom excludes local runtimes', () {
    final best = providerWithMostHeadroom([
      _local('ollama'), // 100% but local, must not win
      _q('claude', [QuotaWindow(label: 'w', usedPercent: 40)]),
    ], _now);
    expect(best?.provider, 'claude');
  });

  test(
    'providerWithMostHeadroom prefers a live provider over a fuller stale one',
    () {
      final best = providerWithMostHeadroom([
        _q(
            'codex',
            [
              QuotaWindow(label: 'w', usedPercent: 1),
            ],
            stale: true), // 99% stale
        _q('claude', [QuotaWindow(label: 'w', usedPercent: 20)]), // 80% live
      ], _now);
      expect(best?.provider, 'claude');
    },
  );

  test('providerWithMostHeadroom ignores stale cached quota', () {
    final best = providerWithMostHeadroom([
      _q('codex', [QuotaWindow(label: 'w', usedPercent: 10)], stale: true),
    ], _now);
    expect(best, isNull);
  });

  test('providerWithMostHeadroom ignores rounded-one-percent slivers', () {
    final best = providerWithMostHeadroom([
      _q('claude', [QuotaWindow(label: '5h', usedPercent: 98.6)]),
    ], _now);
    expect(best, isNull);
  });

  test('providerHeadroom derives from used and limit when no percent', () {
    final q = _q('kiro', [QuotaWindow(label: 'credit', used: 30, limit: 120)]);
    expect(providerHeadroom(q, _now), closeTo(75, 0.001)); // 100 - 25
  });

  group('averageRecentHeadroom', () {
    test('averages headroom across snapshots', () {
      final hist = [
        _q('codex', [QuotaWindow(label: 'w', usedPercent: 20)]), // 80
        _q('codex', [QuotaWindow(label: 'w', usedPercent: 40)]), // 60
      ];
      expect(averageRecentHeadroom(hist, _now), closeTo(70, 0.001));
    });

    test('is null with no usable snapshots', () {
      expect(averageRecentHeadroom(const [], _now), isNull);
      expect(averageRecentHeadroom([_q('codex', const [])], _now), isNull);
    });
  });

  group('suggestRoute', () {
    test('recommends the freest comfortable subscription', () {
      final s = suggestRoute([
        _q('codex', [QuotaWindow(label: 'w', usedPercent: 80)]), // 20% free
        _q('claude', [QuotaWindow(label: 'w', usedPercent: 30)]), // 70% free
      ], _now);
      expect(s.recommended?.provider, 'claude');
      expect(s.usingLocalFallback, isFalse);
    });

    test(
      'falls back to local when every subscription is below the threshold',
      () {
        final s = suggestRoute([
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 95)]), // 5% free
          _local('ollama'),
        ], _now);
        expect(s.recommended?.provider, 'ollama');
        expect(s.recommended?.isLocal, isTrue);
        expect(s.usingLocalFallback, isTrue);
      },
    );

    test('local-first policy recommends local before comfortable cloud', () {
      final s = suggestRoute(
        [
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 10)]),
          _local('ollama'),
        ],
        _now,
        preferLocal: true,
      );

      expect(s.recommended?.provider, 'ollama');
      expect(s.recommended?.isLocal, isTrue);
      expect(s.usingLocalFallback, isTrue);
      expect(s.routingPolicy, 'local_first');
      expect(s.toJson()['routing_policy'], 'local_first');
      expect(s.ranked.first.provider, 'ollama');
      expect(s.reason, contains('Local-first policy'));
    });

    test('local-first policy falls back to cloud when no local runtime exists',
        () {
      final s = suggestRoute(
        [
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 10)]),
        ],
        _now,
        preferLocal: true,
      );

      expect(s.recommended?.provider, 'claude');
      expect(s.usingLocalFallback, isFalse);
      expect(s.routingPolicy, 'local_first');
    });

    test('quota-stretch keeps included quota at the exact 25% boundary', () {
      final s = suggestRoute(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 75),
          ]),
          _local('ollama'),
        ],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended?.provider, 'claude');
      expect(s.routingPolicy, 'quota_stretch');
      expect(s.quotaStretchThreshold, 25);
      expect(s.reason, contains('meets the 25% stretch threshold'));
      expect(s.toJson()['quota_stretch_threshold_percent'], 25);
    });

    test('quota-stretch moves local immediately below the 25% boundary', () {
      final s = suggestRoute(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 75.01),
          ]),
          _local('ollama'),
        ],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended?.provider, 'ollama');
      expect(s.decisionCode, RouteDecisionCode.quotaStretch);
      expect(s.usingLocalFallback, isTrue);
      expect(s.reason, contains('preserve the last 25%'));
      final alternatives = (s.receipt.toJson()['alternatives'] as List)
          .cast<Map<String, dynamic>>();
      expect(alternatives.single['verdict'], 'below_stretch');
    });

    test('quota-stretch threshold is defensively bounded from 20% to 50%', () {
      expect(boundedQuotaStretchThreshold(double.nan), 25);
      expect(boundedQuotaStretchThreshold(5), 20);
      expect(boundedQuotaStretchThreshold(80), 50);
      expect(
        suggestRoute(const [], _now,
                quotaStretch: true, quotaStretchThreshold: 5)
            .quotaStretchThreshold,
        20,
      );
    });

    test('quota-stretch fails soft to included quota when local is unavailable',
        () {
      final s = suggestRoute(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 80),
          ]),
        ],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended?.provider, 'claude');
      expect(s.decisionCode, RouteDecisionCode.lowQuota);
      expect(s.reason, contains('no on-device runtime is available'));
    });

    test('quota-stretch honors binding exhaustion over a healthy short window',
        () {
      final s = suggestRoute(
        [
          _q('claude', [
            QuotaWindow(label: '5h', usedPercent: 10),
            QuotaWindow(label: 'weekly', usedPercent: 100),
          ]),
          _local('ollama'),
        ],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended?.provider, 'ollama');
      expect(s.ranked.first.available, isFalse);
      expect(s.ranked.first.bindingPool, 'weekly');
    });

    test('quota-stretch prefers a loaded local runtime over a cold runtime',
        () {
      final s = suggestRoute(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 80),
          ]),
          _local('lemonade'),
          _local(
            'ollama',
            models: const [
              ModelInfo(id: 'loaded-model', local: true, loaded: true),
            ],
          ),
        ],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended?.provider, 'ollama');
      expect(s.recommended?.localReadiness, 'loaded');
      expect(s.toJson()['recommended']['local_readiness'], 'loaded');
      expect(
        s.ranked.where((candidate) => candidate.isLocal).last.localReadiness,
        'cold',
      );
    });

    test('quota-stretch spent wait uses measured quota, not a credit pool', () {
      final s = suggestRoute(
        [
          _q(
            'claude',
            [
              QuotaWindow(
                label: 'weekly',
                usedPercent: 100,
                resetsAt: _now + 8 * 3600,
              ),
            ],
          ),
          _q(
            'cursor',
            [
              QuotaWindow(
                label: 'monthly',
                usedPercent: 1,
                resetsAt: _now + 3600,
              ),
            ],
          ),
        ],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended, isNull);
      expect(s.decisionCode, RouteDecisionCode.spentWait);
      expect(s.reason, contains('claude'));
      expect(s.reason, isNot(contains('cursor')));
      expect(s.fallback.provider, 'claude');
    });

    test('quota-stretch rejects manual and non-quota metered capacity', () {
      final manual = _q(
        'custom',
        [QuotaWindow(label: 'monthly', usedPercent: 1)],
        source: providerQuotaManualSource,
      );
      final metered = _q(
        'cursor',
        [QuotaWindow(label: 'monthly', usedPercent: 1)],
      );
      final s = suggestRoute(
        [manual, metered, _local('ollama')],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended?.provider, 'ollama');
      final alternatives = (s.receipt.toJson()['alternatives'] as List)
          .cast<Map<String, dynamic>>();
      expect(
        alternatives.map((candidate) => candidate['verdict']),
        everyElement('outside_included_quota'),
      );
    });

    test('quota-stretch cannot revive stale or drifted quota evidence', () {
      final s = suggestRoute(
        [
          _q(
            'claude',
            [QuotaWindow(label: 'weekly', usedPercent: 1)],
            stale: true,
          ),
          _q(
            'codex',
            [QuotaWindow(label: 'weekly', usedPercent: 1)],
            driftReason: 'provider schema changed',
            driftObservedAt: _now,
          ),
          _local('ollama'),
        ],
        _now,
        quotaStretch: true,
      );

      expect(s.recommended?.provider, 'ollama');
      expect(
          s.ranked.where((candidate) => !candidate.isLocal),
          everyElement(predicate<RouteCandidate>((candidate) =>
              candidate.stale || candidate.driftReason != null)));
    });

    test('cloud-only local daemon is never an on-device provider fallback', () {
      final cloudOnly = _local(
        'ollama',
        models: const [
          ModelInfo(
            id: 'qwen:480b-cloud',
            local: true,
            cloudOffloaded: true,
          ),
        ],
      );

      expect(isLocalRuntimeReachableAt(cloudOnly, _now), isTrue);
      expect(isLocalRuntimeAvailableAt(cloudOnly, _now), isFalse);
      expect(anyProviderUsable([cloudOnly], _now), isFalse);

      final localFirst = suggestRoute(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
          cloudOnly,
        ],
        _now,
        preferLocal: true,
      );
      expect(localFirst.recommended?.provider, 'claude');
      expect(localFirst.usingLocalFallback, isFalse);

      final noFallback = suggestRoute([
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 100)]),
        cloudOnly,
      ], _now);
      expect(noFallback.recommended, isNull);
      expect(noFallback.ranked.any((candidate) => candidate.isLocal), isFalse);
    });

    test('errored empty local observation is never a provider fallback', () {
      final remoteOnly = _local(
        'ollama',
        error: 'remote Ollama endpoints are not treated as local capacity',
      );

      expect(isLocalRuntimeReachableAt(remoteOnly, _now), isTrue);
      expect(isLocalRuntimeAvailableAt(remoteOnly, _now), isFalse);
      expect(anyProviderUsable([remoteOnly], _now), isFalse);

      final suggestion = suggestRoute(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 100)]),
          remoteOnly,
        ],
        _now,
      );
      expect(suggestion.recommended, isNull);
      expect(suggestion.ranked.any((candidate) => candidate.isLocal), isFalse);
    });

    test('reachable empty local inventory is never a provider fallback', () {
      final empty = _local('ollama', models: const []);

      expect(isLocalRuntimeReachableAt(empty, _now), isTrue);
      expect(isLocalRuntimeAvailableAt(empty, _now), isFalse);
      expect(anyProviderUsable([empty], _now), isFalse);

      final suggestion = suggestRoute(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 100)]),
          empty,
        ],
        _now,
      );
      expect(suggestion.recommended, isNull);
      expect(suggestion.ranked.any((candidate) => candidate.isLocal), isFalse);
    });

    test('mixed local and cloud-offloaded daemon remains a local fallback', () {
      final mixed = _local(
        'ollama',
        models: const [
          ModelInfo(id: 'qwen:7b', local: true),
          ModelInfo(
            id: 'qwen:480b-cloud',
            local: true,
            cloudOffloaded: true,
          ),
        ],
      );

      expect(isLocalRuntimeAvailableAt(mixed, _now), isTrue);
      final suggestion = suggestRoute(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
          mixed
        ],
        _now,
        preferLocal: true,
      );
      expect(suggestion.recommended?.provider, 'ollama');
      expect(suggestion.usingLocalFallback, isTrue);
    });

    test('local fallback distinguishes absent quota from low quota', () {
      final absent = suggestRoute([_local('ollama')], _now);
      final signedOut = suggestRoute([
        ProviderQuota.error('claude', 'Claude', 'no usable Claude login', _now),
        _local('ollama'),
      ], _now);
      final low = suggestRoute([
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 95)]),
        _local('ollama'),
      ], _now);
      for (final suggestion in [absent, signedOut]) {
        expect(suggestion.reason,
            'No subscription quota is available - use local ollama.');
        expect(
            suggestion.explanation, isNot(contains('Subscriptions are low')));
        expect(suggestion.toJson()['reason'], suggestion.reason);
        expect(suggestion.decisionCode, RouteDecisionCode.localFallback);
        expect(suggestion.recommended?.provider, 'ollama');
      }
      expect(low.reason, startsWith('Subscriptions are low'));
      expect(low.toJson()['reason'], low.reason);
      expect(low.decisionCode, RouteDecisionCode.localFallback);
      final stretch =
          suggestRoute([_local('ollama')], _now, quotaStretch: true);
      expect(
          stretch.reason, contains('no measured included subscription quota'));
      expect(stretch.reason, isNot(contains('preserve the last')));
      expect(stretch.decisionCode, RouteDecisionCode.quotaStretch);
    });

    test('without a local fallback, recommends the least-bad subscription', () {
      final s = suggestRoute([
        _q('codex', [QuotaWindow(label: 'w', usedPercent: 95)]), // 5% free
        _q('claude', [QuotaWindow(label: 'w', usedPercent: 98)]), // 2% free
      ], _now);
      expect(s.recommended?.provider, 'codex');
      expect(s.usingLocalFallback, isFalse);
    });

    test('when all spent, recommends nothing and names the soonest reset', () {
      final s = suggestRoute([
        _q('codex', [
          QuotaWindow(label: 'w', usedPercent: 100, resetsAt: _now + 7200),
        ]),
        _q('claude', [
          QuotaWindow(label: 'w', usedPercent: 100, resetsAt: _now + 3600),
        ]),
      ], _now);
      expect(s.recommended, isNull);
      expect(s.reason, contains('claude'));
    });

    test('does not recommend a rounded-one-percent cloud sliver', () {
      final s = suggestRoute([
        _q('claude', [
          QuotaWindow(label: '5h', usedPercent: 98.6, resetsAt: _now + 3600),
        ]),
      ], _now, comfortThreshold: 1);

      expect(s.recommended, isNull);
      expect(s.ranked.single.available, isFalse);
      expect(s.ranked.single.headroom, closeTo(1.4, 1e-9));
      expect(s.reason, contains('Everything is spent'));
    });

    test(
        'all spent, names the provider that truly frees first, not the '
        'soonest single window', () {
      // claude has a 5h cap that clears in 2h but a weekly cap still spent for
      // 5 days; grok clears wholly in 3h. The advice must name grok: claude is
      // not usable at the 2h mark because its weekly window is still spent.
      final s = suggestRoute([
        _q('claude', [
          QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 7200),
          QuotaWindow(
              label: 'weekly', usedPercent: 100, resetsAt: _now + 432000),
        ]),
        _q('grok', [
          QuotaWindow(
              label: 'weekly', usedPercent: 100, resetsAt: _now + 10800),
        ]),
      ], _now);
      expect(s.recommended, isNull);
      expect(s.reason, contains('grok'));
      expect(s.reason, isNot(contains('claude')));
    });

    test('reports no data when nothing is usable', () {
      final s = suggestRoute([_q('grok', const [])], _now);
      expect(s.recommended, isNull);
      expect(s.ranked, isEmpty);
    });

    test('prefers a live subscription over a fuller stale one', () {
      final s = suggestRoute([
        _q(
            'codex',
            [
              QuotaWindow(label: 'w', usedPercent: 5),
            ],
            stale: true), // 95% stale
        _q('claude', [QuotaWindow(label: 'w', usedPercent: 40)]), // 60% live
      ], _now);
      expect(s.recommended?.provider, 'claude');
    });

    test(
      'uses local fallback instead of a cached comfortable subscription',
      () {
        final s = suggestRoute([
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 5)], stale: true),
          _local('ollama'),
        ], _now);
        expect(s.recommended?.provider, 'ollama');
        expect(s.usingLocalFallback, isTrue);
      },
    );

    test('does not recommend stale cached quota as usable capacity', () {
      final s = suggestRoute([
        _q('codex', [QuotaWindow(label: 'w', usedPercent: 5)], stale: true),
      ], _now);
      expect(s.recommended, isNull);
      expect(s.ranked.single.available, isFalse);
      expect(s.ranked.single.headroom, 95);
      expect(s.reason, contains('Only cached quota evidence is present'));
      expect(s.reason, contains('last-known headroom was 95%'));
    });

    test('routing candidates expose provider drift and explain the block', () {
      final drifted = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'a',
        asOf: _now - 60,
        stale: true,
        error: 'provider drift detected; showing last trusted snapshot',
        driftReason: 'weekly reset moved earlier',
        driftObservedAt: _now - 30,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 5)],
      );

      final suggestion = suggestRoute([drifted], _now);
      final candidate = suggestion.ranked.single;
      final json = candidate.toJson();

      expect(suggestion.recommended, isNull);
      expect(suggestion.reason, contains('Provider drift'));
      expect(suggestion.reason, contains('quotabot verify'));
      expect(candidate.available, isFalse);
      expect(candidate.driftReason, 'weekly reset moved earlier');
      expect(candidate.driftObservedAt, _now - 30);
      expect(json['drift_reason'], 'weekly reset moved earlier');
      expect(json['drift_observed_at'], _now - 30);
    });

    test('local fallback qualifies drift headroom as last trusted', () {
      final drifted = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'a',
        asOf: _now - 60,
        stale: true,
        error: 'provider drift detected; showing last trusted snapshot',
        driftReason: 'weekly reset moved earlier',
        driftObservedAt: _now - 30,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 5)],
      );

      final suggestion = suggestRoute([drifted, _local('ollama')], _now);

      expect(suggestion.recommended?.provider, 'ollama');
      expect(suggestion.usingLocalFallback, isTrue);
      expect(suggestion.reason, contains('provider drift'));
      expect(suggestion.reason, contains('last-trusted headroom 95%'));
      expect(suggestion.reason, isNot(contains('95% free')));
    });

    test('legacy drift quarantine remains explicit without quota windows', () {
      final legacy = _q(
        'codex',
        [QuotaWindow(label: 'weekly', usedPercent: 5)],
      ).withSuspect('legacy drift concern').asProviderDriftQuarantine(
            'unresolved legacy provider drift: legacy drift concern',
            _now - 30,
          );

      final suggestion = suggestRoute([legacy], _now);
      final candidate = suggestion.ranked.single;

      expect(suggestion.recommended, isNull);
      expect(suggestion.reason, contains('legacy evidence is quarantined'));
      expect(suggestion.reason, contains('no trusted quota snapshot'));
      expect(candidate.available, isFalse);
      expect(candidate.headroom, isNull);
      expect(candidate.driftReason, contains('unresolved legacy'));
    });

    test('manual entries carry lower routing confidence', () {
      final s = suggestRoute([
        _q(
          'manual-tool',
          [QuotaWindow(label: 'monthly', usedPercent: 10)],
          source: providerQuotaManualSource,
        ),
      ], _now);

      expect(s.recommended?.provider, 'manual-tool');
      expect(s.recommended?.confidence, 0.35);
    });

    test('machine-scoped evidence carries the documented confidence factor',
        () {
      final authoritative = suggestRoute([
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
      ], _now)
          .recommended!;
      final passive = suggestRoute([
        _q('cursor', [QuotaWindow(label: 'monthly', usedPercent: 20)]),
      ], _now)
          .recommended!;
      final fallback = suggestRoute([
        _q(
          'antigravity',
          [QuotaWindow(label: 'weekly', usedPercent: 20)],
          sourceClass: ProviderSourceClass.thisMachineFallback,
          perMachine: true,
        ),
      ], _now)
          .recommended!;

      expect(authoritative.confidence, 0.6);
      expect(passive.confidence, 0.6 * kMachineScopedEvidenceConfidenceFactor);
      expect(fallback.confidence, 0.6 * kMachineScopedEvidenceConfidenceFactor);
    });

    test('candidates retain trust provenance for human route surfaces', () {
      final s = suggestRoute([
        _q(
          'manual-tool',
          [QuotaWindow(label: 'monthly', usedPercent: 10)],
          source: providerQuotaManualSource,
          stale: true,
          asOf: _now - 600,
        ),
      ], _now);

      final candidate = s.ranked.single;
      expect(candidate.source, providerQuotaManualSource);
      expect(candidate.sourceClass, ProviderSourceClass.manual);
      expect(candidate.toJson()['source_class'], 'manual');
      expect(candidate.spendClass, 'manual');
      expect(candidate.asOf, _now - 600);
      expect(candidate.perMachine, isFalse);
      expect(candidate.stale, isTrue);
      expect(candidate.available, isFalse);
      expect(candidate.toJson(), isNot(contains('spend_class')));
    });

    test('spend class distinguishes quota plans from metered plans', () {
      final s = suggestRoute([
        _q('claude', [QuotaWindow(label: '5h', usedPercent: 10)]),
        _q('cursor', [QuotaWindow(label: 'monthly', usedPercent: 20)]),
        _local('ollama'),
      ], _now);

      final byProvider = {for (final c in s.ranked) c.provider: c.spendClass};
      expect(byProvider['claude'], 'quota plan');
      expect(byProvider['cursor'], 'metered plan');
      expect(byProvider['ollama'], 'local');
    });

    test(
        'capability gate routes around a provider with no capable model budget',
        () {
      final s = suggestRoute(
        [
          _q('antigravity', [QuotaWindow(label: 'weekly', usedPercent: 10)]),
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 40)]),
        ],
        _now,
        capabilityKnownQuotaKeys: {
          quotaIdentityKey('antigravity', 'a'),
          quotaIdentityKey('claude', 'a'),
        },
        capabilityAvailableQuotaKeys: {
          quotaIdentityKey('claude', 'a'),
        },
        capabilityBudgetResetByQuotaKey: {
          quotaIdentityKey('antigravity', 'a'): _now + 3600,
        },
      );

      expect(s.recommended?.provider, 'claude');
      final antigravity = s.ranked.firstWhere(
        (candidate) => candidate.provider == 'antigravity',
      );
      expect(antigravity.available, isFalse);
      expect(antigravity.resetsAt, _now + 3600);
      expect(antigravity.capabilityBudgetLimited, isTrue);
      expect(antigravity.toJson()['capability_budget_limited'], isTrue);
      expect(antigravity.toJson()['resets_at'], _now + 3600);
    });

    test('capability gate fails closed when no catalog model meets the floor',
        () {
      final s = suggestRoute(
        [
          _q('cursor', [QuotaWindow(label: 'monthly', usedPercent: 10)]),
        ],
        _now,
        capabilityKnownQuotaKeys: const {},
        capabilityAvailableQuotaKeys: const {},
      );

      expect(s.recommended, isNull);
      expect(s.reason, contains('default capability floor'));
      expect(s.ranked.single.available, isFalse);
      expect(s.ranked.single.capabilityLimited, isTrue);
      expect(s.ranked.single.toJson()['capability_limited'], isTrue);
      expect(s.fallback.kind, RouteFallbackKind.passthrough);
    });
  });

  group('suggestRoute burn-aware effective headroom', () {
    test('discounts headroom by burn x lead and exposes it', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 20)]), // 80% free
        ],
        _now,
        burnByProvider: {'codex': 30},
        leadHours: 1.0,
      );
      final c = s.recommended!;
      expect(c.headroom, closeTo(80, 1e-9));
      expect(c.effectiveHeadroom, closeTo(50, 1e-9));
      expect(c.toJson()['effective_headroom_percent'], closeTo(50, 1e-9));
      expect(c.toJson()['burn_percent_per_hour'], 30);
    });

    test('ranks a hard-burned provider below a steadier one', () {
      // codex 70% free burning 40/h -> eff 30; claude 50% free at 2/h -> eff 48.
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 30)]),
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 50)]),
        ],
        _now,
        burnByProvider: {'codex': 40, 'claude': 2},
      );
      expect(s.recommended?.provider, 'claude');
      expect(s.ranked.first.provider, 'claude');
    });

    test('a raw-comfortable provider falls back to local once burn applies',
        () {
      // codex 25% free is comfy raw, but burning 20/h over 1h -> eff 5 (< 15).
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 75)]),
          _local('ollama'),
        ],
        _now,
        burnByProvider: {'codex': 20},
      );
      expect(s.recommended?.provider, 'ollama');
      expect(s.usingLocalFallback, isTrue);
    });

    test('a lease-only depletion never selects zero effective headroom', () {
      final s = suggestRoute(
        [
          _q('claude', [
            QuotaWindow(
              label: 'weekly',
              usedPercent: 80,
              resetsAt: _now + 3600,
            ),
          ]),
        ],
        _now,
        leaseDiscountFor: (_, __) => 25,
      );

      expect(s.recommended, isNull);
      expect(s.decisionCode.wireName, 'adjusted_headroom_depleted');
      expect(s.reason, contains('20% raw but 0% after leases'));
      expect(s.reason, isNot(contains('Everything is spent')));
      final receipt = s.receipt.toJson();
      expect(receipt['outcome'], 'adjusted_headroom_depleted');
      expect(receipt['winner'], isNull);
      final rejected =
          (receipt['alternatives'] as List).single as Map<String, dynamic>;
      expect(rejected['verdict'], 'adjusted_headroom_depleted');
      expect(
        (rejected['adjustments'] as List)
            .cast<Map<String, dynamic>>()
            .any((adjustment) => adjustment['kind'] == 'lease'),
        isTrue,
      );
    });

    test('a pipe-only depletion never selects zero effective headroom', () {
      final s = suggestRoute(
        [
          _q('claude', [
            QuotaWindow(
              label: 'weekly',
              usedPercent: 80,
              resetsAt: _now + 3600,
            ),
          ]),
        ],
        _now,
        pipePenaltyByProvider: const {'claude': 25},
      );

      expect(s.recommended, isNull);
      expect(s.decisionCode.wireName, 'adjusted_headroom_depleted');
      expect(s.reason, contains('20% raw but 0% after pipe'));
      expect(s.reason, isNot(contains('Everything is spent')));
      final receipt = s.receipt.toJson();
      expect(receipt['outcome'], 'adjusted_headroom_depleted');
      expect(receipt['winner'], isNull);
      final rejected =
          (receipt['alternatives'] as List).single as Map<String, dynamic>;
      expect(rejected['verdict'], 'adjusted_headroom_depleted');
      expect(
        (rejected['adjustments'] as List)
            .cast<Map<String, dynamic>>()
            .any((adjustment) => adjustment['kind'] == 'pipe_health'),
        isTrue,
      );
    });

    test('pipe-health discount can route around a throttled provider', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 10)]), // 90 free
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 40)]), // 60 free
        ],
        _now,
        pipePenaltyByProvider: const {'codex': 60},
      );

      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      expect(s.recommended?.provider, 'claude');
      expect(codex.effectiveHeadroom, 30);
      expect(codex.pipeDiscount, 60);
      expect(codex.toJson()['pipe_discount_percent'], 60);
      expect(s.reason, isNot(contains('codex')));
    });

    test('pipe-health discount uses account scope before provider scope', () {
      ProviderQuota account(String name) => ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: name,
            asOf: _now,
            windows: [
              QuotaWindow(label: 'weekly', usedPercent: 10),
            ],
          );

      final s = suggestRoute(
        [account('work'), account('home')],
        _now,
        pipePenaltyByProvider: const {
          'claude': 10,
          'claude\u0000work': 70,
        },
      );

      final work = s.ranked.firstWhere((c) => c.account == 'work');
      final home = s.ranked.firstWhere((c) => c.account == 'home');
      expect(s.recommended?.account, 'home');
      expect(work.pipeDiscount, 70);
      expect(home.pipeDiscount, 10);
      expect(work.effectiveHeadroom, 20);
      expect(home.effectiveHeadroom, 80);
    });

    test('native throttled diagnostics feed route pipe discount', () {
      final s = suggestRoute(
        [
          _q(
            'codex',
            [QuotaWindow(label: 'w', usedPercent: 10)], // 90 free
            pipeHealth: providerPipeHealthThrottled,
          ),
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 40)]), // 60 free
        ],
        _now,
      );

      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      expect(s.recommended?.provider, 'claude');
      expect(codex.effectiveHeadroom, 30);
      expect(codex.pipeDiscount, providerPipeThrottlePenaltyPercent);
      expect(
        codex.toJson()['pipe_discount_percent'],
        providerPipeThrottlePenaltyPercent,
      );
    });

    test('native degraded diagnostics apply a smaller bounded discount', () {
      final s = suggestRoute(
        [
          _q(
            'codex',
            [QuotaWindow(label: 'w', usedPercent: 10)], // 90 free
            pipeHealth: providerPipeHealthDegraded,
            retryAfterSeconds: 3600,
          ),
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 55)]), // 45 free
        ],
        _now,
      );

      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      expect(s.recommended?.provider, 'claude');
      expect(
        codex.pipeDiscount,
        providerPipeDegradedPenaltyPercent +
            providerPipeRetryAfterPenaltyMaxPercent,
      );
      expect(codex.effectiveHeadroom, 40);
    });

    test('explicit pipe-health penalty wins over weaker native diagnostics',
        () {
      final s = suggestRoute(
        [
          _q(
            'codex',
            [QuotaWindow(label: 'w', usedPercent: 10)],
            pipeHealth: providerPipeHealthThrottled,
          ),
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 70)]),
        ],
        _now,
        pipePenaltyByProvider: const {'codex': 75},
      );

      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      expect(codex.pipeDiscount, 75);
      expect(codex.effectiveHeadroom, 15);
    });

    test('native pipe-health penalty wins over weaker explicit diagnostics',
        () {
      final s = suggestRoute(
        [
          _q(
            'codex',
            [QuotaWindow(label: 'w', usedPercent: 10)],
            pipeHealth: providerPipeHealthThrottled,
          ),
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 70)]),
        ],
        _now,
        pipePenaltyByProvider: const {'codex': 25},
      );

      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      expect(codex.pipeDiscount, providerPipeThrottlePenaltyPercent);
      expect(codex.effectiveHeadroom, 30);
    });

    test('manual quotas ignore native pipe diagnostics', () {
      final s = suggestRoute(
        [
          _q(
            'codex',
            [QuotaWindow(label: 'w', usedPercent: 10)],
            source: providerQuotaManualSource,
            pipeHealth: providerPipeHealthThrottled,
          ),
        ],
        _now,
      );

      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      expect(codex.pipeDiscount, 0);
      expect(codex.effectiveHeadroom, 90);
      expect(codex.toJson().containsKey('pipe_discount_percent'), isFalse);
    });

    test('effective headroom never goes negative', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 90)]), // 10% free
          _local('ollama'),
        ],
        _now,
        burnByProvider: {'codex': 50}, // 10 - 50 -> clamped to 0
      );
      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      expect(codex.effectiveHeadroom, 0);
    });

    test('a recovering (negative) burn does not change headroom', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 40)]), // 60% free
        ],
        _now,
        burnByProvider: {'codex': -5},
      );
      expect(s.recommended!.effectiveHeadroom, closeTo(60, 1e-9));
    });

    test('local runtimes are never discounted', () {
      final s = suggestRoute(
        [_local('ollama')],
        _now,
        burnByProvider: {'ollama': 99},
      );
      expect(s.recommended!.effectiveHeadroom, 100);
      expect(
        s.recommended!.toJson().containsKey('burn_percent_per_hour'),
        isFalse,
      );
    });

    test('without burn data, effective headroom equals raw headroom', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 35)]), // 65% free
        ],
        _now,
      );
      final c = s.recommended!;
      expect(c.effectiveHeadroom, c.headroom);
      expect(c.toJson().containsKey('burn_percent_per_hour'), isFalse);
    });

    test('routing score can prefer slower burn over higher raw headroom', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 10)]), // 90 free
          _q('claude', [QuotaWindow(label: 'w', usedPercent: 60)]), // 40 free
        ],
        _now,
        burnByProvider: {'codex': 10, 'claude': 1},
      );

      expect(s.recommended?.provider, 'claude');
      expect(s.ranked.first.provider, 'claude');
      expect(
        s.ranked.first.routingScore!,
        greaterThan(s.ranked.last.routingScore!),
      );
      expect(
        s.ranked.first.effectiveHeadroom!,
        lessThan(s.ranked.last.effectiveHeadroom!),
      );
    });

    test('routing score is additive JSON provenance', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 35)]),
        ],
        _now,
      );
      final c = s.recommended!;
      expect(c.routingScore, isNotNull);
      expect(c.runwayHours, closeTo(65, 1e-9));
      expect(c.routingScore, closeTo(c.runwayHours! * c.confidence!, 1e-9));
      expect(c.toJson()['routing_score'], c.routingScore);
      expect(c.toJson()['runway_hours'], c.runwayHours);
    });

    test('routing score breakdown is null for local runtimes', () {
      final score = routingScoreBreakdown(
        isLocal: true,
        effectiveHeadroom: 100,
        burnPerHour: null,
        confidence: 1,
      );

      expect(score, isNull);
    });

    test('routing score breakdown separates runway from confidence', () {
      final score = routingScoreBreakdown(
        isLocal: false,
        effectiveHeadroom: 48,
        burnPerHour: 2,
        confidence: 0.75,
      )!;

      expect(score.runwayHours, 24);
      expect(score.confidence, 0.75);
      expect(score.wasteFraction, 0);
      expect(score.wasteBoost, 1);
      expect(score.costPenalty, 0);
      expect(score.costDiscount, 1);
      expect(score.score, 18);
    });

    test('routing score breakdown applies projected-waste boost', () {
      final score = routingScoreBreakdown(
        isLocal: false,
        headroom: 60,
        effectiveHeadroom: 60,
        burnPerHour: 1,
        confidence: 0.6,
        projectedWastePercent: 50,
      )!;

      expect(score.runwayHours, 60);
      expect(score.wasteFraction, closeTo(5 / 6, 1e-9));
      expect(score.wasteBoost,
          closeTo(1 + kDefaultRoutingWasteWeight * 5 / 6, 1e-9));
      expect(score.score, closeTo(43.5, 1e-9));
    });

    test('routing score breakdown applies explicit cost discount', () {
      final score = routingScoreBreakdown(
        isLocal: false,
        effectiveHeadroom: 80,
        burnPerHour: 1,
        confidence: 1,
        costPenalty: 3,
        costWeight: 0.5,
      )!;

      expect(score.runwayHours, 80);
      expect(score.costPenalty, 3);
      expect(score.costDiscount, closeTo(0.4, 1e-9));
      expect(score.score, closeTo(32, 1e-9));
    });

    test('projected waste can break a close subscription tie', () {
      final reset = _now + 10 * 3600;
      final s = suggestRoute(
        [
          _q('codex', [
            QuotaWindow(label: 'weekly', usedPercent: 40, resetsAt: reset),
          ]),
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 30)]),
        ],
        _now,
        burnStatsByProvider: const {
          'codex': BurnStat(perHour: 1, samples: 6),
          'claude': BurnStat(perHour: 1, samples: 6),
        },
      );
      final json = s.toJson();

      expect(s.recommended?.provider, 'codex');
      expect(s.recommended?.projectedWastePercent, closeTo(50, 1e-9));
      expect(s.recommended?.wasteBoost, greaterThan(1));
      expect(json['waste_weight'], kDefaultRoutingWasteWeight);
      expect((json['recommended'] as Map)['projected_waste_percent'], 50.0);
    });

    test('projected waste boost skips unverifiable quota sources', () {
      final reset = _now + 10 * 3600;
      final manual = suggestRoute(
        [
          _q(
            'manual',
            [QuotaWindow(label: 'weekly', usedPercent: 40, resetsAt: reset)],
            source: providerQuotaManualSource,
          ),
        ],
        _now,
        burnStatsByProvider: const {
          'manual': BurnStat(perHour: 1, samples: 6),
        },
      ).recommended!;

      expect(manual.projectedWastePercent, isNull);
      expect(manual.wasteBoost, isNull);
    });

    test('projected waste requires account burn for multi-account providers',
        () {
      final reset = _now + 10 * 3600;
      ProviderQuota account(String name) => ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: name,
            asOf: _now,
            windows: [
              QuotaWindow(label: 'weekly', usedPercent: 40, resetsAt: reset),
            ],
          );

      final s = suggestRoute(
        [account('work'), account('home')],
        _now,
        burnStatsByProvider: const {
          'claude': BurnStat(perHour: 1, samples: 6),
        },
      );

      expect(
        s.ranked.map((candidate) => candidate.projectedWastePercent),
        everyElement(isNull),
      );
      expect(
        s.ranked.map((candidate) => candidate.wasteBoost),
        everyElement(isNull),
      );
    });

    test('explicit cost penalty can break a close subscription tie', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 30)]),
        ],
        _now,
        costPenaltyByProvider: const {'codex': 1},
        costWeight: 1,
      );
      final codex = s.ranked.firstWhere((c) => c.provider == 'codex');
      final json = s.toJson();

      expect(s.recommended?.provider, 'claude');
      expect(s.costWeight, 1);
      expect(codex.costPenalty, 1);
      expect(codex.costDiscount, closeTo(0.5, 1e-9));
      expect(json['cost_weight'], 1.0);
      expect((codex.toJson())['cost_penalty'], 1.0);
      expect((codex.toJson())['cost_discount'], 0.5);
    });
  });

  group('suggestRoute fail-soft fallback and schema', () {
    test('stamps the suggestion schema version', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 30)]),
        ],
        _now,
      );
      expect(s.toJson()['schema'], 'quotabot.suggest.v1');
    });

    test('fallback is a local runtime when one is present', () {
      final s = suggestRoute(
        [
          _q('codex', [QuotaWindow(label: 'w', usedPercent: 30)]),
          _local('ollama'),
        ],
        _now,
      );
      expect(s.fallback.kind, RouteFallbackKind.local);
      expect(s.fallback.provider, 'ollama');
      expect(
        s.fallback.reason,
        'Use ollama through its reachable local-runtime adapter; execution '
        'location and cost are not independently verified.',
      );
      expect(s.explanation, isNot(contains('Skip the pick?')));
      expect((s.toJson()['fallback'] as Map)['kind'], 'local');
    });

    test('fallback is the soonest reset when no local runtime exists', () {
      final s = suggestRoute(
        [
          _q('codex', [
            QuotaWindow(label: 'w', usedPercent: 100, resetsAt: _now + 7200),
          ]),
          _q('claude', [
            QuotaWindow(label: 'w', usedPercent: 100, resetsAt: _now + 3600),
          ]),
        ],
        _now,
      );
      expect(s.fallback.kind, RouteFallbackKind.soonestReset);
      expect(s.fallback.provider, 'claude');
      expect(s.fallback.resetsAt, _now + 3600);
    });

    test('fallback is passthrough when there is no signal at all', () {
      final s = suggestRoute([_q('grok', const [])], _now);
      expect(s.fallback.kind, RouteFallbackKind.passthrough);
      expect(s.fallback.provider, isNull);
      expect(
        s.reason,
        'No live quota data. Run quotabot doctor for provider-specific recovery steps.',
      );
    });

    test('healthy reset-bearing winner keeps the passthrough fallback', () {
      final s = suggestRoute(
        [
          _q('codex', [
            QuotaWindow(
              label: 'w',
              usedPercent: 10,
              resetsAt: _now + 3600,
            ),
          ]), // 90% free
        ],
        _now,
      );
      expect(s.recommended?.provider, 'codex');
      expect(s.fallback.kind, RouteFallbackKind.passthrough);
      expect(s.explanation, isNot(contains('resets soonest')));
      expect(
        (s.toJson()['fallback'] as Map<String, dynamic>)['kind'],
        'passthrough',
      );
    });
  });

  group('nextRefreshSeconds', () {
    test('backs off after empty cycles', () {
      expect(nextRefreshSeconds(const [], _now, failStreak: 1), 3600);
      expect(nextRefreshSeconds(const [], _now, failStreak: 2), 6 * 3600);
    });

    test('a throttled provider backs the fleet off, escalating each cycle', () {
      // A near-cap provider with a near reset would poll fast, but a throttled
      // sibling backs the whole fleet off so quotabot does not pile onto a
      // rate-limited endpoint, and the back-off escalates while it keeps
      // throttling: twenty minutes, then forty, then ninety.
      final nearCap = _q('claude', [
        QuotaWindow(label: 'weekly', usedPercent: 95, resetsAt: _now + 3 * 3600)
      ]);
      expect(nextRefreshSeconds([nearCap], _now), 300);

      final throttled = ProviderQuota.error(
        'codex',
        'Codex',
        'Codex usage read timed out',
        _now,
        pipeHealth: providerPipeHealthThrottled,
      );
      expect(nextRefreshSeconds([nearCap, throttled], _now, throttleStreak: 1),
          1200);
      expect(nextRefreshSeconds([nearCap, throttled], _now, throttleStreak: 2),
          2400);
      expect(nextRefreshSeconds([nearCap, throttled], _now, throttleStreak: 5),
          5400);
    });

    test('an explicit retry-after is honored above the throttle floor', () {
      final nearCap = _q('claude', [
        QuotaWindow(label: 'weekly', usedPercent: 95, resetsAt: _now + 3 * 3600)
      ]);
      final throttled = ProviderQuota.error(
        'codex',
        'Codex',
        'HTTP 429',
        _now,
        pipeHealth: providerPipeHealthThrottled,
        retryAfterSeconds: 1800,
      );
      expect(nextRefreshSeconds([nearCap, throttled], _now, throttleStreak: 1),
          1800);
    });

    test('an imminent reset cannot bypass an ungated provider cooldown', () {
      final imminent = _q('claude',
          [QuotaWindow(label: '5h', usedPercent: 50, resetsAt: _now + 60)]);
      final throttled = ProviderQuota.error(
        'codex',
        'Codex',
        'timed out',
        _now,
        pipeHealth: providerPipeHealthThrottled,
        retryAfterSeconds: 7200,
      );
      expect(nextRefreshSeconds([imminent, throttled], _now), 7200);
      expect(
          nextRefreshSeconds([imminent, throttled], _now,
              providersWithUsageCooldowns: {'codex'}),
          30);
      expect(providerAvailability(throttled, _now).available, isFalse);
    });

    test('polls fast when a reset is imminent', () {
      expect(
        nextRefreshSeconds([
          _q('codex',
              [QuotaWindow(label: '5h', usedPercent: 50, resetsAt: _now + 60)])
        ], _now),
        30,
      );
      expect(
        nextRefreshSeconds([
          _q('codex',
              [QuotaWindow(label: '5h', usedPercent: 50, resetsAt: _now + 300)])
        ], _now),
        60,
      );
    });

    test('watches closely near a cap when the reset is near', () {
      final near = _now + 3 * 3600;
      expect(
        nextRefreshSeconds([
          _q('codex',
              [QuotaWindow(label: 'weekly', usedPercent: 95, resetsAt: near)])
        ], _now),
        300, // The measured balance stays current while the cap is low.
      );
      expect(
        nextRefreshSeconds([
          _q('codex',
              [QuotaWindow(label: 'weekly', usedPercent: 70, resetsAt: near)])
        ], _now),
        300,
      );
    });

    test('weekly-only Codex keeps checking for off-cycle balance changes', () {
      final far = _now + 5 * 86400;
      expect(
        nextRefreshSeconds([
          _q('codex',
              [QuotaWindow(label: 'weekly', usedPercent: 95, resetsAt: far)])
        ], _now),
        300,
      );
      expect(
        nextRefreshSeconds([
          _q('codex',
              [QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: far)])
        ], _now),
        300,
      );
    });

    test('a spent far-reset provider does not speed up a healthy fleet', () {
      // A distant spent window does not need the short reset-confirmation loop.
      final far = _now + 5 * 86400;
      final spent = _q('codex',
          [QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: far)]);
      final healthy = _q('claude', [
        QuotaWindow(
            label: 'weekly', usedPercent: 50, resetsAt: _now + 3 * 86400),
        QuotaWindow(label: '5h', usedPercent: 20, resetsAt: _now + 4 * 3600),
      ]);
      expect(nextRefreshSeconds([spent, healthy], _now), 300);
    });

    test('keeps healthy live quota current despite a distant reset', () {
      expect(
        nextRefreshSeconds([
          _q('claude', [
            QuotaWindow(
                label: 'weekly', usedPercent: 10, resetsAt: _now + 5 * 86400)
          ])
        ], _now),
        300,
      );
    });

    test('stale low quota cannot force fast fleet polling', () {
      final stale = _q(
        'claude',
        [
          QuotaWindow(
            label: 'weekly',
            usedPercent: 99,
            resetsAt: _now + 30,
          ),
        ],
        stale: true,
        asOf: _now - 3 * 86400,
      );
      final healthy = _q('codex', [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 10,
          resetsAt: _now + 5 * 86400,
        ),
      ]);

      expect(nextRefreshSeconds([stale, healthy], _now), 300);
      expect(nextRefreshSeconds([stale], _now), 1200);
      expect(nextRefreshSeconds([stale], _now, failStreak: 1), 3600);
    });

    test('manual quota cannot force fast automatic polling', () {
      final manual = _q(
        'custom-ai',
        [
          QuotaWindow(
            label: 'monthly',
            usedPercent: 99,
            resetsAt: _now + 30,
          ),
        ],
        source: providerQuotaManualSource,
      );
      final healthy = _q('codex', [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 10,
          resetsAt: _now + 5 * 86400,
        ),
      ]);

      expect(nextRefreshSeconds([manual, healthy], _now), 300);
      expect(nextRefreshSeconds([manual], _now), 1200);
    });

    test('failed cycles and recent reset checks honor an ungated Retry-After',
        () {
      final delayed = ProviderQuota.error(
          'antigravity', 'Antigravity', 'metadata unavailable', _now,
          retryAfterSeconds: 48 * 3600);
      final expired = _q('codex', [
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now - 1),
      ]);
      for (final failures in [0, 1, 2, 10]) {
        expect(nextRefreshSeconds([delayed], _now, failStreak: failures),
            48 * 3600);
        expect(
            nextRefreshSeconds([expired, delayed], _now,
                failStreak: failures,
                providersWithUsageCooldowns: {'codex', 'claude', 'grok'}),
            48 * 3600);
      }
    });

    test('fixed cadence retains explicit uncovered retry floors', () {
      final delayed = ProviderQuota.error('claude', 'Claude', 'HTTP 429', _now,
          pipeHealth: providerPipeHealthThrottled, retryAfterSeconds: 7200);
      for (final seconds in [1, 900, 3600]) {
        expect(
            nextRefreshSeconds([delayed], _now,
                fixedIntervalSeconds: seconds, failStreak: 5),
            7200);
        expect(
            nextRefreshSeconds([delayed], _now,
                fixedIntervalSeconds: seconds,
                failStreak: 5,
                providersWithUsageCooldowns: {'claude'}),
            seconds);
      }
      expect(nextRefreshSeconds([delayed], _now, fixedIntervalSeconds: 86400),
          86400);
      expect(
          nextRefreshSeconds([], _now,
              fixedIntervalSeconds: 900, failStreak: 5),
          900);
      expect(nextRefreshSeconds([], _now, fixedIntervalSeconds: 0), 1);
    });

    test('a protected usage cooldown does not delay another live account', () {
      final healthy = _q('codex', [
        QuotaWindow(label: 'weekly', usedPercent: 30, resetsAt: _now + 86400),
      ]);
      final delayed = ProviderQuota.error('claude', 'Claude', 'HTTP 429', _now,
          pipeHealth: providerPipeHealthThrottled, retryAfterSeconds: 7200);
      expect(
          nextRefreshSeconds([healthy, delayed], _now,
              throttleStreak: 9,
              providersWithUsageCooldowns: {'claude', 'codex'}),
          300);
      expect(
          nextRefreshSeconds([delayed], _now,
              failStreak: 9, providersWithUsageCooldowns: {'claude'}),
          7200);
      expect(needsFleetReadBackoff(delayed), isTrue);
      expect(
          needsFleetReadBackoff(delayed,
              providersWithUsageCooldowns: {'claude'}),
          isFalse);
      expect(providerAvailability(delayed, _now).available, isFalse);
    });

    test('a rejected old pool gets bounded confirmation without a refill', () {
      final previous = _q(
          'codex',
          [
            QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now - 1),
          ],
          asOf: _now - 120);
      final freshOldPool = _q('codex', previous.windows);
      final rejected =
          admitQuotaEvidence(freshOldPool, previous, observedAt: _now);
      final pending = rejected.snapshot;
      expect(rejected.shouldPersist, isFalse);
      expect(pending.driftReason, isNotNull);
      expect(pending.asOf, previous.asOf);
      expect(providerAvailability(pending, _now).available, isFalse);
      expect(providerHeadroom(pending, _now), 0);
      expect(nextRefreshSeconds([pending], _now, failStreak: 3), 30);
      expect(nextRefreshSeconds([pending], _now + 120, failStreak: 4), 120);
      expect(
          nextRefreshSeconds([pending], _now + 899, failStreak: 5), 6 * 3600);

      final renewed = _q('codex', [
        QuotaWindow(label: 'weekly', usedPercent: 5, resetsAt: _now + 86400),
      ]);
      final accepted = admitQuotaEvidence(renewed, previous, observedAt: _now);
      expect(accepted.shouldPersist, isTrue);
      expect(providerAvailability(accepted.snapshot, _now).available, isTrue);
      expect(providerHeadroom(accepted.snapshot, _now), 95);
      expect(nextRefreshSeconds([accepted.snapshot], _now), 300);
    });

    test('old or passive reset evidence cannot start a confirmation loop', () {
      final expired = [
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now - 1),
      ];
      for (final row in [
        _q('codex', expired, stale: true, asOf: _now - 3 * 86400),
        _q('cursor', expired),
        _q('custom-ai', expired, source: providerQuotaManualSource),
        _q('codex', expired, asOf: _now + 3600),
        _q('codex', [
          ...expired,
          QuotaWindow(
              label: 'invalid', usedPercent: 20, resetsAt: _now + 500 * 86400),
        ]),
        _q('codex', [
          QuotaWindow(
              label: 'weekly', usedPercent: double.nan, resetsAt: _now - 1),
        ]),
      ]) {
        expect(nextRefreshSeconds([row], _now, failStreak: 1), 3600);
        expect(providerAvailability(row, _now).available, isFalse);
      }
    });

    test('passive-only fleets keep the gentle far-reset cadence', () {
      final passive = _q('cursor', [
        QuotaWindow(
            label: 'monthly', usedPercent: 10, resetsAt: _now + 5 * 86400),
      ]);
      expect(nextRefreshSeconds([passive], _now), 12 * 3600);
    });

    test('pending early-reset confirmation uses bounded 30s/120s cadence', () {
      final olderBaseline = _q(
        'codex',
        [QuotaWindow(label: '5h', usedPercent: 80, resetsAt: _now + 10000)],
        asOf: _now - 3600,
      ).withPendingConfirmation('5h early reset pending confirmation', _now);

      expect(nextRefreshSeconds([olderBaseline], _now, failStreak: 3), 30);
      expect(
          nextRefreshSeconds([olderBaseline], _now + 120, failStreak: 4), 120);
      expect(nextRefreshSeconds([olderBaseline], _now + 900), 300);
      expect(
          nextRefreshSeconds([olderBaseline.asStale('offline')], _now,
              failStreak: 1),
          3600);
    });
  });

  group('strandProbability numeric contract', () {
    // strandProbability is Phi((burn*T - headroom) / (burnSe*T)). With the reset
    // exactly one hour out (T = 1), it reduces to Phi(burn - headroom) for
    // burnSe = 1, so a known (burn - headroom) is a known z-score. This pins the
    // erf / normal-CDF approximation (documented ~1.5e-7 max error) against the
    // tabulated standard normal CDF, which the routing's strand forecast rides
    // on. now = 0, resetsAt = 3600 => T = 1 hour.
    double phi(double z) => strandProbability(10, 10 + z, 1, 3600, 0)!;

    test('matches the standard normal CDF at known z-scores', () {
      expect(strandProbability(10, 10, 1, 3600, 0), closeTo(0.5, 1e-5)); // z=0
      expect(phi(1.0), closeTo(0.8413447, 1e-5));
      expect(phi(1.96), closeTo(0.9750021, 1e-5));
      expect(phi(2.5758), closeTo(0.9950000, 1e-5));
      expect(strandProbability(10, 8.04, 1, 3600, 0), closeTo(0.025, 1e-5));
    });

    test('degenerate and out-of-domain inputs are null or hard 0/1', () {
      expect(strandProbability(50, null, 1, 3600, 0), isNull); // burn unknown
      expect(strandProbability(50, 0, 1, 3600, 0), isNull); // no burn
      expect(strandProbability(50, 10, null, 3600, 0), isNull); // se unknown
      expect(strandProbability(50, 10, 1, null, 0), isNull); // reset unknown
      expect(strandProbability(50, 10, 1, 3600, 3600), isNull); // reset is now
      // Zero standard deviation degenerates to a hard threshold, not NaN.
      expect(strandProbability(10, 20, 0, 3600, 0), 1.0); // burn*T >= headroom
      expect(strandProbability(30, 20, 0, 3600, 0), 0.0); // burn*T < headroom
    });
  });

  group('capabilityVerdict', () {
    final q = _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 10)]);
    ({bool limited, bool budgetLimited, bool blocked, int? resetsAt}) verdict({
      Set<String>? known,
      Set<String>? available,
      Map<String, int> budgetReset = const {},
      int? availabilityResetsAt = 5000,
      ProviderQuota? quota,
    }) =>
        capabilityVerdict(
          quota ?? q,
          quotaKey: 'k',
          knownQuotaKeys: known,
          availableQuotaKeys: available,
          budgetResetByQuotaKey: budgetReset,
          availabilityResetsAt: availabilityResetsAt,
        );

    test('no gate passes through the availability reset', () {
      final v = verdict(); // no capability sets supplied
      expect(v.blocked, isFalse);
      expect(v.limited, isFalse);
      expect(v.budgetLimited, isFalse);
      expect(v.resetsAt, 5000);
    });

    test('default local fallback is not gated by the subscription floor', () {
      final v = verdict(
          quota: _local('ollama'), known: const {}, available: const {});
      expect(v.blocked, isFalse);
    });

    test('gated and present is not blocked and keeps the availability reset',
        () {
      final v = verdict(known: {'k'}, available: {'k'});
      expect(v.blocked, isFalse);
      expect(v.resetsAt, 5000);
    });

    test('absent from the known set is capability-limited with no reset', () {
      final v = verdict(known: const {}, available: const {});
      expect(v.limited, isTrue);
      expect(v.blocked, isTrue);
      expect(v.resetsAt, isNull);
    });

    test('known but budget-spent surfaces the model-budget reset', () {
      final v = verdict(
        known: {'k'},
        available: const {},
        budgetReset: {'k': 7777},
      );
      expect(v.budgetLimited, isTrue);
      expect(v.limited, isFalse);
      expect(v.resetsAt, 7777);
    });

    test('one set alone still defines the gate', () {
      // Only availableQuotaKeys supplied; known falls back to it.
      final present = verdict(known: null, available: {'k'});
      expect(present.blocked, isFalse);
      final absent = verdict(known: null, available: const {});
      expect(absent.limited, isTrue);
    });
  });

  group('flagStalePassiveRolloverEvidence', () {
    test('a passive-local read whose reset has passed is marked stale', () {
      final q = _q('kiro', [
        QuotaWindow(
          label: 'credits',
          usedPercent: 0,
          resetsAt: _now - 12 * 86400,
        ),
      ]);
      // Before flagging, the passed reset launders it into a confident 100% free.
      expect(q.stale, isFalse);
      expect(providerHeadroom(q, _now), 100);

      final flagged = flagStalePassiveRolloverEvidence(q, _now);
      expect(flagged.stale, isTrue);
      expect(flagged.error, contains('predates its reset'));
      expect(flagged.error, contains('12d ago'));
      // Windows are preserved (shown as last-known), scope stays this-machine.
      expect(flagged.windows, hasLength(1));
      expect(flagged.perMachine, isTrue);
      // Routing no longer treats a stale read as usable headroom.
      expect(providerAvailability(flagged, _now).available, isFalse);
    });

    test('a passive-local read with a future reset is left untouched', () {
      final fresh = _q('kiro', [
        QuotaWindow(
          label: 'credits',
          usedPercent: 20,
          resetsAt: _now + 5 * 86400,
        ),
      ]);
      expect(flagStalePassiveRolloverEvidence(fresh, _now).stale, isFalse);

      // A genuinely spent read (future reset, fully used) also stays as-is: it is
      // real evidence, not a stale rollover.
      final spent = _q('kiro', [
        QuotaWindow(
          label: 'credits',
          usedPercent: 100,
          resetsAt: _now + 2 * 86400,
        ),
      ]);
      final spentFlagged = flagStalePassiveRolloverEvidence(spent, _now);
      expect(spentFlagged.stale, isFalse);
      expect(providerHeadroom(spentFlagged, _now), 0);
    });

    test('server-refreshing evidence does not synthesize post-reset quota', () {
      // Even an authoritative observation cannot say what another device used
      // after its captured reset. Preserve the last percent and stop routing
      // until a new provider response supplies the next window.
      final codex = _q('codex', [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 90,
          resetsAt: _now - 3600,
        ),
      ]);
      final flagged = flagStalePassiveRolloverEvidence(codex, _now);
      expect(flagged.stale, isFalse);
      expect(providerHeadroom(flagged, _now), 10);
      expect(providerAvailability(flagged, _now).available, isFalse);
    });

    test('an already-stale or windowless passive-local read is unchanged', () {
      final already = _q(
        'kiro',
        [QuotaWindow(label: 'credits', usedPercent: 0, resetsAt: _now - 86400)],
        stale: true,
      );
      expect(
        identical(flagStalePassiveRolloverEvidence(already, _now), already),
        isTrue,
      );

      final empty = _q('kiro', const []);
      expect(
        identical(flagStalePassiveRolloverEvidence(empty, _now), empty),
        isTrue,
      );
    });
  });

  group('isCapacityRestored', () {
    test('requires trusted post-reset authoritative headroom at or above floor',
        () {
      final healthy = _q(
        'claude',
        [
          QuotaWindow(label: '5h', usedPercent: 40, resetsAt: _now + 3600),
          QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: _now + 86400),
        ],
        sourceClass: ProviderSourceClass.authoritativeLive,
      );
      expect(isCapacityRestored(healthy, _now), isTrue);
      expect(
        bindingWindow(
          _q('claude', [
            QuotaWindow(label: '5h', usedPercent: 0, resetsAt: _now + 3600),
          ]),
          _now,
        )?.label,
        '5h',
      );
      expect(
        isCapacityRestored(healthy, _now, minFreePercent: 70),
        isFalse,
      );

      expect(
        isCapacityRestored(
          healthy.asStale('old'),
          _now,
        ),
        isFalse,
      );
      expect(
        isCapacityRestored(
          ProviderQuota(
            provider: 'codex',
            displayName: 'Codex',
            account: 'default',
            asOf: _now,
            pendingConfirmationReason: '5h early reset pending confirmation',
            pendingConfirmationObservedAt: _now,
            windows: [
              QuotaWindow(label: '5h', usedPercent: 0, resetsAt: _now + 18000),
            ],
          ),
          _now,
        ),
        isFalse,
      );
      expect(
        isCapacityRestored(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'default',
            asOf: _now,
            driftReason: 'early_drop',
            windows: [
              QuotaWindow(label: '5h', usedPercent: 10, resetsAt: _now + 3600),
            ],
          ),
          _now,
        ),
        isFalse,
      );
      expect(
        isCapacityRestored(
          ProviderQuota(
            provider: 'cursor',
            displayName: 'Cursor',
            account: 'default',
            asOf: _now,
            source: 'local',
            perMachine: true,
            sourceClass: ProviderSourceClass.passiveLocalEvidence,
            windows: [
              QuotaWindow(
                  label: 'monthly', usedPercent: 10, resetsAt: _now + 3600),
            ],
          ),
          _now,
        ),
        isFalse,
      );
      expect(
        isCapacityRestored(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'default',
            asOf: _now - 600,
            windows: [
              QuotaWindow(label: '5h', usedPercent: 10, resetsAt: _now - 60),
            ],
          ),
          _now,
        ),
        isFalse,
      );
    });
  });
}
