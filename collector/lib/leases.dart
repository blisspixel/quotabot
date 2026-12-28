import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'file_guard.dart';
import 'identifiers.dart';
import 'provider_ids.dart';
import 'storage_keys.dart';
import 'util.dart';

const defaultLeaseSeconds = 120;
const minLeaseSeconds = 15;
const maxLeaseSeconds = 3600;
const defaultLeaseWeightPercent = 15.0;
const minLeaseWeightPercent = 1.0;
const maxLeaseWeightPercent = 50.0;
const maxActiveLeases = 256;
const _maxLedgerBytes = 1024 * 1024;
const leaseStoreAcquisitionTimeout = Duration(seconds: 5);

typedef LeaseIdFactory = String Function();
typedef LeaseWritePhaseObserver = void Function(String phase, File file);

LeaseWritePhaseObserver? _leaseWriteObserverForTesting;

/// Observes lease ledger write phases in tests to inject deterministic crashes
/// around temporary-file creation, flush, and atomic replacement. Release
/// builds reject the override so production callers cannot intercept writes.
void setLeaseWriteObserverForTesting(LeaseWritePhaseObserver? observer) {
  var assertsEnabled = false;
  assert(() {
    assertsEnabled = true;
    return true;
  }());
  if (!assertsEnabled) {
    throw UnsupportedError('lease write observer is unavailable in release');
  }
  _leaseWriteObserverForTesting = observer;
}

Directory leaseDir() => quotabotDir('leases');

String _normalizeIdPart(String value) =>
    value.trim().replaceAll(RegExp(r'[^a-zA-Z0-9._@-]'), '_');

String normalizeLeaseProvider(String value) {
  final normalized =
      canonicalizeProviderId(_normalizeIdPart(value).toLowerCase());
  return normalized.isEmpty ? 'unknown' : normalized;
}

String normalizeLeaseAccount(String? value) {
  final trimmed = (value ?? '').trim();
  if (trimmed.isEmpty) return 'default';
  final clean = StringBuffer();
  for (final rune in trimmed.runes) {
    if (rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f)) continue;
    clean.writeCharCode(rune);
  }
  final normalized = clean.toString();
  return normalized.isEmpty ? 'default' : normalized;
}

String _leaseAccountKey(String? account) =>
    accountIdentityDigest(normalizeLeaseAccount(account));

int normalizeLeaseSeconds(Object? value) {
  final seconds = value is num ? value.round() : defaultLeaseSeconds;
  return seconds.clamp(minLeaseSeconds, maxLeaseSeconds).toInt();
}

double normalizeLeaseWeight(Object? value) {
  final weight = value is num ? value.toDouble() : defaultLeaseWeightPercent;
  return weight.clamp(minLeaseWeightPercent, maxLeaseWeightPercent).toDouble();
}

String? normalizeLeaseText(Object? value, {int maxLength = 120}) {
  if (value is! String) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  return trimmed.length <= maxLength
      ? trimmed
      : trimmed.substring(0, maxLength);
}

final leaseIdPattern = RegExp(r'^[A-Za-z0-9_-]{8,96}$');

bool _leaseTextHasControlCharacters(String value) => value.runes.any(
      (character) =>
          character <= 0x1f || (character >= 0x7f && character <= 0x9f),
    );

int? _exactLeaseInteger(Object? value) {
  if (value is int) return value;
  if (value is num && value.isFinite && value == value.roundToDouble()) {
    return value.round();
  }
  return null;
}

({int? value, String? error}) parseLeaseSeconds(Object? value) {
  if (value == null) return (value: defaultLeaseSeconds, error: null);
  final seconds = _exactLeaseInteger(value);
  if (seconds == null ||
      seconds < minLeaseSeconds ||
      seconds > maxLeaseSeconds) {
    return (
      value: null,
      error:
          'lease_seconds must be between $minLeaseSeconds and $maxLeaseSeconds',
    );
  }
  return (value: seconds, error: null);
}

({double? value, String? error}) parseLeaseWeight(Object? value) {
  if (value == null) return (value: defaultLeaseWeightPercent, error: null);
  final weight = value is num ? value.toDouble() : null;
  if (weight == null ||
      !weight.isFinite ||
      weight < minLeaseWeightPercent ||
      weight > maxLeaseWeightPercent) {
    return (
      value: null,
      error: 'weight_percent must be between '
          '${minLeaseWeightPercent.round()} and ${maxLeaseWeightPercent.round()}',
    );
  }
  return (value: weight, error: null);
}

