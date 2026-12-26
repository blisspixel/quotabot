import 'dart:async';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot/chrome_controls.dart';
import 'package:quotabot/prefs.dart';
import 'package:quotabot/profile_ui.dart';
import 'package:quotabot/provider_display.dart';
import 'package:quotabot/quota_loading_indicator.dart';
import 'package:quotabot/theme_spec.dart';
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/drift.dart';

import 'support/tooltip_finder.dart';

ProviderQuota _provider(
  String id,
  String account, {
  ProviderQuotaKind kind = ProviderQuotaKind.subscription,
}) => ProviderQuota(
  provider: id,
  displayName: id,
  account: account,
  kind: kind,
  asOf: 1782046566,
);

ProviderQuota _quota(
  String id,
  String name,
  String account, {
  double used = 20,
}) => ProviderQuota(
  provider: id,
  displayName: name,
  account: account,
  asOf: 1782046566,
  windows: [QuotaWindow(label: '5h', usedPercent: used)],
);

void main() {
  testWidgets('startup loader uses the quota gauge instead of stock spinner', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: QuotaLoadingIndicator(
          color: Color(0xFF3FB950),
          trackColor: Color(0xFF12391F),
        ),
      ),
    );

    expect(find.byType(QuotaLoadingIndicator), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.bySemanticsLabel('Loading quota data'), findsOneWidget);
  });

  testWidgets(
    'desktop chrome icon button exposes tooltip and semantics label',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: AppChromeIconButton(
                icon: Icons.open_in_full_rounded,
                color: Colors.black,
                onTap: () {},
                tooltip: 'Expand',
              ),
            ),
          ),
        ),
      );

      expect(find.byMaterialTooltip('Expand'), findsOneWidget);
      expect(find.bySemanticsLabel('Expand'), findsOneWidget);
      final enabledSize = tester.getSize(find.byMaterialTooltip('Expand'));
      expect(enabledSize.width, greaterThanOrEqualTo(28));
      expect(enabledSize.height, greaterThanOrEqualTo(28));
      var node = tester.getSemantics(find.bySemanticsLabel('Expand'));
      expect(
        node.getSemanticsData().flagsCollection.isEnabled,
        Tristate.isTrue,
      );
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: AppChromeIconButton(
                icon: Icons.sync,
                color: Colors.black,
                onTap: null,
                tooltip: 'Refreshing quotas',
              ),
            ),
          ),
        ),
      );
      final disabledSize = tester.getSize(
        find.byMaterialTooltip('Refreshing quotas'),
      );
      expect(disabledSize.width, greaterThanOrEqualTo(28));
      expect(disabledSize.height, greaterThanOrEqualTo(28));
      node = tester.getSemantics(find.bySemanticsLabel('Refreshing quotas'));
      expect(
        node.getSemanticsData().flagsCollection.isEnabled,
        Tristate.isFalse,
      );
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
      semantics.dispose();
    },
  );

  test('QuotaWindow derives percent from used/limit', () {
    final w = QuotaWindow(label: '5h', used: 25, limit: 100);
    expect(w.percent, 25);
    expect(w.exhausted, isFalse);
  });

  test('QuotaWindow flags an exhausted window', () {
    final w = QuotaWindow(label: 'weekly', usedPercent: 100);
    expect(w.exhausted, isTrue);
  });

  test('ProviderQuota round-trips through JSON', () {
    final q = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'pro',
      plan: 'pro',
      asOf: 1782046566,
      windows: [QuotaWindow(label: '5h', usedPercent: 7, resetsAt: 1782050000)],
    );
    final back = ProviderQuota.fromJson(q.toJson());
    expect(back.provider, 'codex');
    expect(back.windows.single.usedPercent, 7);
    expect(back.windows.single.resetsAt, 1782050000);
  });

  test('provider setup copy matches live and status-only sources', () {
    final codex = providerSetupText('codex');
    expect(codex, contains('ChatGPT usage endpoint'));
    expect(codex, contains('account-wide'));
    expect(codex, contains('shows no current quota'));
    expect(codex, contains('quotabot login codex'));
    expect(codex, isNot(contains('session snapshots')));

    final claude = providerSetupText('claude');
    expect(claude, contains('account-wide usage endpoint'));
    expect(claude, contains('re-run claude'));
    expect(claude, contains('quotabot login claude'));

    final nvidia = providerSetupText('nvidia');
    expect(nvidia, contains('NVIDIA_API_KEY'));
    expect(nvidia, contains('nvapi'));
    expect(nvidia, contains('/v1/models'));
    expect(nvidia, contains('catalog reachability'));
    expect(
      nvidia,
      contains('account access and numeric quota remain unverified'),
    );

    final higgsfield = providerSetupText('higgsfield');
    expect(higgsfield, contains('higgsfield account status --json'));
    expect(higgsfield, contains('higgsfield auth login'));
    expect(higgsfield, contains('excluded from coding routes'));
  });

  test(
    'visible provider rows keep status-only and actionable setup states',
    () {
      final statusOnly = ProviderQuota(
        provider: 'nvidia',
        displayName: 'NVIDIA NIM',
        account: 'default',
        asOf: 1782046566,
        ok: true,
        status: 'free trial available; balance unknown',
        windows: const [],
      );
      final missingKey = ProviderQuota(
        provider: 'nvidia',
        displayName: 'NVIDIA NIM',
        account: 'default',
        asOf: 1782046566,
        ok: false,
        error: 'NVIDIA NIM not configured; set NVIDIA_API_KEY or nvapi',
        windows: const [],
      );
      final invalidKey = ProviderQuota(
        provider: 'nvidia',
        displayName: 'NVIDIA NIM',
        account: 'default',
        asOf: 1782046566,
        ok: false,
        error: 'NVIDIA key present but /models failed (invalid or network)',
        windows: const [],
      );
      final passiveMissing = ProviderQuota(
        provider: 'cursor',
        displayName: 'Cursor',
        account: 'default',
        asOf: 1782046566,
        ok: false,
        error: 'not installed',
        windows: const [],
      );

      final hiddenPassive = visibleProviderRows([
        statusOnly,
        missingKey,
        invalidKey,
        passiveMissing,
      ], const {});
      expect(hiddenPassive, contains(statusOnly));
      expect(hiddenPassive, contains(invalidKey));
      expect(hiddenPassive, isNot(contains(missingKey)));
      expect(hiddenPassive, isNot(contains(passiveMissing)));
      expect(providerSetupRows([missingKey, passiveMissing]), [
        missingKey,
        passiveMissing,
      ]);
      expect(providerSetupRows([missingKey, invalidKey]), [missingKey]);

      final detectedPassive = visibleProviderRows(
        [statusOnly, missingKey, invalidKey, passiveMissing],
        {'cursor', 'nvidia'},
      );
      expect(detectedPassive, contains(missingKey));
      expect(detectedPassive, contains(passiveMissing));
    },
  );

  test('refresh failure messages are sanitized', () {
    final timeout = refreshFailureMessage(
      TimeoutException('secret path C:\\Users\\name\\token.json'),
      hasPreviousData: true,
    );
    final failure = refreshFailureMessage(
      StateError('secret-token'),
      hasPreviousData: true,
    );
    final initial = refreshFailureMessage(
      TimeoutException('secret-token'),
      hasPreviousData: false,
    );

    expect(timeout, 'Refresh timed out; showing previous data');
    expect(failure, 'Refresh failed; showing previous data');
    expect(initial, 'Refresh timed out; retrying automatically');
    expect(timeout, isNot(contains('secret')));
    expect(failure, isNot(contains('secret')));
    expect(initial, isNot(contains('secret')));
  });

  test('completed refresh without current evidence is called out', () {
    expect(
      refreshNoCurrentDataMessage(hasRows: true),
      'No current quota data; showing cached or unavailable providers',
    );
    expect(
      refreshNoCurrentDataMessage(hasRows: false),
      'No current quota data; retrying automatically',
    );
  });

  test('reset notifications require current trusted quota evidence', () {
    const now = 1782046566;
    final fresh = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now,
      windows: [
        QuotaWindow(label: 'weekly', usedPercent: 90, resetsAt: now + 3600),
      ],
    );
    final invalidSource = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now,
      perMachine: true,
      sourceClass: ProviderSourceClass.passiveLocalEvidence,
      windows: fresh.windows,
    );
    final failed = ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: 'default',
      asOf: now,
      ok: false,
      error: 'read failed',
      windows: fresh.windows,
    );

    expect(canScheduleQuotaResetAlert(fresh, now), isTrue);
    expect(canScheduleQuotaResetAlert(fresh.asStale('cached'), now), isFalse);
    expect(
      canScheduleQuotaResetAlert(fresh.withSuspect('review'), now),
      isFalse,
    );
    expect(canScheduleQuotaResetAlert(invalidSource, now), isFalse);
    expect(canScheduleQuotaResetAlert(failed, now), isFalse);
    expect(
      canScheduleQuotaResetAlert(
        ProviderQuota.fromJson({
          ...fresh.toJson(),
          'as_of': now + kQuotaEvidenceClockSkewSeconds + 1,
        }),
        now,
      ),
      isFalse,
    );
  });

  test('native quota alerts honor multi-account name visibility', () {
    const now = 1782046566;
    final work = _quota('claude', 'Claude', 'work@example.com', used: 95);
    final personal = _quota(
      'claude',
      'Claude',
      'personal@example.com',
      used: 20,
    );
    final alert = QuotaAlert(
      provider: 'claude',
      displayName: 'Claude',
      account: 'work@example.com',
      sourceClass: ProviderSourceClass.authoritativeLive,
      window: 'weekly',
      severity: AlertSeverity.red,
      freePercent: 5,
      asOf: now,
      routeTo: 'claude',
      routeDisplayName: 'Claude',
      routeAccount: 'personal@example.com',
      routeSourceClass: ProviderSourceClass.authoritativeLive,
      routeFreePercent: 80,
    );

    expect(
      desktopQuotaAlertNotificationMessage(alert, [
        work,
        personal,
      ], showAccounts: false),
      'Claude weekly at 5% free - route next to Claude (80% free)',
    );
    expect(
      desktopQuotaAlertNotificationMessage(alert, [
        work,
        personal,
      ], showAccounts: true),
      'Claude (work@example.com) weekly at 5% free - route next to '
      'Claude (personal@example.com) (80% free)',
    );
  });

  test('native reset alerts use the same account visibility policy', () {
    final work = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'work@example.com',
      asOf: 1782046566,
      resetCreditsAvailable: 2,
    );
    final personal = ProviderQuota(
      provider: 'codex',
      displayName: 'Codex',
      account: 'personal@example.com',
      asOf: 1782046566,
    );
    const signal = ResetSignal(
      provider: 'codex',
      account: 'work@example.com',
      displayName: 'Codex',
      message: '2 resets available in Codex - redeem now',
    );
    final snapshot = [work, personal];

    expect(
      desktopNotificationProviderLabel(work, snapshot, showAccounts: false),
      'Codex',
    );
    expect(
      desktopResetAvailableNotificationMessage(
        signal,
        snapshot,
        showAccounts: false,
      ),
      '2 resets available in Codex - redeem now',
    );
    expect(
      desktopNotificationProviderLabel(work, snapshot, showAccounts: true),
      'Codex (work@example.com)',
    );
    expect(
      desktopResetAvailableNotificationMessage(
        signal,
        snapshot,
        showAccounts: true,
      ),
      '2 resets available in Codex (work@example.com) - redeem now',
    );
  });

  group('Prefs', () {
    test('round-trips through JSON including window position', () {
      const p = Prefs(
        hidden: {'grok', 'codex'},
        compact: true,
        cadence: Cadence.h1,
        alwaysOnTop: true,
        showInTaskbar: false,
        enableNotifications: false,
        sort: ProviderSort.mostUsed,
        activeProfile: 'work',
        webhookUrl: 'http://127.0.0.1:9000/quota',
        webhookAllowExternal: true,
        handledResetReminders: {17: 1787300000, 29: 1787400000},
        windowX: 100,
        windowY: 200,
      );
      final back = Prefs.fromJson(p.toJson());
      expect(back.hidden, {'grok', 'codex'});
      expect(back.compact, isTrue);
      expect(back.cadence, Cadence.h1);
      expect(back.alwaysOnTop, isTrue);
      expect(back.showInTaskbar, isFalse);
      expect(back.enableNotifications, isFalse);
      expect(back.sort, ProviderSort.mostUsed);
      expect(back.activeProfile, 'work');
      expect(back.showAccounts, isFalse);
      expect(back.webhookUrl, 'http://127.0.0.1:9000/quota');
      expect(back.webhookAllowExternal, isTrue);
      expect(back.handledResetReminders, {17: 1787300000, 29: 1787400000});
      expect(back.windowX, 100);
      expect(back.windowY, 200);
    });

    test('defaults are sane and tolerant of bad input', () {
      final p = Prefs.fromJson({'cadence': 'nonsense'});
      expect(p.hidden, isEmpty);
      expect(p.compact, isFalse);
      expect(p.cadence, Cadence.smart);
      expect(p.alwaysOnTop, isFalse);
      expect(p.showInTaskbar, isTrue);
      expect(p.enableNotifications, isTrue);
      expect(p.sort, ProviderSort.defaultOrder);
      expect(p.activeProfile, 'default');
      expect(p.showAccounts, isFalse);
      expect(p.webhookUrl, isNull);
      expect(p.webhookAllowExternal, isFalse);
      expect(p.handledResetReminders, isEmpty);
      expect(p.windowX, isNull);
    });

    test(
      'handled reset ledger rejects malformed records and stays bounded',
      () {
        final p = Prefs.fromJson({
          'handled_reset_reminders': [
            {'id': -1, 'resets_at': 1787300000},
            {'id': 1, 'resets_at': 0},
            {'id': '2', 'resets_at': 1787300000},
            for (var id = 0; id < maxHandledResetReminders + 20; id++)
              {'id': id, 'resets_at': 1787300000 + id},
          ],
        });

        expect(p.handledResetReminders, hasLength(maxHandledResetReminders));
        expect(p.handledResetReminders[-1], isNull);
        expect(p.handledResetReminders[0], 1787300000);

        final encoded =
            Prefs(
                  handledResetReminders: {
                    for (var id = 0; id < maxHandledResetReminders + 20; id++)
                      id: 1787300000 + id,
                  },
                ).toJson()['handled_reset_reminders']!
                as List;
        expect(encoded, hasLength(maxHandledResetReminders));
        expect(encoded.first, {
          'id': maxHandledResetReminders + 19,
          'resets_at': 1787300000 + maxHandledResetReminders + 19,
        });
      },
    );

    test('copyWith can clear the stored window position', () {
      const p = Prefs(windowX: 100, windowY: 200);
      final back = p.copyWith(clearWindowPosition: true);
      expect(back.windowX, isNull);
      expect(back.windowY, isNull);
    });
  });

  group('profile UI preferences', () {
    test('normalizes app theme preferences safely', () {
      expect(normalizeAppTheme(' Hacker '), appThemeHacker);
      expect(normalizeAppTheme('dark'), appThemeDark);
      expect(normalizeAppTheme(null), appThemeDark);
      expect(normalizeAppTheme('system'), appThemeSystem);
      expect(normalizeAppTheme('unknown'), 'unknown');
      expect(normalizeAppTheme('!!!'), appThemeDark);
      expect(storedAppTheme(appThemeSystem), appThemeSystem);
      expect(storedAppTheme(appThemeLight), appThemeLight);
      expect(storedAppTheme(appThemeHacker), appThemeHacker);
      expect(themeModeForAppTheme(appThemeSystem), ThemeMode.system);
      expect(themeModeForAppTheme(appThemeHacker), ThemeMode.dark);
      expect(
        AppChromeTheme.forSpec(Brightness.dark, appThemeHacker).accent,
        const Color(0xFF8FD19E),
      );
    });

    test('labels default and named profiles for compact UI', () {
      expect(profileLabel(QuotaProfile.defaultProfile()), 'Default');
      expect(
        profileLabel(const QuotaProfile(name: 'work-project')),
        'Work Project',
      );
    });

    test('maps profile sort strings to app sort values safely', () {
      expect(
        sortFromProfile(const QuotaProfile(name: 'work', sort: 'mostUsed')),
        ProviderSort.mostUsed,
      );
      expect(
        sortFromProfile(const QuotaProfile(name: 'work', sort: 'unknown')),
        ProviderSort.defaultOrder,
      );
    });

    test(
      'updates and strips UI preferences without changing routing filters',
      () {
        final profile = profileWithUiPrefs(
          const QuotaProfile(
            name: 'work',
            providers: {'codex'},
            accounts: {
              'codex': {'work@example.com'},
            },
            routingPolicy: ProfileRoutingPolicy.subscriptionsFirst,
            preferenceOrder: ['claude', 'codex'],
          ),
          hiddenProviders: {'grok'},
          sort: ProviderSort.alphabetical,
        );

        expect(profile.providers, {'codex'});
        expect(profile.accounts['codex'], {'work@example.com'});
        expect(profile.hiddenProviders, {'grok'});
        expect(profile.routingPolicy, ProfileRoutingPolicy.balanced);
        expect(profile.sort, ProviderSort.alphabetical.name);
        // A UI-pref update must not disturb the routing preference.
        expect(profile.preferenceOrder, ['claude', 'codex']);

        final routing = profileWithoutUiPrefs(profile);
        expect(routing.providers, {'codex'});
        expect(routing.accounts['codex'], {'work@example.com'});
        expect(routing.hiddenProviders, isEmpty);
        expect(routing.routingPolicy, ProfileRoutingPolicy.balanced);
        // Stripping UI prefs must keep the routing preference.
        expect(routing.preferenceOrder, ['claude', 'codex']);
      },
    );

    test(
      'builds provider options from live data and saved profile filters',
      () {
        final options = profileProviderOptions(
          [
            _provider('codex', 'default'),
            _provider(
              'claude',
              'credential:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            ),
            _provider('grok', 'work@example.com'),
          ],
          profiles: [
            const QuotaProfile(
              name: 'archived',
              providers: {'cursor'},
              accounts: {
                'cursor': {'old@example.com'},
              },
            ),
            const QuotaProfile(
              name: 'legacy-credentials',
              accounts: {
                'claude': {'max'},
                'codex': {'plus'},
              },
            ),
          ],
        );

        expect(options.map((o) => o.provider), [
          'claude',
          'codex',
          'cursor',
          'grok',
        ]);
        expect(options[0].accounts, [
          'credential:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ]);
        expect(options[1].accounts, isEmpty);
        expect(options[2].accounts, ['old@example.com']);
        expect(options[3].accounts, ['work@example.com']);
      },
    );

    test('builds exact profile filters from editor selection', () {
      final options = [
        const ProfileProviderOption(
          provider: 'codex',
          displayName: 'Codex',
          accounts: [],
        ),
        const ProfileProviderOption(
          provider: 'grok',
          displayName: 'Grok',
          accounts: ['home@example.com', 'work@example.com'],
        ),
      ];

      final all = profileFromSelection(
        name: 'all',
        options: options,
        selectedProviders: {'codex', 'grok'},
        selectedAccounts: {
          'grok': {'home@example.com', 'work@example.com'},
        },
        hiddenProviders: const {},
        routingPolicy: ProfileRoutingPolicy.balanced,
        sort: ProviderSort.defaultOrder,
      );
      expect(all.providers, {'codex', 'grok'});
      expect(all.accounts, {
        'grok': {'home@example.com', 'work@example.com'},
      });
      expect(
        applyProfile([
          _provider('codex', 'default'),
          _provider('grok', 'home@example.com'),
          _provider('grok', 'work@example.com'),
          _provider('grok', 'future@example.com'),
          _provider('cursor', 'default'),
        ], all).map((quota) => '${quota.provider}|${quota.account}'),
        ['codex|default', 'grok|home@example.com', 'grok|work@example.com'],
      );

      final work = profileFromSelection(
        name: 'work',
        options: options,
        selectedProviders: {'grok'},
        selectedAccounts: {
          'grok': {'work@example.com'},
        },
        hiddenProviders: {'cursor'},
        routingPolicy: ProfileRoutingPolicy.subscriptionsFirst,
        sort: ProviderSort.mostAvailable,
        theme: 'dark',
      );
      expect(work.providers, {'grok'});
      expect(work.accounts['grok'], {'work@example.com'});
      expect(work.hiddenProviders, {'cursor'});
      expect(work.routingPolicy, ProfileRoutingPolicy.balanced);
      expect(work.sort, ProviderSort.mostAvailable.name);
      expect(work.theme, 'dark');

      final hacker = profileFromSelection(
        name: 'hacker',
        options: options,
        selectedProviders: {'codex', 'grok'},
        selectedAccounts: const {},
        hiddenProviders: const {},
        routingPolicy: ProfileRoutingPolicy.balanced,
        sort: ProviderSort.defaultOrder,
        theme: 'hacker',
      );
      expect(hacker.theme, appThemeHacker);
    });
  });

  group('provider display grouping', () {
    test('uses provider and account as the stable display key', () {
      expect(
        quotaDisplayKey(_provider('grok', 'work@example.com')),
        'grok|work@example.com',
      );
      expect(quotaDisplayKey(_provider('grok', 'default')), 'grok');
      expect(quotaDisplayKey(_provider('grok', 'unknown')), 'grok');
      expect(quotaDisplayKey(_provider('ollama', '14 models')), 'ollama');
    });

    test('keeps distinct provider accounts in setup recovery rows', () {
      final host = _provider(
        'claude',
        'credential:${List.filled(64, 'a').join()}',
      );
      final grant = _provider(
        'claude',
        'credential:${List.filled(64, 'b').join()}',
      );

      expect(providerSetupRows([host, grant]), [host, grant]);
    });

    test('targets one account when hiding a multi-account provider', () {
      final work = _provider('antigravity', 'work@example.com');
      final home = _provider('antigravity', 'home@example.com');
      final counts = {'antigravity': 2};

      expect(quotaHideTarget(work, counts), 'antigravity|work@example.com');
      expect(
        hiddenTargetsQuota({'antigravity|work@example.com'}, work),
        isTrue,
      );
      expect(
        hiddenTargetsQuota({'antigravity|work@example.com'}, home),
        isFalse,
      );
      expect(hiddenTargetsQuota({'antigravity'}, home), isTrue);
    });

    test('counts distinct provider accounts for analytics fallback', () {
      expect(
        distinctProviderAccountCounts([
          _provider('grok', 'work@example.com'),
          _provider('grok', 'work@example.com'),
          _provider('grok', 'home@example.com'),
          _provider('codex', 'default'),
        ]),
        {'grok': 2, 'codex': 1},
      );
    });

    test('hides single-account labels from the main display', () {
      final quota = _provider('codex', 'you@example.com');

      expect(quotaShouldShowAccountLabel(quota, {'codex': 1}), isFalse);
    });

    test('shows account labels when a provider has multiple accounts', () {
      final quota = _provider('antigravity', 'work@example.com');

      expect(quotaShouldShowAccountLabel(quota, {'antigravity': 2}), isTrue);
    });

    test('hides opaque credential labels even with multiple accounts', () {
      const opaque =
          'credential:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final quota = _provider('grok', opaque);

      expect(quotaShouldShowAccountLabel(quota, {'grok': 2}), isFalse);
      expect(quotaShouldDisambiguateAccount(quota, {'grok': 2}), isTrue);
    });

    test('keeps a flat list when every provider has a single account', () {
      // Different providers signed in with different emails is the common case,
      // not multi-account, so it must not group by email.
      final groups = groupProvidersForDisplay([
        _provider('codex', 'work@example.com'),
        _provider('antigravity', 'home@example.com'),
        _provider('grok', 'work@example.com'),
        _provider('ollama', 'installed', kind: ProviderQuotaKind.local),
      ]);

      expect(groups, hasLength(1));
      expect(groups.single.account, isNull);
      expect(groups.single.quotas.map((q) => q.provider).toList(), [
        'codex',
        'antigravity',
        'grok',
        'ollama',
      ]);
    });

    test(
      'groups by account only when a provider is signed into more than one',
      () {
        // Claude is signed into both work and home, a real work/personal split,
        // so the fleet groups by account; codex rides along in its account.
        final groups = groupProvidersForDisplay([
          _provider('claude', 'work@example.com'),
          _provider('codex', 'work@example.com'),
          _provider('claude', 'home@example.com'),
          _provider('ollama', 'installed', kind: ProviderQuotaKind.local),
        ]);

        expect(groups.map((g) => g.account).toList(), [
          'work@example.com',
          'home@example.com',
          null,
        ]);
        expect(groups.first.quotas.map((q) => q.provider).toList(), [
          'claude',
          'codex',
        ]);
        expect(groups[1].quotas.single.provider, 'claude');
        expect(groups.last.quotas.single.provider, 'ollama');
      },
    );

    test('does not group by opaque credential digests', () {
      const first =
          'credential:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const second =
          'credential:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      final groups = groupProvidersForDisplay([
        _provider('grok', first),
        _provider('grok', second),
      ]);

      expect(groups, hasLength(1));
      expect(groups.single.account, isNull);
      expect(groups.single.quotas.map((q) => q.provider).toList(), [
        'grok',
        'grok',
      ]);
    });
  });

  group('desktop route signal', () {
    test('shows burn-aware confidence without a lone account label', () {
      const now = 1782046566;
      final claude = _quota('claude', 'Claude', 'solo@example.com');
      final suggestion = suggestRoute(
        [claude],
        now,
        burnStatsByProvider: {
          quotaIdentityKey('claude', 'solo@example.com'): const BurnStat(
            perHour: 20,
            sePerHour: 4,
            samples: 8,
          ),
        },
      );

      final line = desktopRouteSignalLine(
        suggestion,
        [claude],
        now,
        showAccounts: true,
      );

      // Compact glance line: route and headroom only, so it never truncates.
      expect(line, contains('next  Claude'));
      expect(line, contains('80% included'));
      expect(line, isNot(contains('80% free')));
      expect(line, isNot(contains('confidence')));
      expect(line, isNot(contains('after burn')));
      expect(line, isNot(contains('solo@example.com')));

      // The provenance, burn, and confidence detail is on the hover line.
      final detail = desktopRouteDetailLine(
        suggestion,
        [claude],
        now,
        showAccounts: true,
      );
      expect(detail, contains('scope: whole account'));
      expect(detail, contains('80% included'));
      expect(detail, contains('60% after burn'));
      expect(detail, contains('medium confidence (67%)'));
      expect(detail, contains('Receipt: qb-$now-'));
      expect(detail, contains('Decision: ${suggestion.explanation}'));
      expect(detail, contains('Spend: measured quota-plan budget.'));
      expect(detail, contains('Fallback:'));
    });

    test(
      'names an open Antigravity pool instead of calling the provider free',
      () {
        const now = 1782046566;
        final antigravity = ProviderQuota(
          provider: antigravityProviderId,
          displayName: 'Antigravity',
          account: 'a',
          asOf: now,
          windows: [
            QuotaWindow(
              label: 'weekly',
              usedPercent: 100,
              resetsAt: now + 5 * 86400,
            ),
          ],
          modelQuotas: const [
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
        const catalog = {
          antigravityProviderId: [
            ModelInfo(
              id: 'claude-sonnet-4.6-thinking',
              displayName: 'Claude Sonnet 4.6 (thinking)',
              reasoning: 'reasoning',
              tier: 'standard',
            ),
          ],
        };
        final gates = providerRouteCapabilityGates(
          [antigravity],
          now,
          catalog: catalog,
        );
        final suggestion = suggestRoute(
          [antigravity],
          now,
          capabilityKnownQuotaKeys: gates.knownQuotaKeys,
          capabilityAvailableQuotaKeys: gates.availableQuotaKeys,
          capabilityBudgetResetByQuotaKey: gates.budgetResetByQuotaKey,
          capabilityHeadroomByQuotaKey: gates.headroomByQuotaKey,
        );
        final line = desktopRouteSignalLine(suggestion, [antigravity], now);

        expect(line, contains('next  Antigravity'));
        expect(line, contains('100% open pool'));
        expect(line, isNot(contains('100% free')));
        expect(line, isNot(contains('100% included')));
        expect(
          suggestion.reason,
          contains('Claude and GPT models weekly: 100% left'),
        );
        expect(suggestion.reason, contains('Gemini Models weekly is spent'));
        expect(
          suggestion.explanation,
          isNot(contains('Binding pool: model_budget')),
        );
      },
    );

    test('names only the route discounts that actually reduced headroom', () {
      const now = 1782046566;
      final claude = _quota('claude', 'Claude', 'solo@example.com');

      String detail({double burn = 0, double lease = 0, double pipe = 0}) {
        final suggestion = suggestRoute(
          [claude],
          now,
          burnStatsByProvider: burn > 0
              ? {'claude': BurnStat(perHour: burn, sePerHour: 0, samples: 8)}
              : const {},
          leaseDiscountFor: (_, _) => lease,
          pipePenaltyByProvider: pipe > 0 ? {'claude': pipe} : const {},
        );
        return desktopRouteDetailLine(suggestion, [claude], now);
      }

      final burnOnly = detail(burn: 20);
      expect(burnOnly, contains('60% after burn'));
      expect(burnOnly, isNot(contains('after burn/leases')));
      expect(burnOnly, isNot(contains('after burn/pipe')));

      final leaseOnly = detail(lease: 20);
      expect(leaseOnly, contains('60% after leases'));
      expect(leaseOnly, isNot(contains('after burn')));
      expect(leaseOnly, isNot(contains('after leases/pipe')));

      final pipeOnly = detail(pipe: 20);
      expect(pipeOnly, contains('60% after pipe'));
      expect(pipeOnly, isNot(contains('after burn')));
      expect(pipeOnly, isNot(contains('after leases')));

      expect(detail(burn: 10, lease: 10), contains('60% after burn/leases'));
      expect(detail(burn: 10, pipe: 10), contains('60% after burn/pipe'));
      expect(detail(lease: 10, pipe: 10), contains('60% after leases/pipe'));
      expect(
        detail(burn: 10, lease: 10, pipe: 10),
        contains('50% after burn/leases/pipe'),
      );

      final zeroBurnRisk = suggestRoute(
        [claude],
        now,
        burnStatsByProvider: const {
          'claude': BurnStat(perHour: 0, sePerHour: 5, samples: 8),
        },
        riskZ: 1,
      );
      expect(
        desktopRouteDetailLine(zeroBurnRisk, [claude], now),
        contains('75% after forecast risk'),
      );
    });

    test('ages route detail from the selected evidence capture', () {
      const now = 1782046566;
      final captured = ProviderQuota.fromJson({
        ..._quota('claude', 'Claude', 'solo@example.com').toJson(),
        'as_of': now - 125,
      });
      final suggestion = suggestRoute([captured], now);

      final detail = desktopRouteDetailLine(suggestion, [captured], now);

      expect(detail, contains('as of 2m ago'));
    });

    test('uses account labels only to disambiguate duplicate providers', () {
      const now = 1782046566;
      final work = _quota('codex', 'Codex', 'work@example.com');
      final home = _quota('codex', 'Codex', 'home@example.com', used: 60);
      final suggestion = suggestRoute([work, home], now);

      final line = desktopRouteSignalLine(
        suggestion,
        [work, home],
        now,
        showAccounts: true,
      );

      expect(line, contains('next  Codex (work@example.com)'));
      final detail = desktopRouteDetailLine(
        suggestion,
        [work, home],
        now,
        showAccounts: true,
      );
      expect(detail, contains('scope: whole account'));
    });

    test('names machine fallback provenance without a duplicate scope tag', () {
      const now = 1782046566;
      final antigravity = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'default',
        asOf: now,
        sourceClass: ProviderSourceClass.thisMachineFallback,
        perMachine: true,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
      );

      final detail = desktopRouteDetailLine(suggestRoute([antigravity], now), [
        antigravity,
      ], now);

      expect(detail, contains('this-machine fallback'));
      expect(detail, isNot(contains('(this machine)')));
    });

    test('labels a local route without repeating local runtime', () {
      const now = 1782046566;
      final ollama = ProviderQuota(
        provider: 'ollama',
        displayName: 'Ollama',
        account: 'local',
        asOf: now,
        kind: ProviderQuotaKind.local,
        models: const [ModelInfo(id: 'qwen:7b', local: true)],
      );

      final suggestion = suggestRoute([ollama], now, preferLocal: true);
      final line = desktopRouteSignalLine(suggestion, [ollama], now);
      expect(line, 'next  Ollama  local fallback');

      final detail = desktopRouteDetailLine(suggestion, [ollama], now);
      expect(detail, startsWith('Next: Ollama | local runtime | fallback'));
      expect(detail, isNot(contains('local runtime | local fallback')));
    });

    test('keeps the soonest-reset fallback visible without a safe route', () {
      const now = 1782046566;
      final claude = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'default',
        asOf: now,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: now + 3600),
        ],
      );
      final codex = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'default',
        asOf: now,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: now + 7200),
        ],
      );

      final suggestion = suggestRoute([codex, claude], now);

      expect(suggestion.recommended, isNull);
      expect(
        desktopRouteSignalLine(suggestion, [codex, claude], now),
        'No safe route - wait for Claude',
      );
      final detail = desktopRouteDetailLine(suggestion, [codex, claude], now);
      expect(detail, startsWith('No safe route | Receipt: qb-$now-'));
      expect(detail, contains('Everything is spent.'));
      expect(
        detail,
        contains('Fallback: claude resets soonest - wait for it.'),
      );
    });

    test('keeps the passthrough fallback visible without quota evidence', () {
      const now = 1782046566;
      final grok = ProviderQuota(
        provider: 'grok',
        displayName: 'Grok',
        account: 'default',
        asOf: now,
      );

      final suggestion = suggestRoute([grok], now);

      expect(suggestion.recommended, isNull);
      expect(
        desktopRouteSignalLine(suggestion, [grok], now),
        'next  your usual model (no quota read yet)',
      );
      expect(
        desktopRouteDetailLine(suggestion, [grok], now),
        allOf(
          startsWith('No quota data |'),
          contains('No live quota data.'),
          contains('Fallback: No quota signal - use the model you requested.'),
        ),
      );
    });
  });

  group('desktop provider trust line', () {
    test(
      'shared live capture retains original age and does not hide stale state',
      () {
        const now = 1782046566;
        final quota = ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: 'synthetic',
          asOf: now - 12,
          sharedFromCaptureAt: now - 12,
          windows: [QuotaWindow(label: '5h', usedPercent: 30)],
        );
        expect(desktopProviderTrustLine(quota, now), contains('live shared'));
        expect(desktopProviderTrustLine(quota, now), contains('12s'));
        expect(
          desktopProviderTrustLine(quota.asStale('HTTP 429'), now),
          contains('cached'),
        );
      },
    );
    test('labels live quota plans and capture age', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        _quota('claude', 'Claude', 'pro'),
        now,
      );

      expect(
        line,
        'live | scope: whole account | quota plan | captured just now',
      );
    });

    test('labels cached manual quota without plan identity noise', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        ProviderQuota(
          provider: 'custom-ai',
          displayName: 'Custom AI',
          account: 'work',
          source: providerQuotaManualSource,
          asOf: now - 3600,
          stale: true,
          windows: [QuotaWindow(label: 'monthly', usedPercent: 40)],
        ),
        now,
      );

      expect(line, 'cached | manual | captured 1h ago');
    });

    test('same-identity manual quota stays on one built-in desktop card', () {
      const now = 1782046566;
      final rows = coalesceSupplementalManualQuotas([
        ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: 'work@example.com',
          asOf: now,
          sourceClass: ProviderSourceClass.authoritativeLive,
          windows: [QuotaWindow(label: 'weekly', usedPercent: 40)],
        ),
        ProviderQuota(
          provider: 'claude',
          displayName: 'Claude manual',
          account: 'work@example.com',
          source: providerQuotaManualSource,
          asOf: now - 60,
          windows: [QuotaWindow(label: 'manual', usedPercent: 80)],
        ),
      ]);

      expect(rows, hasLength(1));
      expect(providerSetupRows(rows), hasLength(1));
      expect(groupProvidersForDisplay(rows).single.quotas, hasLength(1));
      expect(
        desktopProviderTrustLine(rows.single, now),
        'live | scope: whole account | quota plan | manual note | '
        'captured just now',
      );
      expect(
        desktopProviderTrustDetail(rows.single, now),
        allOf(
          contains('manual 80% used'),
          contains('does not replace built-in evidence'),
        ),
      );
    });

    test('labels provider drift separately from ordinary cached data', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        _quota(
          'claude',
          'Claude',
          'pro',
        ).withProviderDrift('5h usage fell with no reset', now - 30),
        now,
      );

      expect(
        line,
        'provider drift | scope: whole account | quota plan | '
        'captured just now',
      );
    });

    test('labels an active local runtime once', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        ProviderQuota(
          provider: 'ollama',
          displayName: 'Ollama',
          account: '2 models',
          kind: ProviderQuotaKind.local,
          active: true,
          perMachine: true,
          asOf: now,
          models: const [ModelInfo(id: 'qwen:7b', local: true, loaded: true)],
        ),
        now,
      );

      expect(line, 'loaded | local runtime | captured just now');
    });

    test('labels an idle local runtime without claiming it is active', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        ProviderQuota(
          provider: 'ollama',
          displayName: 'Ollama',
          account: '2 models',
          kind: ProviderQuotaKind.local,
          perMachine: true,
          asOf: now,
          models: const [ModelInfo(id: 'qwen:7b', local: true)],
        ),
        now,
      );

      expect(line, 'ready | local runtime | captured just now');
    });

    test('labels a rejected local configuration as an error', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        ProviderQuota(
          provider: 'ollama',
          displayName: 'Ollama',
          account: 'local',
          kind: ProviderQuotaKind.local,
          asOf: now,
          ok: true,
          status: 'configured host is not loopback',
          error: 'non-loopback runtime host is not eligible as local capacity',
        ),
        now,
      );

      expect(line, 'error | local runtime | captured just now');
    });

    for (final model in const [
      ModelInfo(
        id: 'private-upstream',
        local: true,
        loaded: true,
        upstreamRouting: UpstreamRouting.declared,
      ),
      ModelInfo(
        id: 'unresolved-upstream',
        local: true,
        loaded: true,
        upstreamRouting: UpstreamRouting.unresolved,
      ),
      ModelInfo(id: 'cloud', local: true, loaded: true, cloudOffloaded: true),
      ModelInfo(id: 'embedding', local: true, loaded: true, embedding: true),
    ]) {
      test('${model.id} trust ignores legacy provider activity', () {
        const now = 1782046566;
        final line = desktopProviderTrustLine(
          ProviderQuota(
            provider: 'ollama',
            displayName: 'Ollama',
            account: 'synthetic',
            kind: ProviderQuotaKind.local,
            active: true,
            perMachine: true,
            asOf: now,
            models: [model],
          ),
          now,
        );

        expect(line, 'reachable | local runtime | captured just now');
      });
    }

    test('labels status-only metadata without claiming live quota', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        ProviderQuota(
          provider: 'nvidia',
          displayName: 'NVIDIA NIM',
          account: 'default',
          asOf: now,
          status: 'free trial available; balance unknown',
        ),
        now,
      );

      expect(line, 'metadata | status only | captured just now');
    });

    test('labels this-machine fallback without repeated scope', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        ProviderQuota(
          provider: 'antigravity',
          displayName: 'Antigravity',
          account: 'user@example.com',
          asOf: now,
          status: 'local fallback data',
          perMachine: true,
        ),
        now,
      );

      expect(line, 'metadata | this-machine fallback | captured just now');
    });

    test('labels passive local evidence without repeating machine scope', () {
      const now = 1782046566;
      final line = desktopProviderTrustLine(
        ProviderQuota(
          provider: 'cursor',
          displayName: 'Cursor',
          account: 'user@example.com',
          asOf: now,
          perMachine: true,
          windows: [QuotaWindow(label: 'monthly', usedPercent: 20)],
        ),
        now,
      );

      expect(line, 'live | passive local | metered plan | captured just now');
    });

    test('states when passive evidence has no capture provenance', () {
      const now = 1782046566;
      final quota = ProviderQuota(
        provider: 'cursor',
        displayName: 'Cursor',
        account: 'user@example.com',
        asOf: 0,
        stale: true,
        perMachine: true,
        windows: [QuotaWindow(label: 'monthly', usedPercent: 20)],
      );

      expect(
        desktopProviderTrustLine(quota, now),
        'cached | passive local | metered plan | capture time unknown',
      );
      expect(
        desktopProviderTrustDetail(quota, now),
        contains('Capture time is unavailable.'),
      );
    });

    test('explains account-wide and this-machine scope in plain language', () {
      const now = 1782046566;
      final accountWide = _quota('claude', 'Claude', 'pro');
      final localFallback = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'default',
        asOf: now,
        sourceClass: ProviderSourceClass.thisMachineFallback,
        perMachine: true,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
      );

      expect(
        desktopProviderTrustDetail(accountWide, now),
        contains('Account-wide quota read from provider metadata.'),
      );
      expect(
        desktopProviderTrustDetail(localFallback, now),
        contains('this machine only; other devices may not be included'),
      );
    });

    test('degraded trust detail never calls a service error throttling', () {
      const now = 1782046566;
      final degraded = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'user@example.com',
        asOf: now - 60,
        ok: false,
        stale: true,
        error: 'Antigravity fetchAvailableModels request returned HTTP 503',
        pipeHealth: providerPipeHealthDegraded,
        httpStatus: 503,
        retryAfterSeconds: 45,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
      );
      final detail = desktopProviderTrustDetail(degraded, now);

      expect(detail, contains('quota service error'));
      expect(detail, isNot(contains('throttled')));
    });

    test('never calls questionable or clock-invalid evidence live', () {
      const now = 1782046566;
      final suspect = _quota(
        'claude',
        'Claude',
        'pro',
      ).withSuspect('weekly usage changed unexpectedly');
      final future = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'pro',
        asOf: now + 3600,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 20)],
      );

      expect(
        desktopProviderTrustLine(suspect, now),
        startsWith('review reading | scope: whole account'),
      );
      expect(
        desktopProviderTrustDetail(suspect, now),
        contains('Reading needs review: weekly usage changed unexpectedly.'),
      );
      expect(
        desktopProviderTrustLine(future, now),
        startsWith('unverified | scope: whole account'),
      );
    });
  });
}
