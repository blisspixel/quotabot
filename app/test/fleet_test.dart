import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot/fleet.dart';
import 'package:quotabot/theme_spec.dart';
import 'package:quotabot_collector/cache.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/drift.dart';

import 'support/tooltip_finder.dart';

ProviderQuota _q(
  String id,
  String name,
  double usedPercent, {
  int? resetsAt,
  int? asOf,
}) {
  return ProviderQuota(
    provider: id,
    displayName: name,
    account: '$id@example.com',
    asOf: asOf ?? 1782046566,
    windows: [
      QuotaWindow(label: '5h', usedPercent: usedPercent, resetsAt: resetsAt),
    ],
  );
}

/// A few weeks of synthetic hourly buckets so the historical views have data.
List<HeadroomBucket> _buckets(double base) {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final out = <HeadroomBucket>[];
  for (var i = 0; i < 24 * 30; i++) {
    final start = now - i * 3600;
    final b = HeadroomBucket(start: start - (start % 3600));
    b.add((base + (i % 17) - 8).clamp(0, 100).toDouble());
    out.add(b);
  }
  return out;
}

AppChromeTheme get _darkChrome =>
    AppChromeTheme.forSpec(Brightness.dark, appThemeDark);

List<HeadroomBucket> _scheduleBuckets() {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final nextHour =
      now - (now % Duration.secondsPerHour) + Duration.secondsPerHour;
  final bucket = HeadroomBucket(start: nextHour - Duration.secondsPerDay * 7)
    ..add(92)
    ..add(90);
  return [bucket];
}

Widget _wrap(Widget child) => MaterialApp(home: child);

