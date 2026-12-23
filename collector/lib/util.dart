import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'provider_ids.dart';

Directory? _quotabotDirOverrideForTesting;

/// User home directory across platforms.
String home() =>
    Platform.environment['USERPROFILE'] ??
    Platform.environment['HOME'] ??
    Directory.current.path;

/// Current unix epoch seconds.
int nowEpoch() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Parses an HTTP Retry-After header into a non-negative delay in seconds.
/// Accepts both RFC 9110 forms: delay seconds and HTTP-date.
int? retryAfterSeconds(String? value, {int? now}) {
  final raw = value?.trim();
  if (raw == null || raw.isEmpty) return null;
  final seconds = int.tryParse(raw);
  if (seconds != null) return seconds < 0 ? null : seconds;
  try {
    final retryAt = HttpDate.parse(raw).toUtc();
    final base = DateTime.fromMillisecondsSinceEpoch(
      (now ?? nowEpoch()) * 1000,
      isUtc: true,
    );
    final delta = retryAt.difference(base).inSeconds;
    return delta < 0 ? 0 : delta;
  } catch (_) {
    return null;
  }
}

/// Overrides quotabot's config root for tests that exercise persistent stores.
///
/// Production code must leave this unset. It exists so parallel package tests do
/// not read, write, or delete the developer's real local grants.
void setQuotabotDirOverrideForTesting(Directory? directory) {
  var assertsEnabled = false;
  assert(() {
    assertsEnabled = true;
    return true;
  }());
  if (!assertsEnabled) {
    throw UnsupportedError('test config override is unavailable in release');
  }
  _quotabotDirOverrideForTesting = directory;
}

/// True while a test has isolated the quotabot config root.
///
/// Release builds leave this false so production file lookup never follows the
/// test root. Adapter reads of host application files must use it to avoid the
/// developer's real profile during package tests.
bool quotabotTestRootIsOverridden() {
  var assertsEnabled = false;
  assert(() {
    assertsEnabled = true;
    return true;
  }());
  return assertsEnabled && _quotabotDirOverrideForTesting != null;
}

/// Per-user config/data base directory for quotabot.
///
/// [create] is false for a read that must not create an empty directory when
/// the file is absent.
Directory quotabotDir(String sub, {bool create = true}) {
  final base = _quotabotDirOverrideForTesting?.path ??
      Platform.environment['LOCALAPPDATA'] ??
      Platform.environment['XDG_CONFIG_HOME'] ??
      '${home()}/.config';
  final dir = Directory('$base/quotabot/$sub');
  if (create && !dir.existsSync()) dir.createSync(recursive: true);
  return dir;
}

typedef PermissionCommandRunner = ProcessResult Function(
  String executable,
  List<String> arguments,
);

typedef AsyncPermissionCommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
  Duration timeout,
);

ProcessResult _runPermissionCommand(
  String executable,
  List<String> arguments,
) =>
    Process.runSync(executable, arguments);

Future<ProcessResult> _runPermissionCommandAsync(
  String executable,
  List<String> arguments,
  Duration timeout,
) async {
  Process? process;
  final elapsed = Stopwatch()..start();
  try {
    process = await Process.start(executable, arguments).timeout(timeout);
    final stdout = process.stdout.transform(systemEncoding.decoder).join();
    final stderr = process.stderr.transform(systemEncoding.decoder).join();
    final remaining = timeout - elapsed.elapsed;
    if (remaining.inMicroseconds <= 0) throw TimeoutException('permission');
    final results = await Future.wait<Object>([
      process.exitCode,
      stdout,
      stderr,
    ]).timeout(remaining);
    return ProcessResult(
      process.pid,
      results[0] as int,
      results[1] as String,
      results[2] as String,
    );
  } on TimeoutException {
    process?.kill();
    throw const _PermissionHardeningFailed();
  }
}

Duration _remainingPermissionTime(Stopwatch elapsed, Duration timeout) {
  final remaining = timeout - elapsed.elapsed;
  if (remaining.inMicroseconds <= 0) {
    throw const _PermissionHardeningFailed();
  }
  return remaining;
}

/// Enforces owner-only permissions on [file] or throws without exposing command
/// output. Credential stores use this checked boundary before writing secrets.
void enforceOwnerOnlyFile(
  File file, {
  PermissionCommandRunner? run,
  WindowsIdentityLookup? identityLookup,
}) {
  final execute = run ?? _runPermissionCommand;
  try {
    if (Platform.isWindows) {
      final user = windowsAclPrincipal(lookup: identityLookup);
      if (user == null) throw const _PermissionHardeningFailed();
      _enforceWindowsOwnerOnly(
        execute,
        file.path,
        user,
        isDirectory: false,
      );
    } else {
      final chmod = _posixChmodExecutable();
      final targetPath = file.absolute.path;
      _requirePermissionCommand(execute(chmod, ['600', targetPath]));
      if (Platform.isMacOS) {
        _requirePermissionCommand(execute(chmod, ['-N', targetPath]));
      }
      if (file.statSync().mode & 0x3f != 0) {
        throw const _PermissionHardeningFailed();
      }
    }
  } on FileSystemException {
    rethrow;
  } catch (_) {
    throw FileSystemException(
      'could not enforce owner-only file permissions',
      file.path,
    );
  }
}