({String? value, String? error}) parseLeaseClient(Object? value) {
  if (value == null) return (value: null, error: null);
  if (value is! String ||
      value.isEmpty ||
      value != value.trim() ||
      value.length > 120 ||
      _leaseTextHasControlCharacters(value)) {
    return (value: null, error: 'client is invalid');
  }
  return (value: value, error: null);
}

({String? value, String? error}) parseLeaseId(Object? value) {
  if (value == null) {
    return (value: null, error: 'lease_id is required');
  }
  if (value is! String) {
    return (value: null, error: 'lease_id is invalid');
  }
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    return (value: null, error: 'lease_id is required');
  }
  if (value != trimmed || !leaseIdPattern.hasMatch(value)) {
    return (value: null, error: 'lease_id is invalid');
  }
  return (value: value, error: null);
}

class RouteLease {
  final String id;
  final String provider;
  final String account;
  final int createdAt;
  final int expiresAt;
  final double weightPercent;
  final String? client;
  final String? idempotencyKey;

  const RouteLease({
    required this.id,
    required this.provider,
    required this.account,
    required this.createdAt,
    required this.expiresAt,
    required this.weightPercent,
    this.client,
    this.idempotencyKey,
  });

  bool activeAt(int now) => expiresAt > now;

  Map<String, dynamic> toJson() => {
        'id': id,
        'provider': provider,
        'account': account,
        'created_at': createdAt,
        'expires_at': expiresAt,
        'weight_percent': weightPercent,
        if (client != null) 'client': client,
        if (idempotencyKey != null) 'idempotency_key': idempotencyKey,
      };

  factory RouteLease.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final provider = json['provider'];
    final account = json['account'];
    final weight = parseLeaseWeight(json['weight_percent']);
    final client = parseLeaseClient(json['client']);
    final rawIdempotencyKey = json['idempotency_key'];
    final idempotencyKey = parseIdempotencyKey(rawIdempotencyKey);
    final createdAt = _exactLeaseInteger(json['created_at']);
    final expiresAt = _exactLeaseInteger(json['expires_at']);
    // Older ledgers can have short ids. Preserve those without ever
    // truncating two different stored identities to the same value.
    if (id is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,96}$').hasMatch(id) ||
        provider is! String ||
        provider.trim().isEmpty ||
        _leaseTextHasControlCharacters(provider) ||
        account is! String ||
        account.trim().isEmpty ||
        _leaseTextHasControlCharacters(account) ||
        json['weight_percent'] == null ||
        weight.error != null ||
        client.error != null ||
        createdAt == null ||
        createdAt < 0 ||
        expiresAt == null ||
        expiresAt <= createdAt ||
        (rawIdempotencyKey != null && rawIdempotencyKey is! String)) {
      throw const FormatException('invalid lease');
    }
    return RouteLease(
      id: id,
      provider: normalizeLeaseProvider(provider),
      account: normalizeLeaseAccount(account),
      createdAt: createdAt,
      expiresAt: expiresAt,
      weightPercent: weight.value!,
      client: client.value,
      // Older releases accepted shorter retry keys. Preserve their active
      // headroom discount while dropping the unusable retry identity.
      idempotencyKey:
          idempotencyKey.error == null ? idempotencyKey.value : null,
    );
  }
}

/// The active lease set together with whether it is a trusted, complete read.
///
/// A read is [available] when the store could be read in full: either a
/// disabled store (definitively no leases) or a healthy file read. It is
/// unavailable only when a read was attempted and failed, so an empty
/// [activeLeases] must not be mistaken for "no active leases". Routing surfaces
/// publish [available] as `lease_store_available` so a caller can tell a
/// complete empty read from a degraded one.
class RouteLeaseState {
  final List<RouteLease> activeLeases;
  final bool available;
  final String? reason;

  RouteLeaseState.available(List<RouteLease> activeLeases)
      : activeLeases = List.unmodifiable(activeLeases),
        available = true,
        reason = null;

  const RouteLeaseState.unavailable(this.reason)
      : activeLeases = const [],
        available = false;
}

class LeaseTargetDiscount {
  final String provider;
  final String account;
  final double discountPercent;
  final int leases;
  final int? expiresAt;

  const LeaseTargetDiscount({
    required this.provider,
    required this.account,
    required this.discountPercent,
    required this.leases,
    required this.expiresAt,
  });

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'account': account,
        'discount_percent': discountPercent,
        'leases': leases,
        if (expiresAt != null) 'expires_at': expiresAt,
      };
}

