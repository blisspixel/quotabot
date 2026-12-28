import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:quotabot_collector/activity.dart';
import 'package:quotabot_collector/adapters/codex.dart' show CodexAdapter;
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/ansi.dart';
import 'package:quotabot_collector/auth/anthropic_auth.dart';
import 'package:quotabot_collector/auth/google_auth.dart';
import 'package:quotabot_collector/auth/openai_auth.dart';
import 'package:quotabot_collector/auth/provider_disconnect.dart';
import 'package:quotabot_collector/auth/tokens.dart';
import 'package:quotabot_collector/auth/xai_auth.dart';
import 'package:quotabot_collector/cache.dart';
import 'package:quotabot_collector/claude_session_projection.dart';
import 'package:quotabot_collector/cli_command_help.dart';
import 'package:quotabot_collector/cli_layout.dart';
import 'package:quotabot_collector/cli_stdio.dart';
import 'package:quotabot_collector/collect_progress.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/connect.dart';
import 'package:quotabot_collector/demo.dart' as demo;
import 'package:quotabot_collector/drift.dart';
import 'package:quotabot_collector/http_client.dart';
import 'package:quotabot_collector/identifiers.dart';
import 'package:quotabot_collector/labels.dart';
import 'package:quotabot_collector/mcp_server_entrypoint.dart';
import 'package:quotabot_collector/mcp_server_options.dart';
import 'package:quotabot_collector/omarchy_accounts.dart';
import 'package:quotabot_collector/provenance.dart';
import 'package:quotabot_collector/provider_id_migration.dart';
import 'package:quotabot_collector/provider_read_gate.dart';
import 'package:quotabot_collector/refresh_timer.dart';
import 'package:quotabot_collector/route_render.dart';
import 'package:quotabot_collector/top.dart';
import 'package:quotabot_collector/updater.dart';
import 'package:quotabot_collector/user_theme_store.dart';
import 'package:quotabot_collector/util.dart';
import 'package:quotabot_collector/wait.dart';
import 'package:quotabot_collector/webhook.dart';

/// quotabot CLI. Run `quotabot help` for the full command list. Quota and
/// routing reads use metadata, not model calls, so they cost no usage tokens.
/// Live reads may contact provider metadata endpoints and refresh bounded local
/// state.

const _version = '0.18.0';

/// Documented, stable CLI exit codes a shell or agent can branch on:
/// 0 success; 64 usage error (bad arguments or an unknown provider); 65 a
/// `verify` run failed an honesty check or its requested strict live-read gate;
/// 69 the requested provider, or the whole fleet, has no usable quota right now;
/// 74 an explicit update could not complete its GitHub or installation I/O.
const int _exitUsage = 64;
const int _exitVerifyFailed = 65;
const int _exitUnavailable = 69;
const int _exitIoError = 74;

late AnsiStyle style;
List<ProviderQuota>? _simulatedSnapshot;
bool _simulationNoticePending = false;
String? _simulationFilterNotice;
bool _verboseProgress = false;

/// Visible columns for human text. A pipe or a captured test stays unwrapped.
int _humanCols() {
  if (!stdout.hasTerminal) return 10000;
  try {
    final cols = stdout.terminalColumns;
    return cols < 8 ? 8 : cols;
  } catch (_) {
    return 80;
  }
}

void _helpLine(Object? line) {
  final text = line?.toString() ?? '';
  for (final part in wrapCliLine(text, _humanCols())) {
    stdout.writeln(part);
  }
}

void _humanLine(Object? line, {int hang = 0}) {
  final text = line?.toString() ?? '';
  for (final part in wrapCliLine(text, _humanCols(), hang: hang)) {
    stdout.writeln(part);
  }
}

bool get _usingSimulation => _simulatedSnapshot != null;

/// Honors NO_COLOR and CLICOLOR=0, an explicit --color/--no-color, then falls
/// back to whether stdout is an interactive terminal.
bool _useColor(Set<String> flags) {
  if (flags.contains('--no-color')) return false;
  if (flags.contains('--color')) return true;
  if (Platform.environment.containsKey('NO_COLOR')) return false;
  if (Platform.environment['CLICOLOR'] == '0') return false;
  return stdout.hasTerminal;
}

String _jsonPretty(Object? value) {
  if (_simulationFilterNotice != null &&
      value is Map<String, dynamic> &&
      value['schema'] is String) {
    value = {...value, 'simulation_notice': _simulationFilterNotice};
  }
  return const JsonEncoder.withIndent('  ').convert(value);
}

/// Runs [task] while showing a spinner on stderr, but only when stderr is a
/// terminal, so piped or scripted output stays clean. The spinner line is
/// erased before the result is printed.
Future<T> _withSpinner<T>(String label, Future<T> Function() task) async {
  if (!stderr.hasTerminal) return task();
  const frames = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
  var i = 0;
  final timer = Timer.periodic(const Duration(milliseconds: 80), (_) {
    stderr.write('\r${style.cyan(frames[i++ % frames.length])} $label ');
  });
  try {
    return await task();
  } finally {
    timer.cancel();
    stderr.write('\r\x1B[K'); // carriage return + clear to end of line
  }
}

/// Collects every provider's quota, then applies an optional local profile view.
/// Interactive terminals get a live per-provider progress display (a header, one
/// committed line per provider as it settles, and a single rewritten status
/// line); piped or scripted runs and simulation snapshots read silently so their
/// output stays clean.
Future<List<ProviderQuota>> _read([
  QuotaProfile? profile,
  Set<String> excludedProviders = const {},
]) async {
  if (!stderr.hasTerminal || _simulatedSnapshot != null) {
    return _collectProfiled(profile, excludedProviders: excludedProviders);
  }
  final sw = Stopwatch()..start();
  final progress = FleetProgress(
    sink: stderr,
    pending: [for (final entry in kProviderAdapterRegistry) entry.displayName],
    elapsedSeconds: () => sw.elapsed.inSeconds,
    dim: style.dim,
    verbose: _verboseProgress,
    columns: () {
      if (!stderr.hasTerminal) return 10000;
      try {
        return stderr.terminalColumns;
      } catch (_) {
        return 80;
      }
    },
  );
  progress.start();
  final timer = Timer.periodic(
    const Duration(milliseconds: 120),
    (_) => progress.tick(),
  );
  try {
    return await _collectProfiled(
      profile,
      excludedProviders: excludedProviders,
      onProviderDone: (id, displayName, ok) =>
          progress.providerDone(displayName, ok),
    );
  } finally {
    timer.cancel();
    progress.stop();
  }
}

class _VerifiedRead {
  final List<ProviderQuota> results;
  final List<ProviderQuota> unfilteredResults;
  final RuntimeAccessReport runtimeAccess;

  const _VerifiedRead(
    this.results,
    this.runtimeAccess, {
    required this.unfilteredResults,
  });
}

Future<_VerifiedRead> _readForVerify([
  QuotaProfile? profile,
  Set<String> excludedProviders = const {},
  Set<String>? adapterProviderIds,
]) =>
    _withSpinner(
      'reading quota',
      () => _collectProfiledForVerify(
        profile,
        excludedProviders: excludedProviders,
        adapterProviderIds: adapterProviderIds,
      ),
    );

QuotaProfile? _durableHiddenProfile(QuotaProfile? requested) {
  if (requested != null) return requested;
  final stored = loadProfile(defaultProfileName);
  final hidden = loadDurableHiddenTargets();
  if (stored == null) {
    if (hidden.isEmpty) return null;
    return QuotaProfile(
      name: defaultProfileName,
      hiddenProviders: hidden,
    );
  }
  final effective = profileWithHiddenProviders(stored, hidden);
  final noOp = effective.hiddenProviders.isEmpty &&
      effective.providers.isEmpty &&
      effective.accounts.isEmpty &&
      effective.preferenceOrder.isEmpty &&
      effective.routingPolicy.canonical == ProfileRoutingPolicy.balanced;
  if (noOp) return null;
  return effective;
}

void _runHide(String command, List<String> pos, bool wantsJson) {
  if (command == 'hidden') {
    final hidden = loadDurableHiddenTargets().toList()..sort();
    if (wantsJson) {
      print(_jsonPretty({
        'schema': 'quotabot.hide.v1',
        'hidden': hidden,
      }));
      return;
    }
    if (hidden.isEmpty) {
      stdout.writeln('no providers hidden');
      return;
    }
    stdout.writeln('hidden: ${hidden.join(', ')}');
    return;
  }
  if (pos.isEmpty) {
    stderr.writeln('usage: quotabot $command <provider>');
    exitCode = _exitUsage;
    return;
  }
  final raw = pos.first;
  final id = normalizeHiddenTarget(raw);
  if (id == null || !_hideTargetIsKnown(id)) {
    _rejectUnknownHideTarget(raw, wantsJson);
    return;
  }
  if (command == 'unhide' &&
      !_hideTargetIsStored(id, loadDurableHiddenTargets())) {
    final hidden = loadDurableHiddenTargets().toList()..sort();
    if (wantsJson) {
      print(_jsonPretty({
        'schema': 'quotabot.hide.v1',
        'hidden': hidden,
        'provider': id,
        'hidden_now': false,
        'changed': false,
      }));
    } else {
      stdout.writeln('$id is not hidden');
    }
    return;
  }
  persistHiddenTarget(id, hide: command != 'unhide');
  final hidden = loadDurableHiddenTargets().toList()..sort();
  if (wantsJson) {
    print(_jsonPretty({
      'schema': 'quotabot.hide.v1',
      'hidden': hidden,
      'provider': id,
      'hidden_now': command != 'unhide',
    }));
    return;
  }
  stdout.writeln(
    command == 'unhide' ? 'showing $id' : 'hiding $id',
  );
}

List<String> _knownHideProviderIds() {
  final ids = <String>{
    for (final entry in kProviderAdapterRegistry) entry.id,
  };
  for (final entry in loadManualQuotaEntries(create: false)) {
    final id = normalizeProviderId(entry.provider);
    if (id != null) ids.add(id);
  }
  return ids.toList()..sort();
}

bool _hideTargetIsKnown(String id) {
  final provider = id.contains('|') ? id.split('|').first : id;
  return _knownHideProviderIds().contains(provider);
}

bool _hideTargetIsStored(String id, Set<String> hidden) {
  if (hidden.contains(id)) return true;
  if (id.contains('|')) return false;
  final prefix = '$id|';
  return hidden.any((item) => item.startsWith(prefix));
}

void _rejectUnknownHideTarget(String raw, bool wantsJson) {
  final known = _knownHideProviderIds();
  exitCode = _exitUsage;
  if (wantsJson) {
    print(_jsonPretty({
      'schema': 'quotabot.hide.v1',
      'ok': false,
      'error': 'unknown provider',
      'provider': raw,
      'known': known,
    }));
    return;
  }
  stderr.writeln('no provider named "$raw"');
  stderr.writeln('known: ${known.join(', ')}');
}

Future<List<ProviderQuota>> _collectProfiled(
  QuotaProfile? profile, {
  Set<String> excludedProviders = const {},
  CollectProgress? onProviderDone,
}) async {
  _printSimulationNoticeIfNeeded();
  final results =
      _simulatedSnapshot ?? await collectAll(onProviderDone: onProviderDone);
  final effective = _durableHiddenProfile(profile);
  final profiled =
      effective == null ? List.of(results) : applyProfile(results, effective);
  return filterExcludedProviders(profiled, excludedProviders);
}

Future<_VerifiedRead> _collectProfiledForVerify(
  QuotaProfile? profile, {
  Set<String> excludedProviders = const {},
  Set<String>? adapterProviderIds,
}) async {
  _printSimulationNoticeIfNeeded();
  if (_simulatedSnapshot != null) {
    final effective = _durableHiddenProfile(profile);
    final profiled = effective == null
        ? List.of(_simulatedSnapshot!)
        : applyProfile(_simulatedSnapshot!, effective);
    return _VerifiedRead(
      filterExcludedProviders(profiled, excludedProviders),
      buildRuntimeAccessReport(
        generatedAt: nowEpoch(),
        includeReads: true,
        includeNetwork: true,
        providers: const [],
      ),
      unfilteredResults: List.of(_simulatedSnapshot!),
    );
  }
  final collected = await collectAllWithRuntimeAccess(
    adapterProviderIds: adapterProviderIds,
  );
  final effective = _durableHiddenProfile(profile);
  final profiled = effective == null
      ? List.of(collected.providers)
      : applyProfile(collected.providers, effective);
  return _VerifiedRead(
    filterExcludedProviders(profiled, excludedProviders),
    collected.runtimeAccess,
    unfilteredResults: collected.providers,
  );
}

Set<String> _routeHintHiddenTargets(
    QuotaProfile? requested, Set<String> excluded) {
  final allowed =
      _adapterIdsForScope(_durableHiddenProfile(requested), excluded);
  return {
    for (final entry in kProviderAdapterRegistry)
      if (!allowed.contains(entry.id)) entry.id
  };
}

Set<String> _adapterIdsForScope(
  QuotaProfile? profile,
  Set<String> excludedProviders,
) =>
    {
      for (final entry in kProviderAdapterRegistry)
        if (!excludedProviders.contains(entry.id) &&
            (profile == null ||
                profile.allowsProviderAdapter(
                  entry.id,
                  isLocal: entry.localRuntime,
                )))
          entry.id,
    };

ProviderAdapterRegistration? _providerAdapterForName(String name) {
  final byId = providerAdapterById(name);
  if (byId != null) return byId;
  final normalizedName = name.trim().toLowerCase();
  for (final entry in kProviderAdapterRegistry) {
    if (entry.displayName.toLowerCase() == normalizedName) return entry;
  }
  return null;
}

Map<String, dynamic> _snapshot(
  List<ProviderQuota> results,
  AnalyticsIncidentInventory incidentInventory, [
  QuotaProfile? profile,
]) {
  return {
    'schema': quotabotV1SchemaId,
    if (profile != null) 'profile': profile.name,
    'snapshot_source': _usingSimulation ? 'simulation' : 'live',
    'generated_at': nowEpoch(),
    'providers': results.map((r) => r.toJson()).toList(),
    ...analyticsIncidentSnapshotFields(incidentInventory),
  };
}

void _printSimulationNotice() {
  stdout.writeln(
    '${style.yellow('SIMULATION')} - synthetic provider evidence\n',
  );
}

String? _mockFilterNotice(
    ProviderQuota? mock, QuotaProfile? profile, Set<String> excluded) {
  if (mock == null) return null;
  final key = mock.provider;
  if (excluded.contains(key)) return '$key is excluded by --exclude.';
  final effective = _durableHiddenProfile(profile);
  if (effective == null || effective.allows(mock)) return null;
  if ((profile == null || profile.name == defaultProfileName) &&
      hiddenTargetsQuota(effective.hiddenProviders, mock)) {
    return '$key is hidden. Run quotabot unhide $key to include it.';
  }
  return '$key is filtered by profile "${effective.name}".';
}

void _printSimulationNoticeIfNeeded() {
  if (!_simulationNoticePending) return;
  _simulationNoticePending = false;
  _printSimulationNotice();
  if (_simulationFilterNotice != null) _helpLine(_simulationFilterNotice);
}

Future<void> main(List<String> rawArgs) async {
  // MCP owns its arguments and stdout. Delegate before CLI profile, simulation,
  // presentation, or collection setup can alter the server's behavior.
  if (rawArgs.isNotEmpty && rawArgs.first == 'mcp') {
    await runQuotabotMcpServer(rawArgs.sublist(1));
    return;
  }
  if (rawArgs.length >= 2 && rawArgs.first == 'help' && rawArgs[1] == 'mcp') {
    await runQuotabotMcpServer(['--help', ...rawArgs.skip(2)]);
    return;
  }
  // A closed stdout pipe fails inside the stdio consumer, after writeln has
  // returned. That error is asynchronous, so a try around the command cannot
  // see it. The consumer reports it to the zone that started the write.
  await runCliBody(
    () => _runMain(rawArgs),
    onFinally: closeSharedHttpClient,
  );
}

Future<void> _runMain(List<String> rawArgs) async {
  _simulationFilterNotice = null;
  final args = _normalizeArgs(rawArgs);
  final optionTerminator = args.indexOf('--');
  final flags = <String>{};
  final pos = <String>[];
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (i == optionTerminator) continue;
    if (optionTerminator < 0 || i < optionTerminator) {
      if (arg.startsWith('-')) {
        flags.add(arg);
      } else {
        pos.add(arg);
      }
    } else {
      pos.add(arg);
    }
  }
  final cmd = pos.isEmpty ? '' : pos.first;
  if (cmd == 'mcp') {
    stderr.writeln(
      'quotabot: mcp must be the first argument; use "quotabot mcp --help"',
    );
    exitCode = _exitUsage;
    return;
  }
  final wantsJson = flags.contains('--json');
  ProviderReadGate.forceFresh = flags.contains('--fresh');
  _verboseProgress = flags.contains('--verbose');
  style = AnsiStyle(_useColor(flags));

  if (cmd == 'help' || flags.contains('--help') || flags.contains('-h')) {
    final String? helpTopic;
    if (cmd == 'help') {
      if (pos.length > 2) {
        stderr.writeln(
          'quotabot: unexpected argument "${pos[2]}" for help ${pos[1]}',
        );
        exitCode = _exitUsage;
        return;
      }
      helpTopic = pos.length == 2 ? pos[1] : null;
    } else {
      if (pos.length > 1) {
        final topic = cmd.isEmpty ? 'help' : '$cmd --help';
        stderr.writeln(
          'quotabot: unexpected argument "${pos[1]}" for $topic',
        );
        exitCode = _exitUsage;
        return;
      }
      helpTopic = cmd.isEmpty ? null : cmd;
    }
    if (helpTopic != null &&
        helpTopic != 'help' &&
        !knownCliCommands.contains(helpTopic)) {
      stderr.writeln('quotabot: unknown help topic "$helpTopic"');
      exitCode = _exitUsage;
      return;
    }
    _printHelp(helpTopic);
    return;
  }
  if (cmd == 'version' || flags.contains('--version') || flags.contains('-v')) {
    final versionUsage = _versionUsageError(cmd, pos, flags);
    if (versionUsage != null) {
      stderr.writeln('quotabot: $versionUsage');
      exitCode = _exitUsage;
      return;
    }
    stdout.writeln('quotabot $_version');
    return;
  }

  final optionError = _optionError(args);
  if (optionError != null) {
    stderr.writeln('quotabot: $optionError');
    exitCode = _exitUsage;
    return;
  }
  if (!_isKnownCommand(cmd)) {
    stderr.writeln('${style.red('unknown command')}: $cmd');
    stderr.writeln('run "quotabot help" for the command list');
    exitCode = _exitUsage;
    return;
  }
  final commandOptionError = _commandOptionError(cmd, flags);
  if (commandOptionError != null) {
    stderr.writeln('quotabot: $commandOptionError');
    exitCode = _exitUsage;
    return;
  }
  final positionalError = _positionalError(cmd, pos);
  if (positionalError != null) {
    stderr.writeln('quotabot: $positionalError');
    exitCode = _exitUsage;
    return;
  }

  final profileSelection = _profileFromFlags(flags);
  if (!profileSelection.ok) {
    exitCode = _exitUsage;
    return;
  }
  final profile = profileSelection.profile;
  final legacyCredentialFilters = profile == null
      ? const <String>[]
      : _profileLegacyCredentialFilterProviders(profile);
  if (!wantsJson && profile != null && legacyCredentialFilters.isNotEmpty) {
    final providers = _joinedProviderNames(legacyCredentialFilters);
    final plural = legacyCredentialFilters.length > 1;
    stderr.writeln(
      'quotabot: profile "${profile.name}" uses ${plural ? 'older' : 'an older'} '
      '$providers account ${plural ? 'filters' : 'filter'}; edit the profile '
      'in the desktop app and select the current '
      '${plural ? 'credentials' : '$providers credential'}',
    );
  }
  final simulationSelection = _simulationFromFlags(flags);
  if (!simulationSelection.ok) {
    exitCode = _exitUsage;
    return;
  }
  _simulatedSnapshot = simulationSelection.snapshot;
  var excludedProviders = const <String>{};
  if (_usesQuotaRead(cmd)) {
    final exclusionSelection = _excludedProviders(flags);
    if (!exclusionSelection.ok) {
      exitCode = _exitUsage;
      return;
    }
    excludedProviders = exclusionSelection.providers;
  }
  _simulationFilterNotice = _mockFilterNotice(
      simulationSelection.snapshot?.single, profile, excludedProviders);
  _simulationNoticePending = _usingSimulation && !wantsJson && cmd != 'json';

  switch (cmd) {
    case 'omarchy-accounts':
      final accounts = readOmarchyAccounts(
        now: DateTime.now(),
        stateRoot:
            Platform.isLinux ? activityStateRoot(Platform.environment) : null,
        showAliases: flags.contains('--show-aliases'),
      );
      if (wantsJson) {
        print(_jsonPretty(accounts.toJson()));
      } else {
        accounts.lines.forEach(_humanLine);
      }
      return;
    case 'activity':
      if (flags.contains('--codex-account')) {
        final account = await CodexAdapter().readAccountActivity();
        if (wantsJson) {
          print(_jsonPretty(account.toJson(DateTime.now())));
        } else {
          account.lines.forEach(_humanLine);
        }
        return;
      }
      final report = readActivity(
        now: DateTime.now(),
        stateRoot:
            Platform.isLinux ? activityStateRoot(Platform.environment) : null,
      );
      if (wantsJson) {
        print(_jsonPretty(report.toJson()));
      } else {
        report.lines.forEach(_humanLine);
      }
      return;
    case 'update':
      await _runUpdate(flags, wantsJson);
      return;
    case 'login':
      await _login(pos.length > 1 ? pos[1] : '');
      return;
    case 'logout':
      _logout(pos.length > 1 ? pos[1] : '');
      return;
    case 'hide':
    case 'unhide':
    case 'hidden':
      _runHide(cmd, pos.skip(1).toList(), wantsJson);
      return;
    case 'theme':
      await _runTheme(pos.skip(1).toList());
      return;
    case 'manual':
      await _runManual(pos.skip(1).toList(), flags, wantsJson);
      return;
    case 'check':
      if (pos.length < 2) {
        stderr.writeln('usage: quotabot check <provider>');
        exitCode = 64;
        return;
      }
      await _check(
        pos[1],
        wantsJson,
        profile,
        excludedProviders,
        account: _stringOption(flags, 'account', null),
      );
      return;
    case 'suggest':
      final providerRoute = flags.contains('--provider-route');
      if (_hasModelProfile(flags) && !providerRoute) {
        final providerOnlyOptions = <String>[
          if (flags.contains('--local-first')) '--local-first',
          if (flags.any((flag) => flag.startsWith('--risk='))) '--risk',
          if (flags.contains('--tuned-burn')) '--tuned-burn',
          if (flags.any((flag) => flag.startsWith('--prefer='))) '--prefer',
        ];
        if (providerOnlyOptions.isNotEmpty) {
          stderr.writeln(
            'quotabot: provider-only options '
            '(${providerOnlyOptions.join(', ')}) apply to provider '
            'suggestions only; add --provider-route or remove model filters',
          );
          exitCode = _exitUsage;
          return;
        }
        if (flags.contains('--quota-stretch') ||
            _stringOption(flags, 'stretch-threshold', null) != null) {
          stderr.writeln(
            'quotabot: --quota-stretch and --stretch-threshold apply to '
            'provider suggestions only; add --provider-route or remove them',
          );
          exitCode = _exitUsage;
          return;
        }
        if (_hasRouteCostPolicy(flags)) {
          stderr.writeln(
            'quotabot: --cost-penalty and --cost-weight apply to provider '
            'suggestions only; remove model filters to use them',
          );
          exitCode = _exitUsage;
          return;
        }
        final reqs = _modelRequirements(
          flags,
          defaultBudgetPolicy: ModelBudgetPolicy.quota,
        );
        if (!reqs.ok) {
          exitCode = _exitUsage;
          return;
        }
        final results = await _read(profile, excludedProviders);
        final now = nowEpoch();
        final burnStats = _burnStatsFor(results, now);
        final useExpiringQuota = flags.contains('--use-expiring-quota');
        final s = suggestModel(
          results,
          now,
          catalog: kModelCatalog,
          requirements: reqs.requirements,
          useExpiringQuota: useExpiringQuota,
          expiringQuotaByProvider: useExpiringQuota
              ? expiringQuotaSignals(
                  results,
                  now,
                  burnStatsByProvider: burnStats,
                )
              : const <String, ExpiringQuotaSignal>{},
          fitrEvidence: _fitrEvidenceFor(now),
        );
        wantsJson
            ? print(_jsonPretty(s.toJson(now)))
            : printModelSuggestion(s, now);
      } else {
        if (providerRoute && flags.contains('--use-expiring-quota')) {
          stderr.writeln(
            'quotabot: --use-expiring-quota applies to model suggestions only',
          );
          exitCode = _exitUsage;
          return;
        }
        final routeReqs = providerRoute && _hasCapabilityProfile(flags)
            ? _routeRequirements(flags)
            : (requirements: null, ok: true);
        if (!routeReqs.ok) {
          exitCode = _exitUsage;
          return;
        }
        final risk = _riskFromFlags(flags);
        if (!risk.ok) {
          exitCode = _exitUsage;
          return;
        }
        final costPolicy = _routeCostPolicy(flags);
        if (!costPolicy.ok) {
          exitCode = _exitUsage;
          return;
        }
        final stretchPolicy = _quotaStretchPolicy(
          flags,
          profileEnabled: profile?.routingPolicy.canonical ==
              ProfileRoutingPolicy.quotaStretch,
        );
        if (!stretchPolicy.ok) {
          exitCode = _exitUsage;
          return;
        }
        // An explicit --prefer overrides the active profile's saved preference;
        // otherwise the profile's preference (if any) applies.
        final flagPreference = _preferenceOrderFrom(flags);
        final preferenceOrder = flagPreference.isNotEmpty
            ? flagPreference
            : (profile?.preferenceOrder ?? const []);
        final results = await _read(profile, excludedProviders);
        final now = nowEpoch();
        final s = _suggestFor(
          results,
          now,
          riskZ: risk.value,
          tunedBurn: flags.contains('--tuned-burn'),
          preferLocal: flags.contains('--local-first'),
          quotaStretch: stretchPolicy.enabled,
          quotaStretchThreshold: stretchPolicy.threshold,
          costPenaltyByProvider: costPolicy.penalties,
          costWeight: costPolicy.weight,
          routeRequirements: routeReqs.requirements,
          preferenceOrder: preferenceOrder,
        );
        wantsJson
            ? print(_jsonPretty(s.toJson()))
            : _printSuggest(
                s,
                hiddenTargets:
                    _routeHintHiddenTargets(profile, excludedProviders),
              );
      }
      return;
    case 'stats':
      final tierFitPolicy = _tierFitPolicy(flags);
      if (!tierFitPolicy.ok) {
        exitCode = _exitUsage;
        return;
      }
      await _runStats(
        pos.skip(1).toList(),
        wantsJson,
        profile,
        excludedProviders,
        tierFitPolicy,
      );
      return;
    case 'report':
      final includeAccounts = flags.contains('--include-accounts');
      if (wantsJson && includeAccounts) {
        stderr.writeln(
          'quotabot: --include-accounts applies to Markdown output only',
        );
        exitCode = _exitUsage;
        return;
      }
      await _runReport(
        wantsJson,
        profile,
        excludedProviders,
        includeAccounts: includeAccounts,
      );
      return;
    case 'top':
      final topUsage = _topUsageError(flags);
      if (topUsage != null) {
        stderr.writeln('quotabot: $topUsage');
        exitCode = _exitUsage;
        return;
      }
      if (_simulationNoticePending) {
        if (stdout.hasTerminal) {
          _simulationNoticePending = false;
        } else {
          _printSimulationNoticeIfNeeded();
        }
      }
      await _runTop(flags, profile, excludedProviders);
      return;
    case 'watch':
      await _runWatch(flags, profile, excludedProviders);
      return;
    case 'wait':
      if (pos.length < 2) {
        stderr.writeln('usage: quotabot wait <provider>');
        exitCode = _exitUsage;
        return;
      }
      await _runWait(
        pos[1],
        flags,
        wantsJson,
        profile,
        excludedProviders,
      );
      return;
    case 'report-outcome':
      _runReportOutcome(flags, wantsJson);
      return;
    case 'models':
      final reqs = _modelRequirements(flags);
      if (!reqs.ok) {
        exitCode = _exitUsage;
        return;
      }
      final results = await _read(profile, excludedProviders);
      final now = nowEpoch();
      if (wantsJson) {
        print(_jsonPretty(modelRegistryJson(results, now,
            catalog: kModelCatalog,
            requirements: reqs.requirements,
            fitrEvidence: _fitrEvidenceFor(now))));
      } else {
        printModelRegistry(
          buildModelRegistry(results, now,
              catalog: kModelCatalog,
              requirements: reqs.requirements,
              fitrEvidence: _fitrEvidenceFor(now)),
          now,
          filtersActive: !reqs.requirements.isEmpty,
        );
      }
      return;
    case 'calibration':
      await _runCalibration(wantsJson, profile, excludedProviders);
      return;
    case 'claude-status':
      await _runClaudeStatus(flags, wantsJson);
      return;
    case 'connect':
      await _runConnect(pos.skip(1).toList(), flags, wantsJson);
      return;
    case 'lease':
      _runLease(pos.skip(1).toList(), flags, wantsJson);
      return;
    case 'explain':
      _runExplain(flags, wantsJson, profile, excludedProviders);
      return;
    case 'verify':
      final analyticsRecoveryRequested =
          _stringOption(flags, 'recover-analytics', null) != null ||
              _stringOption(flags, 'tier', null) != null;
      final driftRecoveryRequested =
          _stringOption(flags, 'recover-drift', null) != null ||
              _stringOption(flags, 'account', null) != null ||
              flags.contains('--yes');
      if (analyticsRecoveryRequested) {
        await _runAnalyticsStorageRecovery(flags, wantsJson);
      } else if (driftRecoveryRequested) {
        await _runDriftRecovery(flags, wantsJson);
      } else {
        await _runVerify(
          wantsJson,
          profile,
          excludedProviders,
          requireLive: flags.contains('--require-live'),
        );
      }
      return;
  }

  // Snapshot and the default status table share one collect.
  final results = await _read(profile, excludedProviders);
  final incidentInventory = _usingSimulation
      ? const AnalyticsIncidentInventory.suppressed()
      : await analyticsStorageIncidentInventory(
          results,
          includeUnavailable: profile == null && excludedProviders.isEmpty,
        );
  if (cmd == 'json' || (cmd.isEmpty && wantsJson)) {
    print(_jsonPretty(_snapshot(results, incidentInventory, profile)));
    return;
  }
  if (cmd.isEmpty || cmd == 'status' || cmd == 'doctor') {
    final docNow = nowEpoch();
    final sessionProjection = cmd == 'doctor' && !_usingSimulation
        ? claudeStatusDoctorJson(docNow)
        : null;
    if (wantsJson) {
      final pipePenalties = cmd == 'doctor'
          ? _pipePenaltyFor(results, docNow)
          : const <String, double>{};
      print(_jsonPretty({
        ..._snapshot(results, incidentInventory, profile),
        if (cmd == 'doctor')
          'providers': results
              .map(
                (q) => doctorProviderJson(
                  q,
                  docNow,
                  pipePenalty: pipePenaltyForQuota(q, pipePenalties),
                ),
              )
              .toList(),
        if (sessionProjection != null)
          'claude_session_projection': sessionProjection,
      }));
    } else {
      _printDoctor(
        results,
        preferenceOrder: profile?.preferenceOrder ?? const [],
        analyticsIncidentInventory: incidentInventory,
        hiddenTargets: _routeHintHiddenTargets(profile, excludedProviders),
      );
    }
    return;
  }
}