/// Asynchronously enforces owner-only permissions on [file] within [timeout].
/// Desktop startup uses this boundary so a stalled platform helper cannot block
/// the first window indefinitely.
Future<void> enforceOwnerOnlyFileAsync(
  File file, {
  Duration timeout = const Duration(seconds: 3),
  AsyncPermissionCommandRunner? run,
}) async {
  final execute = run ?? _runPermissionCommandAsync;
  final elapsed = Stopwatch()..start();
  try {
    if (Platform.isWindows) {
      final remaining = _remainingPermissionTime(elapsed, timeout);
      await _enforceWindowsOwnerOnlyAsync(
        execute,
        file.path,
        isDirectory: false,
        timeout: remaining,
      ).timeout(remaining);
    } else {
      Future<void> checked(String executable, List<String> arguments) async {
        final remaining = _remainingPermissionTime(elapsed, timeout);
        final result = await execute(
          executable,
          arguments,
          remaining,
        ).timeout(remaining);
        _requirePermissionCommand(result);
      }

      final chmod = _posixChmodExecutable();
      final targetPath = file.absolute.path;
      await checked(chmod, ['600', targetPath]);
      if (Platform.isMacOS) await checked(chmod, ['-N', targetPath]);
      if (file.statSync().mode & 0x3f != 0) {
        throw const _PermissionHardeningFailed();
      }
    }
  } on FileSystemException {
    rethrow;
  } catch (_) {
    throw FileSystemException(
      'could not enforce owner-only file permissions',
      file.path,
    );
  }
}

/// Best-effort owner-only permissions for non-secret local metadata files.
///
/// Failures are intentionally ignored so cache and history writes stay
/// fail-soft on locked-down enterprise machines. Credential stores must call
/// [enforceOwnerOnlyFile] instead.
void restrictOwnerOnlyFile(
  File file, {
  PermissionCommandRunner? run,
  WindowsIdentityLookup? identityLookup,
}) {
  try {
    if (Platform.isWindows) {
      final user = windowsAclPrincipal(lookup: identityLookup);
      if (user == null) return;
      _enforceWindowsOwnerOnly(
        run ?? _runPermissionCommand,
        file.path,
        user,
        isDirectory: false,
      );
    } else {
      final execute = run ?? _runPermissionCommand;
      final chmod = _posixChmodExecutable();
      final targetPath = file.absolute.path;
      execute(chmod, ['600', targetPath]);
      if (Platform.isMacOS) execute(chmod, ['-N', targetPath]);
    }
  } catch (_) {}
}

/// Enforces owner-only permissions on [dir] or throws without exposing command
/// output. Credential stores use this checked boundary before creating files.
void enforceOwnerOnlyDirectory(
  Directory dir, {
  PermissionCommandRunner? run,
  WindowsIdentityLookup? identityLookup,
}) {
  final execute = run ?? _runPermissionCommand;
  try {
    if (!dir.existsSync()) dir.createSync(recursive: true);
    if (Platform.isWindows) {
      final user = windowsAclPrincipal(lookup: identityLookup);
      if (user == null) throw const _PermissionHardeningFailed();
      _enforceWindowsOwnerOnly(
        execute,
        dir.path,
        user,
        isDirectory: true,
      );
    } else {
      final chmod = _posixChmodExecutable();
      final targetPath = dir.absolute.path;
      _requirePermissionCommand(execute(chmod, ['700', targetPath]));
      if (Platform.isMacOS) {
        _requirePermissionCommand(execute(chmod, ['-N', targetPath]));
      }
      if (dir.statSync().mode & 0x3f != 0) {
        throw const _PermissionHardeningFailed();
      }
    }
  } on FileSystemException {
    rethrow;
  } catch (_) {
    throw FileSystemException(
      'could not enforce owner-only directory permissions',
      dir.path,
    );
  }
}

