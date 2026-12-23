import 'analysis.dart';
import 'cache.dart';
import 'collector.dart'
    show IncrementalQuotaCollection, collectAll, startIncrementalCollection;
import 'drift.dart';
import 'expiring_single_flight.dart';
import 'models.dart' show ProviderQuota;
import 'provider_id_migration.dart';
import 'util.dart';

const int defaultBoundedSnapshotMaxAgeSeconds = 300;
const int kMinDeadlineMs = 100;
const int kMaxDeadlineMs = 30000;

class CachedQuotaSnapshot {
  final List<ProviderQuota> providers;
  final int? asOf;
  final String source;

  const CachedQuotaSnapshot({
    required this.providers,
    required this.asOf,
    required this.source,
  });

  const CachedQuotaSnapshot.empty()
      : providers = const [],
        asOf = null,
        source = 'empty';
}

typedef CachedSnapshotProvider = Future<CachedQuotaSnapshot> Function();

Future<CachedQuotaSnapshot> emptyCachedSnapshot() async =>
    const CachedQuotaSnapshot.empty();

class BoundedQuotaSnapshot {
  final List<ProviderQuota> providers;
  final SnapshotAnswerSource answeredFrom;
  final List<String> refreshingProviders;
  final int? snapshotAsOf;
  final int? snapshotAgeSeconds;
  final bool snapshotStale;
  final String snapshotStaleScope;

  const BoundedQuotaSnapshot({
    required this.providers,
    required this.answeredFrom,
    this.refreshingProviders = const [],
    this.snapshotAsOf,
    this.snapshotAgeSeconds,
    this.snapshotStale = false,
    this.snapshotStaleScope = RouteSnapshotReceipt.staleScope,
  });
}

typedef BoundedSnapshotProvider = Future<BoundedQuotaSnapshot> Function(
  Duration deadline, {
  int maxAgeSeconds,
});

int? newestSnapshotAsOf(Iterable<ProviderQuota> providers) {
  int? newest;
  for (final provider in providers) {
    if (provider.asOf <= 0) continue;
    newest = newest == null || provider.asOf > newest ? provider.asOf : newest;
  }
  return newest;
}

int? oldestPositiveSnapshotAsOf(Iterable<ProviderQuota> providers) {
  int? oldest;
  for (final provider in providers) {
    if (provider.asOf <= 0) continue;
    oldest = oldest == null || provider.asOf < oldest ? provider.asOf : oldest;
  }
  return oldest;
}

ProviderQuota cacheOnlyProvider(
  ProviderQuota provider,
  int now,
  int maxAgeSeconds,
) {
  if (provider.stale) return provider;
  final reason = provider.asOf <= 0
      ? 'cached quota has no valid capture time'
      : provider.asOf > now + kQuotaEvidenceClockSkewSeconds
          ? 'cached quota capture time is materially in the future'
          : now - provider.asOf > maxAgeSeconds
              ? 'cached quota exceeds requested max age'
              : hasExpiredQuotaWindowAt(provider, now)
                  ? 'cached quota crossed a reset without a new quota window'
                  : hasImplausibleFutureQuotaWindowAt(provider, now)
                      ? 'cached quota reset is implausibly far in the future'
                      : null;
  return reason == null ? provider : provider.asStale(reason);
}

bool isSnapshotStaleAt(
  List<ProviderQuota> providers,
  int? asOf,
  int? ageSeconds,
  int now,
  int maxAgeSeconds,
) {
  return providers.isEmpty ||
      asOf == null ||
      asOf > now + kQuotaEvidenceClockSkewSeconds ||
      (ageSeconds != null && ageSeconds > maxAgeSeconds) ||
      providers.any((provider) =>
          provider.stale ||
          provider.asOf <= 0 ||
          hasExpiredQuotaWindowAt(provider, now) ||
          hasImplausibleFutureQuotaWindowAt(provider, now) ||
          provider.modelQuotas.any(
              (quota) => quota.resetsAt != null && quota.resetsAt! <= now));
}

({int? deadlineMs, String? error}) parseDeadlineMs(Object? raw) {
  if (raw == null) return (deadlineMs: null, error: null);
  if (raw is bool) {
    return (
      deadlineMs: null,
      error:
          'deadline_ms must be an integer between $kMinDeadlineMs and $kMaxDeadlineMs',
    );
  }
  final doubleValue = raw is num ? raw.toDouble() : null;
  final parsed = doubleValue == null ||
          !doubleValue.isFinite ||
          doubleValue != doubleValue.truncateToDouble()
      ? null
      : doubleValue.toInt();
  if (parsed == null || parsed < kMinDeadlineMs || parsed > kMaxDeadlineMs) {
    return (
      deadlineMs: null,
      error:
          'deadline_ms must be an integer between $kMinDeadlineMs and $kMaxDeadlineMs',
    );
  }
  return (deadlineMs: parsed, error: null);
}