PortableDesktopSkew _portableDesktopSkew(QuotabotVersion cliVersion) =>
    findPortableDesktopVersionSkew(
      cliVersion: cliVersion,
      operatingSystem: Platform.operatingSystem,
      architecture: currentPortableDesktopArchitecture(),
      home: Platform.environment['HOME'],
      localAppData: Platform.environment['LOCALAPPDATA'],
    );

void _printPortableDesktopSkew(PortableDesktopSkew skew) {
  for (final line in skew.lines) {
    stdout.writeln(line);
  }
}

Map<String, Object?> _updateJson(
  QuotabotUpdateCheck check, {
  required bool installed,
  required bool forced,
  required PortableDesktopSkew skew,
}) {
  final payload = check.toJson(installed: installed, forced: forced);
  if (skew.hasNotices) payload['portable_desktop'] = skew.toJson();
  return payload;
}

Future<void> _runUpdate(Set<String> flags, bool wantsJson) async {
  final parsedCurrent = QuotabotVersion.tryParse(_version);
  if (parsedCurrent == null) {
    _printUpdateError(
      wantsJson,
      'the installed quotabot version is not a supported release version',
    );
    return;
  }
  final channel = flags.contains('--stable')
      ? UpdateChannel.stable
      : flags.contains('--preview') || parsedCurrent.isPrerelease
          ? UpdateChannel.preview
          : UpdateChannel.stable;
  final force = flags.contains('--force');
  final checkOnly = flags.contains('--check');
  try {
    final check = await checkForQuotabotUpdate(
      currentVersion: _version,
      channel: channel,
      targetTag: _stringOption(flags, 'target', null),
      githubToken: Platform.environment['GH_TOKEN'] ??
          Platform.environment['GITHUB_TOKEN'],
      client: sharedHttpClient,
    );
    final comparison = check.target.version.compareTo(check.current);
    final shouldInstall = !checkOnly && (comparison > 0 || force);
    if (!shouldInstall) {
      final skew = _portableDesktopSkew(check.current);
      if (wantsJson) {
        stdout.writeln(
          _jsonPretty(
            _updateJson(check, installed: false, forced: force, skew: skew),
          ),
        );
      } else if (comparison > 0) {
        final selection = check.channel == null
            ? 'exact target'
            : '${check.channel!.name} channel';
        stdout.writeln(
          'Update available: ${check.current} -> ${check.target.version} '
          '($selection).',
        );
        _printPortableDesktopSkew(skew);
      } else if (comparison < 0) {
        stdout.writeln(
          'Selected target ${check.target.version} is older than the installed '
          '${check.current}; add --force to install it.',
        );
        _printPortableDesktopSkew(skew);
      } else {
        stdout.writeln(check.channel == null
            ? 'quotabot ${check.current} matches the selected exact target.'
            : 'quotabot ${check.current} is up to date on the '
                '${check.channel!.name} channel.');
        _printPortableDesktopSkew(skew);
      }
      return;
    }

    final invocation = packagedInstallerInvocation(
      currentExecutable: Platform.resolvedExecutable,
      operatingSystem: Platform.operatingSystem,
      targetTag: check.target.tag,
      environment: Platform.environment,
    );
    if (!wantsJson) {
      stdout.writeln(
        '${force ? 'Installing' : 'Updating to'} ${check.target.tag} from the '
        'checksum-verified GitHub release...',
      );
    }
    final installerExit = await _runUpdateProcess(
      invocation.executable,
      invocation.arguments,
      environment: invocation.environment,
      quiet: wantsJson,
      timeout: const Duration(minutes: 10),
    );
    if (installerExit != 0) {
      throw QuotabotUpdateException(
        'the checksum-verified installer exited with code $installerExit',
      );
    }
    final verified = await _runUpdateProcessCapture(
      invocation.installedExecutable,
      const ['--version'],
      timeout: const Duration(seconds: 30),
    );
    final expectedVersion = 'quotabot ${check.target.version}';
    if (verified.exitCode != 0 || verified.stdout.trim() != expectedVersion) {
      throw const QuotabotUpdateException(
        'the installed executable did not report the selected version',
      );
    }
    final skew = _portableDesktopSkew(check.target.version);
    if (wantsJson) {
      stdout.writeln(
        _jsonPretty(
          _updateJson(check, installed: true, forced: force, skew: skew),
        ),
      );
    } else {
      stdout.writeln('Updated successfully to ${check.target.version}.');
      stdout.writeln('Run "quotabot doctor" to verify provider readiness.');
    }
  } on QuotabotUpdateException catch (error) {
    _printUpdateError(wantsJson, error.message, retryAfter: error.retryAfter);
  } on ProcessException {
    _printUpdateError(wantsJson, 'the packaged installer could not be started');
  } on TimeoutException {
    _printUpdateError(wantsJson, 'the packaged installer timed out');
  }
}

void _printUpdateError(bool wantsJson, String message, {int? retryAfter}) {
  if (wantsJson) {
    stdout.writeln(
      _jsonPretty({
        'schema': quotabotUpdateSchema,
        'ok': false,
        'error': message,
        if (retryAfter != null) 'retry_after_seconds': retryAfter,
      }),
    );
  } else {
    stderr.writeln('quotabot update: $message');
  }
  exitCode = _exitIoError;
}

Future<int> _runUpdateProcess(
  String executable,
  List<String> arguments, {
  required Map<String, String> environment,
  required bool quiet,
  required Duration timeout,
}) async {
  final process = await Process.start(
    executable,
    arguments,
    environment: environment,
    mode: ProcessStartMode.normal,
  );
  final stdoutDone = quiet
      ? process.stdout.drain<void>()
      : process.stdout.listen(stdout.add).asFuture<void>();
  final stderrDone = quiet
      ? process.stderr.drain<void>()
      : process.stderr.listen(stderr.add).asFuture<void>();
  try {
    final results = await Future.wait<dynamic>([
      process.exitCode,
      stdoutDone,
      stderrDone,
    ]).timeout(timeout);
    return results.first as int;
  } on TimeoutException {
    process.kill();
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
    }
    rethrow;
  }
}

Future<ProcessResult> _runUpdateProcessCapture(
  String executable,
  List<String> arguments, {
  required Duration timeout,
}) async {
  Process? process;
  try {
    process = await Process.start(executable, arguments);
    final capturedOut = process.stdout.transform(systemEncoding.decoder).join();
    final capturedError =
        process.stderr.transform(systemEncoding.decoder).drain<void>();
    final results = await Future.wait<dynamic>([
      process.exitCode,
      capturedOut,
      capturedError,
    ]).timeout(timeout);
    return ProcessResult(process.pid, results[0] as int, results[1], '');
  } on TimeoutException {
    process?.kill();
    rethrow;
  }
}

List<String> _profileLegacyCredentialFilterProviders(QuotaProfile profile) {
  final providers = <String>{};
  for (final entry in profile.accounts.entries) {
    if (entry.value.any(
      (account) => isLegacyCredentialProfileAccountFilter(entry.key, account),
    )) {
      providers.add(entry.key.trim().toLowerCase());
    }
  }
  final ordered = providers.toList()..sort();
  return ordered;
}

String _joinedProviderNames(List<String> providers) {
  final names = providers
      .map((provider) => switch (provider) {
            'claude' => 'Claude',
            'codex' => 'Codex',
            _ => provider,
          })
      .toList(growable: false);
  if (names.length < 2) return names.single;
  return '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
}

bool _isKnownCommand(String command) =>
    command.isEmpty || knownCliCommands.contains(command);

bool _usesQuotaRead(String cmd) =>
    cmd.isEmpty || _quotaReadCommands.contains(cmd);

const _quotaReadCommands = {
  'calibration',
  'check',
  'doctor',
  'explain',
  'json',
  'models',
  'report',
  'stats',
  'status',
  'suggest',
  'top',
  'verify',
  'wait',
  'watch',
};

/// The routing recommendation for [results], discounted by recent burn. Shared
/// by `suggest`, `doctor`, and the live `top` view so they never diverge.
/// The provider preference order from `--prefer=codex,claude`, most-preferred
/// first. Names are lowercased and trimmed, blanks dropped, and order and
/// duplicates left as given (the router uses first occurrence). Empty when the
/// flag is absent, so routing keeps its score-based pick.
List<String> _preferenceOrderFrom(Set<String> flags) {
  final raw = _stringOption(flags, 'prefer', null);
  if (raw == null) return const [];
  return [
    for (final part in raw.split(','))
      if (part.trim().isNotEmpty) part.trim().toLowerCase(),
  ];
}

({bool enabled, double threshold, bool ok}) _quotaStretchPolicy(
  Set<String> flags, {
  bool profileEnabled = false,
}) {
  final localFirst = flags.contains('--local-first');
  final explicitStretch = flags.contains('--quota-stretch');
  final rawThreshold = _stringOption(flags, 'stretch-threshold', null);
  if (localFirst && explicitStretch) {
    stderr.writeln(
      'quotabot: --local-first and --quota-stretch are mutually exclusive',
    );
    return (
      enabled: false,
      threshold: kDefaultQuotaStretchThreshold,
      ok: false,
    );
  }
  final enabled = !localFirst && (explicitStretch || profileEnabled);
  if (rawThreshold != null && !enabled) {
    stderr.writeln(
      'quotabot: --stretch-threshold requires --quota-stretch or a '
      'quota-stretch profile',
    );
    return (
      enabled: false,
      threshold: kDefaultQuotaStretchThreshold,
      ok: false,
    );
  }
  if (rawThreshold == null) {
    return (
      enabled: enabled,
      threshold: kDefaultQuotaStretchThreshold,
      ok: true,
    );
  }
  final parsed = double.tryParse(rawThreshold.trim());
  if (parsed == null ||
      !parsed.isFinite ||
      parsed < kMinQuotaStretchThreshold ||
      parsed > kMaxQuotaStretchThreshold) {
    stderr.writeln(
      'quotabot: --stretch-threshold must be between '
      '${kMinQuotaStretchThreshold.round()} and '
      '${kMaxQuotaStretchThreshold.round()}',
    );
    return (
      enabled: false,
      threshold: kDefaultQuotaStretchThreshold,
      ok: false,
    );
  }
  return (enabled: enabled, threshold: parsed, ok: true);
}

RouteSuggestion _suggestFor(
  List<ProviderQuota> results,
  int now, {
  double riskZ = 0,
  bool preferLocal = false,
  bool quotaStretch = false,
  double quotaStretchThreshold = kDefaultQuotaStretchThreshold,
  Map<String, double> costPenaltyByProvider = const {},
  double costWeight = kDefaultRoutingCostWeight,
  ModelRequirements? routeRequirements,
  bool tunedBurn = false,
  List<String> preferenceOrder = const [],
}) =>
    () {
      final activeLeases =
          Platform.environment['QUOTABOT_DEMO'] == '1' || _usingSimulation
              ? const <RouteLease>[]
              : const FileRouteLeaseStore().active(now);
      return decide(
        results,
        now,
        context: providerRouteDecisionContext(
          results,
          now,
          burnStatsByProvider: _burnStatsFor(results, now, tuned: tunedBurn),
          riskZ: riskZ,
          activeLeases: activeLeases,
          preferLocal: preferLocal,
          quotaStretch: quotaStretch,
          quotaStretchThreshold: quotaStretchThreshold,
          costPenaltyByProvider: costPenaltyByProvider,
          costWeight: costWeight,
          pipePenaltyByProvider: _pipePenaltyFor(results, now),
          catalog: kModelCatalog,
          routeRequirements: routeRequirements,
          preferenceOrder: preferenceOrder,
          fitrEvidence: _fitrEvidenceFor(now),
          snapshotSource: _simulatedSnapshot == null ? 'live' : 'simulation',
          snapshotAsOf: now,
        ),
      ).route;
    }();

Map<String, List<HeadroomBucket>> _calibrationBucketsFor(
  List<ProviderQuota> results,
) {
  final nonLocal = results.where((q) => !q.isLocal).toList();
  final counts = <String, int>{};
  for (final q in nonLocal) {
    counts[q.provider] = (counts[q.provider] ?? 0) + 1;
  }
  final byKey = <String, List<HeadroomBucket>>{};
  for (final q in nonLocal) {
    final duplicate = (counts[q.provider] ?? 0) > 1;
    final account = hasSpecificQuotaAccount(q.account) ? q.account : null;
    final buckets = _historyBuckets(
      q.provider,
      account: account,
      fallbackToProvider: !duplicate,
    );
    if (buckets.isNotEmpty) {
      final key = duplicate
          ? '${q.provider}:${stripTerminalControl(q.account)}'
          : q.provider;
      byKey[key] = buckets;
    }
  }
  return byKey;
}

Map<String, BurnStat> _burnStatsFor(
  List<ProviderQuota> results,
  int now, {
  bool tuned = false,
}) {
  if (Platform.environment['QUOTABOT_DEMO'] == '1') return demo.demoBurnStats();
  if (_usingSimulation) return const <String, BurnStat>{};
  // Opt-in: select the burn lookback on earlier recorded history and accept it
  // only when it improves on a later temporal holdout. Thin or non-improving
  // evidence keeps the shipped default.
  int? lookback;
  if (tuned) {
    final byProvider = _calibrationBucketsFor(results);
    lookback = tuneBurnLookback(byProvider, now).burnLookbackHours;
  }
  return recentBurnStatsByQuota(results, now, lookbackHours: lookback);
}

Map<String, double> _pipePenaltyFor(List<ProviderQuota> results, int now) {
  if (Platform.environment['QUOTABOT_DEMO'] == '1' || _usingSimulation) {
    return const <String, double>{};
  }
  return loadRoutedRequestSummary().pipePenaltyByProvider(now: now);
}

Map<String, FitrModelEvidence> _fitrEvidenceFor(int now) {
  if (Platform.environment['QUOTABOT_DEMO'] == '1' || _usingSimulation) {
    return const <String, FitrModelEvidence>{};
  }
  return loadFitrEvidenceMap(now: now);
}

List<HeadroomBucket> _historyBuckets(
  String provider, {
  String? account,
  bool fallbackToProvider = true,
}) =>
    _usingSimulation
        ? const <HeadroomBucket>[]
        : loadBuckets(
            provider,
            account: account,
            fallbackToProvider: fallbackToProvider,
          );

List<HeadroomBucket> _weeklyHistoryBuckets(
  String provider,
  int now, {
  String? account,
}) {
  final cutoff = now - 7 * 86400;
  return [
    for (final bucket in _historyBuckets(provider, account: account))
      if (bucket.start >= cutoff) bucket,
  ];
}

typedef StatsSeriesBucketLoader = List<HeadroomBucket> Function(
  String provider, {
  String? account,
  bool fallbackToProvider,
});

typedef StatsSeries = ({
  String key,
  String label,
  ProviderQuota quota,
  List<HeadroomBucket> buckets,
});

/// Bounded additive JSON fields for one stats row's storage diagnostic.
/// The notice serializer intentionally omits raw account and path data.
Map<String, dynamic> statsStorageNoticeFields(
  ProviderQuota quota,
  Map<String, AnalyticsStorageNotice> noticesByIdentity,
) {
  final notice = noticesByIdentity[quotaIdentityKeyFor(quota)];
  return notice == null
      ? const <String, dynamic>{}
      : <String, dynamic>{'storage_notice': notice.toJson()};
}

/// Human operator diagnostic for one quota row, or null for healthy storage.
String? analyticsStorageWarningForQuota(
  ProviderQuota quota,
  Map<String, AnalyticsStorageNotice> noticesByIdentity,
) =>
    noticesByIdentity[quotaIdentityKeyFor(quota)]?.summary;

/// Truthful empty-history label for one stats row.
String statsHistoryAvailabilityLabel(
  ProviderQuota quota,
  Map<String, AnalyticsStorageNotice> noticesByIdentity,
) =>
    noticesByIdentity.containsKey(quotaIdentityKeyFor(quota))
        ? 'affected history unavailable'
        : 'no history yet';

/// One bounded summary when several provider accounts share the same conflict.
String analyticsStorageSummary(List<AnalyticsStorageNotice> notices) =>
    notices.length == 1
        ? notices.single.summary
        : 'History incomplete - local analytics changed unexpectedly for '
            '${notices.length} provider accounts. Affected analytics are '
            'quarantined. Close every older quotabot process now. Run quotabot '
            'doctor for scoped recovery. Raw history is merged only when its '
            'ordered checkpoint proves both deltas.';

/// Additive snapshot field for the bounded local analytics incident inventory.
/// Incident JSON omits raw accounts and digests and never becomes provider
/// availability or routing data.
Map<String, dynamic> analyticsIncidentSnapshotFields(
  AnalyticsIncidentInventory inventory,
) =>
    <String, dynamic>{
      'analytics_incident_inventory': inventory.toJson(),
    };

/// Human summary for unresolved incidents whose exact account is absent from
/// the current snapshot.
String unavailableAnalyticsIncidentSummary(
  List<AnalyticsStorageIncident> incidents,
) {
  if (incidents.length == 1) {
    final incident = incidents.single;
    final provider = incident.providerName;
    final tier = incident.tiers.length == 1
        ? incident.tiers.single == 'history'
            ? 'recent history'
            : 'hourly analytics'
        : 'recent history and hourly analytics';
    return 'History incomplete - a $provider account not currently available '
        'in this snapshot has local $tier in quarantine. Current quota and '
        'routing are unaffected. If the account is signed out, reconnect it, '
        'then run quotabot doctor for exact recovery targeting.';
  }
  return 'History incomplete - local analytics for ${incidents.length} '
      'accounts not currently available in this snapshot remain quarantined. '
      'Current quota and routing are unaffected. Reconnect any signed-out '
      'account, then run quotabot doctor for exact recovery targeting.';
}

/// Builds the analytics series shown by `quotabot stats`.
///
/// Single-account providers keep their historical provider id as the output key
/// for compatibility, while duplicate provider accounts get account-qualified
/// keys and labels so their histories cannot overwrite each other.
List<StatsSeries> buildStatsSeries(
  List<ProviderQuota> results,
  String? only,
  StatsSeriesBucketLoader loadBucketsFor,
) {
  final onlyProvider = only?.toLowerCase();
  final quotas = [
    for (final q in results)
      if (!q.isLocal && (onlyProvider == null || q.provider == onlyProvider)) q,
  ]..sort((a, b) {
      final byProvider = a.provider.compareTo(b.provider);
      return byProvider == 0 ? a.account.compareTo(b.account) : byProvider;
    });
  final providerCounts = <String, int>{};
  for (final q in quotas) {
    providerCounts[q.provider] = (providerCounts[q.provider] ?? 0) + 1;
  }
  return [
    for (final q in quotas)
      _statsSeriesFor(
        q,
        providerCounts[q.provider] ?? 1,
        loadBucketsFor,
      ),
  ];
}

StatsSeries _statsSeriesFor(
  ProviderQuota quota,
  int providerCount,
  StatsSeriesBucketLoader loadBucketsFor,
) {
  final account = stripTerminalControl(quota.account);
  final displayAccount = quotaAccountDisplayLabel(account);
  final duplicateProvider = providerCount > 1;
  final bucketAccount =
      hasSpecificQuotaAccount(quota.account) ? quota.account : null;
  final fallbackToProvider = !duplicateProvider;
  return (
    key: duplicateProvider ? '${quota.provider}:$account' : quota.provider,
    label: duplicateProvider
        ? '${quota.provider} ($displayAccount)'
        : quota.provider,
    quota: quota,
    buckets: loadBucketsFor(
      quota.provider,
      account: bucketAccount,
      fallbackToProvider: fallbackToProvider,
    ),
  );
}

({double value, bool ok}) _riskFromFlags(Set<String> flags) {
  final raw = _stringOption(flags, 'risk', null);
  if (raw == null) return (value: 0, ok: true);
  final parsed = double.tryParse(raw.trim());
  if (parsed == null || !parsed.isFinite || parsed < 0 || parsed > 5) {
    stderr.writeln('quotabot: --risk must be between 0 and 5');
    return (value: 0, ok: false);
  }
  return (value: parsed, ok: true);
}

/// Parses a context size like "200k", "1m", or "200000" into tokens, or null.
int? _parseContext(String? s) {
  if (s == null) return null;
  final t = s.toLowerCase().trim();
  final mult = t.endsWith('m')
      ? 1000000
      : t.endsWith('k')
          ? 1000
          : 1;
  final digits = mult == 1 ? t : t.substring(0, t.length - 1);
  final value = double.tryParse(digits);
  if (value == null || !value.isFinite) return null;
  // Guard the scaled value too: round() throws on a non-finite double. Return
  // null so the caller reports an ordinary usage error instead of crashing.
  final scaled = value * mult;
  return scaled.isFinite ? scaled.round() : null;
}

/// Builds the model requirement filter from CLI flags: a coarse `--task` profile
/// overlaid with explicit `--min-context`, `--require-*`, and `--tier-*` flags.
/// quotabot never sees the task itself, only this profile.
({ModelRequirements requirements, bool ok}) _modelRequirements(
  Set<String> flags, {
  ModelBudgetPolicy defaultBudgetPolicy = ModelBudgetPolicy.any,
}) {
  final rawBudget = _stringOption(flags, 'budget', null);
  final budget = rawBudget == null
      ? defaultBudgetPolicy
      : rawBudget.trim().isEmpty
          ? null
          : modelBudgetPolicyFromName(rawBudget);
  if (budget == null) {
    stderr.writeln(
      'quotabot: unknown --budget value "$rawBudget" '
      '(use $modelBudgetPolicyChoices)',
    );
    return (requirements: const ModelRequirements(), ok: false);
  }
  final rawTask = _stringOption(flags, 'task', null);
  final task = rawTask?.trim().toLowerCase();
  const taskChoices = {'simple', 'standard', 'hard', 'complex', 'reasoning'};
  if (task != null && !taskChoices.contains(task)) {
    stderr.writeln(
      'quotabot: unknown --task value "$rawTask" '
      '(use simple, standard, hard, complex, or reasoning)',
    );
    return (requirements: const ModelRequirements(), ok: false);
  }
  final rawContext = _stringOption(flags, 'min-context', null);
  final minContext = _parseContext(rawContext);
  if (rawContext != null &&
      (minContext == null || minContext <= 0 || minContext > 1 << 31)) {
    stderr.writeln(
      'quotabot: --min-context must be positive and no greater than ${1 << 31}',
    );
    return (requirements: const ModelRequirements(), ok: false);
  }
  const tierRanks = {'light': 0, 'standard': 1, 'flagship': 2};
  final rawTierFloor = _stringOption(flags, 'tier-floor', null);
  final rawTierCeiling = _stringOption(flags, 'tier-ceiling', null);
  final tierFloor = rawTierFloor?.trim().toLowerCase();
  final tierCeiling = rawTierCeiling?.trim().toLowerCase();
  if (tierFloor != null && !tierRanks.containsKey(tierFloor)) {
    stderr.writeln('quotabot: unknown --tier-floor value "$rawTierFloor"');
    return (requirements: const ModelRequirements(), ok: false);
  }
  if (tierCeiling != null && !tierRanks.containsKey(tierCeiling)) {
    stderr.writeln('quotabot: unknown --tier-ceiling value "$rawTierCeiling"');
    return (requirements: const ModelRequirements(), ok: false);
  }
  if (tierFloor != null &&
      tierCeiling != null &&
      tierRanks[tierFloor]! > tierRanks[tierCeiling]!) {
    stderr.writeln(
      'quotabot: --tier-floor cannot be higher than --tier-ceiling',
    );
    return (requirements: const ModelRequirements(), ok: false);
  }
  final explicit = ModelRequirements(
    minContextTokens: minContext,
    requireTools: flags.contains('--require-tools'),
    requireVision: flags.contains('--require-vision'),
    requireReasoning: flags.contains('--require-reasoning'),
    tierFloor: tierFloor,
    tierCeiling: tierCeiling,
    budgetPolicy: budget,
  );
  return (
    requirements: taskProfile(task).merge(explicit),
    ok: true,
  );
}

/// True when the user passed any model-capability flag, so `suggest` should
/// recommend a concrete model rather than a provider.
bool _hasModelProfile(Set<String> flags) {
  return _hasCapabilityProfile(flags) || flags.contains('--use-expiring-quota');
}

bool _hasCapabilityProfile(Set<String> flags) {
  const bare = {
    '--require-tools',
    '--require-vision',
    '--require-reasoning',
  };
  if (flags.any(bare.contains)) return true;
  const prefixed = [
    '--task=',
    '--min-context=',
    '--tier-floor=',
    '--tier-ceiling=',
    '--budget=',
  ];
  return flags.any((f) => prefixed.any(f.startsWith));
}

