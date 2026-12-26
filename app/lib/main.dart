import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/ansi.dart';
import 'package:quotabot_collector/auth/google_auth.dart';
import 'package:quotabot_collector/auth/openai_auth.dart';
import 'package:quotabot_collector/auth/xai_auth.dart';
import 'package:quotabot_collector/cache.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/demo.dart' as cli_demo;
import 'package:quotabot_collector/drift.dart';
import 'package:quotabot_collector/labels.dart';
import 'package:quotabot_collector/refresh_timer.dart';
import 'package:quotabot_collector/top.dart';
import 'package:quotabot_collector/updater.dart' hide QuotabotRelease;
import 'package:quotabot_collector/user_theme_store.dart';
import 'package:quotabot_collector/util.dart';
import 'package:quotabot_collector/webhook.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:timezone/data/latest.dart' as tz;
import 'package:timezone/timezone.dart' as tz;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'activity_study.dart';
import 'chrome_controls.dart';
import 'command_menu.dart';
import 'control_theme.dart';
import 'demo.dart';
import 'desktop_analytics.dart';
import 'desktop_collection.dart';
import 'desktop_notification_policy.dart';
import 'desktop_readiness.dart';
import 'desktop_refresh_recovery.dart';
import 'first_run.dart';
import 'fleet.dart';
import 'local_model_details.dart';
import 'logos.dart';
import 'prefs.dart';
import 'profile_editor.dart';
import 'profile_ui.dart';
import 'provider_connection.dart';
import 'provider_display.dart';
import 'quota_labels.dart';
import 'quota_loading_indicator.dart';
import 'settings_dialog.dart';
import 'single_instance.dart';
import 'termshot.dart';
import 'theme_spec.dart';
import 'typography.dart';
import 'update_check.dart';
import 'window_geometry.dart';

String _joinedCredentialProviderNames(List<String> providers) {
  final names = providers
      .map(
        (provider) => switch (provider) {
          'claude' => 'Claude',
          'codex' => 'Codex',
          _ => provider,
        },
      )
      .toList(growable: false);
  if (names.length < 2) return names.single;
  return '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
}

final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
    FlutterLocalNotificationsPlugin();

const Duration quotaResetReminderLeadTime = Duration(minutes: 15);
const String quotaResetReminderPayload = 'quotabot.reset-reminder.v1';

class DesktopPendingNotification {
  final int id;
  final String? title;
  final String? body;
  final String? payload;

  const DesktopPendingNotification({
    required this.id,
    this.title,
    this.body,
    this.payload,
  });

  bool get isQuotaResetReminder => payload == quotaResetReminderPayload;
}

@visibleForTesting
DateTime? quotaResetReminderDeliveryTime({
  required int resetsAt,
  required DateTime now,
}) {
  final reset = DateTime.fromMillisecondsSinceEpoch(resetsAt * 1000);
  if (!reset.isAfter(now)) return null;
  final preferred = reset.subtract(quotaResetReminderLeadTime);
  return preferred.isAfter(now) ? preferred : now;
}

abstract interface class DesktopNotificationClient {
  Future<List<DesktopPendingNotification>> pendingNotifications();

  Future<void> cancel(int id);

  Future<void> show({
    required int id,
    required String title,
    required String body,
    required String providerLabel,
    String? payload,
  });

  Future<void> schedule({
    required int id,
    required String title,
    required String body,
    required String providerLabel,
    required DateTime scheduledDate,
  });
}

class FlutterDesktopNotificationClient implements DesktopNotificationClient {
  final FlutterLocalNotificationsPlugin plugin;

  const FlutterDesktopNotificationClient(this.plugin);

  NotificationDetails _details(String name) => NotificationDetails(
    android: const AndroidNotificationDetails(
      'quotabot_quota',
      'Quota Alerts',
      importance: Importance.high,
    ),
    macOS: const DarwinNotificationDetails(),
    linux: const LinuxNotificationDetails(defaultActionName: 'View'),
    windows: WindowsNotificationDetails(subtitle: name),
  );

  @override
  Future<List<DesktopPendingNotification>> pendingNotifications() async => [
    for (final request in await plugin.pendingNotificationRequests())
      DesktopPendingNotification(
        id: request.id,
        title: request.title,
        body: request.body,
        payload: request.payload,
      ),
  ];

  @override
  Future<void> cancel(int id) => plugin.cancel(id: id);

  @override
  Future<void> show({
    required int id,
    required String title,
    required String body,
    required String providerLabel,
    String? payload,
  }) => plugin.show(
    id: id,
    title: title,
    body: body,
    notificationDetails: _details(providerLabel),
    payload: payload,
  );

  @override
  Future<void> schedule({
    required int id,
    required String title,
    required String body,
    required String providerLabel,
    required DateTime scheduledDate,
  }) => plugin.zonedSchedule(
    id: id,
    title: title,
    body: body,
    scheduledDate: tz.TZDateTime.from(scheduledDate, tz.local),
    notificationDetails: _details(providerLabel),
    androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
    payload: quotaResetReminderPayload,
  );
}

final DesktopNotificationClient _desktopNotificationClient =
    FlutterDesktopNotificationClient(flutterLocalNotificationsPlugin);

class FirstRunSession {
  bool deferred = false;
}

final FirstRunSession _processFirstRunSession = FirstRunSession();

const Size _compactMinimumWindowSize = Size(200, 40);
const Size _expandedMinimumWindowSize = Size(320, 120);

@visibleForTesting
Size desktopMinimumWindowSize({required bool compact}) =>
    compact ? _compactMinimumWindowSize : _expandedMinimumWindowSize;

@visibleForTesting
List<AnalyticsStorageIncident> analyticsIncidentsForView(
  Iterable<AnalyticsStorageIncident> incidents,
  QuotaProfile profile,
  Set<String> hidden,
) {
  final effectiveProfile = profileWithoutUiPrefs(profile);
  final hiddenTargets = {
    ...effectiveProfile.hiddenProviders,
    ...hidden,
  }.map(normalizeHiddenTarget).nonNulls.toSet();
  bool hasExactAccountScope(String provider) =>
      effectiveProfile.accounts.entries.any(
        (entry) =>
            normalizeProviderId(entry.key) == provider &&
            entry.value.isNotEmpty,
      );
  return [
    for (final incident in incidents)
      if (effectiveProfile.allowsProviderAdapter(
            incident.provider,
            isLocal: false,
          ) &&
          !hasExactAccountScope(incident.provider) &&
          !hiddenTargets.any(
            (target) =>
                target == incident.provider ||
                target.startsWith('${incident.provider}|'),
          ))
        incident,
  ];
}

@visibleForTesting
bool analyticsIncidentPartialForView(
  bool inventoryPartial,
  Set<String> uncertainProviders,
  bool globalUncertainty,
  QuotaProfile profile,
  Set<String> hidden,
) {
  if (!inventoryPartial) return false;
  if (globalUncertainty || uncertainProviders.isEmpty) return true;
  final effectiveProfile = profileWithoutUiPrefs(profile);
  final hiddenProviders = {...effectiveProfile.hiddenProviders, ...hidden}
      .map(normalizeHiddenTarget)
      .nonNulls
      .where((target) => !target.contains('|'))
      .toSet();
  return uncertainProviders.any(
    (provider) =>
        effectiveProfile.allowsProviderAdapter(provider, isLocal: false) &&
        !hiddenProviders.contains(provider),
  );
}

const String _windowsAppUserModelId = 'io.quotabot.app';
const String _windowsNotificationGuid = 'f3063433-3b97-5b9f-9448-2f70cbbf4ad1';

/// Screenshot-export mode (`QUOTABOT_SHOTS=1`): the app loads demo data, captures
/// the widget and analytics views to PNGs (in `QUOTABOT_SHOTS_DIR`, default the
/// current directory), then exits. It reuses the real widget tree so the README
/// images stay pixel-faithful. Shots mode implies demo data; both are no-ops on a
/// normal run.
final bool _shotsMode = Platform.environment['QUOTABOT_SHOTS'] == '1';
final bool _gifFramesMode = Platform.environment['QUOTABOT_GIF_FRAMES'] == '1';
final bool _demoMode =
    _shotsMode || Platform.environment['QUOTABOT_DEMO'] == '1';
final DesktopReadinessProbe _desktopReadiness =
    DesktopReadinessProbe.fromEnvironment();
final DesktopNotificationPolicy _desktopNotificationPolicy =
    DesktopNotificationPolicy(
      screenshotCapture:
          _shotsMode || Platform.environment['QUOTABOT_SHOT'] == '1',
      readinessProbe: _desktopReadiness.enabled,
    );
final Completer<void> _nativeWindowReady = Completer<void>();

/// Boundary around the live route, captured for screenshots.
final GlobalKey _shotBoundaryKey = GlobalKey();

/// Boundary around the rendered CLI `top` frame, captured for the README.
final GlobalKey _termShotKey = GlobalKey();

/// Global text-scale, applied to every route (strip and analytics) via the
/// MaterialApp builder. Driven by the TextSize preference.
final ValueNotifier<double> textScale = ValueNotifier<double>(1.0);

/// Driven by the active profile. First run opens in Dark. A saved system or
/// light choice still switches live.
final ValueNotifier<String> appThemeSpec = ValueNotifier<String>(appThemeDark);

@visibleForTesting
String? preferenceLoadWarning(PrefsLoadResult result) =>
    switch (result.failure) {
      null => null,
      PrefsLoadFailure.protection =>
        result.retainedExistingFile
            ? 'Saved settings ignored (prefs.json unprotected)'
            : 'Saved settings unavailable (storage not ready)',
      PrefsLoadFailure.invalidData => 'Saved settings invalid; using defaults',
      PrefsLoadFailure.unsupportedFile =>
        'Saved settings file unsupported; using defaults',
      PrefsLoadFailure.readFailure =>
        'Saved settings unreadable; using defaults',
    };

@visibleForTesting
bool hasSuccessfulRefreshEvidence(Iterable<ProviderQuota> providers, int now) =>
    providers.any((quota) {
      if (!quota.ok ||
          quota.stale ||
          quota.suspect != null ||
          quota.driftReason != null ||
          quota.asOf <= 0 ||
          quota.asOf > now + kQuotaEvidenceClockSkewSeconds) {
        return false;
      }
      if (quota.windows.isNotEmpty) {
        return isTrustedQuotaEvidenceAt(quota, now);
      }
      if (quota.isLocal) return isLocalRuntimeAvailableAt(quota, now);
      if (quota.sourceClass != ProviderSourceClass.statusOnly) return false;
      final status = quota.status?.trim().toLowerCase();
      return status != null &&
          status.isNotEmpty &&
          !status.startsWith('not configured');
    });

final SingleInstanceGuard _singleInstance =
    isolateSingleInstanceForAutomation(
      screenshotCapture: _shotsMode,
      readinessProbe: _desktopReadiness.enabled,
    )
    ? SingleInstanceGuard.ephemeral()
    : SingleInstanceGuard();

Future<void> main(List<String> args) async {
  if (args.isNotEmpty && args.first == '--activity-study') {
    runActivityStudy(args.skip(1).toList());
    return;
  }
  WidgetsFlutterBinding.ensureInitialized();
  await loadBundledThemeAssets(rootBundle.loadString);
  await windowManager.ensureInitialized();
  final prefsResult = await Prefs.load();
  final prefs = prefsResult.prefs;

  // Enforce a single instance so a second launch surfaces the existing window
  // instead of spawning another process and a duplicate tray icon.
  final isPrimary = await _singleInstance.tryBecomePrimary(
    onShowRequested: () async {
      // Preserve the running instance's current taskbar preference. The startup
      // value captured here can be stale after the user changes settings.
      await windowManager.show();
      await windowManager.focus();
    },
  );
  if (!isPrimary) {
    // Another instance is already running and has been asked to surface. Exit
    // before creating any window or tray icon.
    await _singleInstance.dispose();
    exit(0);
  }

  final startupStorageWarning = preferenceLoadWarning(prefsResult);
  if (startupStorageWarning != null) {
    stderr.writeln(
      'quotabot: preference load failed (${prefsResult.failure!.name}); '
      'safe defaults active',
    );
  }
  textScale.value = prefs.textSize.scale;

  // Keep startup resilient when a platform notification backend is unavailable.
  try {
    await _desktopNotificationPolicy.initialize(() async {
      const initSettings = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(),
        macOS: DarwinInitializationSettings(),
        linux: LinuxInitializationSettings(defaultActionName: 'Open'),
        windows: WindowsInitializationSettings(
          appName: 'quotabot',
          appUserModelId: _windowsAppUserModelId,
          guid: _windowsNotificationGuid,
        ),
      );
      await flutterLocalNotificationsPlugin.initialize(settings: initSettings);
      tz.initializeTimeZones();
      tz.setLocalLocation(tz.local);
    });
  } catch (_) {
    // notifications init failed, app will continue without them
  }

  const initialWindowSize = Size(340, 760);
  final options = WindowOptions(
    size: initialWindowSize,
    minimumSize: desktopMinimumWindowSize(compact: prefs.compact),
    center: false,
    backgroundColor: Colors.transparent,
    titleBarStyle: TitleBarStyle.hidden,
    alwaysOnTop: prefs.alwaysOnTop,
    skipTaskbar: !prefs.showInTaskbar,
    title: 'quotabot',
  );
  unawaited(
    windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.setAsFrameless();
      if (prefs.windowX != null && prefs.windowY != null) {
        final position = restoredWindowPosition(
          savedPosition: Offset(prefs.windowX!, prefs.windowY!),
          windowSize: initialWindowSize,
          workAreas: await desktopWorkAreas(),
        );
        if (position != null) {
          await windowManager.setPosition(position);
        } else {
          await windowManager.center();
        }
      } else {
        await windowManager.center();
      }
      await windowManager.setTitle('quotabot');
      await windowManager.show();
      await windowManager.focus();
      await windowManager.setMinimumSize(
        desktopMinimumWindowSize(compact: prefs.compact),
      );
      // Gentle bring-to-front for launcher contexts (was aggressive loop causing issues)
      await windowManager.setAlwaysOnTop(true);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await windowManager.setAlwaysOnTop(prefs.alwaysOnTop);
      await windowManager.focus();
      _desktopReadiness.recordWindowReady();
      if (!_nativeWindowReady.isCompleted) {
        _nativeWindowReady.complete();
      }
    }),
  );

  runApp(
    QuotaBotApp(prefs: prefs, startupStorageWarning: startupStorageWarning),
  );
}

class QuotaBotApp extends StatelessWidget {
  final Prefs prefs;
  final String? startupStorageWarning;
  @visibleForTesting
  final Widget? testHome;

  const QuotaBotApp({
    super.key,
    required this.prefs,
    this.startupStorageWarning,
  }) : testHome = null;

  @visibleForTesting
  const QuotaBotApp.test({
    super.key,
    required this.prefs,
    this.startupStorageWarning,
    this.testHome = const SizedBox(),
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: appThemeSpec,
      builder: (context, spec, _) => MaterialApp(
        debugShowCheckedModeBanner: false,
        themeMode: themeModeForAppTheme(spec),
        theme: _theme(Brightness.light, spec),
        darkTheme: _theme(Brightness.dark, spec),
        builder: (context, child) => RepaintBoundary(
          key: _shotBoundaryKey,
          child: ValueListenableBuilder<double>(
            valueListenable: textScale,
            builder: (context, scale, _) {
              final media = MediaQuery.of(context);
              return MediaQuery(
                data: media.copyWith(
                  textScaler: _PreferenceTextScaler(media.textScaler, scale),
                ),
                child: child!,
              );
            },
          ),
        ),
        home:
            testHome ??
            Dashboard(
              prefs: prefs,
              startupStorageWarning: startupStorageWarning,
            ),
      ),
    );
  }

  ThemeData _theme(Brightness b, String spec) {
    final chrome = AppChromeTheme.forSpec(b, spec);
    final base = ThemeData(
      brightness: b,
      scaffoldBackgroundColor: chrome.scaffold,
      fontFamily: AppType.fontFamily,
      colorScheme: ColorScheme.fromSeed(seedColor: chrome.accent, brightness: b)
          .copyWith(
            primary: chrome.accent,
            surface: chrome.scaffold,
            onSurface: chrome.foreground,
          ),
    );
    // Use tabular (monospaced) figures everywhere so digits line up and the main
    // quota view and the analytics screen render numbers identically. Text styles
    // inherit and merge onto these defaults without setting fontFeatures
    // themselves, so this one setting carries across both screens.
    return applyQuotabotControlTheme(
      base.copyWith(
        textTheme: _tabularFigures(base.textTheme),
        extensions: [chrome],
      ),
      chrome,
    );
  }
}

/// Composes the app's explicit text-size preference with the operating system
/// accessibility scaler. Keeping the platform scaler intact also preserves any
/// nonlinear large-text policy supplied by newer Flutter embedders.
class _PreferenceTextScaler extends TextScaler {
  final TextScaler platformScaler;
  final double preferenceScale;

  const _PreferenceTextScaler(this.platformScaler, this.preferenceScale);

  @override
  double scale(double fontSize) =>
      platformScaler.scale(fontSize) * preferenceScale;

  @override
  double get textScaleFactor => scale(1);

  @override
  bool operator ==(Object other) =>
      other is _PreferenceTextScaler &&
      other.platformScaler == platformScaler &&
      other.preferenceScale == preferenceScale;

  @override
  int get hashCode => Object.hash(platformScaler, preferenceScale);
}

/// Returns [t] with tabular (fixed-width) figures applied to every text style, so
/// numbers align and render consistently across the whole app.
TextTheme _tabularFigures(TextTheme t) {
  const feats = [FontFeature.tabularFigures()];
  TextStyle? f(TextStyle? s) => s?.copyWith(fontFeatures: feats);
  return TextTheme(
    displayLarge: f(t.displayLarge),
    displayMedium: f(t.displayMedium),
    displaySmall: f(t.displaySmall),
    headlineLarge: f(t.headlineLarge),
    headlineMedium: f(t.headlineMedium),
    headlineSmall: f(t.headlineSmall),
    titleLarge: f(t.titleLarge),
    titleMedium: f(t.titleMedium),
    titleSmall: f(t.titleSmall),
    bodyLarge: f(t.bodyLarge),
    bodyMedium: f(t.bodyMedium),
    bodySmall: f(t.bodySmall),
    labelLarge: f(t.labelLarge),
    labelMedium: f(t.labelMedium),
    labelSmall: f(t.labelSmall),
  );
}

typedef AlertPoster = Future<WebhookResult> Function(
  String url,
  Map<String, dynamic> payload, {
  required bool allowExternal,
});

typedef PrefsSaver = Future<void> Function(Prefs prefs);

typedef ProviderConnector = Future<void> Function(String provider);

typedef ProfileDeleter = void Function(String name);

typedef ProfileSaver = void Function(QuotaProfile profile);

typedef TrayInitializer = Future<void> Function();

typedef UpdateChecker = Future<QuotabotUpdateStatus> Function();

typedef CliUpdater = Future<QuotabotCliInstallResult> Function();

const String trayUnavailableMessage = 'Tray unavailable; Close exits the app.';

class _ResetReminder {
  final int id;
  final int resetsAt;
  final String body;
  final String providerLabel;
  final DateTime deliveryTime;

  const _ResetReminder({
    required this.id,
    required this.resetsAt,
    required this.body,
    required this.providerLabel,
    required this.deliveryTime,
  });
}

class Dashboard extends StatefulWidget {
  final Prefs prefs;
  final String? startupStorageWarning;
  final bool _hostIntegration;
  final bool? _demoModeOverride;
  @visibleForTesting
  final bool initialAnalytics;
  @visibleForTesting
  final Future<List<ProviderQuota>> Function()? collector;
  @visibleForTesting
  final DesktopAnalyticsJobStarter? analyticsJobStarter;
  @visibleForTesting
  final Duration analyticsDeadline;
  @visibleForTesting
  final List<QuotaProfile>? testProfiles;
  @visibleForTesting
  final AlertPoster? alertPoster;
  @visibleForTesting
  final PrefsSaver? prefsSaver;
  @visibleForTesting
  final ProviderConnector? providerConnector;
  @visibleForTesting
  final ProfileDeleter? profileDeleter;
  @visibleForTesting
  final ProfileSaver? profileSaver;
  @visibleForTesting
  final TrayInitializer? trayInitializer;
  @visibleForTesting
  final DesktopNotificationClient? notificationClient;
  @visibleForTesting
  final DesktopNotificationPolicy? notificationPolicy;
  @visibleForTesting
  final DesktopRefreshRecovery? refreshRecovery;
  @visibleForTesting
  final FirstRunSession? firstRunSession;
  @visibleForTesting
  final UpdateChecker? updateChecker;
  @visibleForTesting
  final CliUpdater? cliUpdater;
  @visibleForTesting
  final Future<String?> Function()? cliVersionReader;
  @visibleForTesting
  final PortableDesktopSkew Function(QuotabotVersion cliVersion)?
  portableDesktopSkewFinder;
  final RouteLeaseStore leaseStore;

  const Dashboard({super.key, required this.prefs, this.startupStorageWarning})
    : _hostIntegration = true,
      _demoModeOverride = null,
      initialAnalytics = false,
      collector = null,
      analyticsJobStarter = null,
      analyticsDeadline = const Duration(seconds: 30),
      testProfiles = null,
      alertPoster = null,
      prefsSaver = null,
      providerConnector = null,
      profileDeleter = null,
      profileSaver = null,
      trayInitializer = null,
      notificationClient = null,
      notificationPolicy = null,
      refreshRecovery = null,
      firstRunSession = null,
      updateChecker = null,
      cliUpdater = null,
      cliVersionReader = null,
      portableDesktopSkewFinder = null,
      leaseStore = const FileRouteLeaseStore();

  /// Builds a deterministic dashboard without desktop plugin or preference
  /// side effects. This exercises the production widget tree while keeping
  /// automated tests isolated from the user's host and account state.
  @visibleForTesting
  const Dashboard.test({
    super.key,
    required this.prefs,
    bool demoMode = true,
    this.initialAnalytics = false,
    this.collector,
    this.analyticsJobStarter,
    this.analyticsDeadline = const Duration(seconds: 30),
    this.testProfiles,
    this.alertPoster,
    this.prefsSaver,
    this.providerConnector,
    this.profileDeleter,
    this.profileSaver,
    this.trayInitializer,
    this.notificationClient,
    this.notificationPolicy,
    this.refreshRecovery,
    this.firstRunSession,
    this.updateChecker,
    this.cliUpdater,
    this.cliVersionReader,
    this.portableDesktopSkewFinder,
    this.leaseStore = const NoopRouteLeaseStore(),
    this.startupStorageWarning,
  }) : _hostIntegration = false,
       _demoModeOverride = demoMode,
       assert(
         demoMode || collector != null,
         'A non-demo test dashboard requires an injected collector.',
       );

  @visibleForTesting
  static void dismissFirstRunPromptForCloseIn(State<StatefulWidget> state) {
    if (state is! _DashboardState) {
      throw ArgumentError.value(state, 'state', 'dashboard state required');
    }
    state.dismissFirstRunPromptForClose();
  }

  @override
  State<Dashboard> createState() => _DashboardState();
}

