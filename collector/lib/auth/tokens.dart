import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../credential_identity.dart';
import '../file_guard.dart';
import '../identifiers.dart';
import '../util.dart';

export '../credential_identity.dart';

typedef TokenDirectoryHardener = void Function(Directory directory);
typedef TokenFileHardener = void Function(File file);

const _credentialIdentityDomain = 'quotabot-credential-identity-v1';

/// Returns an irreversible, collision-resistant identity for one credential
/// generation. The provider name is domain-separated so the same secret cannot
/// join evidence across providers. Callers may persist the result, never the
/// credential material used to derive it.
String opaqueCredentialIdentity(String provider, String credentialMaterial) {
  if (provider.isEmpty || credentialMaterial.isEmpty) {
    throw ArgumentError('provider and credential material must be non-empty');
  }
  final digest = sha256.convert(
    utf8.encode(
      '$_credentialIdentityDomain\u0000$provider\u0000$credentialMaterial',
    ),
  );
  return '$opaqueCredentialIdentityPrefix$digest';
}

TokenDirectoryHardener _hardenTokenDirectory = enforceOwnerOnlyDirectory;
TokenFileHardener _hardenTokenFile = enforceOwnerOnlyFile;

/// Overrides credential permission enforcement for deterministic failure tests.
/// Production code must leave this unset.
void setTokenPermissionHardeningForTesting({
  TokenDirectoryHardener? directoryHardener,
  TokenFileHardener? fileHardener,
}) {
  var assertsEnabled = false;
  assert(() {
    assertsEnabled = true;
    return true;
  }());
  if (!assertsEnabled) {
    throw UnsupportedError(
        'test permission override is unavailable in release');
  }
  _hardenTokenDirectory = directoryHardener ?? enforceOwnerOnlyDirectory;
  _hardenTokenFile = fileHardener ?? enforceOwnerOnlyFile;
}

/// An OAuth token set for one provider.
class Tokens {
  final String? accessToken;
  final String? refreshToken;

  /// Unix epoch seconds when [accessToken] expires.
  final int? expiresAt;

  const Tokens({this.accessToken, this.refreshToken, this.expiresAt});

  /// True when the access token is present and not within a 60s expiry margin.
  bool get isFresh =>
      accessToken != null &&
      accessToken!.isNotEmpty &&
      expiresAt != null &&
      expiresAt! > nowEpoch() + 60;

  /// Builds tokens from an OAuth token-endpoint JSON response, carrying the
  /// previous refresh token forward when the response omits a new one.
  factory Tokens.fromOAuth(Map<String, dynamic> json, {String? priorRefresh}) {
    final access = json['access_token'];
    if (access is! String || access.trim().isEmpty) {
      throw StateError('token response returned no usable access token');
    }
    final expiresIn = (json['expires_in'] as num?)?.toInt();
    // Treat a missing or blank refresh_token as absent so whitespace cannot
    // overwrite a still-valid prior refresh token and leave a dead grant.
    final rotated = json['refresh_token'];
    final rotatedRefresh =
        rotated is String && rotated.trim().isNotEmpty ? rotated : null;
    return Tokens(
      accessToken: access,
      refreshToken: rotatedRefresh ?? priorRefresh,
      expiresAt: expiresIn == null ? null : nowEpoch() + expiresIn,
    );
  }

  Map<String, dynamic> toJson() => {
        if (accessToken != null) 'access_token': accessToken,
        if (refreshToken != null) 'refresh_token': refreshToken,
        if (expiresAt != null) 'expires_at': expiresAt,
      };

  factory Tokens.fromJson(Map<String, dynamic> j) => Tokens(
        accessToken: j['access_token'] as String?,
        refreshToken: j['refresh_token'] as String?,
        expiresAt: j['expires_at'] as int?,
      );
}

/// One immutable parse of a stored grant file.
///
/// [tokens] and [owner] always come from the same file generation. The private
/// revision and slot fields let [TokenStore.replaceIfCurrent] perform a
/// cross-process compare-and-swap without exposing credential-derived state.
class TokenRecord {
  final Tokens tokens;
  final String? owner;
  final String _provider;
  final String? _account;
  final String _revision;

  const TokenRecord._({
    required this.tokens,
    required this.owner,
    required String provider,
    required String? account,
    required String revision,
  })  : _provider = provider,
        _account = account,
        _revision = revision;
}