void main() {
  testWidgets('FleetScreen renders a full fleet without errors', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(820, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final data = [
      _q('codex', 'Codex', 2, resetsAt: 1782050000),
      _q('claude', 'Claude', 26, resetsAt: 1782090000),
      _q('grok', 'Grok', 59, resetsAt: 1782300000),
      _q('antigravity', 'Antigravity', 88),
      // A local runtime must be ignored by the fleet charts.
      ProviderQuota(
        provider: 'ollama',
        displayName: 'Ollama',
        account: '',
        asOf: 1782046566,
        kind: ProviderQuotaKind.local,
      ),
    ];
    final buckets = {
      'codex': _buckets(20),
      'claude': _buckets(55),
      'grok': _buckets(70),
      'antigravity': _buckets(88),
    };

    await tester.pumpWidget(
      _wrap(FleetScreen(data: data, buckets: buckets, dark: true)),
    );
    await tester.pump();

    // Now view by default.
    expect(find.text('HEADROOM'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Switch to the 90d historical view.
    await tester.tap(find.text('90d'));
    await tester.pump();
    expect(find.text('DISTRIBUTION'), findsOneWidget);
    expect(find.text('CALENDAR'), findsOneWidget);
    expect(find.text('BEST TIME TO RUN'), findsOneWidget);
    expect(find.textContaining('Best:'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('custom chart labels honor composed text scaling', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(820, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final data = [
      _q('codex', 'Codex', 20, asOf: now, resetsAt: now + 3600),
      _q('claude', 'Claude', 45, asOf: now, resetsAt: now + 7200),
    ];

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: FleetScreen(
          data: data,
          buckets: {'codex': _buckets(45), 'claude': _buckets(65)},
          dark: true,
        ),
      ),
    );
    await tester.pump();

    final liveSemantics = find.byWidgetPredicate(
      (widget) =>
          widget is Semantics &&
          (widget.properties.label ?? '').startsWith('Live headroom.'),
    );
    final liveChart = find.descendant(
      of: liveSemantics,
      matching: find.byType(CustomPaint),
    );
    expect(liveChart, findsOneWidget);
    expect(tester.getSize(liveChart).height, greaterThan(data.length * 30));

    await tester.tap(find.text('90d'));
    await tester.pump();
    final heatmapSemantics = find.byWidgetPredicate(
      (widget) =>
          widget is Semantics &&
          (widget.properties.label ?? '').startsWith('Best time heatmap.'),
    );
    final heatmapChart = find.descendant(
      of: heatmapSemantics,
      matching: find.byType(CustomPaint),
    );
    expect(heatmapChart, findsOneWidget);
    expect(tester.getSize(heatmapChart).height, greaterThan(120));
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('FleetScreen handles an empty fleet gracefully', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(const FleetScreen(data: [], buckets: {}, dark: false)),
    );
    await tester.pump();

    expect(find.text('Now'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('7d'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('analytics storage conflicts are clear only on history ranges', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = _q('codex', 'Codex', 30, asOf: now);
    final notice = AnalyticsStorageNotice(
      provider: 'codex',
      account: 'codex@example.com',
      tiers: const ['buckets'],
      observedAt: now,
    );

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [quota],
          buckets: const {},
          dark: true,
          analyticsNotices: [notice],
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('History incomplete'), findsNothing);
    await tester.tap(find.text('7d'));
    await tester.pump();
    expect(find.textContaining('History incomplete'), findsOneWidget);
    expect(find.textContaining('quotabot doctor'), findsOneWidget);
    expect(find.textContaining('desktop cannot perform'), findsOneWidget);
    expect(find.text('affected history is unavailable'), findsOneWidget);
    expect(find.text('history is still warming up'), findsNothing);
    expect(
      find.bySemanticsLabel(
        RegExp('History incomplete.*desktop cannot perform'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Now'));
    await tester.pump();
    expect(find.textContaining('History incomplete'), findsNothing);

    final historyOnly = AnalyticsStorageNotice(
      provider: 'codex',
      account: 'codex@example.com',
      tiers: const ['history'],
      observedAt: now,
    );
    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          key: const ValueKey('history-only-conflict'),
          data: [quota],
          buckets: const {},
          dark: true,
          analyticsNotices: [historyOnly],
          initialRange: FleetRange.week,
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('History incomplete'), findsOneWidget);
    expect(find.text('history is still warming up'), findsOneWidget);

    final combined = AnalyticsStorageNotice(
      provider: 'codex',
      account: 'codex@example.com',
      tiers: const ['history', 'buckets'],
      observedAt: now,
    );
    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          key: const ValueKey('combined-conflict'),
          data: [quota],
          buckets: const {},
          dark: true,
          analyticsNotices: [combined],
          initialRange: FleetRange.quarter,
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('History incomplete'), findsOneWidget);
    expect(find.text('affected history is unavailable'), findsOneWidget);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('unavailable analytics incidents remain visible without a card', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const incident = AnalyticsStorageIncident(
      provider: 'codex',
      tiers: ['buckets'],
      recordedAt: 1782000100,
      incidentId: '0123456789abcdef0123456789abcdef',
    );

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('claude', 'Claude', 30)],
          buckets: const {},
          dark: true,
          analyticsIncidents: const [incident],
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('History incomplete'), findsNothing);
    expect(find.textContaining('Codex'), findsNothing);

    await tester.tap(find.text('7d'));
    await tester.pump();
    expect(find.textContaining('not currently available'), findsOneWidget);
    expect(
      find.textContaining('Current quota and routing are unaffected'),
      findsOneWidget,
    );
    expect(find.textContaining('reconnect'), findsOneWidget);
    expect(
      find.textContaining('Install the CLI first if needed.'),
      findsOneWidget,
    );
    expect(find.text('affected history is unavailable'), findsOneWidget);
    expect(find.text('history is still warming up'), findsNothing);
    expect(
      find.bySemanticsLabel(
        RegExp('History incomplete.*not currently available.*reconnect'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Now'));
    await tester.pump();
    expect(find.textContaining('History incomplete'), findsNothing);
    semantics.dispose();
  });

  testWidgets('partial analytics incident scans never look clean', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('claude', 'Claude', 30)],
          buckets: const {},
          dark: true,
          analyticsIncidentInventoryPartial: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('History status incomplete'), findsNothing);
    await tester.tap(find.text('7d'));
    await tester.pump();
    expect(find.textContaining('History status incomplete'), findsOneWidget);
    expect(find.textContaining('does not prove'), findsOneWidget);
    expect(find.text('history status is unavailable'), findsOneWidget);
    expect(find.text('history is still warming up'), findsNothing);
    expect(
      find.textContaining('Current quota and routing are unaffected'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Install the CLI first if needed.'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        RegExp('History status incomplete.*does not prove.*quotabot doctor'),
      ),
      findsOneWidget,
    );
    semantics.dispose();
  });

  testWidgets('constrained analytics keeps a visible scroll affordance', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 220));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final data = [
      _q('codex', 'Codex', 20, asOf: now, resetsAt: now + 3600),
      _q('claude', 'Claude', 45, asOf: now, resetsAt: now + 7200),
    ];

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: data,
          buckets: {'codex': _buckets(45), 'claude': _buckets(65)},
          dark: true,
        ),
      ),
    );
    await tester.pump();

    final scrollbar = tester.widget<Scrollbar>(find.byType(Scrollbar));
    final scrollView = tester.widget<SingleChildScrollView>(
      find.byType(SingleChildScrollView),
    );
    expect(scrollbar.thumbVisibility, isTrue);
    expect(scrollbar.controller, same(scrollView.controller));
    expect(scrollView.controller!.hasClients, isTrue);
    expect(scrollView.controller!.position.maxScrollExtent, greaterThan(0));

    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -120),
    );
    await tester.pump();
    expect(scrollView.controller!.offset, greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('analytics ranges expose selection and work from the keyboard', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(const FleetScreen(data: [], buckets: {}, dark: false)),
    );
    await tester.pump();

    final now = tester.getSemantics(
      find.bySemanticsLabel('Now analytics range'),
    );
    final nowData = now.getSemanticsData();
    expect(nowData.flagsCollection.isButton, isTrue);
    expect(nowData.flagsCollection.isSelected, Tristate.isTrue);
    expect(nowData.hasAction(SemanticsAction.tap), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(find.text('OVER 7 DAYS'), findsOneWidget);
    final week = tester.getSemantics(
      find.bySemanticsLabel('7d analytics range'),
    );
    expect(week.getSemanticsData().flagsCollection.isSelected, Tristate.isTrue);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets(
    'analytics disambiguates accounts when account names are enabled',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.binding.setSurfaceSize(const Size(820, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final work = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'work@example.com',
        asOf: now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 40, resetsAt: now + 3600),
        ],
      );
      final personal = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'personal@example.com',
        asOf: now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 20, resetsAt: now + 3600),
        ],
      );
      final data = [work, personal];
      final buckets = {
        'codex|work@example.com': _buckets(45),
        'codex|personal@example.com': _buckets(70),
      };

      await tester.pumpWidget(
        _wrap(
          FleetScreen(
            key: const ValueKey('live-accounts'),
            data: data,
            buckets: buckets,
            dark: true,
            showAccounts: true,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Codex (personal@example.com)'), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          RegExp(
            r'Live headroom\. Codex \(work@example\.com\).+'
            r'Codex \(personal@example\.com\)',
          ),
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(
        _wrap(
          FleetScreen(
            key: const ValueKey('history-accounts'),
            data: data,
            buckets: buckets,
            dark: true,
            showAccounts: true,
            initialRange: FleetRange.quarter,
          ),
        ),
      );
      await tester.pump();

      expect(
        find.bySemanticsLabel(
          RegExp(
            r'Free quota distribution\. Codex \(work@example\.com\).+'
            r'Codex \(personal@example\.com\)',
          ),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets('excluded evidence disambiguates visible account names', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(620, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final base = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'work@example.com',
      asOf: now,
      windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
    );
    final personal = ProviderQuota.fromJson({
      ...base.toJson(),
      'account': 'personal@example.com',
    }).withProviderDrift('weekly usage moved unexpectedly', now);

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [base.asStale('cached'), personal],
          buckets: const {},
          dark: true,
          showAccounts: true,
        ),
      ),
    );
    await tester.pump();

    expect(
      find.textContaining('Claude (work@example.com) (cached'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Claude (personal@example.com) (provider drift'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('fresh trusted evidence enters free-now analytics', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('codex', 'Codex', 40, asOf: now, resetsAt: now + 86400)],
          buckets: const {},
          dark: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('60%'), findsOneWidget);
    expect(find.text('most headroom (60%)'), findsOneWidget);
    expect(find.textContaining('not counted as free now'), findsNothing);
    expect(
      find.bySemanticsLabel(
        RegExp(r'Live headroom\. Codex, 60 percent free, reset .+\.'),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        'Consumption share of used quota. Codex, 100 percent.',
      ),
      findsOneWidget,
    );
    semantics.dispose();
  });

  testWidgets(
    'partial Antigravity uses open pool headroom in free-now analytics',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(520, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final partialAg = ProviderQuota(
        provider: antigravityProviderId,
        displayName: antigravityProviderName,
        account: 'blisspixel@gmail.com',
        asOf: now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 30.9, resetsAt: now + 1800),
          QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: now + 86400),
        ],
        modelQuotas: [
          ModelQuota(
            model: 'Gemini Models',
            usedPercent: 30.9,
            resetsAt: now + 1800,
            windowLabel: '5h',
          ),
          ModelQuota(
            model: 'Claude and GPT models',
            usedPercent: 100,
            resetsAt: now + 86400,
            windowLabel: 'weekly',
          ),
        ],
      );

      await tester.pumpWidget(
        _wrap(FleetScreen(data: [partialAg], buckets: const {}, dark: true)),
      );
      await tester.pump();

      expect(find.text('Antigravity (partial)'), findsOneWidget);
      expect(find.text('69%'), findsOneWidget);
      expect(find.text('0%'), findsNothing);
      expect(find.text('most headroom (69%)'), findsOneWidget);
    },
  );

  testWidgets('stale evidence stays out of free-now analytics', (tester) async {
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final live = _q(
      'claude',
      'Claude',
      20,
      asOf: now - 300,
      resetsAt: now + 86400,
    );
    final stale = ProviderQuota.fromJson({...live.toJson(), 'stale': true});

    await tester.pumpWidget(
      _wrap(FleetScreen(data: [stale], buckets: const {}, dark: true)),
    );
    await tester.pump();

    expect(find.text('no live data'), findsOneWidget);
    expect(find.text('80%'), findsNothing);
    expect(
      find.textContaining('Claude (cached, last known 80% free)'),
      findsOneWidget,
    );
  });

  testWidgets('drifted evidence stays out of free-now analytics', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final drifted = _q(
      'grok',
      'Grok',
      35,
      asOf: now - 300,
      resetsAt: now + 86400,
    ).withProviderDrift('weekly usage fell without a reset', now);

    await tester.pumpWidget(
      _wrap(FleetScreen(data: [drifted], buckets: const {}, dark: true)),
    );
    await tester.pump();

    expect(find.text('no live data'), findsOneWidget);
    expect(find.text('65%'), findsNothing);
    expect(
      find.textContaining('Grok (provider drift, last trusted 65% free)'),
      findsOneWidget,
    );
  });

  testWidgets('future-dated evidence stays out of free-now analytics', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final future = _q(
      'antigravity',
      'Antigravity',
      10,
      // Leave enough margin that crossing a wall-clock second while the widget
      // pumps cannot move this fixture back inside the accepted skew window.
      asOf: now + kQuotaEvidenceClockSkewSeconds + 60,
      resetsAt: now + 86400,
    );

    await tester.pumpWidget(
      _wrap(FleetScreen(data: [future], buckets: const {}, dark: true)),
    );
    await tester.pump();

    expect(find.text('no live data'), findsOneWidget);
    expect(find.text('90%'), findsNothing);
    expect(
      find.textContaining('Antigravity (future timestamp)'),
      findsOneWidget,
    );
  });

  testWidgets('FleetScreen is a body under the dashboard chrome', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('codex', 'Codex', 20, resetsAt: 1782050000)],
          buckets: const {},
          dark: true,
        ),
      ),
    );
    await tester.pump();

    // The header, back button, and close button belong to the dashboard; the
    // analytics body brings only its range tabs and cards.
    expect(find.text('Quota Analytics'), findsNothing);
    expect(find.byMaterialTooltip('Back to quotas'), findsNothing);
    expect(find.byMaterialTooltip('Close'), findsNothing);
    expect(find.text('Now'), findsOneWidget);
    expect(find.text('7d'), findsOneWidget);
    expect(find.text('90d'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('FleetScreen finds history stored under account-scoped keys', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(820, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // The dashboard stores buckets as provider|account when the account is
    // specific; the history views must find them there, not only under the
    // plain provider id.
    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('codex', 'Codex', 20, resetsAt: 1782050000)],
          buckets: {'codex|codex@example.com': _buckets(40)},
          dark: true,
          initialRange: FleetRange.quarter,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('DISTRIBUTION'), findsOneWidget);
    expect(find.textContaining('history is still warming up'), findsNothing);
    expect(
      find.bySemanticsLabel(
        RegExp(
          r'Free quota distribution\. Codex, \d+ to \d+ percent free, '
          r'median \d+ percent\.',
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        RegExp(
          r'Quota calendar\. Codex, \d+ sampled days, average \d+ percent '
          r'free, \d+ spent days?\.',
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        RegExp(
          r'Best time heatmap\. Mean free quota ranges from \d+ to \d+ '
          r'percent by weekday and hour\.',
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets(
    'legacy provider history is used only for one unambiguous account',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(820, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      ProviderQuota account(String account) => ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: account,
        asOf: now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 20, resetsAt: now + 3600),
        ],
      );
      final work = account('work@example.com');
      final personal = account('personal@example.com');
      final legacyBuckets = {'codex': _buckets(40)};

      await tester.pumpWidget(
        _wrap(
          FleetScreen(
            key: const ValueKey('ambiguous-provider-history'),
            data: [work, personal],
            buckets: legacyBuckets,
            dark: true,
            initialRange: FleetRange.quarter,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('history is still warming up'), findsOneWidget);
      expect(find.text('DISTRIBUTION'), findsNothing);

      await tester.pumpWidget(
        _wrap(
          FleetScreen(
            key: const ValueKey('unambiguous-provider-history'),
            data: [work],
            buckets: legacyBuckets,
            dark: true,
            initialRange: FleetRange.quarter,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('DISTRIBUTION'), findsOneWidget);
      expect(find.text('history is still warming up'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('FleetScreen shows a reset-aware best slot', (tester) async {
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('codex', 'Codex', 20, resetsAt: now + 3 * 3600)],
          buckets: {'codex': _scheduleBuckets()},
          dark: true,
          initialRange: FleetRange.week,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('BEST TIME TO RUN'), findsOneWidget);
    expect(find.textContaining('next strong slot'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('untrusted reset never drives the best-slot recommendation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final fresh = _q('codex', 'Codex', 20, asOf: now, resetsAt: now + 3 * 3600);
    final drifted = fresh.withProviderDrift('reset moved unexpectedly', now);

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          key: const ValueKey('drifted-reset'),
          data: [drifted],
          buckets: {'codex': _scheduleBuckets()},
          dark: true,
          initialRange: FleetRange.week,
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('next strong slot'), findsNothing);

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          key: const ValueKey('fresh-reset'),
          data: [fresh],
          buckets: {'codex': _scheduleBuckets()},
          dark: true,
          initialRange: FleetRange.week,
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('next strong slot'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('FleetScreen shows LiteLLM routed-request metrics', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(520, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final summary = summarizeRoutedRequests([
      const LiteLlmRouteMetric(
        at: 1782042000,
        requestedModel: 'frontier-coder',
        servedModel: 'codex/gpt-5.2',
        spend: litellmSpendQuotaPlan,
        promptTokens: 1200,
        completionTokens: 300,
        cost: 0.08,
      ),
      const LiteLlmRouteMetric(
        at: 1782045600,
        requestedModel: 'frontier-coder',
        servedModel: 'claude/sonnet-4.5',
        spend: litellmSpendPaidApi,
        promptTokens: 2400,
        completionTokens: 600,
        cost: 0.16,
      ),
      const LiteLlmRouteMetric(
        at: 1782046500,
        requestedModel: 'codex/gpt-5.2',
        servedModel: 'codex/gpt-5.2',
        spend: litellmSpendLocal,
        promptTokens: 500,
        completionTokens: 100,
        cost: 0.02,
      ),
      const LiteLlmRouteMetric(
        at: 1782046600,
        requestedModel: 'frontier-coder',
        servedModel: 'claude/sonnet-4.5',
        spend: litellmSpendQuotaPlan,
        promptTokens: 0,
        completionTokens: 0,
        cost: 0,
        event: litellmEventFailure,
        httpStatus: 429,
        retryAfterSeconds: 120,
        latencyMs: 900,
      ),
    ]);

    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('codex', 'Codex', 20, resetsAt: 1782050000)],
          buckets: const {},
          dark: true,
          routedRequests: summary,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('ROUTED REQUESTS'), findsOneWidget);
    expect(find.text('3 routed'), findsOneWidget);
    expect(
      find.text('spend: 1 local | 2 quota | 1 paid API (\$0.16)'),
      findsOneWidget,
    );
    expect(
      find.textContaining('pipe: throttled, 1 failed, 1 throttled'),
      findsOneWidget,
    );
    expect(find.textContaining('top served:'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('routed requests card distinguishes harness-only outcomes', (
    tester,
  ) async {
    final harnessSummary = summarizeRoutedRequests(
      const <LiteLlmRouteMetric>[],
      harnessOutcomes: const <HarnessOutcomeRecord>[
        HarnessOutcomeRecord(
          at: 1782046600,
          provider: 'claude',
          outcome: HarnessOutcomeKind.rateLimit,
          harness: HarnessSourceKind.claudeCode,
          httpStatus: 429,
          retryAfterSeconds: 120,
        ),
      ],
    );
    await tester.pumpWidget(
      _wrap(
        FleetScreen(
          data: [_q('claude', 'Claude', 20, resetsAt: 1782050000)],
          buckets: const {},
          dark: true,
          routedRequests: harnessSummary,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Harness outcomes, local JSONL'), findsOneWidget);
    expect(find.textContaining('penalties: claude -'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('fleetColor maps theme status stops', () {
    final theme = _darkChrome;
    expect(fleetColor(100), theme.success);
    expect(fleetColor(50), theme.warning);
    expect(fleetColor(25), theme.caution);
    expect(fleetColor(0), theme.error);
    expect(fleetColor(80), theme.headroom(80));
    expect(theme.chart, hasLength(6));
  });
}