class _DashboardState extends State<Dashboard>
    with WindowListener, TrayListener, ScreenListener {
  List<ProviderQuota> _data = const [];
  List<ProviderQuota> _setupData = const [];
  bool _loading = true;
  late bool _compact = widget.prefs.compact;
  late Cadence _cadence = widget.prefs.cadence;
  late bool _alwaysOnTop = widget.prefs.alwaysOnTop;
  late bool _showInTaskbar = widget.prefs.showInTaskbar;
  late bool _enableNotifications = widget.prefs.enableNotifications;
  late bool _showAccounts = widget.prefs.showAccounts;
  late bool _setupDone = widget.prefs.setupDone;
  late bool _setupDismissed = widget.prefs.setupDismissed;
  late TextSize _textSize = widget.prefs.textSize;
  late String? _webhookUrl = widget.prefs.webhookUrl;
  late bool _webhookAllowExternal = widget.prefs.webhookAllowExternal;
  late List<QuotaProfile> _profiles;
  late QuotaProfile _activeProfile;
  late Set<String> _defaultHidden;
  late ProviderSort _defaultSort;

  /// Providers currently in a red alert state, so a steady spent window is
  /// alerted once on the crossing and re-armed only after it recovers. Mirrors
  /// the edge-trigger state `quotabot watch` keeps. Not reset on a profile
  /// change: the alert engine already drops providers that leave the visible
  /// set and fires for newly-visible red ones, so clearing it here would
  /// re-fire a still-red provider that was already alerted.
  Set<String> _armed = {};
  Completer<void>? _alertCheckFlight;
  bool _alertCheckPending = false;
  bool _isRefreshing = false;
  Future<void>? _refreshInFlight;
  DesktopCollectionWorker? _collectionWorker;
  bool _collectionClosing = false;
  bool _firstRunReviewOpen = false;
  late final FirstRunSession _firstRunSession;
  late final DesktopNotificationClient? _notificationClient;
  late final DesktopAnalyticsScheduler? _analyticsScheduler;
  late final DesktopRefreshRecovery _refreshRecovery;
  DesktopAnalyticsState _analyticsState = DesktopAnalyticsState.ready;
  int _quotaRevision = 0;
  final FocusNode _routeExplanationFocusNode = FocusNode(
    debugLabel: 'Route explanation',
  );
  int _failStreak = 0; // consecutive refreshes with no live data at all
  int _throttleStreak = 0; // consecutive refreshes with a throttled provider
  late Set<String> _hidden;
  late ProviderSort _sort;
  Map<String, List<ProviderQuota>> _history = {};
  Map<String, Insights> _insights = {};
  Map<String, List<List<double?>>> _heatmaps = {};
  Map<String, List<HeadroomBucket>> _buckets = {};
  Map<String, BurnStat> _burnStats = {};
  List<AnalyticsStorageNotice> _analyticsStorageNotices = const [];
  List<AnalyticsStorageIncident> _analyticsStorageIncidents = const [];
  bool _analyticsIncidentInventoryPartial = false;
  Set<String> _analyticsIncidentUncertainProviders = const {};
  bool _analyticsIncidentGlobalUncertainty = false;
  RoutedRequestSummary _routeSummary = emptyRoutedRequestSummary;
  String? _lastRefreshError;
  String? _lastWebhookDeliveryStatus;
  bool? _lastWebhookDeliveryFailed;
  bool _notificationDeliveryFailed = false;
  bool _trayUnavailable = false;
  late String? _settingsStorageWarning = widget.startupStorageWarning;
  String? _profileStorageWarning;
  String? _themeNotice;
  String? get _preferenceStorageWarning =>
      _profileStorageWarning ?? _settingsStorageWarning;
  final Set<String> _expanded = {}; // providers whose insights panel is open
  bool _overflowing = false; // content taller than the capped window (scrolls)
  // Analytics renders as a body inside this dashboard (same header, same
  // menu), never as a separate route, so the chrome stays consistent.
  late bool _showingAnalytics = widget.initialAnalytics;
  FleetRange _analyticsRange = FleetRange.now;
  // Providers currently notified about an available redeemable reset. Edge
  // triggered: fire once when a reset appears, re-arm only after it is gone, so
  // an available reset does not re-notify every poll.
  final Set<String> _resetArmed = <String>{};
  late final Map<int, int> _handledResetReminders = {
    ...widget.prefs.handledResetReminders,
  };
  Offset? _windowPos;
  DateTime _updated = DateTime.now();
  Timer? _refreshTimer;
  Timer? _tick;
  Timer? _windowMovePersistTimer;
  int _windowMoveRevision = 0;
  int _windowGeometryRevision = 0;
  bool _windowVisible = true;
  final GlobalKey _contentKey = GlobalKey();
  final ScrollController _scroll = ScrollController();

  List<ProviderQuota> get _profiledData =>
      applyProfile(_data, profileWithoutUiPrefs(_activeProfile));

  List<ProviderQuota> get _visible =>
      _profiledData.where((q) => !hiddenTargetsQuota(_hidden, q)).toList();

  List<AnalyticsStorageIncident> get _visibleAnalyticsStorageIncidents {
    return analyticsIncidentsForView(
      _analyticsStorageIncidents,
      _activeProfile,
      _hidden,
    );
  }

  bool get _analyticsIncidentPartialVisible => analyticsIncidentPartialForView(
    _analyticsIncidentInventoryPartial,
    _analyticsIncidentUncertainProviders,
    _analyticsIncidentGlobalUncertainty,
    _activeProfile,
    _hidden,
  );

  /// Display order, respecting user sort preference. Used for both compact
  /// icons and expanded cards. Computed fresh so headroom sorts stay current.
  List<ProviderQuota> get _displayed => orderProvidersForDisplay(
    _visible,
    _sort,
    DateTime.now().millisecondsSinceEpoch ~/ 1000,
  );

  List<String> get _activeProfileLegacyCredentialFilterProviders {
    final providers = <String>{};
    for (final entry in _activeProfile.accounts.entries) {
      if (entry.value.any(
        (account) => isLegacyCredentialProfileAccountFilter(entry.key, account),
      )) {
        providers.add(entry.key.trim().toLowerCase());
      }
    }
    return providers.toList()..sort();
  }

  Map<String, int> _providerCounts(Iterable<ProviderQuota> data) {
    final counts = <String, int>{};
    for (final q in data) {
      counts[q.provider] = (counts[q.provider] ?? 0) + 1;
    }
    return counts;
  }

  bool _shouldShowAccount(ProviderQuota q, Map<String, int> counts) =>
      _showAccounts && quotaShouldShowAccountLabel(q, counts);

  List<ProviderQuota> get _menuProviders {
    final seen = <String>{};
    final out = <ProviderQuota>[];
    final counts = _providerCounts(_profiledData);
    for (final q in _profiledData) {
      final target = _menuVisibilityTarget(q, counts);
      if (seen.add(target)) out.add(q);
    }
    return out;
  }

  String _menuVisibilityTarget(ProviderQuota quota, Map<String, int> counts) =>
      _showAccounts ? quotaHideTarget(quota, counts) : quota.provider;

  bool _menuProviderVisible(ProviderQuota quota) => _showAccounts
      ? !hiddenTargetsQuota(_hidden, quota)
      : _profiledData
            .where((candidate) => candidate.provider == quota.provider)
            .any((candidate) => !hiddenTargetsQuota(_hidden, candidate));

  List<QuotaProfile> _loadProfiles() {
    if (!widget._hostIntegration) {
      return widget.testProfiles ?? [QuotaProfile.defaultProfile()];
    }
    final loaded = listProfiles();
    return loaded.isEmpty ? [QuotaProfile.defaultProfile()] : loaded;
  }

  QuotaProfile _profileByName(String name) {
    final normalized = normalizeProfileName(name) ?? defaultProfileName;
    for (final profile in _profiles) {
      if (profile.name == normalized) return profile;
    }
    return _profiles.firstWhere(
      (profile) => profile.name == defaultProfileName,
      orElse: QuotaProfile.defaultProfile,
    );
  }

  void _upsertProfile(QuotaProfile profile) {
    final index = _profiles.indexWhere((item) => item.name == profile.name);
    if (index < 0) {
      _profiles = [..._profiles, profile];
    } else {
      _profiles = [..._profiles]..[index] = profile;
    }
  }

  bool _profileFileExists(String name) {
    if (!widget._hostIntegration) return false;
    try {
      return profileFile(name).existsSync();
    } catch (_) {
      return false;
    }
  }

  QuotaProfile _withSavedTheme(QuotaProfile profile) {
    if (profile.theme != null && profile.theme!.trim().isNotEmpty) {
      return profile;
    }
    final spec = appThemeSpec.value;
    if (spec == appThemeSystem) return profile;
    return QuotaProfile(
      name: profile.name,
      providers: profile.providers,
      accounts: profile.accounts,
      hiddenProviders: profile.hiddenProviders,
      routingPolicy: profile.routingPolicy,
      preferenceOrder: profile.preferenceOrder,
      theme: spec,
      sort: profile.sort,
    );
  }

  void _refreshUserThemes() {
    if (!widget._hostIntegration) return;
    try {
      final store = UserThemeStore(quotabotDir('themes'));
      final loads = store.readAll();
      replaceUserThemes([
        for (final load in loads)
          if (load.result.theme != null) load.result.theme!,
      ]);
      final refusal = loads
          .map((load) => load.result.refusal)
          .whereType<String>()
          .where((line) => line.trim().isNotEmpty)
          .firstOrNull;
      _themeNotice = refusal == null
          ? null
          : themeRefusalNotice(refusal, appThemeSpec.value);
    } catch (_) {}
  }

  /// Profile load runs from [initState], while the app theme listener is still
  /// building. A synchronous write there marks that listener dirty mid-frame.
  void _assignAppThemeSpec(String resolved) {
    if (appThemeSpec.value == resolved) return;
    final phase = WidgetsBinding.instance.schedulerPhase;
    final building =
        phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks;
    if (!building) {
      appThemeSpec.value = resolved;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || appThemeSpec.value == resolved) return;
      appThemeSpec.value = resolved;
    });
  }

  void _applyProfileUiState(QuotaProfile profile) {
    final resolved = themeSpecForProfile(
      profile.theme,
      persisted: _profileFileExists(profile.name),
    );
    if (!themeSpecAvailable(resolved)) {
      _themeNotice = themeRefusalNotice(
        'Theme "$resolved" not loaded: theme is not installed.',
        appThemeSpec.value,
      );
    } else {
      _assignAppThemeSpec(resolved);
    }
    if (profile.name == defaultProfileName) {
      _hidden = {..._defaultHidden};
      _sort = _defaultSort;
      return;
    }
    _hidden = {...profile.hiddenProviders};
    _sort = sortFromProfile(profile);
  }

  void _syncDurableHiddenFromHost() {
    if (!widget._hostIntegration) return;
    try {
      final stored =
          loadProfile(defaultProfileName) ?? QuotaProfile.defaultProfile();
      final union = loadDurableHiddenTargets();
      final prefsHidden = loadDesktopPrefsHiddenTargets();
      _defaultHidden = union;
      if (_activeProfile.name == defaultProfileName) {
        _hidden = {...union};
      }
      final profileDiffers =
          union.length != stored.hiddenProviders.length ||
          !union.containsAll(stored.hiddenProviders);
      final prefsDiffers =
          union.length != prefsHidden.length || !union.containsAll(prefsHidden);
      if (profileDiffers || prefsDiffers) {
        saveDurableHiddenTargets(union, base: _withSavedTheme(stored));
      }
    } catch (_) {}
  }

  bool _saveActiveProfileUiState() {
    if (_activeProfile.name == defaultProfileName) {
      _defaultHidden = {..._hidden};
      _defaultSort = _sort;
      _setProfileStorageWarning(null);
      if (widget._hostIntegration) {
        try {
          final stored =
              loadProfile(defaultProfileName) ?? QuotaProfile.defaultProfile();
          saveDurableHiddenTargets(_hidden, base: _withSavedTheme(stored));
        } catch (_) {}
      }
      return true;
    }
    final updated = profileWithUiPrefs(
      _activeProfile,
      hiddenProviders: _hidden,
      sort: _sort,
    );
    try {
      final saver = widget.profileSaver;
      if (saver != null) {
        saver(updated);
      } else if (widget._hostIntegration) {
        saveProfile(updated);
      }
    } catch (_) {
      _setProfileStorageWarning(
        'Profile changes not saved (storage unavailable)',
      );
      return false;
    }
    _activeProfile = updated;
    _upsertProfile(updated);
    _setProfileStorageWarning(null);
    return true;
  }

  @override
  void initState() {
    super.initState();
    _refreshRecovery =
        widget.refreshRecovery ??
        DesktopRefreshRecovery(
          screenshotCapture:
              _shotsMode || Platform.environment['QUOTABOT_SHOT'] == '1',
          readinessProbe: _desktopReadiness.enabled,
        );
    _firstRunSession =
        widget.firstRunSession ??
        (widget._hostIntegration ? _processFirstRunSession : FirstRunSession());
    _notificationClient =
        (widget.notificationPolicy ?? _desktopNotificationPolicy)
            .allowPlatformAccess
        ? widget.notificationClient ??
              (widget._hostIntegration ? _desktopNotificationClient : null)
        : null;
    final analyticsStarter =
        widget.analyticsJobStarter ??
        (widget._hostIntegration ? IsolateDesktopAnalyticsJob.new : null);
    _analyticsScheduler = analyticsStarter == null
        ? null
        : DesktopAnalyticsScheduler(
            start: analyticsStarter,
            onUpdate: _applyAnalytics,
            deadline: widget.analyticsDeadline,
          );
    _defaultHidden = widget._hostIntegration
        ? loadDurableHiddenTargets()
        : {...widget.prefs.hidden};
    _defaultSort = widget.prefs.sort;
    _profiles = _loadProfiles();
    _activeProfile = _profileByName(widget.prefs.activeProfile);
    _applyProfileUiState(_activeProfile);
    _refreshUserThemes();
    _syncDurableHiddenFromHost();
    _windowPos = widget.prefs.windowX == null || widget.prefs.windowY == null
        ? null
        : Offset(widget.prefs.windowX!, widget.prefs.windowY!);
    if (widget._hostIntegration) {
      windowManager.addListener(this);
      trayManager.addListener(this);
      screenRetriever.addListener(this);
      unawaited(windowManager.setAlwaysOnTop(_alwaysOnTop));
      unawaited(windowManager.setSkipTaskbar(!_showInTaskbar));
      unawaited(
        windowManager.setMinimumSize(
          desktopMinimumWindowSize(compact: _compact),
        ),
      );
      unawaited(
        _nativeWindowReady.future.then((_) {
          if (mounted) _applySize();
        }),
      );
    }
    if (widget._hostIntegration || widget.trayInitializer != null) {
      unawaited(_initTray());
    }
    if (!_enableNotifications && _notificationClient != null) {
      unawaited(_checkAndNotify());
    }
    _refresh();
    if (_shotsMode) unawaited(_exportShots());
    // Repaint periodically so the age label and reset countdowns stay current.
    // Thirty seconds is plenty when the labels are in minutes, and avoids the
    // distraction of a per-second ticking clock.
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      final paused = _refreshRecovery.observeDisplayTick();
      if (mounted && _windowVisible) {
        if (paused) _refreshOnReturn();
        setState(() {});
      }
    });
  }

  /// Captures the current route under [_shotBoundaryKey] to a PNG. Used only by
  /// screenshot mode. The render object is read synchronously (callers settle the
  /// frame with a delay first), so no BuildContext crosses an async gap.
  Future<void> _captureBoundary(String filename, [GlobalKey? key]) async {
    final boundary =
        (key ?? _shotBoundaryKey).currentContext?.findRenderObject()
            as RenderRepaintBoundary?;
    if (boundary == null) return;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) return;
    final dir = Platform.environment['QUOTABOT_SHOTS_DIR'] ?? '.';
    File('$dir/$filename').writeAsBytesSync(data.buffer.asUint8List());
  }

  Future<void> _setShotCompact(bool value) async {
    if (_compact != value) {
      setState(() => _compact = value);
    }
    if (widget._hostIntegration) {
      try {
        await windowManager.setMinimumSize(
          desktopMinimumWindowSize(compact: value),
        );
      } catch (_) {}
    }
    // Reconcile the first expanded capture too. Screenshot mode starts expanded,
    // so limiting this call to state changes captured the estimate-sized frame
    // before rendered content could establish the final window height.
    _applySize();
    await Future<void>.delayed(const Duration(milliseconds: 650));
    await WidgetsBinding.instance.endOfFrame;
  }

  /// Loads demo data (via [_demoMode]), captures the widget then the analytics
  /// view, and exits. Reuses the real widgets so the README images stay faithful.
  Future<void> _exportShots() async {
    // The window show is gated behind windowManager.waitUntilReadyToShow, so wait
    // out that plus the first real paint before the first capture.
    await Future<void>.delayed(const Duration(seconds: 2));
    await WidgetsBinding.instance.endOfFrame;
    await _setShotCompact(false);
    await _captureBoundary('screenshot-widget.png');
    if (_gifFramesMode) {
      await _captureBoundary('demo-01-widget-expanded.png');
      await _setShotCompact(true);
      await _captureBoundary('demo-02-widget-collapsed.png');
      await _setShotCompact(false);
      await _captureBoundary('demo-03-widget-expanded.png');
    }
    _showFleet(initialRange: FleetRange.quarter);
    await Future<void>.delayed(
      const Duration(milliseconds: 1400),
    ); // route + charts
    await WidgetsBinding.instance.endOfFrame;
    await _captureBoundary('screenshot-analytics.png');
    if (_gifFramesMode) {
      await _captureBoundary('demo-04-analytics-90d.png');
    }
    _showTerminal(_demoTopFrame());
    await Future<void>.delayed(const Duration(milliseconds: 700));
    await WidgetsBinding.instance.endOfFrame;
    await _captureBoundary('screenshot-top.png', _termShotKey);
    if (_gifFramesMode) {
      await _captureBoundary('demo-05-top.png', _termShotKey);
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    exit(0);
  }

  /// Renders the `quotabot top` view over the demo fleet to ANSI lines, for the
  /// terminal screenshot. Truecolor so the gradient meters show.
  List<String> _demoTopFrame() {
    final now = nowEpoch();
    final demo = cli_demo.demoProviders(now);
    return renderTopFrame(
      providers: demo,
      suggestion: decide(
        demo,
        now,
        context: providerRouteDecisionContext(
          demo,
          now,
          burnStatsByProvider: cli_demo.demoBurnStats(),
          catalog: kModelCatalog,
        ),
      ).route,
      now: now,
      // Wide enough that the meters stay generous with the forecast column held
      // back, matching a typical 80-120 column terminal.
      width: 84,
      color: true,
      clock: '11:43:07',
      depth: ColorDepth.truecolor,
    );
  }

  /// Pushes a terminal panel showing [lines], wrapped in a boundary the exporter
  /// captures. A horizontal scroll view gives the panel unbounded width so the
  /// capture takes the frame's natural size instead of clipping to the (portrait)
  /// window. Screenshot mode only.
  void _showTerminal(List<String> lines) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          backgroundColor: AppChromeTheme.of(context).scaffold,
          body: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: RepaintBoundary(
              key: _termShotKey,
              child: TerminalShot(ansiLines: lines),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _collectionClosing = true;
    unawaited(_collectionWorker?.close());
    _windowGeometryRevision++;
    _analyticsScheduler?.dispose();
    if (widget._hostIntegration) {
      windowManager.removeListener(this);
      trayManager.removeListener(this);
      screenRetriever.removeListener(this);
    }
    _refreshTimer?.cancel();
    _tick?.cancel();
    _windowMovePersistTimer?.cancel();
    _scroll.dispose();
    _routeExplanationFocusNode.dispose();
    super.dispose();
  }

  @override
  void onWindowMoved() async {
    final revision = ++_windowMoveRevision;
    final position = await windowManager.getPosition();
    if (!mounted || revision != _windowMoveRevision) return;
    _windowPos = position;
    _windowMovePersistTimer?.cancel();
    _windowMovePersistTimer = Timer(const Duration(milliseconds: 250), () {
      unawaited(_persistPrefs());
    });
  }

  @override
  void onScreenEvent(String eventName) {
    unawaited(_reconcileWindowGeometry());
  }

  Future<void> _reconcileWindowGeometry() async {
    try {
      final position = await windowManager.getPosition();
      final size = await windowManager.getSize();
      final workAreas = await desktopWorkAreas();
      if (!mounted || workAreas.isEmpty) return;
      final restored = restoredWindowPosition(
        savedPosition: position,
        windowSize: size,
        workAreas: workAreas,
      );
      if (restored != null && restored != position) {
        _windowMoveRevision++;
        _windowMovePersistTimer?.cancel();
        await windowManager.setPosition(restored);
        if (!mounted) return;
        _windowPos = restored;
        unawaited(_persistPrefs());
      }
      _applySize();
    } catch (_) {
      // Display discovery is optional. Keep the current reachable window when
      // the platform cannot provide updated monitor geometry.
    }
  }

  // System tray: keep quotabot one click away, and let the window close to the
  // tray instead of quitting so it can sit quietly in the background. The tray
  // menu is the way back and the only place that truly quits.
  Future<void> _initTray() async {
    try {
      final injectedInitializer = widget.trayInitializer;
      if (injectedInitializer != null) {
        await injectedInitializer();
      } else {
        await trayManager.setIcon(
          Platform.isWindows ? 'assets/tray_icon.ico' : 'assets/tray_icon.png',
        );
        // tray_manager 0.5.3 does not implement setToolTip on Linux. Calling
        // the unsupported method aborts the rest of tray initialization there.
        if (!Platform.isLinux) {
          await trayManager.setToolTip('quotabot');
        }
        await trayManager.setContextMenu(
          Menu(
            items: [
              MenuItem(key: 'show', label: 'Show quotabot'),
              MenuItem(key: 'refresh', label: 'Refresh now'),
              MenuItem(key: 'analytics', label: 'Quota analytics'),
              MenuItem(key: 'settings', label: 'Settings'),
              MenuItem.separator(),
              MenuItem(key: 'quit', label: 'Quit'),
            ],
          ),
        );
        if (_desktopReadiness.enabled && Platform.isMacOS) {
          final bounds = await trayManager.getBounds();
          if (bounds == null || bounds.isEmpty) {
            throw StateError('Native tray bounds are unavailable.');
          }
        }
        // Only now that the tray exists do we redirect close to hide:
        // otherwise a platform without a tray would have no way to reopen a
        // hidden window.
        await windowManager.setPreventClose(true);
      }
      _desktopReadiness.recordTrayReady(true);
    } catch (_) {
      // No tray on this platform/session; the window keeps normal close-to-quit.
      _desktopReadiness.recordTrayReady(false);
      if (widget._hostIntegration) {
        stderr.writeln('quotabot: $trayUnavailableMessage');
      }
      if (mounted && !_trayUnavailable) {
        setState(() => _trayUnavailable = true);
        _applySize();
      }
    }
  }

  Future<void> _showWindow() async {
    _windowVisible = true;
    await windowManager.show();
    await windowManager.focus();
    if (mounted) {
      _refreshOnReturn();
      setState(() {});
    }
  }

  Future<void> _quit() async {
    if (_collectionClosing) return;
    _collectionClosing = true;
    _refreshTimer?.cancel();
    _windowMoveRevision++;
    _windowMovePersistTimer?.cancel();
    _analyticsScheduler?.dispose();
    await _singleInstance.dispose();
    await _persistPrefs();
    await Prefs.flush();
    await waitForDesktopCollectionBeforeExit(
      _collectionWorker?.close(),
      exitProcess: () => exit(0),
    );
    try {
      await windowManager.setPreventClose(false);
    } catch (_) {}
    try {
      await trayManager.destroy();
    } catch (_) {}
    try {
      await windowManager.destroy();
    } catch (_) {
      exit(0);
    }
  }

  @override
  void onTrayIconMouseDown() => unawaited(_showWindow());

  @override
  void onTrayIconRightMouseDown() => unawaited(trayManager.popUpContextMenu());

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        unawaited(_showWindow());
      case 'refresh':
        unawaited(_showWindow());
        _refresh();
      case 'analytics':
        unawaited(_showWindow());
        _showFleet();
      case 'settings':
        unawaited(_openTraySettings());
      case 'quit':
        unawaited(_quit());
    }
  }

  @override
  void onWindowClose() {
    // Closing hides to the tray (see [_initTray]); Quit lives in the tray menu.
    // A first-run prompt that is still open goes with the window and stays
    // dismissed, so the next show does not ask again.
    _windowVisible = false;
    dismissFirstRunPromptForClose();
    unawaited(windowManager.hide());
  }

  @visibleForTesting
  void dismissFirstRunPromptForClose() {
    if (!_firstRunReviewOpen || _setupDone || _setupDismissed || !mounted) {
      return;
    }
    final navigator = Navigator.of(context, rootNavigator: true);
    if (navigator.canPop()) {
      navigator.pop(const FirstRunResult.skipped());
    }
  }

  @override
  void onWindowMinimize() {
    _windowVisible = false;
  }

  @override
  void onWindowRestore() {
    _windowVisible = true;
    if (mounted) setState(() {});
  }

  @override
  void onWindowEvent(String eventName) {
    // Track visibility from the events the platform actually emits rather than
    // only from the paths this class controls. Showing a hidden window - the
    // single-instance doorbell calls windowManager.show() directly - emits
    // 'show', never 'restore', so relying on onWindowRestore alone left the flag
    // stuck false on a fully visible window and suppressed the periodic tick
    // that refreshes capture ages and reset countdowns.
    final visible = switch (eventName) {
      'show' || 'restore' || 'maximize' || 'focus' => true,
      'hide' || 'minimize' => false,
      _ => null,
    };
    if (!mounted || visible == null) return;
    // A visible window can regain focus without a visibility transition.
    // Check these events before the repaint-only early return.
    if (eventName == 'show' || eventName == 'restore' || eventName == 'focus') {
      _refreshOnReturn();
    }
    if (visible == _windowVisible) return;
    _windowVisible = visible;
    if (visible && mounted) setState(() {});
  }

  Future<bool> _persistPrefs({bool saveProfileUiState = false}) async {
    if (!widget._hostIntegration && widget.prefsSaver == null) {
      return !saveProfileUiState || _saveActiveProfileUiState();
    }
    final profileSaved = !saveProfileUiState || _saveActiveProfileUiState();
    final next = Prefs(
      hidden: _defaultHidden,
      compact: _compact,
      cadence: _cadence,
      alwaysOnTop: _alwaysOnTop,
      showInTaskbar: _showInTaskbar,
      enableNotifications: _enableNotifications,
      sort: _defaultSort,
      activeProfile: _activeProfile.name,
      textSize: _textSize,
      showAccounts: _showAccounts,
      handledResetReminders: {..._handledResetReminders},
      webhookUrl: _webhookUrl,
      webhookAllowExternal: _webhookAllowExternal,
      setupDone: _setupDone,
      setupDismissed: _setupDismissed,
      windowX: _windowPos?.dx,
      windowY: _windowPos?.dy,
    );
    try {
      await (widget.prefsSaver?.call(next) ?? next.save());
      _setPreferenceStorageWarning(null);
      return profileSaved;
    } catch (_) {
      _setPreferenceStorageWarning('Settings not saved (storage unavailable)');
      return false;
    }
  }

  void _setPreferenceStorageWarning(String? warning) {
    if (!mounted || _settingsStorageWarning == warning) return;
    setState(() => _settingsStorageWarning = warning);
    if (warning != null && widget._hostIntegration) {
      stderr.writeln(
        'quotabot: settings were not saved because secure storage is '
        'unavailable',
      );
    }
    _applySize();
  }

  void _setProfileStorageWarning(String? warning) {
    if (!mounted || _profileStorageWarning == warning) return;
    setState(() => _profileStorageWarning = warning);
    if (warning != null && widget._hostIntegration) {
      stderr.writeln(
        'quotabot: profile changes were not saved because secure storage is '
        'unavailable',
      );
    }
    _applySize();
  }

  /// Collects provider quota, off the UI isolate in production so the
  /// synchronous parts of a collect (SQLite reads, protobuf decode, JSON
  /// parsing) do not block the main isolate and stall the loading animation.
  ///
  /// The reusable worker retains ownership of requests beyond a fleet timeout.
  /// Test injection bypasses the worker; an unknown production worker failure
  /// never starts an overlapping fallback collection in the UI isolate.
  Future<List<ProviderQuota>> _collectProviders() {
    if (widget.collector != null) return widget.collector!();
    if (_collectionWorker?.hasExitedAfterFailure ?? false) {
      _collectionWorker = null;
    }
    return (_collectionWorker ??= DesktopCollectionWorker()).collect();
  }

  String? get _analyticsStatusLine {
    if (_analyticsScheduler == null || _loading) return null;
    return switch (_analyticsState) {
      DesktopAnalyticsState.pending => 'Recent usage checks pending',
      DesktopAnalyticsState.unavailable => 'Recent usage checks unavailable',
      DesktopAnalyticsState.ready => null,
    };
  }

  String? get _analyticsAdviceNote => _analyticsStatusLine == null
      ? null
      : 'Advice uses the displayed quota and active reservations. '
            'Recent usage and connection history adjustments are '
            '${_analyticsState == DesktopAnalyticsState.pending ? 'pending' : 'unavailable'}.';

  String _qualifiedRouteDetail(String detail) {
    final note = _analyticsAdviceNote;
    return note == null ? detail : '$note\n$detail';
  }

  void _clearAnalytics(DesktopAnalyticsState state) {
    _analyticsState = state;
    _history = {};
    _insights = {};
    _heatmaps = {};
    _buckets = {};
    _burnStats = {};
    _routeSummary = emptyRoutedRequestSummary;
    _analyticsStorageNotices = const [];
    _analyticsStorageIncidents = const [];
    _analyticsIncidentInventoryPartial = false;
    _analyticsIncidentUncertainProviders = const {};
    _analyticsIncidentGlobalUncertainty = false;
  }

  void _applyAnalytics(
    DesktopAnalyticsRequest request,
    DesktopAnalyticsState state,
    DesktopAnalyticsData? data,
  ) {
    if (!mounted || request.revision != _quotaRevision) return;
    setState(() {
      _analyticsState = state;
      if (data == null || state != DesktopAnalyticsState.ready) return;
      _history = data.history;
      _insights = data.insights;
      _heatmaps = data.heatmaps;
      _buckets = data.buckets;
      _burnStats = data.burnStats;
      _routeSummary = data.routedRequests;
      _analyticsStorageNotices = data.notices;
      _analyticsStorageIncidents = [
        for (final incident in data.inventory.incidents)
          if (!incident.exactAccountInSnapshot) incident,
      ];
      _analyticsIncidentInventoryPartial = data.inventory.state == 'partial';
      _analyticsIncidentUncertainProviders = data.inventory.uncertainProviders;
      _analyticsIncidentGlobalUncertainty = data.inventory.globalUncertainty;
    });
    // Advisory completion never changes the quota, profile, checked time, or
    // refresh button. The current profile derives its own view of these maps.
    _applySize();
  }

  void _queueAnalytics(List<ProviderQuota> active, int now) {
    final scheduler = _analyticsScheduler;
    if (scheduler == null) return;
    final accountCounts = distinctProviderAccountCounts(active);
    scheduler.submit(
      DesktopAnalyticsRequest(
        revision: _quotaRevision,
        targets: [
          for (final quota in active)
            DesktopAnalyticsTarget(
              quota: quota,
              displayKey: quotaDisplayKey(quota),
              fallbackToProvider: accountCounts[quota.provider] == 1,
            ),
        ],
        now: now,
        timeZoneOffset: DateTime.now().timeZoneOffset,
      ),
    );
  }

  Future<void> _refresh() {
    if (_collectionClosing) return Future.value();
    final inFlight = _refreshInFlight;
    if (inFlight != null) return inFlight;

    late final Future<void> tracked;
    tracked = _performRefresh().whenComplete(() {
      if (identical(_refreshInFlight, tracked)) {
        _refreshInFlight = null;
      }
    });
    _refreshInFlight = tracked;
    return tracked;
  }

  void _refreshOnReturn() {
    if (!mounted ||
        _loading ||
        _refreshInFlight != null ||
        (widget._demoModeOverride ?? _demoMode)) {
      return;
    }
    // Reuse the actual scheduled due time while the collector is backing off.
    // Manual refresh and the existing timer retain their current behavior.
    final guardedProviders = widget._hostIntegration
        ? providersWithMetadataUsageCooldowns()
        : const <String>{};
    final backingOff =
        _failStreak > 0 ||
        _data.any(
          (quota) => needsFleetReadBackoff(
            quota,
            providersWithUsageCooldowns: guardedProviders,
          ),
        );
    if (_refreshRecovery.shouldRefreshOnReturn(backingOff: backingOff)) {
      unawaited(_refresh());
    }
  }

  Future<void> _performRefresh() async {
    if (widget._demoModeOverride ?? _demoMode) {
      _loadDemo();
      return;
    }
    setState(() => _isRefreshing = true);
    try {
      // Keep the existing fleet deadline and collector coalescing. Advisory
      // history work runs separately and cannot hold this future open.
      // Leave room for a real slow fleet: provider deadlines plus synchronous
      // owner-only file hardening on Windows can take tens of seconds.
      final results = await _collectProviders().timeout(
        const Duration(seconds: 180),
      );
      if (!mounted) return;
      final active = widget._hostIntegration
          ? visibleProviderRows(results, detectInstalledAgenticTools())
          : results;
      final setupRows = providerSetupRows(results);
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final anyLive = hasSuccessfulRefreshEvidence(active, nowSec);
      // Nothing configured is a setup state, not a read failure. Keep polling
      // so a provider connected outside the app becomes visible automatically.
      final anyConfigured = active.any(
        (quota) => quota.windows.isNotEmpty || quota.stale || quota.isLocal,
      );
      _failStreak = anyLive || !anyConfigured ? 0 : _failStreak + 1;
      // One throttled provider can request back-off while the rest read fine.
      final anyThrottled = active.any(
        (q) =>
            q.pipeHealth == providerPipeHealthThrottled ||
            q.pipeHealth == providerPipeHealthDegraded,
      );
      _throttleStreak = anyThrottled ? _throttleStreak + 1 : 0;

      // Read the current profile after collection, with no intervening await.
      // Analytics completion never restores a captured profile selection.
      final profiles = _loadProfiles();
      final selectedProfile = _activeProfile.name;
      _quotaRevision++;
      // Rebuild whenever mounted, even while hidden: native visibility events
      // can be missed, and that must never strand the dashboard on an old frame.
      setState(() {
        _profiles = profiles;
        _activeProfile = _profileByName(selectedProfile);
        _applyProfileUiState(_activeProfile);
        _data = active;
        _setupData = setupRows;
        _loading = false;
        _updated = DateTime.now();
        _lastRefreshError = anyLive
            ? null
            : refreshNoCurrentDataMessage(hasRows: active.isNotEmpty);
        // Old burn/connection adjustments and charts belong to their earlier
        // snapshot. Keep the new quota visible while matching checks run.
        _clearAnalytics(
          _analyticsScheduler == null
              ? DesktopAnalyticsState.ready
              : DesktopAnalyticsState.pending,
        );
      });
      _queueAnalytics(active, nowSec);
      _maybeStartFirstRun();
      if (_notificationClient != null || widget.alertPoster != null) {
        unawaited(_checkAndNotify());
      }
      _applySize();
    } catch (error) {
      _failStreak += 1;
      if (mounted) {
        final message = refreshFailureMessage(
          error,
          hasPreviousData: _data.isNotEmpty,
        );
        _quotaRevision++;
        _analyticsScheduler?.invalidate();
        setState(() {
          _data = retainSnapshotAfterRefreshFailure(_data, note: message);
          _setupData = retainSnapshotAfterRefreshFailure(
            _setupData,
            note: message,
          );
          _loading = false;
          _updated = DateTime.now();
          _lastRefreshError = message;
          _clearAnalytics(DesktopAnalyticsState.unavailable);
        });
      }
    } finally {
      if (mounted && !_collectionClosing) {
        _refreshRecovery.recordCompletedAttempt();
        _scheduleNext();
        setState(() => _isRefreshing = false);
      }
    }
  }

  /// Populates the dashboard with synthetic demo data (QUOTABOT_DEMO=1) so the
  /// app can be previewed or screenshotted without touching real accounts.
  void _loadDemo() {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final tz = DateTime.now().timeZoneOffset;
    final buckets = demoBuckets();
    final demo = demoData();
    setState(() {
      if (_shotsMode) {
        _compact = false;
        _hidden = {};
        _sort = ProviderSort.defaultOrder;
        _expanded
          ..clear()
          ..addAll(demo.map(quotaDisplayKey));
      }
      _showAccounts = true; // show demo account labels in screenshots
      _data = demo;
      _setupData = providerSetupRows(demo);
      _loading = false;
      _updated = DateTime.now();
      _history = {};
      _heatmaps = {};
      _buckets = {};
      _burnStats = cli_demo.demoBurnStats();
      _analyticsStorageNotices = const [];
      _analyticsStorageIncidents = const [];
      _analyticsIncidentInventoryPartial = false;
      _analyticsIncidentUncertainProviders = const {};
      _analyticsIncidentGlobalUncertainty = false;
      _routeSummary = demoRoutedRequestSummary();
      final rawInsights = <String, Insights>{};
      for (final q in demo) {
        final b = buckets[q.provider];
        if (b == null) continue;
        final key = quotaDisplayKey(q);
        _buckets[key] = b;
        rawInsights[key] = Insights.from(b, nowSec, tzOffset: tz);
        _heatmaps[key] = smoothedWeekHourHeatmap(b, tzOffset: tz);
      }
      _insights = shrinkInsightsReliability(rawInsights);
    });
    _applySize();
    _scheduleNext(); // keep the "as of" label current even in demo mode
    if (Platform.environment['QUOTABOT_SHOT'] == '1') {
      Future.delayed(const Duration(milliseconds: 1500), () {
        if (mounted) _showFleet();
      });
    }
  }

  /// Adaptive polling keeps live balances current and confirms reset boundaries.
  /// Each covered provider enforces its own usage cooldown below this timer.
  void _scheduleNext() {
    _refreshTimer?.cancel();
    final seconds = _nextIntervalSeconds();
    _refreshRecovery.recordScheduleSeconds(seconds);
    _refreshTimer = RefreshTimer.seconds(seconds, _refresh);
  }

  int _nextIntervalSeconds() {
    // A fixed cadence still honors uncovered providers' explicit retry floor.
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return nextRefreshSeconds(
      _data,
      now,
      failStreak: _failStreak,
      throttleStreak: _throttleStreak,
      fixedIntervalSeconds: switch (_cadence) {
        Cadence.m15 => 15 * 60,
        Cadence.h1 => 3600,
        Cadence.smart => null,
      },
      providersWithUsageCooldowns: widget._hostIntegration
          ? providersWithMetadataUsageCooldowns()
          : const <String>{},
    );
  }

  /// Resize the window to hug the rendered content. A deterministic provider
  /// estimate covers the first frame; after layout, the scroll child's real
  /// height wins so wrapped diagnostics and recovery rows cannot be clipped.
  /// Content beyond the current display work area receives a bounded scrolling
  /// viewport instead.
  void _applySize() {
    if (!widget._hostIntegration) return;
    final revision = ++_windowGeometryRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || revision != _windowGeometryRevision) return;
      final maxH = _maxWindowHeight();
      if (_showingAnalytics) {
        Rect? currentBounds;
        try {
          currentBounds = await windowManager.getBounds();
        } catch (_) {}
        if (!mounted ||
            revision != _windowGeometryRevision ||
            !_showingAnalytics) {
          return;
        }
        final workAreas = await desktopWorkAreas();
        if (!mounted ||
            revision != _windowGeometryRevision ||
            !_showingAnalytics) {
          return;
        }
        final geometry = analyticsWindowGeometry(
          currentSize: currentBounds?.size ?? _expandedMinimumWindowSize,
          currentPosition: currentBounds?.topLeft ?? _windowPos,
          workAreas: workAreas,
          fallbackMaximumHeight: maxH,
        );
        try {
          final position = geometry.position;
          if (position == null) {
            await windowManager.setSize(geometry.size);
          } else {
            await windowManager.setBounds(position & geometry.size);
          }
          if (!mounted ||
              revision != _windowGeometryRevision ||
              !_showingAnalytics) {
            return;
          }
          if (position != null && position != _windowPos) {
            _windowPos = position;
            unawaited(_persistPrefs());
          }
        } catch (_) {}
        return;
      } else if (_compact) {
        final n = _displayed.length.clamp(1, _shotsMode ? 16 : 8);
        final counts = _providerCounts(_displayed);
        final needsAccountIdentity =
            _showAccounts && counts.values.any((count) => count > 1);
        final largeText = MediaQuery.textScalerOf(context).scale(10) > 14;
        final desiredWidth = compactDesiredWindowWidth(
          providerCount: n,
          needsAccountIdentity: needsAccountIdentity,
          largeText: largeText,
          shotsMode: _shotsMode,
        );
        Rect? currentBounds;
        try {
          currentBounds = await windowManager.getBounds();
        } catch (_) {}
        if (!mounted || revision != _windowGeometryRevision || !_compact) {
          return;
        }
        final workAreas = await desktopWorkAreas();
        if (!mounted || revision != _windowGeometryRevision || !_compact) {
          return;
        }
        final geometry = compactWindowGeometry(
          desiredSize: Size(desiredWidth, largeText ? 68 : 50),
          currentSize: currentBounds?.size ?? _compactMinimumWindowSize,
          currentPosition: currentBounds?.topLeft ?? _windowPos,
          workAreas: workAreas,
        );
        try {
          final position = geometry.position;
          if (position == null) {
            await windowManager.setSize(geometry.size);
          } else {
            await windowManager.setBounds(position & geometry.size);
          }
          if (!mounted || revision != _windowGeometryRevision || !_compact) {
            return;
          }
          if (position != null && position != _windowPos) {
            _windowPos = position;
            unawaited(_persistPrefs());
          }
        } catch (_) {}
        return;
      } else {
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        const w = 340.0;
        // Estimates tuned to the real rendered heights so the frameless window
        // hugs the content (no translucent dead space below it). The body
        // scrolls, so a small undershoot is caught rather than clipped.
        var h = 62.0; // header row and outer paddings
        if (_displayed.isEmpty) {
          h +=
              _activeProfileLegacyCredentialFilterProviders.isNotEmpty ||
                  _profiledData.isNotEmpty
              ? 72
              : 38;
        }
        for (final q in _displayed) {
          final key = quotaDisplayKey(q);
          final isExpanded = _expanded.contains(key);
          // The tight default hides the provenance line, spend caption, and
          // the "usually" line; Fable stays with the shared windows. Codex
          // Spark waits for the opened card.
          final glanceScoped = desktopScopedModelQuotas(q, now: now).length;
          final detailScoped = desktopDetailScopedModelQuotas(
            q,
            now: now,
          ).length;
          final rows =
              providerTileQuotaRowCount(q, now) +
              (isExpanded ? detailScoped - glanceScoped : 0);
          var card = 64.0 + rows * 14.0; // card chrome and data rows
          if (isExpanded && detailScoped > 0) {
            card += 18; // model-specific section heading
          }
          if (q.suspect != null && q.driftReason == null) card += 20;
          if (!q.isLocal &&
              q.hasWindows &&
              q.stale &&
              q.driftReason == null &&
              q.error?.isNotEmpty == true) {
            card += 20; // secondary live-read warning below retained quota
          }
          // Budget a truthful inline Connect row so the first frame before
          // measured sizing does not clip it.
          if (providerInlineConnectRowVisible(
            quota: q,
            hostIntegration: widget._hostIntegration,
            canConnect: _canConnectProvider(q.provider),
          )) {
            card += 28;
          }
          if (q.isLocal) {
            // Collapsed local cards keep loaded/ready plus free VRAM. Host
            // RAM, utilization, disk, and the Models control wait for expand.
            // Glance VRAM is one short line; expanded host facts can wrap.
            final glance = localRuntimeGlanceDetails(q).length;
            final extra = isExpanded
                ? localRuntimeExpandedDetails(q).length
                : 0;
            card += glance * 18 + extra * 28;
            if (isExpanded) card += 34;
          } else if (isExpanded) {
            card += q.details.length * 14;
          }
          if (isExpanded && (_history[key] ?? const []).isNotEmpty) {
            card += 20; // "usually ~X% free" line
          }
          // An expanded insights panel adds a sparkline, a couple of lines, and
          // (when there is enough data) a heatmap grid.
          if (_expanded.contains(key) && (_insights[key]?.samples ?? 0) > 0) {
            card += 96;
          }
          h += card;
        }
        h += (_displayed.length - 1).clamp(0, 20) * 8; // inter-card gaps
        final renderedHeight = _measuredContentHeight();
        Rect? currentBounds;
        try {
          currentBounds = await windowManager.getBounds();
        } catch (_) {}
        if (!mounted || revision != _windowGeometryRevision) return;
        final workAreas = await desktopWorkAreas();
        if (!mounted || revision != _windowGeometryRevision) return;
        final geometry = quotaWindowGeometry(
          width: w,
          estimatedContentHeight: h,
          renderedContentHeight: renderedHeight,
          currentSize: currentBounds?.size ?? _expandedMinimumWindowSize,
          currentPosition: currentBounds?.topLeft ?? _windowPos,
          workAreas: workAreas,
          fallbackMaximumHeight: maxH,
        );
        if (geometry.overflowing != _overflowing) {
          setState(() => _overflowing = geometry.overflowing);
        }
        try {
          final position = geometry.position;
          if (position == null) {
            await windowManager.setSize(geometry.size);
          } else {
            await windowManager.setBounds(position & geometry.size);
          }
          if (!mounted || revision != _windowGeometryRevision) return;
          if (position != null && position != _windowPos) {
            _windowPos = position;
            unawaited(_persistPrefs());
          }
        } catch (_) {}
        return;
      }
    });
  }

  /// True content height in Flutter logical pixels. The child of the vertical
  /// scroll view receives unbounded height, so its render box includes every
  /// provider even when the native window is shorter. Scroll metrics remain a
  /// fallback while the keyed render box is attaching.
  double? _measuredContentHeight() {
    final renderObject = _contentKey.currentContext?.findRenderObject();
    if (renderObject is RenderBox && renderObject.hasSize) {
      final height = renderObject.size.height;
      if (height.isFinite && height > 0) return height;
    }
    if (!_scroll.hasClients) return null;
    final pos = _scroll.position;
    if (!pos.hasViewportDimension) return null;
    return measuredOverflowContentHeight(
      viewportHeight: pos.viewportDimension,
      maxScrollExtent: pos.maxScrollExtent,
    );
  }

  /// Largest height we will give the window: the screen height (of the display
  /// the window is on) minus a margin for the taskbar. Beyond this the content
  /// scrolls rather than running off-screen. Falls back to a safe default if the
  /// display info is not available yet.
  double _maxWindowHeight() {
    try {
      final display = View.of(context).display;
      final screenH = display.size.height / display.devicePixelRatio;
      return (screenH - 80).clamp(200.0, 4000.0).toDouble();
    } catch (_) {
      return 900.0;
    }
  }

  void _toggleCompact() {
    setState(() {
      if (_showingAnalytics) {
        _showingAnalytics = false;
        _compact = true;
      } else {
        _compact = !_compact;
      }
    });
    if (widget._hostIntegration) {
      unawaited(
        windowManager.setMinimumSize(
          desktopMinimumWindowSize(compact: _compact),
        ),
      );
    }
    _applySize();
    unawaited(_persistPrefs());
  }

  void _toggleHidden(String target) {
    setState(() {
      if (!_hidden.remove(target)) _hidden.add(target);
    });
    _applySize();
    unawaited(_persistPrefs(saveProfileUiState: true));
  }

  void _toggleProviderHidden(String provider) {
    final quotas = _profiledData
        .where((quota) => quota.provider == provider)
        .toList(growable: false);
    final allHidden =
        quotas.isNotEmpty &&
        quotas.every((quota) => hiddenTargetsQuota(_hidden, quota));
    setState(() {
      _hidden.removeWhere(
        (target) => target == provider || target.startsWith('$provider|'),
      );
      if (!allHidden) _hidden.add(provider);
    });
    _applySize();
    unawaited(_persistPrefs(saveProfileUiState: true));
  }

  void _toggleQuotaHidden(ProviderQuota quota) {
    final counts = _providerCounts(_profiledData);
    final target = quotaHideTarget(quota, counts);
    setState(() {
      if (_hidden.contains(quota.provider) && target != quota.provider) {
        _hidden.remove(quota.provider);
        for (final other in _profiledData.where(
          (q) => q.provider == quota.provider && q != quota,
        )) {
          _hidden.add(quotaHideTarget(other, counts));
        }
        _hidden.remove(target);
      } else if (hiddenTargetsQuota(_hidden, quota)) {
        _hidden.remove(quota.provider);
        _hidden.remove(quotaHiddenTarget(quota));
      } else {
        _hidden.add(target);
      }
    });
    _applySize();
    unawaited(_persistPrefs(saveProfileUiState: true));
  }

  String _cardAccountSummary(ProviderQuota q) {
    if (q.isLocal) {
      final acct = q.account.trim();
      return acct.isEmpty || acct == 'default' ? 'Local runtime' : acct;
    }
    if (quotaHasSpecificAccount(q)) {
      return quotaAccountDisplayLabel(q.account);
    }
    return q.ok ? 'Host credential' : 'No account detected';
  }

  String? _cardDiagnosticSummary(ProviderQuota q) {
    final err = q.error?.trim();
    if (err == null || err.isEmpty) return null;
    return providerRetrySummary(q, showingLastKnown: q.hasWindows) ?? err;
  }

  bool _canConnectInApp(String provider) => widget.providerConnector != null
      ? provider == 'codex' || provider == 'grok' || provider == 'antigravity'
      : widget._hostIntegration && _canConnectProvider(provider);

  void _copyAccountToClipboard(String accountLabel) {
    unawaited(Clipboard.setData(ClipboardData(text: accountLabel)));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('Copied account: $accountLabel')));
  }

  /// Right-click / long-press menu on a provider card: account/plan/status
  /// summary plus quick refresh, connect/add account, copy account, setup help,
  /// and hide without opening the main menu.
  Future<void> _showCardMenu(ProviderQuota q, Offset globalPos) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final plan = q.plan?.trim();
    final hasPlan = plan != null && plan.isNotEmpty;
    final accountLabel = _cardAccountSummary(q);
    final trustLine = desktopProviderTrustLine(q, now);
    final diagnostic = _cardDiagnosticSummary(q);
    final canCopyAccount = !q.isLocal && quotaHasSpecificAccount(q);
    final canConnect = _canConnectInApp(q.provider);
    final needsConnect = canConnect && providerNeedsConnection(q);
    final hideLabel = _shouldShowAccount(q, _providerCounts(_profiledData))
        ? 'Hide ${q.displayName} (${quotaAccountDisplayLabel(q.account)})'
        : 'Hide ${q.displayName}';

    final choice = await showAppCommandMenu<String>(
      context: context,
      globalPosition: globalPos,
      entries: [
        AppCommandHeader<String>(
          title: q.displayName,
          meta: hasPlan ? plan : null,
          lines: [
            AppCommandLine(
              q.isLocal ? 'Runtime: $accountLabel' : 'Account: $accountLabel',
              maxLines: 1,
              muted: false,
            ),
            AppCommandLine(trustLine),
            if (diagnostic != null)
              AppCommandLine(diagnostic, tone: AppCommandTone.warning),
          ],
        ),
        const AppCommandAction<String>(
          value: 'refresh',
          label: 'Refresh now',
          icon: Icons.refresh_rounded,
        ),
        if (canConnect)
          AppCommandAction<String>(
            value: 'connect',
            label: needsConnect
                ? 'Connect ${q.displayName}'
                : 'Add ${q.displayName} account',
            icon: Icons.person_add_alt_1_rounded,
            tone: AppCommandTone.accent,
          ),
        if (canCopyAccount)
          const AppCommandAction<String>(
            value: 'copy_account',
            label: 'Copy account',
            icon: Icons.copy_rounded,
          ),
        AppCommandAction<String>(
          value: 'setup',
          label: 'Set up ${q.displayName}',
          icon: Icons.tune_rounded,
        ),
        const AppCommandAction<String>(
          value: 'cards',
          label: 'Manage visible cards',
          icon: Icons.view_agenda_outlined,
        ),
        const AppCommandAction<String>(
          value: 'alerts',
          label: 'Refresh and alert settings',
          icon: Icons.notifications_none_rounded,
        ),
        AppCommandAction<String>(
          value: 'hide',
          label: hideLabel,
          icon: Icons.visibility_off_outlined,
          tone: AppCommandTone.caution,
          separated: true,
        ),
      ],
    );
    if (!mounted) return;
    switch (choice) {
      case 'refresh':
        unawaited(_refresh());
      case 'connect':
        unawaited(
          _connectAndValidate(
            q.provider,
            account: needsConnect ? q.account : null,
          ),
        );
      case 'copy_account':
        _copyAccountToClipboard(accountLabel);
      case 'setup':
        _showProviderSetup(q);
      case 'cards':
        await _showSettings();
      case 'alerts':
        await _showSettings(initialCategory: SettingsCategory.alerts);
      case 'hide':
        _toggleQuotaHidden(q);
    }
  }

  /// A setup-help and account-details dialog tailored to the provider, with
  /// structured account/plan/status metadata and an inline connect/add action
  /// when supported in-app.
  void _showProviderSetup(ProviderQuota q) {
    final chrome = AppChromeTheme.of(context);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final canConnect = _canConnectInApp(q.provider);
    final needsConnect = canConnect && providerNeedsConnection(q);
    final accountLabel = _cardAccountSummary(q);
    final canCopyAccount = !q.isLocal && quotaHasSpecificAccount(q);
    final plan = q.plan?.trim();
    final hasPlan = plan != null && plan.isNotEmpty;
    final trustLine = desktopProviderTrustLine(q, now);
    final diagnostic = _cardDiagnosticSummary(q);

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: chrome.scaffold,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: chrome.border),
        ),
        title: Row(
          children: [
            ProviderLogo(q.provider, size: 18, color: chrome.foreground),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Set up ${q.displayName}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: chrome.card,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: chrome.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              q.isLocal
                                  ? 'Runtime: $accountLabel'
                                  : 'Account: $accountLabel',
                              style: TextStyle(
                                fontSize: AppType.bodySmall,
                                fontWeight: FontWeight.w600,
                                color: chrome.foreground,
                              ),
                            ),
                          ),
                          if (canCopyAccount)
                            AppChromeIconButton(
                              icon: Icons.copy_rounded,
                              color: chrome.muted,
                              tooltip: 'Copy account',
                              onTap: () =>
                                  _copyAccountToClipboard(accountLabel),
                            ),
                        ],
                      ),
                      if (hasPlan) ...[
                        const SizedBox(height: 2),
                        Text(
                          'Plan: $plan',
                          style: TextStyle(
                            fontSize: AppType.caption,
                            color: chrome.muted,
                          ),
                        ),
                      ],
                      const SizedBox(height: 3),
                      Text(
                        'Status: $trustLine',
                        style: TextStyle(
                          fontSize: AppType.caption,
                          color: chrome.muted,
                        ),
                      ),
                      if (diagnostic != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          diagnostic,
                          style: TextStyle(
                            fontSize: AppType.caption,
                            color: chrome.warning,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  providerSetupText(q.provider),
                  style: TextStyle(
                    fontSize: AppType.bodySmall,
                    height: 1.35,
                    color: chrome.foreground,
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          if (canConnect)
            TextButton(
              style: quotabotQuietStyle(chrome).copyWith(
                foregroundColor: WidgetStatePropertyAll(chrome.accent),
              ),
              onPressed: () {
                Navigator.pop(ctx);
                _connectAndValidate(
                  q.provider,
                  account: needsConnect ? q.account : null,
                );
              },
              child: Text(needsConnect ? 'Connect now' : 'Add account'),
            ),
          TextButton(
            style: quotabotQuietStyle(chrome),
            onPressed: () {
              Navigator.pop(ctx);
              unawaited(_refresh());
            },
            child: const Text('Refresh'),
          ),
          TextButton(
            style: quotabotQuietStyle(chrome),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);

    if (_showingAnalytics && !_loading) {
      // Analytics fills the window under the same header as the quota view
      // and scrolls internally, so the chrome never changes between views.
      return Scaffold(
        backgroundColor: Colors.transparent,
        body: Material(
          color: chrome.scaffold,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: chrome.border),
          ),
          child: Column(
            children: [
              _header(),
              const SizedBox(height: 2),
              Expanded(
                child: _analyticsStatusLine != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              '${_analyticsState == DesktopAnalyticsState.pending ? 'Loading history and recent usage.' : 'History and recent usage are unavailable.'}'
                              '\nQuota evidence remains visible in the quota view.',
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      )
                    : FleetScreen(
                        key: ValueKey(_analyticsRange),
                        data: _visible,
                        buckets: _buckets,
                        dark: Theme.of(context).brightness == Brightness.dark,
                        showAccounts: _showAccounts,
                        routedRequests: _routeSummary,
                        analyticsNotices: _analyticsStorageNotices,
                        analyticsIncidents: _visibleAnalyticsStorageIncidents,
                        analyticsIncidentInventoryPartial:
                            _analyticsIncidentPartialVisible,
                        initialRange: _analyticsRange,
                      ),
              ),
            ],
          ),
        ),
      );
    }
    return Scaffold(
      backgroundColor: Colors.transparent,
      // The scroll view is the body directly (not wrapped in Align) so it
      // receives the window's tight height as its viewport and reports overflow
      // via maxScrollExtent. _applySize reads that to size the window to hug the
      // content; when more providers than fit on screen exist the window caps at
      // the screen height and the rest scrolls instead of overflowing.
      body: Scrollbar(
        controller: _scroll,
        thumbVisibility: _overflowing,
        child: NotificationListener<SizeChangedLayoutNotification>(
          onNotification: (notification) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _applySize();
            });
            return true;
          },
          child: SingleChildScrollView(
            controller: _scroll,
            physics: const ClampingScrollPhysics(),
            child: SizeChangedLayoutNotifier(
              child: _contentBox(chrome, _contentKey),
            ),
          ),
        ),
      ),
    );
  }

  Widget _contentBox(AppChromeTheme chrome, Key? key) {
    return Material(
      key: key,
      color: chrome.scaffold,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: chrome.border),
      ),
      child: _loading
          ? SizedBox(
              width: 220,
              height: 80,
              child: Center(
                child: QuotaLoadingIndicator(
                  size: 30,
                  color: chrome.success,
                  trackColor: chrome.gaugeTrack,
                ),
              ),
            )
          : _compact
          ? _compactView()
          : _expandedView(chrome.card),
    );
  }

  Widget _expandedView(Color card) {
    final displayed = _displayed;
    final counts = _providerCounts(displayed);
    final groups = displayed.isEmpty
        ? const <ProviderDisplayGroup>[]
        : _showAccounts
        ? groupProvidersForDisplay(displayed)
        : [ProviderDisplayGroup(account: null, quotas: displayed)];
    final showGroupHeaders = groups.length > 1;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(),
        const SizedBox(height: 2),
        if (groups.isEmpty)
          _emptyProfileState()
        else
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onPanStart: widget._hostIntegration
                ? (_) => windowManager.startDragging()
                : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var g = 0; g < groups.length; g++) ...[
                    if (showGroupHeaders) ...[
                      if (g > 0) const SizedBox(height: 10),
                      _AccountGroupHeader(
                        account: groups[g].account,
                        count: groups[g].quotas.length,
                      ),
                      const SizedBox(height: 6),
                    ],
                    for (var i = 0; i < groups[g].quotas.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _providerTile(groups[g].quotas[i], card, counts),
                    ],
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _emptyProfileState() {
    final muted = AppChromeTheme.of(context).muted;
    final repairProviders = _activeProfileLegacyCredentialFilterProviders;
    final needsCredentialFilterRepair = repairProviders.isNotEmpty;
    final allProfileProvidersHidden =
        !needsCredentialFilterRepair && _profiledData.isNotEmpty;
    final providerNames = needsCredentialFilterRepair
        ? _joinedCredentialProviderNames(repairProviders)
        : '';
    final repairMessage = repairProviders.length > 1
        ? 'This profile uses older $providerNames account filters. '
              'Select the current credentials before routing.'
        : 'This profile uses an older $providerNames account filter. '
              'Select the current $providerNames credential before routing.';
    final message = needsCredentialFilterRepair
        ? repairMessage
        : allProfileProvidersHidden
        ? 'All providers in ${profileLabel(_activeProfile)} are hidden. '
              'Open Settings > Cards to show one.'
        : 'No providers in ${profileLabel(_activeProfile)}';
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: widget._hostIntegration
          ? (_) => windowManager.startDragging()
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              label: message,
              child: ExcludeSemantics(
                child: Text(
                  message,
                  style: TextStyle(fontSize: AppType.caption, color: muted),
                ),
              ),
            ),
            TextButton(
              onPressed: allProfileProvidersHidden
                  ? _showSettings
                  : _showProfileEditor,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.only(top: 4),
                minimumSize: const Size(0, 30),
              ),
              child: Text(
                allProfileProvidersHidden ? 'Open Settings' : 'Edit profile',
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _maybeStartFirstRun() {
    if (_loading ||
        _setupDone ||
        _setupDismissed ||
        _firstRunSession.deferred ||
        _firstRunReviewOpen) {
      return;
    }
    if (widget.prefs.firstRunPromptSettled) {
      _rememberFirstRunDismissal();
      return;
    }
    if (widget._demoModeOverride ?? _demoMode) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_reviewFirstRunSetup());
    });
  }

  void _rememberFirstRunDismissal() {
    _firstRunSession.deferred = true;
    if (_setupDismissed) return;
    _setupDismissed = true;
    unawaited(_persistPrefs());
  }

  Future<void> _reviewFirstRunSetup() async {
    if (_setupDone ||
        _setupDismissed ||
        _firstRunSession.deferred ||
        _firstRunReviewOpen ||
        !mounted) {
      return;
    }
    _firstRunReviewOpen = true;
    final restoreCompact = _compact;
    var rememberDismissal = false;
    try {
      if (_compact) {
        setState(() => _compact = false);
        _applySize();
      }
      final result = await showFirstRunWizard(
        context: context,
        entries: () => firstRunEntries(
          _setupData.isEmpty ? _data : _setupData,
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
          canConnect: widget._hostIntegration ? _canConnectProvider : null,
        ),
        onConnect: widget._hostIntegration
            ? (id) => _connectAndValidate(id)
            : null,
      );
      if (!mounted) return;
      if (result == null || result.skipped) {
        rememberDismissal = true;
        _firstRunSession.deferred = true;
        _setupDismissed = true;
        return;
      }
      setState(() {
        _hidden = {
          ..._hidden.where((id) => !firstRunProviderIds.contains(id)),
          ...firstRunHiddenProviders(result.selected),
        };
        _setupDone = true;
      });
      _saveActiveProfileUiState();
      _applySize();
      unawaited(_persistPrefs());
    } finally {
      if (restoreCompact && mounted && !_setupDone) {
        setState(() => _compact = true);
        _applySize();
      }
      _firstRunReviewOpen = false;
      // Persist after compact mode is restored so a dismissal does not save
      // the temporary expanded layout.
      if (rememberDismissal && mounted) unawaited(_persistPrefs());
    }
  }

  Widget _providerTile(ProviderQuota q, Color card, Map<String, int> counts) {
    final key = quotaDisplayKey(q);
    return ProviderTile(
      key: ValueKey(key),
      quota: q,
      cardColor: card,
      history: _history[key] ?? const [],
      insights: _insights[key],
      heatmap: _heatmaps[key],
      expanded: _expanded.contains(key),
      onToggle: () => setState(() {
        if (!_expanded.remove(key)) _expanded.add(key);
        _applySize();
      }),
      onContextMenu: (pos) => _showCardMenu(q, pos),
      onConnect:
          providerInlineConnectRowVisible(
            quota: q,
            hostIntegration: widget._hostIntegration,
            canConnect: _canConnectProvider(q.provider),
          )
          ? () => unawaited(_connectAndValidate(q.provider, account: q.account))
          : null,
      showAccounts: _shouldShowAccount(q, counts),
      fitrEvidence: (widget._demoModeOverride ?? _demoMode)
          ? const {}
          : loadFitrEvidenceMap(
              now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            ),
    );
  }

  /// Tiny strip: each visible provider as logo + status dot. Glanceable.
  Widget _compactView() {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final chrome = AppChromeTheme.of(context);
    final muted = chrome.muted;
    final fg = chrome.foreground;
    final displayed = _displayed;
    final counts = _providerCounts(displayed);
    final suggestion = _routeSuggestion(now);
    final routeLine = desktopRouteSignalLine(
      suggestion,
      _visible,
      now,
      showAccounts: _showAccounts,
    );
    final routeDetail = _qualifiedRouteDetail(
      desktopRouteDetailLine(
        suggestion,
        _visible,
        now,
        showAccounts: _showAccounts,
      ),
    );
    final compactWidth = MediaQuery.sizeOf(context).width;
    final largeText = MediaQuery.textScalerOf(context).scale(10) > 14;
    final showRouteProviderName = compactWidth >= (largeText ? 520 : 360);
    final routeIconOnly = largeText && compactWidth < 240;
    const iconOnlyWidth = 28.0;
    const readableRouteWidth = 72.0;
    final compactNotices = _compactStatusNotices;
    final warningCount = compactNotices.isEmpty ? 0 : 1;
    final trailingChrome = 28.0 * 2 + 24.0 * warningCount;
    final naturalRouteMax = routeIconOnly
        ? iconOnlyWidth
        : showRouteProviderName
        ? (largeText ? 360.0 : 240.0)
        : 100.0;
    final routeBudget = math.min(
      naturalRouteMax,
      math.max(iconOnlyWidth, compactWidth - 18 - trailingChrome - 11 - 8),
    );
    final iconOnly = routeIconOnly || routeBudget < readableRouteWidth;
    final routeMax = iconOnly ? iconOnlyWidth : routeBudget;
    return Container(
      constraints: BoxConstraints(minHeight: largeText ? 64 : 46),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 6, 0),
        child: FocusTraversalGroup(
          policy: WidgetOrderTraversalPolicy(),
          child: Row(
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: routeMax),
                child: _compactRouteButton(
                  suggestion,
                  routeLine,
                  routeDetail,
                  fg,
                  providerCounts: counts,
                  showProviderName: showRouteProviderName,
                  iconOnly: iconOnly,
                  maxWidth: routeMax,
                ),
              ),
              const SizedBox(width: 5),
              Container(width: 1, height: 24, color: chrome.tileBorder),
              const SizedBox(width: 5),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onPanStart: widget._hostIntegration
                      ? (_) => windowManager.startDragging()
                      : null,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    physics: _shotsMode
                        ? const NeverScrollableScrollPhysics()
                        : const ClampingScrollPhysics(),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (displayed.isEmpty)
                          TextButton(
                            onPressed: _showProfileEditor,
                            style: TextButton.styleFrom(
                              padding: EdgeInsets.zero,
                              minimumSize: const Size(0, 30),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: Text(
                              'No providers - Edit profile',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.caption,
                                color: muted,
                              ),
                            ),
                          )
                        else
                          for (int i = 0; i < displayed.length; i++)
                            Padding(
                              padding: EdgeInsets.only(
                                right: i == displayed.length - 1 ? 0 : 10,
                              ),
                              child: _FocusableCompactProviderChip(
                                key: ValueKey(
                                  'compact-provider-${quotaDisplayKey(displayed[i])}',
                                ),
                                message: _compactTooltip(
                                  displayed[i],
                                  counts,
                                  now,
                                ),
                                child: _compactChip(displayed[i], now, fg),
                              ),
                            ),
                      ],
                    ),
                  ),
                ),
              ),
              if (compactNotices.isNotEmpty)
                _compactStatusIcon(compactNotices.join(' ')),
              _iconButton(
                Icons.open_in_full_rounded,
                muted,
                _toggleCompact,
                tooltip: 'Expand',
              ),
              _iconButton(
                Icons.close_rounded,
                muted,
                widget._hostIntegration ? windowManager.close : null,
                tooltip: 'Close',
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<String> get _compactStatusNotices => [
    ?_preferenceStorageWarning,
    ?_themeNotice,
    if (_trayUnavailable) trayUnavailableMessage,
    ?_lastRefreshError,
    ?_analyticsAdviceNote,
  ];

  Widget _compactStatusIcon(String message) {
    return _FocusableCompactStatusIcon(message: message);
  }

  Widget _compactRouteButton(
    RouteSuggestion suggestion,
    String routeLine,
    String routeDetail,
    Color fg, {
    required Map<String, int> providerCounts,
    required bool showProviderName,
    required bool iconOnly,
    double? maxWidth,
  }) {
    final chrome = AppChromeTheme.of(context);
    final candidate = suggestion.recommended;
    final noRoute = candidate == null;
    final routedQuota = candidate == null
        ? null
        : _visible
              .where(
                (quota) =>
                    quota.provider == candidate.provider &&
                    quota.account == candidate.account,
              )
              .firstOrNull;
    final providerName = candidate == null || !showProviderName
        ? null
        : routedQuota == null
        ? candidate.provider
        : _shouldShowAccount(routedQuota, providerCounts)
        ? '${routedQuota.displayName} '
              '(${quotaAccountDisplayLabel(routedQuota.account)})'
        : routedQuota.displayName;
    final tone = noRoute ? chrome.warning : chrome.accent;
    final largeText = MediaQuery.textScalerOf(context).scale(10) > 14;
    const radius = BorderRadius.all(Radius.circular(6));
    void showExplanation() => _showRouteExplanation(suggestion, routeLine);
    return Semantics(
      label: '$routeLine. Open decision details.',
      button: true,
      onTap: showExplanation,
      excludeSemantics: true,
      child: Tooltip(
        message: routeDetail,
        child: Material(
          color: tone.withValues(alpha: 0.10),
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: tone.withValues(alpha: 0.55)),
          ),
          child: InkWell(
            key: const ValueKey('compact-route-decision'),
            focusNode: _routeExplanationFocusNode,
            onTap: showExplanation,
            borderRadius: radius,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: 30,
                maxWidth:
                    maxWidth ??
                    (iconOnly
                        ? 28
                        : providerName == null
                        ? 100
                        : largeText
                        ? 360
                        : 240),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      noRoute ? Icons.block_rounded : Icons.alt_route_rounded,
                      size: 13,
                      color: tone,
                    ),
                    if (!iconOnly) ...[
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          routeLine,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.small,
                            fontWeight: FontWeight.w700,
                            color: noRoute ? tone : fg,
                          ),
                        ),
                      ),
                    ],
                    if (candidate != null && !iconOnly) ...[
                      const SizedBox(width: 5),
                      ProviderLogo(candidate.provider, size: 14, color: fg),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _compactChip(ProviderQuota q, int now, Color fg) {
    final chrome = AppChromeTheme.of(context);
    final st = providerStatus(q, now, chrome: chrome);
    final headroom = desktopProviderDisplayHeadroom(q, now).headroom;
    final percent = headroom == null ? null : '${headroom.round()}';
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ProviderLogo(q.provider, size: 18, color: fg),
        const SizedBox(width: 5),
        st.hasData
            ? _Dot(st.color, size: 8)
            : Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: st.color, width: 1.4),
                ),
              ),
        if (percent != null) ...[
          const SizedBox(width: 4),
          Text(
            percent,
            style: TextStyle(
              fontSize: AppType.small,
              fontWeight: FontWeight.w600,
              color: fg,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ],
    );
  }

  String _compactTooltip(ProviderQuota q, Map<String, int> counts, int now) {
    final base = _shouldShowAccount(q, counts)
        ? '${q.displayName} (${quotaAccountDisplayLabel(q.account)})'
        : q.displayName;
    return '$base - ${desktopProviderTrustLine(q, now)}';
  }

  RouteSuggestion _routeSuggestion(int now) => decide(
    _visible,
    now,
    context: providerRouteDecisionContext(
      _visible,
      now,
      burnStatsByProvider: _burnStats,
      activeLeases: widget.leaseStore.active(now),
      pipePenaltyByProvider: _routeSummary.pipePenaltyByProvider(now: now),
      catalog: kModelCatalog,
      preferenceOrder: _activeProfile.preferenceOrder,
      fitrEvidence: (widget._demoModeOverride ?? _demoMode)
          ? const {}
          : loadFitrEvidenceMap(now: now),
      quotaStretch:
          _activeProfile.routingPolicy == ProfileRoutingPolicy.quotaStretch,
    ),
  ).route;

  /// Average remaining headroom across visible providers that report quota,
  /// as a percent (0..100), or null when nothing has data. This is the "pool"
  /// the header gauge fills to.
  double? _poolHeadroom() {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return trustedPoolHeadroom(_visible, now);
  }

  Widget _header() {
    final chrome = AppChromeTheme.of(context);
    final muted = chrome.muted;
    final warning = chrome.warning;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final suggestion = _routeSuggestion(now);
    final routeLine = desktopRouteSignalLine(
      suggestion,
      _visible,
      now,
      showAccounts: _showAccounts,
    );
    final routeDetail = _qualifiedRouteDetail(
      desktopRouteDetailLine(
        suggestion,
        _visible,
        now,
        showAccounts: _showAccounts,
      ),
    );
    final largeText = MediaQuery.textScalerOf(context).scale(10) > 14;
    final stackHeaderActions =
        largeText || MediaQuery.sizeOf(context).width < 360;
    final titleCluster = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        () {
          final pool = _poolHeadroom();
          final track = chrome.gaugeTrack;
          return Semantics(
            label: pool == null
                ? 'Trusted quota headroom unavailable'
                : 'Average trusted quota headroom ${pool.round()} percent',
            excludeSemantics: true,
            child: AppGauge(
              size: 17,
              value: (pool ?? 0) / 100.0,
              fillColor: pool == null ? track : _availColor(pool, chrome),
              trackColor: track,
            ),
          );
        }(),
        const SizedBox(width: 7),
        Text(
          _showingAnalytics ? 'Analytics' : 'Quota',
          style: TextStyle(
            fontSize: AppType.title,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.2,
            color: chrome.foreground,
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            checkedAtLabel(_updated),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: AppType.caption, color: muted),
          ),
        ),
        if (_activeProfile.name != defaultProfileName) ...[
          const SizedBox(width: 7),
          Flexible(
            child: Text(
              profileLabel(_activeProfile),
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.label,
                fontWeight: FontWeight.w600,
                color: muted,
              ),
            ),
          ),
        ],
      ],
    );
    final actions = <Widget>[
      _iconButton(
        _isRefreshing ? Icons.sync : Icons.refresh_rounded,
        muted,
        _isRefreshing ? null : _refresh,
        tooltip: _isRefreshing ? 'Refreshing quotas' : 'Refresh now',
      ),
      _iconButton(
        _showingAnalytics ? Icons.arrow_back_rounded : Icons.bar_chart_rounded,
        muted,
        _showingAnalytics ? _closeFleet : _showFleet,
        tooltip: _showingAnalytics ? 'Back to quotas' : 'Quota analytics',
      ),
      _iconButton(
        Icons.close_fullscreen_rounded,
        muted,
        _toggleCompact,
        tooltip: 'Collapse',
      ),
      _iconButton(
        Icons.settings_outlined,
        muted,
        _showSettings,
        tooltip: 'Settings',
      ),
      _iconButton(
        Icons.help_outline_rounded,
        muted,
        _showHelp,
        tooltip: 'Setup and help',
      ),
      _iconButton(
        Icons.close_rounded,
        muted,
        widget._hostIntegration ? windowManager.close : null,
        tooltip: 'Close',
      ),
    ];
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: widget._hostIntegration
          ? (_) => windowManager.startDragging()
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 6, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (stackHeaderActions) ...[
              titleCluster,
              Align(
                alignment: Alignment.centerRight,
                child: Row(mainAxisSize: MainAxisSize.min, children: actions),
              ),
            ] else
              Row(
                children: [
                  Expanded(child: titleCluster),
                  ...actions,
                ],
              ),
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Tooltip(
                      message: routeDetail,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () =>
                            _showRouteExplanation(suggestion, routeLine),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 28),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(
                              children: [
                                Icon(
                                  suggestion.recommended == null
                                      ? Icons.block_rounded
                                      : Icons.alt_route_rounded,
                                  size: 13,
                                  color: suggestion.recommended == null
                                      ? warning
                                      : chrome.accent,
                                ),
                                const SizedBox(width: 5),
                                Expanded(
                                  child: Text(
                                    routeLine,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: AppType.body,
                                      fontWeight: FontWeight.w600,
                                      color: suggestion.recommended == null
                                          ? warning
                                          : chrome.accent,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  _iconButton(
                    Icons.info_outline_rounded,
                    muted,
                    () => _showRouteExplanation(suggestion, routeLine),
                    tooltip: suggestion.recommended == null
                        ? 'Explain why no route is safe'
                        : 'Explain recommendation',
                    focusNode: _routeExplanationFocusNode,
                  ),
                ],
              ),
            ),
            if (_preferenceStorageWarning != null)
              _warningLine(_preferenceStorageWarning!, warning),
            if (_themeNotice != null) _warningLine(_themeNotice!, warning),
            if (_trayUnavailable) _warningLine(trayUnavailableMessage, warning),
            if (_lastRefreshError != null)
              _warningLine(_lastRefreshError!, warning),
            if (_analyticsStatusLine != null)
              _warningLine(_analyticsStatusLine!, muted),
          ],
        ),
      ),
    );
  }

  Widget _warningLine(String message, Color warning) => Padding(
    padding: const EdgeInsets.only(top: 4, right: 4),
    child: Row(
      children: [
        Icon(Icons.warning_amber_rounded, size: 12, color: warning),
        const SizedBox(width: 5),
        Expanded(
          child: Semantics(
            liveRegion: true,
            child: Tooltip(
              message: message,
              child: Text(
                message,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.caption,
                  fontWeight: FontWeight.w500,
                  color: warning,
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );

  void _showRouteExplanation(RouteSuggestion suggestion, String routeLine) {
    final noRoute = suggestion.recommended == null;
    final advisoryNote = _analyticsAdviceNote;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            noRoute ? 'Why no route is safe' : 'Why this recommendation?',
          ),
          content: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    routeLine,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  if (advisoryNote != null) ...[
                    const SizedBox(height: 12),
                    Text(advisoryNote),
                  ],
                  const SizedBox(height: 12),
                  Text(suggestion.explanation),
                  const SizedBox(height: 12),
                  Text(
                    _activeProfile.routingPolicy ==
                            ProfileRoutingPolicy.localOnly
                        ? 'Profile policy: Local only'
                        : suggestion.routingPolicy == 'quota_stretch'
                        ? 'Routing policy: Quota stretch at '
                              '${suggestion.quotaStretchThreshold.round()}% reserve'
                        : suggestion.routingPolicy == 'local_first'
                        ? 'Routing policy: Local first'
                        : 'Routing policy: Balanced',
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Decision id',
                    style: Theme.of(ctx).textTheme.labelMedium,
                  ),
                  const SizedBox(height: 3),
                  SelectableText(suggestion.receipt.decisionId),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openTraySettings() async {
    await _showWindow();
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    await _showSettings();
  }

  void _restoreProfileCards() {
    final providers = _profiledData.map((q) => q.provider).toSet();
    setState(() {
      _hidden.removeWhere(
        (target) => providers.contains(target.split('|').first),
      );
    });
    _applySize();
    unawaited(_persistPrefs(saveProfileUiState: true));
  }

  Future<void> _showSettings({
    SettingsCategory initialCategory = SettingsCategory.cards,
  }) async {
    var checkingForUpdates = false;
    var installingUpdate = false;
    var settingsOpen = true;
    try {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            void apply(String action) {
              _onMenu(action);
              if (dialogContext.mounted) setDialogState(() {});
            }

            final chrome = AppChromeTheme.of(dialogContext);
            final counts = _providerCounts(_profiledData);
            Future<void> runCheck() async {
              setDialogState(() => checkingForUpdates = true);
              await _checkForUpdates(dialogContext, () => settingsOpen);
              if (dialogContext.mounted) {
                setDialogState(() => checkingForUpdates = false);
              }
            }

            final providerOptions = _menuProviders;
            final total = _profiledData.length;
            final visible = _profiledData
                .where((q) => !hiddenTargetsQuota(_hidden, q))
                .length;
            final webhookLabel = _webhookUrl == null
                ? 'Configure alert webhook'
                : _lastWebhookDeliveryFailed ?? false
                ? 'Alert webhook: delivery failed'
                : 'Alert webhook: on';
            return SettingsDialog(
              initialCategory: initialCategory,
              onClose: () {
                settingsOpen = false;
                Navigator.of(dialogContext).pop();
              },
              installedBuild: quotabotAppBuild,
              cards: _settingsSection(
                context,
                title: 'Provider visibility',
                children: [
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    children: [
                      _settingsNote(
                        chrome,
                        total == 0
                            ? 'No cards in ${profileLabel(_activeProfile)}. Check connected accounts or switch profiles in Route.'
                            : '$visible of $total cards visible in ${profileLabel(_activeProfile)}',
                      ),
                      if (visible < total)
                        TextButton(
                          key: const ValueKey('settings-show-all'),
                          onPressed: () {
                            _restoreProfileCards();
                            setDialogState(() {});
                          },
                          child: const Text('Show all'),
                        ),
                    ],
                  ),
                  if (providerOptions.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 2,
                      children: [
                        for (final quota in providerOptions)
                          FilterChip(
                            key: ValueKey(
                              'settings-provider-${_menuVisibilityTarget(quota, counts)}',
                            ),
                            selected: _menuProviderVisible(quota),
                            showCheckmark: true,
                            checkmarkColor: chrome.accent,
                            visualDensity: VisualDensity.compact,
                            selectedColor: chrome.selection,
                            backgroundColor: const Color(0x00000000),
                            side: BorderSide(
                              color: _menuProviderVisible(quota)
                                  ? chrome.accent
                                  : chrome.border,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                            labelStyle: TextStyle(
                              fontSize: AppType.bodySmall,
                              fontWeight: _menuProviderVisible(quota)
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: chrome.foreground,
                            ),
                            onSelected: (_) => apply(
                              'show:${_menuVisibilityTarget(quota, counts)}',
                            ),
                            label: Text(
                              _settingsProviderLabel(quota, counts),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              softWrap: false,
                            ),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 10),
                  DropdownButtonFormField<ProviderSort>(
                    key: const ValueKey('settings-sort'),
                    style: TextStyle(
                      fontFamily: AppType.fontFamily,
                      fontSize: AppType.bodySmall,
                      color: chrome.foreground,
                    ),
                    initialValue: _sort,
                    isExpanded: true,
                    dropdownColor: chrome.card,
                    borderRadius: BorderRadius.circular(8),
                    decoration: _settingsField(chrome, 'Provider order'),
                    items: const [
                      DropdownMenuItem(
                        value: ProviderSort.defaultOrder,
                        child: Text('Default order'),
                      ),
                      DropdownMenuItem(
                        value: ProviderSort.alphabetical,
                        child: Text('Alphabetical'),
                      ),
                      DropdownMenuItem(
                        value: ProviderSort.mostAvailable,
                        child: Text('Most available'),
                      ),
                      DropdownMenuItem(
                        value: ProviderSort.mostUsed,
                        child: Text('Most used'),
                      ),
                    ],
                    onChanged: (value) {
                      if (value == null) return;
                      _setSort(value);
                      setDialogState(() {});
                    },
                  ),
                  _settingsSwitch(
                    key: const ValueKey('settings-show-accounts'),
                    label: 'Show account names on cards',
                    value: _showAccounts,
                    onChanged: (_) => apply('show_accounts'),
                  ),
                  _settingsNote(
                    chrome,
                    _showAccounts
                        ? 'Choose cards separately for each account.'
                        : 'Visibility applies to all accounts for a provider. Setup and card menus still show account details.',
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('settings-accounts'),
                      style: quotabotOutlinedStyle(chrome),
                      onPressed: () async {
                        await _showSetup();
                        if (dialogContext.mounted) setDialogState(() {});
                      },
                      icon: const Icon(
                        Icons.person_add_alt_1_rounded,
                        size: 16,
                      ),
                      label: _settingsButtonLabel('Manage provider accounts'),
                    ),
                  ),
                ],
              ),
              window: _settingsSection(
                context,
                title: 'Appearance and behavior',
                children: [
                  _settingsNote(
                    chrome,
                    'Closing the window keeps quotabot in the tray. Choose Quit from the tray menu to exit.',
                  ),
                  _settingsSwitch(
                    key: const ValueKey('settings-always-on-top'),
                    label: 'Always on top',
                    value: _alwaysOnTop,
                    onChanged: (_) => apply('always_on_top'),
                  ),
                  _settingsSwitch(
                    key: const ValueKey('settings-show-taskbar'),
                    label: 'Show in taskbar',
                    value: _showInTaskbar,
                    onChanged: (_) => apply('show_in_taskbar'),
                  ),
                  const SizedBox(height: 6),
                  Text('Text size', style: _settingsLabel(chrome)),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      _settingsChoice<TextSize>(
                        key: const ValueKey('settings-text-small'),
                        label: 'Small',
                        value: TextSize.small,
                        selected: _textSize,
                        onSelected: _setTextSize,
                        refresh: setDialogState,
                      ),
                      _settingsChoice<TextSize>(
                        key: const ValueKey('settings-text-medium'),
                        label: 'Medium',
                        value: TextSize.medium,
                        selected: _textSize,
                        onSelected: _setTextSize,
                        refresh: setDialogState,
                      ),
                      _settingsChoice<TextSize>(
                        key: const ValueKey('settings-text-large'),
                        label: 'Large',
                        value: TextSize.large,
                        selected: _textSize,
                        onSelected: _setTextSize,
                        refresh: setDialogState,
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Builder(
                    builder: (context) {
                      final rawTheme = normalizeAppTheme(appThemeSpec.value);
                      final selectedTheme = rawTheme == appThemeGreenScreen
                          ? appThemeHacker
                          : rawTheme;
                      final userThemes = [
                        for (final theme in installedUserThemes())
                          if (theme.slug != appThemeSystem &&
                              theme.slug != appThemeLight &&
                              theme.slug != appThemeDark &&
                              theme.slug != appThemeHacker &&
                              theme.slug != appThemeGreenScreen)
                            theme,
                      ];
                      final hasSelected =
                          selectedTheme == appThemeSystem ||
                          selectedTheme == appThemeLight ||
                          selectedTheme == appThemeDark ||
                          selectedTheme == appThemeHacker ||
                          userThemes.any((t) => t.slug == selectedTheme);
                      return DropdownButtonFormField<String>(
                        key: ValueKey('settings-theme:$selectedTheme'),
                        initialValue: selectedTheme,
                        isExpanded: true,
                        dropdownColor: chrome.card,
                        borderRadius: BorderRadius.circular(8),
                        decoration: _settingsField(chrome, 'Theme'),
                        items: [
                          const DropdownMenuItem(
                            value: appThemeSystem,
                            child: Text('System'),
                          ),
                          const DropdownMenuItem(
                            value: appThemeLight,
                            child: Text('Light'),
                          ),
                          const DropdownMenuItem(
                            value: appThemeDark,
                            child: Text('Dark'),
                          ),
                          const DropdownMenuItem(
                            value: appThemeHacker,
                            child: Text('Green Screen'),
                          ),
                          for (final theme in userThemes)
                            DropdownMenuItem(
                              value: theme.slug,
                              child: Text(theme.name),
                            ),
                          if (!hasSelected)
                            DropdownMenuItem(
                              value: selectedTheme,
                              child: Text(selectedTheme),
                            ),
                        ],
                        onChanged: (value) {
                          if (value == null) return;
                          _setTheme(value);
                          setDialogState(() {});
                        },
                      );
                    },
                  ),
                ],
              ),
              route: _settingsSection(
                context,
                title: 'Routing profile',
                children: [
                  _settingsNote(chrome, _settingsRouteLine()),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    key: const ValueKey('settings-profile'),
                    style: TextStyle(
                      fontFamily: AppType.fontFamily,
                      fontSize: AppType.bodySmall,
                      color: chrome.foreground,
                    ),
                    initialValue: _activeProfile.name,
                    isExpanded: true,
                    dropdownColor: chrome.card,
                    borderRadius: BorderRadius.circular(8),
                    decoration: _settingsField(chrome, 'Active profile'),
                    items: [
                      for (final profile in _profiles)
                        DropdownMenuItem(
                          value: profile.name,
                          child: Text(
                            profileLabel(profile),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (value) {
                      if (value == null) return;
                      _setActiveProfile(value);
                      setDialogState(() {});
                    },
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('settings-manage-profiles'),
                      style: quotabotOutlinedStyle(chrome),
                      onPressed: () async {
                        await _showProfileEditor();
                        if (dialogContext.mounted) setDialogState(() {});
                      },
                      icon: const Icon(
                        Icons.manage_accounts_outlined,
                        size: 16,
                      ),
                      label: _settingsButtonLabel('Manage profiles'),
                    ),
                  ),
                ],
              ),
              alerts: _settingsSection(
                context,
                title: 'Refresh and notifications',
                children: [
                  _settingsNote(
                    chrome,
                    'Refresh runs even when notifications are off.',
                  ),
                  const SizedBox(height: 10),
                  Text('Refresh cadence', style: _settingsLabel(chrome)),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      _settingsChoice<Cadence>(
                        key: const ValueKey('settings-cadence-smart'),
                        label: 'Smart',
                        value: Cadence.smart,
                        selected: _cadence,
                        onSelected: _setCadence,
                        refresh: setDialogState,
                      ),
                      _settingsChoice<Cadence>(
                        key: const ValueKey('settings-cadence-15m'),
                        label: '15 min',
                        value: Cadence.m15,
                        selected: _cadence,
                        onSelected: _setCadence,
                        refresh: setDialogState,
                      ),
                      _settingsChoice<Cadence>(
                        key: const ValueKey('settings-cadence-hourly'),
                        label: 'Hourly',
                        value: Cadence.h1,
                        selected: _cadence,
                        onSelected: _setCadence,
                        refresh: setDialogState,
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  if (_cadence == Cadence.smart)
                    _settingsNote(
                      chrome,
                      'Smart checks more often near a reset, about every twenty '
                      'minutes when quota is healthy, and rarely when a window '
                      'is spent.',
                    ),
                  const SizedBox(height: 14),
                  Text('Alert delivery', style: _settingsLabel(chrome)),
                  _settingsSwitch(
                    key: const ValueKey('settings-notifications'),
                    label: _notificationDeliveryFailed
                        ? 'Notifications: delivery failed'
                        : 'Notifications',
                    value: _enableNotifications,
                    onChanged: (_) => apply('notifications'),
                  ),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('settings-webhook'),
                      style: quotabotOutlinedStyle(chrome),
                      onPressed: () async {
                        await _showWebhookDialog();
                        if (dialogContext.mounted) setDialogState(() {});
                      },
                      icon: const Icon(Icons.webhook_outlined, size: 16),
                      label: _settingsButtonLabel(webhookLabel),
                    ),
                  ),
                ],
              ),
              updates: _settingsSection(
                context,
                title: 'Software updates',
                children: [
                  const Text('Installed build: $quotabotAppBuild'),
                  const SizedBox(height: 4),
                  _settingsNote(
                    chrome,
                    'Check for updates compares this build with the published '
                    'release. Install uses the archive for this computer.',
                  ),
                  const SizedBox(height: 4),
                  _settingsNote(chrome, quotabotOsInstallLine()),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      key: const ValueKey('settings-check-updates'),
                      style: quotabotFilledStyle(chrome),
                      onPressed: checkingForUpdates || installingUpdate
                          ? null
                          : () => unawaited(runCheck()),
                      icon: checkingForUpdates
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: chrome.muted,
                              ),
                            )
                          : const Icon(
                              Icons.system_update_alt_rounded,
                              size: 16,
                            ),
                      label: _settingsButtonLabel(
                        checkingForUpdates
                            ? 'Checking GitHub releases'
                            : 'Check for updates',
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('settings-install-update'),
                      style: quotabotOutlinedStyle(chrome),
                      onPressed: checkingForUpdates || installingUpdate
                          ? null
                          : () async {
                              setDialogState(() => installingUpdate = true);
                              await _installLatestUpdate(
                                dialogContext,
                                () => settingsOpen,
                              );
                              if (dialogContext.mounted) {
                                setDialogState(() => installingUpdate = false);
                              }
                            },
                      icon: installingUpdate
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: chrome.muted,
                              ),
                            )
                          : const Icon(Icons.download_rounded, size: 16),
                      label: _settingsButtonLabel(
                        installingUpdate
                            ? 'Installing latest update'
                            : 'Install latest update',
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  _settingsNote(
                    chrome,
                    'GitHub is contacted only when you check or install.',
                  ),
                ],
              ),
            );
          },
        ),
      );
    } finally {
      settingsOpen = false;
    }
  }

  Widget _settingsNote(AppChromeTheme chrome, String text) => Text(
    text,
    style: TextStyle(
      fontSize: AppType.caption,
      height: 1.35,
      color: chrome.muted,
    ),
  );

  String _settingsRouteLine() {
    return switch (_activeProfile.routingPolicy.canonical) {
      ProfileRoutingPolicy.localOnly =>
        'This profile suggests models running on this machine.',
      ProfileRoutingPolicy.quotaStretch =>
        'This profile holds a reserve, then uses more of each window.',
      _ => 'This profile suggests the healthiest included quota.',
    };
  }

  String _settingsProviderLabel(ProviderQuota quota, Map<String, int> counts) {
    if (!_showAccounts) return quota.displayName;
    if ((counts[quota.provider] ?? 0) > 1) {
      return _shouldShowAccount(quota, counts)
          ? '${quota.displayName} (${quotaAccountDisplayLabel(quota.account)})'
          : '${quota.displayName} (${counts[quota.provider]} accounts)';
    }
    return _shouldShowAccount(quota, counts)
        ? '${quota.displayName} (${quotaAccountDisplayLabel(quota.account)})'
        : quota.displayName;
  }

  Widget _settingsSection(
    BuildContext context, {
    required String title,
    required List<Widget> children,
  }) {
    final chrome = AppChromeTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: AppType.subtitle,
            fontWeight: FontWeight.w700,
            color: chrome.foreground,
          ),
        ),
        const SizedBox(height: 10),
        ...children,
      ],
    );
  }

  TextStyle _settingsLabel(AppChromeTheme chrome) => TextStyle(
    fontSize: AppType.caption,
    fontWeight: FontWeight.w600,
    color: chrome.muted,
  );

  InputDecoration _settingsField(AppChromeTheme chrome, String label) {
    final side = BorderSide(color: chrome.border);
    final radius = BorderRadius.circular(8);
    OutlineInputBorder outline(BorderSide border) =>
        OutlineInputBorder(borderRadius: radius, borderSide: border);
    return InputDecoration(
      labelText: label,
      isDense: true,
      filled: true,
      fillColor: chrome.card,
      labelStyle: TextStyle(fontSize: AppType.caption, color: chrome.muted),
      floatingLabelStyle: TextStyle(
        fontSize: AppType.caption,
        color: chrome.accent,
      ),
      border: outline(side),
      enabledBorder: outline(side),
      focusedBorder: outline(BorderSide(color: chrome.accent)),
    );
  }

  Widget _settingsSwitch({
    required Key key,
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    final chrome = AppChromeTheme.of(context);
    return SwitchListTile.adaptive(
      key: key,
      value: value,
      onChanged: onChanged,
      title: Text(label, style: const TextStyle(fontSize: AppType.bodySmall)),
      dense: true,
      contentPadding: EdgeInsets.zero,
      activeThumbColor: chrome.accent,
      inactiveThumbColor: chrome.muted,
      activeTrackColor: chrome.accent.withValues(alpha: 0.35),
      inactiveTrackColor: chrome.gaugeTrack,
    );
  }

  Widget _settingsChoice<T>({
    required Key key,
    required String label,
    required T value,
    required T selected,
    required ValueChanged<T> onSelected,
    required StateSetter refresh,
  }) {
    final chrome = AppChromeTheme.of(context);
    final on = value == selected;
    return ChoiceChip(
      key: key,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      selectedColor: chrome.selection,
      backgroundColor: const Color(0x00000000),
      side: BorderSide(color: on ? chrome.accent : chrome.border),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      labelStyle: TextStyle(
        fontSize: AppType.bodySmall,
        fontWeight: on ? FontWeight.w600 : FontWeight.w500,
        color: chrome.foreground,
      ),
      label: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        softWrap: false,
      ),
      selected: on,
      onSelected: (_) {
        onSelected(value);
        refresh(() {});
      },
    );
  }

  Widget _settingsButtonLabel(String label) =>
      Text(label, textAlign: TextAlign.center);

  Future<QuotabotCliInstallResult> _runCliUpdate() =>
      (widget.cliUpdater ?? installQuotabotCliUpdate)();

  String _updateInstallCopy(QuotabotUpdateStatus status) {
    final osLine = quotabotOsInstallLine();
    if (!status.updateAvailable) {
      final recommended = status.recommended;
      final ahead =
          recommended != null &&
          compareQuotabotVersions(recommended.version, status.currentVersion) <
              0;
      return ahead
          ? '$osLine Nothing newer is published for this machine, so this '
                'build stays in place.'
          : '$osLine No install is needed.';
    }
    return '$osLine Install latest update downloads that release, checks the '
        'checksums, and replaces the CLI and the managed tray app. The window '
        'closes during the swap and opens again afterward. A hand-extracted '
        'copy stays where it is.';
  }

  List<String> _portableDesktopNoticeLines(String referenceVersion) {
    final parsed = QuotabotVersion.tryParse(referenceVersion);
    if (parsed == null) return const [];
    final finder = widget.portableDesktopSkewFinder;
    final PortableDesktopSkew skew;
    if (finder != null) {
      skew = finder(parsed);
    } else if (!widget._hostIntegration) {
      return const [];
    } else {
      skew = findPortableDesktopVersionSkew(
        cliVersion: parsed,
        operatingSystem: Platform.operatingSystem,
        architecture: currentPortableDesktopArchitecture(),
        home: Platform.environment['HOME'],
        localAppData: Platform.environment['LOCALAPPDATA'],
      );
    }
    return skew.lines;
  }

  String _withDesktopSkew(String message, String? referenceVersion) {
    if (referenceVersion == null) return message;
    final extra = _portableDesktopNoticeLines(referenceVersion);
    if (extra.isEmpty) return message;
    return '$message\n\n${extra.join('\n\n')}';
  }

  Future<void> _showInstallResult(
    BuildContext launchContext,
    QuotabotCliInstallResult result,
  ) {
    return showDialog<void>(
      context: launchContext,
      builder: (resultContext) => AlertDialog(
        scrollable: true,
        title: Text(
          result.ok
              ? (result.installed ? 'Update installed' : 'quotabot is current')
              : 'Update failed',
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Text(
            result.ok
                ? _withDesktopSkew(
                    result.installed
                        ? '${result.message} A managed tray app installed with '
                              'quotabot is updated to the same release. This '
                              'window closes during that swap and opens again '
                              'afterward. A hand-extracted versioned copy stays '
                              'on its current build.'
                        : result.message,
                    result.cliVersion,
                  )
                : result.message,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(resultContext).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _installLatestUpdate(
    BuildContext launchContext,
    bool Function() shouldPresent,
  ) async {
    final result = await _runCliUpdate();
    if (!mounted || !launchContext.mounted || !shouldPresent()) return;
    await _showInstallResult(launchContext, result);
  }

  Future<void> _checkForUpdates(
    BuildContext launchContext,
    bool Function() shouldPresent,
  ) async {
    try {
      final status = await (widget.updateChecker ?? checkQuotabotUpdates)();
      final readCliVersion = widget.cliVersionReader;
      final cliVersion = readCliVersion != null
          ? await readCliVersion()
          : widget._hostIntegration
          ? await readInstalledQuotabotCliVersion()
          : null;
      if (!mounted || !launchContext.mounted || !shouldPresent()) return;
      await showDialog<void>(
        context: launchContext,
        builder: (resultContext) {
          final newest = status.latest;
          final recommended = status.recommended;
          final relation = recommended == null
              ? null
              : compareQuotabotVersions(
                  recommended.version,
                  status.currentVersion,
                );
          final summary = recommended == null
              ? status.previewAvailable
                    ? 'No stable release appeared in this GitHub response. '
                          'A newer preview is published. This install follows '
                          'stable releases.'
                    : 'No stable release appeared in this GitHub response.'
              : relation! > 0
              ? 'A newer ${recommended.prerelease ? 'preview' : 'stable'} '
                    'GitHub release is available.'
              : relation == 0
              ? status.previewAvailable && newest.tag != recommended.tag
                    ? 'This build matches the latest stable release. A newer '
                          'preview is also available.'
                    : 'This build matches its latest GitHub release channel.'
              : 'This build is newer than its latest GitHub release channel.';
          return AlertDialog(
            scrollable: true,
            title: Text(
              recommended == null
                  ? 'No stable update found'
                  : status.updateAvailable
                  ? 'Update available'
                  : 'quotabot is current',
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(summary),
                  const SizedBox(height: 12),
                  Text('Installed build: ${status.currentBuild}'),
                  Text(
                    '${newest.prerelease ? 'Latest preview' : 'Latest release'}: '
                    '${newest.version}',
                  ),
                  if (status.stable != null && status.stable!.tag != newest.tag)
                    Text('Latest stable: ${status.stable!.version}'),
                  const SizedBox(height: 12),
                  Text(
                    _withDesktopSkew(_updateInstallCopy(status), cliVersion),
                  ),
                  if (status.updateAvailable && Platform.isMacOS) ...[
                    const SizedBox(height: 8),
                    Text(
                      'On macOS this build is not yet signed or notarized, so '
                      'Gatekeeper blocks it after a browser download. Approve '
                      'it under System Settings, Privacy & Security. Do not '
                      'remove the quarantine attribute to bypass the warning.',
                      style: Theme.of(resultContext).textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(resultContext).pop(),
                child: const Text('Close'),
              ),
              if (status.updateAvailable)
                FilledButton(
                  onPressed: () async {
                    Navigator.of(resultContext).pop();
                    if (!shouldPresent()) return;
                    final installed = await _runCliUpdate();
                    if (!mounted ||
                        !launchContext.mounted ||
                        !shouldPresent()) {
                      return;
                    }
                    await _showInstallResult(launchContext, installed);
                  },
                  child: const Text('Install latest update'),
                ),
            ],
          );
        },
      );
    } catch (error) {
      if (!mounted || !launchContext.mounted || !shouldPresent()) return;
      final message = error is UpdateCheckException
          ? error.message
          : 'Could not check GitHub releases';
      await showDialog<void>(
        context: launchContext,
        builder: (resultContext) => AlertDialog(
          title: const Text('Update check failed'),
          content: Text('$message. Try again.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(resultContext).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    }
  }

  void _onMenu(String value) {
    if (value.startsWith('profile:')) {
      _setActiveProfile(value.substring(8));
    } else if (value == 'profiles:manage') {
      _showProfileEditor();
    } else if (value.startsWith('show:')) {
      final target = value.substring(5);
      if (!_showAccounts) {
        _toggleProviderHidden(target);
        return;
      }
      ProviderQuota? quota;
      final counts = _providerCounts(_profiledData);
      for (final q in _profiledData) {
        if (quotaHideTarget(q, counts) == target || q.provider == target) {
          quota = q;
          break;
        }
      }
      quota == null ? _toggleHidden(target) : _toggleQuotaHidden(quota);
    } else if (value == 'cad:smart') {
      _setCadence(Cadence.smart);
    } else if (value == 'cad:m15') {
      _setCadence(Cadence.m15);
    } else if (value == 'cad:h1') {
      _setCadence(Cadence.h1);
    } else if (value == 'sort:default') {
      _setSort(ProviderSort.defaultOrder);
    } else if (value == 'sort:alpha') {
      _setSort(ProviderSort.alphabetical);
    } else if (value == 'sort:avail') {
      _setSort(ProviderSort.mostAvailable);
    } else if (value == 'sort:used') {
      _setSort(ProviderSort.mostUsed);
    } else if (value == 'always_on_top') {
      _setAlwaysOnTop(!_alwaysOnTop);
    } else if (value == 'show_in_taskbar') {
      _setShowInTaskbar(!_showInTaskbar);
    } else if (value == 'notifications') {
      _toggleNotifications();
    } else if (value == 'show_accounts') {
      _setShowAccounts(!_showAccounts);
    } else if (value == 'webhook') {
      _showWebhookDialog();
    } else if (value == 'text:small') {
      _setTextSize(TextSize.small);
    } else if (value == 'text:medium') {
      _setTextSize(TextSize.medium);
    } else if (value == 'text:large') {
      _setTextSize(TextSize.large);
    }
  }

  void _setActiveProfile(String name) {
    final normalized = normalizeProfileName(name);
    if (normalized == null || normalized == _activeProfile.name) return;
    if (!_saveActiveProfileUiState()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save profile changes.')),
      );
      return;
    }
    if (widget._hostIntegration) _profiles = _loadProfiles();
    final next = _profileByName(normalized);
    setState(() {
      _activeProfile = next;
      _applyProfileUiState(next);
    });
    _applySize();
    unawaited(_persistPrefs());
  }

  Future<void> _showProfileEditor() async {
    if (!_saveActiveProfileUiState()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save profile changes.')),
      );
      return;
    }
    _refreshUserThemes();
    final result = await showDialog<ProfileEditorResult>(
      context: context,
      builder: (_) => ProfileEditorDialog(
        profiles: widget._hostIntegration ? _loadProfiles() : _profiles,
        providers: _data,
        activeProfile: _activeProfile.name,
        currentSort: _sort,
        currentHidden: _hidden,
        liveTheme: appThemeSpec.value,
        extraThemes: [
          for (final theme in installedUserThemes())
            (slug: theme.slug, label: theme.name),
        ],
      ),
    );
    if (!mounted || result == null) return;
    if (result.action == ProfileEditorAction.delete) {
      final name = result.deleteName;
      if (name == null) return;
      try {
        final deleter = widget.profileDeleter;
        if (deleter != null) {
          deleter(name);
        } else if (widget._hostIntegration) {
          deleteProfile(name);
        }
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not delete profile.')),
          );
        }
        return;
      }
      final next = name == _activeProfile.name
          ? defaultProfileName
          : _activeProfile.name;
      _profiles = widget._hostIntegration
          ? _loadProfiles()
          : _profiles.where((profile) => profile.name != name).toList();
      final profile = _profileByName(next);
      setState(() {
        _activeProfile = profile;
        _applyProfileUiState(profile);
      });
      unawaited(_persistPrefs());
      _applySize();
      return;
    }
    final profile = result.profile;
    if (profile == null) return;
    if (widget._hostIntegration) {
      try {
        saveProfile(profile);
      } catch (_) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not save profile.')),
        );
        return;
      }
      _profiles = _loadProfiles();
    } else {
      _upsertProfile(profile);
    }
    final saved = _profileByName(profile.name);
    setState(() {
      _activeProfile = saved;
      _applyProfileUiState(saved);
    });
    unawaited(_persistPrefs());
    _applySize();
  }

  void _setShowAccounts(bool value) {
    setState(() => _showAccounts = value);
    if (_enableNotifications && _notificationClient != null) {
      unawaited(_checkAndNotify());
    }
    unawaited(_persistPrefs());
  }

  /// Prompts for the optional low-quota alert webhook. An empty URL clears it.
  /// A non-loopback host needs "allow external" on, so an alert never leaves the
  /// machine without an explicit opt-in.
  Future<void> _showWebhookDialog() async {
    final result = await showDialog<_WebhookSettings>(
      context: context,
      builder: (_) => _WebhookDialog(
        initialUrl: _webhookUrl ?? '',
        initialAllowExternal: _webhookAllowExternal,
        lastDeliveryStatus: _lastWebhookDeliveryStatus,
        lastDeliveryFailed: _lastWebhookDeliveryFailed,
      ),
    );
    if (!mounted || result == null) return;
    final nextUrl = result.url.isEmpty ? null : result.url;
    final configurationChanged =
        nextUrl != _webhookUrl || result.allowExternal != _webhookAllowExternal;
    setState(() {
      _webhookUrl = nextUrl;
      _webhookAllowExternal = result.allowExternal;
      if (configurationChanged) {
        _lastWebhookDeliveryStatus = null;
        _lastWebhookDeliveryFailed = null;
      }
    });
    final persisted = await _persistPrefs();
    if (!persisted && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Webhook not saved (storage unavailable)'),
        ),
      );
    }
  }

  void _setTextSize(TextSize t) {
    setState(() => _textSize = t);
    textScale.value = t.scale; // applied app-wide by the MaterialApp builder
    unawaited(_persistPrefs());
    _applySize();
  }

  void _setCadence(Cadence c) {
    setState(() => _cadence = c);
    _scheduleNext(); // apply the new cadence immediately
    unawaited(_persistPrefs());
  }

  void _setTheme(String value) {
    final normalized = normalizeAppTheme(value);
    if (normalizeAppTheme(appThemeSpec.value) == normalized) return;
    final updated = QuotaProfile(
      name: _activeProfile.name,
      providers: _activeProfile.providers,
      accounts: _activeProfile.accounts,
      hiddenProviders: _activeProfile.hiddenProviders,
      routingPolicy: _activeProfile.routingPolicy,
      preferenceOrder: _activeProfile.preferenceOrder,
      theme: storedAppTheme(normalized),
      sort: _activeProfile.sort,
    );
    setState(() {
      _themeNotice = null;
      _activeProfile = updated;
      _upsertProfile(updated);
    });
    _assignAppThemeSpec(normalized);
    if (widget._hostIntegration) {
      try {
        saveProfile(updated);
      } catch (_) {}
    }
    unawaited(_persistPrefs());
  }

  void _setSort(ProviderSort s) {
    if (_sort == s) return;
    setState(() => _sort = s);
    _applySize();
    unawaited(_persistPrefs(saveProfileUiState: true));
  }

  void _setAlwaysOnTop(bool value) {
    setState(() => _alwaysOnTop = value);
    if (widget._hostIntegration) windowManager.setAlwaysOnTop(value);
    unawaited(_persistPrefs());
  }

  void _setShowInTaskbar(bool value) {
    setState(() => _showInTaskbar = value);
    if (widget._hostIntegration) windowManager.setSkipTaskbar(!value);
    unawaited(_persistPrefs());
  }

  /// Coalesces alert checks behind one delivery flight. The flight marker is
  /// installed synchronously before alert computation or any transport await,
  /// so a refresh that finishes while a webhook is slow cannot start a second
  /// notification or webhook batch against the same edge state.
  Future<void> _checkAndNotify() {
    final running = _alertCheckFlight;
    if (running != null) {
      _alertCheckPending = true;
      return running.future;
    }
    final flight = Completer<void>();
    _alertCheckFlight = flight;
    _alertCheckPending = false;
    unawaited(_drainAlertChecks(flight));
    return flight.future;
  }

  Future<void> _drainAlertChecks(Completer<void> flight) async {
    try {
      do {
        _alertCheckPending = false;
        await _checkAndNotifyOnce();
      } while (_alertCheckPending && mounted);
    } catch (_) {
      // Alert delivery is best effort and must never break the refresh loop.
    } finally {
      if (identical(_alertCheckFlight, flight)) {
        _alertCheckFlight = null;
      }
      if (!flight.isCompleted) flight.complete();
    }
  }

  Future<void> _checkAndNotifyOnce() async {
    final webhookUrl = _webhookUrl;
    final notificationClient = _notificationClient;
    if (!_enableNotifications && notificationClient != null) {
      await _cancelPendingResetReminders();
    }
    // Local notifications and the alert webhook are independent transports; run
    // when either is active. Alerts are still computed and armed so the
    // edge-trigger stays correct even when only the webhook is on.
    if ((!_enableNotifications || notificationClient == null) &&
        webhookUrl == null) {
      return;
    }
    try {
      final now = DateTime.now();
      final nowSec = now.millisecondsSinceEpoch ~/ 1000;
      final snapshot = _visible;
      // Compute the routing recommendation once so a low-quota alert can point
      // the user at where to send work instead.
      final suggestion = _routeSuggestion(nowSec);

      // Proactive low-quota alerts: fire once when a provider's binding window
      // crosses into red, naming where to route next, using the same
      // edge-triggered engine as `quotabot watch`.
      final alerts = computeAlerts(
        snapshot: snapshot,
        suggestion: suggestion,
        now: nowSec,
        armed: _armed,
        // Alerts remain timely, but cannot carry the UI's advisory caveat.
        includeRoute: _analyticsState == DesktopAnalyticsState.ready,
      );
      _armed = alerts.armed;
      for (final a in alerts.fired) {
        // The notification and the webhook post independently: a notification
        // plugin failure (for example no Windows implementation) must not
        // suppress the webhook or skip the rest of the batch. Both keys carry
        // the account so two accounts of one provider do not collide.
        if (_enableNotifications && notificationClient != null) {
          final notificationBody = desktopQuotaAlertNotificationMessage(
            a,
            snapshot,
            showAccounts: _showAccounts,
          );
          final notificationQuota = snapshot.firstWhere(
            (quota) =>
                quota.provider == a.provider && quota.account == a.account,
          );
          final notificationLabel = desktopNotificationProviderLabel(
            notificationQuota,
            snapshot,
            showAccounts: _showAccounts,
          );
          final id = notificationId(
            '${quotaIdentityKey(a.provider, a.account)}:low',
          );
          try {
            await notificationClient.cancel(id);
            if (_enableNotifications) {
              await notificationClient.show(
                id: id,
                title: 'Low quota',
                body: notificationBody,
                providerLabel: notificationLabel,
              );
              _setNotificationDeliveryFailed(false);
            }
          } catch (_) {
            _setNotificationDeliveryFailed(true);
          }
        }
        if (webhookUrl != null) {
          final poster = widget.alertPoster;
          final result = poster == null
              ? await postAlert(
                  webhookUrl,
                  a.toJson(),
                  allowExternal: _webhookAllowExternal,
                )
              : await poster(
                  webhookUrl,
                  a.toJson(),
                  allowExternal: _webhookAllowExternal,
                );
          _setWebhookDeliveryStatus(result);
        }
      }

      // Scheduled "resets soon" reminders are local notifications only. The
      // pending-request reconciliation removes reminders invalidated by new
      // quota evidence, account visibility, or a changed reset epoch.
      if (_enableNotifications && notificationClient != null) {
        await _reconcileResetReminders(snapshot, now, nowSec);
      }

      // Reset-available alerts: fire once when a provider offers a redeemable
      // off-cycle reset (Codex reset credits), so the user sees the escape hatch
      // the moment it appears instead of only in the card. The edge-trigger and
      // its flap-resistant re-arm rule live in the pure computeResetSignals.
      if (_enableNotifications && notificationClient != null) {
        final resets = computeResetSignals(
          snapshot: [
            for (final quota in snapshot)
              if (canScheduleQuotaResetAlert(quota, nowSec)) quota,
          ],
          armed: _resetArmed,
        );
        _resetArmed
          ..clear()
          ..addAll(resets.armed);
        for (final r in resets.fired) {
          final notificationQuota = snapshot.firstWhere(
            (quota) =>
                quota.provider == r.provider && quota.account == r.account,
          );
          final notificationLabel = desktopNotificationProviderLabel(
            notificationQuota,
            snapshot,
            showAccounts: _showAccounts,
          );
          final id = notificationId(
            '${quotaIdentityKey(r.provider, r.account)}:reset-available',
          );
          try {
            await notificationClient.cancel(id);
            if (!_enableNotifications) break;
            await notificationClient.show(
              id: id,
              title: 'Reset available',
              body: desktopResetAvailableNotificationMessage(
                r,
                snapshot,
                showAccounts: _showAccounts,
              ),
              providerLabel: notificationLabel,
            );
            _setNotificationDeliveryFailed(false);
          } catch (_) {
            _setNotificationDeliveryFailed(true);
          }
        }
      }
    } catch (_) {
      // ignore notif errors
    }
  }

  List<_ResetReminder> _resetReminders(
    List<ProviderQuota> snapshot,
    DateTime now,
    int nowSec,
  ) {
    final reminders = <_ResetReminder>[];
    for (final quota in snapshot) {
      if (!canScheduleQuotaResetAlert(quota, nowSec)) continue;
      for (final window in quota.windows) {
        final resetsAt = window.resetsAt;
        final percent = window.percent;
        if (resetsAt == null || percent == null || percent <= 80) continue;
        final deliveryTime = quotaResetReminderDeliveryTime(
          resetsAt: resetsAt,
          now: now,
        );
        if (deliveryTime == null) continue;
        final key =
            '${quotaIdentityKeyFor(quota)}:${window.label}:$resetsAt:reset';
        final notificationLabel = desktopNotificationProviderLabel(
          quota,
          snapshot,
          showAccounts: _showAccounts,
        );
        reminders.add(
          _ResetReminder(
            id: notificationId(key),
            resetsAt: resetsAt,
            body: '$notificationLabel ${window.label} resets soon',
            providerLabel: notificationLabel,
            deliveryTime: deliveryTime,
          ),
        );
      }
    }
    return reminders;
  }

  Future<void> _reconcileResetReminders(
    List<ProviderQuota> snapshot,
    DateTime now,
    int nowSec,
  ) async {
    final client = _notificationClient;
    if (client == null) return;
    var ledgerChanged = _pruneHandledResetReminders(nowSec);
    final reminders = _resetReminders(snapshot, now, nowSec);
    final scheduled = {
      for (final reminder in reminders)
        if (reminder.deliveryTime.isAfter(now)) reminder.id: reminder,
    };
    final immediate = [
      for (final reminder in reminders)
        if (!reminder.deliveryTime.isAfter(now)) reminder,
    ];
    List<DesktopPendingNotification> pending;
    try {
      pending = await client.pendingNotifications();
    } catch (_) {
      _setNotificationDeliveryFailed(true);
      if (ledgerChanged) await _persistPrefs();
      return;
    }

    final ownedPending = {
      for (final request in pending)
        if (request.isQuotaResetReminder) request.id: request,
    };
    final foreignPendingIds = {
      for (final request in pending)
        if (!request.isQuotaResetReminder) request.id,
    };
    var failed = false;
    for (final entry in ownedPending.entries) {
      if (scheduled.containsKey(entry.key)) continue;
      try {
        await client.cancel(entry.key);
        ledgerChanged =
            _forgetUndeliveredResetReminder(entry.key, nowSec) || ledgerChanged;
      } catch (_) {
        failed = true;
      }
    }
    if (!_enableNotifications) {
      if (ledgerChanged) await _persistPrefs();
      return;
    }

    for (final entry in scheduled.entries) {
      final reminder = entry.value;
      final existing = ownedPending[entry.key];
      if (existing != null &&
          existing.title == 'Quota reset soon' &&
          existing.body == reminder.body) {
        ledgerChanged = _markResetReminderHandled(reminder) || ledgerChanged;
        continue;
      }
      if (existing != null) {
        try {
          await client.cancel(entry.key);
          ledgerChanged =
              _forgetUndeliveredResetReminder(entry.key, nowSec) ||
              ledgerChanged;
        } catch (_) {
          failed = true;
          continue;
        }
      } else if (foreignPendingIds.contains(entry.key)) {
        // IDs are process-wide in the notification plugin. Never overwrite a
        // pending request that does not carry quotabot's exact reset payload.
        failed = true;
        continue;
      }
      try {
        await client.schedule(
          id: reminder.id,
          title: 'Quota reset soon',
          body: reminder.body,
          providerLabel: reminder.providerLabel,
          scheduledDate: reminder.deliveryTime,
        );
        if (_enableNotifications) {
          ledgerChanged = _markResetReminderHandled(reminder) || ledgerChanged;
        } else {
          await client.cancel(reminder.id);
          ledgerChanged =
              _forgetUndeliveredResetReminder(reminder.id, nowSec) ||
              ledgerChanged;
        }
      } catch (_) {
        failed = true;
      }
      if (!_enableNotifications) break;
    }

    if (_enableNotifications) {
      for (final reminder in immediate) {
        if (_handledResetReminders[reminder.id] == reminder.resetsAt) continue;
        try {
          await client.show(
            id: reminder.id,
            title: 'Quota reset soon',
            body: reminder.body,
            providerLabel: reminder.providerLabel,
            payload: quotaResetReminderPayload,
          );
          ledgerChanged = _markResetReminderHandled(reminder) || ledgerChanged;
        } catch (_) {
          failed = true;
        }
        if (!_enableNotifications) break;
      }
    }
    if (ledgerChanged) await _persistPrefs();
    _setNotificationDeliveryFailed(failed);
  }

  Future<void> _cancelPendingResetReminders() async {
    final client = _notificationClient;
    if (client == null) return;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var ledgerChanged = _pruneHandledResetReminders(nowSec);
    try {
      final pending = await client.pendingNotifications();
      var failed = false;
      for (final request in pending) {
        if (!request.isQuotaResetReminder) continue;
        try {
          await client.cancel(request.id);
          ledgerChanged =
              _forgetUndeliveredResetReminder(request.id, nowSec) ||
              ledgerChanged;
        } catch (_) {
          failed = true;
        }
      }
      if (ledgerChanged) await _persistPrefs();
      _setNotificationDeliveryFailed(failed);
    } catch (_) {
      _setNotificationDeliveryFailed(true);
    }
  }

  bool _markResetReminderHandled(_ResetReminder reminder) {
    if (_handledResetReminders[reminder.id] == reminder.resetsAt) return false;
    _handledResetReminders[reminder.id] = reminder.resetsAt;
    if (_handledResetReminders.length > maxHandledResetReminders) {
      final oldest = _handledResetReminders.entries.reduce(
        (a, b) => a.value <= b.value ? a : b,
      );
      _handledResetReminders.remove(oldest.key);
    }
    return true;
  }

  bool _forgetUndeliveredResetReminder(int id, int nowSec) {
    final resetsAt = _handledResetReminders[id];
    if (resetsAt == null || resetsAt <= nowSec) return false;
    _handledResetReminders.remove(id);
    return true;
  }

  bool _pruneHandledResetReminders(int nowSec) {
    final before = _handledResetReminders.length;
    _handledResetReminders.removeWhere((_, resetsAt) => resetsAt <= nowSec);
    while (_handledResetReminders.length > maxHandledResetReminders) {
      final oldest = _handledResetReminders.entries.reduce(
        (a, b) => a.value <= b.value ? a : b,
      );
      _handledResetReminders.remove(oldest.key);
    }
    return before != _handledResetReminders.length;
  }

  void _setWebhookDeliveryStatus(WebhookResult result) {
    if (!mounted) return;
    setState(() {
      _lastWebhookDeliveryStatus = webhookDeliveryStatus(result);
      _lastWebhookDeliveryFailed = !result.ok;
    });
  }

  void _setNotificationDeliveryFailed(bool failed) {
    if (!mounted || _notificationDeliveryFailed == failed) return;
    setState(() => _notificationDeliveryFailed = failed);
  }

  void _toggleNotifications() {
    final enabled = !_enableNotifications;
    setState(() => _enableNotifications = enabled);
    unawaited(_checkAndNotify());
    unawaited(_persistPrefs());
  }

  void _showHelp() => unawaited(_showSetup());

  /// Shows the analytics body in this window, under the same header and menu.
  /// Short content-hugged quota windows grow to a useful display-bounded
  /// viewport; Analytics still scrolls when the host grants less space.
  void _showFleet({FleetRange initialRange = FleetRange.now}) {
    setState(() {
      _showingAnalytics = true;
      _analyticsRange = initialRange;
    });
    _applySize();
  }

  void _closeFleet() {
    setState(() => _showingAnalytics = false);
    _applySize();
  }

  /// Compact setup/help panel: every provider account from the latest snapshot
  /// with its account/plan metadata, live status, inline Connect for actionable
  /// login failures, and one-click actions to add Codex/Grok/Antigravity
  /// accounts. Reachable from the help button; never pops up on its own.
  /// All path/state reads are portable, so it works the same on every OS.
  Future<void> _showSetup() async {
    // Mid-connect providers; declared outside the builder so it survives the
    // StatefulBuilder rebuilds.
    final connecting = <String>{};
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final chrome = AppChromeTheme.of(ctx);
        final muted = chrome.muted;
        final fg = chrome.foreground;
        return StatefulBuilder(
          builder: (ctx, setDlg) {
            final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            final setupRows = _currentSetupRows(now);
            final setupCounts = _providerCounts(setupRows);
            final addableProviders = <(String, String)>[
              if (_canConnectInApp('codex')) ('codex', 'Codex'),
              if (_canConnectInApp('grok')) ('grok', 'Grok'),
              if (_canConnectInApp('antigravity'))
                ('antigravity', 'Antigravity'),
            ];
            return Dialog(
              backgroundColor: chrome.scaffold,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: BorderSide(color: chrome.border),
              ),
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 24,
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 390,
                  maxHeight: 520,
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Providers',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.title,
                                fontWeight: FontWeight.w700,
                                color: fg,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Close providers',
                            icon: Icon(
                              Icons.close_rounded,
                              size: 18,
                              color: muted,
                            ),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 28,
                              minHeight: 28,
                            ),
                            onPressed: () => Navigator.of(ctx).pop(),
                          ),
                        ],
                      ),
                      Flexible(
                        child: SingleChildScrollView(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Quota reads use metadata only and spend no '
                                'model tokens. Cards distinguish account-wide, '
                                'this-machine, cached, and unavailable '
                                'evidence.',
                                style: TextStyle(
                                  fontSize: AppType.bodySmall,
                                  height: 1.3,
                                  color: muted,
                                ),
                              ),
                              const SizedBox(height: 8),
                              for (final q in setupRows)
                                _setupRow(
                                  ctx,
                                  q,
                                  muted,
                                  fg,
                                  connecting,
                                  setDlg,
                                  showAccount: quotaShouldDisambiguateAccount(
                                    q,
                                    setupCounts,
                                  ),
                                ),
                              if (addableProviders.isNotEmpty) ...[
                                const SizedBox(height: 10),
                                Divider(height: 1, color: chrome.border),
                                const SizedBox(height: 10),
                                Text(
                                  'Connect or add account',
                                  style: TextStyle(
                                    fontSize: AppType.bodySmall,
                                    fontWeight: FontWeight.w600,
                                    color: fg,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'Sign in via browser or device code to keep '
                                  'account-wide quota live without keeping '
                                  'the CLI open.',
                                  style: TextStyle(
                                    fontSize: AppType.caption,
                                    height: 1.3,
                                    color: muted,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final (id, name) in addableProviders)
                                      ActionChip(
                                        avatar: connecting.contains(id)
                                            ? const SizedBox(
                                                width: 14,
                                                height: 14,
                                                child:
                                                    CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                    ),
                                              )
                                            : ProviderLogo(
                                                id,
                                                size: 14,
                                                color: fg,
                                              ),
                                        label: Text(
                                          'Add $name',
                                          style: TextStyle(
                                            fontSize: AppType.caption,
                                            color: fg,
                                          ),
                                        ),
                                        backgroundColor: chrome.card,
                                        side: BorderSide(color: chrome.border),
                                        onPressed: connecting.contains(id)
                                            ? null
                                            : () async {
                                                setDlg(
                                                  () => connecting.add(id),
                                                );
                                                await _connectAndValidate(id);
                                                if (ctx.mounted) {
                                                  setDlg(
                                                    () => connecting.remove(id),
                                                  );
                                                }
                                              },
                                      ),
                                  ],
                                ),
                              ],
                              const SizedBox(height: 8),
                              Text(
                                'Tip: right-click any card to see its account, '
                                'refresh, connect, or hide it.',
                                style: TextStyle(
                                  fontSize: AppType.caption,
                                  color: muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  List<ProviderQuota> _currentSetupRows(int now) {
    final source = _setupData.isEmpty ? _data : _setupData;
    final rowsByAccount = <String, ProviderQuota>{};
    for (final quota in source) {
      final key = quotaDisplayKey(quota);
      final current = rowsByAccount[key];
      if (current == null ||
          _setupRowRank(quota, now) > _setupRowRank(current, now)) {
        rowsByAccount[key] = quota;
      }
    }
    return rowsByAccount.values.toList();
  }

  static int _setupRowRank(ProviderQuota quota, int now) {
    if (isTrustedQuotaEvidenceAt(quota, now)) return 5;
    if (isLocalRuntimeAvailableAt(quota, now)) return 4;
    if (quota.ok &&
        !quota.stale &&
        quota.suspect == null &&
        quota.driftReason == null &&
        quota.sourceClassViolation == null &&
        quota.asOf > 0 &&
        quota.asOf <= now + kQuotaEvidenceClockSkewSeconds &&
        quota.sourceClass == ProviderSourceClass.statusOnly &&
        (quota.status ?? '').isNotEmpty) {
      return 3;
    }
    if (quota.stale && quota.windows.isNotEmpty) return 2;
    if (quota.ok) return 1;
    return 0;
  }

  Widget _setupRow(
    BuildContext ctx,
    ProviderQuota q,
    Color muted,
    Color fg,
    Set<String> connecting,
    StateSetter setDlg, {
    required bool showAccount,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final (label, color) = _stateChip(
      q,
      now,
      errorColor: Theme.of(ctx).colorScheme.error,
    );
    final canConnect = _canConnectInApp(q.provider);
    final needsConnection = canConnect && providerNeedsConnection(q);
    final busy = connecting.contains(q.provider);
    final displayLabel = showAccount
        ? '${q.displayName} (${quotaAccountDisplayLabel(q.account)})'
        : q.displayName;
    final subtitleParts = <String>[
      if (!showAccount && !q.isLocal && quotaHasSpecificAccount(q))
        quotaAccountDisplayLabel(q.account),
      if (q.plan != null && q.plan!.trim().isNotEmpty) q.plan!.trim(),
    ];
    final subtitle = subtitleParts.isEmpty ? null : subtitleParts.join(' - ');
    final state = Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Semantics(
        label: label,
        excludeSemantics: true,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: AppType.caption, color: color),
        ),
      ),
    );
    final Widget action = busy
        ? Semantics(
            label: 'Connecting $displayLabel',
            liveRegion: true,
            child: const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        : needsConnection
        ? TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 30),
            ),
            onPressed: () async {
              setDlg(() => connecting.add(q.provider));
              await _connectAndValidate(q.provider, account: q.account);
              if (ctx.mounted) setDlg(() => connecting.remove(q.provider));
            },
            child: const Text(
              'Connect',
              style: TextStyle(fontSize: AppType.bodySmall),
            ),
          )
        : IconButton(
            tooltip: 'Set up $displayLabel',
            icon: Icon(Icons.help_outline_rounded, size: 16, color: muted),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            onPressed: () => _showProviderSetup(q),
          );
    final Widget titleColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          displayLabel,
          style: TextStyle(fontSize: AppType.subtitle, color: fg),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        if (subtitle != null)
          Text(
            subtitle,
            style: TextStyle(fontSize: AppType.small, color: muted),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
      ],
    );
    final largeText = MediaQuery.textScalerOf(ctx).scale(10) > 14;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: largeText
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    ProviderLogo(q.provider, size: 18, color: fg),
                    const SizedBox(width: 9),
                    Expanded(child: titleColumn),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 27),
                  child: Row(
                    children: [
                      Expanded(child: state),
                      const SizedBox(width: 8),
                      action,
                    ],
                  ),
                ),
              ],
            )
          : Row(
              children: [
                ProviderLogo(q.provider, size: 18, color: fg),
                const SizedBox(width: 9),
                Expanded(child: titleColumn),
                Flexible(child: state),
                const SizedBox(width: 8),
                action,
              ],
            ),
    );
  }

  /// Runs quotabot's own login for a provider, then re-collects so the setup
  /// row reflects the new state. When an account-specific row initiated the
  /// flow, only that same account identity can satisfy validation.
  Future<bool> _connectAndValidate(String provider, {String? account}) async {
    final messenger = ScaffoldMessenger.of(context);
    final label = switch (provider) {
      'antigravity' => 'Antigravity',
      'codex' => 'Codex',
      'grok' => 'Grok',
      _ => provider,
    };
    try {
      final connector = widget.providerConnector;
      if (connector != null) {
        if (provider != 'antigravity' &&
            provider != 'codex' &&
            provider != 'grok') {
          return false;
        }
        await connector(provider);
      } else if (provider == 'codex') {
        await OpenAiAuth().loginLoopback(
          showUrl: (url) {
            if (!mounted) return;
            showDialog<void>(
              context: context,
              builder: (c) => AlertDialog(
                title: const Text('Connect Codex'),
                content: SelectableText(
                  'If the browser does not open, visit this URL:\n\n$url',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('OK'),
                  ),
                ],
              ),
            );
          },
        );
      } else if (provider == 'antigravity') {
        await GoogleAuth().loginLoopback(
          showUrl: (url) {
            if (!mounted) return;
            showDialog<void>(
              context: context,
              builder: (c) => AlertDialog(
                title: const Text('Connect Antigravity'),
                content: SelectableText(
                  'If the browser does not open, visit this URL:\n\n$url',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('OK'),
                  ),
                ],
              ),
            );
          },
        );
      } else if (provider == 'grok') {
        await XaiAuth().deviceLogin(
          prompt: (url, code) {
            if (!mounted) return;
            showDialog<void>(
              context: context,
              builder: (c) => AlertDialog(
                title: const Text('Connect Grok'),
                content: SelectableText(
                  'Open this URL and confirm the code:\n\n$url\n\ncode: $code',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('OK'),
                  ),
                ],
              ),
            );
          },
        );
      } else {
        return false;
      }
      // A refresh already in progress may have started before login completed,
      // so wait for it and then force one collection that sees the new account.
      final priorRefresh = _refreshInFlight;
      if (priorRefresh != null) await priorRefresh;
      await _refresh();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final live = _data
          .where(
            (quota) =>
                quota.provider == provider &&
                isTrustedQuotaEvidenceAt(quota, now) &&
                providerHeadroom(quota, now) != null,
          )
          .toList(growable: false);
      final target = account?.trim();
      final hasSpecificTarget =
          target != null &&
          target.isNotEmpty &&
          !genericAccountLabels.contains(target.toLowerCase());
      final ok = !hasSpecificTarget
          ? live.isNotEmpty
          : live.any((quota) => quota.account == target);
      final message = ok
          ? '$label connected'
          : hasSpecificTarget && live.isNotEmpty
          ? '$label connected, but the selected account is still unconfirmed'
          : '$label not live yet';
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(message)));
      }
      return ok;
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text('Could not connect $label')),
        );
      }
      return false;
    }
  }

  static bool _canConnectProvider(String provider) {
    if (provider == 'codex' || provider == 'grok') return true;
    if (provider != 'antigravity') return false;
    final auth = GoogleAuth();
    return auth.clientId.isNotEmpty && auth.clientSecret.isNotEmpty;
  }

  /// Short status label and color for the setup list.
  (String, Color) _stateChip(
    ProviderQuota q,
    int now, {
    required Color errorColor,
  }) => desktopProviderStateChip(
    q,
    now,
    chrome: AppChromeTheme.of(context),
    errorColor: errorColor,
  );

  Widget _iconButton(
    IconData icon,
    Color color,
    VoidCallback? onTap, {
    required String tooltip,
    FocusNode? focusNode,
  }) => AppChromeIconButton(
    icon: icon,
    color: color,
    onTap: onTap,
    tooltip: tooltip,
    focusNode: focusNode,
  );
}