({ModelRequirements? requirements, bool ok}) _routeRequirements(
  Set<String> flags,
) {
  final parsed = _modelRequirements(flags);
  if (!parsed.ok) return (requirements: null, ok: false);
  final rawBudget = _stringOption(flags, 'budget', null);
  if (parsed.requirements.isEmpty && rawBudget == null) {
    return (requirements: null, ok: true);
  }
  final requirements = rawBudget == null
      ? const ModelRequirements(budgetPolicy: ModelBudgetPolicy.quota)
          .merge(parsed.requirements)
      : parsed.requirements;
  return (requirements: requirements, ok: true);
}

bool _hasRouteCostPolicy(Set<String> flags) => flags.any(
    (f) => f.startsWith('--cost-penalty=') || f.startsWith('--cost-weight='));

({Map<String, double> penalties, double weight, bool ok}) _routeCostPolicy(
  Set<String> flags,
) {
  final rawPenalties = _stringOption(flags, 'cost-penalty', null);
  final parsed = parseProviderCostPenalties(rawPenalties);
  if (!parsed.ok) {
    stderr.writeln('quotabot: ${parsed.error}');
    return (penalties: const {}, weight: 0, ok: false);
  }
  final rawWeight = _stringOption(flags, 'cost-weight', null);
  var weight = parsed.penalties.isEmpty ? 0.0 : 1.0;
  if (rawWeight != null) {
    final parsedWeight = double.tryParse(rawWeight.trim());
    if (parsedWeight == null ||
        !parsedWeight.isFinite ||
        parsedWeight < 0 ||
        parsedWeight > kMaxRoutingCostWeight) {
      stderr.writeln('quotabot: --cost-weight must be between 0 and 10');
      return (penalties: const {}, weight: 0, ok: false);
    }
    weight = parsedWeight;
  }
  return (penalties: parsed.penalties, weight: weight, ok: true);
}

typedef _TierFitPolicy = ({
  List<TierPlanOption> plans,
  double maxBreachProbability,
  double? currentMonthlyPrice,
  bool ok,
});

_TierFitPolicy _tierFitPolicy(Set<String> flags) {
  final rawPlans = _stringOption(flags, 'tier-plan', null);
  final rawRisk = _stringOption(flags, 'tier-risk', null);
  final rawPrice = _stringOption(flags, 'current-price', null);
  if (rawPlans == null) {
    if (rawRisk != null || rawPrice != null) {
      stderr.writeln(
        'quotabot: --tier-risk and --current-price require --tier-plan',
      );
      return (
        plans: const [],
        maxBreachProbability: 0.05,
        currentMonthlyPrice: null,
        ok: false,
      );
    }
    return (
      plans: const [],
      maxBreachProbability: 0.05,
      currentMonthlyPrice: null,
      ok: true,
    );
  }

  final plans = _parseTierPlans(rawPlans);
  if (plans == null) {
    return (
      plans: const [],
      maxBreachProbability: 0.05,
      currentMonthlyPrice: null,
      ok: false,
    );
  }
  var risk = 0.05;
  if (rawRisk != null) {
    final parsed = double.tryParse(rawRisk.trim());
    if (parsed == null || !parsed.isFinite || parsed < 0 || parsed > 1) {
      stderr.writeln('quotabot: --tier-risk must be between 0 and 1');
      return (
        plans: const [],
        maxBreachProbability: 0.05,
        currentMonthlyPrice: null,
        ok: false,
      );
    }
    risk = parsed;
  }

  double? currentPrice;
  if (rawPrice != null) {
    final parsed = double.tryParse(rawPrice.trim());
    if (parsed == null || !parsed.isFinite || parsed < 0) {
      stderr.writeln('quotabot: --current-price must be a non-negative number');
      return (
        plans: const [],
        maxBreachProbability: risk,
        currentMonthlyPrice: null,
        ok: false,
      );
    }
    currentPrice = parsed;
  }

  return (
    plans: plans,
    maxBreachProbability: risk,
    currentMonthlyPrice: currentPrice,
    ok: true,
  );
}

List<TierPlanOption>? _parseTierPlans(String raw) {
  final plans = <TierPlanOption>[];
  for (final part in raw.split(',')) {
    final trimmed = part.trim();
    if (trimmed.isEmpty) continue;
    final fields = trimmed.split(':');
    if (fields.length < 2 || fields.length > 3) {
      stderr.writeln(
        'quotabot: --tier-plan entries must be name:cap[:monthly_price]',
      );
      return null;
    }
    final name = fields[0].trim();
    if (!RegExp(r'^[A-Za-z0-9 ._-]{1,64}$').hasMatch(name)) {
      stderr.writeln('quotabot: invalid tier plan name: $name');
      return null;
    }
    final cap = double.tryParse(fields[1].trim());
    if (cap == null || !cap.isFinite || cap <= 0 || cap > 1000) {
      stderr.writeln(
        'quotabot: tier plan cap must be > 0 and <= 1000 percent',
      );
      return null;
    }
    double? price;
    if (fields.length == 3 && fields[2].trim().isNotEmpty) {
      price = double.tryParse(fields[2].trim());
      if (price == null || !price.isFinite || price < 0) {
        stderr.writeln(
          'quotabot: tier plan monthly price must be non-negative',
        );
        return null;
      }
    }
    plans.add(TierPlanOption(
      name: name,
      capPercentOfCurrent: cap,
      monthlyPrice: price,
    ));
  }
  if (plans.isEmpty) {
    stderr.writeln('quotabot: --tier-plan must include at least one plan');
    return null;
  }
  return plans;
}

/// Prints a concrete-model recommendation for a task profile.
void printModelSuggestion(ModelSuggestion s, int now) {
  print('quotabot suggest  (best model for your task, 0 usage tokens)\n');
  final r = s.recommended;
  if (r == null) {
    print('  no model to route to right now');
  } else {
    final provenance = _modelEntryProvenance(r, now);
    print(
      '  ${style.green('->')} ${style.bold(r.model.id)} '
      '${style.dim('on ${r.provider}')} $provenance',
    );
  }
  print('  ${s.reason}\n');
  if (s.ranked.isEmpty) return;
  print('  candidates (best first):');
  for (final e in s.ranked) {
    final m = e.model;
    final budget = e.local
        ? style.cyan(_localModelBudgetLabel(e.model).padRight(9))
        : (e.headroomPercent == null
            ? style.dim('?'.padRight(9))
            : e.stale
                ? style.dim('${e.headroomPercent!.round()}% last'.padRight(9))
                : style.health(e.headroomPercent!,
                    '${e.headroomPercent!.round()}% free'.padRight(9)));
    final tier = m.tier == null ? '' : style.dim('  ${m.tier}');
    final spent = _modelAvailabilitySuffix(e);
    final provenance = _modelEntryProvenance(e, now);
    print(
      '    ${m.id.padRight(22)} ${e.provider.padRight(11)} '
      '$budget $provenance$tier$spent',
    );
  }
}

/// Reads a `--name=value` string option from [flags], or [dflt] when absent.
String? _stringOption(Iterable<String> flags, String name, String? dflt) {
  final prefix = '--$name=';
  for (final f in flags) {
    if (f.startsWith(prefix)) return f.substring(prefix.length);
  }
  return dflt;
}

const _valueOptions = {
  'account',
  'budget',
  'client',
  'cost-penalty',
  'cost-weight',
  'current-price',
  'deadline',
  'display-name',
  'exclude',
  'harness',
  'http-status',
  'idempotency-key',
  'interval',
  'lease-id',
  'lease-seconds',
  'limit',
  'min-context',
  'min-free',
  'mock-provider',
  'outcome',
  'plan',
  'prefer',
  'profile',
  'provider',
  'recover-analytics',
  'recover-drift',
  'retry-after',
  'risk',
  'sort',
  'state',
  'stretch-threshold',
  'task',
  'theme',
  'tier',
  'tier-ceiling',
  'tier-floor',
  'tier-plan',
  'tier-risk',
  'transport',
  'reset',
  'used',
  'waste-threshold',
  'webhook',
  'weight',
  'window',
  'target',
};

const _switchOptions = {
  '--codex-account',
  '--show-aliases',
  '--fresh',
  '--allow-external',
  '--color',
  '--check',
  '--force',
  '--help',
  '--include-accounts',
  '--json',
  '--local-first',
  '--network',
  '--no-color',
  '--once',
  '--on-restore',
  '--provider-route',
  '--preview',
  '--quota-stretch',
  '--reads',
  '--require-live',
  '--require-reasoning',
  '--require-tools',
  '--require-vision',
  '--show',
  '--stable',
  '--truecolor',
  '--tuned-burn',
  '--verbose',
  '--verify',
  '--use-expiring-quota',
  '--version',
  '--yes',
  '-h',
  '-v',
};

/// Rejects mistyped options and value options whose value was omitted. Without
/// this check both cases were silently ignored, so a command could report
/// success while running with a materially different routing or filter policy.
String? _optionError(List<String> args) {
  final valueOptionCounts = <String, int>{};
  for (final arg in args) {
    if (arg == '--') break;
    if (_switchOptions.contains(arg)) continue;
    if (!arg.startsWith('-')) continue;
    if (!arg.startsWith('--')) return 'unknown option "$arg"';

    final separator = arg.indexOf('=');
    final name = arg.substring(2, separator < 0 ? null : separator);
    if (_valueOptions.contains(name)) {
      if (separator < 0) return '--$name requires a value';
      final count = (valueOptionCounts[name] ?? 0) + 1;
      valueOptionCounts[name] = count;
      if (count > 1) return '--$name may be specified only once';
      continue;
    }
    return 'unknown option "$arg"';
  }
  return null;
}

String _optionName(String flag) {
  if (flag == '-h' || flag == '-v') return flag;
  final separator = flag.indexOf('=');
  return flag.substring(2, separator < 0 ? null : separator);
}

String? _commandOptionError(String command, Set<String> flags) {
  const jsonCommands = {
    'activity',
    'omarchy-accounts',
    '',
    'status',
    'claude-status',
    'connect',
    'doctor',
    'json',
    'check',
    'suggest',
    'stats',
    'report',
    'report-outcome',
    'watch',
    'models',
    'calibration',
    'lease',
    'manual',
    'explain',
    'verify',
    'update',
    'wait',
    'hide',
    'unhide',
    'hidden',
  };
  final allowed = <String>{'color', 'no-color'};
  if (jsonCommands.contains(command)) allowed.add('json');
  if (command == 'omarchy-accounts') allowed.add('show-aliases');
  if (command == 'activity') allowed.add('codex-account');
  if (command == 'claude-status') allowed.add('show');
  if (_usesQuotaRead(command)) {
    allowed.addAll(const {'profile', 'exclude'});
    if (command != 'explain') {
      allowed.addAll(const {'mock-provider', 'state', 'fresh', 'verbose'});
    }
  }
  switch (command) {
    case 'check':
      allowed.add('account');
    case 'connect':
      allowed.addAll(const {'transport', 'verify'});
    case 'lease':
      allowed.addAll(const {
        'account',
        'client',
        'idempotency-key',
        'lease-id',
        'lease-seconds',
        'provider',
        'weight',
      });
    case 'manual':
      allowed.addAll(const {
        'account',
        'display-name',
        'plan',
        'window',
        'used',
        'limit',
        'reset',
      });
    case 'suggest':
      allowed.addAll(const {
        'budget',
        'cost-penalty',
        'cost-weight',
        'local-first',
        'min-context',
        'prefer',
        'provider-route',
        'quota-stretch',
        'require-reasoning',
        'require-tools',
        'require-vision',
        'risk',
        'stretch-threshold',
        'task',
        'tier-ceiling',
        'tier-floor',
        'tuned-burn',
        'use-expiring-quota',
      });
    case 'models':
      allowed.addAll(const {
        'budget',
        'min-context',
        'require-reasoning',
        'require-tools',
        'require-vision',
        'task',
        'tier-ceiling',
        'tier-floor',
      });
    case 'stats':
      allowed.addAll(const {
        'current-price',
        'tier-plan',
        'tier-risk',
      });
    case 'report':
      allowed.add('include-accounts');
    case 'report-outcome':
      allowed.addAll(const {
        'account',
        'harness',
        'http-status',
        'lease-id',
        'outcome',
        'provider',
        'retry-after',
      });
    case 'top':
      allowed.addAll(const {'interval', 'sort', 'theme', 'truecolor'});
    case 'watch':
      allowed.addAll(const {
        'allow-external',
        'interval',
        'on-restore',
        'once',
        'waste-threshold',
        'webhook',
      });
    case 'wait':
      allowed.addAll(const {
        'account',
        'deadline',
        'interval',
        'min-free',
      });
    case 'explain':
      allowed.addAll(const {'network', 'reads'});
    case 'verify':
      allowed.addAll(const {
        'account',
        'recover-analytics',
        'recover-drift',
        'require-live',
        'tier',
        'yes',
      });
    case 'update':
      allowed.addAll(const {
        'check',
        'force',
        'preview',
        'stable',
        'target',
      });
  }
  for (final flag in flags) {
    final name = _optionName(flag);
    if (!allowed.contains(name)) {
      final label = command.isEmpty ? 'the default status command' : command;
      return '--$name is not valid for $label';
    }
  }
  final hasMock = flags.any((flag) => flag.startsWith('--mock-provider='));
  final hasState = flags.any((flag) => flag.startsWith('--state='));
  if (hasState && !hasMock) return '--state requires --mock-provider';
  if (command == 'update') {
    if (flags.contains('--stable') && flags.contains('--preview')) {
      return '--stable and --preview are mutually exclusive';
    }
    final hasTarget = flags.any((flag) => flag.startsWith('--target='));
    if (hasTarget &&
        (flags.contains('--stable') || flags.contains('--preview'))) {
      return '--target cannot be combined with --stable or --preview';
    }
    final target = _stringOption(flags, 'target', null);
    if (target != null) {
      final parsedTarget = QuotabotVersion.tryParse(target);
      if (parsedTarget == null || parsedTarget.tag != target) {
        return '--target must be vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-rc.N';
      }
    }
    if (flags.contains('--check') && flags.contains('--force')) {
      return '--check and --force are mutually exclusive';
    }
  }
  return null;
}

String? _positionalError(String command, List<String> positionals) {
  if (command == 'manual') {
    final action = positionals.length < 2 ? 'list' : positionals[1];
    final maximum = action == 'set' || action == 'remove' ? 3 : 2;
    if (positionals.length <= maximum) return null;
    return 'unexpected argument "${positionals[maximum]}" for manual $action';
  }
  if (command == 'theme') {
    final action = positionals.length < 2 ? 'list' : positionals[1];
    final maximum = switch (action) {
      'install' || 'update' || 'remove' => 3,
      _ => 2,
    };
    if (positionals.length <= maximum) return null;
    return 'unexpected argument "${positionals[maximum]}" for theme $action';
  }
  final maximum = switch (command) {
    'login' ||
    'logout' ||
    'check' ||
    'connect' ||
    'lease' ||
    'stats' ||
    'hide' ||
    'unhide' ||
    'wait' =>
      2,
    _ => 1,
  };
  if (positionals.length <= maximum) return null;
  return 'unexpected argument "${positionals[maximum]}" for '
      '${command.isEmpty ? 'the default status command' : command}';
}

List<String> _normalizeArgs(List<String> args) {
  final normalized = <String>[];
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--') {
      normalized.addAll(args.skip(i));
      break;
    }
    if (arg.startsWith('--') && !arg.contains('=')) {
      final name = arg.substring(2);
      if (_valueOptions.contains(name) &&
          i + 1 < args.length &&
          _isOptionValue(args[i + 1])) {
        normalized.add('$arg=${args[++i]}');
        continue;
      }
    }
    normalized.add(arg);
  }
  return normalized;
}

/// A separate argv token is an option value when it is not itself a flag.
/// A leading minus is still a value when the token is a signed number, so
/// `--used -1` reaches the same check as `--used=-1`.
bool _isOptionValue(String token) {
  if (!token.startsWith('-')) return true;
  return RegExp(r'^-\d+(\.\d+)?$').hasMatch(token);
}

String _shownReset(String? value) {
  final raw = (value ?? '').trim();
  if (raw.isEmpty) return 'VALUE';
  final clean = raw.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
  if (clean.length <= 64) return clean;
  return '${clean.substring(0, 61)}...';
}

ProviderExclusionParseResult _excludedProviders(Set<String> flags) {
  final raw = _stringOption(flags, 'exclude', null);
  final parsed = parseProviderExclusions(raw);
  if (!parsed.ok) {
    final invalid = parsed.invalidProvider;
    if (invalid == null) {
      stderr.writeln('quotabot: ${parsed.error}');
    } else {
      stderr.writeln('quotabot: invalid --exclude provider "$invalid"');
    }
  }
  return parsed;
}

({QuotaProfile? profile, bool ok}) _profileFromFlags(Set<String> flags) {
  final requested = _stringOption(flags, 'profile', null);
  if (requested == null || requested.trim().isEmpty) {
    return (profile: null, ok: true);
  }
  final profile = loadProfile(requested);
  if (profile == null) {
    stderr.writeln('quotabot: no profile named "$requested"');
    return (profile: null, ok: false);
  }
  return (profile: profile, ok: true);
}

({List<ProviderQuota>? snapshot, bool ok}) _simulationFromFlags(
  Set<String> flags,
) {
  final requested = flags
      .any((f) => f == '--mock-provider' || f.startsWith('--mock-provider='));
  if (!requested) return (snapshot: null, ok: true);

  final provider = _stringOption(flags, 'mock-provider', null);
  if (provider == null || provider.trim().isEmpty) {
    stderr.writeln('quotabot: --mock-provider requires a provider name');
    return (snapshot: null, ok: false);
  }

  final state = _stringOption(flags, 'state', 'healthy') ?? 'healthy';
  final normalizedState = normalizeSimulationState(state);
  if (normalizedState == null) {
    stderr.writeln(
      'quotabot: unknown --state "$state" '
      '(use ${simulationStates.join(', ')})',
    );
    return (snapshot: null, ok: false);
  }

  final snapshot = simulateFleet(
    provider: provider,
    state: normalizedState,
    now: nowEpoch(),
  );
  if (snapshot == null) {
    stderr.writeln('quotabot: invalid --mock-provider "$provider"');
    return (snapshot: null, ok: false);
  }
  return (snapshot: snapshot, ok: true);
}

Future<void> _runManual(
  List<String> pos,
  Set<String> flags,
  bool wantsJson,
) async {
  final action = pos.isEmpty ? 'list' : pos.first;
  switch (action) {
    case 'list':
      final entries = loadManualQuotaEntries();
      if (wantsJson) {
        print(_jsonPretty(_manualEntriesJson(entries)));
      } else {
        _printManualEntries(entries);
      }
      return;
    case 'set':
      if (pos.length < 2) {
        stderr.writeln(
          'usage: quotabot manual set <provider> --used N --limit N --reset VALUE',
        );
        exitCode = _exitUsage;
        return;
      }
      final now = nowEpoch();
      final resetValue = _stringOption(flags, 'reset', null);
      final built = buildManualQuotaEntry(
        provider: pos[1],
        displayName: _stringOption(flags, 'display-name', null),
        account: _stringOption(flags, 'account', null),
        plan: _stringOption(flags, 'plan', null),
        window: _stringOption(flags, 'window', null),
        used: _stringOption(flags, 'used', null),
        limit: _stringOption(flags, 'limit', null),
        reset: resetValue,
        now: now,
      );
      final entry = built.entry;
      if (entry == null) {
        stderr.writeln('quotabot: ${built.error}');
        stderr.writeln(
          'usage: quotabot manual set <provider> --used N --limit N --reset VALUE',
        );
        exitCode = _exitUsage;
        return;
      }
      if (entry.resetsAt <= now) {
        stderr.writeln(
          'warning: --reset ${_shownReset(resetValue)} is already in the past. '
          'Set a later time when this window should return.',
        );
      }
      setManualQuotaEntry(entry);
      if (wantsJson) {
        print(_jsonPretty({
          'schema': manualQuotaSchema,
          'entry': entry.toJson(),
        }));
      } else {
        stdout.writeln(
          'saved ${entry.provider} '
          '(${quotaAccountDisplayLabel(entry.account)}) '
          '${_manualNumber(entry.used)}/${_manualNumber(entry.limit)} '
          '${entry.window}',
        );
      }
      return;
    case 'remove':
      if (pos.length < 2) {
        stderr.writeln('usage: quotabot manual remove <provider>');
        exitCode = _exitUsage;
        return;
      }
      final removed = removeManualQuotaEntry(
        pos[1],
        account: _stringOption(flags, 'account', 'default') ?? 'default',
      );
      if (wantsJson) {
        print(_jsonPretty({
          'schema': manualQuotaSchema,
          'removed': removed,
        }));
      } else {
        stdout.writeln(
            removed ? 'removed ${pos[1]}' : 'no manual entry for ${pos[1]}');
      }
      return;
  }
  stderr.writeln('usage: quotabot manual [list|set|remove]');
  exitCode = _exitUsage;
}

Map<String, dynamic> _manualEntriesJson(List<ManualQuotaEntry> entries) => {
      'schema': manualQuotaSchema,
      'entries': entries.map((entry) => entry.toJson()).toList(),
    };

void _printManualEntries(List<ManualQuotaEntry> entries) {
  if (entries.isEmpty) {
    stdout.writeln('no manual quota entries');
    return;
  }
  final now = nowEpoch();
  for (final entry in entries) {
    stdout.writeln(
      '${entry.provider.padRight(14)} '
      '${quotaAccountDisplayLabel(entry.account).padRight(18)} '
      '${_manualNumber(entry.used)}/${_manualNumber(entry.limit)} '
      '${entry.window} '
      'resets in ${countdown(entry.resetsAt, now)}',
    );
  }
}

String _manualNumber(double value) =>
    value == value.roundToDouble() ? value.toInt().toString() : '$value';

/// Bounded health state for the long-running watch loop.
///
/// Poll exceptions advance the same backoff streak as unsuccessful snapshots.
/// Only the failure edge and the next successful edge return diagnostics, so a
/// persistent outage cannot flood an operator's stderr stream.
class WatchLoopHealth {
  int failStreak = 0;
  bool _pollFailureActive = false;

  String? recordSnapshot({required bool anyLive}) {
    if (!anyLive) return recordPollFailed();
    failStreak = 0;
    if (!_pollFailureActive) return null;
    _pollFailureActive = false;
    return 'quotabot watch: quota refresh recovered.';
  }

  String? recordPollFailed() {
    failStreak++;
    if (_pollFailureActive) return null;
    _pollFailureActive = true;
    return 'quotabot watch: quota refresh failed; retrying with backoff.';
  }
}

/// Describes configured webhook delivery without exposing a secret-capable URL.
String watchWebhookDeliverySummary(String? webhook) =>
    webhook == null ? '' : ' with webhook delivery enabled';

int _termCols() {
  try {
    return stdout.terminalColumns;
  } catch (_) {
    return 80;
  }
}

String _clock() {
  final d = DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
}

/// A short "updated 5s ago" / "just now" label from a last-collect epoch.
String _agoLabel(int lastCollect, int now) {
  if (lastCollect == 0) return 'updating...';
  final s = now - lastCollect;
  if (s < 2) return 'updated just now';
  if (s < 90) return 'updated ${s}s ago';
  return 'updated ${(s / 60).round()}m ago';
}

/// Usage errors for `version`. `--version` and `-v` stay valid on their own.
String? _versionUsageError(String cmd, List<String> pos, Set<String> flags) {
  for (final flag in flags) {
    if (flag == '--version' || flag == '-v') continue;
    if (flag.startsWith('--version=')) return '--version does not take a value';
    final name = _optionName(flag);
    final shown = flag.startsWith('--') ? '--$name' : flag;
    return '$shown is not valid for version';
  }
  if (pos.length > 1) {
    return 'unexpected argument "${pos[1]}" for version';
  }
  if (cmd.isNotEmpty &&
      cmd != 'version' &&
      cmd != 'help' &&
      !knownCliCommands.contains(cmd)) {
    return 'unexpected argument "$cmd" for version';
  }
  return null;
}

/// Usage errors for `top` that must be reported before any snapshot text.
String? _topUsageError(Set<String> flags) {
  final intervalRaw = _stringOption(flags, 'interval', null);
  if (intervalRaw != null && int.tryParse(intervalRaw) == null) {
    return '--interval must be an integer number of seconds';
  }
  final sortSpec =
      _stringOption(flags, 'sort', Platform.environment['QUOTABOT_SORT']);
  if (sortSpec != null &&
      sortSpec.isNotEmpty &&
      TopSort.parse(sortSpec) == null) {
    final names = TopSort.values.map((mode) => mode.cliName).join(', ');
    return 'unknown --sort value "$sortSpec" (use $names)';
  }
  return null;
}

