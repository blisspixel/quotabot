import 'dart:async';

enum SnapshotAnswerSource {
  live('live'),
  partial('partial'),
  cache('cache');

  final String wireName;
  const SnapshotAnswerSource(this.wireName);
}

class BoundedSnapshotProgress<T extends Object> {
  final T partial;
  final List<String> refreshing;

  const BoundedSnapshotProgress({
    required this.partial,
    required this.refreshing,
  });
}

class ExpiringIncrementalLoad<T extends Object> {
  final Future<T> future;
  final BoundedSnapshotProgress<T> Function() progress;

  const ExpiringIncrementalLoad({
    required this.future,
    required this.progress,
  });
}

class BoundedSnapshotRead<T extends Object> {
  final T value;
  final SnapshotAnswerSource answeredFrom;
  final List<String> refreshingProviders;
  final int? snapshotAsOf;
  final bool timedOut;

  const BoundedSnapshotRead({
    required this.value,
    required this.answeredFrom,
    this.refreshingProviders = const [],
    this.snapshotAsOf,
    this.timedOut = false,
  });
}

/// A short-lived cache that shares one in-progress load across concurrent
/// callers. Failed loads are never cached and always clear the in-flight slot.
class ExpiringSingleFlight<T extends Object> {
  final Future<T> Function() _load;
  final ExpiringIncrementalLoad<T> Function()? _loadIncremental;
  final int Function() _now;
  final int ttlSeconds;

  T? _value;
  int? _cachedAt;
  Future<T>? _inFlight;
  BoundedSnapshotProgress<T> Function()? _inFlightProgress;
  bool _admitting = true;

  ExpiringSingleFlight({
    required Future<T> Function() load,
    ExpiringIncrementalLoad<T> Function()? loadIncremental,
    required int Function() now,
    this.ttlSeconds = 5,
  })  : _load = load,
        _loadIncremental = loadIncremental,
        _now = now {
    if (ttlSeconds <= 0) {
      throw ArgumentError.value(ttlSeconds, 'ttlSeconds', 'must be positive');
    }
  }

  T? get value => _value;
  int? get cachedAt => _cachedAt;
  bool get isAdmitting => _admitting;

  /// Stops starting new loads. In-flight readers still join the active load,
  /// and a cached value is returned even after its TTL so shutdown cannot
  /// launch another collect.
  void stopAdmitting() {
    _admitting = false;
  }

  /// Waits for the current load, if any. Errors stay with the original reader.
  Future<void> settle() async {
    final active = _inFlight;
    if (active == null) return;
    await active.then<void>((_) {}, onError: (Object _, StackTrace __) {});
  }

  T? _freshValue() {
    final currentValue = _value;
    final captured = _cachedAt;
    if (currentValue != null && captured != null) {
      final age = _now() - captured;
      if (age >= 0 && age < ttlSeconds) return currentValue;
    }
    return null;
  }

  Future<T> _startInFlight() {
    final active = _inFlight;
    if (active != null) return active;
    BoundedSnapshotProgress<T> Function()? progress;
    late final Future<T> tracked;
    tracked = Future<T>.sync(() {
      final incremental = _loadIncremental?.call();
      if (incremental != null) {
        progress = incremental.progress;
        return incremental.future;
      }
      return _load();
    }).then((next) {
      _value = next;
      _cachedAt = _now();
      return next;
    }).whenComplete(() {
      if (identical(_inFlight, tracked)) {
        _inFlight = null;
        _inFlightProgress = null;
      }
    });
    // Observe background completion safely so a late failure after every
    // bounded caller timed out cannot raise an unhandled async error.
    unawaited(
      tracked.then<void>((_) {}, onError: (Object _, StackTrace __) {}),
    );
    _inFlight = tracked;
    _inFlightProgress = progress;
    return tracked;
  }

  Future<T> read() {
    final fresh = _freshValue();
    if (fresh != null) return Future.value(fresh);
    final active = _inFlight;
    if (active != null) return active;
    if (!_admitting) {
      final fallback = _value;
      if (fallback != null) return Future.value(fallback);
      throw StateError('snapshot admissions have stopped');
    }
    return _startInFlight();
  }

  Future<BoundedSnapshotRead<T>> readBounded({
    required Duration deadline,
    required T emptyFallback,
    List<String> defaultRefreshingProviders = const [],
  }) {
    if (deadline.inMicroseconds <= 0) {
      throw ArgumentError.value(deadline, 'deadline', 'must be positive');
    }
    final fresh = _freshValue();
    if (fresh != null) {
      return Future.value(
        BoundedSnapshotRead<T>(
          value: fresh,
          answeredFrom: SnapshotAnswerSource.cache,
          snapshotAsOf: _cachedAt,
        ),
      );
    }
    final existing = _inFlight;
    if (existing == null && !_admitting) {
      final fallback = _value;
      if (fallback != null) {
        return Future.value(
          BoundedSnapshotRead<T>(
            value: fallback,
            answeredFrom: SnapshotAnswerSource.cache,
            snapshotAsOf: _cachedAt,
          ),
        );
      }
      throw StateError('snapshot admissions have stopped');
    }
    final active = existing ?? _startInFlight();
    final progressReader = _inFlightProgress;
    final completer = Completer<BoundedSnapshotRead<T>>();
    late final Timer timer;
    timer = Timer(deadline, () {
      if (completer.isCompleted) return;
      final progress = progressReader?.call();
      final partial = progress?.partial;
      final hasPartial =
          partial != null && (partial is! List || partial.isNotEmpty);
      final refreshing = progress?.refreshing ??
          List<String>.unmodifiable(defaultRefreshingProviders);
      completer.complete(
        BoundedSnapshotRead<T>(
          value: hasPartial ? partial : (_value ?? emptyFallback),
          answeredFrom: hasPartial
              ? SnapshotAnswerSource.partial
              : SnapshotAnswerSource.cache,
          refreshingProviders: refreshing,
          snapshotAsOf: _cachedAt,
          timedOut: true,
        ),
      );
    });
    active.then(
      (next) {
        timer.cancel();
        if (!completer.isCompleted) {
          completer.complete(
            BoundedSnapshotRead<T>(
              value: next,
              answeredFrom: SnapshotAnswerSource.live,
              snapshotAsOf: _cachedAt ?? _now(),
            ),
          );
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        timer.cancel();
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );
    return completer.future;
  }
}