/// Display order for the desktop fleet under [sort].
///
/// Pure and clock-free so the ordering rules are testable directly: the caller
/// supplies [now]. Quota-bearing (or failing) cloud rows lead, then local
/// runtimes, then idle cloud with no windows. A ready Ollama is not buried
/// under Cursor with no live data, and locals still do not compete on a
/// percentage they do not have.
List<ProviderQuota> orderProvidersForDisplay(
  List<ProviderQuota> visible,
  ProviderSort sort,
  int now,
) {
  final list = List<ProviderQuota>.from(visible);
  if (list.length <= 1) return list;

  // Dart's List.sort is not stable, and the caller recomputes this on every
  // build, so rows a sort cannot separate - two providers at the same headroom,
  // or the whole unrankable group - could swap places between repaints. Every
  // comparator below falls through to one total tie-break.
  int tieBreak(ProviderQuota a, ProviderQuota b) {
    final byName = a.displayName.toLowerCase().compareTo(
      b.displayName.toLowerCase(),
    );
    return byName != 0 ? byName : a.account.compareTo(b.account);
  }

  switch (sort) {
    case ProviderSort.alphabetical:
      list.sort(tieBreak);
      break;
    case ProviderSort.mostAvailable:
      list.sort((a, b) {
        // A pool that denies requests is not available whatever it measures,
        // so it ranks below every admitted row rather than leading the list on
        // headroom the caller cannot spend.
        final blockedA = a.requestAdmission.blocksRequests;
        final blockedB = b.requestAdmission.blocksRequests;
        if (blockedA != blockedB) return blockedA ? 1 : -1;
        final ha = isTrustedQuotaEvidenceAt(a, now)
            ? desktopProviderDisplayHeadroom(a, now).headroom ?? -1.0
            : -1.0;
        final hb = isTrustedQuotaEvidenceAt(b, now)
            ? desktopProviderDisplayHeadroom(b, now).headroom ?? -1.0
            : -1.0;
        final byHeadroom = hb.compareTo(ha); // highest headroom first
        return byHeadroom != 0 ? byHeadroom : tieBreak(a, b);
      });
      break;
    case ProviderSort.mostUsed:
      list.sort((a, b) {
        // Untrusted and unmeasured rows keep the 101 sentinel so they sink
        // below every real reading rather than posing as fully consumed.
        final ha = isTrustedQuotaEvidenceAt(a, now)
            ? desktopProviderDisplayHeadroom(a, now).headroom ?? 101.0
            : 101.0;
        final hb = isTrustedQuotaEvidenceAt(b, now)
            ? desktopProviderDisplayHeadroom(b, now).headroom ?? 101.0
            : 101.0;
        final byHeadroom = ha.compareTo(hb); // lowest headroom (most used)
        return byHeadroom != 0 ? byHeadroom : tieBreak(a, b);
      });
      break;
    case ProviderSort.defaultOrder:
      break;
  }
  return [
    ...list.where((q) => !q.isLocal && !isIdleCloudQuota(q)),
    ...list.where((q) => q.isLocal),
    ...list.where(isIdleCloudQuota),
  ];
}

