import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:quotabot_collector/updater.dart' hide QuotabotRelease;

const String quotabotAppVersion = '0.11.28';
const String quotabotAppBuild = '0.11.28+83';
const String quotabotReleasesUrl =
    'https://github.com/blisspixel/quotabot/releases';
const String quotabotReleasesApi =
    'https://api.github.com/repos/blisspixel/quotabot/releases?per_page=5&page=1';
const String quotabotLatestReleaseApi =
    'https://api.github.com/repos/blisspixel/quotabot/releases/latest';
const int _maxReleaseResponseBytes = 512 * 1024;
const int _maxReleaseDiscoveryBytes = 2 * 1024 * 1024;
const int _releasePageSize = 5;
const int _maxReleasePages = 4;

class QuotabotRelease {
  final String tag;
  final String version;
  final String url;
  final bool prerelease;

  const QuotabotRelease({
    required this.tag,
    required this.version,
    required this.url,
    required this.prerelease,
  });
}

class QuotabotUpdateStatus {
  final String currentVersion;
  final String currentBuild;
  final QuotabotRelease? stable;
  final QuotabotRelease latest;

  const QuotabotUpdateStatus({
    required this.currentVersion,
    String? currentBuild,
    required this.stable,
    required this.latest,
  }) : currentBuild = currentBuild ?? currentVersion;

  bool get currentIsPrerelease =>
      _parseVersion(currentVersion)?.prerelease.isNotEmpty ?? false;

  /// Stable installs follow stable releases. Preview installs follow the
  /// newest release so an explicit check never nudges a stable user onto a
  /// prerelease channel.
  QuotabotRelease? get recommended => currentIsPrerelease ? latest : stable;

  bool get updateAvailable {
    final target = recommended;
    return target != null &&
        compareQuotabotVersions(target.version, currentVersion) > 0;
  }

  bool get previewAvailable =>
      latest.prerelease &&
      compareQuotabotVersions(latest.version, currentVersion) > 0;
}

class UpdateCheckException implements Exception {
  final String message;

  const UpdateCheckException(this.message);

  @override
  String toString() => message;
}

/// Compares release versions using SemVer precedence. Build metadata is ignored.
int compareQuotabotVersions(String left, String right) {
  final a = _parseVersion(left);
  final b = _parseVersion(right);
  if (a == null || b == null) return left.compareTo(right);
  for (var i = 0; i < 3; i++) {
    final compared = a.core[i].compareTo(b.core[i]);
    if (compared != 0) return compared;
  }
  if (a.prerelease.isEmpty && b.prerelease.isEmpty) return 0;
  if (a.prerelease.isEmpty) return 1;
  if (b.prerelease.isEmpty) return -1;
  final count = a.prerelease.length < b.prerelease.length
      ? a.prerelease.length
      : b.prerelease.length;
  for (var i = 0; i < count; i++) {
    final leftPart = a.prerelease[i];
    final rightPart = b.prerelease[i];
    final leftNumeric = RegExp(r'^[0-9]+$').hasMatch(leftPart);
    final rightNumeric = RegExp(r'^[0-9]+$').hasMatch(rightPart);
    if (leftNumeric && rightNumeric) {
      final compared = BigInt.parse(leftPart)
          .compareTo(BigInt.parse(rightPart));
      if (compared != 0) return compared;
    } else if (leftNumeric) {
      return -1;
    } else if (rightNumeric) {
      return 1;
    } else {
      final compared = leftPart.compareTo(rightPart);
      if (compared != 0) return compared;
    }
  }
  return a.prerelease.length.compareTo(b.prerelease.length);
}