/// Persists quotabot's own OAuth tokens per provider, separately from the host
/// applications' credentials. Critically, rotated refresh tokens must be saved
/// on every refresh, or the next refresh will fail.
class TokenStore {
  static final _providerPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
  static const _accountKey = '_account';
  static const _maxTokenBytes = 128 * 1024;
  static final Set<Future<void>> _activeRefreshTransactions = {};
  static File _file(String provider, {String? account}) {
    final providerName = _providerFileName(provider);
    final accountName = _normalizeAccount(account);
    final stem = accountName == null
        ? providerName
        : '${providerName}_account_${_accountHash(accountName)}';
    return File('${quotabotDir('auth').path}/$stem.json');
  }

  static String _providerFileName(String provider) {
    if (!_providerPattern.hasMatch(provider)) {
      throw ArgumentError.value(
        provider,
        'provider',
        'must contain only letters, numbers, underscore, or dash',
      );
    }
    return provider;
  }

  static String? _normalizeAccount(String? account) {
    final parsed = parseExactAccountSelector(account?.trim());
    if (parsed.error != null) {
      throw ArgumentError.value(
        account,
        'account',
        'must be a non-empty printable account identifier',
      );
    }
    return parsed.value;
  }

  static String _accountHash(String account) =>
      sha256.convert(utf8.encode(account)).toString();

  /// Reads tokens and their ownership marker from one atomic file snapshot.
  static TokenRecord? loadRecord(String provider, {String? account}) {
    final accountName = _normalizeAccount(account);
    final f = _file(provider, account: accountName);
    return _readRecord(
      f,
      provider: provider,
      account: accountName,
      suppressIoErrors: true,
    );
  }