typedef _WebhookSettings = ({String url, bool allowExternal});

class _WebhookDialog extends StatefulWidget {
  final String initialUrl;
  final bool initialAllowExternal;
  final String? lastDeliveryStatus;
  final bool? lastDeliveryFailed;

  const _WebhookDialog({
    required this.initialUrl,
    required this.initialAllowExternal,
    required this.lastDeliveryStatus,
    required this.lastDeliveryFailed,
  });

  @override
  State<_WebhookDialog> createState() => _WebhookDialogState();
}

class _WebhookDialogState extends State<_WebhookDialog> {
  late final TextEditingController _controller;
  late bool _allowExternal;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialUrl);
    _allowExternal = widget.initialAllowExternal;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final url = _controller.text.trim();
    final needsExternal = url.isNotEmpty && !isLoopbackUrl(url);
    final blocked = needsExternal && !_allowExternal;
    return AlertDialog(
      title: const Text('Alert webhook'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'POST low-quota alerts as quotabot.alert.v1 JSON (quota '
              'metadata only). Leave blank to disable.',
              style: TextStyle(fontSize: AppType.caption),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'http://127.0.0.1:9000/quota',
                isDense: true,
              ),
              style: const TextStyle(fontSize: AppType.body),
              onChanged: (_) => setState(() {}),
            ),
            CheckboxListTile(
              value: _allowExternal,
              onChanged: (value) =>
                  setState(() => _allowExternal = value ?? false),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text(
                'Allow an external (non-loopback) host',
                style: TextStyle(fontSize: AppType.caption),
              ),
            ),
            if (widget.lastDeliveryStatus != null) ...[
              const SizedBox(height: 4),
              Semantics(
                liveRegion: true,
                child: Text(
                  widget.lastDeliveryStatus!,
                  style: TextStyle(
                    fontSize: AppType.label,
                    color: widget.lastDeliveryFailed ?? false
                        ? AppChromeTheme.of(context).caution
                        : null,
                  ),
                ),
              ),
            ],
            if (blocked)
              Semantics(
                liveRegion: true,
                child: Text(
                  'This host is not loopback; enable the option above to use it.',
                  style: TextStyle(
                    fontSize: AppType.label,
                    color: AppChromeTheme.of(context).caution,
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: blocked
              ? null
              : () => Navigator.of(context).pop((
                  url: _controller.text.trim(),
                  allowExternal: _allowExternal,
                )),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _AccountGroupHeader extends StatelessWidget {
  final String? account;
  final int count;

  const _AccountGroupHeader({required this.account, required this.count});

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final label = account == null
        ? 'default and local'
        : quotaAccountDisplayLabel(account!);
    return Row(
      children: [
        Icon(Icons.account_circle_outlined, size: 14, color: chrome.muted),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppType.caption,
              fontWeight: FontWeight.w700,
              color: chrome.foreground,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Container(height: 1, width: 34, color: chrome.border),
        const SizedBox(width: 8),
        Text(
          '$count ${count == 1 ? 'provider' : 'providers'}',
          style: TextStyle(fontSize: AppType.label, color: chrome.muted),
        ),
      ],
    );
  }
}

/// Adds desktop keyboard activation and a visible focus ring to provider cards
/// that can reveal analytics. The card keeps its mouse and context-menu gestures
/// in [child]; this wrapper only handles focus, Enter, Space, and semantics.
class _FocusableProviderCard extends StatefulWidget {
  final bool enabled;
  final String label;
  final bool expanded;
  final VoidCallback? onActivate;
  final Widget child;

  const _FocusableProviderCard({
    required this.enabled,
    required this.label,
    required this.expanded,
    required this.onActivate,
    required this.child,
  });

  @override
  State<_FocusableProviderCard> createState() => _FocusableProviderCardState();
}

class _FocusableProviderCardState extends State<_FocusableProviderCard> {
  bool _showFocus = false;
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled || widget.onActivate == null) return widget.child;
    final primary = Theme.of(context).colorScheme.primary;
    // Focus wins with a full ring; a plain hover gets a quieter accent edge so
    // the card reads as interactive without competing with the keyboard focus.
    final borderColor = _showFocus
        ? primary
        : _hover
        ? primary.withValues(alpha: 0.45)
        : Colors.transparent;
    return Semantics(
      container: true,
      label: widget.label,
      hint: 'Press Enter or Space to toggle analytics',
      button: true,
      expanded: widget.expanded,
      onTap: widget.onActivate,
      child: FocusableActionDetector(
        enabled: true,
        mouseCursor: SystemMouseCursors.click,
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onActivate!();
              return null;
            },
          ),
        },
        onShowFocusHighlight: (show) {
          if (_showFocus != show) setState(() => _showFocus = show);
        },
        onShowHoverHighlight: (hover) {
          if (_hover != hover) setState(() => _hover = hover);
        },
        child: AnimatedContainer(
          duration: MediaQuery.maybeOf(context)?.disableAnimations ?? false
              ? Duration.zero
              : const Duration(milliseconds: 130),
          curve: Curves.easeOut,
          foregroundDecoration: BoxDecoration(
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: borderColor, width: _showFocus ? 2 : 1.5),
          ),
          child: widget.child,
        ),
      ),
    );
  }
}