/// `top`: a live, htop-style dashboard that redraws in place.
///
/// On a real terminal it enters the alternate screen, hides the cursor, reads
/// keys raw (q to quit, r to refresh now), repaints countdowns every second, and
/// re-collects on the same adaptive cadence as the desktop app (fast near a reset
/// or a tight cap, relaxed when healthy). `--interval=N` forces a fixed cadence;
/// `--truecolor` forces 24-bit gradients. When stdout is not a terminal it prints
/// one plain frame and exits, so `quotabot top | cat` still yields a snapshot.
Future<void> _runTop(
  Set<String> flags,
  QuotaProfile? profile,
  Set<String> excludedProviders,
) async {
  // The command switch reports this before any snapshot text. Repeat it here
  // so a direct call cannot turn a bad interval into the adaptive cadence.
  final topUsage = _topUsageError(flags);
  if (topUsage != null) {
    stderr.writeln('quotabot: $topUsage');
    exitCode = _exitUsage;
    return;
  }
  final intervalRaw = _stringOption(flags, 'interval', null);
  final parsedInterval = intervalRaw == null ? null : int.tryParse(intervalRaw);
  // A fixed cadence only when --interval is given; otherwise adapt like the app.
  final fixedInterval = parsedInterval?.clamp(2, 3600);
  final preferenceOrder = profile?.preferenceOrder ?? const <String>[];
  final color = _useColor(flags);
  final detected = flags.contains('--truecolor')
      ? ColorDepth.truecolor
      : detectColorDepth(Platform.environment,
          hasTerminal: stdout.hasTerminal, windowsHost: Platform.isWindows);
  final choice = resolveTopPalette(
    _stringOption(flags, 'theme', Platform.environment['QUOTABOT_THEME']),
  );
  final applyPalette = choice.applyTruecolor || flags.contains('--truecolor');
  final depth = applyPalette
      ? detected
      : detected == ColorDepth.truecolor
          ? ColorDepth.ansi256
          : detected;
  final palette = choice.palette;
  if (choice.notice != null) {
    stderr.writeln('quotabot: ${choice.notice}');
  }

  // Initial ordering: --sort=NAME (or QUOTABOT_SORT); the `s` key cycles it live.
  var sort = TopSort.defaultOrder;
  final sortSpec =
      _stringOption(flags, 'sort', Platform.environment['QUOTABOT_SORT']);
  if (sortSpec != null && sortSpec.isNotEmpty) {
    final parsed = TopSort.parse(sortSpec);
    if (parsed == null) {
      stderr.writeln('quotabot: unknown --sort value "$sortSpec" (use '
          '${TopSort.values.map((m) => m.cliName).join(', ')})');
      exitCode = _exitUsage;
      return;
    }
    sort = parsed;
  }

  final routeHintHidden = _routeHintHiddenTargets(profile, excludedProviders);

  if (!stdout.hasTerminal) {
    final data =
        await _collectProfiled(profile, excludedProviders: excludedProviders);
    final now = nowEpoch();
    final suggestion = _suggestFor(
      data,
      now,
      preferenceOrder: preferenceOrder,
    );
    final pipePenalties = _pipePenaltyFor(data, now);
    final lines = renderTopFrame(
      providers: sortProvidersForTop(data, suggestion, now, sort),
      suggestion: suggestion,
      now: now,
      width: 80,
      color: false,
      clock: _clock(),
      palette: palette,
      applyPalette: applyPalette,
      updated: _usingSimulation ? 'SIMULATION' : '',
      sort: sort == TopSort.defaultOrder ? '' : sort.label,
      hiddenTargets: routeHintHidden,
      pipePenaltyByProvider: pipePenalties,
    );
    stdout.writeln(lines.join('\n'));
    if (!anyProviderUsable(data, now)) exitCode = _exitUnavailable;
    return;
  }

  var data = <ProviderQuota>[];
  var pipePenalties = const <String, double>{};
  var loading = true;
  var lastCollect = 0;
  var failStreak = 0;
  var refreshFailure = '';
  var selected = 0; // cursor index into the visible (sorted, unhidden) list
  var inspectModels = false;
  var compareModels = false;
  // Provider/account identities hidden this session with the x key. Same
  // `provider` / `provider|account` targets as `quotabot hide`, persisted to
  // the active profile so a cancelled subscription stays off after quit.
  final hidden = <String>{};
  final sessionHidden = <String>{};
  var copied = ''; // transient confirmation shown after the copy-route key
  final quit = Completer<void>();
  Timer? repaint;
  var terminalActive = true;
  // First-load progress so the initial "reading quota" frame shows which
  // providers are in and which are still outstanding instead of a static line.
  final progressTotal = kProviderAdapterRegistry.length;
  var progressDone = 0;
  final progressPending = <String>{};
  var loadStart = nowEpoch();
  var refreshing = false;

  // The sorted, unhidden providers in rendered section order (active, needs
  // attention, idle) plus the routing suggestion for this frame, computed
  // together so the cursor, the rows, and the route line agree.
  ({List<ProviderQuota> visible, RouteSuggestion suggestion}) frame() {
    final now = nowEpoch();
    final routable = filterHiddenProvidersForTop(data, hidden);
    final suggestion = _suggestFor(
      routable,
      now,
      preferenceOrder: preferenceOrder,
    );
    final sorted = sortProvidersForTop(routable, suggestion, now, sort);
    final groups = partitionTopSections(
      [...sorted.where((q) => !q.isLocal), ...sorted.where((q) => q.isLocal)],
      now,
    );
    final visible = [...groups.active, ...groups.cached, ...groups.idle];
    return (visible: visible, suggestion: suggestion);
  }

  void draw() {
    if (!terminalActive) return;
    final now = nowEpoch();
    final List<String> lines;
    if (loading && data.isEmpty) {
      final elapsed = now - loadStart;
      lines = [
        '  ${style.bold('quotabot')}',
        '',
        fleetProgressLine(
          spinner: fleetSpinnerFrame(elapsed),
          done: progressDone,
          total: progressTotal,
          elapsedSeconds: elapsed,
          pending: progressPending.toList(),
        ),
        '  ${style.dim('live reads, usually under a minute')}',
      ];
    } else {
      final f = frame();
      final visible = f.visible;
      if (selected >= visible.length) selected = visible.length - 1;
      if (selected < 0 && visible.isNotEmpty) selected = 0;
      lines = renderTopFrame(
        providers: visible,
        suggestion: f.suggestion,
        now: now,
        width: _termCols(),
        color: color,
        clock: _clock(),
        hiddenTargets: {...routeHintHidden, ...hidden},
        pipePenaltyByProvider: pipePenalties,
        depth: depth,
        palette: palette,
        applyPalette: applyPalette,
        updated: _usingSimulation
            ? 'SIMULATION'
            : refreshing
                ? 'refreshing...'
                : refreshFailure.isEmpty
                    ? _agoLabel(lastCollect, now)
                    : refreshFailure,
        sort: sort.label,
        selected: (selected >= 0 && selected < visible.length)
            ? visible[selected].provider
            : null,
        selectedAccount: (selected >= 0 && selected < visible.length)
            ? visible[selected].account
            : null,
        hidden: hidden.length,
        copied: copied,
        inspectModels: inspectModels,
        compareModels: compareModels,
      );
    }
    final buf = StringBuffer()
      ..write('\x1B[?2026h') // begin synchronized update (no-op if unsupported)
      ..write('\x1B[H'); // cursor home
    for (final line in lines) {
      buf
        ..write(line)
        ..write('\x1B[K') // clear stale tail from a previous, longer frame
        ..write('\r\n');
    }
    buf
      ..write('\x1B[J') // clear any rows below a now-shorter frame
      ..write('\x1B[?2026l'); // end synchronized update
    stdout.write(buf.toString());
  }

  final reloader = TopRefreshCoordinator<List<ProviderQuota>>(
    collect: () {
      progressDone = 0;
      progressPending
        ..clear()
        ..addAll({
          for (final entry in kProviderAdapterRegistry) entry.displayName,
        });
      loadStart = nowEpoch();
      return _collectProfiled(
        profile,
        excludedProviders: excludedProviders,
        onProviderDone: (id, displayName, ok) {
          progressDone++;
          progressPending.remove(displayName);
          if (loading && data.isEmpty) draw();
        },
      );
    },
    apply: (fresh) {
      data = fresh;
      lastCollect = nowEpoch();
      pipePenalties = _pipePenaltyFor(fresh, lastCollect);
      loading = false;
      refreshing = false;
      refreshFailure = '';
      final anyLive = fresh.any((q) => q.ok && q.hasWindows && !q.stale);
      failStreak = anyLive ? 0 : failStreak + 1;
      draw();
    },
    onFailure: () {
      final note = data.isEmpty
          ? 'refresh failed - no quota data'
          : 'refresh failed - showing last known';
      data = retainSnapshotAfterRefreshFailure(data, note: note);
      loading = false;
      refreshing = false;
      refreshFailure = note;
      failStreak += 1;
      draw();
    },
    // Keep retrying after a transient collection error.
    nextDelaySeconds: () => nextRefreshSeconds(data, nowEpoch(),
        failStreak: failStreak,
        fixedIntervalSeconds: fixedInterval,
        providersWithUsageCooldowns: providersWithMetadataUsageCooldowns()),
  );

  final priorEcho = stdin.echoMode;
  final priorLine = stdin.lineMode;
  stdout.write('\x1B[?1049h\x1B[?25l'); // alternate screen + hide cursor
  try {
    stdin.echoMode = false;
    stdin.lineMode = false;
  } catch (_) {
    // Some terminals disallow raw mode; keys still arrive line-buffered.
  }

  void stop() {
    if (quit.isCompleted) return;
    terminalActive = false;
    repaint?.cancel();
    reloader.dispose();
    quit.complete();
  }

  bool selectedIsLocal() {
    final visible = frame().visible;
    return selected >= 0 &&
        selected < visible.length &&
        visible[selected].isLocal;
  }

  void moveSel(int delta) {
    copied = '';
    final visible = frame().visible;
    selected = moveSelection(selected, delta, visible.length);
    if (compareModels &&
        (selected < 0 ||
            selected >= visible.length ||
            !visible[selected].isLocal)) {
      compareModels = false;
    }
    draw();
  }

  void hideSel() {
    copied = '';
    final visible = frame().visible;
    if (selected >= 0 && selected < visible.length) {
      final target = durableHideTargetIn(visible[selected], data);
      hidden.add(target);
      sessionHidden.add(target);
      persistHiddenTarget(target, hide: true, profile: profile);
    }
    if (compareModels && !selectedIsLocal()) {
      compareModels = false;
    }
    draw(); // draw() reclamps the cursor to the now-shorter list
  }

  void unhideSession() {
    copied = '';
    if (sessionHidden.isEmpty) {
      hidden.clear();
      draw();
      return;
    }
    for (final target in sessionHidden) {
      persistHiddenTarget(target, hide: false, profile: profile);
    }
    hidden.removeAll(sessionHidden);
    sessionHidden.clear();
    draw();
    unawaited(reloader.refreshNow());
  }

  void copyRoute() {
    final r = frame().suggestion.recommended;
    final route = r?.provider ?? '';
    if (route.isEmpty) {
      copied = '(no route)';
    } else {
      stdout
          .write(osc52Copy(route)); // the terminal performs the clipboard copy
      copied = route;
    }
    draw();
  }

  final keys = stdin.listen((bytes) {
    for (var i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      // Arrow keys arrive as ESC [ A/B; consume the three bytes together.
      if (b == 27 && i + 2 < bytes.length && bytes[i + 1] == 91) {
        if (bytes[i + 2] == 65) moveSel(-1); // up
        if (bytes[i + 2] == 66) moveSel(1); // down
        i += 2;
        continue;
      }
      if (b == 113 || b == 81 || b == 3) return stop(); // q, Q, Ctrl-C
      if (b == 114 || b == 82) {
        copied = '';
        refreshing = true;
        draw();
        unawaited(reloader.refreshNow()); // r, R: coalesced refresh now
      } else if (b == 115 || b == 83) {
        copied = '';
        sort = sort.next; // s, S: cycle the ordering
        draw();
      } else if (b == 106) {
        moveSel(1); // j: down
      } else if (b == 107) {
        moveSel(-1); // k: up
      } else if (b == 120 || b == 104) {
        hideSel(); // x, h: hide the selected provider
      } else if (b == 117) {
        unhideSession(); // u: restore what this session hid
      } else if (b == 99 || b == 67) {
        if (inspectModels && selectedIsLocal()) {
          compareModels = !compareModels;
          draw();
        } else if (b == 99) {
          copyRoute(); // c: copy the recommended route to the clipboard
        }
      } else if (b == 109 || b == 77) {
        inspectModels = !inspectModels; // m, M: inspect selected models
        if (!inspectModels) compareModels = false;
        draw();
      }
    }
  });
  final sigint = ProcessSignal.sigint.watch().listen((_) => stop());

  draw(); // immediate "reading quota" frame
  unawaited(reloader.refreshNow());
  if (!quit.isCompleted) {
    repaint = Timer.periodic(const Duration(seconds: 1), (_) => draw());
  }

  await quit.future;
  repaint?.cancel();
  reloader.dispose();
  await keys.cancel();
  await sigint.cancel();
  try {
    stdin.echoMode = priorEcho;
    stdin.lineMode = priorLine;
  } catch (_) {
    // Best effort restore.
  }
  stdout.write('\x1B[?25h\x1B[?1049l'); // show cursor + leave alternate screen
}

Future<void> _runTheme(List<String> args) async {
  final action = args.isEmpty ? 'list' : args.first;
  switch (action) {
    case 'list':
    case 'install':
    case 'update':
    case 'remove':
      break;
    default:
      stderr.writeln(
        'usage: quotabot theme list | install <git-url> | update <git-url> | remove <slug>',
      );
      exitCode = _exitUsage;
      return;
  }
  if (action == 'list' && args.length > 1) {
    stderr.writeln('usage: quotabot theme list');
    exitCode = _exitUsage;
    return;
  }
  if (action != 'list' && args.length != 2) {
    stderr.writeln(
      action == 'remove'
          ? 'usage: quotabot theme remove <slug>'
          : 'usage: quotabot theme $action <git-url>',
    );
    exitCode = _exitUsage;
    return;
  }
  final store = UserThemeStore(UserThemeStore.platformThemesDirectory());
  switch (action) {
    case 'list':
      final loads = store.readAll();
      if (loads.isEmpty) {
        stdout.writeln('No user themes.');
        return;
      }
      for (final load in loads) {
        final theme = load.result.theme;
        if (theme != null) {
          final report = stripTerminalControl(load.result.report);
          final note = report.isEmpty ? '' : '  $report';
          stdout.writeln(
            '${stripTerminalControl(theme.slug)}  ${stripTerminalControl(theme.name)}$note',
          );
        } else if (load.result.refusal != null) {
          stdout.writeln(stripTerminalControl(load.result.refusal!));
        } else if (load.result.report.isNotEmpty) {
          stdout.writeln(stripTerminalControl(load.result.report));
        }
      }
    case 'install':
    case 'update':
      final result = await store.installFromGit(args[1]);
      if (!result.ok) {
        stderr.writeln(stripTerminalControl(result.message));
        exitCode = 1;
        return;
      }
      final verb = action == 'update' ? 'Updated' : 'Installed';
      final message = stripTerminalControl(
        result.message.replaceFirst('Installed', verb),
      );
      stdout.writeln(message);
      if (result.report.isNotEmpty) {
        stdout.writeln(stripTerminalControl(result.report));
      }
    case 'remove':
      final result = store.remove(args[1]);
      if (!result.ok) {
        stderr.writeln(stripTerminalControl(result.message));
        exitCode = result.message.contains('slug is invalid') ? _exitUsage : 1;
        return;
      }
      stdout.writeln(stripTerminalControl(result.message));
  }
}

void _printThemeHelp() {
  _helpLine('quotabot theme list');
  _helpLine('quotabot theme install <git-url>');
  _helpLine('quotabot theme update <git-url>');
  _helpLine('quotabot theme remove <slug>');
  _helpLine('');
  _helpLine(
    'Loads desktop color themes from the local themes directory. install and',
  );
  _helpLine(
    'update shallow-clone a git url with hooks disabled and copy only regular',
  );
  _helpLine(
    '*.toml files. A theme that is not strict #rrggbb or that fails the contrast',
  );
  _helpLine(
    'check is refused. remove deletes one user theme file and does not touch',
  );
  _helpLine('built-in themes.');
}

Future<void> _runClaudeStatus(Set<String> flags, bool wantsJson) async {
  final show = flags.contains('--show');
  if (claudeStatusShouldShowHelp(
    show: show,
    stdinIsTerminal: _stdinIsTerminal(),
  )) {
    _printClaudeStatusHelp();
    return;
  }
  final result = await runClaudeStatusCommand(
    show: show,
    asJson: wantsJson,
    stdin: stdin,
    now: nowEpoch(),
  );
  if (result.stdoutText.isNotEmpty) stdout.writeln(result.stdoutText);
  if (result.stderrText.isNotEmpty) stderr.writeln(result.stderrText);
  if (result.exitCode != 0) exitCode = result.exitCode;
}

bool _stdinIsTerminal() {
  try {
    return stdin.hasTerminal;
  } catch (_) {
    return false;
  }
}

void _printClaudeStatusHelp() {
  _helpLine('quotabot claude-status');
  _helpLine('');
  _helpLine(
    'Read a Claude Code status-line JSON payload on stdin and store only the',
  );
  _helpLine(
    'documented five-hour and seven-day plan windows. The command prints one',
  );
  _helpLine('status line and does not collect quota.');
  _helpLine('');
  _helpLine('  quotabot claude-status');
  _helpLine('  quotabot claude-status --show');
  _helpLine('  quotabot claude-status --show --json');
  _helpLine('');
  _helpLine(
    'Point Claude Code at the command yourself. quotabot does not write',
  );
  _helpLine('~/.claude and does not launch claude. Example settings:');
  _helpLine('');
  _helpLine(
    '  "statusLine": { "type": "command", "command": "quotabot claude-status" }',
  );
  _helpLine('');
  _helpLine(
    'Kept fields are rate_limits.five_hour and rate_limits.seven_day',
  );
  _helpLine(
    '(used_percentage and resets_at) plus the local time those values were',
  );
  _helpLine(
    'first observed. Transcripts, paths, cost, context, model, session',
  );
  _helpLine(
    'identifiers, and gateway spend limits are dropped before the file is',
  );
  _helpLine('written. Stdin is limited to 64 KiB.');
  _helpLine('');
  _helpLine(
    'The stored file is session-fed evidence for this machine. It is not an',
  );
  _helpLine(
    'account, not authoritative_live, and not a routing input. The same window',
  );
  _helpLine(
    'values do not refresh the observation time. A window at or past resets_at',
  );
  _helpLine(
    'is omitted. A payload with no rate_limits object leaves a previous file',
  );
  _helpLine(
    'in place. This does not prove idle-machine freshness. Exit 1 means the',
  );
  _helpLine('payload or stored file could not be used. Nothing is written.');
}

void _printHelp([String? command]) {
  switch (command) {
    case 'mcp':
      stdout.write(mcpServerUsage);
      return;
    case 'suggest':
      _printSuggestHelp();
      return;
    case 'models':
      _printModelsHelp();
      return;
    case 'update':
      _printUpdateHelp();
      return;
    case 'theme':
      _printThemeHelp();
      return;
    case 'claude-status':
      _printClaudeStatusHelp();
      return;
  }

  final focused = focusedCommandHelp(command);
  if (focused != null) {
    for (final line in focused) {
      _helpLine(line);
    }
    return;
  }

  String head(String s) => style.bold(s);
  _helpLine(
    '${style.bold('quotabot')} $_version  -  your AI subscription quota, in one place',
  );
  _helpLine('');
  _helpLine(head('USAGE'));
  _helpLine('  quotabot <command> [options]');
  _helpLine('  quotabot help <command>   options for that command');
  _helpLine('');
  _helpLine(head('SEE QUOTA'));
  _helpLine(
      '  activity            reported tokens today and over seven local dates');
  _helpLine(
    '  status              every provider, its windows and resets (default)',
  );
  _helpLine(
    '  doctor              same human view; JSON adds read_state and next_step',
  );
  _helpLine(
    '  omarchy-accounts    inspect saved Omarchy account windows on Linux',
  );
  _helpLine(
    '  claude-status       project a Claude Code status line into local evidence',
  );
  _helpLine(
    '  hide <provider>     keep a cancelled subscription off the default view',
  );
  _helpLine(
    '  unhide <provider>   show a previously hidden provider again',
  );
  _helpLine(
    '  hidden              list providers hidden by hide or top x',
  );
  _helpLine(
    '  top                 live dashboard (q quit, r refresh, s sort, j/k move, x hide, c copy, m models)',
  );
  _helpLine(
    '  watch               alert when a window goes red, naming where to route'
    ' (--webhook URL, --json, --once, --on-restore, --waste-threshold N)',
  );
  _helpLine(
    '  wait <provider>     block until confirmed capacity is >= --min-free or --deadline expires (exits 0/64/69)',
  );
  _helpLine(
    '  report-outcome      record one content-free harness outcome enum for local pipe health',
  );
  _helpLine(
    '  check <provider>    whether one provider is usable now; add --account for one returned account',
  );
  _helpLine(
    '  models              known model candidates, with budget + capabilities',
  );
  _helpLine(
    '  calibration         forecast reliability from recorded history',
  );
  _helpLine(
    '  manual              list, set, or remove self-reported quota entries',
  );
  _helpLine(
    '  theme               list, install, update, or remove a desktop color theme',
  );
  _helpLine(
    '  stats [provider]    90-day analytics: distribution, best windows, pace',
  );
  _helpLine(
    '  report              weekly quota health export; Markdown anonymizes accounts',
  );
  _helpLine(
    '  verify              honesty checks over one read; add --require-live for adapter health',
  );
  _helpLine(
    '                      recover one provider-drift baseline with --recover-drift, --account, and --yes',
  );
  _helpLine(
    '                      inspect or recover one quarantined analytics tier with --recover-analytics, --account, and --tier',
  );
  _helpLine(
    '  explain             show local reads and network hosts in the runtime trust boundary',
  );
  _helpLine('');
  _helpLine(head('ROUTE'));
  _helpLine(
    '  suggest             which subscription to use next (ranked); add a model'
    ' filter (e.g. --task) to get one recommended model',
  );
  _helpLine(
    '  lease [action]      inspect, reserve, renew, or release local routing leases',
  );
  _helpLine('');
  _helpLine(head('CONNECT'));
  _helpLine(
    '  connect [harness]   print MCP and outcome hook recipes without editing host files (--transport, --verify)',
  );
  _helpLine(
    '  login <provider>    connect grok, antigravity, claude, or codex '
    '(adds a refreshable path; inspect with doctor)',
  );
  _helpLine(
    '  logout <provider>   disconnect a provider in quotabot without changing host credentials',
  );
  _helpLine(
    '  manual set NAME --used N --limit N --reset VALUE'
    '  add/update a local entry',
  );
  _helpLine('');
  _helpLine(head('OTHER'));
  _helpLine(
    '  mcp                 MCP server over stdio; --http enables authenticated loopback HTTP',
  );
  _helpLine('  json                full snapshot as quotabot.v1 JSON');
  _helpLine(
    '  update              install the newest checksum-verified release',
  );
  _helpLine('  help, version');
  _helpLine('');
  _helpLine(head('OPTIONS'));
  _helpLine(
    '  --json              machine-readable output where supported '
    '(including suggest, models, report, verify, update)',
  );
  _helpLine(
    '  --include-accounts  report: include account labels in Markdown',
  );
  _helpLine(
    '  --account=VALUE     check: exact returned account; recovery: exact current account from unfiltered quotabot --json',
  );
  _helpLine(
    '                      if an incident account is unavailable, reconnect it and rerun doctor first',
  );
  _helpLine(
    '  --profile=NAME      use a local named profile view',
  );
  _helpLine(
    '  --mock-provider NAME --state NAME  deterministic test snapshot '
    '(${simulationStates.join(', ')})',
  );
  _helpLine(
    '  --color, --no-color force or disable color (also honors NO_COLOR)',
  );
  _helpLine(
    '  --interval=N        top: seconds between refreshes (2..3600, clamped; '
    'a non-integer is a usage error; default: adaptive). '
    'watch uses the same rules with 2..86400',
  );
  _helpLine(
    '  --sort=NAME         top: initial order (${TopSort.values.map((m) => m.cliName).join(', ')}); '
    'the s key cycles it; also QUOTABOT_SORT',
  );
  _helpLine(
    '  --truecolor         top: force 24-bit gradient meters',
  );
  _helpLine(
    '  --theme=NAME        top: 24-bit palette (${paletteNames.join(', ')}, '
    'or custom:HEX-HEX-HEX-HEX[-HEX]). No theme follows the terminal. Also QUOTABOT_THEME',
  );
  _helpLine(
    '  --risk=Z            suggest: risk aversion (0 = mean, higher avoids '
    'uncertain caps)',
  );
  _helpLine(
    '  --tuned-burn        suggest: use a holdout-validated burn lookback '
    '(see quotabot calibration)',
  );
  _helpLine(
    '  --local-first       suggest: prefer local runtime before subscription quota',
  );
  _helpLine(
    '  --quota-stretch     suggest: keep 25% quota in reserve, then prefer local',
  );
  _helpLine(
    '  --stretch-threshold=N  quota-stretch reserve, 20..50 (default 25)',
  );
  _helpLine(
    '  --prefer=A,B        suggest: provider preference among viable options '
    '(never overrides availability)',
  );
  _helpLine(
    '  --provider-route    suggest: keep provider output while applying model filters',
  );
  _helpLine(
    '  --cost-penalty=A:N  suggest: explicit relative cost penalty for provider A',
  );
  _helpLine(
    '  --cost-weight=N     suggest: scale explicit cost penalties (default 1 when set)',
  );
  _helpLine(
    '  --tier-plan=A:N[:P] stats: explicit plan cap percent and optional price',
  );
  _helpLine(
    '  --current-price=N --tier-risk=P  stats: tier-fit price/risk inputs',
  );
  _helpLine(
    '  --exclude=A,B       quota reads: ignore these providers after profile filtering',
  );
  _helpLine(
    '  --task=LEVEL        models/suggest: simple|standard|hard|reasoning',
  );
  _helpLine(
    '  --budget=POLICY     any|quota|local; models defaults any, model suggest quota',
  );
  _helpLine(
    '  --require-live      verify: fail unless every selected provider read is fresh',
  );
  _helpLine(
    '  --fresh             quota reads: bypass recent Claude sharing, retain backoff',
  );
  _helpLine(
    '  --recover-drift=P --account=A --yes  verify and replace one exact drift baseline',
  );
  _helpLine(
    '  --recover-analytics=P --account=A --tier=history|buckets  inspect one exact current-account quarantine; add --yes to archive first, then exact-merge provable history or restart the tier empty',
  );
  _helpLine(
    '  --use-expiring-quota suggest: prefer qualifying included quota projected to expire unused',
  );
  _helpLine(
    '  --min-context=N --require-tools/vision/reasoning --tier-floor/ceiling=T'
    '   models filters',
  );
  _helpLine('');
  _helpLine(
    style.dim(
        '  Quota and routing reads use metadata only and cost no usage tokens.'),
  );
  _helpLine(
    style.dim(
        '  Live reads may contact provider endpoints; state commands can write bounded local metadata.'),
  );
  _helpLine(
    style.dim('  Update contacts GitHub only when invoked.'),
  );
  _helpLine(
    style.dim(
        '  Local models (Ollama/LM Studio/Lemonade) appear once their server is'),
  );
  _helpLine(
    style.dim(
        '  running; LM Studio needs its local server started (lms server start).'),
  );
  _helpLine(
    style.dim('  Agents: see docs/AGENT-GUIDE.md. MCP server: quotabot mcp.'),
  );
}

void _printUpdateHelp() {
  String head(String value) => style.bold(value);
  _helpLine(
    '${style.bold('quotabot')} update  -  install a checksum-verified release',
  );
  _helpLine('');
  _helpLine(head('USAGE'));
  _helpLine('  quotabot update [--check] [--stable|--preview]');
  _helpLine(
    '  quotabot update [--check] --target=vMAJOR.MINOR.PATCH[-rc.N] [--force]',
  );
  _helpLine('');
  _helpLine(head('CHANNEL'));
  _helpLine(
    '  Stable builds follow stable releases. Release candidates follow the '
    'preview channel.',
  );
  _helpLine(
    '  --stable            select the newest published stable release',
  );
  _helpLine(
    '  --preview           include published release candidates',
  );
  _helpLine(
    '  --target=TAG        select one exact published release tag',
  );
  _helpLine('');
  _helpLine(head('CONTROL'));
  _helpLine(
    '  --check             report availability without changing the install',
  );
  _helpLine(
    '  --force             reinstall the selected version or allow rollback',
  );
  _helpLine(
    '  --json              emit quotabot.update.v1 instead of human output',
  );
  _helpLine('');
  _helpLine(
    '  Release discovery reads public GitHub metadata only after this command '
    'is invoked.',
  );
  _helpLine(
    '  Installation uses the updater bundled inside the verified CLI archive, '
    'downloads an exact tag,',
  );
  _helpLine(
    '  verifies its SHA-256 sidecar, activates one complete generation, and '
    'checks the installed version.',
  );
  _helpLine(
    '  A hand-extracted desktop bundle on a different version is named and '
    'left in place. Doctor prints the same notice.',
  );
}

void _printSuggestHelp() {
  String head(String value) => style.bold(value);
  _helpLine(
    '${style.bold('quotabot')} suggest  -  choose a provider or concrete model',
  );
  _helpLine('');
  _helpLine(head('USAGE'));
  _helpLine('  quotabot suggest [provider options]');
  _helpLine('  quotabot suggest [model filters]');
  _helpLine('  quotabot suggest --provider-route [model filters]');
  _helpLine('');
  _helpLine(head('ROUTING MODES'));
  _helpLine(
    '  With no model filters: quotabot.suggest.v1 provider ranking.',
  );
  _helpLine(
    '  With any --task, --budget, --min-context, --require-*, or --tier-*',
  );
  _helpLine(
    '  filter: quotabot.suggest_model.v1 concrete-model ranking.',
  );
  _helpLine(
    '  Add --provider-route to apply model requirements while keeping the',
  );
  _helpLine(
    '  provider schema.',
  );
  _helpLine('');
  _helpLine(head('PROVIDER OPTIONS'));
  _helpLine(
    '  --local-first              prefer a reachable local runtime now',
  );
  _helpLine(
    '  --quota-stretch            keep 25% included quota, then prefer local',
  );
  _helpLine(
    '  --stretch-threshold=N      reserve from 20 through 50 percent',
  );
  _helpLine(
    '  --risk=Z --tuned-burn      adjust for uncertainty and validated burn',
  );
  _helpLine(
    '  --prefer=A,B               order already-viable providers',
  );
  _helpLine(
    '  --cost-penalty=A:N         caller-supplied relative provider penalty',
  );
  _helpLine(
    '  --cost-weight=N            scale penalties from 0 through 10',
  );
  _helpLine('');
  _helpLine(head('MODEL OPTIONS'));
  _helpLine('  --task=simple|standard|hard|reasoning');
  _helpLine(
    '  --budget=any|quota|local   model suggestions default to quota',
  );
  _helpLine(
    '  --min-context=N --require-tools --require-vision --require-reasoning',
  );
  _helpLine('  --tier-floor=T --tier-ceiling=T');
  _helpLine(
    '  --use-expiring-quota       let qualifying expiring quota beat local',
  );
  _helpLine('');
  _helpLine(head('SHARED OPTIONS'));
  _helpLine(
    '  --json --fresh --verbose --profile=NAME --exclude=A,B --color --no-color',
  );
  _helpLine(
    '  --mock-provider=NAME --state=STATE   deterministic simulation',
  );
  _helpLine('');
  _helpLine(head('RULES'));
  _helpLine(
    '  --local-first and --quota-stretch cannot be combined.',
  );
  _helpLine(
    '  Provider options apply only to provider suggestions; add',
  );
  _helpLine(
    '  --provider-route to combine them with model requirements.',
  );
  _helpLine(
    '  --use-expiring-quota applies only to concrete-model suggestions.',
  );
  _helpLine(
    '  Paid catalog entries require explicit --budget=any model selection.',
  );
  _helpLine('');
  _helpLine(head('READ BOUNDARY'));
  _helpLine(
    '  Reads quota and model metadata and may refresh quotabot-owned grants,',
  );
  _helpLine(
    '  cache, and history. It makes no model call and reads no prompts or code.',
  );
  _helpLine('');
  _helpLine(head('EXAMPLES'));
  _helpLine('  quotabot suggest');
  _helpLine('  quotabot suggest --quota-stretch');
  _helpLine('  quotabot suggest --task=hard');
  _helpLine(
    '  quotabot suggest --provider-route --require-tools --budget=quota',
  );
  _helpLine('');
  _helpLine('Full command list: quotabot help. Details: docs/USAGE.md.');
}