  static TokenRecord? _readRecord(
    File f, {
    required String provider,
    required String? account,
    required bool suppressIoErrors,
  }) {
    try {
      final type = FileSystemEntity.typeSync(f.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return null;
      if (type != FileSystemEntityType.file) {
        throw FileSystemException('invalid credential file', f.path);
      }
      if (!Platform.isWindows && (f.statSync().mode & 0x3f) != 0) {
        enforceOwnerOnlyFile(f);
      }
      final raw = readBoundedLocalFile(
        f,
        maxBytes: _maxTokenBytes,
        throwOnIoError: !suppressIoErrors,
      );
      if (raw == null) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final json = decoded.cast<String, dynamic>();
      final rawOwner = json[_accountKey];
      final owner = rawOwner is String ? _normalizeAccount(rawOwner) : null;
      return TokenRecord._(
        tokens: Tokens.fromJson(json),
        owner: owner,
        provider: provider,
        account: account,
        revision: sha256.convert(utf8.encode(raw)).toString(),
      );
    } on FileSystemException {
      if (!suppressIoErrors) rethrow;
      return null;
    } catch (_) {
      return null;
    }
  }

  static Tokens? load(String provider, {String? account}) =>
      loadRecord(provider, account: account)?.tokens;

  static void save(String provider, Tokens tokens, {String? account}) {
    final accountName = _normalizeAccount(account);
    _write(provider, tokens, fileAccount: accountName, ownerStamp: accountName);
  }

  /// Writes the provider-default grant while recording which account it belongs
  /// to. The grant still lives in the default slot; [owner] is only an ownership
  /// marker in the file content, so a fallback consumer can refuse to lend the
  /// default grant to a different account (see [defaultOwner]).
  static void saveDefaultOwnedBy(String provider, Tokens tokens, String owner) {
    _write(provider, tokens,
        fileAccount: null, ownerStamp: _normalizeAccount(owner));
  }

  static void _write(
    String provider,
    Tokens tokens, {
    required String? fileAccount,
    required String? ownerStamp,
  }) {
    final f = _file(provider, account: fileAccount);
    _withFileLock(f, () {
      _writeUnlocked(f, tokens, ownerStamp: ownerStamp);
    });
  }

  /// Serializes one refresh side effect for a provider slot while leaving
  /// ordinary login writes independent. The record is reloaded only after the
  /// per-slot refresh guard is held, and the guard remains held until [run]
  /// completes, including any awaited token-endpoint request and CAS publish.
  ///
  /// [run] should publish with [replaceIfCurrent]. A login that replaces the
  /// slot while the network request is in flight therefore remains nonblocking
  /// and causes that final CAS to return false. Different account slots use
  /// different guards and do not block one another. When the slot is absent,
  /// [run] receives null without creating a guard because there is no refresh
  /// credential or remote side effect to serialize; a concurrent new login is
  /// simply observed on the next read.
  static Future<T> refreshTransaction<T>(
    String provider,
    Future<T> Function(TokenRecord? current) run, {
    String? account,
    Duration acquisitionTimeout = defaultFileGuardAcquisitionTimeout,
  }) async {
    final done = Completer<void>();
    _activeRefreshTransactions.add(done.future);
    try {
      final accountName = _normalizeAccount(account);
      final f = _file(provider, account: accountName);
      if (!f.existsSync()) return await run(null);
      final lockFile = _prepareLockFile(f, qualifier: '.refresh');
      final guard = await acquireInterprocessFileGuard(
        lockFile,
        hardenClaim: _hardenTokenFile,
        acquisitionTimeout: acquisitionTimeout,
      );
      try {
        final current = _readRecord(
          f,
          provider: provider,
          account: accountName,
          suppressIoErrors: true,
        );
        return await run(current);
      } finally {
        guard.release();
      }
    } finally {
      _activeRefreshTransactions.remove(done.future);
      if (!done.isCompleted) done.complete();
    }
  }

  /// Waits for original refresh transactions in this isolate, including token
  /// POSTs whose caller already received a publication deadline. Payloads and
  /// errors remain with the original caller; this tracks settlement.
  static Future<void> drainActiveRefreshTransactions() async {
    while (_activeRefreshTransactions.isNotEmpty) {
      await Future.wait(_activeRefreshTransactions.toList(growable: false));
    }
  }

  /// Replaces [current] only when its slot still contains the exact generation
  /// that was loaded. All TokenStore writers take the same per-slot file lock,
  /// so a completed login or another refresh cannot be overwritten by a stale
  /// refresh response from this or another process.
  ///
  /// Returns false for a generation conflict. File-system failures still throw
  /// so callers can retain the existing best-effort behavior for an already
  /// rotated provider token without confusing that failure with a conflict.
  static bool replaceIfCurrent(
    TokenRecord current,
    Tokens tokens, {
    String? owner,
  }) {
    final f = _file(current._provider, account: current._account);
    final ownerStamp = owner == null ? current.owner : _normalizeAccount(owner);
    return _withFileLock(f, () {
      final latest = _readRecord(
        f,
        provider: current._provider,
        account: current._account,
        suppressIoErrors: false,
      );
      if (latest == null || latest._revision != current._revision) {
        return false;
      }
      _writeUnlocked(f, tokens, ownerStamp: ownerStamp);
      return true;
    });
  }

  static void _writeUnlocked(
    File f,
    Tokens tokens, {
    required String? ownerStamp,
  }) {
    // Write to a temp file and rename over the target so a crash or a
    // concurrent read never leaves a truncated grant: losing a rotated refresh
    // token this way would break every later refresh. Lock the temp down BEFORE
    // the secret lands so it is never briefly world-readable under the default
    // umask. The same-directory rename preserves that checked descriptor.
    final tmp = _createTemporaryFile(f);
    try {
      _hardenTokenFile(tmp);
      // flush guarantees the data blocks reach disk before the rename is
      // journaled; without it an OS crash can produce a truncated grant even
      // though the rename itself is atomic.
      tmp.writeAsStringSync(
        jsonEncode({
          ...tokens.toJson(),
          if (ownerStamp != null) _accountKey: ownerStamp,
        }),
        flush: true,
      );
      _replaceAtomically(tmp, f);
      // A same-directory rename preserves the checked temporary file's security
      // descriptor. Do not reset permissions after the secret has been written.
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  static File _createTemporaryFile(File target) {
    for (var attempt = 0; attempt < 16; attempt++) {
      final temporary = File(
        '${target.path}.$pid.${_randomSuffix(12)}.tmp',
      );
      try {
        temporary.createSync(exclusive: true);
        return temporary;
      } on FileSystemException {
        if (!temporary.existsSync()) rethrow;
      }
    }
    throw FileSystemException(
      'could not create credential temporary file',
      target.path,
    );
  }

  static void _replaceAtomically(File temporary, File target) {
    // Windows can reject a replace for the few milliseconds in which another
    // process has the old generation open for reading. The reader still sees a
    // complete old snapshot, so retry only that transient sharing condition.
    // Other access failures remain immediate, and the bounded delay prevents a
    // permanently blocked destination from stalling login or collection.
    const attempts = 9;
    for (var attempt = 0; attempt < attempts; attempt++) {
      try {
        temporary.renameSync(target.path);
        return;
      } on FileSystemException catch (error) {
        final code = error.osError?.errorCode;
        final transientWindowsSharing = Platform.isWindows &&
            target.existsSync() &&
            (code == 5 || code == 32);
        if (!transientWindowsSharing || attempt == attempts - 1) rethrow;
        sleep(Duration(milliseconds: 1 << attempt));
      }
    }
  }

  static T _withFileLock<T>(File target, T Function() run) {
    final lockFile = _prepareLockFile(target);
    final guard = acquireInterprocessFileGuardSync(
      lockFile,
      hardenClaim: _hardenTokenFile,
    );
    try {
      return run();
    } finally {
      guard.release();
    }
  }

  static File _prepareLockFile(File target, {String qualifier = ''}) {
    final lockFile = File('${target.path}$qualifier.lock');
    _hardenTokenDirectory(lockFile.parent);
    var created = false;
    if (!lockFile.existsSync()) {
      try {
        lockFile.createSync(recursive: true, exclusive: true);
        created = true;
      } on FileSystemException {
        if (!lockFile.existsSync()) rethrow;
      }
    }
    if (FileSystemEntity.typeSync(lockFile.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('invalid credential lock file', lockFile.path);
    }
    try {
      _hardenTokenFile(lockFile);
    } catch (_) {
      if (created) {
        try {
          lockFile.deleteSync();
        } catch (_) {}
      }
      rethrow;
    }
    if (FileSystemEntity.typeSync(lockFile.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('invalid credential lock file', lockFile.path);
    }
    return lockFile;
  }

  /// The account a provider-default grant is stamped for, or null when the
  /// default slot is absent, unreadable, or a legacy grant written without a
  /// stamp. Reads only the ownership marker, never exposing the token.
  static String? defaultOwner(String provider) => loadRecord(provider)?.owner;

  static void clear(String provider, {String? account}) {
    final f = _file(provider, account: account);
    _withFileLock(f, () {
      final type = FileSystemEntity.typeSync(f.path, followLinks: false);
      if (type == FileSystemEntityType.file) {
        f.deleteSync();
      } else if (type == FileSystemEntityType.link) {
        Link(f.path).deleteSync();
      }
    });
  }

  static bool exists(String provider, {String? account}) {
    final type = FileSystemEntity.typeSync(
      _file(provider, account: account).path,
      followLinks: false,
    );
    return type == FileSystemEntityType.file;
  }

  static List<String> accounts(String provider) {
    final prefix = '${_providerFileName(provider)}_account_';
    final dir = quotabotDir('auth');
    final found = <String>{};
    try {
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!name.startsWith(prefix) || !name.endsWith('.json')) continue;
        final raw = readBoundedLocalFile(entity, maxBytes: _maxTokenBytes);
        if (raw == null) continue;
        try {
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          final account = decoded[_accountKey];
          if (account is String && _normalizeAccount(account) != null) {
            found.add(account);
          }
        } catch (_) {}
      }
    } catch (_) {}
    return found.toList()..sort();
  }

  static void clearAccounts(String provider) {
    final providerName = _providerFileName(provider);
    final pattern = RegExp(
      '^${RegExp.escape(providerName)}_account_[0-9a-f]{64}\\.json\$',
    );
    final dir = quotabotDir('auth');
    for (final entity in dir.listSync(followLinks: false)) {
      final name = entity.uri.pathSegments.last;
      if (!pattern.hasMatch(name)) continue;
      final slot = File(entity.path);
      _withFileLock(slot, () {
        final type = FileSystemEntity.typeSync(
          slot.path,
          followLinks: false,
        );
        if (type == FileSystemEntityType.file) {
          slot.deleteSync();
        } else if (type == FileSystemEntityType.link) {
          Link(slot.path).deleteSync();
        }
      });
    }
  }
}

String _randomSuffix(int byteCount) {
  final random = Random.secure();
  return base64UrlEncode(
    List<int>.generate(byteCount, (_) => random.nextInt(256)),
  ).replaceAll('=', '');
}