String _providerPlanTitle(String raw) {
  final cleaned = raw.trim().replaceAll(RegExp(r'[_-]+'), ' ');
  final normalized = cleaned.toLowerCase();
  return switch (normalized) {
    'team premium' => 'Team Premium',
    'team standard' => 'Team Standard',
    'ai pro' => 'AI Pro',
    'chatgpt plus' => 'ChatGPT Plus',
    _ when cleaned == normalized =>
      cleaned
          .split(RegExp(r'\s+'))
          .where((word) => word.isNotEmpty)
          .map((word) => '${word[0].toUpperCase()}${word.substring(1)}')
          .join(' '),
    _ => cleaned,
  };
}

class ProviderTile extends StatelessWidget {
  final ProviderQuota quota;
  final Color cardColor;
  final List<ProviderQuota> history;
  final Insights? insights;
  final List<List<double?>>? heatmap;
  final bool expanded;
  final VoidCallback? onToggle;
  final void Function(Offset globalPosition)? onContextMenu;

  /// Starts an in-app login for providers that support quotabot's own grant
  /// (Grok, Antigravity). Null when the provider cannot be connected from the
  /// GUI, which hides the inline Reconnect affordance.
  final VoidCallback? onConnect;
  final bool showAccounts;
  final int? nowEpochSeconds;
  final Map<String, FitrModelEvidence> fitrEvidence;
  const ProviderTile({
    super.key,
    required this.quota,
    required this.cardColor,
    this.history = const [],
    this.insights,
    this.heatmap,
    this.expanded = false,
    this.onToggle,
    this.onContextMenu,
    this.onConnect,
    this.showAccounts = true,
    this.nowEpochSeconds,
    this.fitrEvidence = const {},
  });

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final muted = chrome.muted;
    final fg = chrome.foreground;
    final now =
        nowEpochSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // A promoted Antigravity model cluster is the binding spend. Hide an
    // unused summary bar on that card so a zeroed 5h bucket is not painted as
    // 100% free beside it. Other providers keep every window.
    final shownWindows = quota.windows.any((window) => window.label == 'models')
        ? doctorVisibleWindows(quota, now)
        : quota.windows;
    final views = shownWindows.map((w) => _view(quota, w, now)).toList();
    final completeWindowEvidence = quota.windows.every((window) {
      final percent = window.percent;
      return percent != null &&
          percent.isFinite &&
          percent >= 0 &&
          percent <= 100;
    });