class RouteLeaseReservation {
  final bool reserved;
  final bool reused;
  final String reason;
  final RouteLease? lease;
  final List<RouteLease> activeLeases;

  const RouteLeaseReservation({
    required this.reserved,
    required this.reused,
    required this.reason,
    required this.lease,
    required this.activeLeases,
  });
}

class RouteLeaseTarget {
  final String provider;
  final String account;

  const RouteLeaseTarget({
    required this.provider,
    required this.account,
  });
}

class RouteLeaseSelection {
  final RouteLeaseTarget? target;
  final String reason;

  const RouteLeaseSelection.selected(RouteLeaseTarget target)
      : this._(target, 'lease target selected');

  const RouteLeaseSelection.unavailable(String reason) : this._(null, reason);

  const RouteLeaseSelection._(this.target, this.reason);
}

typedef RouteLeaseSelector = RouteLeaseSelection Function(
  List<RouteLease> activeLeases,
);

typedef RouteLeaseReusePredicate = bool Function(RouteLease lease);

class RouteLeaseRelease {
  final bool released;
  final String reason;
  final RouteLease? lease;
  final List<RouteLease> activeLeases;

  const RouteLeaseRelease({
    required this.released,
    required this.reason,
    required this.lease,
    required this.activeLeases,
  });
}

class RouteLeaseRenewal {
  final bool renewed;
  final String reason;
  final RouteLease? lease;
  final List<RouteLease> activeLeases;

  const RouteLeaseRenewal({
    required this.renewed,
    required this.reason,
    required this.lease,
    required this.activeLeases,
  });
}

abstract class RouteLeaseStore {
  /// The active leases, degrading to an empty list on any read failure. Advisory
  /// read-only routing tools use this and must not break on a lock or IO error.
  List<RouteLease> active(int now);

  /// The active leases plus whether that read was trusted and complete. Use this
  /// when a caller must distinguish a genuinely empty store from a degraded read.
  RouteLeaseState activeState(int now);

  /// Selects a target from the latest active leases and creates its lease as
  /// one store transaction. File-backed stores serialize independent processes.
  /// The file store combines an exclusive claim with its native lock so POSIX
  /// isolates and independent processes observe the same transaction boundary.
  /// A matching idempotency key that fails [reuseWhere] is a scope conflict and
  /// is never reassigned.
  RouteLeaseReservation selectAndReserve({
    required RouteLeaseSelector select,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
    RouteLeaseReusePredicate? reuseWhere,
  });

  RouteLeaseReservation reserve({
    required String provider,
    required String account,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
  });

  RouteLeaseRelease release({
    required String leaseId,
    required int now,
  });

  RouteLeaseRenewal renew({
    required String leaseId,
    required int now,
    int leaseSeconds = defaultLeaseSeconds,
  });
}

class NoopRouteLeaseStore implements RouteLeaseStore {
  const NoopRouteLeaseStore();

  @override
  List<RouteLease> active(int now) => const [];

  // A disabled store has definitively no leases, so an empty read is complete
  // and trusted; only a store that tried and failed to read is unavailable.
  @override
  RouteLeaseState activeState(int now) => RouteLeaseState.available(const []);

  @override
  RouteLeaseReservation selectAndReserve({
    required RouteLeaseSelector select,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
    RouteLeaseReusePredicate? reuseWhere,
  }) {
    final invalid = _invalidIdempotencyReservation(idempotencyKey, const []);
    if (invalid != null) return invalid;
    final selection = select(const []);
    if (selection.target == null) {
      return RouteLeaseReservation(
        reserved: false,
        reused: false,
        reason: selection.reason,
        lease: null,
        activeLeases: const [],
      );
    }
    return RouteLeaseReservation(
      reserved: false,
      reused: false,
      reason: 'lease store unavailable',
      lease: null,
      activeLeases: const [],
    );
  }

  @override
  RouteLeaseReservation reserve({
    required String provider,
    required String account,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
  }) {
    final invalid = _invalidIdempotencyReservation(idempotencyKey, const []);
    if (invalid != null) return invalid;
    return RouteLeaseReservation(
      reserved: false,
      reused: false,
      reason: 'lease store unavailable',
      lease: null,
      activeLeases: const [],
    );
  }

  @override
  RouteLeaseRelease release({required String leaseId, required int now}) =>
      RouteLeaseRelease(
        released: false,
        reason: 'lease store unavailable',
        lease: null,
        activeLeases: const [],
      );

