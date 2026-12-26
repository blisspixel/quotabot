import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/ansi.dart';
import 'package:quotabot_collector/auth/tokens.dart';
import 'package:quotabot_collector/collector.dart'
    show coalesceSupplementalManualQuotas;
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/palette.dart';
import 'package:quotabot_collector/top.dart';
import 'package:test/test.dart';

const _now = 1782000000;

ProviderQuota _q(
  String id,
  List<QuotaWindow> windows, {
  bool stale = false,
  bool ok = true,
  String? error,
  ProviderQuotaKind kind = ProviderQuotaKind.subscription,
  String? status,
  bool active = false,
  String? source,
  bool perMachine = false,
  String? pipeHealth,
  int? httpStatus,
  int? retryAfterSeconds,
  String account = 'a',
  int asOf = _now,
  List<String> details = const [],
  List<ModelInfo> models = const [],
  int resetCreditsAvailable = 0,
}) =>
    ProviderQuota(
      provider: id,
      displayName: id,
      account: account,
      asOf: asOf,
      windows: windows,
      stale: stale,
      ok: ok,
      error: error,
      kind: kind,
      status: status,
      active: active,
      source: source,
      perMachine: perMachine,
      pipeHealth: pipeHealth,
      httpStatus: httpStatus,
      retryAfterSeconds: retryAfterSeconds,
      details: details,
      models: models,
      resetCreditsAvailable: resetCreditsAvailable,
    );

/// Strips ANSI SGR codes so tests can assert on visible text and width.
String _plain(String s) => s.replaceAll(RegExp(r'\x1B\[[0-9;]*m'), '');

List<String> _frame(
  List<ProviderQuota> providers, {
  int width = 80,
  bool color = false,
  String? selected,
  bool inspectModels = false,
  bool compareModels = false,
}) {
  final suggestion = suggestRoute(providers, _now);
  return renderTopFrame(
    providers: providers,
    suggestion: suggestion,
    now: _now,
    width: width,
    color: color,
    clock: '12:00:00',
    selected: selected,
    inspectModels: inspectModels,
    compareModels: compareModels,
  );
}