    // Binding constraint from pure analysis. A spent longer window overrides
    // shorter ones so the display never shows healthy when the binding cap is spent.
    final bindingWin = bindingWindow(quota, now);
    WinView? binding;
    if (bindingWin != null) {
      binding = _view(quota, bindingWin, now);
    }
    final trustedEvidence = isTrustedQuotaEvidenceAt(quota, now);
    final localReachable =
        isLocalRuntimeReachableAt(quota, now) && quota.error == null;
    final localReady = isLocalRuntimeAvailableAt(quota, now);
    final localLoaded =
        localReady && quota.localGenerationReadiness == 'loaded';
    final blocked = binding != null && binding.exhausted;
    final openPoolHeadroom = blocked
        ? openDisagreementPoolHeadroom(quota, now)
        : null;
    final partialOpenPool = openPoolHeadroom != null;
    final antigravityNamedPools = quota.provider == antigravityProviderId
        ? orderedDisagreementPoolsForDisplay(
            disagreementModelQuotas(quota, now),
          )
        : const <ModelQuota>[];
    final showAntigravityNamedPools =
        !quota.isLocal &&
        quota.windows.isNotEmpty &&
        completeWindowEvidence &&
        antigravityNamedPools.isNotEmpty;
    // When a spent short window blocks the card, a longer window that still has
    // room is the constraint the user faces after the short one resets - show it
    // instead of hiding it behind the "spent" line.
    final secondaryWin = blocked ? secondaryVisibleWindow(quota, now) : null;
    final driftColor = chrome.error;
    final statusColor = quota.isLocal
        ? !localReachable
              ? muted
              : localLoaded
              ? chrome.success
              : chrome.info
        : quota.driftReason != null
        ? driftColor
        : quota.suspect != null
        ? chrome.warning
        : quota.requestAdmission.blocksRequests
        ? muted
        : binding == null
        ? muted
        : partialOpenPool
        ? chrome.warning
        : quota.pipeHealth == providerPipeHealthThrottled &&
              quota.stale &&
              binding.remaining >= 50
        ? chrome.warning
        : _availColor(binding.remaining, chrome);
    final hasInsights = insights != null && insights!.samples > 0;
    // The tight default shows only the binding windows. Any card can expand to
    // reveal its provenance line, model-specific quota, and analytics, so the
    // affordance is offered whenever a toggle is wired, not just for insights.
    final expandable = onToggle != null;
    // Detail is hidden only when there is a working toggle to bring it back. A
    // non-interactive tile (no toggle wired) shows everything so nothing becomes
    // permanently unreachable behind an affordance that is not there.
    final showDetail = expanded || !expandable;
    final scopedModelQuotas = showAntigravityNamedPools
        ? sparseScopedModelQuotas(quota, glance: !showDetail, now: now)
        : showDetail
        ? desktopDetailScopedModelQuotas(quota, now: now)
        : desktopScopedModelQuotas(quota, now: now);
    final trustLine = desktopProviderTrustLine(quota, now);
    final trustDetail = desktopProviderTrustDetail(quota, now);
    final rawPlan = quota.plan?.trim();
    final planLabel = rawPlan == null || rawPlan.isEmpty
        ? null
        : rawPlan.toLowerCase().replaceAll(RegExp(r'[_-]+'), ' ');
    final planDetail = planLabel == null
        ? null
        : 'Plan: ${_providerPlanTitle(rawPlan!)}';
    // A redeemable off-cycle reset is the most actionable thing on a tight card,
    // so it renders as a prominent green banner, not a muted detail line.
    final resetMessage = resetAvailableMessage(quota);
    final evidenceLabel = quota.driftReason != null
        ? 'last trusted'
        : quota.stale
        ? 'last known'
        : !trustedEvidence
        ? 'unverified'
        : null;