  @override
  RouteLeaseRenewal renew({
    required String leaseId,
    required int now,
    int leaseSeconds = defaultLeaseSeconds,
  }) =>
      RouteLeaseRenewal(
        renewed: false,
        reason: 'lease store unavailable',
        lease: null,
        activeLeases: const [],
      );
}

class InMemoryRouteLeaseStore implements RouteLeaseStore {
  final LeaseIdFactory idFactory;
  List<RouteLease> _leases = [];

  InMemoryRouteLeaseStore({LeaseIdFactory? idFactory})
      : idFactory = idFactory ?? randomLeaseId;

  @override
  List<RouteLease> active(int now) {
    _leases = _activeOnly(_leases, now);
    return List.unmodifiable(_leases);
  }

  @override
  RouteLeaseState activeState(int now) =>
      RouteLeaseState.available(active(now));

  @override
  RouteLeaseReservation selectAndReserve({
    required RouteLeaseSelector select,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
    RouteLeaseReusePredicate? reuseWhere,
  }) {
    final invalid = _invalidIdempotencyReservation(idempotencyKey, const []);
    if (invalid != null) return invalid;
    _leases = _activeOnly(_leases, now);
    final reservation = _selectAndReserve(
      active: _leases,
      select: select,
      now: now,
      leaseSeconds: leaseSeconds,
      weightPercent: weightPercent,
      client: client,
      idempotencyKey: idempotencyKey,
      reuseWhere: reuseWhere,
      idFactory: idFactory,
    );
    _leases = List.of(reservation.activeLeases);
    return reservation;
  }

  @override
  RouteLeaseReservation reserve({
    required String provider,
    required String account,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
  }) {
    final invalid = _invalidIdempotencyReservation(idempotencyKey, const []);
    if (invalid != null) return invalid;
    _leases = _activeOnly(_leases, now);
    final request = _leaseFromRequest(
      provider: provider,
      account: account,
      now: now,
      leaseSeconds: leaseSeconds,
      weightPercent: weightPercent,
      client: client,
      idempotencyKey: idempotencyKey,
      idFactory: idFactory,
    );
    final existing = _matchingIdempotencyLease(_leases, request);
    if (existing != null) {
      return RouteLeaseReservation(
        reserved: true,
        reused: true,
        reason: 'existing lease reused',
        lease: existing,
        activeLeases: List.unmodifiable(_leases),
      );
    }
    if (_idempotencyKeyTargetsDifferentLease(_leases, request)) {
      return RouteLeaseReservation(
        reserved: false,
        reused: false,
        reason: 'idempotency key belongs to a different lease target',
        lease: null,
        activeLeases: List.unmodifiable(_leases),
      );
    }
    if (_leases.length >= maxActiveLeases) {
      return RouteLeaseReservation(
        reserved: false,
        reused: false,
        reason: 'too many active leases',
        lease: null,
        activeLeases: List.unmodifiable(_leases),
      );
    }
    final reservation = _appendReservation(_leases, request);
    _leases = List.of(reservation.activeLeases);
    return reservation;
  }

  @override
  RouteLeaseRelease release({required String leaseId, required int now}) {
    _leases = _activeOnly(_leases, now);
    final normalized = leaseId.trim();
    RouteLease? found;
    final kept = <RouteLease>[];
    for (final lease in _leases) {
      if (lease.id == normalized) {
        found = lease;
      } else {
        kept.add(lease);
      }
    }
    _leases = kept;
    return RouteLeaseRelease(
      released: found != null,
      reason: found == null ? 'lease not found' : 'lease released',
      lease: found,
      activeLeases: List.unmodifiable(_leases),
    );
  }

  @override
  RouteLeaseRenewal renew({
    required String leaseId,
    required int now,
    int leaseSeconds = defaultLeaseSeconds,
  }) {
    final parsedId = parseLeaseId(leaseId);
    final parsedSeconds = parseLeaseSeconds(leaseSeconds);
    if (parsedId.error != null || parsedSeconds.error != null) {
      return RouteLeaseRenewal(
        renewed: false,
        reason: parsedId.error ?? parsedSeconds.error!,
        lease: null,
        activeLeases: List.unmodifiable(_leases),
      );
    }
    _leases = _activeOnly(_leases, now);
    final renewal = _renewActiveLease(
      active: _leases,
      leaseId: parsedId.value!,
      now: now,
      leaseSeconds: parsedSeconds.value!,
    );
    _leases = List.of(renewal.activeLeases);
    return renewal;
  }
}