void _printModelsHelp() {
  String head(String value) => style.bold(value);
  _helpLine(
    '${style.bold('quotabot')} models  -  inspect represented model candidates',
  );
  _helpLine('');
  _helpLine(head('USAGE'));
  _helpLine('  quotabot models [model filters]');
  _helpLine('');
  _helpLine(head('OUTPUT'));
  _helpLine(
    '  Lists represented candidates as quotabot.models.v1, ordered by current',
  );
  _helpLine(
    '  routability with availability, budget gate, capabilities, and tier.',
  );
  _helpLine('');
  _helpLine(head('FILTERS'));
  _helpLine('  --task=simple|standard|hard|reasoning');
  _helpLine(
    '  --budget=any|quota|local   defaults to any for inspection',
  );
  _helpLine(
    '  --min-context=N --require-tools --require-vision --require-reasoning',
  );
  _helpLine('  --tier-floor=T --tier-ceiling=T');
  _helpLine('');
  _helpLine(head('SHARED OPTIONS'));
  _helpLine(
    '  --json --fresh --verbose --profile=NAME --exclude=A,B --color --no-color',
  );
  _helpLine(
    '  --mock-provider=NAME --state=STATE   deterministic simulation',
  );
  _helpLine('');
  _helpLine(head('BUDGET RULES'));
  _helpLine(
    '  any may include credit-backed or paid catalog entries for inspection.',
  );
  _helpLine(
    '  quota admits measured included quota and local-runtime entries.',
  );
  _helpLine(
    '  local excludes cloud-offloaded models and reported upstream routing.',
  );
  _helpLine('');
  _helpLine(head('READ BOUNDARY'));
  _helpLine(
    '  Reads quota and model-list metadata and may refresh quotabot-owned',
  );
  _helpLine(
    '  grants, cache, and history. It never loads or invokes a model.',
  );
  _helpLine('');
  _helpLine(head('EXAMPLES'));
  _helpLine('  quotabot models');
  _helpLine('  quotabot models --budget=quota --require-tools');
  _helpLine('  quotabot models --budget=local --min-context=32768');
  _helpLine('');
  _helpLine('Full command list: quotabot help. Details: docs/USAGE.md.');
}

/// `quotabot watch`: poll quota on the adaptive cadence and emit a low-quota
/// alert the first time a provider's binding window crosses into red (spent or
/// nearly so), naming where to route next. With --waste-threshold=N it also
/// emits projected-waste alerts when quota is on pace to expire unused at reset.
/// With --webhook each alert is POSTed as quotabot.alert.v1 JSON (loopback only
/// unless --allow-external). --json prints alerts as JSON lines; --once runs a
/// single pass (for cron or tests); --interval=N pins the poll rate, otherwise
/// the adaptive cadence is used.
Future<void> _runWatch(
  Set<String> flags,
  QuotaProfile? profile,
  Set<String> excludedProviders,
) async {
  final preferenceOrder = profile?.preferenceOrder ?? const <String>[];
  final webhook = _stringOption(flags, 'webhook', null);
  final allowExternal = flags.contains('--allow-external');
  final wantsJson = flags.contains('--json');
  final once = flags.contains('--once');
  final onRestore = flags.contains('--on-restore');
  final wasteThresholdRaw = _stringOption(flags, 'waste-threshold', null);
  final wasteThreshold =
      wasteThresholdRaw == null ? null : double.tryParse(wasteThresholdRaw);
  final fixedIntervalRaw = _stringOption(flags, 'interval', null);
  final parsedFixedInterval =
      fixedIntervalRaw == null ? null : int.tryParse(fixedIntervalRaw);
  final fixedInterval = parsedFixedInterval?.clamp(2, 86400);

  if (fixedIntervalRaw != null && parsedFixedInterval == null) {
    stderr.writeln(
      'quotabot: --interval must be an integer number of seconds',
    );
    exitCode = _exitUsage;
    return;
  }

  if (wasteThresholdRaw != null &&
      (wasteThreshold == null ||
          !wasteThreshold.isFinite ||
          wasteThreshold < 0 ||
          wasteThreshold > 100)) {
    stderr.writeln('quotabot: --waste-threshold must be between 0 and 100');
    exitCode = _exitUsage;
    return;
  }

  // Fail loudly on an external webhook host that was not explicitly allowed,
  // rather than silently dropping every POST later.
  if (webhook != null && !allowExternal && !isLoopbackUrl(webhook)) {
    stderr.writeln('quotabot: webhook host is not loopback; pass '
        '--allow-external to enable external delivery');
    exitCode = 64;
    return;
  }

  final client = http.Client();
  var armed = <String>{};
  var wasteArmed = <String>{};
  var restoreArmed = <String>{};
  var restoreBoundaries = <String, int>{};
  final health = WatchLoopHealth();
  var data = <ProviderQuota>[];

  Future<({int fired, String? healthMessage})> pass() async {
    data =
        await _collectProfiled(profile, excludedProviders: excludedProviders);
    final now = nowEpoch();
    final anyLive = data.any((q) => q.ok && q.hasWindows && !q.stale);
    final healthMessage = health.recordSnapshot(anyLive: anyLive);
    final suggestion = _suggestFor(
      data,
      now,
      preferenceOrder: preferenceOrder,
    );
    final result = computeAlerts(
        snapshot: data, suggestion: suggestion, now: now, armed: armed);
    armed = result.armed;
    final fired = <QuotaAlert>[...result.fired];
    if (wasteThreshold != null) {
      final paceByProvider = <String, Pace>{};
      final tz = DateTime.now().timeZoneOffset;
      for (final q in data.where(
        (provider) => !provider.isLocal && !provider.isManual,
      )) {
        final ins = Insights.from(
          _historyBuckets(q.provider, account: q.account),
          now,
          tzOffset: tz,
        );
        final pace = _paceFor(q, ins, now);
        if (pace != null) paceByProvider[quotaIdentityKeyFor(q)] = pace;
      }
      final waste = computeProjectedWasteAlerts(
        snapshot: data,
        paceByProvider: paceByProvider,
        now: now,
        thresholdPercent: wasteThreshold,
        armed: wasteArmed,
      );
      wasteArmed = waste.armed;
      fired.addAll(waste.fired);
    }
    if (onRestore) {
      final restored = computeCapacityRestoredAlerts(
        snapshot: data,
        now: now,
        armed: restoreArmed,
        lastRestoredBoundaries: restoreBoundaries,
      );
      restoreArmed = restored.armed;
      restoreBoundaries = restored.lastRestoredBoundaries;
      fired.addAll(restored.fired);
    }
    for (final a in fired) {
      if (wantsJson) {
        // Alert JSON is one machine-readable line. Wrapping it breaks parsers.
        print(jsonEncode(a.toJson()));
      } else {
        final tag = a.kind == QuotaAlertKind.capacityRestored
            ? style.green('[ok]')
            : a.severity == AlertSeverity.red
                ? style.red('[red]')
                : style.orange('[amber]');
        final fallback = a.kind == QuotaAlertKind.lowQuota && a.routeTo == null
            ? _quotaAlertFallback(suggestion.fallback, now)
            : '';
        final provenance = quotaAlertProvenance(a, data, now);
        _helpLine('$tag ${a.message}$fallback $provenance');
      }
      if (webhook != null) {
        final r = await postAlert(webhook, a.toJson(),
            allowExternal: allowExternal, client: client);
        if (!r.ok) {
          stderr.writeln('quotabot: webhook POST failed '
              '(${r.error ?? 'HTTP ${r.statusCode}'})');
        }
      }
    }
    return (fired: fired.length, healthMessage: healthMessage);
  }

  if (once) {
    final result = await pass();
    // A one-shot run that fired nothing must still confirm it ran, so an empty
    // result reads as "checked, all clear" instead of a hang or a broken read.
    if (result.fired == 0 && !wantsJson) {
      final scope = wasteThreshold == null
          ? 'no window has crossed into red'
          : 'no window is red and no renewing quota is projected to go to waste';
      _helpLine('quotabot watch: all clear - $scope.');
    }
    client.close();
    return;
  }

  if (!wantsJson) {
    final wasteText = wasteThreshold == null
        ? ''
        : ' and projected waste >= ${wasteThreshold.toStringAsFixed(1)}%';
    final restoreText = onRestore ? ' and confirmed capacity restores' : '';
    final webhookText = watchWebhookDeliverySummary(webhook);
    stderr.writeln(
        'quotabot watch: alerting on red crossings$wasteText$restoreText'
        '$webhookText. Ctrl-C to stop.');
  }

  final quit = Completer<void>();
  Timer? timer;
  Future<void>? inFlight;
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    timer?.cancel();
    if (!quit.isCompleted) quit.complete();
  });

  late final Future<void> Function() loop;
  loop = () {
    if (quit.isCompleted) return Future<void>.value();
    final run = () async {
      String? healthMessage;
      try {
        final result = await pass();
        healthMessage = result.healthMessage;
      } catch (_) {
        healthMessage = health.recordPollFailed();
      }
      if (healthMessage != null) {
        stderr.writeln(healthMessage);
      }
      if (quit.isCompleted) return;
      final secs = nextRefreshSeconds(data, nowEpoch(),
          failStreak: health.failStreak,
          fixedIntervalSeconds: fixedInterval,
          providersWithUsageCooldowns: providersWithMetadataUsageCooldowns());
      if (!quit.isCompleted) {
        timer = RefreshTimer.seconds(secs, loop);
      }
    }();
    inFlight = run;
    return run;
  };

  await loop();
  await quit.future;
  timer?.cancel();
  await inFlight;
  await sigint.cancel();
  client.close();
}

Future<void> _runWait(
  String providerQuery,
  Set<String> flags,
  bool wantsJson,
  QuotaProfile? profile,
  Set<String> excludedProviders,
) async {
  final account = _stringOption(flags, 'account', null);
  final minFreeRaw = _stringOption(flags, 'min-free', null);
  final minFree =
      minFreeRaw == null ? kAlertRedBelow : double.tryParse(minFreeRaw);
  if (minFreeRaw != null &&
      (minFree == null || !minFree.isFinite || minFree < 0 || minFree > 100)) {
    stderr.writeln('quotabot: --min-free must be between 0 and 100');
    exitCode = _exitUsage;
    return;
  }

  final deadlineRaw = _stringOption(flags, 'deadline', null);
  final deadlineSeconds = deadlineRaw == null
      ? kDefaultWaitDeadlineSeconds
      : parseWaitDuration(deadlineRaw);
  if (deadlineRaw != null && deadlineSeconds == null) {
    stderr.writeln(
      'quotabot: --deadline must be a positive duration like 30s, 15m, 2h, or 1d (up to 7d)',
    );
    exitCode = _exitUsage;
    return;
  }

  final fixedIntervalRaw = _stringOption(flags, 'interval', null);
  final parsedInterval =
      fixedIntervalRaw == null ? null : int.tryParse(fixedIntervalRaw);
  if (fixedIntervalRaw != null && parsedInterval == null) {
    stderr.writeln(
      'quotabot: --interval must be an integer number of seconds',
    );
    exitCode = _exitUsage;
    return;
  }
  final fixedInterval = parsedInterval?.clamp(2, 86400);

  var cancelled = false;
  Completer<void>? pendingWait;
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    cancelled = true;
    final activeWait = pendingWait;
    if (activeWait != null && !activeWait.isCompleted) {
      activeWait.complete();
    }
  });

  try {
    final result = await runQuotaWait(
      providerQuery: providerQuery,
      account: account,
      minFreePercent: minFree!,
      deadlineSeconds: deadlineSeconds!,
      fixedIntervalSeconds: fixedInterval,
      readSnapshot: () => _collectProfiled(
        profile,
        excludedProviders: excludedProviders,
      ),
      waitForNextPoll: (duration) async {
        if (cancelled) return;
        final done = Completer<void>();
        pendingWait = done;
        final timer = RefreshTimer.seconds(duration.inSeconds, () {
          if (!done.isCompleted) done.complete();
        });
        try {
          await done.future;
        } finally {
          timer.cancel();
          if (identical(pendingWait, done)) pendingWait = null;
        }
      },
      shouldCancel: () => cancelled,
      providersWithUsageCooldowns: providersWithMetadataUsageCooldowns,
      preferenceOrder: profile?.preferenceOrder ?? const <String>[],
      suggestAlternative: (snapshot, now) => _suggestFor(
        snapshot,
        now,
        preferenceOrder: profile?.preferenceOrder ?? const <String>[],
      ),
    );
    if (wantsJson) {
      print(_jsonPretty(result.toJson()));
    } else if (result.restored) {
      _helpLine(
        '${style.green('[ok]')} ${result.provider} ${result.window ?? ''} '
        'restored at ${result.freePercent?.round() ?? 0}% free '
        '(${result.sourceClass?.wireName ?? 'unknown'}, as_of=${result.asOf})',
      );
    } else {
      final alt = result.alternativeRoute;
      final altText = alt == null
          ? ''
          : ' (next: ${alt.provider}${alt.freePercent != null ? ' ${alt.freePercent!.round()}% free' : ''})';
      stderr.writeln(
        'quotabot wait: ${result.provider} ${result.status.wireName}'
        '${result.reason != null ? ' (${result.reason})' : ''}$altText',
      );
    }
    exitCode = result.restored ? 0 : _exitUnavailable;
  } on QuotaWaitUsageError catch (error) {
    stderr.writeln('quotabot: ${error.message}');
    exitCode = _exitUsage;
  } finally {
    await sigint.cancel();
  }
}

void _runReportOutcome(Set<String> flags, bool wantsJson) {
  final provider = _stringOption(flags, 'provider', null);
  final outcome = _stringOption(flags, 'outcome', null);
  if (provider == null || outcome == null) {
    stderr.writeln(
      'usage: quotabot report-outcome --provider=<id> --outcome=<enum>',
    );
    exitCode = _exitUsage;
    return;
  }

  final statusRaw = _stringOption(flags, 'http-status', null);
  final parsedStatus = statusRaw == null ? null : int.tryParse(statusRaw);
  if (statusRaw != null && parsedStatus == null) {
    stderr.writeln('quotabot: --http-status must be an integer (100..599)');
    exitCode = _exitUsage;
    return;
  }

  final retryRaw = _stringOption(flags, 'retry-after', null);
  final parsedRetry = retryRaw == null ? null : int.tryParse(retryRaw);
  if (retryRaw != null && parsedRetry == null) {
    stderr.writeln('quotabot: --retry-after must be an integer (0..86400)');
    exitCode = _exitUsage;
    return;
  }

  final result = recordHarnessOutcome(
    provider: provider,
    outcome: outcome,
    account: _stringOption(flags, 'account', null),
    leaseId: _stringOption(flags, 'lease-id', null),
    httpStatus: parsedStatus,
    retryAfterSeconds: parsedRetry,
    harness: _stringOption(flags, 'harness', null),
  );
  if (!result.recorded) {
    stderr.writeln('quotabot: ${result.reason ?? 'outcome report is invalid'}');
    exitCode = _exitUsage;
    return;
  }
  if (wantsJson) {
    print(_jsonPretty(result.toJson()));
  } else {
    final rec = result.record!;
    final penaltyText = result.routingPenaltyPercent > 0
        ? ' (${result.routingPenaltyPercent.toStringAsFixed(0)}% penalty)'
        : '';
    _helpLine(
      '${style.bold(rec.provider)}: ${rec.outcome.wireName} recorded '
      '(${result.pipeHealth}$penaltyText)',
    );
  }
}

Future<void> _runConnect(
  List<String> rest,
  Set<String> flags,
  bool wantsJson,
) async {
  final transport = _stringOption(flags, 'transport', 'stdio')!;
  final normalizedTransport = transport.trim().toLowerCase();
  if (normalizedTransport != 'stdio' && normalizedTransport != 'http') {
    stderr.writeln(
      'quotabot: invalid --transport "$transport" (use stdio or http)',
    );
    exitCode = _exitUsage;
    return;
  }
  final targetArg = rest.isEmpty ? null : rest.first;
  String? target;
  if (targetArg != null) {
    target = normalizeConnectTarget(targetArg);
    if (target == null) {
      stderr.writeln(
        'quotabot: unknown harness "$targetArg" '
        '(use ${connectTargets.join(', ')})',
      );
      exitCode = _exitUsage;
      return;
    }
  }

  final verifyRequested = flags.contains('--verify');
  final selfCheck = verifyRequested ? await verifyMcpSelfCheck() : null;
  if (selfCheck != null && !selfCheck.ok) {
    exitCode = 1;
  }

  final detected =
      _usingSimulation ? const <String>[] : detectInstalledHarnesses();
  final guides = target != null
      ? <HarnessConnectionGuide>[
          renderHarnessConnection(target, transport: normalizedTransport),
        ]
      : <HarnessConnectionGuide>[
          for (final id in detected)
            renderHarnessConnection(id, transport: normalizedTransport),
        ];

  if (wantsJson) {
    print(_jsonPretty({
      'schema': connectReportSchema,
      'transport': normalizedTransport,
      'detected_harnesses': detected,
      'supported_harnesses': connectTargets,
      'guides': [for (final guide in guides) guide.toJson()],
      if (selfCheck != null) 'mcp_verify': selfCheck.toJson(),
    }));
    return;
  }

  if (target == null) {
    _helpLine(
      '${style.bold('quotabot connect')}  '
      '${style.dim('(read-only connection recipes; host files are never modified)')}',
    );
    _helpLine('');
    if (detected.isEmpty) {
      _helpLine(
        'No local harness directories detected. Supported targets:',
      );
      _helpLine('  ${connectTargets.join(', ')}');
      _helpLine('Run: quotabot connect <harness> [--transport=stdio|http]');
    } else {
      _helpLine('Detected harnesses: ${detected.join(', ')}');
      _helpLine(
        'Print one recipe: quotabot connect <harness> [--transport=stdio|http]',
      );
      for (final guide in guides) {
        _helpLine('');
        for (final line in guide.lines) {
          _helpLine(line);
        }
      }
    }
  } else {
    for (final line in guides.single.lines) {
      _helpLine(line);
    }
  }

  if (selfCheck != null) {
    _helpLine('');
    if (selfCheck.ok) {
      _helpLine(
        style.green(
          'MCP self-check passed: ${selfCheck.toolCount} tools listed in ${selfCheck.elapsedMs}ms',
        ),
      );
    } else {
      _helpLine(
        style.red(
          'MCP self-check failed: ${selfCheck.error ?? 'unknown error'}',
        ),
      );
    }
  }
}

void _runLease(
  List<String> rest,
  Set<String> flags,
  bool wantsJson,
) {
  final action = (rest.isEmpty ? 'list' : rest.first).trim().toLowerCase();
  if (!const {'list', 'reserve', 'renew', 'release'}.contains(action)) {
    stderr.writeln(
      'quotabot: unknown lease action "$action" '
      '(use list, reserve, renew, or release)',
    );
    exitCode = _exitUsage;
    return;
  }

  final now = nowEpoch();
  const store = FileRouteLeaseStore();
  switch (action) {
    case 'list':
      final state = store.activeState(now);
      if (wantsJson) {
        print(_jsonPretty({
          'schema': 'quotabot.leases.v1',
          'as_of': now,
          'lease_store_available': state.available,
          if (!state.available && state.reason != null)
            'lease_store_reason': state.reason,
          'active_leases': state.activeLeases.map((l) => l.toJson()).toList(),
          'discounts': leaseDiscounts(state.activeLeases)
              .map((d) => d.toJson())
              .toList(),
        }));
      } else if (!state.available) {
        stderr
            .writeln('quotabot: ${state.reason ?? 'lease store unavailable'}');
        exitCode = _exitUnavailable;
        return;
      } else if (state.activeLeases.isEmpty) {
        _helpLine('No active routing leases.');
      } else {
        for (final lease in state.activeLeases) {
          final remaining = (lease.expiresAt - now).clamp(0, 1 << 31);
          _helpLine(
            '${lease.id}  ${lease.provider}/${lease.account}  '
            '-${lease.weightPercent.round()}%  ${remaining}s left',
          );
        }
      }
      if (!state.available) exitCode = _exitUnavailable;
      return;
    case 'reserve':
      final rawProvider = _stringOption(flags, 'provider', null);
      final parsedProvider = parseExactProviderSelector(rawProvider);
      final rawAccount = _stringOption(flags, 'account', null);
      final parsedAccount = rawAccount == null
          ? (value: 'default', error: null)
          : parseExactAccountSelector(rawAccount);
      final secondsRaw = _stringOption(flags, 'lease-seconds', null);
      final secondsParsed = secondsRaw == null
          ? (value: defaultLeaseSeconds, error: null)
          : int.tryParse(secondsRaw) == null
              ? (value: null, error: 'lease_seconds must be an integer')
              : parseLeaseSeconds(int.parse(secondsRaw));
      final weightRaw = _stringOption(flags, 'weight', null);
      final weightParsed = weightRaw == null
          ? (value: defaultLeaseWeightPercent, error: null)
          : double.tryParse(weightRaw) == null
              ? (value: null, error: 'weight_percent must be numeric')
              : parseLeaseWeight(double.parse(weightRaw));
      final clientParsed =
          parseLeaseClient(_stringOption(flags, 'client', null));
      final rawKey = _stringOption(flags, 'idempotency-key', null);
      final keyParsed = parseIdempotencyKey(rawKey);
      final error = parsedProvider.error ??
          parsedAccount.error ??
          secondsParsed.error ??
          weightParsed.error ??
          clientParsed.error ??
          keyParsed.error;
      if (error != null || parsedProvider.value == null) {
        stderr.writeln('quotabot: $error');
        exitCode = _exitUsage;
        return;
      }
      final reservation = store.reserve(
        provider: parsedProvider.value!,
        account: parsedAccount.value ?? 'default',
        now: now,
        leaseSeconds: secondsParsed.value!,
        weightPercent: weightParsed.value!,
        client: clientParsed.value,
        idempotencyKey: keyParsed.value,
      );
      if (wantsJson) {
        print(_jsonPretty({
          'schema': 'quotabot.reserve.v1',
          'as_of': now,
          'reserved': reservation.reserved,
          'reused': reservation.reused,
          'reason': reservation.reason,
          'lease': reservation.lease?.toJson(),
          'active_leases': leaseDiscounts(reservation.activeLeases)
              .map((d) => d.toJson())
              .toList(),
        }));
      } else if (reservation.reserved && reservation.lease != null) {
        final lease = reservation.lease!;
        _helpLine(
          '${style.bold(lease.provider)}: ${reservation.reused ? 'reused' : 'reserved'} '
          '${lease.id} (${lease.expiresAt - now}s TTL)',
        );
      } else {
        stderr.writeln('quotabot: ${reservation.reason}');
      }
      if (!reservation.reserved) exitCode = _exitUnavailable;
      return;
    case 'renew':
      final parsedId = parseLeaseId(_stringOption(flags, 'lease-id', null));
      final secondsRaw = _stringOption(flags, 'lease-seconds', null);
      final secondsParsed = secondsRaw == null
          ? (value: defaultLeaseSeconds, error: null)
          : int.tryParse(secondsRaw) == null
              ? (value: null, error: 'lease_seconds must be an integer')
              : parseLeaseSeconds(int.parse(secondsRaw));
      final error = parsedId.error ?? secondsParsed.error;
      if (error != null || parsedId.value == null) {
        stderr.writeln('quotabot: $error');
        exitCode = _exitUsage;
        return;
      }
      final renewal = store.renew(
        leaseId: parsedId.value!,
        now: now,
        leaseSeconds: secondsParsed.value!,
      );
      if (wantsJson) {
        print(_jsonPretty({
          'schema': 'quotabot.renew.v1',
          'as_of': now,
          'renewed': renewal.renewed,
          'reason': renewal.reason,
          'lease_id': parsedId.value,
          'lease': renewal.lease?.toJson(),
          'active_leases': leaseDiscounts(renewal.activeLeases)
              .map((d) => d.toJson())
              .toList(),
        }));
      } else if (renewal.renewed && renewal.lease != null) {
        _helpLine(
          '${style.bold(renewal.lease!.id)}: renewed (${renewal.lease!.expiresAt - now}s TTL)',
        );
      } else {
        stderr.writeln('quotabot: ${renewal.reason}');
      }
      if (!renewal.renewed) exitCode = _exitUnavailable;
      return;
    case 'release':
      final parsedId = parseLeaseId(_stringOption(flags, 'lease-id', null));
      if (parsedId.error != null || parsedId.value == null) {
        stderr.writeln('quotabot: ${parsedId.error}');
        exitCode = _exitUsage;
        return;
      }
      final release = store.release(leaseId: parsedId.value!, now: now);
      if (wantsJson) {
        print(_jsonPretty({
          'schema': 'quotabot.release.v1',
          'as_of': now,
          'released': release.released,
          'reason': release.reason,
          'lease_id': parsedId.value,
          'lease': release.lease?.toJson(),
          'active_leases': leaseDiscounts(release.activeLeases)
              .map((d) => d.toJson())
              .toList(),
        }));
      } else if (release.released) {
        _helpLine('${style.bold(parsedId.value!)}: released');
      } else {
        stderr.writeln('quotabot: ${release.reason}');
      }
      if (!release.released) exitCode = _exitUnavailable;
      return;
  }
}

Future<void> _runStats(
  List<String> rest,
  bool wantsJson,
  QuotaProfile? profile,
  Set<String> excludedProviders,
  _TierFitPolicy tierFitPolicy,
) async {
  final only = rest.isEmpty ? null : rest.first.toLowerCase();
  final now = nowEpoch();
  final results = await _read(profile, excludedProviders);
  final statsQuotas = [
    for (final quota in results)
      if (!quota.isLocal && (only == null || quota.provider == only)) quota,
  ];
  final storageNotices = _usingSimulation
      ? const <AnalyticsStorageNotice>[]
      : [
          for (final notice in analyticsStorageNoticesForQuotas(statsQuotas))
            if (notice.tiers.contains('buckets')) notice,
        ];
  final storageNoticesByIdentity = {
    for (final notice in storageNotices)
      quotaIdentityKey(notice.provider, notice.account): notice,
  };
  final series = buildStatsSeries(results, only, _historyBuckets);
  final tz = DateTime.now().timeZoneOffset;
  final insights = shrinkInsightsReliability({
    for (final row in series)
      row.key: Insights.from(row.buckets, now, tzOffset: tz),
  });
  if (wantsJson) {
    final report = <String, dynamic>{};
    for (final row in series) {
      final ins = insights[row.key]!;
      final pace = _paceFor(row.quota, ins, now);
      final schedule = _scheduleFor(row.quota, ins, now, tz);
      final tierFit = _tierFitFor(row.buckets, tierFitPolicy);
      report[row.key] = {
        if (row.key != row.quota.provider) 'provider': row.quota.provider,
        if (row.key != row.quota.provider) 'account': row.quota.account,
        ...ins.toJson(),
        if (pace != null) 'pace': pace.toJson(),
        if (schedule != null) 'schedule_hint': schedule.toJson(),
        if (tierFit != null) 'tier_fit': tierFit.toJson(),
        ...statsStorageNoticeFields(row.quota, storageNoticesByIdentity),
      };
    }
    print(_jsonPretty(report));
  } else {
    _printStats(
      series,
      now,
      tz,
      insights,
      tierFitPolicy,
      storageNotices,
    );
  }
}