    // A glance-layer forward-looking note on the binding window, in plain
    // language backed by the calibrated forecast and matching what `quotabot
    // top` shows. Shown only when a real burn signal exists; quotabot never
    // invents one. The strand probability needs the burn standard error, so it
    // appears once there is enough history; otherwise the runway estimate does.
    final forecast =
        (quota.isLocal ||
            !trustedEvidence ||
            quota.requestAdmission.blocksRequests ||
            blocked ||
            binding == null ||
            !hasInsights)
        ? null
        : classifyForecast(
            strandProbability: strandProbability(
              binding.remaining,
              insights!.burnPerHour,
              insights!.burnSePerHour,
              binding.resetsAt,
              now,
            ),
            burnPerHour: insights!.burnPerHour,
            headroom: binding.remaining,
          );

    final accountLabel = quotaAccountDisplayLabel(quota.account);
    final showGlanceAccount =
        showAccounts && quotaAccountBelongsOnGlance(quota.account);
    final showDetailAccount =
        !quota.isLocal && hasSpecificQuotaAccount(quota.account);
    final cardLabel = showGlanceAccount
        ? '${quota.displayName} ($accountLabel) quota card'
        : '${quota.displayName} quota card';
    return _FocusableProviderCard(
      enabled: expandable,
      label: cardLabel,
      expanded: expanded,
      onActivate: onToggle,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: expandable ? onToggle : null,
        onSecondaryTapDown: onContextMenu == null
            ? null
            : (d) => onContextMenu!(d.globalPosition),
        onLongPressStart: onContextMenu == null
            ? null
            : (d) => onContextMenu!(d.globalPosition),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
          decoration: BoxDecoration(
            color: cardColor,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: chrome.tileBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  ProviderLogo(quota.provider, size: 20, color: fg),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      quota.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.subtitle,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (quota.isLocal)
                    _Dot(statusColor)
                  else if (quota.windows.isNotEmpty)
                    _Dot(statusColor),
                  if (planLabel != null) ...[
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 104),
                      child: Semantics(
                        label: planDetail,
                        excludeSemantics: true,
                        child: Tooltip(
                          message: planDetail!,
                          excludeFromSemantics: true,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: muted.withValues(alpha: 0.13),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              planLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.small,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.3,
                                color: muted,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (expandable) ...[
                    const SizedBox(width: 4),
                    AnimatedRotation(
                      // One chevron that rotates, so expand and collapse read as
                      // the same control moving rather than two different icons.
                      turns: expanded ? 0.5 : 0,
                      duration:
                          MediaQuery.maybeOf(context)?.disableAnimations ??
                              false
                          ? Duration.zero
                          : const Duration(milliseconds: 160),
                      curve: Curves.easeOut,
                      child: Icon(
                        Icons.expand_more_rounded,
                        size: 14,
                        color: muted,
                      ),
                    ),
                  ],
                ],
              ),
              if (showDetail && showDetailAccount)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    'Account: $accountLabel',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.small,
                      fontWeight: FontWeight.w500,
                      color: muted,
                    ),
                  ),
                ),
              if (showDetail)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Semantics(
                    label: trustDetail,
                    excludeSemantics: true,
                    child: Tooltip(
                      message: trustDetail,
                      excludeFromSemantics: true,
                      child: Text(
                        trustLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.small,
                          fontWeight: FontWeight.w500,
                          color: muted,
                        ),
                      ),
                    ),
                  ),
                ),
              if (quota.suspect != null && quota.driftReason == null)
                _providerSuspectRow(quota.suspect!, chrome.warning),
              if (requestAdmissionLabel(quota.requestAdmission)
                  case final admission?)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    admission,
                    style: TextStyle(
                      fontSize: AppType.small,
                      fontWeight: FontWeight.w600,
                      color: muted,
                    ),
                  ),
                ),
              if (resetMessage != null)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Row(
                    children: [
                      Icon(
                        Icons.refresh_rounded,
                        size: 13,
                        color: chrome.success,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          resetMessage,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.small,
                            fontWeight: FontWeight.w600,
                            color: chrome.success,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (quota.driftReason != null)
                _providerDriftRow(
                  quota.driftReason!,
                  driftColor,
                  hasTrustedWindows: quota.hasWindows,
                ),
              // Surface in-app login only for an explicit authentication
              // failure. Spent quota, throttling, outages, cached evidence,
              // and drift cannot be repaired by reconnecting.
              if (onConnect != null && providerNeedsConnection(quota))
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: onConnect,
                      icon: const Icon(Icons.login_rounded, size: 14),
                      label: const Text('Connect'),
                      style: TextButton.styleFrom(
                        foregroundColor: chrome.info,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        textStyle: const TextStyle(
                          fontSize: AppType.small,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              const SizedBox(height: 10),
              if (quota.isLocal)
                (localReachable
                    ? _localRow(
                        quota,
                        muted,
                        fg,
                        chrome,
                        ready: localReady,
                        loaded: localLoaded,
                        showDetail: showDetail,
                      )
                    : _noData(quota.error ?? 'unreachable', muted))
              else if (quota.windows.isEmpty)
                ((quota.status ?? '').isNotEmpty
                    ? _statusOnlyRow(quota, muted, fg, showDetail: showDetail)
                    : _noData(
                        providerFailureSummary(quota),
                        muted,
                        detail: quota.error,
                      ))
              else if (!completeWindowEvidence)
                _noData(
                  'quota balance unavailable - not used for routing',
                  muted,
                )
              else if (showAntigravityNamedPools) ...[
                if (showDetail) _namedPoolHeading(muted),
                for (var i = 0; i < antigravityNamedPools.length; i++)
                  Padding(
                    padding: EdgeInsets.only(
                      bottom: i == antigravityNamedPools.length - 1 ? 0 : 8,
                    ),
                    child: _antigravityPoolRow(
                      antigravityNamedPools[i],
                      muted: muted,
                      fg: fg,
                      evidenceLabel: desktopScopedModelEvidenceLabel(
                        quota,
                        antigravityNamedPools[i],
                        now,
                      ),
                      rateLimited:
                          quota.pipeHealth == providerPipeHealthThrottled &&
                          quota.stale,
                      showMeter: hasDisplayableStaleMeterAt(quota, now),
                      largeText:
                          MediaQuery.textScalerOf(context).scale(10) > 14,
                    ),
                  ),
              ] else if (blocked) ...[
                _blockedRow(
                  binding,
                  now,
                  muted,
                  chrome,
                  evidenceLabel: evidenceLabel,
                  requestsBlocked: quota.requestAdmission.blocksRequests,
                  openPoolHeadroom: openPoolHeadroom,
                  largeText: MediaQuery.textScalerOf(context).scale(10) > 14,
                ),
                if (secondaryWin != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: WindowBar(
                      view: _view(quota, secondaryWin, now),
                      muted: muted,
                      fg: fg,
                      evidenceLabel: evidenceLabel,
                      requestsBlocked: quota.requestAdmission.blocksRequests,
                      rateLimited:
                          quota.pipeHealth == providerPipeHealthThrottled &&
                          quota.stale,
                      showMeter: hasDisplayableStaleMeterAt(quota, now),
                    ),
                  ),
              ] else
                ...views.map(
                  (v) => Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: WindowBar(
                      view: v,
                      muted: muted,
                      fg: fg,
                      evidenceLabel: evidenceLabel,
                      requestsBlocked: quota.requestAdmission.blocksRequests,
                      rateLimited:
                          quota.pipeHealth == providerPipeHealthThrottled &&
                          quota.stale,
                      showMeter: hasDisplayableStaleMeterAt(quota, now),
                    ),
                  ),
                ),
              if (crowdedModelUsageGlance(quota, now) case final crowded?)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    crowded,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.small,
                      fontWeight: FontWeight.w600,
                      color: chrome.warning,
                    ),
                  ),
                ),
              if (quota.isLocal && showDetail)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: LocalModelDetailsButton(
                    quota: quota,
                    now: now,
                    fitrEvidence: fitrEvidence,
                  ),
                ),
              // Retained quota is the useful primary signal. A spent window
              // already names the spend and its reset, so a generic "last
              // known, refresh failed" line under it only repeats that fact.
              // A rate limit, outage, or sign-in repair still gets its note.
              if (!quota.isLocal &&
                  quota.hasWindows &&
                  quota.stale &&
                  quota.driftReason == null &&
                  quota.error?.isNotEmpty == true &&
                  !staleRefreshRepeatsSpentWindow(quota, now))
                _providerStaleFailureRow(
                  quota,
                  driftColor,
                  chrome,
                  showingLastKnown: !spentResetStillAhead(quota, now),
                ),
              if (showDetail &&
                  !quota.isLocal &&
                  quota.hasWindows &&
                  quota.details.isNotEmpty)
                for (final detail in quota.details)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      detail,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.caption,
                        fontWeight: FontWeight.w500,
                        color: muted,
                      ),
                    ),
                  ),
              if (scopedModelQuotas.isNotEmpty) ...[
                if (showDetail)
                  quota.provider == antigravityProviderId
                      ? _namedPoolHeading(muted)
                      : _scopedQuotaHeading(quota, muted),
                ...(quota.provider == antigravityProviderId
                        ? [
                            ...scopedModelQuotas.where((m) => !m.exhausted),
                            ...scopedModelQuotas.where((m) => m.exhausted),
                          ]
                        : scopedModelQuotas)
                    .map((modelQuota) {
                      final spendEvidence = claudeFableSpendEvidenceAt(
                        quota,
                        modelQuota.model,
                        now,
                      );
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: _scopedModelQuotaRow(
                          modelQuota,
                          muted: muted,
                          fg: fg,
                          spendEvidence: showDetail ? spendEvidence : null,
                          evidenceLabel: desktopScopedModelEvidenceLabel(
                            quota,
                            modelQuota,
                            now,
                          ),
                          rateLimited:
                              quota.pipeHealth == providerPipeHealthThrottled &&
                              quota.stale,
                          showMeter: hasDisplayableStaleMeterAt(quota, now),
                          showCaption: showDetail,
                          qualifyWindow:
                              quota.provider == antigravityProviderId,
                        ),
                      );
                    }),
              ],
              if (showDetail && forecast != null)
                _forecastRow(forecast, muted, chrome),
              if (showDetail && history.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: () {
                    final avg = averageRecentHeadroom(history, now);
                    return Text(
                      avg == null
                          ? '${history.length} recent checks'
                          : 'usually ~${avg.toStringAsFixed(0)}% free (last ${history.length})',
                      style: TextStyle(
                        fontSize: AppType.caption,
                        fontWeight: FontWeight.w500,
                        color: muted,
                      ),
                    );
                  }(),
                ),
              if (showDetail && hasInsights)
                InsightsPanel(
                  insights: insights!,
                  history: history,
                  heatmap: heatmap,
                  bindingRemaining: binding?.remaining,
                  bindingResetsAt: binding?.resetsAt,
                  muted: muted,
                  fg: fg,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _scopedQuotaHeading(ProviderQuota quota, Color muted) {
    final detail =
        'Model-specific quota. This allowance applies only to the named '
        '${quota.displayName} model and does not replace ${quota.displayName}\'s '
        'shared account limits. An expired allowance remains last observed '
        'until a new provider read.';
    return Padding(
      padding: const EdgeInsets.only(top: 1, bottom: 5),
      child: Semantics(
        container: true,
        label: detail,
        excludeSemantics: true,
        child: Tooltip(
          message: detail,
          excludeFromSemantics: true,
          child: Row(
            children: [
              Icon(Icons.filter_alt_outlined, size: 12, color: muted),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  'Model-specific quota (separate)',
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.small,
                    fontWeight: FontWeight.w600,
                    color: muted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _namedPoolHeading(Color muted) {
    const detail =
        'Named Antigravity pools. Each pool tracks its own weekly and '
        '5-hour limits. An open pool can still take the route.';
    return Padding(
      padding: const EdgeInsets.only(top: 1, bottom: 5),
      child: Semantics(
        container: true,
        label: detail,
        excludeSemantics: true,
        child: Tooltip(
          message: detail,
          excludeFromSemantics: true,
          child: Row(
            children: [
              Icon(Icons.layers_outlined, size: 12, color: muted),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  'Named pools',
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.small,
                    fontWeight: FontWeight.w600,
                    color: muted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _antigravityPoolRow(
    ModelQuota modelQuota, {
    required Color muted,
    required Color fg,
    required String? evidenceLabel,
    required bool showMeter,
    bool rateLimited = false,
    required bool largeText,
  }) {
    final model = modelQuota.model.trim();
    final poolName = model.isEmpty ? 'Named pool' : model;
    final windowLabel = modelQuota.windowLabel?.trim();
    final effectiveWindow = (windowLabel == null || windowLabel.isEmpty)
        ? 'quota'
        : windowLabel;
    final secondaryNote = !modelQuota.exhausted
        ? modelQuota.note?.trim()
        : null;
    final hasSecondary = secondaryNote != null && secondaryNote.isNotEmpty;
    final poolTitle = Text(
      poolName,
      maxLines: largeText ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: AppType.body,
        fontWeight: FontWeight.w600,
        color: modelQuota.exhausted ? muted : fg,
      ),
    );
    final secondaryText = hasSecondary
        ? Text(
            secondaryNote,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppType.caption,
              fontWeight: FontWeight.w500,
              color: muted,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          )
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (largeText) ...[
          poolTitle,
          if (secondaryText != null)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: secondaryText,
            ),
        ] else
          Row(
            children: [
              Expanded(child: poolTitle),
              if (secondaryText != null) ...[
                const SizedBox(width: 8),
                secondaryText,
              ],
            ],
          ),
        const SizedBox(height: 3),
        WindowBar(
          view: WinView(
            effectiveWindow,
            modelQuota.remainingPercent!,
            false,
            modelQuota.resetsAt,
          ),
          muted: muted,
          fg: fg,
          evidenceLabel: evidenceLabel,
          rateLimited: rateLimited,
          showMeter: showMeter,
          labelSpentAsText: true,
        ),
      ],
    );
  }

  Widget _scopedModelQuotaRow(
    ModelQuota modelQuota, {
    required Color muted,
    required Color fg,
    required ScopedModelSpendEvidence? spendEvidence,
    required String? evidenceLabel,
    required bool showMeter,
    bool rateLimited = false,
    bool showCaption = true,
    bool qualifyWindow = false,
  }) {
    final model = modelQuota.model.trim();
    final modelLabel = model.isEmpty ? 'Unnamed model' : model;
    final secondaryNote = qualifyWindow ? modelQuota.note?.trim() : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showCaption && spendEvidence != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Semantics(
              label: '$modelLabel. ${spendEvidence.detail}',
              excludeSemantics: true,
              child: Tooltip(
                message: spendEvidence.detail,
                excludeFromSemantics: true,
                child: Text(
                  spendEvidence.compactLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.caption,
                    fontWeight: FontWeight.w600,
                    color: muted,
                  ),
                ),
              ),
            ),
          ),
        WindowBar(
          view: _modelQuotaView(modelQuota, qualifyWindow: qualifyWindow),
          muted: muted,
          fg: fg,
          evidenceLabel: evidenceLabel,
          rateLimited: rateLimited,
          showMeter: showMeter,
          labelSpentAsText: qualifyWindow,
        ),
        if (secondaryNote != null && secondaryNote.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              secondaryNote,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.caption,
                fontWeight: FontWeight.w500,
                color: muted,
              ),
            ),
          ),
      ],
    );
  }

  Widget _providerSuspectRow(String reason, Color color) {
    final detail =
        'Provider marked this reading for review. It is shown as unverified and '
        'is not used for routing or forecasts. Reason: $reason';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Semantics(
        container: true,
        liveRegion: true,
        label: detail,
        excludeSemantics: true,
        child: Tooltip(
          message: detail,
          excludeFromSemantics: true,
          child: Row(
            children: [
              Icon(Icons.warning_amber_rounded, size: 13, color: color),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  'reading needs review - not used for routing',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.caption,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _providerDriftRow(
    String reason,
    Color color, {
    required bool hasTrustedWindows,
  }) {
    // Keep the glance surface calm: one short label, with the full explanation
    // (and the reason) on hover and for screen readers. The drift diagnostic
    // clears itself on the next clean read, so there is no call to action here.
    final label = hasTrustedWindows
        ? 'provider drift - showing last trusted'
        : 'provider drift - quarantined';
    final detail = hasTrustedWindows
        ? 'Provider drift detected. Showing the last trusted quota; routing is '
              'disabled until a clean read recovers. Reason: $reason'
        : 'Provider drift detected. Legacy quota evidence is quarantined; no '
              'trusted snapshot is available. Reason: $reason';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Semantics(
        container: true,
        liveRegion: true,
        excludeSemantics: true,
        label: detail,
        child: Tooltip(
          message: detail,
          child: Row(
            children: [
              Icon(Icons.error_outline_rounded, size: 13, color: color),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.caption,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _providerStaleFailureRow(
    ProviderQuota quota,
    Color color,
    AppChromeTheme chrome, {
    bool showingLastKnown = true,
  }) {
    final retryLabel = providerRetrySummary(
      quota,
      showingLastKnown: showingLastKnown,
    );
    final retrying = retryLabel != null;
    // Temporary provider pushback stays amber and self-recovering, while the
    // label preserves whether the evidence is throttling or service degradation.
    final throttleColor = chrome.warning;
    final rowColor = retrying ? throttleColor : color;
    final detail = retrying
        ? 'Automatic recovery: $retryLabel. Diagnostic: ${quota.error}'
        : 'The latest live quota read failed. Showing last-known quota; routing '
              'is disabled until a clean read succeeds. Reason: ${quota.error}';
    final label = retryLabel ?? 'quota above is last known - refresh failed';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Semantics(
        container: true,
        liveRegion: true,
        label: detail,
        excludeSemantics: true,
        child: Tooltip(
          message: detail,
          excludeFromSemantics: true,
          child: Row(
            children: [
              Icon(
                retrying
                    ? Icons.hourglass_top_rounded
                    : Icons.cloud_off_rounded,
                size: 13,
                color: rowColor,
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.caption,
                    fontWeight: FontWeight.w600,
                    color: rowColor,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Glance-layer forward-looking note on the binding window, phrased in plain
  /// language from the shared [WindowForecast]. A strand risk is stated as words
  /// (the probability lives a layer down, in the analytics screen), a quieter
  /// drain as an estimated runway. Colored by urgency.
  Widget _forecastRow(WindowForecast f, Color muted, AppChromeTheme chrome) {
    final red = chrome.error;
    final orange = chrome.caution;
    final (String text, Color color, IconData icon) = switch (f.kind) {
      ForecastKind.strand => (
        f.severity >= 2
            ? 'likely to run out before it resets'
            : 'may run out before it resets',
        f.severity >= 2 ? red : orange,
        Icons.warning_amber_rounded,
      ),
      ForecastKind.timeToEmpty => (
        _runwayPhrase(f.hoursToEmpty!),
        muted,
        Icons.schedule_rounded,
      ),
    };
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: AppType.caption,
                fontWeight: FontWeight.w500,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Plain-language runway ("about an hour of usage left" and neighbors). The
  /// coarse buckets are deliberate: this is an estimate, and rounding to a day,
  /// an hour, or a handful of minutes avoids implying a precision it lacks.
  static String _runwayPhrase(double hours) {
    if (hours >= 36) return 'about ${(hours / 24).round()} days of usage left';
    if (hours >= 1.5) return 'about ${hours.round()} hours of usage left';
    if (hours >= 0.75) return 'about an hour of usage left';
    final mins = (hours * 60).round().clamp(1, 59);
    return mins == 1
        ? 'about a minute of usage left'
        : 'about $mins minutes of usage left';
  }

  /// Single collapsed line shown when the binding window is exhausted.
  Widget _blockedRow(
    WinView v,
    int now,
    Color muted,
    AppChromeTheme chrome, {
    String? evidenceLabel,
    bool requestsBlocked = false,
    double? openPoolHeadroom,
    required bool largeText,
  }) {
    final red = chrome.error;
    final partialOpenPool = openPoolHeadroom != null;
    // Cached spend with the reset still ahead uses the same present-tense
    // line as a live spend. The day and time (or a near countdown) is the
    // second fact. Last-known and a failed refresh are not stacked on it.
    final knownSpend =
        evidenceLabel == 'last known' &&
        v.resetsAt != null &&
        v.resetsAt! > now;
    final spentSubject = partialOpenPool ? 'pool spent' : 'spent';
    final pastSpentSubject = partialOpenPool ? 'pool was spent' : 'was spent';
    final status = partialOpenPool && (evidenceLabel == null || knownSpend)
        ? '${openPoolHeadroom.round()}% open - ${v.label} pool spent'
        : evidenceLabel == null || knownSpend
        ? '${v.label} $spentSubject'
        : '${v.label} $pastSpentSubject ($evidenceLabel)';
    final resetPassedWithoutCurrentEvidence =
        evidenceLabel != null && v.resetsAt != null && v.resetsAt! <= now;
    final availability = v.resetsAt == null
        ? ''
        : resetPassedWithoutCurrentEvidence
        ? 'refresh to confirm'
        : knownSpend
        ? resetsLabel(v.resetsAt, now)
        : evidenceLabel == null && !requestsBlocked
        ? partialOpenPool
              ? 'spent pool resets ${backLabel(v.resetsAt, now)}'
              : 'available ${backLabel(v.resetsAt, now)}'
        : 'reset ${backLabel(v.resetsAt, now)}';
    final stateColor = evidenceLabel == 'last trusted'
        ? muted
        : partialOpenPool
        ? chrome.warning
        : red;
    final statusRow = Row(
      children: [
        _Dot(stateColor),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            status,
            style: TextStyle(
              fontSize: AppType.body,
              fontWeight: FontWeight.w600,
              color: stateColor,
            ),
          ),
        ),
      ],
    );
    final availabilityText = Semantics(
      label: availability,
      excludeSemantics: true,
      child: Tooltip(
        message: availability,
        excludeFromSemantics: true,
        child: Text(
          availability,
          maxLines: largeText ? 3 : 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: AppType.caption,
            fontWeight: FontWeight.w600,
            color: muted,
          ),
        ),
      ),
    );
    if (largeText) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          statusRow,
          if (availability.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3, left: 15),
              child: availabilityText,
            ),
        ],
      );
    }
    return Row(
      children: [
        Expanded(child: statusRow),
        if (availability.isNotEmpty) ...[
          const SizedBox(width: 8),
          Flexible(child: availabilityText),
        ],
      ],
    );
  }

  Widget _noData(String? err, Color muted, {String? detail}) {
    final trimmed = err?.trim();
    final msg = trimmed == null || trimmed.isEmpty ? 'no live data' : trimmed;
    final diagnostic = detail?.trim();
    final fullMessage =
        diagnostic == null || diagnostic.isEmpty || diagnostic == msg
        ? msg
        : '$msg. Diagnostic: $diagnostic';
    return Tooltip(
      message: fullMessage,
      excludeFromSemantics: true,
      child: Semantics(
        label: fullMessage,
        excludeSemantics: true,
        child: Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: muted, width: 1.4),
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                msg,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: AppType.caption, color: muted),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _statusOnlyRow(
    ProviderQuota quota,
    Color muted,
    Color fg, {
    required bool showDetail,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.check_circle_outline_rounded, size: 13, color: muted),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                quota.status!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: AppType.caption, color: fg),
              ),
            ),
          ],
        ),
        if (showDetail)
          for (final detail in quota.details)
            Padding(
              padding: const EdgeInsets.only(top: 3, left: 19),
              child: Text(
                detail,
                // Local runtimes carry the longest detail strings in the product
                // - the host memory line names RAM, VRAM, the adapter, and
                // utilization in one sentence - so a single line cut them off
                // mid-figure. Cloud details already had two.
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: AppType.small, color: muted),
              ),
            ),
        if (quota.error?.trim().isNotEmpty == true)
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 19),
            child: _noData(
              providerFailureSummary(quota),
              muted,
              detail: quota.error,
            ),
          ),
      ],
    );
  }

  /// Status block for a local runtime. The collapsed card keeps what is loaded
  /// or ready plus free VRAM. Opened detail adds host RAM, utilization, disk,
  /// and loaded-model context. Local runtimes have no quota to show.
  Widget _localRow(
    ProviderQuota quota,
    Color muted,
    Color fg,
    AppChromeTheme chrome, {
    required bool ready,
    required bool loaded,
    required bool showDetail,
  }) {
    final details = [
      ...localRuntimeGlanceDetails(quota),
      if (showDetail) ...localRuntimeExpandedDetails(quota),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              loaded ? Icons.bolt_rounded : Icons.dns_rounded,
              size: 13,
              color: loaded ? chrome.success : muted,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                localRuntimeStatusLabel(quota),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.caption,
                  fontWeight: FontWeight.w500,
                  color: fg,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              loaded
                  ? 'loaded'
                  : ready && quota.localGenerationReadiness == 'cold'
                  ? 'ready'
                  : 'reachable',
              style: TextStyle(fontSize: AppType.small, color: muted),
            ),
          ],
        ),
        for (final d in details)
          Padding(
            padding: const EdgeInsets.only(top: 3, left: 19),
            child: Text(
              d,
              maxLines: showDetail ? 3 : 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: AppType.small, color: muted),
            ),
          ),
      ],
    );
  }
}