class FileRouteLeaseStore implements RouteLeaseStore {
  final Directory Function() dirFactory;
  final LeaseIdFactory idFactory;

  const FileRouteLeaseStore({
    this.dirFactory = leaseDir,
    this.idFactory = randomLeaseId,
  });

  File _dataFile(Directory dir) => File('${dir.path}/route_leases.json');

  File _lockFile(Directory dir) => File('${dir.path}/route_leases.lock');

  // Publishing uses a same-directory atomic replace, so a read never needs the
  // transaction guard and its platform ACL helpers. It sees either the complete
  // old ledger or the complete new ledger.
  List<RouteLease> _readActive(int now) =>
      _activeOnly(_readLeaseLedger(_dataFile(dirFactory())), now);

  @override
  List<RouteLease> active(int now) {
    // Leases are advisory; a lock or IO failure must never break the read-only
    // routing tools that consult them. Degrade to no active leases.
    try {
      return List.unmodifiable(_readActive(now));
    } catch (_) {
      return const [];
    }
  }

  @override
  RouteLeaseState activeState(int now) {
    // Unlike active(), this distinguishes a genuinely empty ledger from a read
    // that failed, so invalid or unreadable evidence is explicitly unavailable
    // instead of being called an empty active set.
    try {
      return RouteLeaseState.available(_readActive(now));
    } catch (_) {
      return const RouteLeaseState.unavailable('lease store unavailable');
    }
  }

  @override
  RouteLeaseReservation selectAndReserve({
    required RouteLeaseSelector select,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
    RouteLeaseReusePredicate? reuseWhere,
  }) {
    final invalid = _invalidIdempotencyReservation(idempotencyKey, const []);
    if (invalid != null) return invalid;
    try {
      return _withLock((dir) {
        final file = _dataFile(dir);
        final active = _activeOnly(_readLeaseLedger(file), now);
        final reservation = _selectAndReserve(
          active: active,
          select: select,
          now: now,
          leaseSeconds: leaseSeconds,
          weightPercent: weightPercent,
          client: client,
          idempotencyKey: idempotencyKey,
          reuseWhere: reuseWhere,
          idFactory: idFactory,
        );
        _writeUnlocked(file, reservation.activeLeases);
        return reservation;
      });
    } catch (_) {
      return RouteLeaseReservation(
        reserved: false,
        reused: false,
        reason: 'lease store unavailable',
        lease: null,
        activeLeases: const [],
      );
    }
  }

  @override
  RouteLeaseReservation reserve({
    required String provider,
    required String account,
    required int now,
    required int leaseSeconds,
    required double weightPercent,
    String? client,
    String? idempotencyKey,
  }) {
    final invalid = _invalidIdempotencyReservation(idempotencyKey, const []);
    if (invalid != null) return invalid;
    try {
      return _withLock((dir) {
        final file = _dataFile(dir);
        final active = _activeOnly(_readLeaseLedger(file), now);
        final request = _leaseFromRequest(
          provider: provider,
          account: account,
          now: now,
          leaseSeconds: leaseSeconds,
          weightPercent: weightPercent,
          client: client,
          idempotencyKey: idempotencyKey,
          idFactory: idFactory,
        );
        final existing = _matchingIdempotencyLease(active, request);
        if (existing != null) {
          _writeUnlocked(file, active);
          return RouteLeaseReservation(
            reserved: true,
            reused: true,
            reason: 'existing lease reused',
            lease: existing,
            activeLeases: List.unmodifiable(active),
          );
        }
        if (_idempotencyKeyTargetsDifferentLease(active, request)) {
          _writeUnlocked(file, active);
          return RouteLeaseReservation(
            reserved: false,
            reused: false,
            reason: 'idempotency key belongs to a different lease target',
            lease: null,
            activeLeases: List.unmodifiable(active),
          );
        }
        if (active.length >= maxActiveLeases) {
          _writeUnlocked(file, active);
          return RouteLeaseReservation(
            reserved: false,
            reused: false,
            reason: 'too many active leases',
            lease: null,
            activeLeases: List.unmodifiable(active),
          );
        }
        final reservation = _appendReservation(active, request);
        _writeUnlocked(file, reservation.activeLeases);
        return reservation;
      });
    } catch (_) {
      return RouteLeaseReservation(
        reserved: false,
        reused: false,
        reason: 'lease store unavailable',
        lease: null,
        activeLeases: const [],
      );
    }
  }

