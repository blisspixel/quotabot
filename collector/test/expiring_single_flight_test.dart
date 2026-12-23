import 'dart:async';

import 'package:quotabot_collector/expiring_single_flight.dart';
import 'package:test/test.dart';

void main() {
  test('shares one in-progress load across concurrent readers', () async {
    final release = Completer<int>();
    var loads = 0;
    final cache = ExpiringSingleFlight<int>(
      load: () {
        loads++;
        return release.future;
      },
      now: () => 100,
    );

    final reads = List.generate(8, (_) => cache.read());
    expect(loads, 1);
    release.complete(42);

    expect(await Future.wait(reads), everyElement(42));
    expect(loads, 1);
    expect(cache.value, 42);
    expect(cache.cachedAt, 100);
  });

  test('reuses a fresh value and refreshes it after expiry', () async {
    var now = 100;
    var loads = 0;
    final cache = ExpiringSingleFlight<int>(
      load: () async => ++loads,
      now: () => now,
    );

    expect(await cache.read(), 1);
    now = 104;
    expect(await cache.read(), 1);
    now = 105;
    expect(await cache.read(), 2);
  });

  test('does not cache failures and permits a later retry', () async {
    var loads = 0;
    final cache = ExpiringSingleFlight<int>(
      load: () async {
        loads++;
        if (loads == 1) throw StateError('first load failed');
        return 7;
      },
      now: () => 100,
    );

    await expectLater(cache.read(), throwsStateError);
    expect(cache.value, isNull);
    expect(cache.cachedAt, isNull);
    expect(await cache.read(), 7);
    expect(loads, 2);
  });

  test('clears the in-flight slot after a synchronous loader failure',
      () async {
    var loads = 0;
    final cache = ExpiringSingleFlight<int>(
      load: () {
        loads++;
        if (loads == 1) throw StateError('synchronous failure');
        return Future.value(9);
      },
      now: () => 100,
    );

    await expectLater(cache.read(), throwsStateError);
    expect(await cache.read(), 9);
    expect(loads, 2);
  });

  test('rejects a non-positive cache lifetime', () {
    expect(
      () => ExpiringSingleFlight<int>(
        load: () async => 1,
        now: () => 100,
        ttlSeconds: 0,
      ),
      throwsArgumentError,
    );
  });

  test('stopAdmitting joins the in-flight load and starts no new one',
      () async {
    final release = Completer<int>();
    var loads = 0;
    final cache = ExpiringSingleFlight<int>(
      load: () {
        loads++;
        return release.future;
      },
      now: () => 100,
    );

    final first = cache.read();
    cache.stopAdmitting();
    expect(cache.isAdmitting, isFalse);
    final joined = cache.read();
    expect(loads, 1);
    release.complete(4);
    expect(await first, 4);
    expect(await joined, 4);
    expect(loads, 1);
  });

  test('stopAdmitting returns a cached value instead of refreshing it',
      () async {
    var now = 100;
    var loads = 0;
    final cache = ExpiringSingleFlight<int>(
      load: () async => ++loads,
      now: () => now,
    );

    expect(await cache.read(), 1);
    cache.stopAdmitting();
    now = 200;
    expect(await cache.read(), 1);
    expect(loads, 1);
  });

  test('stopAdmitting with no cache and no in-flight load rejects readers',
      () async {
    final cache = ExpiringSingleFlight<int>(
      load: () async => 1,
      now: () => 100,
    );
    cache.stopAdmitting();
    expect(() => cache.read(), throwsStateError);
  });

  test('settle waits for the in-flight load and ignores its error', () async {
    final release = Completer<int>();
    final cache = ExpiringSingleFlight<int>(
      load: () => release.future,
      now: () => 100,
    );

    final read = cache.read();
    var settled = false;
    final waiting = cache.settle().then((_) => settled = true);
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    release.completeError(StateError('load failed'));
    await waiting;
    expect(settled, isTrue);
    await expectLater(read, throwsStateError);
  });

  group('readBounded', () {
    test('returns live result cleanly before deadline', () async {
      final cache = ExpiringSingleFlight<int>(
        load: () async => 21,
        now: () => 100,
      );
      final res = await cache.readBounded(
        deadline: const Duration(milliseconds: 500),
        emptyFallback: 0,
      );
      expect(res.timedOut, isFalse);
      expect(res.answeredFrom, SnapshotAnswerSource.live);
      expect(res.value, 21);
      expect(res.refreshingProviders, isEmpty);
      expect(res.snapshotAsOf, 100);
    });

    test('returns fresh TTL cache immediately without reloading', () async {
      var now = 100;
      var loads = 0;
      final cache = ExpiringSingleFlight<int>(
        load: () async => ++loads,
        now: () => now,
      );
      expect(await cache.read(), 1);
      now = 104;
      final res = await cache.readBounded(
        deadline: const Duration(milliseconds: 100),
        emptyFallback: 0,
      );
      expect(res.timedOut, isFalse);
      expect(res.answeredFrom, SnapshotAnswerSource.cache);
      expect(res.value, 1);
      expect(loads, 1);
    });

    test(
        'returns partial or cache on timeout, coalesces 100 callers, and updates cache when background completes',
        () async {
      var now = 100;
      var loads = 0;
      final gate = Completer<List<String>>();
      var settledSoFar = <String>[];
      var pending = <String>['slow', 'fast'];
      final cache = ExpiringSingleFlight<List<String>>(
        load: () async => throw StateError('unused'),
        loadIncremental: () {
          loads++;
          settledSoFar = ['fast'];
          pending = ['slow'];
          return ExpiringIncrementalLoad<List<String>>(
            future: gate.future,
            progress: () => BoundedSnapshotProgress<List<String>>(
              partial: settledSoFar,
              refreshing: pending,
            ),
          );
        },
        now: () => now,
      );

      final first = await cache.readBounded(
        deadline: const Duration(milliseconds: 100),
        emptyFallback: const [],
      );
      expect(first.timedOut, isTrue);
      expect(first.answeredFrom, SnapshotAnswerSource.partial);
      expect(first.value, ['fast']);
      expect(first.refreshingProviders, ['slow']);
      expect(loads, 1);

      // 100 back-to-back bounded calls join the same background load without
      // triggering any additional metadata calls.
      final burst = await Future.wait([
        for (var i = 0; i < 99; i++)
          cache.readBounded(
            deadline: const Duration(milliseconds: 100),
            emptyFallback: const [],
          ),
      ]);
      expect(loads, 1);
      expect(
        burst.every((r) =>
            r.timedOut && r.answeredFrom == SnapshotAnswerSource.partial),
        isTrue,
      );

      gate.complete(const ['fast', 'slow']);
      await cache.settle();
      expect(cache.value, ['fast', 'slow']);

      final after = await cache.readBounded(
        deadline: const Duration(milliseconds: 100),
        emptyFallback: const [],
      );
      expect(after.timedOut, isFalse);
      expect(after.answeredFrom, SnapshotAnswerSource.cache);
      expect(after.value, ['fast', 'slow']);
      expect(loads, 1);
    });

    test(
        'late failure after bounded timeout clears slot cleanly without unhandled async error',
        () async {
      final gate = Completer<int>();
      var loads = 0;
      final cache = ExpiringSingleFlight<int>(
        load: () {
          loads++;
          return loads == 1 ? gate.future : Future.value(99);
        },
        now: () => 200,
      );

      final first = await cache.readBounded(
        deadline: const Duration(milliseconds: 100),
        emptyFallback: -1,
      );
      expect(first.timedOut, isTrue);
      expect(first.answeredFrom, SnapshotAnswerSource.cache);
      expect(first.value, -1);

      gate.completeError(StateError('background failure'));
      await cache.settle();
      expect(cache.value, isNull);

      final recovered = await cache.readBounded(
        deadline: const Duration(milliseconds: 500),
        emptyFallback: -1,
      );
      expect(recovered.value, 99);
      expect(loads, 2);
    });

    test('stopAdmitting + settle drains timed-out in-flight load cleanly',
        () async {
      final gate = Completer<int>();
      final cache = ExpiringSingleFlight<int>(
        load: () => gate.future,
        now: () => 300,
      );
      final res = await cache.readBounded(
        deadline: const Duration(milliseconds: 100),
        emptyFallback: 0,
      );
      expect(res.timedOut, isTrue);
      cache.stopAdmitting();
      var settled = false;
      final waiting = cache.settle().then((_) => settled = true);
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      gate.complete(7);
      await waiting;
      expect(settled, isTrue);
      expect(cache.value, 7);
    });

    test('rejects non-positive deadline', () {
      final cache = ExpiringSingleFlight<int>(
        load: () async => 1,
        now: () => 100,
      );
      expect(
        () => cache.readBounded(deadline: Duration.zero, emptyFallback: 0),
        throwsArgumentError,
      );
    });
  });
}