Future<void> _runReport(
  bool wantsJson,
  QuotaProfile? profile,
  Set<String> excludedProviders, {
  bool includeAccounts = false,
}) async {
  final now = nowEpoch();
  final results = await _read(profile, excludedProviders);
  final tz = DateTime.now().timeZoneOffset;
  final insights = <String, Insights>{};
  for (final provider in results.where((provider) => !provider.isLocal)) {
    insights[quotaIdentityKeyFor(provider)] = Insights.from(
      _weeklyHistoryBuckets(
        provider.provider,
        now,
        account: provider.account,
      ),
      now,
      tzOffset: tz,
    );
  }
  final shrunkInsights = shrinkInsightsReliability(insights);
  final report = buildQuotaHealthReport(
    results,
    now,
    _suggestFor(
      results,
      now,
      preferenceOrder: profile?.preferenceOrder ?? const [],
    ),
    insightsByProvider: shrunkInsights,
    tzOffset: tz,
  );
  wantsJson
      ? print(_jsonPretty(report.toJson()))
      : stdout.write(report.toMarkdown(includeAccounts: includeAccounts));
}

/// `check <provider>`: is this one usable right now, and when does it reset.
Future<void> _check(
  String name,
  bool wantsJson,
  QuotaProfile? profile,
  Set<String> excludedProviders, {
  String? account,
}) async {
  if (name.trim().isEmpty ||
      name.length > 128 ||
      stripTerminalControl(name) != name) {
    stderr.writeln('quotabot: check requires a safe provider name');
    exitCode = _exitUsage;
    return;
  }
  if (account != null &&
      (account.trim().isEmpty ||
          account.length > 512 ||
          stripTerminalControl(account) != account)) {
    stderr.writeln(
      'quotabot: --account requires a non-empty bounded account identity',
    );
    exitCode = _exitUsage;
    return;
  }
  final targetAdapter = _providerAdapterForName(name);
  final rawKey = name.trim().toLowerCase();
  final key = targetAdapter?.id ?? normalizeProviderId(name) ?? rawKey;
  final effective = _durableHiddenProfile(profile);
  final allowedAdapterIds = _adapterIdsForScope(effective, excludedProviders);
  final targetAdapterIds = {
    if (targetAdapter != null && allowedAdapterIds.contains(targetAdapter.id))
      targetAdapter.id,
  };
  final read = await _readForVerify(
    profile,
    excludedProviders,
    targetAdapterIds,
  );
  final results = read.results;
  final now = nowEpoch();
  bool matchesTarget(ProviderQuota result) {
    if (targetAdapter != null) return result.provider == targetAdapter.id;
    return result.provider == key || result.displayName.toLowerCase() == rawKey;
  }

  final matches = results.where(matchesTarget).toList();
  final unfilteredMatches =
      read.unfilteredResults.where(matchesTarget).toList();
  final q = bestProviderAccountForCheck(
    matches,
    now,
    account: account,
  );
  if (q == null) {
    final hiddenByFilter = (targetAdapter != null &&
            !allowedAdapterIds.contains(targetAdapter.id)) ||
        (unfilteredMatches.isNotEmpty && matches.isEmpty);
    final durablyHidden = hiddenByFilter &&
        (profile == null || profile.name == defaultProfileName) &&
        !excludedProviders.contains(key) &&
        (effective?.hiddenProviders.contains(key) ?? false);
    final unavailableKnownProvider = targetAdapter != null &&
        !hiddenByFilter &&
        account == null &&
        unfilteredMatches.isEmpty;
    final reason = hiddenByFilter
        ? 'filtered'
        : account != null && matches.isNotEmpty
            ? 'account_not_found'
            : targetAdapter != null
                ? 'provider_not_returned'
                : 'unknown_provider';
    if (wantsJson) {
      print(_jsonPretty({
        'schema': quotabotCheckV1SchemaId,
        'as_of': now,
        'provider': key,
        if (account != null) 'account': account,
        'found': false,
        'reason': reason,
        'snapshot_source': _usingSimulation ? 'simulation' : 'live',
        'runtime_access': read.runtimeAccess.toJson(),
      }));
    } else if (durablyHidden) {
      stderr.writeln('provider "$key" is hidden; run quotabot unhide $key');
    } else if (hiddenByFilter) {
      stderr.writeln(
        'provider "$name" is hidden by the current --exclude or profile '
        'filter; drop the filter to check it',
      );
    } else if (account != null && matches.isNotEmpty) {
      stderr.writeln(
        'no account "$account" for provider "$name" in the current view',
      );
    } else if (unavailableKnownProvider) {
      _helpLine(
        '${style.bold(targetAdapter.displayName)}: ${style.red('unavailable')} '
        '${style.dim(_loginProviders.contains(targetAdapter.id) ? '(no current quota observation)' : '(adapter returned no current row)')}',
      );
      if (_loginProviders.contains(targetAdapter.id)) {
        _helpLine(
            '  To connect this provider, run: quotabot login ${targetAdapter.id}');
      }
    } else if (targetAdapter != null) {
      stderr.writeln('provider "$name" returned no row in the current view');
    } else {
      stderr.writeln('no provider named "$name"');
      final known = {
        for (final entry in kProviderAdapterRegistry) entry.id,
        for (final result in results) result.provider,
      }.toList()
        ..sort();
      stderr.writeln('known: ${known.join(', ')}');
    }
    exitCode = unavailableKnownProvider ? _exitUnavailable : _exitUsage;
    return;
  }
  final check = q.isLocal ? null : providerCheckAvailability(q, now);
  final head = q.isLocal ? null : check!.headroom;
  final available =
      q.isLocal ? isLocalRuntimeAvailableAt(q, now) : check!.available;
  final partialPool = !q.isLocal && check!.partialPool;
  final trusted = !q.isLocal && isTrustedQuotaEvidenceAt(q, now);
  final matchedAccountCount =
      matches.map((match) => match.account).toSet().length;
  final selectionMode = account != null
      ? 'exact'
      : matchedAccountCount > 1
          ? 'best_available'
          : 'only';
  final registration = providerAdapterById(q.provider);
  final verification = buildVerificationReport(
    [q],
    now,
    os: Platform.operatingSystem,
    filtered: true,
    registry: registration == null
        ? const <ProviderAdapterRegistration>[]
        : [registration],
    runtimeAccess: read.runtimeAccess,
  ).providers.single;
  // Stable exit code so a script can branch on usability without parsing output.
  exitCode = available ? 0 : _exitUnavailable;
  final reset = q.isLocal ? null : check!.resetsAt;
  if (wantsJson) {
    print(_jsonPretty({
      'schema': quotabotCheckV1SchemaId,
      'as_of': now,
      'captured_at': q.asOf,
      if (q.asOf > 0) 'staleness_seconds': q.asOf > now ? 0 : now - q.asOf,
      'snapshot_source': _usingSimulation ? 'simulation' : 'live',
      'provider': q.provider,
      'account': q.account,
      'matched_account_count': matchedAccountCount,
      'selection_mode': selectionMode,
      'source_class': q.sourceClass.wireName,
      'ok': q.ok,
      'live_read_succeeded': verification.liveReadSucceeded,
      'available': available,
      if (partialPool) 'partial_pool': true,
      if (q.requestAdmission != RequestAdmission.notReported)
        'request_admission': q.requestAdmission.wireName,
      'headroom_percent': head,
      'resets_at': reset,
      'stale': q.stale,
      'per_machine': q.perMachine,
      if (q.error?.isNotEmpty == true) 'error': q.error,
      if (q.driftReason != null) 'drift_reason': q.driftReason,
      if (q.driftObservedAt != null) 'drift_observed_at': q.driftObservedAt,
      if (q.pipeHealth != null) 'pipe_health': q.pipeHealth,
      if (q.httpStatus != null) 'http_status': q.httpStatus,
      if (q.retryAfterSeconds != null)
        'retry_after_seconds': q.retryAfterSeconds,
      'runtime_access': read.runtimeAccess.toJson(),
    }));
    return;
  }
  final label = partialPool
      ? style.yellow('partial')
      : available
          ? style.green('available')
          : style.red('unavailable');
  final pct = head == null
      ? ''
      : q.driftReason != null
          ? '  ${style.dim(remainingHeadroomPhrase(head, 'last trusted'))}'
          : q.stale
              ? '  ${style.dim(remainingHeadroomPhrase(head, 'last known'))}'
              : !trusted
                  ? '  ${style.dim(remainingHeadroomPhrase(head, 'unverified'))}'
                  : partialPool
                      ? '  ${style.health(head, '${head.round()}% open pool')}'
                      : '  ${style.health(head, remainingHeadroomPhrase(head))}';
  final rs = reset == null
      ? ''
      : !trusted && reset <= now
          ? style.dim(
              q.isManual
                  ? '  ${passedResetAdvice(manual: true)}'
                  : '  reset passed; refresh to confirm',
            )
          : trusted
              ? style.dim('  resets ${countdown(reset, now)}')
              : style.dim('  reset ${countdown(reset, now)}');
  final staleTag = q.driftReason != null
      ? style.dim(' (provider drift)')
      : q.stale
          ? style.dim(' (cached)')
          : q.suspect != null
              ? style.dim(' (review reading)')
              : !q.isLocal && !trusted && q.windows.isNotEmpty
                  ? style.dim(' (unverified)')
                  : '';
  final sharedTag = trusted && q.sharedFromCaptureAt == q.asOf
      ? ', live shared, ${routeCaptureAgeLabel(q.asOf, now)}'
      : '';
  final sourceTag = style.dim(' (${q.sourceClass.label}$sharedTag)');
  final accountTag = account != null || matchedAccountCount > 1
      ? ' (${quotaAccountDisplayLabel(q.account)})'
      : '';
  _helpLine(
    '${style.bold('${q.displayName}$accountTag')}: '
    '$label$pct$rs$staleTag$sourceTag',
  );
  final admissionDetail = requestAdmissionDetail(q.requestAdmission);
  if (admissionDetail != null) _helpLine('  $admissionDetail');
  if (q.driftReason != null) {
    _helpLine(
      style.red(
        '  provider drift: ${q.driftReason}; '
        '${_providerDriftEvidenceSummary(q)}',
      ),
    );
  } else if (!verification.liveReadSucceeded && q.error?.isNotEmpty == true) {
    final evidence = q.stale && q.hasWindows
        ? 'showing last-known quota'
        : 'no current quota is available';
    _helpLine(
      style.dim(
        '  live read failed: ${q.error}; $evidence',
      ),
    );
  }
}

String _providerDriftEvidenceSummary(ProviderQuota quota) => quota.hasWindows
    ? 'showing last trusted quota'
    : 'legacy evidence is quarantined; no trusted snapshot is available';

Future<void> _login(String provider) async {
  switch (parseExactProviderSelector(provider).value) {
    case 'grok':
      try {
        await XaiAuth().deviceLogin(
          prompt: (url, code) {
            stderr.writeln('Open this URL and confirm the code $code:\n  $url');
          },
        );
        stderr.writeln(
            'Grok connected. Run "quotabot doctor" to inspect its status.');
      } catch (e) {
        // Match the other providers: a failed device login (network error,
        // timeout, declined code) reports cleanly and exits with the usage code,
        // rather than escaping main as an unhandled exception (exit 255 + trace).
        stderr.writeln('Grok login failed: $e');
        exitCode = _exitUsage;
      }
      break;
    case 'antigravity':
      try {
        await GoogleAuth().loginLoopback(
          showUrl: (url) {
            stderr.writeln('');
            stderr.writeln(
              'Opening your browser for Google login (Antigravity)...',
            );
            stderr.writeln(
              'If the browser does not open or you see an error, manually visit this URL:',
            );
            stderr.writeln(url);
            stderr.writeln('');
          },
        );
        stderr.writeln(
          'Antigravity connected. Run "quotabot doctor" to inspect its status.',
        );
      } catch (e) {
        stderr.writeln('Antigravity login failed: $e');
        exitCode = 64;
      }
      break;
    case 'claude':
      try {
        await AnthropicAuth().loginManual(
          showUrl: (url) {
            stderr.writeln('');
            stderr.writeln('Opening your browser to sign in with Anthropic...');
            stderr.writeln(
              'If the browser does not open, manually visit this URL:',
            );
            stderr.writeln(url);
            stderr.writeln('');
            stderr.write(
              'After authorizing, paste the full code#state value shown on the callback page: ',
            );
          },
          promptCode: () async => stdin.readLineSync() ?? '',
        );
        stderr.writeln(
          'Claude connected. Run "quotabot doctor" to inspect its status.',
        );
      } catch (e) {
        stderr.writeln('Claude login failed: $e');
        exitCode = 64;
      }
      break;
    case 'codex':
      try {
        await OpenAiAuth().loginLoopback(
          showUrl: (url) {
            stderr.writeln('');
            stderr.writeln('Opening your browser to sign in with ChatGPT...');
            stderr.writeln(
              'If the browser does not open or you see an error, manually visit this URL:',
            );
            stderr.writeln(url);
            stderr.writeln('');
          },
        );
        stderr.writeln(
          'Codex connected. Run "quotabot doctor" to inspect its status.',
        );
      } catch (e) {
        stderr.writeln('Codex login failed: $e');
        exitCode = 64;
      }
      break;
    default:
      stderr.writeln('usage: quotabot login <grok|antigravity|claude|codex>');
      exitCode = _exitUsage;
  }
}

void _logout(String provider) {
  const known = {'grok', 'antigravity', 'claude', 'codex'};
  final id = parseExactProviderSelector(provider).value;
  if (id == null || !known.contains(id)) {
    stderr.writeln('usage: quotabot logout <grok|antigravity|claude|codex>');
    exitCode = _exitUsage;
    return;
  }
  var markerPublished = false;
  try {
    // Publish the provider-wide marker first. Even if grant cleanup then fails,
    // every adapter will ignore both host and quotabot credentials, so logout
    // never reports a state that the next collection immediately reverses. The
    // shared provider lock also makes concurrent successful login deterministic.
    ProviderDisconnectStore.markDisconnected(
      id,
      afterMark: () {
        markerPublished = true;
        // Login persists both a provider-default grant and account-scoped
        // grants. Remove every quotabot-owned slot while leaving host state
        // untouched.
        TokenStore.clear(id);
        TokenStore.clearAccounts(id);
      },
    );
  } catch (_) {
    stderr.writeln(
      markerPublished
          ? '$id is disconnected in quotabot, but its stored quotabot grant could not be fully removed. Host credentials remain ignored until a successful "quotabot login $id".'
          : 'Could not disconnect $id in quotabot. No host credentials were changed.',
    );
    exitCode = _exitUnavailable;
    return;
  }
  stderr.writeln(
    '$id disconnected in quotabot. Host credentials were left unchanged and will remain ignored until "quotabot login $id" succeeds.',
  );
}

/// Pads a state to the column width, then colors it (so the padding stays
/// outside the ANSI codes and alignment is preserved).
const _stateColumnWidth = 14;

String _stateColumn(String value) => value.padRight(_stateColumnWidth);

String _stateStyled(String state) {
  final padded = _stateColumn(state);
  switch (state) {
    case 'live':
    case 'live shared':
      return style.green(padded);
    case 'loaded':
    case 'ready':
    case 'reachable':
    case 'available':
    case 'local':
      return style.cyan(padded);
    case 'cached':
    case 'sign-in needed':
    case 'PARTIAL':
    case 'NEEDS REVIEW':
    case 'UNVERIFIED':
      return style.yellow(padded);
    case 'OUT OF QUOTA':
    case 'PROVIDER DRIFT':
    case 'ERROR':
    case 'unavailable':
      return style.red(padded);
    default: // metadata, no live data
      return style.dim(padded);
  }
}

/// The account label for a doctor row, shown only to disambiguate a provider
/// that appears under more than one real account. Opaque credential digests
/// stay out of the glance; JSON and opened detail still carry them.
String _doctorAccountSuffix(ProviderQuota q, Map<String, int> counts) =>
    (counts[q.provider] ?? 0) > 1 &&
            _providerHasDoctorAccountIdentity(q) &&
            quotaAccountBelongsOnGlance(q.account)
        ? ' (${quotaAccountDisplayLabel(q.account)})'
        : '';

String _providerProvenance(
  ProviderQuota q,
  int now,
  String state, {
  String? shownState,
}) {
  // Drop a bracket token only when the status column already shows that word.
  // Verify remaps some read states before building the bracket, so the column
  // label and the bracket's first token are not always the same string.
  final shown = (shownState ?? state).toLowerCase();
  final parts = _providerProvenanceParts(q, now, state)
      .where((part) => part.toLowerCase() != shown)
      .toList();
  if (parts.isEmpty) return '';
  return style.dim('[${parts.join(', ')}]');
}

List<String> _providerProvenanceParts(
  ProviderQuota q,
  int now,
  String state, {
  bool includeAccount = true,
}) {
  if (state == 'sign-in needed') {
    return ['sign-in needed', 'no quota evidence'];
  }
  final parts = <String>[
    _providerReadStateLabel(state),
    q.sourceClass.label,
  ];
  final admission = requestAdmissionLabel(q.requestAdmission);
  if (admission != null) parts.add(admission);
  final spendClass = providerSpendClass(q);
  if (spendClass != null) parts.add(spendClass);
  if (includeAccount &&
      providerHasDoctorProvenanceIdentity(q) &&
      quotaAccountBelongsOnGlance(q.account)) {
    parts.add(quotaAccountDisplayLabel(q.account));
  }
  final captured = routeCaptureAgeLabel(q.asOf, now);
  if (captured.isNotEmpty) parts.add(captured);
  return parts;
}

String quotaAlertProvenance(
  QuotaAlert alert,
  List<ProviderQuota> snapshot,
  int now,
) {
  final q = _findQuota(snapshot, alert.provider, alert.account);
  final parts = q == null
      ? <String>[routeCaptureAgeLabel(alert.asOf, now)]
      : _providerProvenanceParts(
          q,
          now,
          _providerAlertState(q, now),
          includeAccount: !_alertMessageShowsAccount(alert.account),
        );
  final route = alert.routeTo == null
      ? null
      : _findQuota(snapshot, alert.routeTo!, alert.routeAccount);
  if (route != null) {
    final routeParts = _providerProvenanceParts(
      route,
      now,
      _providerAlertState(route, now),
      includeAccount: !_alertMessageShowsAccount(alert.routeAccount),
    );
    parts.addAll(routeParts.map((part) => 'route $part'));
  }
  return style.dim('[${parts.where((part) => part.isNotEmpty).join(', ')}]');
}

String _quotaAlertFallback(RouteFallback fallback, int now) {
  switch (fallback.kind) {
    case RouteFallbackKind.local:
      return ' - fallback: use ${fallback.provider} locally';
    case RouteFallbackKind.soonestReset:
      final reset = fallback.resetsAt == null
          ? ''
          : ' (resets ${countdown(fallback.resetsAt!, now)})';
      return ' - fallback: wait for ${fallback.provider}$reset';
    case RouteFallbackKind.passthrough:
      return ' - fallback: use the requested provider';
  }
}

String _providerAlertState(ProviderQuota q, int now) {
  if (q.isLocal) {
    if (!isLocalRuntimeReachableAt(q, now) || q.error != null) {
      return 'unavailable';
    }
    return _localProviderReadState(q);
  }
  if (q.driftReason != null) return 'provider drift';
  if (q.stale) return 'cached';
  if (!isTrustedQuotaEvidenceAt(q, now)) return 'unverified';
  return 'live';
}

bool _alertMessageShowsAccount(String? account) =>
    account != null &&
    account.contains('@') &&
    hasSpecificQuotaAccount(account);

ProviderQuota? _findQuota(
  List<ProviderQuota> snapshot,
  String provider, [
  String? account,
]) {
  if (account != null) {
    for (final q in snapshot) {
      if (q.provider == provider && q.account == account) return q;
    }
  }
  for (final q in snapshot) {
    if (q.provider == provider) return q;
  }
  return null;
}

String _providerReadStateLabel(String state) => switch (state) {
      'OUT OF QUOTA' => 'live',
      'PARTIAL' => 'live',
      'PROVIDER DRIFT' => 'provider drift',
      'NEEDS REVIEW' => 'review reading',
      'UNVERIFIED' => 'unverified',
      'ERROR' => 'error',
      _ => state,
    };

bool _providerHasDoctorAccountIdentity(ProviderQuota q) {
  const placeholders = {'cli', 'installed', 'simulated'};
  return !q.isLocal &&
      hasSpecificQuotaAccount(q.account) &&
      !placeholders.contains(q.account.toLowerCase());
}

bool providerHasDoctorProvenanceIdentity(ProviderQuota q) =>
    _providerHasDoctorAccountIdentity(q) &&
    (q.isManual ||
        q.account.contains('@') ||
        isOpaqueCredentialIdentity(q.account));

/// Human readiness, separate from an adapter's declared source class.
String doctorProviderState(ProviderQuota q, int now) {
  if (q.isLocal) {
    if (!q.ok || q.error != null || q.sourceClassViolation != null) {
      return 'ERROR';
    }
    if (q.stale) return 'cached';
    if (q.asOf <= 0 || q.asOf > now + kQuotaEvidenceClockSkewSeconds) {
      return 'UNVERIFIED';
    }
    if (!isLocalRuntimeReachableAt(q, now)) return 'unavailable';
    return _localProviderReadState(q);
  }
  if (q.driftReason != null) return 'PROVIDER DRIFT';
  if (!q.ok &&
      !q.stale &&
      q.windows.isEmpty &&
      q.modelQuotas.isEmpty &&
      q.sourceClassViolation == null &&
      q.pipeHealth != providerPipeHealthThrottled &&
      q.pipeHealth != providerPipeHealthDegraded &&
      quotaFailureNeedsSignIn(q.error)) {
    return 'sign-in needed';
  }
  if (!q.ok || q.sourceClassViolation != null) return 'ERROR';
  if (q.stale) return 'cached';
  if (q.suspect != null) return 'NEEDS REVIEW';
  if (q.windows.isEmpty) {
    return (q.status ?? '').isNotEmpty ? 'metadata' : 'no live data';
  }
  if (!isTrustedQuotaEvidenceAt(q, now)) return 'UNVERIFIED';
  final headroom = providerHeadroom(q, now);
  if (headroom == null) return 'UNVERIFIED';
  if (headroom <= kSpentHeadroomFloor) {
    return openDisagreementPoolHeadroom(q, now) != null
        ? 'PARTIAL'
        : 'OUT OF QUOTA';
  }
  return q.sharedFromCaptureAt == q.asOf ? 'live shared' : 'live';
}

/// Whether [doctorProviderDetail] renders [disagreementModelQuotas] directly on
/// the provider's headline instead of a generic window summary plus a `pools`
/// sub-row.
bool doctorHeadlineShowsNamedPools(ProviderQuota q, int now, String state) =>
    (state == 'PARTIAL' ||
        (state == 'cached' && openDisagreementPoolHeadroom(q, now) != null)) &&
    disagreementModelQuotas(q, now).isNotEmpty;

String doctorProviderDetail(ProviderQuota q, int now, String state) {
  if (doctorHeadlineShowsNamedPools(q, now, state)) {
    final split = orderedDisagreementPoolsForDisplay(
      disagreementModelQuotas(q, now),
    );
    final summary = disagreementPoolSummary(
      split,
      spentReset: (reset) => spentResetPhrase(reset, now),
    );
    return state == 'cached' ? 'last known: $summary' : summary;
  }
  final base = q.isLocal
      ? (isLocalRuntimeReachableAt(q, now) && q.error == null
          ? q.status ?? 'ready'
          : q.error ?? 'unreachable')
      : q.windows.isEmpty
          // A no-window row shows its status if it has one (a setup or
          // availability state), otherwise its error. A real failure sets
          // error, not status, so an ERROR row still shows the failure.
          ? (q.status ?? q.error ?? '')
          : doctorVisibleWindows(q, now)
              .map(
                (w) => doctorWindowDetail(
                  w,
                  now,
                  state,
                  manual: q.isManual,
                ),
              )
              .join(', ');
  final openPool =
      state == 'PARTIAL' ? openDisagreementPoolHeadroom(q, now) : null;
  if (openPool == null) return base;
  return base.isEmpty
      ? '${openPool.round()}% open'
      : '${openPool.round()}% open; $base';
}

/// Add doctor readiness without rewriting the normalized failure evidence.
Map<String, dynamic> doctorProviderJson(
  ProviderQuota q,
  int now, {
  double pipePenalty = 0,
}) {
  final state = doctorProviderState(q, now);
  final failureCategory = classifyProviderFailure(
    q,
    now: now,
    activePipePenalty: pipePenalty,
  );
  return {
    ...q.toJson(),
    'read_state': state,
    'failure_category': failureCategory.wireName,
    if (pipePenalty > 0)
      'pipe_penalty_percent': double.parse(pipePenalty.toStringAsFixed(1)),
    if (doctorRecoveryHint(q, state) case final hint?) 'next_step': hint,
  };
}

String doctorModelSummary(
  String provider,
  List<ModelQuota> quotas,
  int now, {
  ProviderQuota? providerQuota,
}) {
  final known = quotas
      .where((quota) => quota.remainingPercent != null)
      .toList(growable: false);
  final unknown = quotas.length - known.length;
  final expired =
      known.where((quota) => !isCurrentModelQuotaEvidenceAt(quota, now)).length;
  String summary;
  if (known.isEmpty) {
    final tracked = quotas.length == 1
        ? '1 model tracked'
        : '${quotas.length} models tracked';
    summary = '$tracked, balances unavailable';
  } else {
    final mostUsed = known.reduce(
      (a, b) => a.usedPercent! >= b.usedPercent! ? a : b,
    );
    final windowLabel = mostUsed.windowLabel;
    final named = '${mostUsed.model} ${mostUsed.usedPercent!.round()}%'
        '${windowLabel == null ? '' : ' ($windowLabel)'}';
    if (known.length == 1) {
      summary = named;
    } else {
      summary = '${quotas.length} models tracked, most used: $named';
    }
  }
  if (expired > 0) {
    summary +=
        '; $expired expired ${expired == 1 ? 'allowance' : 'allowances'} '
        'shown last observed';
  }
  if (unknown > 0 && known.isNotEmpty) {
    summary +=
        '; $unknown ${unknown == 1 ? 'balance' : 'balances'} unavailable';
  }
  if (provider == claudeProviderId || provider == codexProviderId) {
    final singleFable =
        known.length == 1 && isClaudeFableModelLabel(known.single.model);
    if (!singleFable) {
      summary = 'model-specific: $summary';
    }
    summary = '$summary; separate from shared account limits';
  }
  if (provider == claudeProviderId && providerQuota != null) {
    final fable = quotas
        .where((quota) => isClaudeFableModelLabel(quota.model))
        .firstOrNull;
    final spend = fable == null
        ? null
        : claudeFableSpendEvidenceAt(providerQuota, fable.model, now);
    if (spend != null) {
      summary += '; ${spend.compactLabel}';
    }
  }
  return summary;
}