({List<BigInt> core, List<String> prerelease})? _parseVersion(String raw) {
  final match = RegExp(
    r'^v?([0-9]+)\.([0-9]+)\.([0-9]+)'
    r'(?:-([0-9A-Za-z.-]+))?'
    r'(?:\+([0-9A-Za-z.-]+))?$',
  ).firstMatch(raw.trim());
  if (match == null) return null;
  final coreParts = [match.group(1)!, match.group(2)!, match.group(3)!];
  if (coreParts.any((part) => part.length > 1 && part.startsWith('0'))) {
    return null;
  }
  final prereleaseText = match.group(4);
  final prerelease = prereleaseText == null
      ? const <String>[]
      : prereleaseText.split('.');
  if (prerelease.any(
    (part) =>
        part.isEmpty ||
        (RegExp(r'^[0-9]+$').hasMatch(part) &&
            part.length > 1 &&
            part.startsWith('0')),
  )) {
    return null;
  }
  final build = match.group(5);
  if (build != null && build.split('.').any((part) => part.isEmpty)) {
    return null;
  }
  return (
    core: coreParts.map(BigInt.parse).toList(growable: false),
    prerelease: prerelease,
  );
}

/// Parses GitHub's releases response without trusting draft or malformed rows.
QuotabotUpdateStatus parseQuotabotReleases(
  Object? decoded, {
  String currentVersion = quotabotAppVersion,
  String? currentBuild,
}) {
  if (decoded is! List) {
    throw const UpdateCheckException('GitHub returned an invalid release list');
  }
  final releases = <QuotabotRelease>[];
  for (final row in decoded) {
    if (row is! Map) continue;
    final draft = row['draft'];
    final tag = row['tag_name'];
    final url = row['html_url'];
    final prerelease = row['prerelease'];
    if (draft is! bool ||
        draft ||
        tag is! String ||
        url is! String ||
        prerelease is! bool ||
        !tag.startsWith('v')) {
      continue;
    }
    final parsed = _parseVersion(tag);
    if (parsed == null || parsed.prerelease.isNotEmpty != prerelease) continue;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'github.com' ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty ||
        uri.path != '/blisspixel/quotabot/releases/tag/$tag') {
      continue;
    }
    releases.add(
      QuotabotRelease(
        tag: tag,
        version: tag.replaceFirst(RegExp(r'^v'), ''),
        url: uri.toString(),
        prerelease: prerelease,
      ),
    );
  }
  if (releases.isEmpty) {
    throw const UpdateCheckException('No valid quotabot releases were found');
  }
  releases.sort((a, b) => compareQuotabotVersions(b.version, a.version));
  final stable = releases.where((release) => !release.prerelease).firstOrNull;
  return QuotabotUpdateStatus(
    currentVersion: currentVersion,
    currentBuild: currentBuild,
    stable: stable,
    latest: releases.first,
  );
}

Duration _remaining(Stopwatch clock, Duration timeout) {
  final remaining = timeout - clock.elapsed;
  if (remaining <= Duration.zero) throw TimeoutException('release deadline');
  return remaining;
}

Future<List<int>> _readReleaseBytes(
  HttpClientResponse response,
  Duration timeout, {
  int maxBytes = _maxReleaseResponseBytes,
}) {
  final result = Completer<List<int>>();
  final bytes = BytesBuilder(copy: false);
  StreamSubscription<List<int>>? subscription;
  Timer? timer;

  void fail(Object error, [StackTrace? stackTrace]) {
    if (result.isCompleted) return;
    timer?.cancel();
    final active = subscription;
    if (active != null) unawaited(active.cancel());
    result.completeError(error, stackTrace);
  }

  subscription = response.listen(
    (chunk) {
      if (bytes.length + chunk.length > maxBytes) {
        fail(
          const UpdateCheckException('GitHub release response was too large'),
        );
        return;
      }
      bytes.add(chunk);
    },
    onError: fail,
    onDone: () {
      if (result.isCompleted) return;
      timer?.cancel();
      result.complete(bytes.takeBytes());
    },
    cancelOnError: true,
  );
  timer = Timer(
    timeout,
    () => fail(TimeoutException('release response deadline')),
  );
  return result.future;
}

Future<void> _cancelReleaseResponse(HttpClientResponse response) async {
  final subscription = response.listen((_) {});
  await subscription.cancel();
}