ExpiringSingleFlight<List<ProviderQuota>> createQuotaSnapshotSingleFlight(
  Future<List<ProviderQuota>> Function() snapshotSource, {
  IncrementalQuotaCollection Function()? incrementalSource,
  int Function() now = nowEpoch,
  int ttlSeconds = 5,
}) {
  final effectiveIncremental = incrementalSource ??
      (identical(snapshotSource, collectAll)
          ? startIncrementalCollection
          : null);
  return ExpiringSingleFlight<List<ProviderQuota>>(
    load: snapshotSource,
    loadIncremental: effectiveIncremental == null
        ? null
        : () {
            final started = effectiveIncremental();
            return ExpiringIncrementalLoad<List<ProviderQuota>>(
              future: started.future,
              progress: () {
                final snapshot = started.currentProgress();
                return BoundedSnapshotProgress<List<ProviderQuota>>(
                  partial: snapshot.partialProviders,
                  refreshing: snapshot.refreshingProviders,
                );
              },
            );
          },
    now: now,
    ttlSeconds: ttlSeconds,
  );
}

CachedSnapshotProvider diskOrMemoryCachedSnapshotProvider(
  ExpiringSingleFlight<List<ProviderQuota>> singleFlight,
) {
  return () async {
    final current = singleFlight.value;
    if (current != null) {
      return CachedQuotaSnapshot(
        providers: current,
        asOf: singleFlight.cachedAt,
        source: 'memory',
      );
    }
    await coordinateProviderIdCacheMigration();
    final disk = loadCachedSnapshots();
    return CachedQuotaSnapshot(
      providers: disk,
      asOf: newestSnapshotAsOf(disk),
      source: disk.isEmpty ? 'empty' : 'disk',
    );
  };
}

Future<BoundedQuotaSnapshot> resolveBoundedQuotaSnapshot({
  required ExpiringSingleFlight<List<ProviderQuota>> singleFlight,
  required CachedSnapshotProvider cachedSnapshot,
  required int Function() now,
  required Duration deadline,
  int maxAgeSeconds = defaultBoundedSnapshotMaxAgeSeconds,
  List<String> defaultRefreshingProviders = const [],
}) async {
  final read = await singleFlight.readBounded(
    deadline: deadline,
    emptyFallback: const <ProviderQuota>[],
    defaultRefreshingProviders: defaultRefreshingProviders,
  );
  final currentEpoch = now();
  if (!read.timedOut) {
    final providers = read.answeredFrom == SnapshotAnswerSource.cache
        ? read.value
            .map((p) => cacheOnlyProvider(p, currentEpoch, maxAgeSeconds))
            .toList(growable: false)
        : List<ProviderQuota>.unmodifiable(read.value);
    final asOf = read.snapshotAsOf ?? oldestPositiveSnapshotAsOf(providers);
    final ageSeconds =
        asOf == null ? null : (currentEpoch - asOf).clamp(0, 1 << 31).toInt();
    final stale = isSnapshotStaleAt(
      providers,
      asOf,
      ageSeconds,
      currentEpoch,
      maxAgeSeconds,
    );
    return BoundedQuotaSnapshot(
      providers: providers,
      answeredFrom: read.answeredFrom,
      refreshingProviders: const [],
      snapshotAsOf: asOf,
      snapshotAgeSeconds: ageSeconds,
      snapshotStale: stale,
    );
  }

  final cached = await cachedSnapshot();
  final settled = read.value;
  if (settled.isEmpty) {
    final providers = cached.providers
        .map((p) => cacheOnlyProvider(p, currentEpoch, maxAgeSeconds))
        .toList(growable: false);
    final asOf = cached.asOf;
    final ageSeconds =
        asOf == null ? null : (currentEpoch - asOf).clamp(0, 1 << 31).toInt();
    final stale = isSnapshotStaleAt(
      providers,
      asOf,
      ageSeconds,
      currentEpoch,
      maxAgeSeconds,
    );
    return BoundedQuotaSnapshot(
      providers: providers,
      answeredFrom: SnapshotAnswerSource.cache,
      refreshingProviders: read.refreshingProviders,
      snapshotAsOf: asOf,
      snapshotAgeSeconds: ageSeconds,
      snapshotStale: stale,
    );
  }

  final settledProviderIds = {for (final quota in settled) quota.provider};
  final fallbackRows = [
    for (final quota in cached.providers)
      if (!settledProviderIds.contains(quota.provider))
        cacheOnlyProvider(quota, currentEpoch, maxAgeSeconds),
  ];
  final merged = List<ProviderQuota>.unmodifiable([
    ...settled,
    ...fallbackRows,
  ]);
  final asOf = fallbackRows.isNotEmpty
      ? (oldestPositiveSnapshotAsOf(fallbackRows) ?? cached.asOf)
      : oldestPositiveSnapshotAsOf(merged);
  final ageSeconds =
      asOf == null ? null : (currentEpoch - asOf).clamp(0, 1 << 31).toInt();
  final stale = isSnapshotStaleAt(
    merged,
    asOf,
    ageSeconds,
    currentEpoch,
    maxAgeSeconds,
  );
  return BoundedQuotaSnapshot(
    providers: merged,
    answeredFrom: SnapshotAnswerSource.partial,
    refreshingProviders: read.refreshingProviders,
    snapshotAsOf: asOf,
    snapshotAgeSeconds: ageSeconds,
    snapshotStale: stale,
  );
}