void _printDoctor(
  List<ProviderQuota> results, {
  List<String> preferenceOrder = const [],
  required AnalyticsIncidentInventory analyticsIncidentInventory,
  Set<String> hiddenTargets = const {},
}) {
  final now = nowEpoch();
  final pipePenalties = _pipePenaltyFor(results, now);
  final storageNoticesByIdentity = _usingSimulation
      ? const <String, AnalyticsStorageNotice>{}
      : {
          for (final notice in analyticsStorageNoticesForQuotas(results))
            quotaIdentityKey(notice.provider, notice.account): notice,
        };
  final unavailableIncidents = [
    for (final incident in analyticsIncidentInventory.incidents)
      if (!incident.exactAccountInSnapshot) incident,
  ];
  _humanLine(
    '${style.bold('quotabot')}  ${style.dim('your quota across providers, 0 usage tokens')}\n',
  );
  // Show an account label only where a provider appears under more than one
  // account, so a single-account fleet is not cluttered with emails.
  final accountCounts = <String, int>{};
  for (final q in results) {
    accountCounts[q.provider] = (accountCounts[q.provider] ?? 0) + 1;
  }
  // Size the name column to the widest row (a long account can exceed the base
  // width) so the state column stays aligned instead of jutting out.
  final nameWidth = results
      .map((q) =>
          '${q.displayName}${_doctorAccountSuffix(q, accountCounts)}'.length)
      .fold(0, (w, len) => len > w ? len : w);
  final indent = ' '.padRight(nameWidth);
  for (final q in orderProvidersForHumanStatus(results)) {
    final state = doctorProviderState(q, now);
    final detail = doctorProviderDetail(q, now, state);
    final namePart =
        '${q.displayName}${_doctorAccountSuffix(q, accountCounts)}';
    final provenance = _providerProvenance(q, now, state);
    final trail = [
      detail,
      if (provenance.isNotEmpty) provenance,
    ].where((part) => part.isNotEmpty).join(' ');
    final detailHang = 2 + nameWidth + 1 + _stateColumn('').length + 1;
    _humanLine(
      '  ${namePart.padRight(nameWidth)} ${_stateStyled(state)} $trail',
      hang: detailHang,
    );
    if (q.provider == 'claude' && q.ok && q.windows.isNotEmpty) {
      _humanLine(
        '  $indent ${_stateColumn('shared reads')} '
        '${ProviderReadGate.claudeUsageReuseWindowLabel()} window; '
        '--fresh requests new metadata, subject to provider backoff.',
        hang: detailHang,
      );
    }
    // A redeemable off-cycle reset is the most actionable thing on a tight or
    // spent provider, so it leads the detail lines in green rather than reading
    // as one more dim note.
    final resetMessage = resetAvailableMessage(q);
    if (resetMessage != null) {
      _humanLine('  $indent ${_stateColumn('')} ${style.green(resetMessage)}');
    }
    final details = q.isLocal
        ? [
            ...localRuntimeGlanceDetails(q),
            ...localRuntimeExpandedDetails(q),
          ]
        : q.details;
    for (final d in details) {
      _humanLine('  $indent ${_stateColumn('')} $d');
    }
    final poolSplit = disagreementModelQuotas(q, now);
    final crowded = crowdedModelUsageGlance(q, now);
    if (poolSplit.isNotEmpty && !doctorHeadlineShowsNamedPools(q, now, state)) {
      _humanLine(
        '  $indent ${_stateColumn('pools')} '
        '${disagreementPoolSummary(orderedDisagreementPoolsForDisplay(poolSplit), spentReset: (reset) => spentResetPhrase(reset, now))}',
      );
    } else if (poolSplit.isEmpty && crowded != null) {
      _humanLine('  $indent ${_stateColumn('pools')} $crowded');
    }
    final modelQuotas = doctorVisibleModelQuotas(q, now: now);
    if (modelQuotas.isNotEmpty) {
      // Compact human summary; the full per-model table is in `quotabot json`
      // and over MCP, so this stays one short line. Codex Spark is omitted
      // here the same way it is omitted from glance cards.
      final summary = doctorModelSummary(
        q.provider,
        modelQuotas,
        now,
        providerQuota: q,
      );
      _humanLine('  $indent ${_stateColumn('models')} $summary');
    }
    final activePipePenalty = pipePenaltyForQuota(q, pipePenalties);
    if (activePipePenalty > 0 && !q.isLocal) {
      _humanLine(
        '  $indent ${_stateColumn('')} '
        '${style.yellow('! active pipe penalty (-${activePipePenalty.round()}% in routing); '
            'check quota or retry-after')}',
      );
    }
    if (q.driftReason != null) {
      final detected = q.driftObservedAt == null
          ? ''
          : ' ${compactAge((now - q.driftObservedAt!).clamp(0, 1 << 31).toInt(), suffix: ' ago')}';
      _humanLine(
        '  $indent ${_stateColumn('')} '
        '${style.red('! provider drift$detected: ${q.driftReason}; '
            '${_providerDriftEvidenceSummary(q)}')}',
      );
      final cause = plainFailureCause(
        q,
        now: now,
        activePipePenalty: activePipePenalty,
      );
      if (cause != null) {
        _humanLine(
          '  $indent ${_stateColumn('')} ${style.dim(cause)}',
          hang: detailHang,
        );
      }
    }
    if (q.suspect != null) {
      _humanLine(
        '  $indent ${_stateColumn('')} '
        '${style.yellow('! suspect: ${q.suspect}')}',
      );
    }
    if (q.pendingConfirmationReason != null) {
      final detected = q.pendingConfirmationObservedAt == null
          ? ''
          : ' ${compactAge((now - q.pendingConfirmationObservedAt!).clamp(0, 1 << 31).toInt(), suffix: ' ago')}';
      _humanLine(
        '  $indent ${_stateColumn('')} '
        '${style.yellow('! pending confirmation$detected: '
            '${q.pendingConfirmationReason}; keeping last trusted snapshot')}',
      );
    }
    final spentNote = spentWindowRefreshNote(q, now);
    final hint = doctorRecoveryHint(q, state);
    // A spent window already names the spend and its reset. A rate limit or
    // outage is one short note. A generic "read deferred" line is not added
    // on top of that.
    if (spentNote != null) {
      _humanLine('  $indent ${_stateColumn('')} -> $spentNote');
    } else if (hint != null && !staleRefreshRepeatsSpentWindow(q, now)) {
      _humanLine('  $indent ${_stateColumn('')} -> $hint');
    }
    final storageWarning =
        analyticsStorageWarningForQuota(q, storageNoticesByIdentity);
    if (storageWarning != null) {
      _humanLine(
        '  $indent ${_stateColumn('')} '
        '${style.yellow('! $storageWarning')}',
      );
      final notice = storageNoticesByIdentity[quotaIdentityKeyFor(q)]!;
      _humanLine(
        '  $indent ${_stateColumn('')} ${style.dim('-> exact account: copy '
            'this provider row\'s account field from quotabot --json')}',
      );
      for (final tier in notice.tiers) {
        _humanLine(
          '  $indent ${_stateColumn('')} ${style.dim('-> inspect scoped reset: '
              'quotabot verify --recover-analytics=${q.provider} '
              '--account=EXACT_ACCOUNT --tier=$tier')}',
        );
      }
    }
  }

  if (unavailableIncidents.isNotEmpty ||
      analyticsIncidentInventory.state == 'partial') {
    _humanLine('\n${style.bold('Local analytics incidents')}');
    if (unavailableIncidents.isNotEmpty) {
      _humanLine(
        '  ${style.yellow(unavailableAnalyticsIncidentSummary(unavailableIncidents))}',
      );
    }
    if (analyticsIncidentInventory.state == 'partial') {
      _humanLine(
        '  ${style.yellow('Inventory incomplete - local marker inspection was '
            'bounded or could not verify every marker. An empty incident list '
            'does not prove that local analytics are clear. Current quota and '
            'routing are unaffected.')}',
      );
    }
    for (final incident in unavailableIncidents) {
      final provider = incident.providerName;
      final age = compactAge(
        (now - incident.recordedAt).clamp(0, 1 << 31).toInt(),
        suffix: ' ago',
      );
      _humanLine(
        '  $provider  ${incident.tiers.join(' + ')}  recorded $age  '
        '(exact account not in snapshot)',
      );
      for (final tier in incident.tiers) {
        _humanLine(
          '    -> after reconnecting: quotabot verify '
          '--recover-analytics=${incident.provider} '
          '--account=EXACT_ACCOUNT --tier=$tier',
        );
      }
    }
  }

  // Session projection is local display evidence. It stays out of the route.
  if (!_usingSimulation) {
    final projectionLines = claudeStatusDoctorLines(now);
    if (projectionLines.isNotEmpty) {
      stdout.writeln('');
      for (final line in projectionLines) {
        _humanLine(line);
      }
    }
  }

  // Close the loop: tell the user where to route work next.
  final suggestion = _suggestFor(
    results,
    now,
    preferenceOrder: preferenceOrder,
  );
  final glance = humanRouteGlance(
    suggestion,
    now,
    hiddenTargets: hiddenTargets,
  );
  stdout.writeln('');
  for (final line in glance.lines) {
    _humanLine(line);
  }
  _humanLine('  (run "quotabot suggest" for the full ranked list)');

  // Surface a precisely named agreement score once enough forecasts have
  // resolved. A thin history prints nothing rather than a percentage it cannot
  // stand behind.
  final calBuckets = _calibrationBucketsFor(results);
  final calHeadline = calibrationAcross(calBuckets, now).headline;
  if (calHeadline != null) {
    _humanLine(
      '  ${style.dim('$calHeadline (run "quotabot calibration" for detail)')}',
    );
  }
  _humanLine(
    '\n${style.cyan('Live view:')} ${style.bold('quotabot top')}  '
    '${style.dim('a refreshing dashboard (q to quit). Also: quotabot models')}',
  );

  // Passive detection for robustness: report installed popular agentic tools
  // even if no active subscription or full quota data. Skip tools already in
  // the table or hidden, so a cancelled Kiro does not keep advertising itself.
  final detected = doctorPassiveDetectedTools(
    detected:
        _usingSimulation ? const <String>[] : detectInstalledAgenticTools(),
    shown: results,
    hidden: hiddenTargets,
  );
  if (detected.isNotEmpty) {
    _humanLine(
        '\nDetected installed agentic dev coding tools (passive check):');
    for (final t in detected.toList()..sort()) {
      _humanLine(
        '  $t (local data may be available opportunistically; see DATA_SOURCES)',
      );
    }
    _humanLine(
      '  (Aider/Cline etc. often use underlying provider quotas already tracked above.)',
    );
  }

  final desktopCli = QuotabotVersion.tryParse(_version);
  if (desktopCli != null) {
    final skew = _portableDesktopSkew(desktopCli);
    if (skew.hasNotices) {
      _humanLine('\n${style.cyan('Desktop:')}');
      for (final line in skew.lines) {
        _humanLine('  $line');
      }
    }
  }

  _humanLine('\n${style.cyan('Diagnostics:')}');
  final cachePath = Platform.isWindows
      ? cacheDir().path.replaceAll('/', '\\')
      : cacheDir().path;
  _humanLine('  Cache directory: $cachePath');
  try {
    final ledger = File('${leaseDir().path}/route_leases.json');
    final sz = ledger.existsSync() ? ledger.lengthSync() : 0;
    _humanLine(
        '  Local ledger:    ${sz > 0 ? '$sz bytes' : 'empty or missing'}');
  } catch (_) {}
}

/// `explain`: a dry-run manifest of provider metadata reads and network hosts.
/// It records what a normal quota read may touch for the current OS/profile
/// without contacting providers or reading secret file contents.
void _runExplain(
  Set<String> flags,
  bool wantsJson,
  QuotaProfile? profile,
  Set<String> excludedProviders,
) {
  final includeReadsFlag = flags.contains('--reads');
  final includeNetworkFlag = flags.contains('--network');
  final includeReads = includeReadsFlag || !includeNetworkFlag;
  final includeNetwork = includeNetworkFlag || !includeReadsFlag;
  final report = buildRuntimeAccessReport(
    generatedAt: nowEpoch(),
    includeReads: includeReads,
    includeNetwork: includeNetwork,
    profile: profile,
    excludedProviders: excludedProviders,
  );
  if (wantsJson) {
    // The manifest is a JSON document. Line wrapping would split string values.
    print(_jsonPretty(report.toJson()));
  } else {
    _printExplain(report);
  }
}

void _printExplain(RuntimeAccessReport report) {
  print(
    '${style.bold('quotabot explain')}  '
    '${style.dim('runtime trust boundary, dry-run manifest, 0 usage tokens')}\n',
  );
  print(
    '  ${style.green('metadata only')}  no prompts, source code, model outputs, '
    'or generation endpoints',
  );
  print(
    '  ${style.dim('mode')} runtime_access_manifest; provider collection was not run',
  );
  if (report.shared.isNotEmpty) {
    print('\n${style.bold('Shared local metadata')}');
    for (final record in report.shared) {
      _printAccessRecord(record);
    }
  }
  for (final provider in report.providers) {
    print(
        '\n${style.bold(provider.displayName)} ${style.dim(provider.provider)}');
    if (provider.reads.isNotEmpty) {
      print('  ${style.dim('reads')}');
      for (final record in provider.reads) {
        _printAccessRecord(record);
      }
    }
    if (provider.network.isNotEmpty) {
      print('  ${style.dim('network')}');
      for (final record in provider.network) {
        _printAccessRecord(record);
      }
    }
    for (final note in provider.notes) {
      print('  ${style.dim('note')} $note');
    }
  }
  print(
    '\n${style.dim('Machine-readable form:')} '
    '${style.bold('quotabot explain --reads --network --json')}',
  );
}

void _printAccessRecord(RuntimeAccessRecord record) {
  final token = record.credentialMaterial ? ' credential' : '';
  final method =
      record.kind == RuntimeAccessKind.network && record.method != null
          ? ' ${record.method}'
          : '';
  print(
    '    -$method ${record.target} '
    '${style.dim('[${record.dataClass}$token]')}',
  );
  print('      ${style.dim(record.purpose)}');
}

/// `verify`: mechanical honesty checks over one read, for the 1.0
/// release-candidate provider verification matrix. Exit code 0 when the
/// selected contract passes, or 65 when an honesty check or the optional strict
/// live-read requirement fails, so a matrix script can branch.
Future<void> _runVerify(
  bool wantsJson,
  QuotaProfile? profile,
  Set<String> excludedProviders, {
  bool requireLive = false,
}) async {
  final effective = _durableHiddenProfile(profile);
  final adapterProviderIds = effective == null && excludedProviders.isEmpty
      ? null
      : _adapterIdsForScope(effective, excludedProviders);
  final read = await _readForVerify(
    profile,
    excludedProviders,
    adapterProviderIds,
  );
  final results = read.results;
  final report = buildVerificationReport(
    results,
    nowEpoch(),
    os: Platform.operatingSystem,
    filtered:
        profile != null || excludedProviders.isNotEmpty || _usingSimulation,
    requireLive: requireLive,
    runtimeAccess: read.runtimeAccess,
  );
  if (wantsJson) {
    print(_jsonPretty(report.toJson()));
  } else {
    _printVerify(report, results, requireLive: requireLive);
  }
  if (!report.passed) exitCode = _exitVerifyFailed;
}

Future<void> _runAnalyticsStorageRecovery(
  Set<String> flags,
  bool wantsJson,
) async {
  final providerOptions =
      flags.where((flag) => flag.startsWith('--recover-analytics=')).toList();
  final accountOptions =
      flags.where((flag) => flag.startsWith('--account=')).toList();
  final tierOptions =
      flags.where((flag) => flag.startsWith('--tier=')).toList();
  if (providerOptions.length > 1 ||
      accountOptions.length > 1 ||
      tierOptions.length > 1) {
    stderr.writeln(
      'quotabot: analytics recovery requires one exact provider, account, and tier',
    );
    exitCode = _exitUsage;
    return;
  }
  final provider = _stringOption(flags, 'recover-analytics', null);
  final account = _stringOption(flags, 'account', null);
  final tier = _stringOption(flags, 'tier', null);
  if (provider == null || provider.trim().isEmpty) {
    stderr.writeln(
      'quotabot: analytics recovery requires --recover-analytics=PROVIDER',
    );
    exitCode = _exitUsage;
    return;
  }
  if (account == null || account.trim().isEmpty) {
    stderr.writeln(
      'quotabot: analytics recovery requires --account=EXACT_ACCOUNT',
    );
    exitCode = _exitUsage;
    return;
  }
  if (tier == null || tier.trim().isEmpty) {
    stderr.writeln(
      'quotabot: analytics recovery requires --tier=history or --tier=buckets',
    );
    exitCode = _exitUsage;
    return;
  }
  if (provider.length > 64 ||
      tier.length > 16 ||
      stripTerminalControl(provider) != provider ||
      account.length > 512 ||
      stripTerminalControl(account) != account ||
      stripTerminalControl(tier) != tier) {
    stderr.writeln('quotabot: analytics recovery target is malformed');
    exitCode = _exitUsage;
    return;
  }
  final conflicts = <String>[
    if (flags.any((flag) => flag.startsWith('--recover-drift=')))
      '--recover-drift',
    if (flags.any((flag) => flag.startsWith('--profile='))) '--profile',
    if (flags.any((flag) => flag.startsWith('--exclude='))) '--exclude',
    if (flags.any((flag) => flag.startsWith('--mock-provider=')))
      '--mock-provider',
    if (flags.any((flag) => flag.startsWith('--state='))) '--state',
    if (flags.contains('--require-live')) '--require-live',
  ];
  if (conflicts.isNotEmpty) {
    stderr.writeln(
      'quotabot: analytics recovery cannot be combined with '
      '${conflicts.join(', ')}',
    );
    exitCode = _exitUsage;
    return;
  }

  await coordinateProviderIdCacheMigration();
  final confirmed = flags.contains('--yes');
  final result = confirmed
      ? recoverAnalyticsStorage(provider, account, tier)
      : inspectAnalyticsStorageRecovery(provider, account, tier);
  if (wantsJson) {
    print(_jsonPretty(result.toJson()));
  } else {
    _printAnalyticsStorageRecovery(result);
  }
  if (result.status == 'unsupported_target' ||
      result.status == 'invalid_target') {
    exitCode = _exitUsage;
  } else if ((!result.ready && !result.recovered) ||
      result.status == 'recovered_receipt_incomplete') {
    exitCode = _exitVerifyFailed;
  }
}

void _printAnalyticsStorageRecovery(AnalyticsStorageRecoveryResult result) {
  final displayName =
      _providerAdapterForName(result.provider)?.displayName ?? result.provider;
  final account = quotaAccountDisplayLabel(result.account);
  final action = result.mode == 'inspect' ? 'inspection' : 'recovery';
  print(
    '${style.bold('quotabot verify analytics $action')}  '
    '${style.dim('local files only, 0 provider calls, 0 usage tokens')}',
  );
  print('  ${style.dim('TARGET')} $displayName ($account), ${result.tier}');
  if (result.recovered) {
    final label = switch (result.status) {
      'recovered' => style.green('RECOVERED'),
      'already_recovered' => style.green('ALREADY RECOVERED'),
      _ => style.red('RECOVERED WITH WARNING'),
    };
    print('  $label ${result.detail}');
  } else if (result.ready) {
    print('  ${style.green('READY')} ${result.detail}');
    print(
      style.dim(
        result.exactMergeAvailable
            ? '  Rerun this exact command with --yes to archive both generations and install the exact ${result.tier == 'history' ? 'raw-history' : 'aggregate-bucket'} merge.'
            : '  Rerun this exact command with --yes to perform the scoped archive-and-reset.',
      ),
    );
  } else {
    print('  ${style.red('NOT READY')} ${result.status}: ${result.detail}');
  }
  if (result.evidenceBundle != null) {
    print('  ${style.dim('Evidence bundle:')} ${result.evidenceBundle}');
  }
  if (result.activeTiers.isNotEmpty) {
    print(
      '  ${style.dim('Quarantined tiers:')} ${result.activeTiers.join(', ')}',
    );
  }
  print(
    style.dim(
      result.exactMergePerformed
          ? '  Exact ${result.tier == 'history' ? 'raw-history' : 'aggregate-bucket'} merge completed. Current quota, credentials, preferences, other identities, and unselected analytics remain unchanged.'
          : result.exactMergeAvailable
              ? '  Exact ${result.tier == 'history' ? 'raw-history' : 'aggregate-bucket'} merge is checkpoint-proven for this evidence. Current quota, credentials, preferences, other identities, and unselected analytics remain unchanged.'
              : '  Exact merge is not provable for this evidence. Current quota, credentials, preferences, other identities, and unselected analytics remain unchanged.',
    ),
  );
}

Future<void> _runDriftRecovery(
  Set<String> flags,
  bool wantsJson,
) async {
  final providerOptions =
      flags.where((flag) => flag.startsWith('--recover-drift=')).toList();
  final accountOptions =
      flags.where((flag) => flag.startsWith('--account=')).toList();
  if (providerOptions.length > 1 || accountOptions.length > 1) {
    stderr.writeln(
      'quotabot: drift recovery requires one exact provider and account',
    );
    exitCode = _exitUsage;
    return;
  }
  final provider = _stringOption(flags, 'recover-drift', null);
  final account = _stringOption(flags, 'account', null);
  if (provider == null || provider.trim().isEmpty) {
    stderr.writeln(
      'quotabot: drift recovery requires --recover-drift=PROVIDER',
    );
    exitCode = _exitUsage;
    return;
  }
  if (account == null || account.trim().isEmpty) {
    stderr.writeln('quotabot: drift recovery requires --account=EXACT_ACCOUNT');
    exitCode = _exitUsage;
    return;
  }
  if (provider.length > 64 ||
      stripTerminalControl(provider) != provider ||
      account.length > 512 ||
      stripTerminalControl(account) != account) {
    stderr.writeln('quotabot: drift recovery target is malformed');
    exitCode = _exitUsage;
    return;
  }
  final conflicts = <String>[
    if (flags.any((flag) => flag.startsWith('--profile='))) '--profile',
    if (flags.any((flag) => flag.startsWith('--exclude='))) '--exclude',
    if (flags.any((flag) => flag.startsWith('--mock-provider=')))
      '--mock-provider',
    if (flags.any((flag) => flag.startsWith('--state='))) '--state',
  ];
  if (conflicts.isNotEmpty) {
    stderr.writeln(
      'quotabot: drift recovery cannot be combined with ${conflicts.join(', ')}',
    );
    exitCode = _exitUsage;
    return;
  }
  if (!flags.contains('--yes')) {
    stderr.writeln(
      'quotabot: drift recovery changes one local quota baseline; confirm the '
      'exact target by rerunning the same command with --yes',
    );
    exitCode = _exitUsage;
    return;
  }

  final report = await _withSpinner(
    'verifying quota',
    () => verifyAndRecoverProviderDriftBaseline(
      provider: provider,
      account: account,
    ),
  );
  if (wantsJson) {
    print(_jsonPretty(report.toJson()));
  } else {
    _printDriftRecovery(report);
  }
  if (!report.recovered) {
    exitCode =
        report.status == 'unsupported_target' ? _exitUsage : _exitVerifyFailed;
  }
}

void _printDriftRecovery(ProviderDriftRecoveryReport report) {
  final account = quotaAccountDisplayLabel(report.account);
  final target = '${report.displayName} ($account)';
  print(
    '${style.bold('quotabot verify drift recovery')}  '
    '${style.dim('fresh provider metadata, 0 usage tokens')}',
  );
  if (report.recovered) {
    print('  ${style.green('RECOVERED')} $target');
    print('  ${report.detail}');
    print(
      style.dim(
        '  History and every other provider/account record were left unchanged.',
      ),
    );
    return;
  }
  print('  ${style.red('NOT RECOVERED')} $target');
  print('  ${style.dim(report.status)}: ${report.detail}');
  final verification = report.verification;
  if (verification != null) {
    for (final check in verification.checks.where(
      (check) => check.status == VerifyStatus.fail,
    )) {
      print('  ${style.dim(check.id)}: ${check.detail}');
    }
  }
}

String _verifyStateLabel(String state) => switch (state) {
      'out_of_quota' => 'OUT OF QUOTA',
      'error' => 'ERROR',
      'no_data' => 'no live data',
      _ => state,
    };

String _providerVerificationStateLabel(ProviderVerification verification) =>
    verification.driftReason == null
        ? _verifyStateLabel(verification.state)
        : 'PROVIDER DRIFT';

void _printVerify(
  VerificationReport report,
  List<ProviderQuota> snapshot, {
  bool requireLive = false,
}) {
  print(
    '${style.bold('quotabot verify')}  ${style.dim('mechanical honesty checks over one snapshot, 0 usage tokens')}\n',
  );
  for (var i = 0; i < report.providers.length; i++) {
    final p = report.providers[i];
    final acct = (p.account != 'default' &&
            p.account != 'unknown' &&
            p.account != 'none' &&
            p.account != 'installed' &&
            p.account != 'cli')
        ? ' (${quotaAccountDisplayLabel(p.account)})'
        : '';
    final verdict = !p.passed
        ? style.red('FAIL')
        : p.liveReadSucceeded
            ? style.green('PASS')
            : requireLive
                ? style.red('NO LIVE READ')
                : style.dim('HONEST');
    final provenance =
        _verificationProvenance(p, snapshot, i, report.generatedAt);
    print(
      '  ${'${p.displayName}$acct'.padRight(28)} '
      '${_stateStyled(_providerVerificationStateLabel(p))} $verdict $provenance',
    );
    for (final c in _visibleVerifyChecks(p)) {
      final tag =
          c.status == VerifyStatus.fail ? style.red(c.id) : style.dim(c.id);
      print(
        '  ${' '.padRight(28)} ${_stateColumn('')} -> $tag: ${c.detail}',
      );
    }
  }
  print('');
  for (final c in report.fleetChecks) {
    final verdict = switch (c.status) {
      VerifyStatus.pass => style.green('PASS'),
      VerifyStatus.fail => style.red('FAIL'),
      VerifyStatus.info => style.dim('info'),
    };
    print('  fleet ${c.id.padRight(22)} $verdict  ${style.dim(c.detail)}');
  }
  final runtimeAccess = report.runtimeAccess;
  if (runtimeAccess != null) {
    final mode =
        runtimeAccess.collectionExecuted ? 'observed' : 'manifest only';
    final providerCount = runtimeAccess.providers.length;
    print(
      '  runtime access ${mode.padRight(16)} '
      '${style.dim('$providerCount provider adapter(s), no prompts/code, 0 usage tokens')}',
    );
  }
  final failed = report.failCount;
  print('');
  if (failed != 0) {
    print(style.red('  $failed check(s) failed; see details above'));
  } else if (requireLive && !report.liveReadScopeValid) {
    print(
      style.red(
        '  strict live verification selected no provider adapters',
      ),
    );
  } else if (requireLive && !report.allLiveReadsSucceeded) {
    print(
      style.red(
        '  ${report.liveReadFailureCount} selected provider adapter(s) did not '
        'succeed live',
      ),
    );
  } else {
    print(
      style.green(
        '  every snapshot is reading correctly or failing with a plain reason',
      ),
    );
  }
  final crossChecks = [
    for (final p in report.providers)
      if (p.crossCheck != null && p.state != 'undetected')
        '  ${p.displayName}: ${p.crossCheck}',
  ];
  if (crossChecks.isNotEmpty) {
    print(
        '\n${style.dim('Confirm the numbers against each provider\'s own view:')}');
    crossChecks.toSet().forEach(print);
  }
  print(
    '\n${style.dim('Record this run for the verification matrix:')} '
    '${style.bold('quotabot verify --json')}',
  );
}

Iterable<VerifyCheck> _visibleVerifyChecks(ProviderVerification p) =>
    p.checks.where((c) =>
        c.status != VerifyStatus.pass ||
        ({'error', 'no_data'}.contains(p.state) && c.id == 'read_or_reason') ||
        (p.state == 'cached' && c.id == 'stale_honesty') ||
        c.id == 'pending_confirmation');

String _verificationProvenance(
  ProviderVerification verification,
  List<ProviderQuota> snapshot,
  int snapshotIndex,
  int now,
) {
  final quota = quotaForVerificationProvenance(
    snapshot,
    verification,
    snapshotIndex,
  );
  if (quota == null) {
    return style.dim('[undetected]');
  }
  return _providerProvenance(
    quota,
    now,
    _verificationProvenanceState(quota, verification.state),
    shownState: _providerVerificationStateLabel(verification),
  );
}

