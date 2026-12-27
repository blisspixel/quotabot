import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models.dart';
import '../parsing.dart';
import '../provider_ids.dart';
import '../util.dart';

class HiggsfieldCommandResult {
  final int exitCode;
  final String stdout;
  final String stderr;
  final bool timedOut;
  final bool overflowed;

  const HiggsfieldCommandResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.timedOut = false,
    this.overflowed = false,
  });
}

typedef HiggsfieldExecutableResolver = String? Function();
typedef HiggsfieldCommandRunner = Future<HiggsfieldCommandResult> Function(
  String executable,
  List<String> arguments,
  Duration timeout,
);

/// Resolves the installed `@higgsfield/cli` binary without using a shell and
/// without matching unrelated `hf` binaries on `PATH`.
String? resolveHiggsfieldExecutable({
  String? pathEnv,
  String? currentDirectory,
  bool? isWindows,
}) {
  final windows = isWindows ?? Platform.isWindows;
  if (!windows) {
    return resolvePathExecutable(
      'higgsfield',
      pathEnv: pathEnv,
      currentDirectory: currentDirectory,
      isWindows: false,
    );
  }
  final directExe = resolvePathExecutable(
    'higgsfield.exe',
    pathEnv: pathEnv,
    currentDirectory: currentDirectory,
    isWindows: true,
  );
  if (directExe != null) return directExe;

  final cmdWrapper = resolvePathExecutable(
    'higgsfield.cmd',
    pathEnv: pathEnv,
    currentDirectory: currentDirectory,
    isWindows: true,
  );
  if (cmdWrapper == null) return null;
  final wrapperDir = File(cmdWrapper).parent.path;
  final vendored =
      '$wrapperDir\\node_modules\\@higgsfield\\cli\\vendor\\hf.exe';
  if (FileSystemEntity.typeSync(vendored, followLinks: false) ==
      FileSystemEntityType.file) {
    return vendored;
  }
  return null;
}

/// Runs an external command directly (`runInShell: false`) with bounded
/// stdout/stderr capture and a hard timeout.
Future<HiggsfieldCommandResult> runBoundedHiggsfieldCommand(
  String executable,
  List<String> arguments,
  Duration timeout, {
  int maxBytes = 64 * 1024,
}) async {
  Process? process;
  try {
    process = await Process.start(executable, arguments, runInShell: false);
    final stdoutBytes = <int>[];
    final stderrBytes = <int>[];
    var overflow = false;

    void collect(List<int> target, List<int> chunk) {
      if (overflow) return;
      if (target.length + chunk.length > maxBytes) {
        overflow = true;
        process?.kill();
        return;
      }
      target.addAll(chunk);
    }

    final stdoutDone = process.stdout
        .listen((chunk) => collect(stdoutBytes, chunk))
        .asFuture<void>();
    final stderrDone = process.stderr
        .listen((chunk) => collect(stderrBytes, chunk))
        .asFuture<void>();
    final results = await Future.wait<Object?>([
      process.exitCode,
      stdoutDone,
      stderrDone,
    ]).timeout(timeout);
    return HiggsfieldCommandResult(
      exitCode: results[0] as int,
      stdout: utf8.decode(stdoutBytes, allowMalformed: true),
      stderr: utf8.decode(stderrBytes, allowMalformed: true),
      overflowed: overflow,
    );
  } on TimeoutException {
    try {
      process?.kill();
    } catch (_) {}
    return const HiggsfieldCommandResult(
      exitCode: -1,
      stdout: '',
      stderr: '',
      timedOut: true,
    );
  } catch (_) {
    try {
      process?.kill();
    } catch (_) {}
    return const HiggsfieldCommandResult(
      exitCode: -1,
      stdout: '',
      stderr: '',
    );
  }
}

/// Reads Higgsfield subscription plan and remaining media credit balance via
/// the local `@higgsfield/cli` without calling any generation endpoint.
///
/// Media credits are distinct from text/coding quota budgets, so this adapter
/// emits `ProviderSourceClass.statusOnly` (`windows: const []`) and never joins
/// coding route recommendations.
class HiggsfieldAdapter {
  static const id = higgsfieldProviderId;
  static const name = higgsfieldProviderName;