/// Asynchronously enforces owner-only permissions on [dir] within [timeout].
Future<void> enforceOwnerOnlyDirectoryAsync(
  Directory dir, {
  Duration timeout = const Duration(seconds: 3),
  AsyncPermissionCommandRunner? run,
}) async {
  final execute = run ?? _runPermissionCommandAsync;
  final elapsed = Stopwatch()..start();
  try {
    if (!dir.existsSync()) dir.createSync(recursive: true);
    if (Platform.isWindows) {
      final remaining = _remainingPermissionTime(elapsed, timeout);
      await _enforceWindowsOwnerOnlyAsync(
        execute,
        dir.path,
        isDirectory: true,
        timeout: remaining,
      ).timeout(remaining);
    } else {
      Future<void> checked(String executable, List<String> arguments) async {
        final remaining = _remainingPermissionTime(elapsed, timeout);
        final result = await execute(
          executable,
          arguments,
          remaining,
        ).timeout(remaining);
        _requirePermissionCommand(result);
      }

      final chmod = _posixChmodExecutable();
      final targetPath = dir.absolute.path;
      await checked(chmod, ['700', targetPath]);
      if (Platform.isMacOS) await checked(chmod, ['-N', targetPath]);
      if (dir.statSync().mode & 0x3f != 0) {
        throw const _PermissionHardeningFailed();
      }
    }
  } on FileSystemException {
    rethrow;
  } catch (_) {
    throw FileSystemException(
      'could not enforce owner-only directory permissions',
      dir.path,
    );
  }
}

/// Metadata directories already hardened by this process, by resolved path.
///
/// Every metadata write hardens its parent directory, and a fleet read performs
/// dozens of writes into the same few directories. Enforcement shells out to a
/// synchronous process, so repeating it per file blocked the event loop and
/// serialized provider reads that are otherwise concurrent.
///
/// Unlike a file - which these writes replace through a temporary path, so each
/// one is a genuinely new object needing its own ACL - a directory is enforced
/// in place and keeps that protection for the life of the process. Re-running
/// the identical command on the same path cannot change the outcome, so the
/// repeat is pure cost. A directory that disappears is recreated and hardened
/// again below, and an injected runner is never cached so tests stay
/// deterministic.
final Set<String> _hardenedDirectories = <String>{};

/// Forgets which directories were hardened. For tests that assert enforcement.
void resetHardenedDirectoryCacheForTest() => _hardenedDirectories.clear();

/// Best-effort owner-only permissions for non-secret metadata directories.
void restrictOwnerOnlyDirectory(
  Directory dir, {
  PermissionCommandRunner? run,
  WindowsIdentityLookup? identityLookup,
}) {
  try {
    final existed = dir.existsSync();
    if (!existed) dir.createSync(recursive: true);
    // Only a directory that already existed can have been hardened earlier: a
    // freshly created one needs enforcement even if its path was seen before.
    final cacheable = run == null && identityLookup == null;
    final key = dir.path;
    if (cacheable && existed && _hardenedDirectories.contains(key)) return;
    if (Platform.isWindows) {
      final user = windowsAclPrincipal(lookup: identityLookup);
      if (user == null) return;
      _enforceWindowsOwnerOnly(
        run ?? _runPermissionCommand,
        dir.path,
        user,
        isDirectory: true,
      );
    } else {
      final execute = run ?? _runPermissionCommand;
      final chmod = _posixChmodExecutable();
      final targetPath = dir.absolute.path;
      execute(chmod, ['700', targetPath]);
      if (Platform.isMacOS) execute(chmod, ['-N', targetPath]);
    }
    if (cacheable) _hardenedDirectories.add(key);
  } catch (_) {}
}

void _requirePermissionCommand(ProcessResult result) {
  if (result.exitCode != 0) throw const _PermissionHardeningFailed();
}

final RegExp _windowsSidPattern = RegExp(r'^S-1-(?:\d+-)*\d+$');

String _posixChmodExecutable() {
  for (final candidate in const ['/bin/chmod', '/usr/bin/chmod']) {
    if (File(candidate).existsSync()) return candidate;
  }
  return 'chmod';
}

final RegExp _windowsDriveRootPattern = RegExp(r'^[A-Za-z]:[\\/]');

/// Resolves a Windows system executable under `%SystemRoot%` so bare command
/// names never resolve against the current working directory.
String resolveWindowsSystemExecutable(String relativePath) {
  final rawRoot = Platform.environment['SystemRoot'];
  final rawWindir = Platform.environment['WINDIR'];
  final root = rawRoot != null && _windowsDriveRootPattern.hasMatch(rawRoot)
      ? rawRoot
      : rawWindir != null && _windowsDriveRootPattern.hasMatch(rawWindir)
          ? rawWindir
          : r'C:\Windows';
  final normalizedRoot = root.replaceAll(RegExp(r'[\\/]+$'), '');
  return '$normalizedRoot\\$relativePath';
}