/// Precomputed view of a rolling window.
class WinView {
  final String label;
  final double remaining; // headroom %, 0..100
  /// Legacy presentation state retained for deterministic demo/test views. Live
  /// quota reads never infer a fresh balance merely because a reset passed.
  final bool rolledOver;
  final int? resetsAt;
  const WinView(this.label, this.remaining, this.rolledOver, this.resetsAt);
  bool get exhausted => !rolledOver && remaining <= kSpentHeadroomFloor;
}

WinView _view(ProviderQuota quota, QuotaWindow w, int now) {
  final rolled = quotaWindowHasRolledOver(quota, w, now);
  final rem = quotaWindowHeadroom(quota, w, now);
  return WinView(w.label, rem, rolled, w.resetsAt);
}

WinView _modelQuotaView(ModelQuota modelQuota, {bool qualifyWindow = false}) {
  final model = modelQuota.model.trim();
  final base = model.isEmpty ? 'quota' : model;
  final window = modelQuota.windowLabel;
  final label = qualifyWindow && window != null && window.isNotEmpty
      ? '$base $window'
      : base;
  return WinView(
    label,
    modelQuota.remainingPercent!,
    false,
    modelQuota.resetsAt,
  );
}

/// Claude Fable is a plan-gated family pool, so it stays on the collapsed card.
/// Codex Spark waits for opened detail. A short Antigravity pool split stays
/// on the card too. An exhaustive Antigravity model table does not.
@visibleForTesting
List<ModelQuota> desktopScopedModelQuotas(ProviderQuota quota, {int? now}) {
  final sparse = sparseScopedModelQuotas(quota, now: now);
  if (now == null) return sparse;
  final split = disagreementModelQuotas(quota, now);
  if (split.isEmpty) return sparse;
  return [...sparse, ...split];
}

@visibleForTesting
List<ModelQuota> desktopDetailScopedModelQuotas(
  ProviderQuota quota, {
  int? now,
}) {
  final sparse = sparseScopedModelQuotas(quota, glance: false, now: now);
  if (now == null) return sparse;
  final split = disagreementModelQuotas(quota, now);
  if (split.isEmpty) return sparse;
  return [...sparse, ...split];
}

/// Evidence qualifier for a sparse Claude model-family allowance. A passed
/// scoped reset does not prove a fresh 100% pool, but it also does not make the
/// provider's shared account windows or unrelated models unavailable.
@visibleForTesting
String? desktopScopedModelEvidenceLabel(
  ProviderQuota quota,
  ModelQuota modelQuota,
  int now,
) {
  if (quota.driftReason != null) return 'last trusted';
  if (quota.stale) return 'last known';
  final reset = modelQuota.resetsAt;
  if (reset != null && reset <= now) return 'last observed';
  if (!isTrustedQuotaEvidenceAt(quota, now)) return 'unverified';
  return requestAdmissionLabel(
    quota.requestAdmission.combine(modelQuota.requestAdmission),
  );
}

/// Deterministic quota-row estimate used by the native window sizing fallback.
@visibleForTesting
int providerTileQuotaRowCount(ProviderQuota quota, int now) {
  final hasCompleteWindowEvidence = quota.windows.every((window) {
    final percent = window.percent;
    return percent != null &&
        percent.isFinite &&
        percent >= 0 &&
        percent <= 100;
  });
  if (!quota.isLocal &&
      quota.provider == antigravityProviderId &&
      quota.windows.isNotEmpty &&
      hasCompleteWindowEvidence) {
    final namedPools = disagreementModelQuotas(quota, now);
    if (namedPools.isNotEmpty) {
      return namedPools.length * 2 +
          sparseScopedModelQuotas(quota, now: now).length;
    }
  }
  final blocked = providerStatus(quota, now).blocked;
  final providerRows =
      (quota.windows.isEmpty || !hasCompleteWindowEvidence || blocked)
      ? 1
      : quota.windows.length;
  // A sparse scoped pool renders as two visual lines: its model identity and
  // its provider window meter. Count both so the native window-size fallback
  // does not clip the new dedicated row before measured sizing takes over.
  return providerRows + desktopScopedModelQuotas(quota, now: now).length;
}

Color _availColor(num remaining, [AppChromeTheme? chrome]) {
  final theme = chrome ?? AppChromeTheme.forSpec(Brightness.dark, appThemeDark);
  return theme.headroom(remaining);
}

/// One rolling window rendered as: [label] [availability bar] [reset / %].
/// A rounded quota meter. The fill carries a subtle top-to-bottom lift so it
/// reads as a lit level rather than a flat block, and the whole bar is a pill.
class QuotaMeter extends StatelessWidget {
  final double value;
  final Color color;
  final Color track;
  const QuotaMeter({
    super.key,
    required this.value,
    required this.color,
    required this.track,
  });

  @override
  Widget build(BuildContext context) {
    const height = 8.0;
    return ClipRRect(
      borderRadius: BorderRadius.circular(height / 2),
      child: LayoutBuilder(
        builder: (context, c) => SizedBox(
          width: c.maxWidth,
          height: height,
          child: Stack(
            children: [
              Positioned.fill(child: ColoredBox(color: track)),
              Container(
                width: c.maxWidth * value.clamp(0.0, 1.0),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      AppChromeTheme.of(context).meterLift(color),
                      color,
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class WindowBar extends StatelessWidget {
  final WinView view;
  final Color muted;
  final Color fg;
  final String? evidenceLabel;
  final bool requestsBlocked;

  /// A throttled stale read. A high remaining percent must not use the healthy
  /// green, because that bar is last-known evidence, not current availability.
  final bool rateLimited;

  /// Whether the proportional meter may still be drawn. Cached evidence with no
  /// reset boundary keeps its last known number past the age ceiling, but a
  /// filled track would assert a currency it cannot support. See
  /// [hasDisplayableStaleMeterAt]; `top` withdraws the same bar.
  final bool showMeter;

  /// Whether a spent row labels itself `spent` instead of `0% free`.
  final bool labelSpentAsText;
  const WindowBar({
    super.key,
    required this.view,
    required this.muted,
    required this.fg,
    this.evidenceLabel,
    this.requestsBlocked = false,
    this.rateLimited = false,
    this.showMeter = true,
    this.labelSpentAsText = false,
  });

  @override
  Widget build(BuildContext context) {
    final remaining = view.remaining;
    final chrome = AppChromeTheme.of(context);
    final color = requestsBlocked || evidenceLabel == 'last trusted'
        ? muted
        : rateLimited && remaining >= 50
        ? chrome.warning
        : _availColor(remaining, chrome);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final largeText = MediaQuery.textScalerOf(context).scale(10) > 14;
    final showsReset =
        evidenceLabel == null && !view.rolledOver && view.resetsAt != null;
    final levelText = labelSpentAsText && view.exhausted
        ? 'spent'
        : '${remaining.round()}% free';
    final value = evidenceLabel != null
        ? view.rolledOver
              ? 'reset passed ($evidenceLabel)'
              : remainingHeadroomPhrase(remaining, evidenceLabel)
        : view.rolledOver
        ? 'ready'
        : showsReset
        ? largeText
              ? '$levelText\n${resetsLabel(view.resetsAt, now)}'
              : '$levelText  ${resetsLabel(view.resetsAt, now)}'
        : levelText;

    final label = _WindowBarText(
      text: view.label,
      maxLines: 2,
      softWrap: true,
      style: TextStyle(
        fontSize: AppType.label,
        fontWeight: FontWeight.w600,
        color: muted,
      ),
    );
    final meter = showMeter
        ? TweenAnimationBuilder<double>(
            // Ease the fill to its new level on refresh so a jump reads as
            // motion, not a flicker.
            tween: Tween(begin: 0, end: (remaining / 100.0).clamp(0.0, 1.0)),
            duration: MediaQuery.maybeOf(context)?.disableAnimations ?? false
                ? Duration.zero
                : const Duration(milliseconds: 320),
            curve: Curves.easeOutCubic,
            builder: (context, v, _) =>
                QuotaMeter(value: v, color: color, track: chrome.gaugeTrack),
          )
        // An empty track still reads as a level. Withdraw the meter entirely
        // and let the last known number carry the row.
        : const SizedBox.shrink();
    final valueText = _WindowBarText(
      text: value,
      maxLines: showsReset
          ? largeText
                ? 4
                : 3
          : largeText
          ? 2
          : 1,
      softWrap: showsReset || largeText,
      textAlign: TextAlign.end,
      style: TextStyle(
        fontSize: AppType.small,
        fontWeight: FontWeight.w600,
        color: evidenceLabel == 'last trusted'
            ? muted
            : evidenceLabel != null
            ? color
            : view.rolledOver
            ? chrome.success
            : fg,
      ),
    );

    if (largeText) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: label),
              const SizedBox(width: 8),
              Expanded(flex: 2, child: valueText),
            ],
          ),
          const SizedBox(height: 4),
          meter,
        ],
      );
    }

    return Row(
      children: [
        Expanded(flex: 5, child: label),
        const SizedBox(width: 6),
        Expanded(flex: 5, child: meter),
        const SizedBox(width: 8),
        Expanded(flex: 8, child: valueText),
      ],
    );
  }
}

class _WindowBarText extends StatelessWidget {
  final String text;
  final TextStyle style;
  final TextAlign textAlign;
  final int maxLines;
  final bool softWrap;

  const _WindowBarText({
    required this.text,
    required this.style,
    this.textAlign = TextAlign.start,
    this.maxLines = 1,
    this.softWrap = false,
  });

  @override
  Widget build(BuildContext context) => Semantics(
    label: text,
    excludeSemantics: true,
    child: Tooltip(
      message: text,
      excludeFromSemantics: true,
      child: Text(
        text,
        maxLines: maxLines,
        softWrap: softWrap,
        overflow: TextOverflow.ellipsis,
        textAlign: textAlign,
        style: style,
      ),
    ),
  );
}

/// Expandable per-provider analytics: a headroom sparkline from the recent raw
/// buffer plus distribution, reliability, trend, and tightest-hour stats from
/// the long-term bucket engine.
class InsightsPanel extends StatelessWidget {
  final Insights insights;
  final List<ProviderQuota> history;
  final List<List<double?>>? heatmap;
  final double? bindingRemaining;
  final int? bindingResetsAt;
  final Color muted;
  final Color fg;
  const InsightsPanel({
    super.key,
    required this.insights,
    required this.history,
    this.heatmap,
    this.bindingRemaining,
    this.bindingResetsAt,
    required this.muted,
    required this.fg,
  });

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final series = history
        .map((q) => providerHeadroom(q, now))
        .whereType<double>()
        .toList();
    final chrome = AppChromeTheme.of(context);
    final lineColor = chrome.headroom(insights.mean ?? 0);

    // Plain-language headline: the usual free range (the p10..p90 band) rather
    // than raw percentiles. e.g. "usually 70-90% free".
    final headline = insights.p10 == null
        ? null
        : 'usually ${insights.p10!.round()}-${insights.p90!.round()}% free';

    // A qualitative read of how often it is spent, plus a trend in words.
    final sub = <String>[];
    final r = insights.reliability;
    if (r != null) {
      sub.add(
        r >= 0.98
            ? 'almost never runs out'
            : r >= 0.9
            ? 'rarely runs out'
            : r >= 0.7
            ? 'sometimes gets tight'
            : 'often maxed out',
      );
    }
    final showTrend =
        insights.trendPerDay != null &&
        (insights.trendConfidence ?? 0) >= 0.3 &&
        insights.trendPerDay!.abs() >= 0.15;
    if (showTrend) {
      sub.add(insights.trendPerDay! < 0 ? 'trending tighter' : 'easing up');
    }

    // Forward-looking pace for the current window (the actionable line).
    final pace = bindingRemaining == null
        ? null
        : computePace(
            headroom: bindingRemaining!,
            resetsAt: bindingResetsAt,
            burnPerHour: insights.burnPerHour,
            now: now,
          );
    final showPace = pace != null && pace.burnPerHour >= 0.2;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (series.length >= 2)
            Semantics(
              container: true,
              label: insightsSparklineSemantics(series),
              excludeSemantics: true,
              child: SizedBox(
                height: 26,
                width: double.infinity,
                child: CustomPaint(
                  painter: _SparklinePainter(series, lineColor, chrome.border),
                ),
              ),
            ),
          if (headline != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  if (showTrend)
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: Icon(
                        insights.trendPerDay! < 0
                            ? Icons.trending_down_rounded
                            : Icons.trending_up_rounded,
                        size: 13,
                        color: insights.trendPerDay! < 0
                            ? chrome.caution
                            : chrome.success,
                      ),
                    ),
                  Expanded(
                    child: Text(
                      headline,
                      style: TextStyle(
                        fontSize: AppType.caption,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (sub.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                sub.join(' . '),
                style: TextStyle(fontSize: AppType.label, color: muted),
              ),
            ),
          if (heatmap != null && _filledCells(heatmap!) >= 8) ...[
            const SizedBox(height: 6),
            Text(
              'free by hour x weekday (greener = freer)',
              style: TextStyle(fontSize: AppType.micro, color: muted),
            ),
            const SizedBox(height: 3),
            Semantics(
              container: true,
              label: insightsHeatmapSemantics(heatmap!),
              excludeSemantics: true,
              child: SizedBox(
                height: 30,
                width: double.infinity,
                child: CustomPaint(painter: _HeatmapPainter(heatmap!, chrome)),
              ),
            ),
          ],
          if (showPace)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                pace.verdict,
                style: TextStyle(
                  fontSize: AppType.label,
                  fontWeight: FontWeight.w500,
                  color: pace.hoursEarlyExhaust != null
                      ? chrome.caution
                      : muted,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

@visibleForTesting
String insightsSparklineSemantics(List<double> values) {
  if (values.isEmpty) return 'Quota headroom history. No samples.';
  var low = values.first;
  var high = values.first;
  for (final value in values.skip(1)) {
    if (value < low) low = value;
    if (value > high) high = value;
  }
  final sampleLabel = values.length == 1
      ? '1 sample'
      : '${values.length} samples';
  return 'Quota headroom history, oldest to newest. $sampleLabel. '
      'Latest ${values.last.round()} percent free; range ${low.round()} to '
      '${high.round()} percent.';
}

String _insightsHourSemantics(int hour) {
  final normalized = hour % 24;
  if (normalized == 0) return 'midnight';
  if (normalized == 12) return 'noon';
  return normalized < 12 ? '$normalized AM' : '${normalized - 12} PM';
}

@visibleForTesting
String insightsHeatmapSemantics(List<List<double?>> grid) {
  const days = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday',
  ];
  var count = 0;
  double? low;
  double? high;
  double? best;
  var bestDay = 0;
  var bestHour = 0;
  for (var day = 0; day < grid.length; day++) {
    for (var hour = 0; hour < grid[day].length; hour++) {
      final value = grid[day][hour];
      if (value == null || !value.isFinite) continue;
      count++;
      if (low == null || value < low) low = value;
      if (high == null || value > high) high = value;
      if (best == null || value > best) {
        best = value;
        bestDay = day;
        bestHour = hour;
      }
    }
  }
  if (count == 0) {
    return 'Quota headroom heatmap by weekday and hour. No sampled slots.';
  }
  final dayLabel = bestDay < days.length ? days[bestDay] : 'day ${bestDay + 1}';
  final slotLabel = count == 1 ? '1 sampled slot' : '$count sampled slots';
  return 'Quota headroom heatmap by weekday and hour. $slotLabel, ranging '
      'from ${low!.round()} to ${high!.round()} percent free. Best sampled '
      'slot $dayLabel at ${_insightsHourSemantics(bestHour)}, '
      '${best!.round()} percent free.';
}

/// Number of populated cells in a 7x24 heatmap.
int _filledCells(List<List<double?>> grid) {
  var n = 0;
  for (final row in grid) {
    for (final v in row) {
      if (v != null) n++;
    }
  }
  return n;
}

/// Draws the 7x24 (weekday x hour) headroom heatmap. Each cell is colored on the
/// same green-to-red scale as the bars; empty cells are a faint track.
class _HeatmapPainter extends CustomPainter {
  final List<List<double?>> grid; // [7][24] mean headroom, null = no data
  final AppChromeTheme chrome;
  _HeatmapPainter(this.grid, this.chrome);

  @override
  void paint(Canvas canvas, Size size) {
    const cols = 24, rows = 7;
    final cw = size.width / cols, ch = size.height / rows;
    final empty = chrome.gaugeTrack;
    final gap = cw > 5 ? 1.0 : 0.5;
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < cols; c++) {
        final v = grid[r][c];
        final paint = Paint()..color = v == null ? empty : chrome.headroom(v);
        canvas.drawRect(
          Rect.fromLTWH(c * cw, r * ch, cw - gap, ch - gap),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_HeatmapPainter old) =>
      old.grid != grid || old.chrome != chrome;
}

/// Draws a headroom-over-time sparkline scaled to the widget, fixed to a 0..100
/// vertical range so providers are visually comparable.
class _SparklinePainter extends CustomPainter {
  final List<double> values;
  final Color color;
  final Color baseline;
  _SparklinePainter(this.values, this.color, this.baseline);

  @override
  void paint(Canvas canvas, Size size) {
    final base = Paint()
      ..color = baseline
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(0, size.height - 1),
      Offset(size.width, size.height - 1),
      base,
    );
    if (values.length < 2) return;
    final dx = size.width / (values.length - 1);
    Offset point(int i) => Offset(
      i * dx,
      size.height - (values[i].clamp(0, 100) / 100) * size.height,
    );
    final path = Path()..moveTo(point(0).dx, point(0).dy);
    for (var i = 1; i < values.length; i++) {
      path.lineTo(point(i).dx, point(i).dy);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_SparklinePainter old) =>
      old.values != values || old.color != color || old.baseline != baseline;
}

/// A compact provider status is informative rather than actionable, but it
/// still participates in keyboard traversal so its full trust tooltip is
/// reachable. Focusing an off-screen chip scrolls it into view.
class _FocusableCompactProviderChip extends StatefulWidget {
  final String message;
  final Widget child;

  const _FocusableCompactProviderChip({
    super.key,
    required this.message,
    required this.child,
  });

  @override
  State<_FocusableCompactProviderChip> createState() =>
      _FocusableCompactProviderChipState();
}

class _FocusableCompactProviderChipState
    extends State<_FocusableCompactProviderChip> {
  bool _focused = false;

  void _handleFocusChange(bool focused) {
    if (_focused != focused) setState(() => _focused = focused);
    if (!focused) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final reduceMotion =
          MediaQuery.maybeOf(context)?.disableAnimations ?? false;
      unawaited(
        Scrollable.ensureVisible(
          context,
          alignment: 0.5,
          duration: reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    return Focus(
      onFocusChange: _handleFocusChange,
      child: Semantics(
        label: widget.message,
        focusable: true,
        focused: _focused,
        excludeSemantics: true,
        child: Tooltip(
          message: widget.message,
          child: AnimatedContainer(
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 100),
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: _focused
                  ? chrome.accent.withValues(alpha: 0.10)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: _focused ? chrome.accent : Colors.transparent,
              ),
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

class _FocusableCompactStatusIcon extends StatefulWidget {
  final String message;

  const _FocusableCompactStatusIcon({required this.message});

  @override
  State<_FocusableCompactStatusIcon> createState() =>
      _FocusableCompactStatusIconState();
}

class _FocusableCompactStatusIconState
    extends State<_FocusableCompactStatusIcon> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    return Focus(
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
      },
      child: Semantics(
        label: widget.message,
        liveRegion: true,
        focusable: true,
        focused: _focused,
        excludeSemantics: true,
        child: Tooltip(
          message: widget.message,
          child: SizedBox(
            width: 24,
            height: 30,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: _focused
                    ? chrome.accent.withValues(alpha: 0.10)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(
                  color: _focused ? chrome.accent : Colors.transparent,
                ),
              ),
              child: Icon(
                Icons.warning_amber_rounded,
                size: 16,
                color: chrome.warning,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  final Color color;
  final double size;
  const _Dot(this.color, {this.size = 7});
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
  );
}

/// Overall provider status used by the header dot and compact chips.
class PStatus {
  final Color color;
  final bool hasData;
  final bool blocked;
  const PStatus(this.color, this.hasData, this.blocked);
}

/// Short status label and color for the desktop settings provider list.
@visibleForTesting
(String, Color) desktopProviderStateChip(
  ProviderQuota q,
  int now, {
  required AppChromeTheme chrome,
  required Color errorColor,
}) {
  final green = chrome.success;
  final amber = chrome.warning;
  final grey = chrome.muted;
  final blue = chrome.info;
  if (q.sourceClassViolation != null) {
    return ('invalid evidence', errorColor);
  }
  if (q.isLocal) {
    if (!q.ok || q.error != null) {
      return ('error', errorColor);
    }
    if (q.stale) return ('cached', amber);
    if (q.asOf <= 0 || q.asOf > now + kQuotaEvidenceClockSkewSeconds) {
      return ('unverified', amber);
    }
    if (!isLocalRuntimeReachableAt(q, now) || q.error != null) {
      return ('unavailable', grey);
    }
    final ready = isLocalRuntimeAvailableAt(q, now);
    if (ready && q.localGenerationReadiness == 'loaded') {
      return ('loaded', green);
    }
    return ready && q.localGenerationReadiness == 'cold'
        ? ('ready', blue)
        : ('reachable', blue);
  }
  if (q.driftReason != null) return ('provider drift', errorColor);
  if (!q.ok) {
    if (q.pipeHealth == providerPipeHealthThrottled) {
      return (q.httpStatus == 429 ? 'rate limited' : 'provider slow', amber);
    }
    if (q.pipeHealth == providerPipeHealthDegraded) {
      return ('provider error', amber);
    }
    return ('no live data', grey);
  }
  if (q.stale) return ('cached', amber);
  if (q.suspect != null) return ('review', amber);
  if (q.asOf <= 0 || q.asOf > now + kQuotaEvidenceClockSkewSeconds) {
    return ('unverified', amber);
  }
  if (q.windows.isEmpty && (q.status ?? '').isNotEmpty) {
    return q.sourceClass == ProviderSourceClass.statusOnly
        ? ('metadata', blue)
        : ('no live data', grey);
  }
  if (q.windows.isEmpty) return ('no live data', grey);
  if (!isTrustedQuotaEvidenceAt(q, now)) return ('unverified', amber);
  final h = providerHeadroom(q, now);
  if (h == null) return ('unverified', amber);
  if (h <= kSpentHeadroomFloor) {
    return openDisagreementPoolHeadroom(q, now) != null
        ? ('partial', amber)
        : ('spent', errorColor);
  }
  return (q.sharedFromCaptureAt == q.asOf ? 'live shared' : 'live', green);
}

PStatus providerStatus(ProviderQuota q, int now, {AppChromeTheme? chrome}) {
  final theme = chrome ?? AppChromeTheme.forSpec(Brightness.dark, appThemeDark);
  // A running local runtime is available, so it reads green like a healthy
  // provider. The loaded vs ready nuance is shown in the card body, not the dot.
  if (q.isLocal) {
    return isLocalRuntimeAvailableAt(q, now)
        ? PStatus(theme.success, true, false)
        : PStatus(theme.muted, false, false);
  }
  final h = providerHeadroom(q, now);
  if (h == null) {
    return PStatus(theme.muted, false, false);
  }
  final partialOpenPool =
      h <= kSpentHeadroomFloor && openDisagreementPoolHeadroom(q, now) != null;
  final healthColor = partialOpenPool ? theme.warning : _availColor(h, theme);
  if (!isTrustedQuotaEvidenceAt(q, now)) {
    if (q.suspect != null && q.driftReason == null) {
      return PStatus(theme.warning, true, false);
    }
    if (q.driftReason != null) {
      return PStatus(theme.muted, true, false);
    }
    // Last-known remaining still paints the headroom scale. A 6% weekly
    // pool is red even when the live read is deferred.
    return PStatus(healthColor, true, h <= kSpentHeadroomFloor);
  }
  if (q.requestAdmission.blocksRequests) {
    // Keep measured windows visible. An access denial is not a spent balance.
    return PStatus(theme.muted, true, false);
  }
  return PStatus(healthColor, true, h <= kSpentHeadroomFloor);
}
