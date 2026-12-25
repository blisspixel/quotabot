import 'dart:async';
import 'dart:io';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot/chrome_controls.dart';
import 'package:quotabot/command_menu.dart';
import 'package:quotabot/fleet.dart';
import 'package:quotabot/main.dart';
import 'package:quotabot/prefs.dart';
import 'package:quotabot/provider_display.dart';
import 'package:quotabot/quota_loading_indicator.dart';
import 'package:quotabot/settings_dialog.dart';
import 'package:quotabot/theme_spec.dart';
import 'package:quotabot/update_check.dart';
import 'package:quotabot_collector/cache.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/drift.dart';
import 'package:quotabot_collector/updater.dart' hide QuotabotRelease;
import 'package:quotabot_collector/webhook.dart';

import 'support/settings_navigation.dart';
import 'support/tooltip_finder.dart';

PortableDesktopSkew _skewAt(QuotabotVersion version) => PortableDesktopSkew(
  referenceVersion: version,
  omittedCount: 0,
  bundles: [
    PortableDesktopBundle(
      location: PortableDesktopLocation.handExtracted,
      version: QuotabotVersion.tryParse('0.11.13')!,
      path: r'C:\portable\quotabot-desktop\v0.11.13',
      asset: 'quotabot-windows-x64-desktop.zip',
      releasesUrl:
          'https://github.com/blisspixel/quotabot/releases/tag/${version.tag}',
    ),
  ],
);

Widget _wrap(
  Widget child, {
  bool disableAnimations = false,
  TextScaler? textScaler,
}) {
  final chrome = AppChromeTheme.forSpec(Brightness.dark, appThemeDark);
  return MaterialApp(
    theme: ThemeData.dark().copyWith(extensions: [chrome]),
    builder: disableAnimations || textScaler != null
        ? (context, built) {
            final media = MediaQuery.of(context);
            return MediaQuery(
              data: media.copyWith(
                disableAnimations: disableAnimations,
                textScaler: textScaler ?? media.textScaler,
              ),
              child: built!,
            );
          }
        : null,
    home: child,
  );
}

Future<void> _useDesktopSurface(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(700, 1800);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}