/// Resolves an executable from `PATH` while refusing relative directories, `.`,
/// and the current working directory so developer repositories cannot shadow
/// host tools.
String? resolvePathExecutable(
  String executableName, {
  String? pathEnv,
  String? currentDirectory,
  bool? isWindows,
}) {
  final windows = isWindows ?? Platform.isWindows;
  final rawPath = pathEnv ?? Platform.environment['PATH'] ?? '';
  if (rawPath.isEmpty) return null;
  final separator = windows ? ';' : ':';
  final cwd = _normalizeDirPath(
    currentDirectory ?? Directory.current.path,
    windows: windows,
  );
  final seen = <String>{};
  for (final rawEntry in rawPath.split(separator)) {
    final trimmed = rawEntry.trim().replaceAll('"', '');
    if (trimmed.isEmpty || trimmed == '.') continue;
    final isAbsolute = windows
        ? _windowsDriveRootPattern.hasMatch(trimmed)
        : trimmed.startsWith('/');
    if (!isAbsolute) continue;
    try {
      final normalized = _normalizeDirPath(
        Uri.directory(trimmed, windows: windows).toFilePath(windows: windows),
        windows: windows,
      );
      if (normalized.isEmpty || normalized == cwd || !seen.add(normalized)) {
        continue;
      }
      final joiner = windows ? '\\' : '/';
      final candidate = '$trimmed$joiner$executableName';
      if (FileSystemEntity.typeSync(candidate, followLinks: true) !=
          FileSystemEntityType.file) {
        continue;
      }
      if (!windows && (File(candidate).statSync().mode & 0x49) == 0) {
        continue;
      }
      return candidate;
    } catch (_) {}
  }
  return null;
}