ProviderQuota? quotaForVerificationProvenance(
  List<ProviderQuota> snapshot,
  ProviderVerification verification,
  int snapshotIndex,
) {
  if (snapshotIndex < snapshot.length) {
    final q = snapshot[snapshotIndex];
    if (q.provider == verification.provider &&
        q.account == verification.account) {
      return q;
    }
    return null;
  }
  ProviderQuota? singleMatch;
  for (final q in snapshot) {
    if (q.provider == verification.provider &&
        q.account == verification.account) {
      if (singleMatch != null) return null;
      singleMatch = q;
    }
  }
  return singleMatch;
}

String _verificationProvenanceState(ProviderQuota q, String state) =>
    q.driftReason != null
        ? 'PROVIDER DRIFT'
        : switch (state) {
            'out_of_quota' => 'OUT OF QUOTA',
            'error' => 'ERROR',
            'no_data' => 'metadata',
            'local' => _localProviderReadState(q),
            _ => state,
          };

/// A compact "Ns/Nm/Nh ago" age label.

/// `calibration`: grade quotabot's strand probabilities against recorded
/// outcomes and report reliability without presenting agreement as accuracy.
Future<void> _runCalibration(
  bool wantsJson,
  QuotaProfile? profile,
  Set<String> excludedProviders,
) async {
  final results = await _read(profile, excludedProviders);
  final now = nowEpoch();
  final byProvider = _calibrationBucketsFor(results);
  final overall = calibrationAcross(byProvider, now);
  final tuning = tuneBurnLookback(byProvider, now);
  final horizonGrading = horizonCalibrationAcross(byProvider, now);
  if (wantsJson) {
    print(_jsonPretty({
      'schema': 'quotabot.calibration.v1',
      'generated_at': now,
      'overall': overall.toJson(),
      'tuning': tuning.toJson(),
      'rolling_origin': rollingOriginBurnEvaluation(byProvider, now),
      'rolling_origin_policies': rollingOriginPolicyEvaluation(byProvider, now),
      'horizon_grading': horizonGrading.toJson(),
      'by_provider': {
        for (final e in byProvider.entries)
          e.key: calibrationFromHistory(e.value, now).toJson(),
      },
    }));
  } else {
    _printCalibration(overall, byProvider, now, tuning, horizonGrading);
  }
}

/// Prints the calibration agreement, a reliability diagram (predicted
/// probability versus what actually happened), and a per-provider line.
void _printCalibration(
  CalibrationReport overall,
  Map<String, List<HeadroomBucket>> byProvider,
  int now,
  TunedParameters tuning,
  LongHorizonCalibrationReport horizonGrading,
) {
  print(
    'quotabot calibration  (forecast reliability from recorded history, '
    '0 usage tokens)\n',
  );
  if (overall.samples == 0) {
    print(
        '  not enough resolved history yet; leave quotabot running for a few');
    print('  hours and check back. It grades each prediction once its horizon');
    print('  has fully elapsed, so this fills in over time.');
    return;
  }
  if (overall.headlineReady) {
    print(
      '  ${style.bold(overall.headline!)}  ${overall.spanDays}d of history',
    );
  } else {
    print(
      '  ${style.bold('${overall.samples} resolved forecasts')} over '
      '${overall.spanDays}d of history (${overall.events} exhaustions)',
    );
    final reasons = <String>[];
    if (overall.samples < kMinCalibrationHeadlineSamples) {
      reasons
          .add('at least $kMinCalibrationHeadlineSamples resolved forecasts');
    }
    if (overall.events < kMinCalibrationHeadlineEvents) {
      reasons.add('at least $kMinCalibrationHeadlineEvents exhaustion events');
    }
    if (overall.brierSkill == null || overall.brierSkill! <= 0) {
      reasons.add('positive Brier skill over the base rate');
    }
    print(
      style.dim(
        '  agreement headline withheld until ${reasons.join(', ')}; '
        'scores below are provisional',
      ),
    );
  }
  final skillText = overall.brierSkill == null
      ? 'n/a'
      : overall.brierSkill!.toStringAsFixed(3);
  final baseRateText = overall.baseRate == null
      ? 'n/a'
      : '${(overall.baseRate! * 100).toStringAsFixed(1)}%';
  print(
    style.dim(
      '  Brier ${overall.brier!.toStringAsFixed(3)} (0 = perfect), '
      'skill $skillText (base rate $baseRateText, ${overall.events} events), '
      'ECE ${overall.ece!.toStringAsFixed(3)}, '
      '${overall.horizonHours}h horizon',
    ),
  );
  if (overall.equalMassEce != null ||
      overall.debiasedEce != null ||
      overall.brierBlockSe != null) {
    final extra = <String>[
      if (overall.equalMassEce != null)
        'equal-mass ECE ${overall.equalMassEce!.toStringAsFixed(3)}',
      if (overall.debiasedEce != null)
        'debiased ECE ${overall.debiasedEce!.toStringAsFixed(3)}',
      if (overall.brierBlockSe != null)
        'block SE ${overall.brierBlockSe!.toStringAsFixed(3)} '
            '(${overall.distinctBlocks} blocks)',
    ];
    print(style.dim('  ${extra.join(', ')}'));
  }
  print(
    style.dim(
      '  calibration agreement is 1 - ECE; it is not forecast accuracy\n',
    ),
  );
  print(style.dim('  predicted -> actually spent   (predictions)'));
  for (final b in overall.bins) {
    final pp = (b.meanPredicted * 100).round().toString().padLeft(3);
    final oo = (b.observedFrequency * 100).round().toString().padLeft(3);
    print('    $pp%  ->  $oo%   ${style.dim('(${b.count})')}');
  }
  print('');
  for (final e in byProvider.entries) {
    final r = calibrationFromHistory(e.value, now);
    if (r.samples == 0) continue;
    final evidence = r.headlineReady
        ? '${(r.calibration! * 100).round()}% agreement'
        : 'collecting evidence';
    final detail = r.headlineReady || r.samples < kMinCalibrationHeadlineSamples
        ? '(${r.samples}/$kMinCalibrationHeadlineSamples)'
        : r.events < kMinCalibrationHeadlineEvents
            ? '(${r.samples} forecasts, '
                '${r.events}/$kMinCalibrationHeadlineEvents events)'
            : '(${r.samples} forecasts, '
                'skill ${r.brierSkill?.toStringAsFixed(2) ?? 'n/a'})';
    print('  ${e.key.padRight(12)} $evidence  ${style.dim(detail)}');
  }
  if (tuning.temporalValidation) {
    final improve = ((tuning.brierImprovement ?? 0) * 1000).round() / 1000;
    print('');
    if (tuning.tuned) {
      print(style.dim(
        '  self-tuned: a ${tuning.burnLookbackHours}h burn lookback improved '
        'Brier by $improve vs the ${kDefaultBurnLookbackHours}h default on '
        '${tuning.validationSamples} later held-out forecasts. Advisory; not '
        'yet applied to routing.',
      ));
    } else {
      print(style.dim(
        '  self-tuning: retained the ${kDefaultBurnLookbackHours}h default; '
        'no fitted candidate demonstrated improvement under the temporal '
        'holdout gate (${tuning.validationSamples} later forecasts).',
      ));
    }
  }
  if (horizonGrading.totalSamples > 0) {
    print('');
    print(style.dim(
      '  reset-horizon skill (${horizonGrading.totalSamples} forecasts across '
      'real reset bounds, ${horizonGrading.openTailCensored} open-tail censored):',
    ));
    for (final bucket in horizonGrading.horizonBuckets) {
      if (bucket.samples == 0) continue;
      final skill = bucket.brierSkill == null
          ? 'n/a'
          : bucket.brierSkill!.toStringAsFixed(3);
      final gate = bucket.meetsGate ? 'gated' : 'provisional';
      print(style.dim(
        '    ${bucket.kind.wireName.padRight(9)} n=${bucket.samples} '
        'ep=${bucket.distinctEpisodes} (${bucket.distinctExhaustedEpisodes} '
        'exhausted) skill=$skill [$gate]',
      ));
    }
  }
}

/// A compact context-window label: "1M", "200K".
String _ctxLabel(int tokens) => tokens >= 1000000
    ? '${(tokens / 1000000).round()}M'
    : '${(tokens / 1000).round()}K';

/// Prints the represented model registry with each known budget gate and its
/// capability hints.
void printModelRegistry(
  List<ModelEntry> reg,
  int now, {
  bool filtersActive = false,
}) {
  print('quotabot models  (known candidates, 0 usage tokens)\n');
  if (reg.isEmpty) {
    // Distinguish "nothing to route to" from "your filters excluded everything",
    // so a too-strict flag does not read as a missing runtime.
    print(filtersActive
        ? '  no models match these filters; loosen them or run '
            '"quotabot models" with no filters'
        : '  no models detected; start a local runtime or connect a provider');
    return;
  }
  for (final e in reg) {
    final m = e.model;
    final budget = e.local
        ? style.cyan(_localModelBudgetLabel(e.model).padRight(9))
        : (e.headroomPercent == null
            ? style.dim('?'.padRight(9))
            : e.stale
                ? style.dim('${e.headroomPercent!.round()}% last'.padRight(9))
                : style.health(
                    e.headroomPercent!,
                    '${e.headroomPercent!.round()}% free'.padRight(9),
                  ));
    final caps = [
      if (m.tier != null) m.tier!,
      // An embedding model is listed for inspection but is never routable, so
      // say what it is rather than leaving an empty capability column.
      if (m.embedding == true) 'embedding',
      if (m.tools == true) 'tools',
      if (m.vision == true) 'vision',
      if (m.reasoning != null) 'reason',
    ].join(',');
    final capStr = caps.isEmpty ? '' : style.dim('  $caps');
    final spent = _modelAvailabilitySuffix(e);
    final provenance = _modelEntryProvenance(e, now);
    // Pad the context cell to a fixed width so the capability column lines up
    // across "1M ctx", "400K ctx", and context-less local models. Only pad when
    // something follows, so a row that ends at the context adds no trailing gap.
    final ctxText =
        m.contextTokens == null ? '' : '${_ctxLabel(m.contextTokens!)} ctx';
    final trailing = '$capStr$spent';
    final ctx = trailing.isEmpty
        ? (ctxText.isEmpty ? '' : style.dim('  $ctxText'))
        : style.dim('  ${ctxText.padRight(8)}');
    print(
      '  ${m.id.padRight(22)} ${e.provider.padRight(11)} '
      '$budget $provenance$ctx$trailing',
    );
  }
  print(style.dim('\n  capability catalog updated $kCatalogUpdated'));
}

String _modelEntryProvenance(ModelEntry e, int decisionAsOf) {
  final parts = <String>[
    _modelEntryReadState(e),
    e.sourceClass.label,
  ];
  final spendClass = _modelSpendClass(e);
  if (spendClass != null && spendClass != parts.first) {
    parts.add(spendClass);
  }
  final hardwareFit = e.hardwareFit;
  final fit = hardwareFit?.status;
  if (e.local &&
      !e.model.hasLocalExecutionVeto &&
      fit != null &&
      fit != LocalHardwareFitStatus.loaded) {
    final estimatedBytes = hardwareFit!.estimatedMemoryBytes;
    final fitContext = hardwareFit.contextTokens;
    if (hardwareFit.estimateBasis == 'weights_and_kv_cache' &&
        estimatedBytes != null &&
        fitContext != null &&
        fitContext > 0) {
      parts.add(
        '${fit.wireName} fit '
        '(~${formatCompactBytes(estimatedBytes)} @ ${_ctxLabel(fitContext)})',
      );
    } else {
      parts.add('${fit.wireName} fit');
    }
  }
  if (_modelHasAccountIdentity(e)) {
    parts.add(quotaAccountDisplayLabel(e.account));
  }
  final captured = routeCaptureAgeLabel(e.asOf, decisionAsOf);
  if (captured.isNotEmpty) parts.add(captured);
  return style.dim('[${parts.join(', ')}]');
}

String _modelEntryReadState(ModelEntry entry) {
  if (entry.driftReason != null) return 'provider drift';
  if (entry.stale) return 'cached';
  final admission = requestAdmissionLabel(entry.requestAdmission);
  if (admission != null) return admission;
  if (entry.local &&
      entry.model.upstreamRouting == UpstreamRouting.unresolved) {
    return 'unverified';
  }
  if (entry.available) {
    return entry.local ? entry.localReadiness ?? 'reachable' : 'live';
  }
  final headroom = entry.headroomPercent;
  if (!entry.local && headroom != null && headroom <= kSpentHeadroomFloor) {
    return 'spent';
  }
  return 'unavailable';
}

String _modelAvailabilitySuffix(ModelEntry entry) {
  if (entry.available) return '';
  final admission = requestAdmissionLabel(entry.requestAdmission);
  if (admission != null) return style.dim('  $admission');
  final headroom = entry.headroomPercent;
  if (!entry.local &&
      !entry.stale &&
      entry.driftReason == null &&
      headroom != null &&
      headroom <= kSpentHeadroomFloor) {
    return style.red('  spent');
  }
  return style.dim('  unavailable');
}

String? _modelSpendClass(ModelEntry e) {
  if (e.local) {
    return e.model.hasLocalExecutionVeto
        ? 'location/cost unverified'
        : e.localReadiness;
  }
  if (e.sourceClass == ProviderSourceClass.manual) return null;
  return e.quotaBacked ? 'quota plan' : 'not included quota';
}

String _localModelBudgetLabel(ModelInfo model) =>
    switch (model.upstreamRouting) {
      UpstreamRouting.declared => 'upstream',
      UpstreamRouting.unresolved => 'unverified',
      UpstreamRouting.notReported => model.cloudOffloaded ? 'cloud' : 'local',
    };

String _localProviderReadState(ProviderQuota quota) =>
    switch (quota.localGenerationReadiness) {
      'loaded' => 'loaded',
      'cold' => 'ready',
      _ => 'reachable',
    };

bool _modelHasAccountIdentity(ModelEntry e) =>
    !e.local &&
    quotaAccountBelongsOnGlance(e.account) &&
    e.account.contains('@');

/// Prints a routing recommendation: where to send the next request and why,
/// with the ranked alternatives below it.
void _printSuggest(
  RouteSuggestion s, {
  Set<String> hiddenTargets = const {},
}) {
  _humanLine(
      'quotabot suggest  (which subscription to use next, 0 usage tokens)\n');
  final r = s.recommended;
  final glance = humanRouteGlance(
    s,
    s.asOf,
    accountLabel: r == null ? '' : _routeAccountLabel(r),
    hiddenTargets: hiddenTargets,
  );
  for (final line in glance.lines) {
    _humanLine('  $line');
  }
  stdout.writeln('');

  if (s.ranked.isEmpty) return;
  _humanLine('  candidates (best first):');
  for (final c in s.ranked) {
    final provenance = _routeCandidateProvenance(c, s.asOf);
    if (c.isLocal) {
      // Runtime-classified entries have no tracked subscription window. Do not
      // imply that adapter reachability proves execution location or cost.
      _humanLine(
        '    ${c.provider.padRight(12)} ${style.cyan('runtime fallback')}  '
        '$provenance',
      );
      continue;
    }
    // Internal scores (confidence, strand probability, cost weighting) stay in
    // `suggest --json`; the glance shows only what a person acts on. See
    // routeCandidateGlanceLine and ROADMAP 0.9.
    _humanLine(
        routeCandidateGlanceLine(c, style: style, provenance: provenance));
  }
}

String _routeAccountLabel(RouteCandidate c) => _routeHasAccountIdentity(c)
    ? ' (${quotaAccountDisplayLabel(c.account)})'
    : '';

String _routeCandidateProvenance(RouteCandidate c, int decisionAsOf) {
  final parts = <String>[
    c.driftReason != null
        ? 'provider drift'
        : c.stale
            ? 'cached'
            : c.sharedFromCaptureAt != null
                ? 'live shared'
                : 'live',
    c.sourceClass.label,
  ];
  if (!c.isLocal && c.sourceClass != ProviderSourceClass.manual) {
    parts.add(c.spendClass);
  }
  if (_routeHasAccountIdentity(c)) {
    parts.add(quotaAccountDisplayLabel(c.account));
  }
  final captured = routeCaptureAgeLabel(c.asOf, decisionAsOf);
  if (captured.isNotEmpty) parts.add(captured);
  return style.dim('[${parts.join(', ')}]');
}

bool _routeHasAccountIdentity(RouteCandidate c) =>
    !c.isLocal &&
    quotaAccountBelongsOnGlance(c.account) &&
    c.account.contains('@');

const routeFutureCaptureLabel = capturedInFutureLabel;

String routeCaptureAgeLabel(int capturedAt, int decisionAsOf) {
  return capturedAgeLabel(capturedAt, decisionAsOf);
}

/// Pace for a provider from its live binding window plus the recent burn rate.
Pace? _paceFor(ProviderQuota? q, Insights ins, int now) {
  if (q == null || q.isLocal) return null;
  final binding = bindingWindow(q, now);
  final headroom = providerHeadroom(q, now);
  if (headroom == null) return null;
  return computePace(
    headroom: headroom,
    resetsAt: binding?.resetsAt,
    burnPerHour: ins.burnPerHour,
    now: now,
  );
}

WeekHourScheduleHint? _scheduleFor(
  ProviderQuota? q,
  Insights ins,
  int now,
  Duration tz,
) {
  if (q == null || q.isLocal) return null;
  return weekHourScheduleHint(
    ins.bestTimeWindows,
    now,
    resetsAt: bindingWindow(q, now)?.resetsAt,
    tzOffset: tz,
  );
}

/// Prints historical analytics per provider: distribution, reliability, usage
/// pattern, and a forward-looking pace read for the current window.
void _printStats(
  List<StatsSeries> series,
  int now,
  Duration tz,
  Map<String, Insights> insights,
  _TierFitPolicy tierFitPolicy,
  List<AnalyticsStorageNotice> storageNotices,
) {
  print(
    'quotabot stats  (90-day analytics from local history, 0 usage tokens)\n',
  );
  if (series.isEmpty) {
    print('  no history yet; leave quotabot running to build it');
    return;
  }

  if (storageNotices.isNotEmpty) {
    final message = analyticsStorageSummary(storageNotices);
    print('  ${style.yellow('! $message')}\n');
  }

  final storageNoticesByIdentity = {
    for (final notice in storageNotices)
      quotaIdentityKey(notice.provider, notice.account): notice,
  };

  // Portfolio view: where you actually spend, and what you barely use.
  final port = portfolioInsight({
    for (final row in series) row.label: insights[row.key]!,
  });
  if (port.mostUsed != null) {
    print(
      '  Most used: ${port.mostUsed!.provider} '
      '(peaks ~${port.mostUsed!.peakUsed.round()}% used)',
    );
    final least = port.leastUsed!;
    if (least.provider != port.mostUsed!.provider) {
      print(
        '  Least used: ${least.provider} '
        '(peaks ~${least.peakUsed.round()}% used)',
      );
    }
    for (final u in port.underused) {
      print(
        '  -> you rarely use much of ${u.provider} '
        '(~${u.peakUsed.round()}% peak); a lower tier may be enough',
      );
    }
    print('');
  }

  var anyCalendar = false;
  for (final row in series) {
    final buckets = row.buckets;
    final ins = insights[row.key] ?? Insights.from(buckets, now, tzOffset: tz);
    final label = row.label;
    if (ins.samples == 0) {
      print(
        '  ${label.padRight(12)} '
        '${statsHistoryAvailabilityLabel(row.quota, storageNoticesByIdentity)}',
      );
      continue;
    }
    final mean = ins.mean!.round();
    final rel = (ins.reliability! * 100).round();
    print(
      '  ${label.padRight(12)} avg ${mean.toString().padLeft(3)}% free'
      '   p10/p50/p90 ${_pct(ins.p10)}/${_pct(ins.p50)}/${_pct(ins.p90)}'
      '   usable $rel% of the time',
    );
    // Money read: how high usage usually climbs, how much typically goes unused.
    if (ins.typicalPeakUsed != null) {
      print(
        '  ${' '.padRight(12)} typically peaks ~${ins.typicalPeakUsed!.round()}% used,'
        ' leaves ~${ins.typicalUnused!.round()}% on the table',
      );
    }
    final tierFit = _tierFitFor(buckets, tierFitPolicy);
    if (tierFit != null) {
      print('  ${' '.padRight(12)} ${_tierFitSummary(tierFit)}');
    }
    final extras = <String>[];
    if (_meaningfulTrend(ins)) {
      final dir = ins.trendPerDay! < 0 ? 'tightening' : 'easing';
      extras.add('$dir ${ins.trendPerDay!.abs().toStringAsFixed(1)}%/day');
    }
    if (ins.tightestHour != null) {
      extras.add(
        'tightest ${_hourLabel(ins.tightestHour!)}'
        '${ins.tightestDay != null ? ' ${_dayLabel(ins.tightestDay!)}' : ''}',
      );
    }
    if (ins.bestTimeWindows.isNotEmpty) {
      extras.add('best ${ins.bestTimeWindows.first.summary}');
    }
    final schedule = _scheduleFor(row.quota, ins, now, tz);
    if (schedule != null) {
      extras.add('schedule ${schedule.summary}');
    }
    if (ins.spentDayStreak > 0) {
      extras.add('${ins.spentDayStreak}d spent streak');
    } else if (ins.usableDayStreak > 0) {
      extras.add('${ins.usableDayStreak}d usable streak');
    }
    final calendar = contributionCalendarMarkers(
      ins.contributionCalendar,
      maxDays: 28,
    );
    if (calendar.isNotEmpty) {
      extras.add('calendar $calendar');
      anyCalendar = true;
    }
    extras.add('${ins.samples} samples / ${ins.sampledDays} sampled days');
    print('  ${' '.padRight(12)} ${extras.join('   ')}');
    final pace = _paceFor(row.quota, ins, now);
    if (pace != null && pace.burnPerHour >= 0.2) {
      print('  ${' '.padRight(12)} pace: ${pace.verdict}');
    }
  }
  if (anyCalendar) {
    final legend =
        kContributionCalendarLegend.map((e) => '${e.$1} ${e.$2}').join('  ');
    print(style.dim(
      '\n  calendar (oldest to newest sampled day): $legend',
    ));
  }
}

TierFitAnalysis? _tierFitFor(
  List<HeadroomBucket> buckets,
  _TierFitPolicy policy,
) {
  if (policy.plans.isEmpty) return null;
  return tierFitAnalysis(
    buckets,
    policy.plans,
    maxBreachProbability: policy.maxBreachProbability,
    currentMonthlyPrice: policy.currentMonthlyPrice,
  );
}

String _tierFitSummary(TierFitAnalysis analysis) {
  final risk = _probPct(analysis.maxBreachProbability);
  final rec = analysis.recommended;
  if (analysis.sampleCount == 0) {
    return 'tier fit: no history yet for explicit plan analysis';
  }
  if (rec == null) {
    if (analysis.insufficientWindows) {
      return 'tier fit: insufficient windows (${analysis.windows}) to certify '
          'under $risk breach risk';
    }
    return 'tier fit: no supplied plan stays under $risk breach risk';
  }
  return 'tier fit: ${rec.name} cap ${_num(rec.capPercentOfCurrent)}% '
      'of current, breach ${_probPct(rec.breachProbability)}'
      '${_monthlyDelta(rec.monthlyDelta)}';
}

String _monthlyDelta(double? delta) {
  if (delta == null) return '';
  if (delta.abs() < 0.005) return ', same monthly price';
  final amount = delta.abs().toStringAsFixed(2);
  return delta < 0 ? ', saves ~\$$amount/mo' : ', costs +\$$amount/mo';
}

String _probPct(double probability) =>
    '${(probability * 100).toStringAsFixed(1)}%';

String _num(double value) {
  final rounded = value.roundToDouble();
  return (value - rounded).abs() < 0.001
      ? rounded.toInt().toString()
      : value.toStringAsFixed(1);
}

/// True when a trend is both confident and large enough to be worth showing.
/// A perfectly flat series fits with R-squared 1 but a ~0 slope, which should
/// not read as "easing".
bool _meaningfulTrend(Insights ins) =>
    ins.trendPerDay != null &&
    (ins.trendConfidence ?? 0) >= 0.3 &&
    ins.trendPerDay!.abs() >= 0.15;

String _dayLabel(int day) =>
    const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][day % 7];

String _pct(double? v) => v == null ? '?' : '${v.round()}%';

String _hourLabel(int hour24) {
  final ampm = hour24 >= 12 ? 'pm' : 'am';
  final h = hour24 % 12 == 0 ? 12 : hour24 % 12;
  return '$h$ampm';
}

const _loginProviders = {'grok', 'antigravity', 'claude', 'codex'};

/// A next-step suggestion for a provider row, or null when none applies.
/// Turns the status table into a guided setup: cached providers that support a
/// login are pointed at it; providers with no data are pointed at their app.
String? doctorRecoveryHint(ProviderQuota q, String state) {
  if (state == 'PROVIDER DRIFT') {
    return 'run: quotabot verify  (${_providerDriftEvidenceSummary(q)})';
  }
  if (state == 'NEEDS REVIEW' || state == 'UNVERIFIED') {
    return 'run: quotabot verify  (refresh before routing)';
  }
  if ((state == 'OUT OF QUOTA' ||
          state == 'live' ||
          state == 'live shared' ||
          state == 'cached') &&
      q.source == claudeDesktopPlanUsageSource) {
    return 'saved on this machine only; open Claude to refresh the account reading';
  }
  if (state == 'unavailable' && q.isLocal) {
    return q.error ??
        'start the local runtime and expose an on-device model, then re-run';
  }
  if (state == 'ERROR' &&
      !q.isLocal &&
      !q.ok &&
      q.pipeHealth == providerPipeHealthThrottled &&
      q.retryAfterSeconds != null &&
      q.retryAfterSeconds! > 0) {
    final status = q.httpStatus != null ? ' (HTTP ${q.httpStatus})' : '';
    return 'rate limited$status; retry in ${_formatShortDelay(q.retryAfterSeconds!)}';
  }
  if ((state == 'ERROR' || state == 'sign-in needed') &&
      !q.isLocal &&
      !q.ok &&
      q.pipeHealth != providerPipeHealthThrottled &&
      q.pipeHealth != providerPipeHealthDegraded) {
    final error = q.error ?? '';
    if (_loginProviders.contains(q.provider) &&
        (state == 'sign-in needed' ||
            _looksLikeCredentialFailure(error) &&
                !error.toLowerCase().contains('quotabot login'))) {
      return 'run: quotabot login ${q.provider} '
          '(adds a refreshable path; retry after signing in)';
    }
  }
  if (state == 'cached' && q.error?.isNotEmpty == true) {
    final error = q.error!;
    if (_loginProviders.contains(q.provider) &&
        _looksLikeCredentialFailure(error) &&
        !error.toLowerCase().contains('quotabot login')) {
      return '$error; run: quotabot login ${q.provider} '
          '(adds a refreshable path; retry after signing in)';
    }
    return error;
  }
  if (state == 'cached' && _loginProviders.contains(q.provider)) {
    return 'run: quotabot login ${q.provider}  '
        '(adds a refreshable path; retry after signing in)';
  }
  if (state == 'no live data' && !q.isLocal) {
    // NVIDIA NIM is an env-key provider, not an installed app, so the generic
    // "open the app" guidance does not apply: point at the key instead.
    if (q.provider == 'nvidia') {
      return 'set NVIDIA_API_KEY (or nvapi) to check free-trial access';
    }
    if (q.provider == 'higgsfield') {
      return 'run: higgsfield auth login to check Higgsfield credits';
    }
    if (_loginProviders.contains(q.provider)) {
      return 'open the ${q.displayName} app on this machine, '
          'or run: quotabot login ${q.provider}';
    }
    return 'open the ${q.displayName} app once so it writes local state, then re-run';
  }
  return null;
}

bool _looksLikeCredentialFailure(String message) =>
    quotaFailureNeedsSignIn(message);

String _formatShortDelay(int seconds) {
  if (seconds < 60) return '${seconds}s';
  final minutes = (seconds + 59) ~/ 60;
  if (minutes < 60) return '${minutes}m';
  final hours = minutes ~/ 60;
  final remMinutes = minutes % 60;
  return remMinutes == 0 ? '${hours}h' : '${hours}h${remMinutes}m';
}
