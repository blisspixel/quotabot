import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot/local_model_details.dart';
import 'package:quotabot/main.dart';
import 'package:quotabot/prefs.dart';
import 'package:quotabot/theme_spec.dart';
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/collector.dart';

import 'support/tooltip_finder.dart';

ProviderQuota _q(double usedPercent, {int? resetsAt}) => ProviderQuota(
  provider: claudeProviderId,
  displayName: 'Claude',
  account: 'default',
  asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
  windows: [
    QuotaWindow(label: '5h', usedPercent: usedPercent, resetsAt: resetsAt),
  ],
);

ProviderQuota _accountQ(String account) => ProviderQuota(
  provider: antigravityProviderId,
  displayName: 'Antigravity',
  account: account,
  plan: 'AI Pro',
  asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
  windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
);

Insights _ins({double? burn, double? burnSe}) => Insights(
  samples: 50,
  spanDays: 7,
  burnPerHour: burn,
  burnSePerHour: burnSe,
);

Widget _wrap(Widget child, {bool disableAnimations = false}) => MaterialApp(
  builder: disableAnimations
      ? (context, built) {
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(disableAnimations: true),
            child: built!,
          );
        }
      : null,
  home: Scaffold(body: child),
);

double _contrastRatio(Color foreground, Color background) {
  final lighter = foreground.computeLuminance() > background.computeLuminance()
      ? foreground.computeLuminance()
      : background.computeLuminance();
  final darker = foreground.computeLuminance() > background.computeLuminance()
      ? background.computeLuminance()
      : foreground.computeLuminance();
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  group('orderProvidersForDisplay', _orderingTests);

  for (final value in ['denied', 'future-admission']) {
    testWidgets('$value stays visible on a collapsed measured provider tile', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final quota = ProviderQuota.fromJson({
        'provider': 'codex',
        'display_name': 'Codex',
        'account': 'fixture',
        'as_of': now,
        'request_admission': value,
        'windows': [
          {'label': 'weekly', 'used_percent': 50, 'resets_at': now + 3600},
        ],
      });
      final expected = value == 'denied'
          ? 'requests denied'
          : 'request status unverified';
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 340,
            child: ProviderTile(
              quota: quota,
              cardColor: const Color(0xFF1A1A1A),
              onToggle: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(WindowBar), findsOneWidget);
      expect(find.textContaining('50%'), findsWidgets);
      expect(find.textContaining('50% free'), findsOneWidget);
      expect(find.text(expected), findsOneWidget);
      expect(
        tester
            .renderObject<RenderParagraph>(find.text(expected))
            .didExceedMaxLines,
        isFalse,
      );
      expect(
        tester.widget<WindowBar>(find.byType(WindowBar)).requestsBlocked,
        isTrue,
      );
      expect(find.bySemanticsLabel(RegExp(expected)), findsWidgets);
      expect(find.textContaining('spent'), findsNothing);
      expect(providerStatus(quota, now).hasData, isTrue);
      expect(providerStatus(quota, now).blocked, isFalse);
      expect(providerAvailability(quota, now).available, isFalse);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  testWidgets('denied spent quota names the reset without promising access', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'fixture',
      asOf: now,
      requestAdmission: RequestAdmission.denied,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: now + 3600),
      ],
    );
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: const Color(0xFF1A1A1A),
          onToggle: () {},
        ),
      ),
    );
    expect(find.text('requests denied'), findsOneWidget);
    expect(find.text('weekly spent'), findsOneWidget);
    expect(find.textContaining('was spent'), findsNothing);
    expect(find.textContaining('available '), findsNothing);
    expect(find.textContaining('reset '), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('named admission label stays with its measured model pool', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'fixture',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 3600),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'GPT-5.3-Codex-Spark',
          usedPercent: 40,
          resetsAt: now + 3600,
          requestAdmission: RequestAdmission.denied,
        ),
      ],
    );
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();
    expect(find.textContaining('80%'), findsWidgets);
    expect(find.textContaining('60%'), findsWidgets);
    expect(find.textContaining('requests denied'), findsWidgets);
    expect(providerAvailability(quota, now).available, isTrue);
  });

  testWidgets('expanded subscription cards show usage-view details', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: grokProviderId,
      displayName: grokProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 59, resetsAt: now + 86400),
      ],
      details: const ['Category split of this weekly pool: 40%, 12%, 7%'],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: const Color(0xFF1A1A1A),
          expanded: true,
        ),
      ),
    );
    await tester.pump();

    expect(
      find.text('Category split of this weekly pool: 40%, 12%, 7%'),
      findsOneWidget,
    );
  });

  testWidgets('renders Claude scoped quota after shared provider windows', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 45, resetsAt: now + 3600),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 17,
          resetsAt: now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'Fable',
          usedPercent: 26,
          resetsAt: now + 60,
          windowLabel: 'weekly',
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('5h'), findsOneWidget);
    expect(find.text('weekly'), findsOneWidget);
    expect(find.text('Fable'), findsOneWidget);
    expect(find.text('included quota not proven'), findsOneWidget);
    expect(find.text('quota'), findsNothing);
    expect(find.text('Model-specific quota (separate)'), findsOneWidget);
    expect(find.textContaining('74% free'), findsOneWidget);
    expect(
      find.bySemanticsLabel(
        RegExp('Model-specific quota.*does not replace Claude.*shared'),
      ),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(find.text('Fable')).dy,
      greaterThan(tester.getTopLeft(find.text('weekly').first).dy),
    );
    expect(providerTileQuotaRowCount(quota, now), 3);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('spent weekly hides an unused 5h bar that has no reset', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 0),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 100,
          resetsAt: now + 2 * 86400,
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('weekly spent'), findsOneWidget);
    expect(find.text('5h'), findsNothing);
    expect(find.textContaining('% free'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('spent weekly hides leftover 5h even when 5h resets later', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 9, resetsAt: now + 4 * 3600),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 100,
          resetsAt: now + 2 * 3600,
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('weekly spent'), findsOneWidget);
    expect(find.text('5h'), findsNothing);
    expect(find.textContaining('% free'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('spent weekly hides Fable on the collapsed card', (tester) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 0),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 100,
          resetsAt: now + 2 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'Fable',
          usedPercent: 100,
          resetsAt: now + 2 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: const Color(0xFF1A1A1A),
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('weekly spent'), findsOneWidget);
    expect(find.text('5h'), findsNothing);
    expect(find.text('Fable'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('spent weekly hides Fable on the opened card too', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 0),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 100,
          resetsAt: now + 2 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'Fable',
          usedPercent: 100,
          resetsAt: now + 2 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: const Color(0xFF1A1A1A),
          expanded: true,
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('weekly spent'), findsOneWidget);
    expect(find.text('5h'), findsNothing);
    expect(find.text('Fable'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('collapsed Claude cards still show the Fable bar', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 45, resetsAt: now + 3600),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 94,
          resetsAt: now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'Fable',
          usedPercent: 100,
          resetsAt: now + 5 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: const Color(0xFF1A1A1A),
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Fable'), findsOneWidget);
    expect(find.textContaining('6%'), findsOneWidget);
    expect(find.textContaining('0%'), findsOneWidget);
    expect(find.text('Model-specific quota (separate)'), findsNothing);
    expect(find.text('included quota not proven'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('labels Fable spend from plan evidence without overclaiming', (
    tester,
  ) async {
    const now = kClaudeFableIncludedQuotaEffectiveAt + 86400;

    ProviderQuota quota(String plan, ProviderPlanEvidenceSource source) =>
        ProviderQuota(
          provider: claudeProviderId,
          displayName: claudeProviderName,
          account: 'opaque',
          plan: plan,
          planEvidenceSource: source,
          planEvidenceAsOf: now,
          asOf: now,
          windows: [
            QuotaWindow(
              label: 'weekly',
              usedPercent: 17,
              resetsAt: now + 5 * 86400,
            ),
          ],
          modelQuotas: [
            ModelQuota(
              model: 'Fable',
              usedPercent: 26,
              resetsAt: now + 5 * 86400,
            ),
          ],
        );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota('max', ProviderPlanEvidenceSource.hostCredential),
          cardColor: const Color(0xFF1A1A1A),
          nowEpochSeconds: now,
        ),
      ),
    );
    expect(find.text('included quota not proven'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Tooltip &&
            widget.message?.contains('stored Claude credential') == true,
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota('max', ProviderPlanEvidenceSource.providerMetadata),
          cardColor: const Color(0xFF1A1A1A),
          nowEpochSeconds: now,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('included quota'), findsOneWidget);
    expect(find.text('included quota not proven'), findsNothing);

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota('pro', ProviderPlanEvidenceSource.providerMetadata),
          cardColor: const Color(0xFF1A1A1A),
          nowEpochSeconds: now,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('credit-backed availability'), findsOneWidget);

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota('pro', ProviderPlanEvidenceSource.hostCredential),
          cardColor: const Color(0xFF1A1A1A),
          nowEpochSeconds: now,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('included quota not proven'), findsOneWidget);
    expect(find.text('credit-backed availability'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders Codex scoped quota without replacing shared quota', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: codexProviderId,
      displayName: codexProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 63,
          resetsAt: now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'GPT-5.3-Codex-Spark',
          usedPercent: 0,
          resetsAt: now + 6 * 86400,
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('weekly'), findsOneWidget);
    expect(find.text('GPT-5.3-Codex-Spark'), findsOneWidget);
    expect(find.text('quota'), findsNothing);
    expect(
      find.bySemanticsLabel(
        RegExp('Model-specific quota.*does not replace Codex.*shared'),
      ),
      findsOneWidget,
    );
    expect(desktopScopedModelQuotas(quota), isEmpty);
    expect(desktopDetailScopedModelQuotas(quota), hasLength(1));
    expect(providerTileQuotaRowCount(quota, now), 1);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('collapsed Codex cards hide the Spark bar until opened', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: codexProviderId,
      displayName: codexProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 63,
          resetsAt: now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'GPT-5.3-Codex-Spark',
          usedPercent: 0,
          resetsAt: now + 6 * 86400,
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: const Color(0xFF1A1A1A),
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('weekly'), findsOneWidget);
    expect(find.text('GPT-5.3-Codex-Spark'), findsNothing);
    expect(find.text('Model-specific quota (separate)'), findsNothing);

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: const Color(0xFF1A1A1A),
          expanded: true,
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('GPT-5.3-Codex-Spark'), findsOneWidget);
    expect(find.text('Model-specific quota (separate)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'narrow scoped quota keeps full labels accessible at 2x text scale',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.binding.setSurfaceSize(const Size(210, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const modelLabel = 'GPT-5.3-Codex-Spark Preview with Extended Reasoning';
      const windowLabel = 'provider-defined weekly allowance window';
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final quota = ProviderQuota(
        provider: codexProviderId,
        displayName: codexProviderName,
        account: 'default',
        asOf: now,
        windows: [
          QuotaWindow(
            label: 'weekly',
            usedPercent: 35,
            resetsAt: now + 5 * 86400,
          ),
        ],
        modelQuotas: [
          ModelQuota(
            model: modelLabel,
            windowLabel: windowLabel,
            usedPercent: 12,
            resetsAt: now + 6 * 86400,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: ProviderTile(
              quota: quota,
              cardColor: const Color(0xFF1A1A1A),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byMaterialTooltip(modelLabel), findsOneWidget);
      expect(find.bySemanticsLabel(modelLabel), findsOneWidget);
      expect(find.text(windowLabel), findsNothing);
      final modelText = tester.widget<Text>(find.text(modelLabel));
      expect(modelText.maxLines, 2);
      expect(modelText.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets('narrow provider plan stays bounded at 2x text scale', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(210, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const now = kClaudeFableIncludedQuotaEffectiveAt + 86400;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      plan: 'team_premium',
      planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
      planEvidenceAsOf: now,
      asOf: now,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 17,
          resetsAt: now + 5 * 86400,
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: SizedBox(
            width: 190,
            child: ProviderTile(
              quota: quota,
              cardColor: const Color(0xFF1A1A1A),
              nowEpochSeconds: now,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('team premium'), findsOneWidget);
    expect(find.byMaterialTooltip('Plan: Team Premium'), findsOneWidget);
    expect(find.bySemanticsLabel('Plan: Team Premium'), findsOneWidget);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('spent Claude scoped quota does not block the provider tile', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 17,
          resetsAt: now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(model: 'Fable', usedPercent: 100, resetsAt: now + 5 * 86400),
      ],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.textContaining('83% free'), findsOneWidget);
    expect(find.textContaining('0% free'), findsOneWidget);
    expect(find.textContaining('weekly spent'), findsNothing);
    expect(find.text('Fable'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'expired Claude scoped quota stays last observed without blocking shared quota',
    (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final expiredFable = ModelQuota(
        model: 'Fable',
        usedPercent: 51,
        resetsAt: now - 60,
      );
      final quota = ProviderQuota(
        provider: claudeProviderId,
        displayName: claudeProviderName,
        account: 'default',
        asOf: now,
        windows: [
          QuotaWindow(
            label: 'weekly',
            usedPercent: 17,
            resetsAt: now + 5 * 86400,
          ),
        ],
        modelQuotas: [expiredFable],
      );

      await tester.pumpWidget(
        _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
      );
      await tester.pump();

      expect(find.textContaining('83% free'), findsOneWidget);
      expect(find.text('49% free, last observed'), findsOneWidget);
      expect(find.textContaining('100% free'), findsNothing);
      expect(
        desktopScopedModelEvidenceLabel(quota, expiredFable, now),
        'last observed',
      );
      final status = providerStatus(quota, now);
      expect(status.hasData, isTrue);
      expect(status.blocked, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('does not render Antigravity model-quota list on its tile', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: antigravityProviderId,
      displayName: antigravityProviderName,
      account: 'default',
      asOf: now,
      windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
      modelQuotas: const [
        ModelQuota(model: 'Gemini 3.5 Flash', usedPercent: 10),
      ],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('weekly'), findsOneWidget);
    expect(find.text('Gemini 3.5 Flash'), findsNothing);
    expect(desktopScopedModelQuotas(quota), isEmpty);
    expect(providerTileQuotaRowCount(quota, now), 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a collapsed Antigravity card names both disagreeing pools', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: antigravityProviderId,
      displayName: antigravityProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: '5h', usedPercent: 0, resetsAt: now + 3 * 3600),
        QuotaWindow(
          label: 'weekly',
          usedPercent: 100,
          resetsAt: now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 100,
          resetsAt: now + 5 * 86400,
          windowLabel: 'weekly',
        ),
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 0,
          resetsAt: now + 6 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 360,
          child: ProviderTile(
            quota: quota,
            cardColor: const Color(0xFF1A1A1A),
            onToggle: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Gemini Models'), findsOneWidget);
    expect(find.text('Claude and GPT models'), findsOneWidget);
    expect(find.text('weekly'), findsNWidgets(2));
    expect(find.text('5h'), findsNothing);
    expect(find.textContaining('pool spent'), findsNothing);
    expect(find.text('Named pools'), findsNothing);
    expect(find.text('Model-specific quota (separate)'), findsNothing);
    expect(find.text('Fable'), findsNothing);
    expect(providerTileQuotaRowCount(quota, now), 4);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an opened Antigravity card calls the split named pools', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: antigravityProviderId,
      displayName: antigravityProviderName,
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: 100,
          resetsAt: now + 5 * 86400,
        ),
      ],
      modelQuotas: [
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 100,
          resetsAt: now + 5 * 86400,
          windowLabel: 'weekly',
        ),
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 0,
          resetsAt: now + 6 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 360,
          child: ProviderTile(
            quota: quota,
            cardColor: const Color(0xFF1A1A1A),
            expanded: true,
            onToggle: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('pool spent'), findsNothing);
    expect(find.text('weekly spent'), findsNothing);
    expect(find.textContaining(RegExp(r'(^|\s)0% free')), findsNothing);
    expect(find.textContaining('100% free  resets'), findsOneWidget);
    expect(find.textContaining('spent  resets'), findsOneWidget);
    expect(find.text('Named pools'), findsOneWidget);
    expect(find.text('Model-specific quota (separate)'), findsNothing);
    expect(
      find.bySemanticsLabel(RegExp('Each pool tracks its own')),
      findsOneWidget,
    );
    expect(find.text('Gemini Models'), findsOneWidget);
    expect(find.text('Claude and GPT models'), findsOneWidget);
    final chrome = AppChromeTheme.forSpec(Brightness.dark, appThemeDark);
    expect(providerStatus(quota, now, chrome: chrome).color, chrome.warning);
    expect(
      desktopProviderStateChip(
        quota,
        now,
        chrome: chrome,
        errorColor: chrome.error,
      ),
      ('partial', chrome.warning),
    );
    final allSpent = ProviderQuota(
      provider: antigravityProviderId,
      displayName: antigravityProviderName,
      account: 'default',
      asOf: now,
      windows: quota.windows,
      modelQuotas: [
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 100,
          resetsAt: now + 5 * 86400,
          windowLabel: 'weekly',
        ),
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 100,
          resetsAt: now + 6 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );
    expect(providerStatus(allSpent, now, chrome: chrome).color, chrome.error);
    expect(
      desktopProviderStateChip(
        allSpent,
        now,
        chrome: chrome,
        errorColor: chrome.error,
      ),
      ('spent', chrome.error),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'collapsed partial Antigravity tile shows open pool first without aggregate duplication',
    (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final quota = ProviderQuota(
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
            model: 'Claude and GPT models',
            usedPercent: 100,
            resetsAt: now + 86400,
            windowLabel: 'weekly',
          ),
          ModelQuota(
            model: 'Gemini Models',
            usedPercent: 30.9,
            resetsAt: now + 1800,
            windowLabel: '5h',
            note: 'weekly 79% left',
          ),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 360,
            child: ProviderTile(
              quota: quota,
              cardColor: const Color(0xFF1A1A1A),
              expanded: false,
              onToggle: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      final chrome = AppChromeTheme.of(
        tester.element(find.byType(ProviderTile)),
      );
      expect(find.textContaining('pool spent'), findsNothing);
      expect(find.text('Gemini Models'), findsOneWidget);
      expect(find.text('Claude and GPT models'), findsOneWidget);
      expect(find.text('weekly 79% left'), findsOneWidget);
      expect(find.text('5h'), findsOneWidget);
      expect(find.text('weekly'), findsOneWidget);
      expect(find.textContaining(RegExp(r'(^|\s)0% free')), findsNothing);
      expect(find.textContaining('69% free  resets'), findsOneWidget);
      expect(find.textContaining('spent  resets'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Gemini Models')).dy,
        lessThan(tester.getTopLeft(find.text('Claude and GPT models')).dy),
      );
      final warningDots = tester.widgetList<Container>(
        find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).shape == BoxShape.circle &&
              (w.decoration as BoxDecoration).color == chrome.warning,
        ),
      );
      expect(warningDots.length, greaterThanOrEqualTo(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Antigravity card with two open pools and 200% text scale shows clean named pool headers and stale evidence',
    (tester) async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final openDisagreeing = ProviderQuota(
        provider: antigravityProviderId,
        displayName: antigravityProviderName,
        account: 'blisspixel@gmail.com',
        asOf: now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 10, resetsAt: now + 1800),
          QuotaWindow(label: 'weekly', usedPercent: 60, resetsAt: now + 86400),
        ],
        modelQuotas: [
          ModelQuota(
            model: 'Claude and GPT models',
            usedPercent: 60,
            resetsAt: now + 86400,
            windowLabel: 'weekly',
            note: '5h 80% left',
          ),
          ModelQuota(
            model: 'Gemini Models',
            usedPercent: 10,
            resetsAt: now + 1800,
            windowLabel: '5h',
            note: 'weekly 95% left',
          ),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
            child: SizedBox(
              width: 340,
              child: ProviderTile(
                quota: openDisagreeing,
                cardColor: const Color(0xFF1A1A1A),
                expanded: false,
                onToggle: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Gemini Models'), findsOneWidget);
      expect(find.text('Claude and GPT models'), findsOneWidget);
      expect(find.text('weekly 95% left'), findsOneWidget);
      expect(find.text('5h 80% left'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Gemini Models')).dy,
        lessThan(tester.getTopLeft(find.text('Claude and GPT models')).dy),
      );
      expect(tester.takeException(), isNull);

      final drifted = openDisagreeing.withProviderDrift('reset jump', now);
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 340,
            child: ProviderTile(
              quota: drifted,
              cardColor: const Color(0xFF1A1A1A),
              expanded: false,
              onToggle: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Gemini Models'), findsOneWidget);
      expect(
        find.text('provider drift - showing last trusted'),
        findsOneWidget,
      );
      expect(find.text('90% free, last trusted'), findsOneWidget);
      expect(find.text('40% free, last trusted'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('shows a redeemable reset as a prominent green banner', (
    tester,
  ) async {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final spentWithReset = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'default',
      asOf: nowSec,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: nowSec + 3600),
      ],
      resetCreditsAvailable: 2,
    );
    await tester.pumpWidget(
      _wrap(
        ProviderTile(quota: spentWithReset, cardColor: const Color(0xFF1A1A1A)),
      ),
    );
    await tester.pump();

    final banner = find.textContaining('resets available');
    expect(banner, findsOneWidget);
    // Rendered in the actionable green, not the muted detail color, so a spent
    // card's way out stands out.
    expect(tester.widget<Text>(banner).style?.color, const Color(0xFF1A7F37));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'shows a plain-language runway when burning without a strand error',
    (tester) async {
      await tester.pumpWidget(
        _wrap(
          ProviderTile(
            quota: _q(60), // 40% free
            cardColor: const Color(0xFF1A1A1A),
            insights: _ins(burn: 20), // 40 / 20 = ~2 hours of runway
          ),
        ),
      );
      await tester.pump();

      expect(find.text('about 2 hours of usage left'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('warns in plain language when the window is likely to strand', (
    tester,
  ) async {
    final soon = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(80, resetsAt: soon), // 20% free, resets in an hour
          cardColor: const Color(0xFF1A1A1A),
          insights: _ins(
            burn: 40,
            burnSe: 5,
          ), // near-certain to strand by reset
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('run out before it resets'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('invents no forecast for a calm window', (tester) async {
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(20), // 80% free
          cardColor: const Color(0xFF1A1A1A),
          insights: _ins(burn: 0), // not burning
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('usage left'), findsNothing);
    expect(find.textContaining('run out'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final surface in <(String, Color)>[
    ('light', Colors.white),
    ('dark', const Color(0xFF1C1F25)),
  ]) {
    testWidgets(
      'shows accessible provider drift with contrast on ${surface.$1}',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final drifted = _q(60).withProviderDrift(
          '5h usage fell 60% to 10% with no reset',
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
        );
        final darkSurface = surface.$1 == 'dark';
        final chrome = AppChromeTheme.forSpec(
          darkSurface ? Brightness.dark : Brightness.light,
          darkSurface ? appThemeDark : appThemeLight,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              brightness: darkSurface ? Brightness.dark : Brightness.light,
              extensions: [chrome],
            ),
            home: Scaffold(
              body: ProviderTile(
                quota: drifted,
                cardColor: surface.$2,
                insights: _ins(burn: 20),
              ),
            ),
          ),
        );
        await tester.pump();

        // Compact glance label; the full explanation and reason live in the
        // tooltip and semantics, not as a wall of visible text, and there is no
        // call to action (drift self-clears on the next clean read).
        const label = 'provider drift - showing last trusted';
        expect(find.text(label), findsOneWidget);
        expect(find.textContaining('Run quotabot verify'), findsNothing);
        expect(find.textContaining('routing is disabled'), findsNothing);
        expect(
          find.text('Reason: 5h usage fell 60% to 10% with no reset'),
          findsNothing,
        );
        expect(
          find.bySemanticsLabel(
            RegExp('Provider drift detected.*last trusted.*usage fell'),
          ),
          findsOneWidget,
        );
        final warning = tester.widget<Text>(find.text(label));
        expect(
          _contrastRatio(warning.style!.color!, surface.$2),
          greaterThanOrEqualTo(4.5),
        );
        expect(find.textContaining('usage left'), findsNothing);
        expect(find.textContaining('run out'), findsNothing);
        expect(find.text('40% free, last trusted'), findsOneWidget);
        expect(find.textContaining(RegExp(r'% free(?!,)')), findsNothing);
        expect(tester.takeException(), isNull);
        semantics.dispose();
      },
    );
  }

  testWidgets('questionable readings are visibly unverified and not forecast', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final suspect = _q(60)
        .withSuspect('weekly usage changed unexpectedly without a reset');

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: suspect,
          cardColor: Colors.white,
          insights: _ins(burn: 20, burnSe: 1),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.text('reading needs review - not used for routing'),
      findsOneWidget,
    );
    expect(find.text('40% free, unverified'), findsOneWidget);
    expect(find.textContaining(RegExp(r'% free(?!,)')), findsNothing);
    expect(find.textContaining('usage left'), findsNothing);
    expect(find.textContaining('run out before'), findsNothing);
    expect(
      find.bySemanticsLabel(
        RegExp('Provider marked this reading for review.*not used.*Reason:'),
      ),
      findsOneWidget,
    );
    expect(
      providerStatus(
        suspect,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ).color,
      const Color(0xFFD29922),
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('provider drift guidance wraps without narrow overflow', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(210, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final drifted = _q(60).withProviderDrift(
      'weekly reset moved earlier after the provider changed its response',
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );

    await tester.pumpWidget(
      _wrap(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 190,
            child: ProviderTile(
              quota: drifted,
              cardColor: Colors.white,
              insights: _ins(burn: 20),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('provider drift - showing last trusted'), findsOneWidget);
    expect(find.textContaining('Run quotabot verify'), findsNothing);
    expect(
      find.textContaining('provider drift | scope: whole account | quota plan'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('legacy drift quarantine never claims trusted quota exists', (
    tester,
  ) async {
    final quarantined = _q(60)
        .withSuspect('legacy drift concern')
        .asProviderDriftQuarantine(
          'unresolved legacy provider drift: legacy drift concern',
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
        );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quarantined, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(find.text('provider drift - quarantined'), findsOneWidget);
    expect(
      find.textContaining('Legacy quota evidence is quarantined'),
      findsNothing,
    );
    expect(find.textContaining('Showing the last trusted quota'), findsNothing);
    expect(
      find.textContaining('provider drift | scope: whole account | captured'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('qualifies a spent drift window as last trusted evidence', (
    tester,
  ) async {
    final future = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
    final drifted = _q(100, resetsAt: future).withProviderDrift(
      '5h reset moved earlier',
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: drifted, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(find.text('5h was spent (last trusted)'), findsOneWidget);
    expect(find.text('5h spent'), findsNothing);
    expect(find.textContaining('% free'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('qualifies stale quota windows as last-known evidence', (
    tester,
  ) async {
    final stale = ProviderQuota.fromJson({..._q(60).toJson(), 'stale': true});

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: stale, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(find.text('40% free, last known'), findsOneWidget);
    expect(find.textContaining(RegExp(r'% free(?!,)')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a spent cached window names the reset without a second last-known line',
    (tester) async {
      final far = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3 * 86400;
      final stale = ProviderQuota(
        provider: claudeProviderId,
        displayName: 'Claude',
        account: 'default',
        asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: far),
        ],
      ).asStale('Claude usage read deferred');

      await tester.pumpWidget(
        _wrap(ProviderTile(quota: stale, cardColor: Colors.white)),
      );
      await tester.pump();

      expect(find.text('weekly spent'), findsOneWidget);
      expect(find.textContaining('was spent'), findsNothing);
      expect(
        find.text('quota above is last known - refresh failed'),
        findsNothing,
      );
      expect(
        find.textContaining(
          RegExp(r'resets (Mon|Tue|Wed|Thu|Fri|Sat|Sun)\s\d'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a spent cached window still names a rate limit', (tester) async {
    final far = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3 * 86400;
    final throttled = ProviderQuota(
      provider: claudeProviderId,
      displayName: 'Claude',
      account: 'default',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      stale: true,
      error: 'Claude usage read returned HTTP 429',
      pipeHealth: providerPipeHealthThrottled,
      httpStatus: 429,
      windows: [QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: far)],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: throttled, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(find.text('weekly spent'), findsOneWidget);
    expect(find.text('quota check rate limited'), findsOneWidget);
    expect(find.textContaining('showing last known'), findsNothing);
    expect(
      find.text('quota above is last known - refresh failed'),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows the live failure behind stale cloud quota', (
    tester,
  ) async {
    final stale = _q(60).asStale('invalid Claude usage response');

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: stale, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(find.text('40% free, last known'), findsOneWidget);
    expect(
      find.text('quota above is last known - refresh failed'),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(find.text('40% free, last known')).dy,
      lessThan(
        tester
            .getTopLeft(find.text('quota above is last known - refresh failed'))
            .dy,
      ),
    );
    expect(
      find.bySemanticsLabel(
        RegExp(
          'latest live quota read failed.*invalid Claude usage response',
          caseSensitive: false,
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a slow read reports a delay without claiming a rate limit', (
    tester,
  ) async {
    // A timeout retains last-known quota but does not claim an HTTP rate limit.
    final throttled = ProviderQuota.fromJson({
      ..._q(60).toJson(),
      'stale': true,
      'ok': false,
      'error': 'Claude usage read timed out',
      'pipe_health': 'throttled',
    });

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: throttled, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(find.text('40% free, last known'), findsOneWidget);
    expect(
      find.text('quota check delayed, showing last known'),
      findsOneWidget,
    );
    expect(
      find.text('quota above is last known - refresh failed'),
      findsNothing,
    );
    expect(
      find.bySemanticsLabel(
        RegExp('quota check delayed', caseSensitive: false),
      ),
      findsWidgets,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a degraded read reports a service error without a retry promise',
    (tester) async {
      final degraded = ProviderQuota.fromJson({
        ..._q(60).toJson(),
        'stale': true,
        'ok': false,
        'error': 'Antigravity fetchAvailableModels request returned HTTP 503',
        'pipe_health': 'degraded',
      });

      await tester.pumpWidget(
        _wrap(ProviderTile(quota: degraded, cardColor: Colors.white)),
      );
      await tester.pump();

      expect(find.text('40% free, last known'), findsOneWidget);
      expect(
        find.text('quota service error, showing last known'),
        findsOneWidget,
      );
      expect(
        find.text('throttled - retrying, showing last known'),
        findsNothing,
      );
      expect(
        find.bySemanticsLabel(
          RegExp('quota service error', caseSensitive: false),
        ),
        findsWidgets,
      );
      expect(
        find.bySemanticsLabel(RegExp('throttled', caseSensitive: false)),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final failure
      in <
        ({
          String name,
          String error,
          String pipeHealth,
          int? httpStatus,
          int? retryAfterSeconds,
          String summary,
        })
      >[
        (
          name: 'timeout',
          error: 'Antigravity loadCodeAssist request timed out',
          pipeHealth: providerPipeHealthThrottled,
          httpStatus: null,
          retryAfterSeconds: null,
          summary: 'quota check delayed',
        ),
        (
          name: 'rate limit',
          error: 'Antigravity loadCodeAssist request returned HTTP 429',
          pipeHealth: providerPipeHealthThrottled,
          httpStatus: 429,
          retryAfterSeconds: 120,
          summary: 'quota check rate limited',
        ),
        (
          name: 'service error',
          error: 'Antigravity fetchAvailableModels request returned HTTP 503',
          pipeHealth: providerPipeHealthDegraded,
          httpStatus: 503,
          retryAfterSeconds: 45,
          summary: 'quota service error',
        ),
      ]) {
    testWidgets('first-read ${failure.name} leads with recovery', (
      tester,
    ) async {
      final quota = ProviderQuota.error(
        'antigravity',
        'Antigravity',
        failure.error,
        1782000000,
        account: 'user@example.com',
        pipeHealth: failure.pipeHealth,
        httpStatus: failure.httpStatus,
        retryAfterSeconds: failure.retryAfterSeconds,
      );

      await tester.pumpWidget(
        _wrap(
          ProviderTile(quota: quota, cardColor: Colors.white, onConnect: () {}),
        ),
      );
      await tester.pump();

      expect(find.text(failure.summary), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Connect'), findsNothing);
      expect(
        find.bySemanticsLabel(
          RegExp(RegExp.escape(failure.error), caseSensitive: false),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('auth fallback preserves status and shows reconnect recovery', (
    tester,
  ) async {
    final quota = ProviderQuota(
      provider: 'antigravity',
      displayName: 'Antigravity',
      account: 'user@example.com',
      asOf: 1782000000,
      ok: true,
      status: 'Gemini 3 Pro',
      error:
          'Antigravity loadCodeAssist request returned HTTP 403 - run: '
          'quotabot login antigravity',
      perMachine: true,
      httpStatus: 403,
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(quota: quota, cardColor: Colors.white, onConnect: () {}),
      ),
    );
    await tester.pump();

    expect(find.text('Gemini 3 Pro'), findsOneWidget);
    expect(find.text('live quota needs reconnecting'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Connect'), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('HTTP 403', caseSensitive: false)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('offers an inline Connect action on a stale connectable tile', (
    tester,
  ) async {
    var connects = 0;
    final stale = ProviderQuota(
      provider: antigravityProviderId,
      displayName: antigravityProviderName,
      account: 'user@example.com',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: [QuotaWindow(label: 'weekly', usedPercent: 60)],
    ).asStale('token expired');

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: stale,
          cardColor: Colors.white,
          onConnect: () => connects++,
        ),
      ),
    );
    await tester.pump();

    expect(find.widgetWithText(TextButton, 'Connect'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Connect'));
    await tester.pump();
    expect(connects, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hides the Connect action when the tile reads live', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        ProviderTile(quota: _q(20), cardColor: Colors.white, onConnect: () {}),
      ),
    );
    await tester.pump();

    expect(find.widgetWithText(TextButton, 'Connect'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps stale headroom last known after the reset passes', (
    tester,
  ) async {
    final past = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60;
    final stale = ProviderQuota.fromJson({
      ..._q(80, resetsAt: past).toJson(),
      'as_of': past - 3600,
      'stale': true,
    });

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: stale, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(find.text('20% free, last known'), findsOneWidget);
    expect(find.text('reset passed (last known)'), findsNothing);
    expect(find.text('ready'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reset-past snapshots require a confirming refresh', (
    tester,
  ) async {
    final past = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60;
    final quota = _q(100, resetsAt: past);
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('5h was spent (unverified)'), findsOneWidget);
    expect(find.text('refresh to confirm'), findsOneWidget);
    expect(
      find.textContaining('unverified | scope: whole account'),
      findsOneWidget,
    );
    expect(find.text('ready'), findsNothing);
    expect(find.textContaining('100% free'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders rounded-one-percent headroom as spent, not free', (
    tester,
  ) async {
    final future = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(98.6, resetsAt: future),
          cardColor: const Color(0xFF1A1A1A),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('5h spent'), findsOneWidget);
    expect(find.textContaining('1% free'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unknown window balance never renders as 100 percent free', (
    tester,
  ) async {
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: 'Claude',
      account: 'default',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: [QuotaWindow(label: 'weekly')],
    );

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: quota, cardColor: Colors.white)),
    );
    await tester.pump();

    expect(
      find.text('quota balance unavailable - not used for routing'),
      findsOneWidget,
    );
    expect(find.textContaining('100%'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(providerTileQuotaRowCount(quota, quota.asOf), 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('analytics cards are keyboard activatable and expose expansion', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var toggles = 0;
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(40),
          cardColor: Colors.white,
          insights: _ins(burn: 2, burnSe: 1),
          onToggle: () => toggles++,
        ),
      ),
    );
    await tester.pump();

    expect(find.bySemanticsLabel('Claude quota card'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(toggles, 1);
    final focusRing = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byType(FocusableActionDetector),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    final decoration = focusRing.decoration as BoxDecoration;
    expect(decoration.border, isNotNull);
    semantics.dispose();
  });

  testWidgets('provider interactions honor reduced motion', (tester) async {
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(40),
          cardColor: Colors.white,
          insights: _ins(burn: 2, burnSe: 1),
          onToggle: () {},
        ),
        disableAnimations: true,
      ),
    );
    await tester.pump();

    final focusTransition = tester.widget<AnimatedContainer>(
      find.byType(AnimatedContainer),
    );
    final disclosureTransition = tester.widget<AnimatedRotation>(
      find.byType(AnimatedRotation),
    );
    final meterTransition = tester.widget<TweenAnimationBuilder<double>>(
      find.byType(TweenAnimationBuilder<double>),
    );
    expect(focusTransition.duration, Duration.zero);
    expect(disclosureTransition.duration, Duration.zero);
    expect(meterTransition.duration, Duration.zero);
  });

  testWidgets('provider disclosure caret anchors to the trailing card edge', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(340, 260));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final quota = ProviderQuota(
      provider: antigravityProviderId,
      displayName: 'Google Antigravity Professional',
      account: 'a-very-long-account-name@example.com',
      plan: 'team_premium_with_extended_access',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
    );

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 340,
          child: ProviderTile(
            quota: quota,
            cardColor: const Color(0xFF1A1A1A),
            showAccounts: true,
            onToggle: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    final card = tester.getRect(find.byType(ProviderTile));
    final caret = tester.getRect(find.byIcon(Icons.expand_more_rounded));
    final planText = tester.widget<Text>(
      find.text('team premium with extended access'),
    );
    expect(planText.maxLines, 1);
    expect(planText.overflow, TextOverflow.ellipsis);
    expect(card.right - caret.right, closeTo(12, 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('analytics card semantics disambiguate visible accounts', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    ProviderQuota account(String value) => ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: value,
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: [QuotaWindow(label: '5h', usedPercent: 20)],
    );

    await tester.pumpWidget(
      _wrap(
        Column(
          children: [
            ProviderTile(
              quota: account('work@example.com'),
              cardColor: Colors.white,
              insights: _ins(burn: 2),
              onToggle: () {},
              showAccounts: true,
            ),
            ProviderTile(
              quota: account('personal@example.com'),
              cardColor: Colors.white,
              insights: _ins(burn: 2),
              onToggle: () {},
              showAccounts: true,
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(
      find.bySemanticsLabel('Claude (work@example.com) quota card'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('Claude (personal@example.com) quota card'),
      findsOneWidget,
    );
    expect(find.textContaining('work@example.com'), findsNothing);
    expect(find.textContaining('personal@example.com'), findsNothing);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('opened detail is the only place a card shows its account', (
    tester,
  ) async {
    final quota = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'work@example.com',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: [QuotaWindow(label: '5h', usedPercent: 20)],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: Colors.white,
          onToggle: () {},
          showAccounts: true,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Account: work@example.com'), findsNothing);

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: Colors.white,
          expanded: true,
          onToggle: () {},
          showAccounts: false,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Account: work@example.com'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('opaque credential digests stay in opened detail only', (
    tester,
  ) async {
    const identity =
        'credential:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const label = 'account aaaaaaaa';
    final quota = ProviderQuota(
      provider: grokProviderId,
      displayName: grokProviderName,
      account: identity,
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: Colors.white,
          onToggle: () {},
          showAccounts: true,
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining(label), findsNothing);
    expect(find.bySemanticsLabel('Grok quota card'), findsOneWidget);

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: quota,
          cardColor: Colors.white,
          expanded: true,
          onToggle: () {},
          showAccounts: true,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Account: $label'), findsOneWidget);
    expect(find.textContaining(identity), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('spent window shows a near-term countdown to when it is back', (
    tester,
  ) async {
    // Sit 30s into the "1h" countdown bucket (which floors at exactly 3600s), so
    // the few milliseconds that elapse before the widget reads its own clock
    // cannot tip the label down to "59m". Exactly 3600 raced on slow runners.
    final soon = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600 + 30;
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(100, resetsAt: soon),
          cardColor: const Color(0xFF1A1A1A),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('available in 1h'), findsOneWidget);
    expect(find.textContaining('resets'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('spent window shows an absolute day and time for a far reset', (
    tester,
  ) async {
    final far = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3 * 86400;
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(100, resetsAt: far),
          cardColor: const Color(0xFF1A1A1A),
        ),
      ),
    );
    await tester.pump();

    // A weekly cap days out reads as its day and clock time, not "in 2d7h".
    // The day and time are joined by a non-breaking space (matched by \s) so the
    // reset never splits mid-value in a narrow column.
    expect(
      find.textContaining(
        RegExp(r'available (Mon|Tue|Wed|Thu|Fri|Sat|Sun)\s\d'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('available in'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('spent reset stays bounded at narrow width and 2x text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(210, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final far = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3 * 86400;

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: SizedBox(
            width: 190,
            child: ProviderTile(
              quota: _q(100, resetsAt: far),
              cardColor: const Color(0xFF1A1A1A),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('5h spent'), findsOneWidget);
    expect(find.textContaining('available '), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('healthy window keeps its far reset intact beside the headroom', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final far = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3 * 86400;
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _q(63, resetsAt: far), // 37% free, resets days out
          cardColor: const Color(0xFF1A1A1A),
        ),
      ),
    );
    await tester.pump();

    // The headroom and absolute reset share the right column at ordinary text.
    // Safe spaces let the full day and time wrap only when the column needs it.
    expect(
      find.textContaining(
        RegExp(r'37% free\s+resets\s(Mon|Tue|Wed|Thu|Fri|Sat|Sun)\s\d.*[AP]M'),
      ),
      findsOneWidget,
    );
    final value = find.byWidgetPredicate(
      (widget) =>
          widget is Text &&
          (widget.data?.startsWith('37% free') ?? false) &&
          (widget.data?.contains(RegExp(r'[AP]M')) ?? false),
    );
    expect(tester.widget<Text>(value).data, isNot(contains('\n')));
    expect(
      tester.renderObject<RenderParagraph>(value).didExceedMaxLines,
      false,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('minimum width paints monthly and far reset at 2x text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 420));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final far = now + 9 * 86400;

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: ProviderTile(
            quota: ProviderQuota(
              provider: claudeProviderId,
              displayName: 'Claude',
              account: 'default',
              asOf: now,
              windows: [
                QuotaWindow(label: 'monthly', usedPercent: 63, resetsAt: far),
              ],
            ),
            cardColor: const Color(0xFF1A1A1A),
          ),
        ),
      ),
    );
    await tester.pump();

    final monthly = find.text('monthly');
    expect(monthly, findsOneWidget);
    expect(
      tester.renderObject<RenderParagraph>(monthly).didExceedMaxLines,
      false,
    );
    final value = find.byWidgetPredicate(
      (widget) =>
          widget is Text &&
          (widget.data?.startsWith('37% free') ?? false) &&
          (widget.data?.contains(RegExp(r'[AP]M')) ?? false),
    );
    expect(value, findsOneWidget);
    expect(tester.widget<Text>(value).data, contains('\n'));
    expect(
      tester.renderObject<RenderParagraph>(value).didExceedMaxLines,
      false,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('long account labels stay inside the provider tile header', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(260, 180));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: _accountQ(
            'very.long.account.name.for.routing.validation@example.com',
          ),
          cardColor: const Color(0xFF1A1A1A),
          showAccounts: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('Antigravity'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('long no-data setup messages stay inside provider tiles', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(220, 180));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final q = ProviderQuota(
      provider: 'nvidia',
      displayName: 'NVIDIA NIM',
      account: 'default',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ok: false,
      error: 'NVIDIA NIM not configured; set NVIDIA_API_KEY or nvapi',
      windows: const [],
    );
    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 160,
          child: ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A)),
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('NVIDIA NIM not configured'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('long provider remediation remains visible and accessible', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    const remediation =
        'no live quota (this machine only) - run: quotabot login antigravity '
        '(then sign in with this account)';
    final q = ProviderQuota(
      provider: antigravityProviderId,
      displayName: antigravityProviderName,
      account: 'default',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      error: remediation,
    );

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 220,
          child: ProviderTile(quota: q, cardColor: Color(0xFF1A1A1A)),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(remediation), findsOneWidget);
    expect(find.text('no live data'), findsNothing);
    expect(find.bySemanticsLabel(remediation), findsOneWidget);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('invalid provenance is named before a generic read error', (
    tester,
  ) async {
    final q = ProviderQuota(
      provider: claudeProviderId,
      displayName: claudeProviderName,
      account: 'default',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ok: false,
      error: 'invalid provider source class',
      perMachine: true,
      sourceClass: ProviderSourceClass.passiveLocalEvidence,
    );
    expect(q.sourceClassViolation, isNotNull);

    await tester.pumpWidget(
      _wrap(ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(
      find.textContaining('invalid evidence | passive local'),
      findsOneWidget,
    );
    expect(find.textContaining('error | passive local'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows normalized machine scope in the compact trust line', (
    tester,
  ) async {
    final q = ProviderQuota(
      provider: 'antigravity',
      displayName: 'Antigravity',
      account: 'user@example.com',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: const [],
      perMachine: true,
    );
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(
      find.textContaining('no live data | this-machine fallback | captured'),
      findsOneWidget,
    );
    expect(find.text(' (this machine)'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows status-only providers without a zero quota', (
    tester,
  ) async {
    final q = ProviderQuota(
      provider: 'nvidia',
      displayName: 'NVIDIA NIM',
      account: 'default',
      plan: 'free trial',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      status: 'free trial available; balance unknown',
      details: const ['trial rate limits are model-specific and unpublished'],
      windows: const [],
    );
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('free trial available; balance unknown'), findsOneWidget);
    expect(
      find.textContaining('metadata | status only | captured'),
      findsOneWidget,
    );
    expect(find.textContaining('0% free'), findsNothing);
    expect(
      find.textContaining('trial rate limits are model-specific'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('collapsed status-only cards hide unpublished trial notes', (
    tester,
  ) async {
    final q = ProviderQuota(
      provider: 'nvidia',
      displayName: 'NVIDIA NIM',
      account: 'default',
      plan: 'free trial',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      status: 'free trial available; balance unknown',
      details: const ['trial rate limits are model-specific and unpublished'],
      windows: const [],
    );
    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: q,
          cardColor: const Color(0xFF1A1A1A),
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();
    expect(find.text('free trial available; balance unknown'), findsOneWidget);
    expect(
      find.textContaining('trial rate limits are model-specific'),
      findsNothing,
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: q,
          cardColor: const Color(0xFF1A1A1A),
          expanded: true,
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();
    expect(
      find.textContaining('trial rate limits are model-specific'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders Higgsfield Ultra credit balance without fake windows', (
    tester,
  ) async {
    final q = ProviderQuota(
      provider: 'higgsfield',
      displayName: 'Higgsfield',
      account: 'nick@pueo.io',
      plan: 'ultra',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      status: '3,008.25 credits remaining (ultra)',
      details: const [
        'Latest subscription grant: 3,000 credits (Dec 26)',
        'Media credits (excluded from coding route)',
      ],
      windows: const [],
      sourceClass: ProviderSourceClass.statusOnly,
    );
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.text('Higgsfield'), findsOneWidget);
    expect(find.text('3,008.25 credits remaining (ultra)'), findsOneWidget);
    expect(
      find.textContaining('Latest subscription grant: 3,000 credits (Dec 26)'),
      findsOneWidget,
    );
    expect(find.textContaining('0% free'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows this-machine fallback provenance for metadata', (
    tester,
  ) async {
    final q = ProviderQuota(
      provider: 'antigravity',
      displayName: 'Antigravity',
      account: 'user@example.com',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      status: 'local fallback data',
      windows: const [],
      perMachine: true,
    );
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(
      find.textContaining('metadata | this-machine fallback | captured'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows compact trust provenance for a live quota-plan tile', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: _q(20), cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(
      find.textContaining(
        'live | scope: whole account | quota plan | captured',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows manual and cached provenance without calling it a plan', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final manual = ProviderQuota(
      provider: 'custom-ai',
      displayName: 'Custom AI',
      account: 'work',
      source: providerQuotaManualSource,
      asOf: now - 3600,
      stale: true,
      windows: [QuotaWindow(label: 'monthly', usedPercent: 90)],
    );
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: manual, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(find.textContaining('cached | manual | captured'), findsOneWidget);
    expect(find.textContaining('quota plan'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows local-runtime provenance without duplicate scope', (
    tester,
  ) async {
    final q = ProviderQuota(
      provider: 'ollama',
      displayName: 'Ollama',
      account: '2 models',
      kind: ProviderQuotaKind.local,
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      status: 'qwen loaded',
      active: true,
      perMachine: true,
      models: const [ModelInfo(id: 'qwen:7b', local: true, loaded: true)],
    );
    await tester.pumpWidget(
      _wrap(ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A))),
    );
    await tester.pump();

    expect(
      find.textContaining('loaded | local runtime | captured'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('collapsed local cards keep loaded status and free VRAM', (
    tester,
  ) async {
    const vramTotal = 24 * 1024 * 1024 * 1024;
    const vramFree = 21 * 1024 * 1024 * 1024;
    final q = ProviderQuota(
      provider: 'ollama',
      displayName: 'Ollama',
      account: '14 models',
      kind: ProviderQuotaKind.local,
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      status: 'qwen3.5 9.7B Q4_K_M loaded',
      perMachine: true,
      details: const [
        '4 GB GPU resident . 32K running context',
        '14 installed . 203.3 GB on disk',
        'Local host RAM 32.8 GB of 63.9 GB used (51%)',
        'Local host VRAM 3.0 GB of 24.0 GB used (12%) . NVIDIA GeForce RTX 4090',
        'Local host GPU utilization 27%',
      ],
      localHardware: const LocalHardwareInfo(
        asOf: 1,
        gpuMemoryTotalBytes: vramTotal,
        gpuMemoryAvailableBytes: vramFree,
      ),
      models: const [ModelInfo(id: 'qwen3.5:9b', local: true, loaded: true)],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: q,
          cardColor: const Color(0xFF1A1A1A),
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('qwen3.5 9.7B Q4_K_M loaded'), findsOneWidget);
    expect(find.text('VRAM 21.0 GB free of 24.0 GB'), findsOneWidget);
    expect(find.textContaining('GPU resident'), findsNothing);
    expect(find.textContaining('on disk'), findsNothing);
    expect(find.textContaining('Local host RAM'), findsNothing);
    expect(find.textContaining('GPU utilization'), findsNothing);
    expect(find.byType(LocalModelDetailsButton), findsNothing);

    await tester.pumpWidget(
      _wrap(
        ProviderTile(
          quota: q,
          cardColor: const Color(0xFF1A1A1A),
          expanded: true,
          onToggle: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('GPU resident'), findsOneWidget);
    expect(find.textContaining('on disk'), findsOneWidget);
    expect(find.textContaining('Local host RAM'), findsOneWidget);
    expect(find.textContaining('GPU utilization'), findsOneWidget);
    expect(find.byType(LocalModelDetailsButton), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the local host memory line is not clipped to one line', (
    tester,
  ) async {
    // The host facts now arrive as separate observations rather than one
    // joined sentence. Each must still render whole on an ordinary card.
    const hostLines = [
      'Local host RAM 32.8 GB of 63.9 GB used (51%)',
      'Local host VRAM 3.0 GB of 24.0 GB used (12%) . NVIDIA GeForce RTX 4090',
      'Local host GPU utilization 27%',
    ];
    final q = ProviderQuota(
      provider: 'ollama',
      displayName: 'Ollama',
      account: '14 models',
      kind: ProviderQuotaKind.local,
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      status: 'qwen3.5 9.7B Q4_K_M loaded',
      perMachine: true,
      details: const ['14 installed . 203.3 GB on disk', ...hostLines],
      models: const [ModelInfo(id: 'qwen3.5:9b', local: true, loaded: true)],
    );

    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 340,
          child: ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A)),
        ),
      ),
    );
    await tester.pump();

    for (final hostLine in hostLines) {
      final line = find.text(hostLine);
      expect(line, findsOneWidget, reason: hostLine);
      expect(
        tester.widget<Text>(line).maxLines,
        greaterThan(1),
        reason: 'host detail lines wrap at ordinary card widths: $hostLine',
      );
      expect(
        tester.renderObject<RenderParagraph>(line).didExceedMaxLines,
        isFalse,
        reason: 'each host fact must render whole, not ellipsized: $hostLine',
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('unavailable local runtime never appears active', (tester) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final staleLocal = ProviderQuota(
      provider: 'ollama',
      displayName: 'Ollama',
      account: '2 models',
      kind: ProviderQuotaKind.local,
      asOf: now - 3600,
      status: 'qwen loaded',
      active: true,
      stale: true,
      perMachine: true,
      models: const [ModelInfo(id: 'qwen:7b', local: true, loaded: true)],
    );

    await tester.pumpWidget(
      _wrap(
        ProviderTile(quota: staleLocal, cardColor: const Color(0xFF1A1A1A)),
      ),
    );
    await tester.pump();

    final status = providerStatus(staleLocal, now);
    expect(status.hasData, isFalse);
    expect(status.blocked, isFalse);
    expect(find.textContaining('cached | local runtime'), findsOneWidget);
    expect(find.text('unreachable'), findsOneWidget);
    expect(find.text('qwen loaded'), findsNothing);
    expect(find.text('in use'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps full passive provenance accessible at narrow width', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(210, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final q = ProviderQuota(
      provider: 'cursor',
      displayName: 'Cursor',
      account: 'user@example.com',
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      windows: [QuotaWindow(label: 'monthly', usedPercent: 20)],
      perMachine: true,
    );
    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 190,
          child: ProviderTile(quota: q, cardColor: const Color(0xFF1A1A1A)),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.bySemanticsLabel(
        RegExp(
          r'State: live\. Passive quota evidence from this machine only; '
          r'other devices may not be included\.',
        ),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('this machine'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

void _orderingTests() {
  const now = 1788700000;

  ProviderQuota row(
    String provider,
    String name, {
    double? used,
    bool blocked = false,
    bool local = false,
    String account = 'default',
  }) => ProviderQuota(
    provider: provider,
    displayName: name,
    account: account,
    asOf: now,
    kind: local ? ProviderQuotaKind.local : ProviderQuotaKind.subscription,
    perMachine: local,
    requestAdmission: blocked
        ? RequestAdmission.denied
        : RequestAdmission.allowed,
    windows: used == null
        ? const []
        : [
            QuotaWindow(
              label: 'weekly',
              usedPercent: used,
              resetsAt: now + 86400,
            ),
          ],
  );

  List<String> namesOf(List<ProviderQuota> ordered) =>
      ordered.map((q) => q.displayName).toList();

  test('most available ranks a blocked pool below every admitted one', () {
    // A denied pool cannot be spent, so its measured headroom must not lead a
    // list whose whole promise is "most available".
    final ordered = orderProvidersForDisplay(
      [
        row('codex', 'Codex', used: 10, blocked: true), // 90% free but denied
        row('claude', 'Claude', used: 60), // 40% free and usable
      ],
      ProviderSort.mostAvailable,
      now,
    );
    expect(namesOf(ordered), ['Claude', 'Codex']);
  });

  test('ties keep a stable order across repeated sorts', () {
    // Dart's List.sort is not stable, so equal headroom needs an explicit
    // tie-break or the fleet reshuffles between repaints.
    final fleet = [
      row('grok', 'Grok', used: 50),
      row('codex', 'Codex', used: 50),
      row('claude', 'Claude', used: 50),
    ];
    final first = namesOf(
      orderProvidersForDisplay(fleet, ProviderSort.mostAvailable, now),
    );
    for (var i = 0; i < 5; i++) {
      expect(
        namesOf(
          orderProvidersForDisplay(
            fleet.reversed.toList(),
            ProviderSort.mostAvailable,
            now,
          ),
        ),
        first,
        reason: 'ordering must not depend on input order or run count',
      );
    }
  });

  test('most used sinks unreadable rows below every real reading', () {
    final ordered = orderProvidersForDisplay(
      [
        row('kiro', 'Kiro'), // no windows, unrankable
        row('claude', 'Claude', used: 90), // most consumed
        row('codex', 'Codex', used: 20),
      ],
      ProviderSort.mostUsed,
      now,
    );
    expect(namesOf(ordered), ['Claude', 'Codex', 'Kiro']);
  });

  test('idle cloud sits below local runtimes', () {
    final ordered = orderProvidersForDisplay(
      [
        row('cursor', 'Cursor'),
        row('ollama', 'Ollama', local: true),
        row('claude', 'Claude', used: 40),
      ],
      ProviderSort.mostUsed,
      now,
    );
    expect(namesOf(ordered), ['Claude', 'Ollama', 'Cursor']);
  });

  test('alphabetical ignores case and still sinks local runtimes', () {
    final ordered = orderProvidersForDisplay(
      [
        row('ollama', 'ollama', local: true),
        row('codex', 'Codex', used: 10),
        row('antigravity', 'antigravity', used: 20),
      ],
      ProviderSort.alphabetical,
      now,
    );
    expect(namesOf(ordered), ['antigravity', 'Codex', 'ollama']);
  });

  test('multiple accounts of one provider keep a deterministic order', () {
    final ordered = orderProvidersForDisplay(
      [
        row('antigravity', 'Antigravity', used: 50, account: 'b@example.com'),
        row('antigravity', 'Antigravity', used: 50, account: 'a@example.com'),
      ],
      ProviderSort.mostAvailable,
      now,
    );
    expect(ordered.map((q) => q.account).toList(), [
      'a@example.com',
      'b@example.com',
    ]);
  });

  test(
    'most available ranks partial Antigravity by its open pool headroom',
    () {
      final partialAg = ProviderQuota(
        provider: antigravityProviderId,
        displayName: antigravityProviderName,
        account: 'blisspixel@gmail.com',
        asOf: now,
        windows: [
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
      final ordered = orderProvidersForDisplay(
        [
          row('codex', 'Codex', used: 100), // 0% spent
          row('claude', 'Claude', used: 50), // 50% left
          partialAg, // 69% open pool
        ],
        ProviderSort.mostAvailable,
        now,
      );
      expect(namesOf(ordered), ['Antigravity', 'Claude', 'Codex']);
    },
  );
}