String _normalizeDirPath(String path, {required bool windows}) {
  var value = path.trim();
  if (windows) {
    value = value.replaceAll('/', '\\').toLowerCase();
  }
  while (value.length > 1 &&
      (value.endsWith('\\') || value.endsWith('/')) &&
      !(windows && value.length == 3 && value[1] == ':')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// Reads a regular local file without following symlinks and within [maxBytes].
/// Returns null when the file is missing, a symlink, unreadable, or oversized.
/// When [throwOnIoError] is true, [FileSystemException] from opening or reading
/// the file is rethrown so callers can distinguish I/O failures from missing or
/// oversized files.
String? readBoundedLocalFile(
  File file, {
  int maxBytes = 128 * 1024,
  bool throwOnIoError = false,
}) {
  try {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final raf = file.openSync(mode: FileMode.read);
    try {
      final length = raf.lengthSync();
      if (length < 0 || length > maxBytes) return null;
      final bytes = raf.readSync(maxBytes + 1);
      if (bytes.length > maxBytes) return null;
      return utf8.decode(bytes);
    } finally {
      raf.closeSync();
    }
  } on FileSystemException {
    if (throwOnIoError) rethrow;
    return null;
  } catch (_) {
    return null;
  }
}

final Random _atomicWriteRandom = Random.secure();
int _atomicWriteSequence = 0;

/// Atomically writes [bytes] to [target] using a unique, exclusively created
/// temporary file and refusing symlinks at [target].
void writeAtomicOwnerOnlyBytes(
  File target,
  List<int> bytes, {
  void Function(File)? hardenFile,
  void Function(Directory)? hardenDirectory,
}) {
  final parent = target.parent;
  final dirHardener = hardenDirectory ?? restrictOwnerOnlyDirectory;
  final fileHardener = hardenFile ?? restrictOwnerOnlyFile;
  dirHardener(parent);
  final existingType =
      FileSystemEntity.typeSync(target.path, followLinks: false);
  if (existingType != FileSystemEntityType.notFound &&
      existingType != FileSystemEntityType.file) {
    throw FileSystemException('refusing non-regular target file', target.path);
  }
  File? tmp;
  for (var attempt = 0; attempt < 8; attempt++) {
    final seq = ++_atomicWriteSequence;
    final nonce = _atomicWriteRandom.nextInt(0x7fffffff).toRadixString(16);
    final candidate = File('${target.path}.$pid.$seq.$nonce.tmp');
    try {
      candidate.createSync(exclusive: true);
      tmp = candidate;
      break;
    } on FileSystemException {
      if (attempt == 7) rethrow;
    }
  }
  final staged = tmp!;
  try {
    fileHardener(staged);
    staged.writeAsBytesSync(bytes, flush: true);
    staged.renameSync(target.path);
  } catch (_) {
    try {
      if (FileSystemEntity.typeSync(staged.path, followLinks: false) ==
          FileSystemEntityType.file) {
        staged.deleteSync();
      }
    } catch (_) {}
    rethrow;
  }
}

/// Atomically writes UTF-8 [content] to [target] using
/// [writeAtomicOwnerOnlyBytes].
void writeAtomicOwnerOnlyString(
  File target,
  String content, {
  void Function(File)? hardenFile,
  void Function(Directory)? hardenDirectory,
}) =>
    writeAtomicOwnerOnlyBytes(
      target,
      utf8.encode(content),
      hardenFile: hardenFile,
      hardenDirectory: hardenDirectory,
    );

void _enforceWindowsOwnerOnly(
  PermissionCommandRunner execute,
  String path,
  String user, {
  required bool isDirectory,
}) {
  // Ownership carries implicit WRITE_DAC on Windows. Reject a foreign owner,
  // then apply one complete protected DACL so a crash cannot leave a partially
  // reset ACL around existing credentials.
  final sid = user.startsWith('*') ? user.substring(1) : user;
  final command = _windowsOwnerOnlyCommand(
    path,
    isDirectory: isDirectory,
    knownSid: sid,
  );
  _requirePermissionCommand(
    execute(
      resolveWindowsSystemExecutable(
        r'System32\WindowsPowerShell\v1.0\powershell.exe',
      ),
      [
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        command,
      ],
    ),
  );
}

Future<void> _enforceWindowsOwnerOnlyAsync(
  AsyncPermissionCommandRunner execute,
  String path, {
  required bool isDirectory,
  required Duration timeout,
}) async {
  final command = _windowsOwnerOnlyCommand(path, isDirectory: isDirectory);
  final result = await execute(
      resolveWindowsSystemExecutable(
        r'System32\WindowsPowerShell\v1.0\powershell.exe',
      ),
      [
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        command,
      ],
      timeout);
  _requirePermissionCommand(result);
}

String _windowsOwnerOnlyCommand(
  String path, {
  required bool isDirectory,
  String? knownSid,
}) {
  if (knownSid != null && !_windowsSidPattern.hasMatch(knownSid)) {
    throw const _PermissionHardeningFailed();
  }
  final securityClass = isDirectory ? 'DirectorySecurity' : 'FileSecurity';
  final ioClass = isDirectory ? 'Directory' : 'File';
  final inheritance = isDirectory ? 'ContainerInherit, ObjectInherit' : 'None';
  // Pass the target path as UTF-8 Base64 so no character in the path (including
  // ASCII quotes, Unicode smart single quotes U+2018-U+201B, backticks, or `$`)
  // can ever break out of PowerShell string syntax.
  final encodedPath = base64Encode(utf8.encode(path));
  final sidSetup = knownSid == null
      ? '\$sid=[System.Security.Principal.WindowsIdentity]::GetCurrent().User;'
      : "\$sid=[System.Security.Principal.SecurityIdentifier]::new('$knownSid');";
  return "\$ErrorActionPreference='Stop';$sidSetup"
      "\$p=[System.Text.Encoding]::UTF8.GetString("
      "[System.Convert]::FromBase64String('$encodedPath'));"
      "\$owner=[System.IO.$ioClass]::GetAccessControl(\$p).GetOwner("
      '[System.Security.Principal.SecurityIdentifier]);'
      "if(\$owner.Value -ne \$sid.Value){throw 'owner mismatch'};"
      "\$acl=[System.Security.AccessControl.$securityClass]::new();"
      '\$acl.SetAccessRuleProtection(\$true,\$false);'
      '\$rule=[System.Security.AccessControl.FileSystemAccessRule]::new('
      '\$sid,[System.Security.AccessControl.FileSystemRights]::FullControl,'
      "[System.Security.AccessControl.InheritanceFlags]'$inheritance',"
      '[System.Security.AccessControl.PropagationFlags]::None,'
      '[System.Security.AccessControl.AccessControlType]::Allow);'
      '\$acl.AddAccessRule(\$rule);'
      "[System.IO.$ioClass]::SetAccessControl(\$p,\$acl);"
      "\$finalOwner=[System.IO.$ioClass]::GetAccessControl(\$p).GetOwner("
      '[System.Security.Principal.SecurityIdentifier]);'
      "if(\$finalOwner.Value -ne \$sid.Value){throw 'owner changed'};";
}

class _PermissionHardeningFailed implements Exception {
  const _PermissionHardeningFailed();
}

typedef WindowsIdentityLookup = ProcessResult Function();

/// The account SID for this process, cached after the first successful lookup.
///
/// The value cannot change while the process runs, but resolving it shells out
/// to `whoami`, and every owner-only hardening call needs it. A fleet read
/// hardens dozens of files, so one synchronous spawn per call blocked the event
/// loop and serialized adapter work that is otherwise concurrent.
///
/// Only a successful production lookup is cached: a transient failure stays
/// retryable rather than disabling hardening for the rest of the run, and an
/// injected lookup is never cached so tests stay deterministic and independent
/// of each other's ordering.
String? _cachedWindowsAclPrincipal;

/// Clears the cached account SID, for tests that exercise the lookup itself.
void resetWindowsAclPrincipalCacheForTest() =>
    _cachedWindowsAclPrincipal = null;

String? windowsAclPrincipal({WindowsIdentityLookup? lookup}) {
  if (lookup == null && _cachedWindowsAclPrincipal != null) {
    return _cachedWindowsAclPrincipal;
  }
  try {
    final result = lookup?.call() ??
        Process.runSync(
          resolveWindowsSystemExecutable(r'System32\whoami.exe'),
          const ['/user', '/fo', 'csv'],
        );
    if (result.exitCode != 0) return null;
    final sid = parseWhoamiUserSid(result.stdout.toString());
    if (lookup == null && sid != null) _cachedWindowsAclPrincipal = sid;
    return sid;
  } catch (_) {
    return null;
  }
}

String? parseWhoamiUserSid(String output) {
  for (final line in output.split(RegExp(r'\r?\n'))) {
    final columns = _parseCsvLine(line);
    if (columns.length >= 2 && _windowsSidPattern.hasMatch(columns[1])) {
      return '*${columns[1]}';
    }
  }
  return null;
}

List<String> _parseCsvLine(String line) {
  final values = <String>[];
  final current = StringBuffer();
  var quoted = false;
  for (var i = 0; i < line.length; i++) {
    final char = line[i];
    if (quoted) {
      if (char == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          current.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else {
        current.write(char);
      }
    } else if (char == ',') {
      values.add(current.toString());
      current.clear();
    } else if (char == '"') {
      quoted = true;
    } else {
      current.write(char);
    }
  }
  values.add(current.toString());
  return values;
}

/// Recursively find the first value stored under [key] anywhere in a decoded
/// JSON tree (maps/lists). Returns null if absent. [maxDepth] bounds the
/// recursion so a deeply-nested tree (for example from an attacker-written
/// `state.vscdb` value) cannot overflow the stack; legitimate provider blobs are
/// only a few levels deep.
dynamic findKey(dynamic node, String key, {int maxDepth = 64}) {
  if (maxDepth <= 0) return null;
  if (node is Map) {
    if (node.containsKey(key)) return node[key];
    for (final v in node.values) {
      final found = findKey(v, key, maxDepth: maxDepth - 1);
      if (found != null) return found;
    }
  } else if (node is List) {
    for (final v in node) {
      final found = findKey(v, key, maxDepth: maxDepth - 1);
      if (found != null) return found;
    }
  }
  return null;
}

/// Reads a base-128 varint from [b] at [i]. Returns (value, nextIndex), or
/// (null, i) if the buffer ends mid-varint.
(int?, int) readVarint(List<int> b, int i) {
  var result = 0, shift = 0;
  while (i < b.length) {
    final x = b[i++];
    result |= (x & 0x7f) << shift;
    if (x & 0x80 == 0) return (result, i);
    shift += 7;
    if (shift > 63) break;
  }
  return (null, i);
}

/// Yields printable, length-delimited strings from a protobuf byte stream,
/// recursing into nested messages. The depth cap matches the other schema-less
/// walkers so a deeply nested untrusted payload cannot exhaust the stack.
Iterable<String> protoStrings(List<int> b, [int depth = 0]) sync* {
  if (depth > 8) return;
  var i = 0;
  while (i < b.length) {
    final (tag, ni) = readVarint(b, i);
    if (tag == null) break;
    i = ni;
    final wt = tag & 7;
    if (wt == 0) {
      final (_, n2) = readVarint(b, i);
      i = n2;
    } else if (wt == 2) {
      final (len, n2) = readVarint(b, i);
      if (len == null) break;
      i = n2;
      // Subtraction form: a hostile length varint near 2^62 wraps `i + len`
      // negative and would pass an addition-form check into the sublist.
      if (len < 0 || len > b.length - i) break;
      final chunk = b.sublist(i, i + len);
      i += len;
      final txt = asciiString(chunk);
      if (txt != null) {
        yield txt;
      } else {
        yield* protoStrings(chunk, depth + 1);
      }
    } else if (wt == 5) {
      i += 4;
    } else if (wt == 1) {
      i += 8;
    } else {
      break;
    }
  }
}

/// Returns [chunk] as a string if it is mostly printable ASCII, else null.
String? asciiString(List<int> chunk) {
  if (chunk.length < 2) return null;
  var printable = 0;
  for (final c in chunk) {
    if (c >= 0x20 && c < 0x7f) printable++;
  }
  if (printable / chunk.length < 0.9) return null;
  return String.fromCharCodes(chunk);
}

/// Formats model storage or memory bytes for compact quota/status text.
String formatCompactBytes(int bytes) {
  final gb = bytes / (1024 * 1024 * 1024);
  if (gb >= 1) return '${gb.toStringAsFixed(1)} GB';
  return '${(bytes / (1024 * 1024)).round()} MB';
}

/// Formats a model context window for compact quota/status text.
String formatContextTokens(int tokens) =>
    tokens >= 1000 ? '${(tokens / 1024).round()}K' : '$tokens';

/// Checks whether any candidate path exists (file or directory).
bool anyPathExists(Iterable<String> paths,
    {bool Function(String path)? exists}) {
  final check =
      exists ?? ((p) => File(p).existsSync() || Directory(p).existsSync());
  for (final p in paths) {
    if (check(p)) return true;
  }
  return false;
}

/// Checks whether any named binary is present on PATH.
bool isBinaryOnPath(
  Iterable<String> binaryNames, {
  String? pathEnv,
  bool Function(String path)? exists,
}) {
  final path = pathEnv ?? Platform.environment['PATH'] ?? '';
  final sep = Platform.isWindows ? ';' : ':';
  final extensions =
      Platform.isWindows ? const ['.cmd', '.exe', '.bat', ''] : const [''];
  final fileExists = exists ?? ((p) => File(p).existsSync());
  for (final dir in path.split(sep)) {
    final trimmed = dir.trim();
    if (trimmed.isEmpty) continue;
    for (final name in binaryNames) {
      for (final ext in extensions) {
        final candidate = '$trimmed${Platform.pathSeparator}$name$ext';
        if (fileExists(candidate)) {
          return true;
        }
      }
    }
  }
  return false;
}

/// Checks whether Cursor has local install evidence on this machine
/// (app data directory, state database, or executable binary on PATH).
bool hasCursorInstallEvidence({
  String? homePath,
  String? appDataPath,
  String? xdgDataPath,
  String? localAppDataPath,
  String? pathEnv,
  bool Function(String path)? exists,
}) {
  final h = homePath ?? home();
  final appData =
      appDataPath ?? Platform.environment['APPDATA'] ?? '$h/AppData/Roaming';
  final xdg =
      xdgDataPath ?? Platform.environment['XDG_DATA_HOME'] ?? '$h/.local/share';
  final localAppData = localAppDataPath ??
      Platform.environment['LOCALAPPDATA'] ??
      '$h/AppData/Local';

  final dirs = [
    '$h/.cursor',
    '$appData/Cursor',
    '$h/Library/Application Support/Cursor',
    '$xdg/Cursor',
    '$xdg/cursor',
    '$localAppData/Programs/cursor',
    '$localAppData/Programs/Cursor',
    '$localAppData/Cursor',
  ];
  if (anyPathExists(dirs, exists: exists)) return true;
  return isBinaryOnPath(const ['cursor'], pathEnv: pathEnv, exists: exists);
}

/// Checks whether Kiro has local install evidence on this machine
/// (app data directory, state database, or executable binary on PATH).
bool hasKiroInstallEvidence({
  String? homePath,
  String? appDataPath,
  String? xdgDataPath,
  String? localAppDataPath,
  String? pathEnv,
  bool Function(String path)? exists,
}) {
  final h = homePath ?? home();
  final appData =
      appDataPath ?? Platform.environment['APPDATA'] ?? '$h/AppData/Roaming';
  final xdg =
      xdgDataPath ?? Platform.environment['XDG_DATA_HOME'] ?? '$h/.local/share';
  final localAppData = localAppDataPath ??
      Platform.environment['LOCALAPPDATA'] ??
      '$h/AppData/Local';

  final dirs = [
    '$h/.kiro',
    '$appData/Kiro',
    '$h/Library/Application Support/Kiro',
    '$xdg/Kiro',
    '$xdg/kiro',
    '$localAppData/Programs/Kiro',
    '$localAppData/Programs/kiro',
    '$localAppData/Kiro',
  ];
  if (anyPathExists(dirs, exists: exists)) return true;
  return isBinaryOnPath(const ['kiro'], pathEnv: pathEnv, exists: exists);
}

/// Checks whether Windsurf / Devin has local install evidence on this machine
/// (app data directory, state database, Devin CLI, config, or binary on PATH).
bool hasWindsurfInstallEvidence({
  String? homePath,
  String? appDataPath,
  String? xdgDataPath,
  String? localAppDataPath,
  String? pathEnv,
  bool Function(String path)? exists,
}) {
  final h = homePath ?? home();
  final appData =
      appDataPath ?? Platform.environment['APPDATA'] ?? '$h/AppData/Roaming';
  final xdg =
      xdgDataPath ?? Platform.environment['XDG_DATA_HOME'] ?? '$h/.local/share';
  final localAppData = localAppDataPath ??
      Platform.environment['LOCALAPPDATA'] ??
      '$h/AppData/Local';

  final dirs = [
    '$h/.windsurf',
    '$h/.devin',
    '$h/.codeium/windsurf',
    '$appData/Windsurf',
    '$appData/devin',
    '$appData/Devin',
    '$appData/.codeium/windsurf',
    '$h/Library/Application Support/Windsurf',
    '$h/Library/Application Support/Devin',
    '$h/Library/Application Support/devin',
    '$h/Library/Application Support/.codeium/windsurf',
    '$xdg/Windsurf',
    '$xdg/windsurf',
    '$xdg/Devin',
    '$xdg/devin',
    '$xdg/.codeium/windsurf',
    '$localAppData/Programs/Windsurf',
    '$localAppData/Programs/Devin',
    '$localAppData/devin',
    '$localAppData/Devin',
    '$h/.devin/cli/bin/devin',
    '$h/.local/bin/devin',
    '$localAppData/devin/cli/bin/devin.exe',
    '$appData/devin/cli/bin/devin.exe',
    '$appData/Devin/cli/bin/devin.exe',
    '$appData/devin/config.json',
    '$appData/Devin/config.json',
    '$appData/devin/credentials.toml',
    '$appData/Devin/credentials.toml',
  ];
  if (anyPathExists(dirs, exists: exists)) return true;
  return isBinaryOnPath(
    const ['windsurf', 'devin'],
    pathEnv: pathEnv,
    exists: exists,
  );
}

/// Checks whether a passive local tool has local install evidence.
bool hasPassiveInstallEvidence(
  String providerId, {
  String? homePath,
  String? appDataPath,
  String? xdgDataPath,
  String? localAppDataPath,
  String? pathEnv,
  bool Function(String path)? exists,
}) {
  switch (providerId) {
    case cursorProviderId:
      return hasCursorInstallEvidence(
        homePath: homePath,
        appDataPath: appDataPath,
        xdgDataPath: xdgDataPath,
        localAppDataPath: localAppDataPath,
        pathEnv: pathEnv,
        exists: exists,
      );
    case kiroProviderId:
      return hasKiroInstallEvidence(
        homePath: homePath,
        appDataPath: appDataPath,
        xdgDataPath: xdgDataPath,
        localAppDataPath: localAppDataPath,
        pathEnv: pathEnv,
        exists: exists,
      );
    case windsurfProviderId:
      return hasWindsurfInstallEvidence(
        homePath: homePath,
        appDataPath: appDataPath,
        xdgDataPath: xdgDataPath,
        localAppDataPath: localAppDataPath,
        pathEnv: pathEnv,
        exists: exists,
      );
    default:
      return false;
  }
}

/// Detects installed popular agentic dev coding CLI/IDE tools by common data dirs.
/// Used for passive robustness even if no active subscription or full adapter data.
Set<String> detectInstalledAgenticTools({
  String? homePath,
  String? appDataPath,
  String? xdgDataPath,
  String? localAppDataPath,
  bool Function(String path)? exists,
}) {
  final detected = <String>{};
  final h = homePath ?? home();
  final appData =
      appDataPath ?? Platform.environment['APPDATA'] ?? '$h/AppData/Roaming';
  final xdg =
      xdgDataPath ?? Platform.environment['XDG_DATA_HOME'] ?? '$h/.local/share';
  final localAppData = localAppDataPath ??
      Platform.environment['LOCALAPPDATA'] ??
      '$h/AppData/Local';
  final pathExists = exists ??
      (path) => File(path).existsSync() || Directory(path).existsSync();

  if (hasKiroInstallEvidence(
    homePath: h,
    appDataPath: appData,
    xdgDataPath: xdg,
    localAppDataPath: localAppData,
    exists: pathExists,
  )) {
    detected.add(kiroProviderId);
  }

  if (hasCursorInstallEvidence(
    homePath: h,
    appDataPath: appData,
    xdgDataPath: xdg,
    localAppDataPath: localAppData,
    exists: pathExists,
  )) {
    detected.add(cursorProviderId);
  }

  if (hasWindsurfInstallEvidence(
    homePath: h,
    appDataPath: appData,
    xdgDataPath: xdg,
    localAppDataPath: localAppData,
    exists: pathExists,
  )) {
    detected.add(windsurfProviderId);
  }

  // Antigravity (Google agentic IDE/CLI, including `agy`)
  if (pathExists('$h/.antigravity') ||
      pathExists('$h/.gemini/antigravity') ||
      pathExists('$h/.gemini/antigravity-cli') ||
      pathExists('$appData/Antigravity') ||
      pathExists('$appData/Antigravity IDE') ||
      pathExists('$h/Library/Application Support/Antigravity') ||
      pathExists('$h/Library/Application Support/Antigravity IDE') ||
      pathExists('$xdg/antigravity') ||
      pathExists('$localAppData/agy')) {
    detected.add(antigravityProviderId);
  }

  // Note: Aider, Cline are often model-agnostic (use API keys from Codex/Claude etc.)
  // so covered indirectly. Add if they gain dedicated local quota data.

  return detected;
}