  final HiggsfieldExecutableResolver _resolveExecutable;
  final HiggsfieldCommandRunner _runCommand;
  final Duration _statusTimeout;
  final Duration _transactionsTimeout;

  HiggsfieldAdapter({
    HiggsfieldExecutableResolver? executableResolver,
    HiggsfieldCommandRunner? commandRunner,
    Duration statusTimeout = const Duration(seconds: 6),
    Duration transactionsTimeout = const Duration(seconds: 4),
  })  : _resolveExecutable = executableResolver ?? resolveHiggsfieldExecutable,
        _runCommand = commandRunner ?? runBoundedHiggsfieldCommand,
        _statusTimeout = statusTimeout,
        _transactionsTimeout = transactionsTimeout;

  Future<ProviderQuota> collect() async {
    final asOf = nowEpoch();
    final exe = _resolveExecutable();
    if (exe == null) {
      return ProviderQuota(
        provider: id,
        displayName: name,
        account: 'none',
        asOf: asOf,
        ok: false,
        status: 'undetected',
        error: 'Higgsfield CLI not installed',
        windows: const [],
        sourceClass: ProviderSourceClass.statusOnly,
      );
    }

    final statusResult = await _runCommand(
      exe,
      const ['account', 'status', '--json'],
      _statusTimeout,
    );
    if (statusResult.timedOut) {
      return ProviderQuota.error(
        id,
        name,
        'Higgsfield status check timed out',
        asOf,
        pipeHealth: providerPipeHealthThrottled,
      );
    }
    if (statusResult.overflowed) {
      return ProviderQuota.error(
        id,
        name,
        'unable to read Higgsfield account status',
        asOf,
      );
    }
    if (statusResult.exitCode != 0) {
      final combined =
          '${statusResult.stdout}\n${statusResult.stderr}'.toLowerCase();
      final authFailure = combined.contains('not logged in') ||
          combined.contains('auth login') ||
          combined.contains('unauthenticated') ||
          combined.contains('unauthorized') ||
          combined.contains('login required');
      return ProviderQuota.error(
        id,
        name,
        authFailure
            ? 'Higgsfield CLI not signed in - run: higgsfield auth login'
            : 'unable to read Higgsfield account status',
        asOf,
      );
    }

    HiggsfieldAccountStatus? status;
    try {
      status = parseHiggsfieldAccountStatus(jsonDecode(statusResult.stdout));
    } catch (_) {
      status = null;
    }
    if (status == null) {
      return ProviderQuota.error(
        id,
        name,
        'unable to read Higgsfield account status',
        asOf,
      );
    }

    HiggsfieldSubscriptionGrant? latestGrant;
    try {
      final txResult = await _runCommand(
        exe,
        const ['account', 'transactions', '--size', '20', '--json'],
        _transactionsTimeout,
      );
      if (!txResult.timedOut &&
          !txResult.overflowed &&
          txResult.exitCode == 0) {
        latestGrant = parseHiggsfieldLatestSubscriptionGrant(
          jsonDecode(txResult.stdout),
        );
      }
    } catch (_) {
      // Transactions enrichment is optional and never drops a valid balance read.
    }

    return ProviderQuota(
      provider: id,
      displayName: name,
      account: status.email ?? 'default',
      plan: status.plan,
      asOf: asOf,
      ok: true,
      status: higgsfieldStatusLine(status),
      details: higgsfieldDetails(status, latestGrant: latestGrant),
      windows: const [],
      sourceClass: ProviderSourceClass.statusOnly,
      creditBalance: CreditBalance(
        amount: status.credits,
        unit: 'credits',
        scope: PoolScope.accountWide,
        meterType: PoolMeterType.mediaCredits,
        paidContinuation: PaidContinuationMode.unknown,
        source: 'higgsfield_cli',
        asOf: asOf,
        spendClass: 'status_only',
      ),
    );
  }
}