Future<({Object? decoded, int bytesRead})> _readReleaseDocument({
  required HttpClient http,
  required Uri uri,
  required String currentVersion,
  required Stopwatch clock,
  required Duration timeout,
  required int remainingByteBudget,
}) async {
  if (remainingByteBudget <= 0) {
    throw const UpdateCheckException(
      'GitHub release discovery exceeded its response limit',
    );
  }
  final request = await http.getUrl(uri).timeout(_remaining(clock, timeout));
  request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
  request.headers.set(HttpHeaders.userAgentHeader, 'quotabot/$currentVersion');
  request.followRedirects = false;
  late HttpClientResponse response;
  try {
    response = await request.close().timeout(_remaining(clock, timeout));
  } on TimeoutException {
    request.abort();
    rethrow;
  }
  if (response.statusCode != HttpStatus.ok) {
    await _cancelReleaseResponse(response).timeout(_remaining(clock, timeout));
    throw UpdateCheckException(
      'GitHub release check returned HTTP ${response.statusCode}',
    );
  }
  final responseLimit = remainingByteBudget < _maxReleaseResponseBytes
      ? remainingByteBudget
      : _maxReleaseResponseBytes;
  final declaredLength = response.contentLength;
  if (declaredLength > responseLimit) {
    await _cancelReleaseResponse(response).timeout(_remaining(clock, timeout));
    throw const UpdateCheckException('GitHub release response was too large');
  }
  final bytes = await _readReleaseBytes(
    response,
    _remaining(clock, timeout),
    maxBytes: responseLimit,
  );
  try {
    return (
      decoded: jsonDecode(utf8.decode(bytes, allowMalformed: false)),
      bytesRead: bytes.length,
    );
  } catch (_) {
    throw const UpdateCheckException(
      'GitHub returned an invalid release response',
    );
  }
}

Uri _latestReleaseUri(Uri releasesUri) {
  final path = releasesUri.path.endsWith('/')
      ? releasesUri.path.substring(0, releasesUri.path.length - 1)
      : releasesUri.path;
  return releasesUri.replace(
    path: '$path/latest',
    queryParameters: const <String, String>{},
  );
}