void main() {
  test('shared capture loses its live label after its reset boundary', () {
    final quota = ProviderQuota.fromJson({
      ..._q('claude', [
        QuotaWindow(label: '5h', usedPercent: 20, resetsAt: _now + 1),
      ]).toJson(),
      'shared_from_capture_at': _now,
    });
    final live = _plain(_frame([quota], width: 120).join('\n'));
    expect(live, contains('live shared'));
    final expired = _plain(renderTopFrame(
      providers: [quota],
      suggestion: suggestRoute([quota], _now + 2),
      now: _now + 2,
      width: 120,
      color: false,
      clock: '12:00:02',
    ).join('\n'));
    expect(expired, contains('unverified'));
    expect(expired, isNot(contains('live shared')));
  });

  test('an Antigravity pool split stays on the unselected top row', () {
    final quota = ProviderQuota(
      provider: 'antigravity',
      displayName: 'Antigravity',
      account: 'a',
      asOf: _now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 0, resetsAt: _now + 1800),
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now + 86400),
      ],
      modelQuotas: const [
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 0,
          resetsAt: _now + 86400,
          windowLabel: 'weekly',
        ),
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 100,
          resetsAt: _now + 86400,
          windowLabel: 'weekly',
        ),
      ],
    );
    final text = _plain(_frame([quota], width: 120).join('\n'));
    expect(text, contains('partial (100% open)'));
    expect(
      text,
      contains(
        'Claude and GPT models weekly: 100% left; Gemini Models weekly: spent',
      ),
    );
    // Partial Antigravity rows omit the redundant anonymous 5h secondary bar.
    expect(text, isNot(contains('100% free   resets 30m')));
  });

  test('cached partial Antigravity row keeps pool summary and read-lock note',
      () {
    final quota = ProviderQuota(
      provider: 'antigravity',
      displayName: 'Antigravity',
      account: 'blisspixel@gmail.com',
      asOf: _now - 3600,
      stale: true,
      error: 'Antigravity usage read already in progress',
      windows: [
        QuotaWindow(label: '5h', usedPercent: 12, resetsAt: _now + 10800),
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now + 23760),
      ],
      modelQuotas: const [
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 62,
          resetsAt: _now + 86400,
          windowLabel: 'weekly',
          note: '5h 88% left',
        ),
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 100,
          resetsAt: _now + 23760,
          windowLabel: 'weekly',
        ),
      ],
    );
    final text = _plain(_frame([quota], width: 120).join('\n'));
    expect(text, contains('partial (38% open)'));
    expect(
      text,
      contains(
        'Gemini Models weekly: 38% left (5h 88% left); Claude and GPT models weekly: spent',
      ),
    );
    expect(
      text,
      contains('live read failed: Antigravity usage read already in progress'),
    );
  });

  for (final value in ['denied', 'future-admission']) {
    test('$value remains visible on ordinary-width measured top rows', () {
      final quota = ProviderQuota.fromJson({
        'provider': 'codex',
        'display_name': 'Codex',
        'account': 'fixture',
        'as_of': _now,
        'request_admission': value,
        'windows': [
          {'label': 'weekly', 'used_percent': 50, 'resets_at': _now + 3600}
        ],
      });
      for (final width in [60, 80, 120]) {
        final output = _frame([quota], width: width).map(_plain).join('\n');
        expect(output, contains('50%'), reason: 'width=$width');
        expect(
            output,
            contains(value == 'denied'
                ? 'requests denied'
                : 'request status unverified'),
            reason: 'width=$width');
        expect(suggestRoute([quota], _now).recommended, isNull);
        expect(output, isNot(contains('50% last')));
      }
    });
  }

  test('spent inline top rows retain denial after their trust tag is omitted',
      () {
    final quota = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'fixture',
      asOf: _now,
      requestAdmission: RequestAdmission.denied,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now + 3600)
      ],
    );
    for (final width in [60, 80, 120]) {
      final lines = _frame([quota], width: width).map(_plain).toList();
      expect(lines.join('\n'), contains('requests denied'),
          reason: 'width=$width');
      expect(lines.join('\n'), contains('spent'));
      expect(lines.every((line) => line.length == width), isTrue);
    }
  });

  test('hidden providers are removed before routing and rendering', () {
    final claude = _q(
      'claude',
      [QuotaWindow(label: 'weekly', usedPercent: 10)],
    );
    final codex = _q(
      'codex',
      [QuotaWindow(label: 'weekly', usedPercent: 30)],
    );
    final visible = filterHiddenProvidersForTop(
      [claude, codex],
      {'claude'},
    );
    final suggestion = suggestRoute(visible, _now);

    expect(visible.map((quota) => quota.provider), ['codex']);
    expect(suggestion.recommended?.provider, 'codex');
  });

  test('account-specific hide leaves the sibling visible', () {
    final work = _q(
      'antigravity',
      [QuotaWindow(label: 'weekly', usedPercent: 10)],
      account: 'work@example.com',
    );
    final home = _q(
      'antigravity',
      [QuotaWindow(label: 'weekly', usedPercent: 20)],
      account: 'home@example.com',
    );
    final visible = filterHiddenProvidersForTop(
      [work, home],
      {'antigravity|work@example.com'},
    );
    expect(visible.map((quota) => quota.account), ['home@example.com']);
  });

  test('header carries the wordmark, pool gauge, and clock', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
    ]);
    expect(_plain(lines.first), contains('quotabot'));
    expect(_plain(lines.first), contains('pool 80% free'));
    expect(_plain(lines.first), contains('12:00:00'));
  });

  test('every line is padded to exactly the terminal width', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
      _q('codex', [QuotaWindow(label: '5h', usedPercent: 95)]),
    ], width: 72);
    for (final line in lines) {
      expect(_plain(line).length, 72, reason: line);
    }
  });

  test('a healthy window renders a bar and the free percent', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
    ]);
    final row = lines.firstWhere((l) => _plain(l).contains('claude'));
    expect(_plain(row), contains('weekly'));
    expect(_plain(row), contains('80% free'));
    expect(row, contains('█')); // some filled portion for 20% used
    expect(row, contains('░')); // and some empty portion
  });

  test('a spent binding window collapses to one line', () {
    final lines = _frame([
      _q('codex', [
        QuotaWindow(label: '5h', usedPercent: 10),
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: _now + 3600),
      ]),
    ]);
    // Filter on the binding label, which only the provider row carries (the
    // footer also mentions codex but not the window label).
    final rows = lines.where((l) => _plain(l).contains('weekly')).toList();
    expect(rows, hasLength(1));
    expect(_plain(rows.first), contains('codex'));
    expect(_plain(rows.first), contains('spent'));
    expect(_plain(rows.first), contains('resets'));
    // The healthy 5h window must not be shown once the week is spent.
    expect(lines.any((l) => _plain(l).contains('5h')), isFalse);
  });

  test('an unused 5h with no reset stays hidden under spent weekly', () {
    final lines = _frame([
      _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 0),
        QuotaWindow(
            label: 'weekly', usedPercent: 100, resetsAt: _now + 2 * 86400),
      ]),
    ]);
    final rows = lines.where((l) => _plain(l).contains('weekly')).toList();
    expect(rows, hasLength(1));
    expect(_plain(rows.first), contains('claude'));
    expect(_plain(rows.first), contains('spent'));
    expect(lines.any((l) => _plain(l).contains('5h')), isFalse);
  });

  test('spent weekly hides leftover 5h even when 5h resets later', () {
    final lines = _frame([
      _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 9, resetsAt: _now + 4 * 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 100, resetsAt: _now + 2 * 3600),
      ]),
    ]);
    expect(lines.any((l) => _plain(l).contains('5h')), isFalse);
    expect(
      lines.any(
          (l) => _plain(l).contains('weekly') && _plain(l).contains('spent')),
      isTrue,
    );
  });

  test('a spent short window still shows the healthy longer window', () {
    final lines = _frame([
      _q('codex', [
        QuotaWindow(label: '5h', usedPercent: 100, resetsAt: _now + 3600),
        QuotaWindow(
            label: 'weekly', usedPercent: 42, resetsAt: _now + 5 * 86400),
      ]),
    ]);
    // The 5h collapses to a spent line...
    final spent = lines.firstWhere((l) => _plain(l).contains('spent'));
    expect(_plain(spent), contains('codex'));
    expect(_plain(spent), contains('5h'));
    // ...but the weekly cap the user faces after 3h stays visible.
    final weekly = lines.where((l) => _plain(l).contains('weekly')).toList();
    expect(weekly, hasLength(1));
    expect(_plain(weekly.first), contains('58% free'));
    expect(_plain(weekly.first), contains('resets'));
  });

  test('rounded-one-percent headroom renders as spent, not free', () {
    final lines = _frame([
      _q('claude', [
        QuotaWindow(label: '5h', usedPercent: 98.6, resetsAt: _now + 3600),
      ]),
    ]);
    final row = _plain(lines.firstWhere((l) => _plain(l).contains('claude')));
    expect(row, contains('spent'));
    expect(row, isNot(contains('1% free')));
  });

  test('a spent card surfaces the reset escape hatch, not only a wait', () {
    // A spent Codex window whose account holds redeemable resets must show that
    // way out instead of only "resets in Xh".
    final lines = _frame([
      _q(
          'codex',
          [
            QuotaWindow(
                label: 'weekly', usedPercent: 100, resetsAt: _now + 3600),
          ],
          resetCreditsAvailable: 2),
    ], width: 100);
    expect(lines.any((l) => _plain(l).contains('spent')), isTrue);
    expect(lines.any((l) => _plain(l).contains('resets available')), isTrue);
  });

  test('the reset escape hatch renders in green, not dim', () {
    final lines = _frame([
      _q(
          'codex',
          [
            QuotaWindow(
                label: 'weekly', usedPercent: 100, resetsAt: _now + 3600),
          ],
          resetCreditsAvailable: 2),
    ], width: 100, color: true);
    final resetLine =
        lines.firstWhere((l) => _plain(l).contains('resets available'));
    // The green SGR code (32) marks it prominent rather than the dim (2) that
    // ordinary detail lines use.
    expect(resetLine, contains('\x1B[32m'));
  });

  test('a local runtime shows its status and local trust scope', () {
    final lines = _frame([
      _q('ollama', const [],
          kind: ProviderQuotaKind.local,
          status: '3 models, llama3 loaded',
          active: true,
          perMachine: true,
          models: const [ModelInfo(id: 'llama3', local: true, loaded: true)]),
    ], width: 100);
    final row = lines.firstWhere((l) => _plain(l).contains('ollama'));
    expect(_plain(row), contains('local'));
    expect(_plain(row), contains('llama3'));
    expect(_plain(row), contains('(local runtime)'));
    expect(_plain(row), isNot(contains('this machine')));
  });

  test('an unloaded local runtime uses ready without repeating local', () {
    final lines = _frame([
      _q(
        'lemonade',
        const [],
        kind: ProviderQuotaKind.local,
        status: 'ready - no model loaded',
        models: const [ModelInfo(id: 'lemonade-local', local: true)],
      ),
    ], width: 100);
    final row =
        _plain(lines.firstWhere((line) => _plain(line).contains('lemonade')));

    expect(row, contains('(local runtime)'));
    expect(row, isNot(contains('(local, local runtime')));
  });

  test('a failed local runtime shows the error and trust state', () {
    final lines = _frame([
      _q('ollama', const [],
          kind: ProviderQuotaKind.local,
          ok: false,
          error: 'runtime offline',
          perMachine: true),
    ], width: 100);
    final row = _plain(lines.firstWhere((l) => _plain(l).contains('ollama')));
    expect(row, contains('runtime offline'));
    expect(row, contains('(local runtime)'));
    expect(row, isNot(contains('this machine')));
  });

  test('a failed read says so instead of faking a bar', () {
    final lines =
        _frame([_q('grok', const [], ok: false, error: 'token expired')]);
    final row = lines.firstWhere((l) => _plain(l).contains('grok'));
    expect(_plain(row), contains('token expired'));
    expect(_plain(row), contains('(error, authoritative, quota plan)'));
    expect(row, isNot(contains('█')));
  });

  test('a stale provider is tagged cached with spend class', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)],
          stale: true),
    ], width: 160);
    expect(
      lines.any(
        (l) => _plain(l).contains('(cached, authoritative, quota plan)'),
      ),
      isTrue,
    );
    expect(_plain(lines.join('\n')), contains('80% free, last known'));
    expect(
      _plain(lines.join('\n')),
      isNot(contains(RegExp(r'80% free(?!,)'))),
    );
  });

  test('a cached spent weekly names the reset without a second last-known line',
      () {
    final lines = _frame([
      _q(
        'claude',
        [
          QuotaWindow(
            label: 'weekly',
            usedPercent: 100,
            resetsAt: _now + 3 * 86400,
          ),
        ],
        stale: true,
        error: 'Claude usage read deferred',
      ),
    ], width: 120);
    final text = lines.map(_plain).join('\n');
    expect(text, contains('spent'));
    expect(text, isNot(contains('was spent')));
    expect(text, isNot(contains('last known')));
    expect(text, isNot(contains('live read failed')));
    expect(
      text,
      matches(RegExp(r'resets (Mon|Tue|Wed|Thu|Fri|Sat|Sun) ')),
    );
  });

  test('a cached spent weekly still names a rate limit', () {
    final text = _plain(
      _frame([
        _q(
          'claude',
          [
            QuotaWindow(
              label: 'weekly',
              usedPercent: 100,
              resetsAt: _now + 3 * 86400,
            ),
          ],
          stale: true,
          error: 'HTTP 429',
          pipeHealth: providerPipeHealthThrottled,
          httpStatus: 429,
        ),
      ], width: 140)
          .join('\n'),
    );
    expect(text, contains('spent'));
    expect(text, isNot(contains('was spent')));
    expect(text, contains('quota check rate limited'));
    expect(text, isNot(contains('showing last known')));
    expect(text, isNot(contains('HTTP 429')));
  });

  test('a stale cloud provider shows the failed live-read reason', () {
    final lines = _frame([
      _q(
        'claude',
        [QuotaWindow(label: 'weekly', usedPercent: 20)],
        stale: true,
        error: 'invalid Claude usage response',
      ),
    ], width: 100);

    final rendered = _plain(lines.join('\n'));
    expect(rendered, contains('80% free, last known'));
    expect(
        rendered, contains('live read failed: invalid Claude usage response'));
  });

  test('rate limits and provider errors have distinct retry copy', () {
    final windows = [QuotaWindow(label: 'weekly', usedPercent: 20)];
    final throttled = _plain(
      _frame([
        _q(
          'claude',
          windows,
          stale: true,
          error: 'HTTP 429',
          pipeHealth: providerPipeHealthThrottled,
          httpStatus: 429,
          retryAfterSeconds: 120,
        ),
      ], width: 100)
          .join('\n'),
    );
    final degraded = _plain(
      _frame([
        _q(
          'antigravity',
          windows,
          stale: true,
          error: 'HTTP 503',
          pipeHealth: providerPipeHealthDegraded,
          httpStatus: 503,
          retryAfterSeconds: 45,
        ),
      ], width: 100)
          .join('\n'),
    );

    expect(
      throttled,
      contains('quota check rate limited, showing last known: HTTP 429'),
    );
    expect(throttled, isNot(contains('provider error')));
    expect(
      degraded,
      contains('quota service error, showing last known: HTTP 503'),
    );
    expect(degraded, isNot(contains('rate limited')));
  });

  test('first-read pushback leads with recovery and keeps a diagnostic', () {
    final rendered = _plain(
      _frame([
        _q(
          'antigravity',
          const [],
          ok: false,
          error: 'Antigravity loadCodeAssist request returned HTTP 429',
          pipeHealth: providerPipeHealthThrottled,
          httpStatus: 429,
          retryAfterSeconds: 120,
        ),
      ], width: 100)
          .join('\n'),
    );

    expect(rendered, contains('quota check rate limited'));
    expect(
      rendered,
      contains(
          'diagnostic: Antigravity loadCodeAssist request returned HTTP 429'),
    );
  });

  test('status fallback surfaces reconnect recovery', () {
    final rendered = _plain(
      _frame([
        _q(
          'antigravity',
          const [],
          status: 'Gemini 3 Pro',
          error: 'Antigravity loadCodeAssist request returned HTTP 403 - run: '
              'quotabot login antigravity',
          httpStatus: 403,
          perMachine: true,
        ),
      ], width: 120)
          .join('\n'),
    );

    expect(rendered, contains('Gemini 3 Pro'));
    expect(rendered, contains('live quota needs reconnecting'));
    expect(rendered, contains('quotabot login antigravity'));
  });

  test('provider drift is distinct from an ordinary cached read', () {
    final trusted = _q(
      'claude',
      [QuotaWindow(label: 'weekly', usedPercent: 20)],
      asOf: _now - 2 * 60 * 60,
    );
    final lines = _frame(
      [trusted.withProviderDrift('weekly reset moved earlier', _now - 30)],
      width: 160,
    );

    expect(
      lines.any((line) => _plain(line)
          .contains('(provider drift 2h, authoritative, quota plan)')),
      isTrue,
    );
    expect(_plain(lines.join('\n')), contains('80% free, last trusted'));
    expect(
      _plain(lines.join('\n')),
      isNot(contains(RegExp(r'80% free(?!,)'))),
    );
  });

  test('legacy no-window quarantine stays labeled provider drift', () {
    final legacy = _q(
      'claude',
      [QuotaWindow(label: 'weekly', usedPercent: 20)],
      asOf: _now - 2 * 60 * 60,
    ).withSuspect('legacy concern').asProviderDriftQuarantine(
          'unresolved legacy provider drift: legacy concern',
          _now - 30,
        );
    final lines = _frame([legacy], width: 100);

    expect(
      lines.any((line) => _plain(line)
          .contains('(provider drift 2h, authoritative, quota plan)')),
      isTrue,
    );
    expect(_plain(lines.join('\n')), isNot(contains('(error,')));
  });

  test('top rows label all six normalized provider source classes', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
      _q(
        'antigravity',
        [QuotaWindow(label: 'weekly', usedPercent: 25)],
        perMachine: true,
      ),
      _q(
        'cursor',
        [QuotaWindow(label: 'monthly', usedPercent: 30)],
        perMachine: true,
      ),
      _q(
        'ollama',
        const [],
        kind: ProviderQuotaKind.local,
        status: 'llama3 loaded',
        active: true,
        perMachine: true,
        models: const [ModelInfo(id: 'llama3', local: true, loaded: true)],
      ),
      _q('nvidia', const [], status: 'free trial available; balance unknown'),
      _q(
        'manual-ai',
        [QuotaWindow(label: 'monthly', usedPercent: 45)],
        source: providerQuotaManualSource,
      ),
      // Narrow enough that every provenance tag is rendered: on a wide terminal
      // the routine live tag is deliberately elided so the meter can grow, which
      // the following test pins.
    ], width: 90);

    expect(
      lines.any(
        (l) => _plain(l).contains('(live, authoritative, quota plan)'),
      ),
      isTrue,
    );
    expect(
      lines.any(
        (l) => _plain(l).contains('(live, this-machine fallback, quota plan)'),
      ),
      isTrue,
    );
    expect(
      lines.any(
        (l) => _plain(l).contains('(live, passive local, metered plan)'),
      ),
      isTrue,
    );
    expect(
      lines.any(
        (l) => _plain(l).contains('(local runtime)'),
      ),
      isTrue,
    );
    expect(
      lines.any((l) => _plain(l).contains('(metadata, status only)')),
      isTrue,
    );
    expect(lines.any((l) => _plain(l).contains('(live, manual)')), isTrue);
    final plain = _plain(lines.join('\n'));
    expect(plain, isNot(contains('local runtime, loaded, this machine')));
    expect(plain, isNot(contains('passive local, metered plan, this machine')));
  });

  test('an authoritative metadata snapshot keeps its normalized provenance',
      () {
    final lines = _frame([
      _q('claude', const [], status: 'quota endpoint unavailable'),
    ], width: 100);
    final row = _plain(lines.firstWhere((l) => _plain(l).contains('claude')));
    expect(row, contains('(metadata, authoritative)'));
    expect(row, isNot(contains('quota plan')));
  });

  test('long status rows drop trust tags before clipping them', () {
    final lines = _frame([
      _q('claude', const [],
          status: 'quota endpoint unavailable while browser is signed out'),
    ], width: 50);
    final row = _plain(lines.firstWhere((l) => _plain(l).contains('claude')));
    expect(row, isNot(contains('(metadata')));
    expect(row, isNot(contains('(met')));
    expect(row.length, 50);
  });

  test('the footer recommends where to route next', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
      _q('codex', [QuotaWindow(label: '5h', usedPercent: 95)]),
    ]);
    final footer = lines.firstWhere((l) => _plain(l).contains('next'));
    expect(_plain(footer), contains('Claude'));
    expect(lines.any((l) => _plain(l).contains('q quit')), isTrue);
  });

  test('color mode emits ANSI codes; plain mode never does', () {
    final providers = [
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
    ];
    expect(_frame(providers, color: true).join(), contains('\x1B['));
    expect(_frame(providers, color: false).join(), isNot(contains('\x1B[')));
  });

  test('a truecolor terminal draws a 24-bit gradient meter', () {
    final out = renderTopFrame(
      providers: [
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 60)]),
      ],
      suggestion: suggestRoute(const [], _now),
      now: _now,
      width: 80,
      color: true,
      clock: '12:00:00',
      depth: ColorDepth.truecolor,
      applyPalette: true,
    ).join();
    expect(out, contains('\x1B[38;2;')); // 24-bit foreground sequence
  });

  test('truecolor depth without a palette uses named ANSI colors', () {
    final out = renderTopFrame(
      providers: [
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 60)]),
      ],
      suggestion: suggestRoute(const [], _now),
      now: _now,
      width: 80,
      color: true,
      clock: '12:00:00',
      depth: ColorDepth.truecolor,
    ).join();
    expect(out, isNot(contains('\x1B[38;2;')));
  });

  test('a palette recolors the truecolor frame (accent shows)', () {
    final providers = [
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 60)]),
    ];
    final synth = renderTopFrame(
      providers: providers,
      suggestion: suggestRoute(providers, _now),
      now: _now,
      width: 80,
      color: true,
      clock: '12:00:00',
      depth: ColorDepth.truecolor,
      palette: paletteFromSpec('nord'),
      applyPalette: true,
    ).join();
    // nord accent is 136;192;208, used for the wordmark.
    expect(synth, contains('\x1B[38;2;136;192;208m'));
    final def = renderTopFrame(
      providers: providers,
      suggestion: suggestRoute(providers, _now),
      now: _now,
      width: 80,
      color: true,
      clock: '12:00:00',
      depth: ColorDepth.truecolor,
    ).join();
    expect(def, isNot(contains('\x1B[38;2;200;120;255m')));
  });

  test('without truecolor the gradient sequence is not used', () {
    final out = renderTopFrame(
      providers: [
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 60)]),
      ],
      suggestion: suggestRoute(const [], _now),
      now: _now,
      width: 80,
      color: true,
      clock: '12:00:00',
      depth: ColorDepth.ansi16,
    ).join();
    expect(out, isNot(contains('\x1B[38;2;')));
  });

  group('detectColorDepth', () {
    test('NO_COLOR forces none even on a terminal', () {
      expect(
        detectColorDepth({'NO_COLOR': '1'}, hasTerminal: true),
        ColorDepth.none,
      );
    });
    test('no terminal is none', () {
      expect(detectColorDepth({}, hasTerminal: false), ColorDepth.none);
    });
    test('COLORTERM=truecolor is truecolor', () {
      expect(
        detectColorDepth({'COLORTERM': 'truecolor'}, hasTerminal: true),
        ColorDepth.truecolor,
      );
    });
    test('a 256-color TERM is ansi256, else ansi16', () {
      expect(
        detectColorDepth({'TERM': 'xterm-256color'}, hasTerminal: true),
        ColorDepth.ansi256,
      );
      expect(
        detectColorDepth({'TERM': 'xterm'}, hasTerminal: true),
        ColorDepth.ansi16,
      );
    });
    test('Windows Terminal and known terminal programs get truecolor', () {
      expect(
        detectColorDepth({'WT_SESSION': 'abc'}, hasTerminal: true),
        ColorDepth.truecolor,
      );
      expect(
        detectColorDepth({'TERM_PROGRAM': 'vscode'}, hasTerminal: true),
        ColorDepth.truecolor,
      );
    });
  });

  test('the updated label appears in the footer', () {
    final out = renderTopFrame(
      providers: [
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
      ],
      suggestion: suggestRoute(const [], _now),
      now: _now,
      width: 80,
      color: false,
      clock: '12:00:00',
      updated: 'updated 5s ago',
    ).join();
    expect(_plain(out), contains('updated 5s ago'));
  });

  test('Claude glance includes a Fable bar under shared windows', () {
    final q = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'a',
      asOf: _now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 3, resetsAt: _now + 3600),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 94,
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
    final text = _frame([q], width: 110).map(_plain).join('\n');
    expect(text, contains('5h'));
    expect(text, contains('weekly'));
    expect(text, contains('fable'));
    expect(text, contains('  6% free'));
    expect(text, contains('  0% free'));
  });

  test('spent weekly glance is spent plus reset, without leftover 5h or Fable',
      () {
    final q = ProviderQuota(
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
    final text = _frame([q], width: 110).map(_plain).join('\n');
    expect(text, contains('spent'));
    expect(text, contains('resets'));
    expect(text, isNot(contains('5h')));
    expect(text, isNot(contains('fable')));
    final selected =
        _frame([q], width: 110, selected: 'claude').map(_plain).join('\n');
    expect(selected, isNot(contains('fable')));
  });

  test('Codex Spark waits for the selected top row', () {
    final q = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'a',
      asOf: _now,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 63,
          resetsAt: _now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'GPT-5.3-Codex-Spark',
          usedPercent: 0,
          resetsAt: _now + 6 * 86400,
        ),
      ],
    );
    expect(
      _frame([q], width: 110).map(_plain).join('\n'),
      isNot(contains('GPT-5.3')),
    );
    expect(
      _frame([q], width: 110, selected: 'codex').map(_plain).join('\n'),
      contains('GPT-5.3'),
    );
  });

  test('cloud notes wait for the selected top row', () {
    final q = _q(
      'grok',
      [QuotaWindow(label: 'weekly', usedPercent: 33, resetsAt: _now + 86400)],
      details: const [
        'Personal account',
        'Prepaid and on-demand balances do not increase included quota.',
      ],
    );
    expect(
      _frame([q], width: 110).map(_plain).join('\n'),
      isNot(contains('Personal account')),
    );
    expect(
      _frame([q], width: 110, selected: 'grok').map(_plain).join('\n'),
      contains('Personal account'),
    );
  });

  test('last-known low weekly still paints as last known, not a blank row', () {
    final q = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'a',
      asOf: _now - 21 * 3600,
      stale: true,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 94,
          resetsAt: _now + 2 * 86400,
        ),
      ],
    );
    final text = _frame([q], width: 110).map(_plain).join('\n');
    expect(text, contains('6% free, last known'));
    expect(text, contains('█'));
  });

  test('local runtime glance keeps free VRAM; inventory waits for selection',
      () {
    final q = ProviderQuota(
      provider: 'ollama',
      displayName: 'Ollama',
      account: 'local',
      asOf: _now,
      kind: ProviderQuotaKind.local,
      status: 'qwen loaded',
      active: true,
      details: const [
        '4 GB GPU resident . 32K running context',
        '3 installed . 18 GB on disk',
        'Local host RAM 16.0 GB of 64.0 GB used (25%)',
        'Local host VRAM 4.0 GB of 12.0 GB used (33%) . GeForce RTX 4070',
      ],
      localHardware: const LocalHardwareInfo(
        asOf: _now,
        gpuMemoryTotalBytes: 12 * 1024 * 1024 * 1024,
        gpuMemoryAvailableBytes: 8 * 1024 * 1024 * 1024,
      ),
    );
    final glance = _frame([q]).map(_plain).join('\n');
    expect(glance, contains('qwen loaded'));
    expect(glance, contains('VRAM 8.0 GB free of 12.0 GB'));
    expect(glance, isNot(contains('GPU resident')));
    expect(glance, isNot(contains('on disk')));
    expect(glance, isNot(contains('Local host RAM')));

    final selected = _frame([q], selected: 'ollama').map(_plain).join('\n');
    expect(selected, contains('GPU resident'));
    expect(selected, contains('on disk'));
    expect(selected, contains('Local host RAM'));
  });

  group('forward-looking forecast', () {
    test('a burning provider shows a strand forecast on its binding window',
        () {
      final providers = [
        _q('codex', [
          QuotaWindow(label: '5h', usedPercent: 70, resetsAt: _now + 3600),
        ]),
      ];
      // 30% free, burning 40%/hr (se 5) for an hour: a near-certain strand.
      final suggestion = suggestRoute(providers, _now, burnStatsByProvider: {
        'codex': const BurnStat(perHour: 40, sePerHour: 5, samples: 10),
      });
      final lines = renderTopFrame(
        providers: providers,
        suggestion: suggestion,
        now: _now,
        width: 100,
        color: false,
        clock: '12:00:00',
      );
      final row = lines.firstWhere((l) => _plain(l).contains('codex'));
      expect(_plain(row), contains('strand'));
    });

    test('shows time-to-empty when burning but a strand cannot be computed',
        () {
      final providers = [
        _q('codex', [QuotaWindow(label: '5h', usedPercent: 20)]), // 80% free
      ];
      // Burn but no standard error and no reset, so strand is null: fall back to
      // a plain time-to-empty (80% / 10%/hr = ~8h).
      final suggestion = suggestRoute(providers, _now, burnStatsByProvider: {
        'codex': const BurnStat(perHour: 10, samples: 3),
      });
      final lines = renderTopFrame(
        providers: providers,
        suggestion: suggestion,
        now: _now,
        width: 100,
        color: false,
        clock: '12:00:00',
      );
      final row = lines.firstWhere((l) => _plain(l).contains('codex'));
      expect(_plain(row), contains('left'));
    });

    test('no forecast is invented without burn history', () {
      final lines = _frame([
        _q('codex', [
          QuotaWindow(label: '5h', usedPercent: 70, resetsAt: _now + 3600),
        ]),
      ], width: 100);
      expect(lines.any((l) => _plain(l).contains('strand')), isFalse);
      expect(lines.any((l) => _plain(l).contains('left')), isFalse);
    });

    test('multi-account forecasts stay on the matching account row', () {
      final providers = [
        _q(
          'codex',
          [QuotaWindow(label: '5h', usedPercent: 70, resetsAt: _now + 3600)],
          account: 'work@example.com',
        ),
        _q(
          'codex',
          [QuotaWindow(label: '5h', usedPercent: 70, resetsAt: _now + 3600)],
          account: 'home@example.com',
        ),
      ];
      final suggestion = suggestRoute(providers, _now, burnStatsByProvider: {
        quotaIdentityKey('codex', 'work@example.com'):
            const BurnStat(perHour: 40, sePerHour: 5, samples: 10),
      });
      final lines = renderTopFrame(
        providers: providers,
        suggestion: suggestion,
        now: _now,
        width: 120,
        color: false,
        clock: '12:00:00',
      ).map(_plain).toList();
      final workRow = lines.firstWhere((l) => l.contains('@work@example.com'));
      final homeRow = lines.firstWhere((l) => l.contains('@home@example.com'));
      expect(workRow, contains('strand'));
      expect(homeRow, isNot(contains('strand')));
    });

    test('mixed forecast rows keep trust tags aligned', () {
      final providers = [
        _q(
          'codex',
          [QuotaWindow(label: '5h', usedPercent: 70, resetsAt: _now + 3600)],
          account: 'aa@example.com',
        ),
        _q(
          'codex',
          [QuotaWindow(label: '5h', usedPercent: 70, resetsAt: _now + 3600)],
          account: 'bb@example.com',
        ),
      ];
      final suggestion = suggestRoute(providers, _now, burnStatsByProvider: {
        quotaIdentityKey('codex', 'aa@example.com'):
            const BurnStat(perHour: 40, sePerHour: 5, samples: 10),
      });
      final lines = renderTopFrame(
        providers: providers,
        suggestion: suggestion,
        now: _now,
        width: 120,
        color: false,
        clock: '12:00:00',
      ).map(_plain).toList();
      final forecastRow =
          lines.firstWhere((l) => l.contains('@aa@example.com'));
      final quietRow = lines.firstWhere((l) => l.contains('@bb@example.com'));
      expect(forecastRow, contains('strand'));
      expect(quietRow, isNot(contains('strand')));
      expect(forecastRow.indexOf('(live'), quietRow.indexOf('(live'));
    });
  });

  group('width degradation', () {
    List<ProviderQuota> burning() => [
          _q('codex', [
            QuotaWindow(label: '5h', usedPercent: 70, resetsAt: _now + 3600),
          ]),
        ];
    RouteSuggestion sug(List<ProviderQuota> ps) =>
        suggestRoute(ps, _now, burnStatsByProvider: {
          'codex': const BurnStat(perHour: 40, sePerHour: 5, samples: 10),
        });
    List<String> at(int width) {
      final ps = burning();
      return renderTopFrame(
        providers: ps,
        suggestion: sug(ps),
        now: _now,
        width: width,
        color: false,
        clock: '12:00:00',
      );
    }

    String rowAt(int width) =>
        _plain(at(width).firstWhere((l) => _plain(l).contains('codex')));

    test('a wide frame shows bar, reset, and forecast', () {
      final row = rowAt(100);
      expect(row, contains('resets'));
      expect(row, contains('strand'));
    });

    test('a narrow frame drops the forecast column before the reset', () {
      final row = rowAt(64);
      expect(row, contains('resets'));
      expect(row, isNot(contains('strand')));
      expect(row, isNot(contains('stra')), reason: 'no mid-word clipping');
    });

    test('cloud trust tags yield whole before clipping on narrow frames', () {
      final lines = _frame([
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
      ], width: 54)
          .map(_plain)
          .toList();
      final row = lines.firstWhere((l) => l.contains('claude'));
      expect(row, isNot(contains('(live')));
      expect(row, isNot(contains('quota p')));
    });

    test('a very narrow frame drops the reset countdown too', () {
      final row = rowAt(50);
      expect(row, isNot(contains('resets')));
      expect(row, contains('% free'));
    });

    test('the footer yields whole key hints, never clipped ones', () {
      final ps = burning();
      final footer = _plain(renderTopFrame(
        providers: ps,
        suggestion: sug(ps),
        now: _now,
        width: 46,
        color: false,
        clock: '12:00:00',
        updated: 'updated 3s ago',
        sort: 'default',
        hidden: 2,
        copied: 'claude',
      ).last);
      expect(footer, contains('q quit'));
      expect(footer, contains('r refresh'));
      // Dropped segments disappear entirely; nothing is cut mid-hint.
      expect(footer, isNot(contains('updated')));
      expect(footer, isNot(contains('usage tokens')));
      expect(_plain(footer).length, 46);
    });
  });

  test('a stale snapshot is tagged with the age of its cache', () {
    final q = ProviderQuota(
      provider: 'codex',
      displayName: 'codex',
      account: 'a',
      asOf: _now - 8 * 3600,
      stale: true,
      windows: [QuotaWindow(label: '5h', usedPercent: 44)],
    );
    final lines = _frame([q], width: 160);
    expect(
      lines.any(
        (l) => _plain(l).contains('(cached 8h, authoritative, quota plan)'),
      ),
      isTrue,
    );
    expect(_plain(lines.join('\n')), contains('56% free, last known'));
  });

  test('a stale snapshot does not roll passed resets to full headroom', () {
    final q = ProviderQuota(
      provider: 'claude',
      displayName: 'claude',
      account: 'a',
      asOf: _now - 8 * 3600,
      stale: true,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 80,
          resetsAt: _now - 3600,
        ),
      ],
    );

    final rendered = _plain(_frame([q], width: 90).join('\n'));
    expect(rendered, contains('20% free, last known'));
    expect(rendered, isNot(contains('100% free, last known')));
  });

  test('the pool gauge ignores stale cached cloud headroom', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)],
          stale: true),
      _q('codex', [QuotaWindow(label: 'weekly', usedPercent: 60)]),
    ], width: 90);
    expect(_plain(lines.first), contains('pool 40% free'));
  });

  test('the route line drops the reason\'s redundant "Use <provider>"', () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
    ], width: 100);
    final route = _plain(lines.firstWhere((l) => _plain(l).contains('next')));
    expect(route, contains('Claude'));
    expect(route, isNot(contains('Use claude')));
  });

  test('a long route reason yields at a word boundary with an ellipsis', () {
    final providers = [
      _q('ollama', const [], kind: ProviderQuotaKind.local, status: 'ready'),
      _q('codex', [QuotaWindow(label: '5h', usedPercent: 99)]),
    ];
    final lines = _frame(providers, width: 56);
    final route = _plain(lines.firstWhere((l) => _plain(l).contains('next')));
    expect(route.trimRight(), endsWith('...'));
    expect(route.length, 56);
  });

  test('duplicate-provider rows are labeled with their accounts', () {
    ProviderQuota grok(String account, double used) => ProviderQuota(
          provider: 'grok',
          displayName: 'Grok',
          account: account,
          asOf: _now,
          windows: [QuotaWindow(label: 'weekly', usedPercent: used)],
        );
    final lines = _frame(
      [grok('work@example.com', 57), grok('home@example.com', 22)],
      width: 110,
    );
    expect(lines.any((l) => _plain(l).contains('@work@example.com')), isTrue);
    expect(lines.any((l) => _plain(l).contains('@home@example.com')), isTrue);
    final route = _plain(lines.firstWhere((l) => _plain(l).contains('next')));
    expect(route, contains('Grok @home@example.com'));
    final narrow = _frame(
      [grok('work@example.com', 57), grok('home@example.com', 22)],
      width: 76,
    );
    expect(
      narrow.any((l) => _plain(l).contains('@work@example.com')),
      isTrue,
    );
    // A single-account provider stays unlabeled.
    final single = _frame([grok('work@example.com', 57)], width: 110);
    expect(single.any((l) => _plain(l).contains('@work@example.com')), isFalse);
  });

  test('same-identity manual quota renders as one authoritative CLI row', () {
    final providers = coalesceSupplementalManualQuotas([
      _q(
        'claude',
        [QuotaWindow(label: 'weekly', usedPercent: 25)],
        account: 'work@example.com',
      ),
      _q(
        'claude',
        [QuotaWindow(label: 'monthly', usedPercent: 80)],
        account: 'work@example.com',
        source: providerQuotaManualSource,
      ),
    ]);
    final text = _frame(providers, width: 110, selected: 'claude')
        .map(_plain)
        .join('\n');

    expect(providers, hasLength(1));
    expect(RegExp(r'^[> ] claude', multiLine: true).allMatches(text),
        hasLength(1));
    expect(text, contains('weekly'));
    expect(
      text,
      contains('Self-reported manual quota is also configured'),
    );
    expect(text, isNot(contains('monthly')));
  });

  test('spent duplicate rows keep trust tags when no bar is rendered', () {
    ProviderQuota grok(String account, double used) => ProviderQuota(
          provider: 'grok',
          displayName: 'Grok',
          account: account,
          asOf: _now,
          windows: [QuotaWindow(label: 'weekly', usedPercent: used)],
        );
    final lines = _frame(
      [grok('work@example.com', 100), grok('home@example.com', 75)],
      width: 86,
    );
    final spentRow = _plain(lines.firstWhere((l) => l.contains('spent')));
    expect(spentRow, contains('(live, authoritative, quota plan)'));
    expect(spentRow, contains('@work@example.com'));
  });

  test('status-only duplicate rows keep account labels when reset is absent',
      () {
    ProviderQuota grok(String account, String status) => ProviderQuota(
          provider: 'grok',
          displayName: 'Grok',
          account: account,
          asOf: _now,
          status: status,
          windows: const [],
        );
    final lines = _frame(
      [
        grok('work@example.com', 'balance unknown'),
        grok('home@example.com', 'balance unknown'),
      ],
      width: 68,
    );
    expect(
      lines.any((l) => _plain(l).contains('@work@example.com')),
      isTrue,
    );
    expect(
      lines.any((l) => _plain(l).contains('@home@example.com')),
      isTrue,
    );
  });

  test('duplicate opaque accounts stay off the glance and never show digests',
      () {
    final first = opaqueCredentialIdentity('claude', 'top-grant-a');
    final second = opaqueCredentialIdentity('claude', 'top-grant-b');
    ProviderQuota claude(String account, double used) => ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: account,
          asOf: _now,
          windows: [QuotaWindow(label: 'weekly', usedPercent: used)],
        );
    final text = _frame(
      [claude(first, 20), claude(second, 40)],
      width: 110,
    ).map(_plain).join('\n');

    expect(text, isNot(contains('@${quotaAccountDisplayLabel(first)}')));
    expect(text, isNot(contains('@${quotaAccountDisplayLabel(second)}')));
    expect(text, isNot(contains(quotaAccountDisplayLabel(first))));
    expect(text, isNot(contains(quotaAccountDisplayLabel(second))));
    expect(text, isNot(contains(first)));
    expect(text, isNot(contains(second)));
  });

  test('the route account tag yields whole before clipping', () {
    ProviderQuota grok(String account, double used) => ProviderQuota(
          provider: 'grok',
          displayName: 'Grok',
          account: account,
          asOf: _now,
          windows: [QuotaWindow(label: 'weekly', usedPercent: used)],
        );
    final lines = _frame(
      [
        grok('very-long-work-account@example.com', 22),
        grok('home@example.com', 57)
      ],
      width: 58,
    );
    final route = _plain(lines.firstWhere((l) => l.contains('next')));
    expect(route, isNot(contains('@very-long')));
    expect(route, isNot(contains('@very')));
    expect(route.length, 58);
  });

  test('selection in a multi-account fleet marks only the matching account',
      () {
    ProviderQuota grok(String account) => ProviderQuota(
          provider: 'grok',
          displayName: 'Grok',
          account: account,
          asOf: _now,
          windows: [QuotaWindow(label: 'weekly', usedPercent: 40)],
        );
    final providers = [grok('work@example.com'), grok('home@example.com')];
    final lines = renderTopFrame(
      providers: providers,
      suggestion: suggestRoute(providers, _now),
      now: _now,
      width: 110,
      color: false,
      clock: '12:00:00',
      selected: 'grok',
      selectedAccount: 'home@example.com',
    );
    final cursors = lines.where((l) => _plain(l).startsWith('> ')).toList();
    expect(cursors, hasLength(1));
    expect(_plain(cursors.single), contains('@home@example.com'));
  });

  test('the local trust tag yields before a long local status clips', () {
    final q = _q('ollama', const [],
        kind: ProviderQuotaKind.local,
        status: 'qwen2.5-coder 7B Q4_K_M loaded',
        active: true,
        perMachine: true,
        models: const [
          ModelInfo(id: 'qwen2.5-coder', local: true, loaded: true),
        ]);
    final wide = _frame([q], width: 110);
    final narrow = _frame([q], width: 60);
    expect(
      wide.any((l) => _plain(l).contains('(local runtime)')),
      isTrue,
    );
    final row =
        _plain(narrow.firstWhere((l) => _plain(l).contains('qwen2.5-coder')));
    expect(row, isNot(contains('local runtime')));
    expect(row, isNot(contains('local run')), reason: 'no clipped tag');
    expect(row, contains('loaded'));
  });

  test('inspecting models on a selected local runtime lists loaded first', () {
    final lines = _frame([
      _q(
        'ollama',
        const [],
        kind: ProviderQuotaKind.local,
        status: 'ready',
        active: true,
        perMachine: true,
        models: const [
          ModelInfo(
            id: 'cold-model',
            local: true,
            contextTokens: 8192,
          ),
          ModelInfo(
            id: 'llama3',
            local: true,
            loaded: true,
            tools: true,
            contextTokens: 32768,
          ),
        ],
      ),
    ], width: 100, selected: 'ollama', inspectModels: true);
    final plain = lines.map(_plain).toList();
    expect(plain.any((line) => line.contains('MODELS 2')), isTrue);
    expect(
      plain.any((line) => line.contains('Loaded first, then installed')),
      isTrue,
    );
    final llama = plain.firstWhere((line) => line.contains('llama3'));
    final cold = plain.firstWhere((line) => line.contains('cold-model'));
    expect(plain.indexOf(llama), lessThan(plain.indexOf(cold)));
    expect(llama, contains('loaded'));
    expect(llama, contains('32K'));
    expect(llama, contains('tools'));
    expect(cold, contains('cold'));
    expect(plain.last, contains('models:on'));
  });

  for (final status in [null, 'ready - no model loaded']) {
    test('legacy load state does not prove terminal readiness with $status',
        () {
      final quota = ProviderQuota.fromJson({
        ..._q('ollama', const [], kind: ProviderQuotaKind.local).toJson(),
        if (status != null) 'status': status,
        'models': [
          {'id': 'legacy', 'local': true},
        ],
      });
      final plain = _frame([quota], width: 100).map(_plain).join('\n');
      expect(plain, contains('reachable - load state unknown'));
      expect(plain, isNot(contains('ready')));
      expect(plain, isNot(contains('no model loaded')));
    });
  }

  test('inspecting unknown load state does not imply cold or a host fit', () {
    final plain = _frame([
      _q(
        'ollama',
        const [],
        kind: ProviderQuotaKind.local,
        models: const [
          ModelInfo(id: 'unobserved', local: true, loadedStateKnown: false),
        ],
      ),
    ], width: 120, selected: 'ollama', inspectModels: true)
        .map(_plain)
        .join('\n');
    expect(plain, contains('unobserved  load-unknown  ctx?'));
    expect(plain, contains('load state unknown; fit unknown'));
    expect(plain, isNot(contains('cold')));
  });

  test('inspecting a non-text model explains its generation exclusion', () {
    final plain = _frame([
      _q(
        'lemonade',
        const [],
        kind: ProviderQuotaKind.local,
        models: const [
          ModelInfo(id: 'image-model', local: true, textGeneration: false),
        ],
      ),
    ], width: 120, selected: 'lemonade', inspectModels: true)
        .map(_plain)
        .join('\n');
    expect(plain, contains('image-model'));
    expect(plain, contains('non-text deployment; excluded from generation'));
    expect(plain, isNot(contains('embedding; excluded from generation')));
  });

  test('inspecting models on a cloud row tells you to select a local runtime',
      () {
    final lines = _frame([
      _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
    ], width: 80, selected: 'claude', inspectModels: true);
    final plain = lines.map(_plain).join('\n');
    expect(plain, contains('Select a local runtime, then m'));
    expect(plain, isNot(contains('Loaded first')));
  });

  test(
      'a large local inventory keeps a remainder instead of flooding the frame',
      () {
    final models = [
      for (var i = 0; i < 11; i++)
        ModelInfo(
          id: i == 0 ? 'loaded-model' : 'cold-$i',
          local: true,
          loaded: i == 0,
        ),
    ];
    final lines = _frame([
      _q(
        'ollama',
        const [],
        kind: ProviderQuotaKind.local,
        status: 'ready',
        active: true,
        perMachine: true,
        models: models,
      ),
    ], width: 90, selected: 'ollama', inspectModels: true);
    final plain = lines.map(_plain).toList();
    expect(plain.any((line) => line.contains('MODELS 11')), isTrue);
    expect(plain.any((line) => line.contains('Showing 8 of 11')), isTrue);
    expect(plain.any((line) => line.contains('+3 more in quotabot models')),
        isTrue);
    expect(plain.where((line) => line.contains('cold-')).length, 7);
    for (final line in lines) {
      expect(_plain(line).length, 90, reason: line);
    }
  });

  test('an empty fleet still renders a usable frame', () {
    final lines = _frame(const [], width: 60);
    expect(
        lines.any((l) => _plain(l).contains('no providers detected')), isTrue);
    expect(
      lines.any((l) => _plain(l).contains('run quotabot doctor')),
      isTrue,
    );
    for (final line in lines) {
      expect(_plain(line).length, 60);
    }
  });

  test('a narrow terminal never overflows its width', () {
    final lines = _frame([
      _q('antigravity', [QuotaWindow(label: 'weekly', usedPercent: 50)]),
    ], width: 30);
    for (final line in lines) {
      expect(_plain(line).length, 30, reason: line);
    }
  });

  test('a sub-24-column terminal never overflows its width', () {
    final lines = _frame([
      _q('antigravity', [QuotaWindow(label: 'weekly', usedPercent: 50)]),
    ], width: 20);
    for (final line in lines) {
      expect(_plain(line).length, 20, reason: line);
    }
  });

  group('sortProvidersForTop', () {
    // Three clouds with distinct headroom and resets, plus a local runtime.
    List<ProviderQuota> fleet() => [
          _q('claude', [
            QuotaWindow(
                label: 'weekly', usedPercent: 30, resetsAt: _now + 3000),
          ]), // 70% free
          _q('codex', [
            QuotaWindow(label: '5h', usedPercent: 90, resetsAt: _now + 1000),
          ]), // 10% free, soonest reset
          _q('grok', [
            QuotaWindow(label: '5h', usedPercent: 60, resetsAt: _now + 5000),
          ]), // 40% free, latest reset
          _q('ollama', const [],
              kind: ProviderQuotaKind.local, status: 'ready'),
        ];

    List<String> order(List<ProviderQuota> ps) =>
        [for (final q in ps) q.provider];

    test('default order leaves the fleet untouched', () {
      final ps = fleet();
      final out = sortProvidersForTop(
          ps, suggestRoute(ps, _now), _now, TopSort.defaultOrder);
      expect(order(out), ['claude', 'codex', 'grok', 'ollama']);
    });

    test('headroom puts the most free cloud first and sinks the local', () {
      final ps = fleet();
      final out = sortProvidersForTop(
          ps, suggestRoute(ps, _now), _now, TopSort.headroom);
      expect(order(out), ['claude', 'grok', 'codex', 'ollama']);
    });

    test('reset puts the soonest-resetting window first', () {
      final ps = fleet();
      final out =
          sortProvidersForTop(ps, suggestRoute(ps, _now), _now, TopSort.reset);
      expect(order(out).take(3).toList(), ['codex', 'claude', 'grok']);
    });

    test('burn floats the fastest-burning provider up, others hold order', () {
      final ps = fleet();
      final sug = suggestRoute(ps, _now, burnStatsByProvider: const {
        'grok': BurnStat(perHour: 30, sePerHour: 5, samples: 8),
        'claude': BurnStat(perHour: 5, sePerHour: 2, samples: 8),
      });
      final out = sortProvidersForTop(ps, sug, _now, TopSort.burn);
      // grok burns fastest, then claude; codex (no burn) and the local sink,
      // keeping their original relative order.
      expect(order(out), ['grok', 'claude', 'codex', 'ollama']);
    });

    test('burn sort uses account-scoped stats for duplicate providers', () {
      final ps = [
        _q('codex', [QuotaWindow(label: '5h', usedPercent: 30)],
            account: 'home@example.com'),
        _q('codex', [QuotaWindow(label: '5h', usedPercent: 30)],
            account: 'work@example.com'),
      ];
      final sug = suggestRoute(ps, _now, burnStatsByProvider: {
        quotaIdentityKey('codex', 'work@example.com'):
            const BurnStat(perHour: 30, sePerHour: 5, samples: 8),
      });
      final out = sortProvidersForTop(ps, sug, _now, TopSort.burn);
      expect([for (final q in out) q.account],
          ['work@example.com', 'home@example.com']);
    });

    test('an unrankable sort keeps the fleet stable (no burn history)', () {
      final ps = fleet();
      final out =
          sortProvidersForTop(ps, suggestRoute(ps, _now), _now, TopSort.burn);
      expect(order(out), ['claude', 'codex', 'grok', 'ollama']);
    });

    test('stale cached providers do not lead headroom sort', () {
      final ps = [
        _q(
            'grok',
            [
              QuotaWindow(label: 'weekly', usedPercent: 1),
            ],
            stale: true),
        _q('claude', [
          QuotaWindow(label: 'weekly', usedPercent: 30),
        ]),
      ];
      final out = sortProvidersForTop(
          ps, suggestRoute(ps, _now), _now, TopSort.headroom);
      expect(order(out), ['claude', 'grok']);
    });

    test('the footer shows the active sort label', () {
      final ps = fleet();
      final lines = renderTopFrame(
        providers: ps,
        suggestion: suggestRoute(ps, _now),
        now: _now,
        width: 100,
        color: false,
        clock: '12:00:00',
        sort: TopSort.headroom.label,
      );
      expect(lines.any((l) => _plain(l).contains('sort:headroom')), isTrue);
    });
  });

  group('TopSort', () {
    test('next cycles through every mode and wraps to the start', () {
      final seen = <TopSort>[];
      var m = TopSort.defaultOrder;
      for (var i = 0; i < TopSort.values.length; i++) {
        seen.add(m);
        m = m.next;
      }
      expect(seen.toSet(), TopSort.values.toSet());
      expect(m, TopSort.defaultOrder);
    });

    test('parse accepts names, labels, and aliases; rejects junk', () {
      expect(TopSort.parse('headroom'), TopSort.headroom);
      expect(TopSort.parse('strand risk'), TopSort.strand);
      expect(TopSort.parse('risk'), TopSort.strand);
      expect(TopSort.parse('FLEET'), TopSort.defaultOrder);
      expect(TopSort.parse('nope'), isNull);
    });
  });

  group('interactive top', () {
    test('osc52Copy wraps base64 in the OSC 52 clipboard escape', () {
      // "claude" -> base64 "Y2xhdWRl".
      expect(osc52Copy('claude'), '\x1B]52;c;Y2xhdWRl\x07');
    });

    test('moveSelection clamps within range and handles an empty list', () {
      expect(moveSelection(0, 1, 3), 1);
      expect(moveSelection(2, 1, 3), 2); // clamped at the end
      expect(moveSelection(0, -1, 3), 0); // clamped at the start
      expect(moveSelection(5, 0, 3), 2); // an out-of-range start is clamped
      expect(moveSelection(0, 1, 0), -1); // nothing to select
    });

    test('the selected provider row is marked with a cursor', () {
      final providers = [
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
        _q('codex', [QuotaWindow(label: '5h', usedPercent: 40)]),
      ];
      final lines = renderTopFrame(
        providers: providers,
        suggestion: suggestRoute(providers, _now),
        now: _now,
        width: 80,
        color: false,
        clock: '12:00:00',
        selected: 'codex',
      );
      final claude = lines.firstWhere((l) => _plain(l).contains('claude'));
      final codex = lines.firstWhere((l) => _plain(l).contains('codex'));
      expect(_plain(codex).startsWith('> '), isTrue);
      expect(_plain(claude).startsWith('> '), isFalse);
    });

    test('the footer surfaces the hidden count and a copy request', () {
      final providers = [
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
      ];
      final footer = renderTopFrame(
        providers: providers,
        suggestion: suggestRoute(providers, _now),
        now: _now,
        width: 120,
        color: false,
        clock: '12:00:00',
        hidden: 2,
        copied: 'grok',
      ).last;
      expect(_plain(footer), contains('show(2)'));
      expect(_plain(footer), contains('copy requested grok'));
      expect(_plain(footer), isNot(contains('copied grok')));
      expect(_plain(footer), contains('x'));
    });
  });

  group('unbounded stale evidence', () {
    ProviderQuota kiro(int capturedAt) => ProviderQuota(
          provider: 'kiro',
          displayName: 'Kiro',
          account: 'fixture',
          asOf: capturedAt,
          stale: true,
          // Kiro's real row is passively detected and machine-scoped; passive
          // local quota is only valid evidence when it says so.
          perMachine: true,
          windows: [QuotaWindow(label: 'credit', usedPercent: 0)],
        );

    String kiroRow(List<String> lines) =>
        _plain(lines.firstWhere((line) => _plain(line).contains('Kiro')));

    test('a recent cached row still draws its meter', () {
      final row = kiroRow(_frame([kiro(_now - 2 * 86400)], width: 120));
      expect(row, contains('░'));
      expect(row, contains('100% free, last known'));
    });

    test('a 49-day-old credit row keeps its number and loses its meter', () {
      final row = kiroRow(_frame([kiro(_now - 49 * 86400)], width: 120));
      expect(
        row,
        isNot(contains('░')),
        reason: 'an empty bar reads as fully free, which seven-week-old '
            'evidence cannot assert',
      );
      expect(row, isNot(contains('█')));
      expect(
        row,
        contains('100% free, last known'),
        reason: 'the last observed value is still the most useful thing left',
      );
      expect(row, contains('cached 49d'));
    });

    test('withdrawing the meter preserves the frame width', () {
      final fresh = _frame([kiro(_now - 2 * 86400)], width: 120);
      final aged = _frame([kiro(_now - 49 * 86400)], width: 120);
      expect(
        _plain(kiroRow(aged)).length,
        _plain(kiroRow(fresh)).length,
        reason: 'columns right of the meter must stay aligned with rows that '
            'still draw one',
      );
    });
  });

  test('a recovery instruction wraps instead of losing its second half', () {
    const error = 'local quota evidence is 49d old; open Kiro and refresh its '
        'usage view before trusting this number';
    final lines = _frame([
      _q('kiro', [QuotaWindow(label: 'credit', usedPercent: 0)],
          stale: true, perMachine: true, error: error),
    ], width: 120)
        .map(_plain)
        .toList();
    final detail = lines.where((l) => l.contains('live read failed')).toList();
    expect(detail, hasLength(1));
    final continuation = lines[lines.indexOf(detail.single) + 1];
    expect(
      '${detail.single.trim()} ${continuation.trim()}',
      contains('trusting this number'),
      reason: 'the instruction must arrive whole across the wrapped rows',
    );
    for (final line in lines) {
      expect(line.length, lessThanOrEqualTo(120));
    }
  });

  test('the unconfirmed band is not named for a cache a failure never had', () {
    // A hard identity failure has no cached value at all, yet it shares this
    // band with genuinely cached rows, so the heading must describe both.
    // Band headings only render when more than one band is populated, so the
    // fleet needs a live row alongside the unconfirmed ones.
    final lines = _frame([
      _q('claude', [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: _now + 86400),
      ]),
      _q('grok', const [], ok: false, error: 'account identity unavailable'),
    ], width: 120);
    final banner = lines.map(_plain).join('\n');
    expect(banner, contains('NEEDS ATTENTION'));
    expect(banner, isNot(contains('CACHED')));
  });

  group('local model compare in top', () {
    final threeModelsQuota = _q(
      'ollama',
      const [],
      kind: ProviderQuotaKind.local,
      active: true,
      models: const [
        ModelInfo(
          id: 'cold-alpha',
          local: true,
          loaded: false,
          contextTokens: 8192,
          quant: 'Q4_K_M',
          sizeBytes: 4 * 1024 * 1024 * 1024,
        ),
        ModelInfo(
          id: 'loaded-beta',
          local: true,
          loaded: true,
          tools: true,
          vision: true,
          contextTokens: 32768,
          quant: 'Q5_K_M',
          sizeBytes: 8 * 1024 * 1024 * 1024,
          vramBytes: 6 * 1024 * 1024 * 1024,
        ),
        ModelInfo(
          id: 'cold-gamma',
          local: true,
          loaded: false,
          reasoning: 'reasoning',
          contextTokens: 16384,
        ),
        ModelInfo(
          id: 'cold-zeta-excluded-by-cap',
          local: true,
          loaded: false,
        ),
      ],
    );

    test('compares top 3 loaded-first models side by side at width 120', () {
      final lines = _frame(
        [threeModelsQuota],
        width: 120,
        selected: 'ollama',
        inspectModels: true,
        compareModels: true,
      );
      final plain = lines.map(_plain).toList();
      for (final line in plain) {
        expect(line.length, 120);
      }
      final body = plain.join('\n');
      expect(body, contains('MODELS COMPARE 4'));
      expect(body, contains('Comparing 3 of 4'));
      expect(body, contains('loaded-beta'));
      expect(body, contains('cold-alpha'));
      expect(body, contains('cold-gamma'));
      expect(body, isNot(contains('cold-zeta-excluded-by-cap')));
      expect(body, contains('Model'));
      expect(body, contains('State'));
      expect(body, contains('Context'));
      expect(body, contains('Size'));
      expect(body, contains('Caps'));
      expect(body, contains('Status'));
      expect(body, contains('tools vision'));
      expect(plain.last, contains('c compare:on'));
    });

    test('caps comparison to 2 models at width 92', () {
      final lines = _frame(
        [threeModelsQuota],
        width: 92,
        selected: 'ollama',
        inspectModels: true,
        compareModels: true,
      );
      final plain = lines.map(_plain).toList();
      for (final line in plain) {
        expect(line.length, 92);
      }
      final body = plain.join('\n');
      expect(body, contains('Comparing 2 of 4'));
      expect(body, contains('loaded-beta'));
      expect(body, contains('cold-alpha'));
      expect(body, isNot(contains('cold-gamma')));
    });

    test('falls back to stacked layout below width 88', () {
      final lines = _frame(
        [threeModelsQuota],
        width: 72,
        selected: 'ollama',
        inspectModels: true,
        compareModels: true,
      );
      final plain = lines.map(_plain).toList();
      for (final line in plain) {
        expect(line.length, 72);
      }
      final body = plain.join('\n');
      expect(body, contains('MODELS COMPARE 4'));
      expect(body, contains('loaded-beta  loaded'));
      expect(body, contains('caps:tools vision'));
      expect(body, contains('cold-alpha  cold'));
    });

    test('falls back to standard inventory when fewer than 2 models exist', () {
      final singleModelQuota = _q(
        'ollama',
        const [],
        kind: ProviderQuotaKind.local,
        active: true,
        models: const [
          ModelInfo(id: 'only-one', local: true, loaded: true),
        ],
      );
      final plain = _frame(
        [singleModelQuota],
        width: 100,
        selected: 'ollama',
        inspectModels: true,
        compareModels: true,
      ).map(_plain).join('\n');
      expect(plain, contains('MODELS 1'));
      expect(plain, contains('compare needs at least 2 models'));
      expect(plain, contains('only-one'));
    });

    test('footer switches c hint between compare and copy', () {
      final inspectLocal = _frame(
        [threeModelsQuota],
        width: 120,
        selected: 'ollama',
        inspectModels: true,
      ).map(_plain).last;
      expect(inspectLocal, contains('c compare'));
      expect(inspectLocal, isNot(contains('c copy')));

      final inspectCloud = _frame(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 10)]),
          threeModelsQuota,
        ],
        width: 120,
        selected: 'claude',
        inspectModels: true,
        compareModels: true,
      ).map(_plain).last;
      expect(inspectCloud, contains('c copy'));
      expect(inspectCloud, isNot(contains('c compare')));
    });

    test('renders active pipe penalty on healthy provider rows', () {
      final providers = [
        _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 10)]),
      ];
      final frame = renderTopFrame(
        providers: providers,
        suggestion: suggestRoute(
          providers,
          _now,
          pipePenaltyByProvider: const {'claude': 60},
        ),
        now: _now,
        width: 110,
        color: false,
        clock: '12:00:00',
        pipePenaltyByProvider: const {'claude': 60},
      ).map(_plain).join('\n');
      expect(frame, contains('-60% pipe'));
      expect(frame, contains('active pipe penalty (-60% in routing)'));
    });

    test('renders plain-English drift explanation when drifted row is selected',
        () {
      final drifted = _q(
        'claude',
        [QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: _now + 3600)],
        asOf: _now - 600,
      ).withProviderDrift('weekly reset moved earlier', _now - 30);
      final frame = _frame(
        [drifted],
        width: 110,
        selected: 'claude',
      ).map(_plain).join('\n');
      expect(frame, contains('last trusted'));
      expect(frame, contains('quotabot verify'));
    });
  });
}