  @override
  RouteLeaseRelease release({required String leaseId, required int now}) {
    try {
      return _withLock((dir) {
        final file = _dataFile(dir);
        final active = _activeOnly(_readLeaseLedger(file), now);
        final normalized = leaseId.trim();
        RouteLease? found;
        final kept = <RouteLease>[];
        for (final lease in active) {
          if (lease.id == normalized) {
            found = lease;
          } else {
            kept.add(lease);
          }
        }
        _writeUnlocked(file, kept);
        return RouteLeaseRelease(
          released: found != null,
          reason: found == null ? 'lease not found' : 'lease released',
          lease: found,
          activeLeases: List.unmodifiable(kept),
        );
      });
    } catch (_) {
      return RouteLeaseRelease(
        released: false,
        reason: 'lease store unavailable',
        lease: null,
        activeLeases: const [],
      );
    }
  }

  @override
  RouteLeaseRenewal renew({
    required String leaseId,
    required int now,
    int leaseSeconds = defaultLeaseSeconds,
  }) {
    final parsedId = parseLeaseId(leaseId);
    final parsedSeconds = parseLeaseSeconds(leaseSeconds);
    if (parsedId.error != null || parsedSeconds.error != null) {
      return RouteLeaseRenewal(
        renewed: false,
        reason: parsedId.error ?? parsedSeconds.error!,
        lease: null,
        activeLeases: const [],
      );
    }
    try {
      return _withLock((dir) {
        final file = _dataFile(dir);
        final active = _activeOnly(_readLeaseLedger(file), now);
        final renewal = _renewActiveLease(
          active: active,
          leaseId: parsedId.value!,
          now: now,
          leaseSeconds: parsedSeconds.value!,
        );
        _writeUnlocked(file, renewal.activeLeases);
        return renewal;
      });
    } catch (_) {
      return RouteLeaseRenewal(
        renewed: false,
        reason: 'lease store unavailable',
        lease: null,
        activeLeases: const [],
      );
    }
  }