/// Checks GitHub only after a user explicitly invokes the update action.
Future<QuotabotUpdateStatus> checkQuotabotUpdates({
  String currentVersion = quotabotAppVersion,
  String? currentBuild,
  HttpClient? client,
  Uri? releasesApi,
  Uri? latestReleaseApi,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final ownsClient = client == null;
  final http = client ?? HttpClient();
  final clock = Stopwatch()..start();
  try {
    final baseUri = releasesApi ?? Uri.parse(quotabotReleasesApi);
    final rows = <Object?>[];
    var totalBytes = 0;
    final stableDocument = await _readReleaseDocument(
      http: http,
      uri:
          latestReleaseApi ??
          (releasesApi == null
              ? Uri.parse(quotabotLatestReleaseApi)
              : _latestReleaseUri(baseUri)),
      currentVersion: currentVersion,
      clock: clock,
      timeout: timeout,
      remainingByteBudget: _maxReleaseDiscoveryBytes,
    );
    if (stableDocument.decoded is! Map) {
      throw const UpdateCheckException(
        'GitHub returned an invalid latest release',
      );
    }
    final parsedStable = parseQuotabotReleases([stableDocument.decoded]);
    if (parsedStable.stable == null || parsedStable.latest.prerelease) {
      throw const UpdateCheckException(
        'GitHub returned an invalid latest release',
      );
    }
    rows.add(stableDocument.decoded);
    totalBytes += stableDocument.bytesRead;
    for (var page = 1; page <= _maxReleasePages; page++) {
      final pageUri = baseUri.replace(
        queryParameters: {
          ...baseUri.queryParameters,
          'per_page': '$_releasePageSize',
          'page': '$page',
        },
      );
      final pageDocument = await _readReleaseDocument(
        http: http,
        uri: pageUri,
        currentVersion: currentVersion,
        clock: clock,
        timeout: timeout,
        remainingByteBudget: _maxReleaseDiscoveryBytes - totalBytes,
      );
      totalBytes += pageDocument.bytesRead;
      final decoded = pageDocument.decoded;
      if (decoded is! List) {
        throw const UpdateCheckException(
          'GitHub returned an invalid release list',
        );
      }
      rows.addAll(
        decoded.where((row) => row is Map && row['prerelease'] == true),
      );
      if (decoded.length < _releasePageSize) break;
    }
    return parseQuotabotReleases(
      rows,
      currentVersion: currentVersion,
      currentBuild:
          currentBuild ??
          (currentVersion == quotabotAppVersion
              ? quotabotAppBuild
              : currentVersion),
    );
  } on UpdateCheckException {
    rethrow;
  } on TimeoutException {
    throw const UpdateCheckException('GitHub release check timed out');
  } on IOException {
    throw const UpdateCheckException('Could not read GitHub releases');
  } finally {
    if (ownsClient) http.close(force: true);
  }
}

class QuotabotCliInstallResult {
  final bool ok;
  final String message;
  final String? cliVersion;

  /// True only when the updater replaced the installed files.
  final bool installed;

  const QuotabotCliInstallResult({
    required this.ok,
    required this.message,
    this.cliVersion,
    this.installed = false,
  });
}

/// Names the checksum-verified archives `quotabot update` installs here.
String quotabotOsInstallLine({String? operatingSystem, String? architecture}) {
  final os = operatingSystem ?? Platform.operatingSystem;
  final arch = architecture ?? currentPortableDesktopArchitecture();
  final cli = packagedCliAssetName(operatingSystem: os, architecture: arch);
  final desktop = portableDesktopAssetName(
    operatingSystem: os,
    architecture: arch,
  );
  final machine = switch (os) {
    'windows' => 'Windows',
    'macos' => 'macOS',
    'linux' => 'Linux',
    _ => os,
  };
  if (cli.isEmpty) {
    return 'This $machine machine has no packaged quotabot release.';
  }
  final host = arch.isEmpty ? machine : '$machine $arch';
  if (desktop.isEmpty) {
    return 'This $host machine installs $cli.';
  }
  return 'This $host machine installs $cli. A managed tray app also '
      'installs $desktop.';
}

typedef CliProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// The checksum-verified CLI updater, when this machine has one installed.
String? defaultQuotabotCliPath({
  Map<String, String>? environment,
  bool Function(String path)? exists,
}) {
  final env = environment ?? Platform.environment;
  final existsSync = exists ?? (path) => File(path).existsSync();
  final sep = Platform.pathSeparator;
  if (Platform.isWindows) {
    final local = env['LOCALAPPDATA']?.trim();
    if (local != null && local.isNotEmpty) {
      final path = '$local${sep}quotabot${sep}bin${sep}quotabot.exe';
      if (existsSync(path)) return path;
    }
    return null;
  }
  final home = env['HOME']?.trim();
  if (home == null || home.isEmpty) return null;
  final share =
      '$home$sep.local${sep}share${sep}quotabot${sep}bin${sep}quotabot';
  if (existsSync(share)) return share;
  final localBin = '$home$sep.local${sep}bin${sep}quotabot';
  if (existsSync(localBin)) return localBin;
  return null;
}

/// Runs `quotabot update --json`. The packaged installer updates the CLI and,
/// when a managed desktop app is already installed, that app. Missing CLI
/// paths fail closed with a hand-install message.
Future<QuotabotCliInstallResult> installQuotabotCliUpdate({
  String? executable,
  CliProcessRunner? runner,
  Duration timeout = const Duration(minutes: 10),
}) async {
  final cli = executable ?? defaultQuotabotCliPath();
  if (cli == null || cli.trim().isEmpty) {
    return const QuotabotCliInstallResult(
      ok: false,
      message:
          'The quotabot CLI updater was not found. Install quotabot once '
          'with the packaged installer for this operating system.',
    );
  }
  final run =
      runner ?? (exe, args) => _runTimedProcess(exe, args, timeout: timeout);
  try {
    final result = await run(cli, const ['update', '--json']);
    final parsed = _cliUpdateMessage(result.stdout);
    if (result.exitCode == 0) {
      return QuotabotCliInstallResult(
        ok: true,
        message: parsed ?? 'CLI update finished.',
        cliVersion: _cliUpdateVersion(result.stdout),
        installed: _cliUpdateInstalled(result.stdout),
      );
    }
    return QuotabotCliInstallResult(
      ok: false,
      message: parsed ?? 'CLI update failed (exit ${result.exitCode}).',
    );
  } on TimeoutException {
    return const QuotabotCliInstallResult(
      ok: false,
      message: 'CLI update timed out.',
    );
  } on ProcessException {
    return const QuotabotCliInstallResult(
      ok: false,
      message: 'The CLI updater could not be started.',
    );
  }
}

/// Reads the installed CLI identity without checking releases or changing files.
Future<String?> readInstalledQuotabotCliVersion({
  String? executable,
  CliProcessRunner? runner,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final cli = executable ?? defaultQuotabotCliPath();
  if (cli == null || cli.trim().isEmpty) return null;
  final run =
      runner ?? (exe, args) => _runTimedProcess(exe, args, timeout: timeout);
  try {
    final result = await run(cli, const ['--version']);
    if (result.exitCode != 0 || result.stdout is! String) return null;
    final raw = (result.stdout as String).trim();
    if (!raw.startsWith('quotabot ')) return null;
    final version = raw.substring('quotabot '.length);
    return _parseVersion(version) == null ? null : version;
  } on TimeoutException {
    return null;
  } on ProcessException {
    return null;
  }
}

bool _cliUpdateInstalled(Object? output) {
  if (output is! String) return false;
  try {
    final decoded = jsonDecode(output);
    return decoded is Map &&
        decoded['schema'] == 'quotabot.update.v1' &&
        decoded['installed'] == true;
  } on FormatException {
    return false;
  }
}

String? _cliUpdateVersion(Object? output) {
  if (output is! String) return null;
  try {
    final decoded = jsonDecode(output);
    if (decoded is! Map || decoded['schema'] != 'quotabot.update.v1') {
      return null;
    }
    final version =
        decoded[decoded['installed'] == true
            ? 'target_version'
            : 'current_version'];
    return version is String && _parseVersion(version) != null ? version : null;
  } on FormatException {
    return null;
  }
}

Future<ProcessResult> _runTimedProcess(
  String executable,
  List<String> arguments, {
  required Duration timeout,
}) async {
  const maxOutputBytes = 256 * 1024;
  final process = await Process.start(executable, arguments);
  final stdoutBytes = BytesBuilder(copy: false);
  final stderrBytes = BytesBuilder(copy: false);
  final stdoutSub = process.stdout.listen((chunk) {
    final remaining = maxOutputBytes - stdoutBytes.length;
    if (remaining <= 0) return;
    stdoutBytes.add(
      chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
    );
  });
  final stderrSub = process.stderr.listen((chunk) {
    final remaining = maxOutputBytes - stderrBytes.length;
    if (remaining <= 0) return;
    stderrBytes.add(
      chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
    );
  });
  // Register completion before any await: a short --version process can close
  // both pipes before exitCode completes. One deadline owns exit and draining.
  final stdoutDone = stdoutSub.asFuture<void>();
  final stderrDone = stderrSub.asFuture<void>();
  try {
    var code = -1;
    await Future.wait<void>([
      process.exitCode.then<void>((value) {
        code = value;
      }),
      stdoutDone,
      stderrDone,
    ]).timeout(timeout);
    return ProcessResult(
      process.pid,
      code,
      utf8.decode(stdoutBytes.takeBytes(), allowMalformed: true),
      utf8.decode(stderrBytes.takeBytes(), allowMalformed: true),
    );
  } on TimeoutException {
    process.kill();
    await stdoutSub.cancel();
    await stderrSub.cancel();
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      // Best-effort stop after the wait.
    }
    rethrow;
  }
}

String? _cliUpdateMessage(Object? stdout) {
  final raw = stdout is String ? stdout.trim() : stdout?.toString().trim();
  if (raw == null || raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final error = decoded['error'];
    if (error is String && error.trim().isNotEmpty) return error.trim();
    final version = decoded['target_version'];
    if (decoded['installed'] == true && version is String) {
      return 'Installed CLI $version.';
    }
    if (decoded['update_available'] == false) {
      final current = decoded['current_version'];
      return current is String
          ? 'The CLI is already current ($current).'
          : 'The CLI is already current.';
    }
  } on FormatException {
    return null;
  }
  return null;
}