Future<void> _selectMenuValue(WidgetTester tester, String value) async {
  if (value == 'refresh') {
    final refresh = find.byMaterialTooltip('Refresh now');
    if (refresh.evaluate().isNotEmpty) await tester.tap(refresh);
    await tester.pumpAndSettle();
    return;
  }
  final settingsOpen = find
      .byKey(const ValueKey('settings-close'))
      .evaluate()
      .isNotEmpty;
  if (!settingsOpen) {
    if (find.byMaterialTooltip('Settings').evaluate().isEmpty) {
      await tester.tap(find.byMaterialTooltip('Expand'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
  }

  if (value == 'profiles:manage') {
    await selectSettingsCategory(tester, SettingsCategory.route);
    final target = find.byKey(const ValueKey('settings-manage-profiles'));
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
    return;
  }
  if (value == 'webhook') {
    await selectSettingsCategory(tester, SettingsCategory.alerts);
    final target = find.byKey(const ValueKey('settings-webhook'));
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
    return;
  }
  if (value.startsWith('show:')) {
    final target = find.byKey(
      ValueKey('settings-provider-${value.substring(5)}'),
    );
    await tester.ensureVisible(target);
    await tester.tap(target);
  } else {
    final key = switch (value) {
      'sort:alpha' => 'settings-sort-alpha',
      'sort:avail' => 'settings-sort-available',
      'sort:used' => 'settings-sort-used',
      'sort:default' => 'settings-sort-default',
      'cad:m15' => 'settings-cadence-15m',
      'cad:h1' => 'settings-cadence-hourly',
      'cad:smart' => 'settings-cadence-smart',
      'always_on_top' => 'settings-always-on-top',
      'show_in_taskbar' => 'settings-show-taskbar',
      'notifications' => 'settings-notifications',
      'show_accounts' => 'settings-show-accounts',
      'text:small' => 'settings-text-small',
      'text:large' => 'settings-text-large',
      'text:medium' => 'settings-text-medium',
      _ => throw StateError('Unknown settings action $value'),
    };
    final SettingsCategory category;
    if (value.startsWith('cad:') || value == 'notifications') {
      category = SettingsCategory.alerts;
    } else if (value.startsWith('sort:') || value == 'show_accounts') {
      category = SettingsCategory.cards;
    } else {
      category = SettingsCategory.window;
    }
    await selectSettingsCategory(tester, category);
    if (value.startsWith('sort:')) {
      final target = find.byKey(const ValueKey('settings-sort'));
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
      final label = switch (key) {
        'settings-sort-alpha' => 'Alphabetical',
        'settings-sort-available' => 'Most available',
        'settings-sort-used' => 'Most used',
        _ => 'Default order',
      };
      await tester.tap(find.text(label).last);
    } else {
      final target = find.byKey(ValueKey(key));
      await tester.ensureVisible(target);
      await tester.tap(target);
    }
  }
  await tester.pumpAndSettle();
  if (find.byKey(const ValueKey('settings-close')).evaluate().isNotEmpty) {
    await tester.tap(find.byKey(const ValueKey('settings-close')));
  }
  await tester.pumpAndSettle();
}

ProviderQuota _historyPoint(double usedPercent) => ProviderQuota(
  provider: 'claude',
  displayName: 'Claude',
  account: 'default',
  asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
  windows: [QuotaWindow(label: '5h', usedPercent: usedPercent)],
);

List<ProviderQuota> _multiAccountClaude(int now) => [
  ProviderQuota(
    provider: 'claude',
    displayName: 'Claude',
    account: 'personal@example.com',
    asOf: now,
    windows: [
      QuotaWindow(label: 'weekly', usedPercent: 25, resetsAt: now + 86400),
    ],
  ),
  ProviderQuota(
    provider: 'claude',
    displayName: 'Claude',
    account: 'work@example.com',
    asOf: now,
    windows: [
      QuotaWindow(label: 'weekly', usedPercent: 50, resetsAt: now + 86400),
    ],
  ),
];

ProviderQuota _routeQuota(
  String provider,
  String displayName,
  int now, {
  double usedPercent = 20,
  List<ModelQuota> modelQuotas = const [],
}) => ProviderQuota(
  provider: provider,
  displayName: displayName,
  account: 'default',
  asOf: now,
  windows: [
    QuotaWindow(
      label: 'weekly',
      usedPercent: usedPercent,
      resetsAt: now + 86400,
    ),
  ],
  modelQuotas: modelQuotas,
);

List<String> _providerMenuValues(WidgetTester tester) => tester
    .widgetList<FilterChip>(find.byType(FilterChip))
    .map((chip) => chip.key)
    .whereType<ValueKey<String>>()
    .map((key) => key.value)
    .where((value) => value.startsWith('settings-provider-'))
    .map((value) => 'show:${value.substring('settings-provider-'.length)}')
    .toList();

double _contrastRatio(Color foreground, Color background) {
  final foregroundLuminance = foreground.computeLuminance();
  final backgroundLuminance = background.computeLuminance();
  final lighter = foregroundLuminance > backgroundLuminance
      ? foregroundLuminance
      : backgroundLuminance;
  final darker = foregroundLuminance > backgroundLuminance
      ? backgroundLuminance
      : foregroundLuminance;
  return (lighter + 0.05) / (darker + 0.05);
}

class _FakeDesktopNotificationClient implements DesktopNotificationClient {
  final Map<int, DesktopPendingNotification> _pending;
  final List<int> cancelled = [];
  final List<({int id, String title, String body, String? payload})> shown = [];
  final List<({int id, String title, String body, DateTime scheduledDate})>
  scheduled = [];
  final Completer<void>? scheduleStarted;
  final Future<void>? scheduleGate;

  _FakeDesktopNotificationClient({
    Set<int> pending = const {},
    List<DesktopPendingNotification> pendingNotifications = const [],
    this.scheduleStarted,
    this.scheduleGate,
  }) : _pending = {
         for (final id in pending)
           id: DesktopPendingNotification(
             id: id,
             title: 'Quota reset soon',
             body: 'stale reset reminder',
             payload: quotaResetReminderPayload,
           ),
         for (final request in pendingNotifications) request.id: request,
       };

  @override
  Future<List<DesktopPendingNotification>> pendingNotifications() async => [
    ..._pending.values,
  ];

  Set<int> get pendingIds => _pending.keys.toSet();

  DesktopPendingNotification? pendingWithId(int id) => _pending[id];

  void addPending(DesktopPendingNotification request) {
    _pending[request.id] = request;
  }

  @override
  Future<void> cancel(int id) async {
    cancelled.add(id);
    _pending.remove(id);
  }

  @override
  Future<void> schedule({
    required int id,
    required String title,
    required String body,
    required String providerLabel,
    required DateTime scheduledDate,
  }) async {
    scheduled.add((
      id: id,
      title: title,
      body: body,
      scheduledDate: scheduledDate,
    ));
    if (!(scheduleStarted?.isCompleted ?? true)) scheduleStarted!.complete();
    if (scheduleGate != null) await scheduleGate;
    _pending[id] = DesktopPendingNotification(
      id: id,
      title: title,
      body: body,
      payload: quotaResetReminderPayload,
    );
  }

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    required String providerLabel,
    String? payload,
  }) async {
    shown.add((id: id, title: title, body: body, payload: payload));
  }
}

void main() {
  tearDown(() {
    appThemeSpec.value = appThemeSystem;
    textScale.value = 1;
  });

  test('reset reminders use a fixed lead and fire immediately inside it', () {
    final now = DateTime(2026, 8, 21, 12);
    final hourReset = now.add(const Duration(hours: 1));
    final tenMinuteReset = now.add(const Duration(minutes: 10));

    expect(
      quotaResetReminderDeliveryTime(
        resetsAt: hourReset.millisecondsSinceEpoch ~/ 1000,
        now: now,
      ),
      hourReset.subtract(quotaResetReminderLeadTime),
    );
    expect(
      quotaResetReminderDeliveryTime(
        resetsAt: tenMinuteReset.millisecondsSinceEpoch ~/ 1000,
        now: now,
      ),
      now,
    );
    expect(
      quotaResetReminderDeliveryTime(
        resetsAt: now.millisecondsSinceEpoch ~/ 1000,
        now: now,
      ),
      isNull,
    );
  });

  test('analytics incident inventory follows the active desktop view', () {
    const incidents = [
      AnalyticsStorageIncident(
        provider: 'codex',
        tiers: ['history'],
        recordedAt: 1782000000,
      ),
      AnalyticsStorageIncident(
        provider: 'claude',
        tiers: ['buckets'],
        recordedAt: 1782000000,
      ),
    ];
    const defaultProfile = QuotaProfile(name: 'default');
    const claudeProfile = QuotaProfile(
      name: 'claude-only',
      providers: {'claude'},
    );
    const exactAccountProfile = QuotaProfile(
      name: 'exact',
      providers: {'claude'},
      accounts: {
        'claude': {'credential:opaque'},
      },
    );

    expect(
      analyticsIncidentsForView(incidents, defaultProfile, const {}),
      hasLength(2),
    );
    expect(
      analyticsIncidentsForView(
        incidents,
        claudeProfile,
        const {},
      ).single.provider,
      'claude',
    );
    expect(
      analyticsIncidentsForView(incidents, exactAccountProfile, const {}),
      isEmpty,
    );
    expect(
      analyticsIncidentsForView(incidents, defaultProfile, const {
        'claude|credential:opaque',
      }).map((incident) => incident.provider),
      ['codex'],
    );
    expect(
      analyticsIncidentPartialForView(
        true,
        const {'claude'},
        false,
        defaultProfile,
        const {},
      ),
      isTrue,
    );
    expect(
      analyticsIncidentPartialForView(
        true,
        const {'claude'},
        false,
        claudeProfile,
        const {},
      ),
      isTrue,
    );
    expect(
      analyticsIncidentPartialForView(
        true,
        const {'codex'},
        false,
        claudeProfile,
        const {},
      ),
      isFalse,
    );
    expect(
      analyticsIncidentPartialForView(
        true,
        const {'claude'},
        false,
        defaultProfile,
        const {'claude'},
      ),
      isFalse,
    );
    expect(
      analyticsIncidentPartialForView(
        true,
        const {},
        true,
        claudeProfile,
        const {'claude'},
      ),
      isTrue,
    );
  });

  test('expanded mode keeps a viable desktop minimum width', () {
    expect(desktopMinimumWindowSize(compact: true), const Size(200, 40));
    expect(desktopMinimumWindowSize(compact: false), const Size(320, 120));
  });

  test('webhook delivery status never exposes raw transport errors', () {
    expect(
      webhookDeliveryStatus(
        const WebhookResult(ok: false, error: 'secret-bearing-url'),
      ),
      'Last delivery failed',
    );
    expect(
      webhookDeliveryStatus(const WebhookResult(ok: false, statusCode: 503)),
      'Last delivery failed (HTTP 503)',
    );
    expect(
      webhookDeliveryStatus(const WebhookResult(ok: true, statusCode: 204)),
      'Last delivery succeeded',
    );
  });

  test('pool headroom excludes stale, drifted, and invalid-time evidence', () {
    const now = 1782000000;
    final trusted = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now,
      windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
    );
    final stale = ProviderQuota.fromJson({...trusted.toJson(), 'stale': true});
    final drifted = trusted.withProviderDrift(
      'weekly usage fell without a reset',
      now,
    );
    final missingTime = ProviderQuota.fromJson({
      ...trusted.toJson(),
      'as_of': 0,
    });
    final future = ProviderQuota.fromJson({
      ...trusted.toJson(),
      'as_of': now + kQuotaEvidenceClockSkewSeconds + 1,
    });

    expect(
      trustedPoolHeadroom([trusted, stale, drifted, missingTime, future], now),
      80,
    );
    expect(
      trustedPoolHeadroom([stale, drifted, missingTime, future], now),
      isNull,
    );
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
    expect(trustedPoolHeadroom([partialAg], now), closeTo(69.1, 0.01));
  });

  test('preference load warnings preserve the actual failure class', () {
    final invalid = preferenceLoadWarning(
      const PrefsLoadResult(
        prefs: Prefs(),
        failure: PrefsLoadFailure.invalidData,
        retainedExistingFile: true,
      ),
    );
    final unsupported = preferenceLoadWarning(
      const PrefsLoadResult(
        prefs: Prefs(),
        failure: PrefsLoadFailure.unsupportedFile,
        retainedExistingFile: true,
      ),
    );

    expect(invalid, contains('invalid'));
    expect(invalid, isNot(contains('protected')));
    expect(unsupported, contains('unsupported'));
    expect(
      preferenceLoadWarning(const PrefsLoadResult(prefs: Prefs())),
      isNull,
    );
  });

  testWidgets('desktop routing honors the active profile preference', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final snapshot = [
      _routeQuota('claude', 'Claude', now, usedPercent: 30),
      _routeQuota('codex', 'Codex', now, usedPercent: 40),
    ];
    const preferred = QuotaProfile(
      name: 'preferred',
      preferenceOrder: ['codex'],
    );

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            activeProfile: 'preferred',
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => snapshot,
          testProfiles: const [
            QuotaProfile(name: defaultProfileName),
            preferred,
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('next  Codex'), findsOneWidget);
    final nextLine = tester.widget<Text>(
      find.textContaining('next  Codex').first,
    );
    expect(nextLine.style?.fontWeight, FontWeight.w600);
    final details = find.byMaterialTooltip('Explain recommendation');
    expect(details, findsOneWidget);

    final detailsButton = tester
        .widgetList<AppChromeIconButton>(find.byType(AppChromeIconButton))
        .singleWhere((button) => button.tooltip == 'Explain recommendation');
    expect(detailsButton.focusNode, isNotNull);
    detailsButton.focusNode!.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, same(detailsButton.focusNode));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(find.text('Why this recommendation?'), findsOneWidget);
    expect(find.textContaining('Use codex'), findsOneWidget);
    expect(find.textContaining('Evidence: live authoritative'), findsOneWidget);
    expect(
      find.textContaining('Spend: measured quota-plan budget.'),
      findsOneWidget,
    );
    expect(find.textContaining('Fallback:'), findsOneWidget);
    expect(find.text('Decision id'), findsOneWidget);
    expect(find.textContaining('qb-'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();
  });

  testWidgets('desktop routing exposes the active quota-stretch policy', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final snapshot = [
      _routeQuota('claude', 'Claude', now, usedPercent: 80),
      ProviderQuota(
        provider: 'ollama',
        displayName: 'Ollama',
        account: 'local',
        asOf: now,
        kind: ProviderQuotaKind.local,
        models: const [ModelInfo(id: 'qwen:7b', local: true, loaded: true)],
      ),
    ];
    const stretch = QuotaProfile(
      name: 'stretch',
      routingPolicy: ProfileRoutingPolicy.quotaStretch,
    );

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            activeProfile: 'stretch',
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => snapshot,
          testProfiles: const [
            QuotaProfile(name: defaultProfileName),
            stretch,
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('next  Ollama'), findsOneWidget);
    await tester.tap(find.byMaterialTooltip('Explain recommendation'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Quota-stretch policy:'), findsOneWidget);
    expect(
      find.text('Routing policy: Quota stretch at 25% reserve'),
      findsOneWidget,
    );
    expect(find.text('Decision id'), findsOneWidget);
  });

  testWidgets('empty profile explains a legacy Codex credential filter', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    const legacy = QuotaProfile(
      name: 'legacy-codex',
      accounts: {
        'codex': {'plus'},
      },
    );

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            activeProfile: 'legacy-codex',
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => [
            ProviderQuota(
              provider: 'codex',
              displayName: 'Codex',
              account: 'account 01234567',
              asOf: now,
              windows: [
                QuotaWindow(
                  label: 'weekly',
                  usedPercent: 20,
                  resetsAt: now + 86400,
                ),
              ],
            ),
          ],
          testProfiles: const [
            QuotaProfile(name: defaultProfileName),
            legacy,
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('older Codex account filter'), findsOneWidget);
    expect(find.textContaining('current Codex credential'), findsOneWidget);
    expect(find.text('Edit profile'), findsOneWidget);
  });

  testWidgets('all-hidden fleet explains how to restore a provider', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            hidden: {'claude'},
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => [
            _routeQuota('claude', 'Claude', now, usedPercent: 20),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    const message =
        'All providers in Default are hidden. Open Settings > Cards to show one.';
    expect(find.text(message), findsOneWidget);
    expect(find.bySemanticsLabel(message), findsOneWidget);
    expect(find.textContaining('No providers in'), findsNothing);
    expect(find.text('Open Settings'), findsOneWidget);
    await tester.tap(find.text('Open Settings'));
    await tester.pumpAndSettle();
    expect(find.textContaining('0 of 1 cards visible'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('settings-show-all')));
    await tester.pumpAndSettle();
    expect(find.textContaining('1 of 1 cards visible'), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-show-all')), findsNothing);
    await tester.tap(find.byMaterialTooltip('Close settings'));
    await tester.pumpAndSettle();
    expect(find.byType(ProviderTile), findsOneWidget);
  });

  testWidgets('desktop routing applies model capability budget gates', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final snapshot = [
      _routeQuota(
        'antigravity',
        'Antigravity',
        now,
        usedPercent: 10,
        modelQuotas: [
          ModelQuota(
            model: 'Gemini 3.1 Pro',
            usedPercent: 100,
            resetsAt: now + 3600,
          ),
          ModelQuota(
            model: 'Gemini 3 Flash',
            usedPercent: 10,
            resetsAt: now + 3600,
          ),
        ],
      ),
      _routeQuota('codex', 'Codex', now, usedPercent: 45),
    ];

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () async => snapshot,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('next  Codex'), findsOneWidget);
    expect(find.textContaining('next  Antigravity'), findsNothing);
  });

  testWidgets('desktop routing honors active cross-process leases', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final leases = InMemoryRouteLeaseStore(idFactory: () => 'lease-1');
    leases.reserve(
      provider: 'claude',
      account: 'default',
      now: now,
      leaseSeconds: 120,
      weightPercent: 30,
    );
    final snapshot = [
      _routeQuota('claude', 'Claude', now, usedPercent: 20),
      _routeQuota('codex', 'Codex', now, usedPercent: 35),
    ];

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () async => snapshot,
          leaseStore: leases,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('next  Codex'), findsOneWidget);
  });

  testWidgets('dashboard exposes a bounded webhook delivery failure', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    var posts = 0;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            enableNotifications: false,
            webhookUrl: 'http://127.0.0.1:9000/quota',
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => [
            ProviderQuota(
              provider: 'claude',
              displayName: 'Claude',
              account: 'test',
              asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              windows: [QuotaWindow(label: '5h', usedPercent: 100)],
            ),
          ],
          alertPoster: (url, payload, {required allowExternal}) async {
            posts++;
            return const WebhookResult(
              ok: false,
              statusCode: 503,
              error: 'secret-bearing-url',
            );
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(posts, 1);
    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.alerts);
    expect(find.text('Alert webhook: delivery failed'), findsOneWidget);

    await tester.tap(find.text('Alert webhook: delivery failed'));
    await tester.pumpAndSettle();
    expect(find.text('Last delivery failed (HTTP 503)'), findsOneWidget);
    expect(find.textContaining('secret-bearing-url'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.liveRegion == true,
      ),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('settings-close')), findsOneWidget);
    await selectSettingsCategory(tester, SettingsCategory.alerts);
    expect(find.text('Alert webhook: delivery failed'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'slow webhook overlap stays single-flight and preserves alert arming',
    (tester) async {
      await _useDesktopSurface(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      ProviderQuota quota(double used) => ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'test',
        asOf: now,
        windows: [QuotaWindow(label: '5h', usedPercent: used)],
      );
      final red = quota(100);
      final recovered = quota(20);
      var current = red;
      var posts = 0;
      final firstPostStarted = Completer<void>();
      final releaseFirstPost = Completer<void>();

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(
              enableNotifications: false,
              webhookUrl: 'http://127.0.0.1:9000/quota',
              setupDone: true,
            ),
            demoMode: false,
            collector: () async => [current],
            alertPoster: (url, payload, {required allowExternal}) async {
              posts++;
              if (posts == 1) {
                firstPostStarted.complete();
                await releaseFirstPost.future;
              }
              return const WebhookResult(ok: true, statusCode: 204);
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(firstPostStarted.isCompleted, isTrue);
      expect(posts, 1);

      // A completed refresh while the first transport awaits is coalesced into
      // the same flight. It must not start a duplicate webhook batch.
      await tester.tap(find.byMaterialTooltip('Refresh now'));
      await tester.pump();
      await tester.pump();
      expect(posts, 1);

      releaseFirstPost.complete();
      await tester.pump();
      await tester.pump();
      expect(posts, 1);

      // The coalesced red check remains armed, so another steady-red refresh is
      // silent. Recovery clears the edge, and a later red crossing fires once.
      await tester.tap(find.byMaterialTooltip('Refresh now'));
      await tester.pump();
      await tester.pump();
      expect(posts, 1);

      current = recovered;
      await tester.tap(find.byMaterialTooltip('Refresh now'));
      await tester.pump();
      await tester.pump();
      expect(posts, 1);

      current = red;
      await tester.tap(find.byMaterialTooltip('Refresh now'));
      await tester.pump();
      await tester.pump();
      expect(posts, 2);

      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'setup labels legacy provider drift accessibly in ${brightness.name}',
      (tester) async {
        await _useDesktopSurface(tester);
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final legacy =
            ProviderQuota(
                  provider: 'claude',
                  displayName: 'Claude',
                  account: 'test',
                  asOf: now - 3600,
                  windows: [QuotaWindow(label: 'weekly', usedPercent: 40)],
                )
                .withSuspect('legacy concern')
                .asProviderDriftQuarantine(
                  'unresolved legacy provider drift: legacy concern',
                  now - 30,
                );
        final chrome = AppChromeTheme.forSpec(brightness, appThemeSystem);
        final theme = ThemeData(brightness: brightness)
            .copyWith(extensions: [chrome]);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Dashboard.test(
              prefs: const Prefs(enableNotifications: false, setupDone: true),
              demoMode: false,
              collector: () async => [legacy],
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byMaterialTooltip('Setup and help'));
        await tester.pumpAndSettle();

        final label = tester.widget<Text>(find.text('provider drift'));
        final dialogContext = tester.element(find.byType(Dialog));
        final dialog = tester.widget<Dialog>(find.byType(Dialog));
        final background =
            dialog.backgroundColor ??
            Theme.of(dialogContext).dialogTheme.backgroundColor ??
            Theme.of(dialogContext).colorScheme.surface;
        expect(
          _contrastRatio(label.style!.color!, background),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          find.descendant(
            of: find.byType(Dialog),
            matching: find.text('no live data'),
          ),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('provider setup distinguishes throttling from reconnecting', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final throttled = ProviderQuota(
      provider: 'antigravity',
      displayName: 'Antigravity',
      account: 'test',
      asOf: now,
      ok: false,
      error: 'HTTP 429',
      pipeHealth: providerPipeHealthThrottled,
      httpStatus: 429,
      retryAfterSeconds: 120,
    );
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () async => [throttled],
          providerConnector: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byMaterialTooltip('Setup and help'));
    await tester.pumpAndSettle();

    final dialog = find.byType(Dialog);
    expect(
      find.descendant(of: dialog, matching: find.text('rate limited')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text('no live data')),
      findsNothing,
    );
    expect(find.textContaining('needs reconnecting'), findsNothing);
    expect(
      find.descendant(
        of: dialog,
        matching: find.widgetWithText(TextButton, 'Connect'),
      ),
      findsNothing,
    );
    expect(find.byMaterialTooltip('Set up Antigravity'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('provider setup refresh keeps every matching account visible', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final needsLogin = ProviderQuota(
      provider: 'grok',
      displayName: 'Grok',
      account: 'old@example.com',
      asOf: now,
      ok: true,
      error: 'no token - run: quotabot login grok',
    );
    final fresh = ProviderQuota(
      provider: 'grok',
      displayName: 'Grok',
      account: 'fresh@example.com',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 86400),
      ],
    );
    var collections = 0;
    var connections = 0;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () async {
            collections++;
            return collections == 1 ? [needsLogin] : [needsLogin, fresh];
          },
          providerConnector: (provider) async {
            expect(provider, 'grok');
            connections++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(collections, 1);

    await tester.tap(find.byMaterialTooltip('Setup and help'));
    await tester.pumpAndSettle();
    final dialog = find.byType(Dialog);
    expect(
      find.descendant(of: dialog, matching: find.text('no live data')),
      findsOneWidget,
    );
    final connect = find.descendant(
      of: dialog,
      matching: find.widgetWithText(TextButton, 'Connect'),
    );
    expect(connect, findsOneWidget);

    await tester.tap(connect);
    await tester.pumpAndSettle();

    expect(connections, 1);
    expect(collections, 2);
    expect(
      find.text(
        'Grok connected, but the selected account is still unconfirmed',
      ),
      findsOneWidget,
    );
    expect(find.text('Grok connected'), findsNothing);
    expect(find.byType(Dialog), findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.text('live')),
      findsOneWidget,
    );
    expect(find.text('Grok (old@example.com)'), findsOneWidget);
    expect(find.text('Grok (fresh@example.com)'), findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.text('no live data')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.widgetWithText(TextButton, 'Connect'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'provider setup keeps a failed grant beside a live host account',
    (tester) async {
      await _useDesktopSurface(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final hostAccount = 'credential:${List.filled(64, 'a').join()}';
      final grantAccount = 'credential:${List.filled(64, 'b').join()}';
      final liveHost = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: hostAccount,
        asOf: now,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 86400),
        ],
      );
      final failedGrant = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: grantAccount,
        asOf: now,
        ok: false,
        error: 'refresh grant unavailable',
      );

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(enableNotifications: false, setupDone: true),
            demoMode: false,
            collector: () async => [liveHost, failedGrant],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byMaterialTooltip('Setup and help'));
      await tester.pumpAndSettle();

      final dialog = find.byType(Dialog);
      expect(
        find.descendant(
          of: dialog,
          matching: find.text('Claude (account aaaaaaaa)'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.text('Claude (account bbbbbbbb)'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('live')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('no live data')),
        findsOneWidget,
      );
      expect(
        find.byMaterialTooltip('Set up Claude (account bbbbbbbb)'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('provider setup stays bounded at narrow width and 2x text', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 900);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final invalid = ProviderQuota(
      provider: 'grok',
      displayName: 'Grok',
      account: 'work@example.com',
      asOf: now,
      perMachine: true,
      sourceClass: ProviderSourceClass.passiveLocalEvidence,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 86400),
      ],
    );
    expect(invalid.sourceClassViolation, isNotNull);

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () async => [invalid],
          providerConnector: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byMaterialTooltip('Setup and help'));
    await tester.pumpAndSettle();

    expect(find.text('invalid evidence'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Connect'), findsNothing);
    expect(find.byMaterialTooltip('Set up Grok'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('provider connect recollects after an active refresh', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final needsLogin = ProviderQuota(
      provider: 'grok',
      displayName: 'Grok',
      account: 'test@example.com',
      asOf: now,
      ok: true,
      error: 'no token - run: quotabot login grok',
    );
    final fresh = ProviderQuota(
      provider: 'grok',
      displayName: 'Grok',
      account: 'test@example.com',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 86400),
      ],
    );
    final activeRefresh = Completer<List<ProviderQuota>>();
    var collections = 0;
    var connections = 0;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () {
            collections++;
            if (collections == 1) return Future.value([needsLogin]);
            if (collections == 2) return activeRefresh.future;
            return Future.value([fresh]);
          },
          providerConnector: (provider) async {
            expect(provider, 'grok');
            connections++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byMaterialTooltip('Refresh now'));
    await tester.pump();
    expect(collections, 2);

    await tester.tap(find.byMaterialTooltip('Setup and help'));
    await tester.pumpAndSettle();
    final connect = find.descendant(
      of: find.byType(Dialog),
      matching: find.widgetWithText(TextButton, 'Connect'),
    );
    await tester.tap(connect);
    await tester.pump();
    expect(connections, 1);
    expect(collections, 2);

    activeRefresh.complete([needsLogin]);
    await tester.pumpAndSettle();

    expect(collections, 3);
    expect(find.text('Grok connected'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('failed secure preference save stays visible and actionable', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    var saveAttempts = 0;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          prefsSaver: (_) async {
            saveAttempts++;
            throw const PrefsStorageException();
          },
        ),
      ),
    );
    await tester.pump();

    await _selectMenuValue(tester, 'webhook');
    await tester.enterText(
      find.byType(TextField),
      'http://127.0.0.1:9000/quota',
    );
    await tester.tap(find.widgetWithText(TextButton, 'Save'));
    await tester.pumpAndSettle();

    expect(saveAttempts, 1);
    expect(
      find.text('Webhook not saved (storage unavailable)'),
      findsOneWidget,
    );
    expect(
      find.text('Settings not saved (storage unavailable)'),
      findsOneWidget,
    );
  });

  testWidgets('compact mode keeps a failed preference save visible', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          prefsSaver: (_) async => throw const PrefsStorageException(),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byMaterialTooltip('Collapse'));
    await tester.pumpAndSettle();

    const warning = 'Settings not saved (storage unavailable)';
    final warningTooltip = find.byWidgetPredicate(
      (widget) =>
          widget is Tooltip && (widget.message?.contains(warning) ?? false),
    );
    expect(find.byMaterialTooltip('Expand'), findsOneWidget);
    expect(warningTooltip, findsOneWidget);
    expect(
      find.descendant(
        of: warningTooltip,
        matching: find.byIcon(Icons.warning_amber_rounded),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(RegExp(RegExp.escape(warning))),
      findsOneWidget,
    );
  });

  testWidgets('tray initialization failure explains close behavior', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          trayInitializer: () async => throw StateError('private details'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text(trayUnavailableMessage), findsOneWidget);
    expect(find.textContaining('private details'), findsNothing);
    expect(find.bySemanticsLabel(trayUnavailableMessage), findsOneWidget);

    await tester.tap(find.byMaterialTooltip('Collapse'));
    await tester.pump();
    expect(find.byMaterialTooltip(trayUnavailableMessage), findsOneWidget);
    expect(find.textContaining('private details'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact mode pins recommendation details at minimum width', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(200, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => [
            _routeQuota('antigravity', 'Antigravity', now),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final decision = find.byKey(const ValueKey('compact-route-decision'));
    final decisionSemantics = find.bySemanticsLabel(
      RegExp(r'next  Antigravity.*Open decision details'),
    );
    final decisionSemanticsNode = find.semantics.byLabel(
      RegExp(r'next  Antigravity.*Open decision details'),
    );
    expect(decision, findsOneWidget);
    expect(find.textContaining('next  Antigravity'), findsOneWidget);
    expect(find.text('80'), findsWidgets);
    expect(decisionSemantics, findsOneWidget);
    expect(
      tester
          .getSemantics(decisionSemantics)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
    expect(find.byMaterialTooltip('Expand'), findsOneWidget);
    expect(find.byMaterialTooltip('Close'), findsOneWidget);

    final decisionButton = tester.widget<InkWell>(decision);
    expect(decisionButton.focusNode, isNotNull);
    decisionButton.focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(find.text('Why this recommendation?'), findsOneWidget);
    expect(find.textContaining('Use antigravity'), findsOneWidget);
    expect(find.text('Decision id'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();
    expect(decisionButton.focusNode!.hasFocus, isTrue);

    tester.semantics.performAction(decisionSemanticsNode, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(find.text('Why this recommendation?'), findsOneWidget);
    expect(find.text('Decision id'), findsOneWidget);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('compact route preserves selected account identity', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            showAccounts: true,
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => _multiAccountClaude(now),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.textContaining('next  Claude (personal@example.com)'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        RegExp(
          r'next  Claude \(personal@example\.com\).*Open decision details',
        ),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('compact-route-decision')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('next  Claude (personal@example.com)'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('compact-route-decision')),
        matching: find.textContaining('next  Claude (personal@example.com)'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets(
    'compact chip displays open pool headroom for partial Antigravity',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 200);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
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
        _wrap(
          Dashboard.test(
            prefs: const Prefs(
              compact: true,
              enableNotifications: false,
              setupDone: true,
            ),
            demoMode: false,
            collector: () async => [partialAg],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('69'), findsOneWidget);
      expect(find.text('0'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('compact auto width keeps a visible route at 2x text', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(286, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => [
            _routeQuota('antigravity', 'Antigravity', now),
          ],
        ),
        textScaler: const TextScaler.linear(2),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('next  Antigravity'), findsOneWidget);
    expect(find.text('80'), findsWidgets);
    for (final tooltip in ['Expand', 'Close']) {
      final rect = tester.getRect(find.byMaterialTooltip(tooltip));
      expect(rect.left, greaterThanOrEqualTo(0), reason: tooltip);
      expect(rect.right, lessThanOrEqualTo(286), reason: tooltip);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact no-route auto width stays visible at 2x text', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(286, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => [
            ProviderQuota(
              provider: 'grok',
              displayName: 'Grok',
              account: 'default',
              asOf: now,
            ),
          ],
        ),
        textScaler: const TextScaler.linear(2),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.textContaining('next  your usual model (no quota read yet)'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact no-route decision stays explicit at minimum width', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(200, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => [
            ProviderQuota(
              provider: 'grok',
              displayName: 'Grok',
              account: 'default',
              asOf: now,
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final decision = find.byKey(const ValueKey('compact-route-decision'));
    expect(decision, findsOneWidget);
    expect(
      find.textContaining('next  your usual model (no quota read yet)'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        RegExp(r'next  your usual model.*Open decision details'),
      ),
      findsOneWidget,
    );

    await tester.tap(decision);
    await tester.pumpAndSettle();
    expect(find.text('Why no route is safe'), findsOneWidget);
    expect(find.textContaining('No live quota data.'), findsOneWidget);
    expect(find.textContaining('Fallback:'), findsOneWidget);
    expect(find.text('Decision id'), findsOneWidget);
    expect(
      find.bySemanticsLabel(
        'No current quota data; showing cached or unavailable providers',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact empty profile and no-route fit at minimum width', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(200, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            enableNotifications: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => const <ProviderQuota>[],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey('compact-route-decision')),
      findsOneWidget,
    );
    expect(find.text('No providers - Edit profile'), findsOneWidget);
    expect(find.text('Edit profile'), findsNothing);
    for (final tooltip in ['Expand', 'Close']) {
      final rect = tester.getRect(find.byMaterialTooltip(tooltip));
      expect(rect.left, greaterThanOrEqualTo(0), reason: tooltip);
      expect(rect.right, lessThanOrEqualTo(200), reason: tooltip);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact stacked warnings keep the no-route control on screen', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(200, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    const warning = 'Settings not loaded (storage unavailable)';

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            enableNotifications: false,
            setupDone: true,
          ),
          startupStorageWarning: warning,
          demoMode: false,
          collector: () async => [
            ProviderQuota(
              provider: 'grok',
              displayName: 'Grok',
              account: 'default',
              asOf: now,
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey('compact-route-decision')),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        RegExp(r'next  your usual model.*Open decision details'),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(RegExp(RegExp.escape(warning))),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        RegExp(
          'No current quota data; showing cached or unavailable providers',
        ),
      ),
      findsOneWidget,
    );
    for (final tooltip in ['Expand', 'Close']) {
      final rect = tester.getRect(find.byMaterialTooltip(tooltip));
      expect(rect.left, greaterThanOrEqualTo(0), reason: tooltip);
      expect(rect.right, lessThanOrEqualTo(200), reason: tooltip);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact warning and no-route controls fit at 2x text', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(200, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    const warning = 'Settings not loaded (storage unavailable)';

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            compact: true,
            enableNotifications: false,
            setupDone: true,
          ),
          startupStorageWarning: warning,
          demoMode: false,
          collector: () async => [
            ProviderQuota(
              provider: 'grok',
              displayName: 'Grok',
              account: 'default',
              asOf: now,
            ),
          ],
        ),
        textScaler: const TextScaler.linear(2),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.bySemanticsLabel(
        RegExp(r'next  your usual model.*Open decision details'),
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(RegExp(RegExp.escape(warning))),
      findsOneWidget,
    );
    for (final tooltip in ['Expand', 'Close']) {
      final control = find.byMaterialTooltip(tooltip);
      expect(control, findsOneWidget);
      final rect = tester.getRect(control);
      expect(rect.left, greaterThanOrEqualTo(0), reason: tooltip);
      expect(rect.right, lessThanOrEqualTo(200), reason: tooltip);
      expect(rect.width, greaterThanOrEqualTo(28), reason: tooltip);
      expect(rect.height, greaterThanOrEqualTo(28), reason: tooltip);
    }
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets(
    'compact provider chips focus and reveal overflow from keyboard',
    (tester) async {
      final semantics = tester.ensureSemantics();
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(210, 600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final providers = List<ProviderQuota>.generate(
        10,
        (index) => ProviderQuota(
          provider: 'provider$index',
          displayName: 'Provider $index',
          account: 'default',
          asOf: now,
          windows: [QuotaWindow(label: 'weekly', usedPercent: index * 5)],
        ),
      );

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(
              compact: true,
              enableNotifications: false,
              setupDone: true,
            ),
            demoMode: false,
            collector: () async => providers,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      final horizontalScroll = find.byWidgetPredicate(
        (widget) =>
            widget is SingleChildScrollView &&
            widget.scrollDirection == Axis.horizontal,
      );
      final lastChip = find.byKey(const ValueKey('compact-provider-provider9'));
      expect(horizontalScroll, findsOneWidget);
      expect(lastChip, findsOneWidget);
      expect(
        tester.getRect(lastChip).left,
        greaterThan(tester.getRect(horizontalScroll).right),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final decision = tester.widget<InkWell>(
        find.byKey(const ValueKey('compact-route-decision')),
      );
      expect(decision.focusNode?.hasFocus, isTrue);

      var reachedLastProvider = false;
      for (var i = 0; i < providers.length + 3; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        if (tester
                .getSemantics(lastChip)
                .getSemanticsData()
                .flagsCollection
                .isFocused ==
            Tristate.isTrue) {
          reachedLastProvider = true;
          break;
        }
      }

      final focused = tester.getSemantics(lastChip).getSemanticsData();
      expect(reachedLastProvider, isTrue);
      expect(focused.flagsCollection.isFocused, Tristate.isTrue);
      expect(
        tester.getRect(lastChip).left,
        lessThan(tester.getRect(horizontalScroll).right),
      );
      expect(
        tester.getRect(lastChip).right,
        greaterThan(tester.getRect(horizontalScroll).left),
      );
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets('profile delete failure is bounded and keeps the profile', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    const work = QuotaProfile(name: 'work', providers: {'grok'});
    var deleteAttempts = 0;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            activeProfile: 'work',
            enableNotifications: false,
            setupDone: true,
          ),
          testProfiles: [QuotaProfile.defaultProfile(), work],
          profileDeleter: (_) {
            deleteAttempts++;
            throw StateError('private-profile-path');
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _selectMenuValue(tester, 'profiles:manage');
    expect(find.text('Profiles'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(deleteAttempts, 1);
    expect(find.text('Could not delete profile.'), findsOneWidget);
    expect(find.textContaining('private-profile-path'), findsNothing);
    expect(tester.takeException(), isNull);

    await _selectMenuValue(tester, 'profiles:manage');
    expect(find.text('Delete'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('demo dashboard exercises quota, compact, and analytics views', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    await tester.pumpWidget(
      _wrap(const Dashboard.test(prefs: Prefs(showAccounts: true))),
    );
    await tester.pump();

    expect(find.text('Quota'), findsOneWidget);
    expect(find.byType(ProviderTile), findsNWidgets(7));
    expect(find.text('Claude'), findsWidgets);
    expect(find.byIcon(Icons.alt_route_rounded), findsOneWidget);

    await tester.tap(find.byType(ProviderTile).first);
    await tester.pump();
    expect(find.byType(InsightsPanel), findsOneWidget);

    await tester.tap(find.byMaterialTooltip('Quota analytics'));
    await tester.pump();
    expect(find.text('Analytics'), findsOneWidget);
    expect(find.byType(FleetScreen), findsOneWidget);

    await tester.tap(find.byMaterialTooltip('Back to quotas'));
    await tester.pump();
    expect(find.text('Quota'), findsOneWidget);

    await tester.tap(find.byMaterialTooltip('Collapse'));
    await tester.pump();
    expect(find.byMaterialTooltip('Expand'), findsOneWidget);
    expect(find.textContaining('next  Antigravity'), findsWidgets);
    expect(find.byType(ProviderTile), findsNothing);

    await tester.tap(find.byMaterialTooltip('Expand'));
    await tester.pump();
    expect(find.byType(ProviderTile), findsNWidgets(7));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('analytics header remains usable at the target window width', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(340, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      _wrap(
        const Dashboard.test(prefs: Prefs(showAccounts: true)),
        textScaler: const TextScaler.linear(2),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.tap(find.byMaterialTooltip('Quota analytics'));
    await tester.pump();

    for (final tooltip in [
      'Refresh now',
      'Back to quotas',
      'Collapse',
      'Setup and help',
      'Close',
    ]) {
      final rect = tester.getRect(find.byMaterialTooltip(tooltip));
      expect(rect.left, greaterThanOrEqualTo(0), reason: tooltip);
      expect(rect.right, lessThanOrEqualTo(340), reason: tooltip);
    }
    final analyticsLayoutError = tester.takeException();
    expect(
      analyticsLayoutError,
      isNull,
      reason: analyticsLayoutError is FlutterError
          ? analyticsLayoutError.toStringDeep()
          : analyticsLayoutError?.toString(),
    );
  });

  testWidgets('quota header stacks at the target screenshot width', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(340, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      _wrap(const Dashboard.test(prefs: Prefs(showAccounts: true))),
    );
    await tester.pump();

    final title = tester.getRect(find.text('Quota'));
    final refresh = tester.getRect(find.byMaterialTooltip('Refresh now'));
    expect(refresh.top, greaterThanOrEqualTo(title.bottom));
    expect(refresh.right, lessThanOrEqualTo(340));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'analytics renders over compact mode and Back restores the strip',
    (tester) async {
      await _useDesktopSurface(tester);
      await tester.pumpWidget(
        _wrap(
          const Dashboard.test(
            prefs: Prefs(compact: true, showAccounts: true),
            initialAnalytics: true,
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(FleetScreen), findsOneWidget);
      expect(find.byMaterialTooltip('Back to quotas'), findsOneWidget);

      await tester.tap(find.byMaterialTooltip('Back to quotas'));
      await tester.pump();
      expect(find.byType(FleetScreen), findsNothing);
      expect(find.byMaterialTooltip('Expand'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('app applies theme and text-scale changes to the full subtree', (
    tester,
  ) async {
    late BuildContext appContext;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    textScale.value = TextSize.large.scale;
    appThemeSpec.value = appThemeLight;

    await tester.pumpWidget(
      QuotaBotApp.test(
        prefs: const Prefs(),
        testHome: Builder(
          builder: (context) {
            appContext = context;
            return const Text('ready');
          },
        ),
      ),
    );
    await tester.pump();

    expect(Theme.of(appContext).brightness, Brightness.light);
    expect(MediaQuery.textScalerOf(appContext).scale(10), 23);
    expect(Theme.of(appContext).textTheme.bodyMedium?.fontFeatures, isNotEmpty);

    appThemeSpec.value = appThemeHacker;
    await tester.pumpAndSettle();
    expect(Theme.of(appContext).brightness, Brightness.dark);
    expect(
      Theme.of(appContext).extension<AppChromeTheme>()?.accent,
      const Color(0xFF8FD19E),
    );
  });

  testWidgets('dashboard menus update local state without host side effects', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    await tester.pumpWidget(_wrap(const Dashboard.test(prefs: Prefs())));
    await tester.pump();

    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.cards);
    expect(find.text('Provider order'), findsOneWidget);
    await selectSettingsCategory(tester, SettingsCategory.alerts);
    expect(find.text('Configure alert webhook'), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await tester.pumpAndSettle();

    for (final value in [
      'sort:alpha',
      'sort:avail',
      'sort:used',
      'sort:default',
      'cad:m15',
      'cad:h1',
      'cad:smart',
      'always_on_top',
      'show_in_taskbar',
      'notifications',
      'show_accounts',
      'text:small',
      'text:large',
      'text:medium',
    ]) {
      await _selectMenuValue(tester, value);
    }

    await _selectMenuValue(tester, 'profiles:manage');
    expect(find.text('Profiles'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();

    await _selectMenuValue(tester, 'webhook');
    await tester.enterText(
      find.byType(TextField),
      'https://alerts.example.test/quota',
    );
    await tester.pump();
    expect(find.textContaining('not loopback'), findsOneWidget);
    final blockedSave = tester.widget<TextButton>(
      find.widgetWithText(TextButton, 'Save'),
    );
    expect(blockedSave.onPressed, isNull);
    await tester.tap(
      find.widgetWithText(
        CheckboxListTile,
        'Allow an external (non-loopback) host',
      ),
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, 'Save'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-close')));
    await tester.pumpAndSettle();

    await tester.tap(find.byMaterialTooltip('Setup and help'));
    await tester.pumpAndSettle();
    expect(find.text('Providers'), findsOneWidget);
    await tester.tap(find.byMaterialTooltip('Close providers'));
    await tester.pumpAndSettle();

    await tester.longPress(find.byType(ProviderTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set up Claude'));
    await tester.pumpAndSettle();
    expect(find.text('Set up Claude'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();

    await tester.longPress(find.byType(ProviderTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hide Claude'));
    await tester.pumpAndSettle();
    expect(find.byType(ProviderTile), findsNWidgets(6));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('settings checks GitHub releases only after user action', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    var checks = 0;
    final nextMajor = int.parse(quotabotAppVersion.split('.').first) + 1;
    final newerVersion = '$nextMajor.0.0';
    final latest = QuotabotRelease(
      tag: 'v$newerVersion',
      version: newerVersion,
      url: 'https://github.com/blisspixel/quotabot/releases/tag/v$newerVersion',
      prerelease: false,
    );
    final stable = latest;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          updateChecker: () async {
            checks++;
            return QuotabotUpdateStatus(
              currentVersion: quotabotAppVersion,
              currentBuild: quotabotAppBuild,
              stable: stable,
              latest: latest,
            );
          },
        ),
      ),
    );
    await tester.pump();

    expect(checks, 0);
    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Cards'), findsWidgets);
    expect(find.text('Window'), findsOneWidget);
    expect(find.text('Route'), findsOneWidget);
    expect(find.text('Alerts'), findsOneWidget);
    expect(find.text('Updates'), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-check-updates')), findsNothing);
    expect(find.text('Installed build: $quotabotAppBuild'), findsNothing);
    expect(checks, 0);

    await selectSettingsCategory(tester, SettingsCategory.updates);
    final checkUpdates = find.byKey(const ValueKey('settings-check-updates'));
    await tester.ensureVisible(checkUpdates);
    await tester.tap(checkUpdates);
    await tester.pump();
    await tester.pump();
    expect(checks, 1);
    expect(find.text('Update available'), findsOneWidget);
    expect(find.text('Latest release: $newerVersion'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog).last,
        matching: find.text('Installed build: $quotabotAppBuild'),
      ),
      findsOneWidget,
    );
    expect(find.text('Latest stable: 0.10.0'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(AlertDialog).last,
        matching: find.widgetWithText(FilledButton, 'Install latest update'),
      ),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(FilledButton, 'Open stable update'),
      findsNothing,
    );
    expect(find.text('Open stable release'), findsNothing);
    expect(find.text('Open preview release'), findsNothing);
    expect(find.text('Open releases'), findsNothing);
    expect(find.textContaining(quotabotOsInstallLine()), findsWidgets);

    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('update instructions stay usable in a small desktop window', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(480, 520);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const latest = QuotabotRelease(
      tag: 'v1.0.0',
      version: '1.0.0',
      url: quotabotReleasesUrl,
      prerelease: false,
    );
    await tester.pumpWidget(
      QuotaBotApp.test(
        prefs: const Prefs(),
        testHome: Dashboard.test(
          prefs: const Prefs(setupDone: true, enableNotifications: false),
          updateChecker: () async => const QuotabotUpdateStatus(
            currentVersion: quotabotAppVersion,
            stable: latest,
            latest: latest,
          ),
          cliUpdater: () async => const QuotabotCliInstallResult(
            ok: true,
            installed: true,
            message: 'Installed CLI 1.0.0.',
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.updates);
    final check = find.byKey(const ValueKey('settings-check-updates'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Update available'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final install = find.widgetWithText(FilledButton, 'Install latest update');
    expect(install.hitTestable(), findsOneWidget);
    await tester.tap(install.hitTestable());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Update installed'), findsOneWidget);
    expect(find.text('Open releases'), findsNothing);
    expect(tester.takeException(), isNull);
    final close = find.widgetWithText(TextButton, 'Close');
    expect(close.hitTestable(), findsOneWidget);
    await tester.tap(close);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('settings can install the latest CLI update', (tester) async {
    await _useDesktopSurface(tester);
    var installs = 0;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          cliUpdater: () async {
            installs++;
            return const QuotabotCliInstallResult(
              ok: true,
              installed: true,
              message: 'Installed CLI 0.12.0.',
            );
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.updates);
    final install = find.byKey(const ValueKey('settings-install-update'));
    await tester.ensureVisible(install);
    await tester.tap(install);
    await tester.pump();
    await tester.pump();
    expect(installs, 1);
    expect(find.text('Update installed'), findsOneWidget);
    expect(find.textContaining('Installed CLI 0.12.0.'), findsOneWidget);
    expect(
      find.textContaining('A hand-extracted versioned copy'),
      findsOneWidget,
    );
    expect(find.textContaining('differs from CLI'), findsNothing);
    expect(find.text('Open releases'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('settings names a different hand-extracted desktop version', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    const release = QuotabotRelease(
      tag: 'v0.12.0',
      version: '0.12.0',
      url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.12.0',
      prerelease: false,
    );
    const bundlePath = r'C:\portable\quotabot-desktop\v0.11.13';
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          cliVersionReader: () async => '0.12.0',
          updateChecker: () async => const QuotabotUpdateStatus(
            currentVersion: quotabotAppVersion,
            latest: release,
            stable: release,
          ),
          portableDesktopSkewFinder: (version) {
            expect(version.toString(), '0.12.0');
            return _skewAt(version);
          },
          cliUpdater: () => installQuotabotCliUpdate(
            executable: 'quotabot',
            runner: (exe, args) async => ProcessResult(
              1,
              0,
              '{"schema":"quotabot.update.v1","installed":true,"target_version":"0.12.0"}',
              '',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.updates);
    final check = find.byKey(const ValueKey('settings-check-updates'));
    await tester.ensureVisible(check);
    await tester.tap(check);
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('differs from CLI 0.12.0'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await tester.pumpAndSettle();
    final install = find.byKey(const ValueKey('settings-install-update'));
    await tester.ensureVisible(install);
    await tester.tap(install);
    await tester.pump();
    await tester.pump();
    expect(
      find.textContaining('Hand-extracted desktop 0.11.13'),
      findsOneWidget,
    );
    expect(find.textContaining(bundlePath), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(AlertDialog).last,
        matching: find.textContaining('quotabot-windows-x64-desktop.zip'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('was left in place'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('stable settings channel keeps previews optional', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    const latest = QuotabotRelease(
      tag: 'v0.10.0-rc.7',
      version: '0.10.0-rc.7',
      url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.10.0-rc.7',
      prerelease: true,
    );
    const stable = QuotabotRelease(
      tag: 'v0.9.9',
      version: '0.9.9',
      url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.9.9',
      prerelease: false,
    );
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          updateChecker: () async => const QuotabotUpdateStatus(
            currentVersion: '0.9.9',
            stable: stable,
            latest: latest,
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.updates);
    final checkUpdates = find.byKey(const ValueKey('settings-check-updates'));
    await tester.ensureVisible(checkUpdates);
    await tester.tap(checkUpdates);
    await tester.pump();
    await tester.pump();

    expect(find.text('quotabot is current'), findsOneWidget);
    expect(
      find.text(
        'This build matches the latest stable release. A newer preview is '
        'also available.',
      ),
      findsOneWidget,
    );
    expect(find.text('Open preview release'), findsNothing);
    expect(find.text('Open stable release'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, 'Install latest update'),
      ),
      findsNothing,
    );
    expect(find.textContaining('No install is needed.'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('newer local build stays in place without opening a release', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    const latest = QuotabotRelease(
      tag: 'v0.10.0-rc.7',
      version: '0.10.0-rc.7',
      url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.10.0-rc.7',
      prerelease: true,
    );
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          updateChecker: () async => const QuotabotUpdateStatus(
            currentVersion: quotabotAppVersion,
            currentBuild: quotabotAppBuild,
            stable: QuotabotRelease(
              tag: 'v0.9.9',
              version: '0.9.9',
              url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.9.9',
              prerelease: false,
            ),
            latest: latest,
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.updates);
    final checkUpdates = find.byKey(const ValueKey('settings-check-updates'));
    await tester.ensureVisible(checkUpdates);
    await tester.tap(checkUpdates);
    await tester.pump();
    await tester.pump();

    expect(find.text('quotabot is current'), findsOneWidget);
    expect(
      find.text('This build is newer than its latest GitHub release channel.'),
      findsOneWidget,
    );
    expect(find.text('Open stable release'), findsNothing);
    expect(find.text('Open preview release'), findsNothing);
    expect(find.text('Open releases'), findsNothing);
    expect(
      find.textContaining(
        'Nothing newer is published for this machine, so this build stays '
        'in place.',
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, 'Install latest update'),
      ),
      findsNothing,
    );
    expect(find.text('Open preview update'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing settings suppresses a pending update result', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final pending = Completer<QuotabotUpdateStatus>();
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          updateChecker: () => pending.future,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    await selectSettingsCategory(tester, SettingsCategory.updates);
    final checkUpdates = find.byKey(const ValueKey('settings-check-updates'));
    await tester.ensureVisible(checkUpdates);
    await tester.tap(checkUpdates);
    await tester.pump();
    expect(find.text('Checking GitHub releases'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('settings-close')));
    await tester.pump();
    pending.complete(
      const QuotabotUpdateStatus(
        currentVersion: quotabotAppVersion,
        stable: QuotabotRelease(
          tag: 'v0.9.9',
          version: '0.9.9',
          url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.9.9',
          prerelease: false,
        ),
        latest: QuotabotRelease(
          tag: 'v0.10.0-rc.7',
          version: '0.10.0-rc.7',
          url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.10.0-rc.7',
          prerelease: true,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byType(Dialog), findsNothing);
    expect(find.text('Update available'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('settings stays usable at narrow width and 2x text', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 900);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(_wrap(const Dashboard.test(prefs: Prefs())));
    await tester.pump();
    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);

    await selectSettingsCategory(tester, SettingsCategory.updates);
    final install = find.byKey(const ValueKey('settings-install-update'));
    await tester.ensureVisible(install);
    await tester.pumpAndSettle();
    expect(install, findsOneWidget);
    expect(find.byKey(const ValueKey('settings-open-releases')), findsNothing);
    expect(find.text('Open all GitHub releases'), findsNothing);
    expect(find.textContaining(quotabotOsInstallLine()), findsOneWidget);
    expect(find.text('Install latest update'), findsOneWidget);
    await selectSettingsCategory(tester, SettingsCategory.route);
    final manage = find.text('Manage profiles');
    await tester.ensureVisible(manage);
    final manageLabel = tester.widget<Text>(manage);
    expect(manageLabel.maxLines, isNull);
    expect(manageLabel.overflow, isNull);
    expect(manageLabel.softWrap, isNot(isFalse));
    await tester.tap(find.byMaterialTooltip('Close settings'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('hidden account mode uses one private provider control', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            enableNotifications: false,
            showAccounts: false,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => _multiAccountClaude(now),
          testProfiles: [QuotaProfile.defaultProfile()],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byType(ProviderTile), findsNWidgets(2));
    expect(find.text('personal@example.com'), findsNothing);
    expect(find.text('work@example.com'), findsNothing);

    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(_providerMenuValues(tester), ['show:claude']);
    expect(find.text('personal@example.com'), findsNothing);
    expect(find.text('work@example.com'), findsNothing);

    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await tester.pumpAndSettle();
    await _selectMenuValue(tester, 'show:claude');
    expect(find.byType(ProviderTile), findsNothing);
    await _selectMenuValue(tester, 'show:claude');
    expect(find.byType(ProviderTile), findsNWidgets(2));
  });

  testWidgets('visible account mode keeps per-account headers and controls', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            enableNotifications: false,
            showAccounts: true,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => _multiAccountClaude(now),
          testProfiles: [QuotaProfile.defaultProfile()],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('personal@example.com'), findsOneWidget);
    expect(find.text('work@example.com'), findsWidgets);

    await tester.tap(find.byMaterialTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(_providerMenuValues(tester), [
      'show:claude|personal@example.com',
      'show:claude|work@example.com',
    ]);

    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await tester.pumpAndSettle();
    await _selectMenuValue(tester, 'show:claude|work@example.com');
    expect(find.byType(ProviderTile), findsOneWidget);
  });

  testWidgets('exact hidden account can be restored after its sibling leaves', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var snapshot = _multiAccountClaude(now);
    Prefs? saved;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            enableNotifications: false,
            showAccounts: true,
            setupDone: true,
          ),
          demoMode: false,
          collector: () async => snapshot,
          prefsSaver: (prefs) async => saved = prefs,
          testProfiles: [QuotaProfile.defaultProfile()],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    await _selectMenuValue(tester, 'show:claude|work@example.com');
    expect(find.byType(ProviderTile), findsOneWidget);
    expect(saved?.hidden, {'claude|work@example.com'});

    snapshot = [_multiAccountClaude(now).last];
    await tester.tap(find.byMaterialTooltip('Refresh now'));
    await tester.pumpAndSettle();
    expect(find.byType(ProviderTile), findsNothing);

    await _selectMenuValue(tester, 'show:claude');
    expect(find.byType(ProviderTile), findsOneWidget);
    expect(saved?.hidden, isEmpty);
  });

  testWidgets('initial refresh failure leaves an actionable dashboard', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final failure = Completer<List<ProviderQuota>>();
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () => failure.future,
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(QuotaLoadingIndicator), findsOneWidget);

    failure.completeError(TimeoutException('private-token-value'));
    await tester.pump();
    await tester.pump();

    expect(find.text('Quota'), findsOneWidget);
    expect(find.textContaining('timed out'), findsOneWidget);
    expect(find.textContaining('retrying automatically'), findsOneWidget);
    expect(find.textContaining('checked '), findsOneWidget);
    expect(find.textContaining('as of '), findsNothing);
    expect(find.textContaining('private-token-value'), findsNothing);
    expect(find.byType(ProviderTile), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.liveRegion == true,
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('failed refresh makes retained quota last known and unroutable', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 86400),
      ],
    );
    var collections = 0;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () async {
            collections++;
            if (collections == 1) return [quota];
            throw StateError('private-token-value');
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('next  Claude'), findsOneWidget);
    expect(find.textContaining('80% included'), findsOneWidget);
    expect(find.textContaining('80% free'), findsWidgets);

    await tester.tap(find.byMaterialTooltip('Refresh now'));
    await tester.pump();
    await tester.pump();

    expect(find.text('Refresh failed; showing previous data'), findsOneWidget);
    expect(find.text('80% free, last known'), findsOneWidget);
    expect(find.textContaining(RegExp(r'80% free(?!,)')), findsNothing);
    expect(find.textContaining('Next: Claude'), findsNothing);
    expect(
      find.text('Quota data is stale - use your usual model'),
      findsOneWidget,
    );
    expect(
      find.byMaterialTooltip('Explain why no route is safe'),
      findsOneWidget,
    );
    expect(
      find.text('quota above is last known - refresh failed'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('Trusted quota headroom unavailable'),
      findsOneWidget,
    );
    expect(find.textContaining('private-token-value'), findsNothing);
    // Full provenance stays one tap away in the expanded card.
    await tester.tap(find.byType(ProviderTile));
    await tester.pump();
    await tester.pump();
    expect(
      find.textContaining('cached | scope: whole account'),
      findsOneWidget,
    );

    await tester.tap(find.byMaterialTooltip('Explain why no route is safe'));
    await tester.pumpAndSettle();
    expect(find.text('Why no route is safe'), findsOneWidget);
    expect(
      find.textContaining('Only cached quota evidence is present'),
      findsOneWidget,
    );
    expect(find.textContaining('Fallback:'), findsOneWidget);
    expect(find.text('Decision id'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('first run offers provider review and persists completion', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Prefs? saved;
    final quota = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 86400),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: false),
          demoMode: false,
          collector: () async => [quota],
          prefsSaver: (prefs) async => saved = prefs,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('What we found'), findsOneWidget);
    expect(find.text('live'), findsOneWidget);
    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.pump();

    expect(find.text('What do you use?'), findsOneWidget);
    expect(saved, isNull);

    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.pump();

    expect(find.text('What we found'), findsNothing);
    expect(saved?.setupDone, isTrue);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'reset reminders reconcile stale requests and disabling cancels them',
    (tester) async {
      await _useDesktopSurface(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final scheduledReset = now + 3600;
      final immediateReset = now + 600;
      final notifications = _FakeDesktopNotificationClient(
        pending: {2147483000},
        pendingNotifications: const [
          DesktopPendingNotification(
            id: 2147482999,
            title: 'Calendar reminder',
            body: 'Unrelated request',
            payload: 'another.feature.v1',
          ),
        ],
      );
      Prefs? saved;
      ProviderQuota quota(String provider, int resetsAt) => ProviderQuota(
        provider: provider,
        displayName: provider == 'claude' ? 'Claude' : 'Codex',
        account: 'default',
        asOf: now,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 90, resetsAt: resetsAt),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(enableNotifications: true, setupDone: true),
            demoMode: false,
            collector: () async => [
              quota('claude', scheduledReset),
              quota('codex', immediateReset),
            ],
            notificationClient: notifications,
            prefsSaver: (prefs) async => saved = prefs,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(notifications.cancelled, contains(2147483000));
      expect(notifications.pendingIds, isNot(contains(2147483000)));
      expect(notifications.pendingIds, contains(2147482999));
      expect(notifications.cancelled, isNot(contains(2147482999)));
      expect(notifications.scheduled, hasLength(1));
      expect(notifications.scheduled.single.title, 'Quota reset soon');
      expect(
        notifications.scheduled.single.scheduledDate,
        DateTime.fromMillisecondsSinceEpoch(scheduledReset * 1000)
            .subtract(quotaResetReminderLeadTime),
      );
      expect(
        notifications.shown.where((item) => item.title == 'Quota reset soon'),
        hasLength(1),
      );
      expect(saved?.handledResetReminders, hasLength(2));

      await _selectMenuValue(tester, 'refresh');
      await tester.pump();
      await tester.pump();
      expect(notifications.scheduled, hasLength(1));
      expect(
        notifications.shown.where((item) => item.title == 'Quota reset soon'),
        hasLength(1),
      );

      notifications.addPending(
        const DesktopPendingNotification(
          id: 2147483001,
          payload: quotaResetReminderPayload,
        ),
      );
      final scheduledCount = notifications.scheduled.length;
      await _selectMenuValue(tester, 'notifications');
      await tester.pump();
      await tester.pump();

      expect(saved?.enableNotifications, isFalse);
      expect(notifications.pendingIds, {2147482999});
      expect(notifications.cancelled, contains(2147483001));
      expect(notifications.cancelled, isNot(contains(2147482999)));
      expect(notifications.scheduled, hasLength(scheduledCount));

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'reset reminder privacy changes replace owned pending text immediately',
    (tester) async {
      await _useDesktopSurface(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final resetsAt = now + 3600;
      final notifications = _FakeDesktopNotificationClient(
        pendingNotifications: const [
          DesktopPendingNotification(
            id: 2147482998,
            title: 'Calendar reminder',
            body: 'Private foreign request',
            payload: 'another.feature.v1',
          ),
        ],
      );
      ProviderQuota quota(String account) => ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: account,
        asOf: now,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 90, resetsAt: resetsAt),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(
              enableNotifications: true,
              setupDone: true,
              showAccounts: true,
            ),
            demoMode: false,
            collector: () async => [
              quota('personal@example.com'),
              quota('work@example.com'),
            ],
            notificationClient: notifications,
            prefsSaver: (_) async {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(notifications.scheduled, hasLength(2));
      expect(
        notifications.scheduled.every(
          (request) => request.body.contains('@example.com'),
        ),
        isTrue,
      );
      final ownedIds = notifications.scheduled
          .map((request) => request.id)
          .toSet();

      await _selectMenuValue(tester, 'show_accounts');
      await tester.pump();
      await tester.pump();

      expect(notifications.scheduled, hasLength(4));
      expect(
        notifications.scheduled
            .skip(2)
            .every((request) => !request.body.contains('@example.com')),
        isTrue,
      );
      expect(notifications.cancelled.toSet(), containsAll(ownedIds));
      for (final id in ownedIds) {
        expect(
          notifications.pendingWithId(id)?.body,
          isNot(contains('@example.com')),
        );
      }
      expect(notifications.pendingIds, contains(2147482998));
      expect(notifications.cancelled, isNot(contains(2147482998)));

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'handled reset ledger survives eligibility gaps and process restart',
    (tester) async {
      await _useDesktopSurface(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final resetsAt = now + 600;
      var eligible = true;
      Prefs? saved;
      ProviderQuota quota() => ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'default',
        asOf: now,
        windows: [
          QuotaWindow(
            label: 'weekly',
            usedPercent: eligible ? 90 : 70,
            resetsAt: resetsAt,
          ),
        ],
      );
      final notifications = _FakeDesktopNotificationClient();

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(enableNotifications: true, setupDone: true),
            demoMode: false,
            collector: () async => [quota()],
            notificationClient: notifications,
            prefsSaver: (prefs) async => saved = prefs,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(
        notifications.shown.where(
          (request) => request.title == 'Quota reset soon',
        ),
        hasLength(1),
      );
      expect(saved?.handledResetReminders, hasLength(1));

      eligible = false;
      await _selectMenuValue(tester, 'refresh');
      eligible = true;
      await _selectMenuValue(tester, 'refresh');
      expect(
        notifications.shown.where(
          (request) => request.title == 'Quota reset soon',
        ),
        hasLength(1),
      );

      final restartedNotifications = _FakeDesktopNotificationClient();
      final restartedPrefs = Prefs.fromJson(saved!.toJson());
      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: restartedPrefs,
            demoMode: false,
            collector: () async => [quota()],
            notificationClient: restartedNotifications,
            prefsSaver: (_) async {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(
        restartedNotifications.shown.where(
          (request) => request.title == 'Quota reset soon',
        ),
        isEmpty,
      );

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'disabling waits behind an in-flight reset schedule and cancels it',
    (tester) async {
      await _useDesktopSurface(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final scheduleStarted = Completer<void>();
      final releaseSchedule = Completer<void>();
      final notifications = _FakeDesktopNotificationClient(
        scheduleStarted: scheduleStarted,
        scheduleGate: releaseSchedule.future,
        pendingNotifications: const [
          DesktopPendingNotification(
            id: 2147482997,
            payload: 'another.feature.v1',
          ),
        ],
      );
      final quota = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'default',
        asOf: now,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 90, resetsAt: now + 3600),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(enableNotifications: true, setupDone: true),
            demoMode: false,
            collector: () async => [quota],
            notificationClient: notifications,
            prefsSaver: (_) async {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(scheduleStarted.isCompleted, isTrue);

      await tester.tap(find.byMaterialTooltip('Settings'));
      await tester.pumpAndSettle();
      await selectSettingsCategory(tester, SettingsCategory.alerts);
      await tester.tap(find.byKey(const ValueKey('settings-notifications')));
      await tester.pump();
      releaseSchedule.complete();
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(notifications.scheduled, hasLength(1));
      expect(notifications.pendingIds, {2147482997});
      expect(
        notifications.cancelled,
        contains(notifications.scheduled.single.id),
      );
      expect(notifications.cancelled, isNot(contains(2147482997)));

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('first run Skip for now stays dismissed after restart', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Prefs? saved;
    final session = FirstRunSession();
    Widget dashboard(FirstRunSession firstRunSession, Prefs prefs) => _wrap(
      Dashboard.test(
        prefs: prefs,
        demoMode: false,
        collector: () async => [_routeQuota('claude', 'Claude', now)],
        prefsSaver: (next) async => saved = next,
        firstRunSession: firstRunSession,
      ),
    );

    await tester.pumpWidget(
      dashboard(
        session,
        const Prefs(enableNotifications: false, setupDone: false),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('Skip for now'));
    await tester.pump();
    await tester.pump();

    expect(find.text('What we found'), findsNothing);
    expect(saved?.setupDone, isFalse);
    expect(saved?.setupDismissed, isTrue);
    expect(saved?.hidden, isEmpty);

    await _selectMenuValue(tester, 'refresh');
    await tester.pump();
    await tester.pump();
    expect(find.text('What we found'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(dashboard(session, saved!));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('What we found'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(dashboard(FirstRunSession(), saved!));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('What we found'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('closing the window dismisses first-run setup', (tester) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Prefs? saved;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: false),
          demoMode: false,
          collector: () async => [_routeQuota('claude', 'Claude', now)],
          prefsSaver: (prefs) async => saved = prefs,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('What we found'), findsOneWidget);

    Dashboard.dismissFirstRunPromptForCloseIn(
      tester.state(find.byType(Dashboard)),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('What we found'), findsNothing);
    expect(saved?.setupDone, isFalse);
    expect(saved?.setupDismissed, isTrue);
    expect(saved?.hidden, isEmpty);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('saved use does not reopen the first-run prompt', (tester) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Prefs? saved;
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(
            enableNotifications: false,
            setupDone: false,
            windowX: 40,
            windowY: 80,
          ),
          demoMode: false,
          collector: () async => [_routeQuota('claude', 'Claude', now)],
          prefsSaver: (prefs) async => saved = prefs,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('What we found'), findsNothing);
    expect(saved?.setupDone, isFalse);
    expect(saved?.setupDismissed, isTrue);
    expect(saved?.windowX, 40);
    expect(saved?.windowY, 80);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('completed degraded refresh never looks current', (tester) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final stale = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now - 3600,
      stale: true,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 60, resetsAt: now + 86400),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () async => [stale],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.text(
        'No current quota data; showing cached or unavailable providers',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('checked '), findsOneWidget);
    expect(find.textContaining('as of '), findsNothing);
    expect(find.text('40% free, last known'), findsOneWidget);
    expect(find.textContaining(RegExp(r'40% free(?!,)')), findsNothing);
    expect(
      find.bySemanticsLabel('Trusted quota headroom unavailable'),
      findsOneWidget,
    );
    // The tight default proves staleness above without the full provenance
    // line, which is one tap away in the expanded card and still never reads as
    // current.
    expect(find.textContaining('cached | scope: whole account'), findsNothing);
    await tester.tap(find.byType(ProviderTile));
    await tester.pump();
    await tester.pump();
    expect(
      find.textContaining('cached | scope: whole account'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('manual refresh announces and disables its in-flight state', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final quota = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 86400),
      ],
    );
    final pending = Completer<List<ProviderQuota>>();
    var collections = 0;

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(enableNotifications: false, setupDone: true),
          demoMode: false,
          collector: () {
            collections++;
            return collections == 1 ? Future.value([quota]) : pending.future;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byMaterialTooltip('Refresh now'), findsOneWidget);
    await tester.tap(find.byMaterialTooltip('Refresh now'));
    await tester.pump();

    expect(find.byMaterialTooltip('Refreshing quotas'), findsOneWidget);
    final disabled = tester.widget<InkWell>(
      find.descendant(
        of: find.byMaterialTooltip('Refreshing quotas'),
        matching: find.byType(InkWell),
      ),
    );
    expect(disabled.onTap, isNull);

    pending.complete([quota]);
    await tester.pump();
    await tester.pump();
    expect(find.byMaterialTooltip('Refresh now'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('injected refresh renders without reading host account state', (
    tester,
  ) async {
    await _useDesktopSurface(tester);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final collected = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'test@example.com',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 25, resetsAt: now + 86400),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          prefs: const Prefs(),
          demoMode: false,
          collector: () async => [collected],
          testProfiles: [QuotaProfile.defaultProfile()],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byType(ProviderTile), findsOneWidget);
    expect(find.text('Claude'), findsWidgets);
    expect(find.textContaining('75% free'), findsWidgets);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('loading indicator honors reduced motion and repaints safely', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        const QuotaLoadingIndicator(
          color: Colors.green,
          trackColor: Colors.grey,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.descendant(
        of: find.byType(QuotaLoadingIndicator),
        matching: find.byType(AnimatedBuilder),
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(
      _wrap(
        const QuotaLoadingIndicator(
          size: 42,
          color: Colors.orange,
          trackColor: Colors.black,
        ),
        disableAnimations: true,
      ),
    );
    await tester.pump();
    expect(
      find.descendant(
        of: find.byType(QuotaLoadingIndicator),
        matching: find.byType(AnimatedBuilder),
      ),
      findsNothing,
    );
    expect(find.byType(CustomPaint), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('window bars cover ready, reset, and unbounded states', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final view in [
      WinView('weekly', 0, true, now - 1),
      WinView('5h', 47, false, now + 3660),
      const WinView('baseline', 82, false, null),
    ]) {
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 500,
            child: WindowBar(view: view, muted: Colors.grey, fg: Colors.white),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(QuotaMeter), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    expect(find.text('82% free'), findsOneWidget);
  });

  testWidgets('a healthy window names the reset event, not just its time', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 500,
          // Far enough out to render an absolute day and time rather than a
          // countdown, which is the ambiguous case: a bare "Fri 1:59 AM" beside
          // a headroom percentage does not say whether quota arrives or expires.
          child: WindowBar(
            view: WinView('weekly', 23, false, now + 3 * 86400),
            muted: Colors.grey,
            fg: Colors.white,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('23% free'), findsOneWidget);
    expect(
      find.textContaining('resets'),
      findsOneWidget,
      reason:
          'the spent card already says "available"; a healthy card must '
          'name its event too, and top already says "resets"',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a withdrawn meter keeps the number and drops the track', (
    tester,
  ) async {
    const view = WinView('credit', 100, false, null);
    await tester.pumpWidget(
      _wrap(
        SizedBox(
          width: 500,
          child: WindowBar(
            view: view,
            muted: Colors.grey,
            fg: Colors.white,
            evidenceLabel: 'last known',
            showMeter: false,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byType(QuotaMeter),
      findsNothing,
      reason:
          'an empty or full track still reads as a level, which unbounded '
          'stale evidence cannot assert',
    );
    expect(
      find.text('100% free, last known'),
      findsOneWidget,
      reason: 'the last observed value stays; only the meter is withdrawn',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a rate-limited full bar is not painted as current availability',
    (tester) async {
      const view = WinView('weekly', 100, false, null);
      final chrome = AppChromeTheme.forSpec(Brightness.dark, appThemeDark);
      await tester.pumpWidget(
        _wrap(
          SizedBox(
            width: 500,
            child: WindowBar(
              view: view,
              muted: chrome.muted,
              fg: chrome.foreground,
              evidenceLabel: 'last known',
              rateLimited: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('100% free, last known'), findsOneWidget);
      expect(
        tester.widget<QuotaMeter>(find.byType(QuotaMeter)).color,
        chrome.warning,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('insights panel renders reliability, trend, pace, and heatmap', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _useDesktopSurface(tester);
    final history = [_historyPoint(20), _historyPoint(45), _historyPoint(70)];
    final heatmap = List<List<double?>>.generate(
      7,
      (day) => List<double?>.generate(
        24,
        (hour) => hour < 2 ? (day * 10 + hour).toDouble() : null,
      ),
    );
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    for (final testCase in [
      (0.99, -2.0, 'almost never runs out'),
      (0.95, 2.0, 'rarely runs out'),
      (0.80, -2.0, 'sometimes gets tight'),
      (0.50, 2.0, 'often maxed out'),
    ]) {
      await tester.pumpWidget(
        _wrap(
          InsightsPanel(
            insights: Insights(
              samples: 50,
              spanDays: 10,
              mean: 55,
              p10: 20,
              p90: 90,
              reliability: testCase.$1,
              trendPerDay: testCase.$2,
              trendConfidence: 0.9,
              burnPerHour: 20,
            ),
            history: history,
            heatmap: heatmap,
            bindingRemaining: 10,
            bindingResetsAt: now + 7200,
            muted: Colors.grey,
            fg: Colors.white,
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining(testCase.$3), findsOneWidget);
      expect(find.textContaining('usually 20-90% free'), findsOneWidget);
      expect(find.textContaining('before reset'), findsOneWidget);
      expect(find.textContaining('free by hour'), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          'Quota headroom history, oldest to newest. 3 samples. Latest 30 '
          'percent free; range 30 to 80 percent.',
        ),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel(
          'Quota headroom heatmap by weekday and hour. 14 sampled slots, '
          'ranging from 0 to 61 percent free. Best sampled slot Sunday at 1 '
          'AM, 61 percent free.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    }
    semantics.dispose();
  });

  testWidgets(
    'card context menu shows account, plan, refresh, copy, and Codex connect',
    (tester) async {
      await _useDesktopSurface(tester);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var collections = 0;
      final connectedProviders = <String>[];
      final codex = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'builder@example.com',
        plan: 'pro',
        asOf: now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 25, resetsAt: now + 3600),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            prefs: const Prefs(enableNotifications: false, setupDone: true),
            demoMode: false,
            collector: () async {
              collections++;
              return [codex];
            },
            providerConnector: (provider) async {
              connectedProviders.add(provider);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(collections, 1);

      await tester.longPress(find.byType(ProviderTile).first);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AppCommandMenu),
          matching: find.text('Codex'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AppCommandMenu),
          matching: find.text('pro'),
        ),
        findsOneWidget,
      );
      expect(find.text('Account: builder@example.com'), findsOneWidget);
      expect(find.text('Refresh now'), findsOneWidget);
      expect(find.text('Copy account'), findsOneWidget);
      expect(find.text('Add Codex account'), findsOneWidget);
      expect(find.text('Set up Codex'), findsOneWidget);
      expect(find.text('Hide Codex'), findsOneWidget);

      await tester.tap(find.text('Refresh and alert settings'));
      await tester.pumpAndSettle();
      expect(find.text('Refresh cadence'), findsOneWidget);
      expect(find.text('Alert delivery'), findsOneWidget);
      await tester.tap(find.byMaterialTooltip('Close settings'));
      await tester.pumpAndSettle();
      await tester.longPress(find.byType(ProviderTile).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add Codex account'));
      await tester.pumpAndSettle();
      expect(connectedProviders, ['codex']);
      expect(collections, 2);

      // Setup dialog also displays structured account/plan details.
      await tester.longPress(find.byType(ProviderTile).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Set up Codex'));
      await tester.pumpAndSettle();
      expect(find.text('Account: builder@example.com'), findsOneWidget);
      expect(find.text('Plan: pro'), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Add account'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Close'));
      await tester.pumpAndSettle();

      // Providers dialog exposes account subtitle and one-click add chips.
      await tester.tap(find.byMaterialTooltip('Setup and help'));
      await tester.pumpAndSettle();
      expect(find.text('builder@example.com - pro'), findsOneWidget);
      expect(find.text('Connect or add account'), findsOneWidget);
      expect(find.widgetWithText(ActionChip, 'Add Codex'), findsOneWidget);
      expect(find.widgetWithText(ActionChip, 'Add Grok'), findsOneWidget);
      expect(
        find.widgetWithText(ActionChip, 'Add Antigravity'),
        findsOneWidget,
      );

      await tester.tap(find.widgetWithText(ActionChip, 'Add Codex'));
      await tester.pumpAndSettle();
      expect(connectedProviders, ['codex', 'codex']);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'settings theme dropdown handles legacy alias and missing custom slug',
    (tester) async {
      await _useDesktopSurface(tester);
      final priorTheme = appThemeSpec.value;
      addTearDown(() => appThemeSpec.value = priorTheme);
      for (final (slug, expectedKey) in [
        ('green-screen', 'settings-theme:hacker'),
        ('missing-custom', 'settings-theme:missing-custom'),
      ]) {
        appThemeSpec.value = slug;
        await tester.pumpWidget(
          _wrap(
            Dashboard.test(
              prefs: const Prefs(enableNotifications: false, setupDone: true),
              testProfiles: [
                QuotaProfile(name: defaultProfileName, theme: slug),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byMaterialTooltip('Settings'));
        await tester.pumpAndSettle();
        await selectSettingsCategory(tester, SettingsCategory.window);
        expect(find.byKey(ValueKey(expectedKey)), findsOneWidget);
        expect(tester.takeException(), isNull);
        tester.state<NavigatorState>(find.byType(Navigator).first).pop();
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      }
    },
  );
}