  T _withLock<T>(T Function(Directory dir) run) {
    final dir = dirFactory();
    restrictOwnerOnlyDirectory(dir);
    final lockFile = _lockFile(dir);
    if (!lockFile.existsSync()) {
      try {
        lockFile.createSync(recursive: true, exclusive: true);
      } on FileSystemException {
        if (!lockFile.existsSync()) rethrow;
      }
    }
    if (FileSystemEntity.typeSync(lockFile.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('invalid lease lock file', lockFile.path);
    }
    restrictOwnerOnlyFile(lockFile);
    final guard = acquireInterprocessFileGuardSync(
      lockFile,
      hardenClaim: restrictOwnerOnlyFile,
      acquisitionTimeout: leaseStoreAcquisitionTimeout,
    );
    try {
      return run(dir);
    } finally {
      guard.release();
    }
  }
}

List<RouteLease> _readLeaseLedger(File file) {
  final type = FileSystemEntity.typeSync(file.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return [];
  if (type != FileSystemEntityType.file) {
    throw FileSystemException('invalid lease ledger', file.path);
  }
  final raw = readBoundedLocalFile(file, maxBytes: _maxLedgerBytes);
  if (raw == null) {
    throw FileSystemException('oversized lease ledger', file.path);
  }
  final decoded = jsonDecode(raw);
  if (decoded is! List<Object?> || decoded.length > maxActiveLeases) {
    throw const FormatException('invalid lease ledger size or shape');
  }
  final leases = <RouteLease>[];
  final ids = <String>{};
  final keys = <String>{};
  for (final entry in decoded) {
    if (entry is! Map<String, dynamic>) {
      throw const FormatException('invalid lease ledger row');
    }
    final lease = RouteLease.fromJson(entry);
    final key = lease.idempotencyKey;
    if (!ids.add(lease.id) || (key != null && !keys.add(key))) {
      throw const FormatException('ambiguous lease ownership');
    }
    leases.add(lease);
  }
  return leases;
}

void _writeUnlocked(File file, List<RouteLease> leases) {
  final rows = leases.map((lease) => lease.toJson()).toList();
  // A successful transaction must always publish a readable next state.
  for (final row in rows) {
    RouteLease.fromJson(row);
  }
  final bytes = utf8.encode(jsonEncode(rows));
  if (bytes.length > _maxLedgerBytes) {
    throw const FormatException('oversized lease ledger');
  }
  final tmp = _createLeaseTemporaryFile(file);
  try {
    restrictOwnerOnlyFile(tmp);
    _leaseWriteObserverForTesting?.call('before_write', tmp);
    tmp.writeAsBytesSync(bytes, flush: true);
    _leaseWriteObserverForTesting?.call('before_replace', tmp);
    tmp.renameSync(file.path);
    _leaseWriteObserverForTesting?.call('after_replace', file);
  } finally {
    try {
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
  }
}

File _createLeaseTemporaryFile(File target) {
  for (var attempt = 0; attempt < 16; attempt++) {
    final temporary = File('${target.path}.$pid.${randomLeaseId()}.tmp');
    try {
      temporary.createSync(exclusive: true);
      return temporary;
    } on FileSystemException {
      if (!temporary.existsSync()) rethrow;
    }
  }
  throw FileSystemException(
    'could not create lease temporary file',
    target.path,
  );
}

List<RouteLease> _activeOnly(List<RouteLease> leases, int now) =>
    leases.where((lease) => lease.activeAt(now)).toList()
      ..sort((a, b) => a.expiresAt.compareTo(b.expiresAt));

RouteLeaseRenewal _renewActiveLease({
  required List<RouteLease> active,
  required String leaseId,
  required int now,
  required int leaseSeconds,
}) {
  RouteLease? renewedLease;
  final next = <RouteLease>[];
  for (final lease in active) {
    if (lease.id == leaseId) {
      renewedLease = RouteLease(
        id: lease.id,
        provider: lease.provider,
        account: lease.account,
        createdAt: lease.createdAt,
        expiresAt: now + leaseSeconds,
        weightPercent: lease.weightPercent,
        client: lease.client,
        idempotencyKey: lease.idempotencyKey,
      );
      next.add(renewedLease);
    } else {
      next.add(lease);
    }
  }
  if (renewedLease == null) {
    return RouteLeaseRenewal(
      renewed: false,
      reason: 'lease not found',
      lease: null,
      activeLeases: List.unmodifiable(active),
    );
  }
  next.sort((a, b) => a.expiresAt.compareTo(b.expiresAt));
  return RouteLeaseRenewal(
    renewed: true,
    reason: 'lease renewed',
    lease: renewedLease,
    activeLeases: List.unmodifiable(next),
  );
}

RouteLeaseReservation _selectAndReserve({
  required List<RouteLease> active,
  required RouteLeaseSelector select,
  required int now,
  required int leaseSeconds,
  required double weightPercent,
  required LeaseIdFactory idFactory,
  String? client,
  String? idempotencyKey,
  RouteLeaseReusePredicate? reuseWhere,
}) {
  final parsedKey = parseIdempotencyKey(idempotencyKey);
  if (parsedKey.error != null) {
    return _invalidIdempotencyReservation(idempotencyKey, active)!;
  }
  final normalizedKey = parsedKey.value;
  if (normalizedKey != null) {
    var conflictsWithScope = false;
    for (final lease in active) {
      if (lease.idempotencyKey == normalizedKey) {
        if (reuseWhere != null && !reuseWhere(lease)) {
          conflictsWithScope = true;
          continue;
        }
        return RouteLeaseReservation(
          reserved: true,
          reused: true,
          reason: 'reused the active lease for this idempotency key',
          lease: lease,
          activeLeases: List.unmodifiable(active),
        );
      }
    }
    if (conflictsWithScope) {
      return RouteLeaseReservation(
        reserved: false,
        reused: false,
        reason: 'idempotency key belongs to a lease outside this request',
        lease: null,
        activeLeases: List.unmodifiable(active),
      );
    }
  }
  final selection = select(List.unmodifiable(active));
  final target = selection.target;
  if (target == null) {
    return RouteLeaseReservation(
      reserved: false,
      reused: false,
      reason: selection.reason,
      lease: null,
      activeLeases: List.unmodifiable(active),
    );
  }
  if (active.length >= maxActiveLeases) {
    return RouteLeaseReservation(
      reserved: false,
      reused: false,
      reason: 'too many active leases',
      lease: null,
      activeLeases: List.unmodifiable(active),
    );
  }
  final request = _leaseFromRequest(
    provider: target.provider,
    account: target.account,
    now: now,
    leaseSeconds: leaseSeconds,
    weightPercent: weightPercent,
    client: client,
    idempotencyKey: normalizedKey,
    idFactory: idFactory,
  );
  return _appendReservation(active, request);
}

RouteLeaseReservation _appendReservation(
    List<RouteLease> active, RouteLease request) {
  if (active.any((lease) => lease.id == request.id)) {
    return RouteLeaseReservation(
      reserved: false,
      reused: false,
      reason: 'lease id already in use',
      lease: null,
      activeLeases: List.unmodifiable(active),
    );
  }
  return RouteLeaseReservation(
    reserved: true,
    reused: false,
    reason: 'lease reserved',
    lease: request,
    activeLeases: List.unmodifiable([...active, request]),
  );
}

RouteLease _leaseFromRequest({
  required String provider,
  required String account,
  required int now,
  required int leaseSeconds,
  required double weightPercent,
  required LeaseIdFactory idFactory,
  String? client,
  String? idempotencyKey,
}) {
  final parsedKey = parseIdempotencyKey(idempotencyKey);
  if (parsedKey.error != null) {
    throw ArgumentError.value(
        idempotencyKey, 'idempotencyKey', parsedKey.error);
  }
  final seconds = normalizeLeaseSeconds(leaseSeconds);
  return RouteLease(
    id: idFactory(),
    provider: normalizeLeaseProvider(provider),
    account: normalizeLeaseAccount(account),
    createdAt: now,
    expiresAt: now + seconds,
    weightPercent: normalizeLeaseWeight(weightPercent),
    client: normalizeLeaseText(client),
    idempotencyKey: parsedKey.value,
  );
}

RouteLeaseReservation? _invalidIdempotencyReservation(
  Object? idempotencyKey,
  List<RouteLease> active,
) {
  final parsed = parseIdempotencyKey(idempotencyKey);
  if (parsed.error == null) return null;
  return RouteLeaseReservation(
    reserved: false,
    reused: false,
    reason: parsed.error!,
    lease: null,
    activeLeases: List.unmodifiable(active),
  );
}

RouteLease? _matchingIdempotencyLease(
  List<RouteLease> active,
  RouteLease request,
) {
  final key = request.idempotencyKey;
  if (key == null) return null;
  for (final lease in active) {
    if (lease.idempotencyKey == key &&
        lease.provider == request.provider &&
        lease.account == request.account) {
      return lease;
    }
  }
  return null;
}

bool _idempotencyKeyTargetsDifferentLease(
  List<RouteLease> active,
  RouteLease request,
) {
  final key = request.idempotencyKey;
  if (key == null) return false;
  return active.any(
    (lease) =>
        lease.idempotencyKey == key &&
        (lease.provider != request.provider ||
            lease.account != request.account),
  );
}

List<LeaseTargetDiscount> leaseDiscounts(Iterable<RouteLease> leases) {
  final grouped = <String, List<RouteLease>>{};
  for (final lease in leases) {
    final key = '${lease.provider}\u0000${_leaseAccountKey(lease.account)}';
    grouped.putIfAbsent(key, () => []).add(lease);
  }
  final out = <LeaseTargetDiscount>[];
  for (final leasesForTarget in grouped.values) {
    final first = leasesForTarget.first;
    final total = leasesForTarget
        .fold<double>(0, (sum, lease) => sum + lease.weightPercent)
        .clamp(0.0, 100.0)
        .toDouble();
    final expiresAt = leasesForTarget
        .map((lease) => lease.expiresAt)
        .reduce((a, b) => a < b ? a : b);
    out.add(LeaseTargetDiscount(
      provider: first.provider,
      account: first.account,
      discountPercent: total,
      leases: leasesForTarget.length,
      expiresAt: expiresAt,
    ));
  }
  out.sort((a, b) {
    final byProvider = a.provider.compareTo(b.provider);
    return byProvider != 0 ? byProvider : a.account.compareTo(b.account);
  });
  return out;
}

double leaseDiscountFor(
  Iterable<RouteLease> leases,
  String provider,
  String account,
) {
  final normalizedProvider = normalizeLeaseProvider(provider);
  final accountKey = _leaseAccountKey(account);
  return leases
      .where((lease) =>
          lease.provider == normalizedProvider &&
          _leaseAccountKey(lease.account) == accountKey)
      .fold<double>(0, (sum, lease) => sum + lease.weightPercent)
      .clamp(0.0, 100.0)
      .toDouble();
}

String randomLeaseId() {
  final random = Random.secure();
  final bytes = List<int>.generate(18, (_) => random.nextInt(256));
  return base64UrlEncode(bytes).replaceAll('=', '');
}
