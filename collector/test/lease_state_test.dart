import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:quotabot_collector/leases.dart';
import 'package:test/test.dart';

enum _Action {
  reserveA,
  retryElsewhere,
  reserveB,
  renewA,
  releaseA,
  releaseB,
  tick,
  expire
}

typedef _Owner = ({String id, String target, int expires});

// Independent two-key specification. Each step represents one completed
// transaction under the store guard. Handles can outlive their reservations.
void _checkTrace(List<_Action> trace) {
  var now = 100;
  var sequence = 0;
  final store =
      InMemoryRouteLeaseStore(idFactory: () => 'lease-000${++sequence}');
  final owners = <String, _Owner>{};
  final handles = <String, String>{};
  final issued = <String>{};
  void check(bool condition) {
    if (!condition) fail('state mismatch in $trace at $now');
  }

  for (final action in trace) {
    final key = action == _Action.reserveB || action == _Action.releaseB
        ? 'request-b'
        : 'request-a';
    final owner = owners[key];
    final handle = handles[key] ?? 'missing-id';
    switch (action) {
      case _Action.reserveA:
      case _Action.reserveB:
      case _Action.retryElsewhere:
        final target = action == _Action.reserveA ? 'home' : 'work';
        final result = store.reserve(
          now: now,
          provider: 'codex',
          account: target,
          idempotencyKey: key,
          leaseSeconds: 30,
          weightPercent: 15,
        );
        check(result.reserved == (owner == null || owner.target == target));
        check(result.reused == (owner != null && owner.target == target));
        if (owner == null) {
          final id = result.lease!.id;
          check(issued.add(id));
          handles[key] = id;
          owners[key] = (id: id, target: target, expires: now + 30);
        } else {
          check(result.lease?.id == (result.reused ? owner.id : null));
        }
      case _Action.renewA:
        final result = store.renew(leaseId: handle, now: now, leaseSeconds: 30);
        check(result.renewed == (owner != null));
        if (owner != null) {
          owners[key] = (id: owner.id, target: owner.target, expires: now + 30);
        }
      case _Action.releaseA:
      case _Action.releaseB:
        check(store.release(leaseId: handle, now: now).released ==
            (owner != null));
        owners.remove(key);
      case _Action.tick:
      case _Action.expire:
        now += action == _Action.tick ? 15 : 30;
        owners.removeWhere((_, lease) => lease.expires <= now);
    }
    final live = store.active(now);
    check(live.length == owners.length);
    for (final lease in live) {
      check(owners[lease.idempotencyKey] ==
          (id: lease.id, target: lease.account, expires: lease.expiresAt));
    }
    check(live.map((lease) => lease.id).toSet().length == live.length);
  }
  check(store.active(now + 30).isEmpty);
}

void main() {
  test(
      'all four-step histories preserve ownership, retries and eventual expiry',
      () {
    var count = 0;
    void explore(List<_Action> trace) {
      if (trace.length == 4) {
        _checkTrace(trace);
        count++;
        return;
      }
      for (final action in _Action.values) {
        explore([...trace, action]);
      }
    }

    explore([]);
    expect(count, 4096);
  });

  late Directory dir;
  late File ledger;
  late FileRouteLeaseStore store;
  const row = RouteLease(
      id: 'lease-0001',
      provider: 'codex',
      account: 'home',
      createdAt: 100,
      expiresAt: 160,
      weightPercent: 15,
      idempotencyKey: 'retry-0001');
  group('file replacement and recovery', () {
    setUp(() {
      dir = Directory.systemTemp.createTempSync('quotabot-lease-state-');
      ledger = File('${dir.path}/route_leases.json');
      store =
          FileRouteLeaseStore(dirFactory: () => dir, idFactory: () => row.id);
    });
    tearDown(() => dir.deleteSync(recursive: true));
    test('a mixed or ambiguous ledger blocks changes and preserves evidence',
        () {
      final valid = row.toJson();
      for (final bad in [
        'invalid',
        {...valid, 'account': 'other', 'idempotency_key': null},
        {...valid, 'id': 'lease-0002'},
        for (final field in [
          {'id': ' '},
          {'provider': ''},
          {'account': null},
          {'created_at': 100.5},
          {'expires_at': 100},
          {'weight_percent': 500},
          {'client': 'unsafe\nvalue'},
        ])
          {...valid, 'id': 'lease-0002', 'idempotency_key': null, ...field},
      ]) {
        ledger.writeAsStringSync(jsonEncode([valid, bad]));
        expect(store.activeState(100).available, isFalse, reason: '$bad');
      }
      final before = ledger.readAsStringSync();
      expect(store.release(leaseId: row.id, now: 100).released, isFalse);
      expect(store.renew(leaseId: row.id, now: 100).renewed, isFalse);
      expect(
          store
              .selectAndReserve(
                now: 100,
                leaseSeconds: 30,
                weightPercent: 15,
                select: (_) => fail('cannot select on a partial ledger'),
              )
              .reserved,
          isFalse);
      expect(ledger.readAsStringSync(), before);
      ledger.writeAsStringSync(jsonEncode([valid]));
      expect(store.activeState(100).available, isTrue);
      expect(store.release(leaseId: row.id, now: 100).released, isTrue);
    });

    test(
        'an orphaned temporary, collision and oversized publication cannot replace the owner',
        () {
      ledger.writeAsStringSync(jsonEncode([row.toJson()]));
      final orphan = File('${ledger.path}.123.abandoned.tmp')
        ..writeAsStringSync('[');
      final original = ledger.readAsStringSync();
      for (final target in <RouteLeaseStore>[
        store,
        InMemoryRouteLeaseStore(idFactory: () => row.id),
      ]) {
        if (target is InMemoryRouteLeaseStore) {
          target.reserve(
              provider: 'codex',
              account: 'home',
              now: 100,
              leaseSeconds: 60,
              weightPercent: 15);
        }
        expect(
            target
                .reserve(
                    provider: 'claude',
                    account: 'work',
                    now: 101,
                    leaseSeconds: 30,
                    weightPercent: 15)
                .reserved,
            isFalse);
        expect(
            target
                .selectAndReserve(
                  now: 101,
                  leaseSeconds: 30,
                  weightPercent: 15,
                  select: (_) => const RouteLeaseSelection.selected(
                      RouteLeaseTarget(provider: 'claude', account: 'work')),
                )
                .reserved,
            isFalse);
        expect(target.active(101).single.account, 'home');
      }
      final restarted = FileRouteLeaseStore(dirFactory: () => dir);
      final oversized = restarted.reserve(
          provider: 'claude',
          account: 'x' * 1048576,
          now: 102,
          leaseSeconds: 30,
          weightPercent: 15);
      expect(oversized.reserved, isFalse);
      expect(ledger.readAsStringSync(), original);
      expect(restarted.active(102).single.id, row.id);
      expect(orphan.readAsStringSync(), '[');
    });

    test(
        'injected crashes before and after replacement preserve authoritative ownership across all operations',
        () {
      addTearDown(() => setLeaseWriteObserverForTesting(null));
      var seq = 0;
      FileRouteLeaseStore makeStore() => FileRouteLeaseStore(
            dirFactory: () => dir,
            idFactory: () => 'lease-crash-${++seq}',
          );

      // 1. Crash before_write during initial reserve: store stays empty and no
      // temporary file remains.
      setLeaseWriteObserverForTesting((phase, tmp) {
        if (phase == 'before_write') {
          throw StateError('injected crash before_write');
        }
      });
      final preWrite = makeStore().reserve(
        provider: 'codex',
        account: 'home',
        now: 200,
        leaseSeconds: 60,
        weightPercent: 15,
        idempotencyKey: 'crash-key-1',
      );
      expect(preWrite.reserved, isFalse);
      expect(preWrite.reason, 'lease store unavailable');
      setLeaseWriteObserverForTesting(null);
      expect(makeStore().active(200), isEmpty);
      expect(
        dir.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );

      // 2. Commit a baseline lease cleanly.
      final initial = makeStore().reserve(
        provider: 'codex',
        account: 'home',
        now: 200,
        leaseSeconds: 60,
        weightPercent: 15,
        idempotencyKey: 'crash-key-1',
      );
      expect(initial.reserved, isTrue);
      final baselineId = initial.lease!.id;
      final baselineJson = ledger.readAsStringSync();

      // 3. Crash before_replace during second reserve: flushed temp file is
      // never renamed; old generation remains authoritative and untouched.
      setLeaseWriteObserverForTesting((phase, tmp) {
        if (phase == 'before_replace') {
          expect(tmp.existsSync(), isTrue);
          throw StateError('injected crash before_replace');
        }
      });
      final preReplace = makeStore().reserve(
        provider: 'claude',
        account: 'work',
        now: 205,
        leaseSeconds: 60,
        weightPercent: 20,
        idempotencyKey: 'crash-key-2',
      );
      expect(preReplace.reserved, isFalse);
      expect(preReplace.reason, 'lease store unavailable');
      setLeaseWriteObserverForTesting(null);
      expect(ledger.readAsStringSync(), baselineJson);
      expect(makeStore().active(205).single.id, baselineId);
      expect(
        dir.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );

      // 4. Crash after_replace during selectAndReserve (caller missed reply!):
      // new generation IS authoritative on disk; retrying with the same key
      // reuses the committed owner without extending expiry, and retrying on a
      // conflicting scope fails closed.
      setLeaseWriteObserverForTesting((phase, file) {
        if (phase == 'after_replace') {
          expect(file.path, ledger.path);
          throw StateError('injected crash after_replace');
        }
      });
      final postReplace = makeStore().selectAndReserve(
        select: (_) => const RouteLeaseSelection.selected(
          RouteLeaseTarget(provider: 'claude', account: 'work'),
        ),
        now: 210,
        leaseSeconds: 60,
        weightPercent: 20,
        idempotencyKey: 'crash-key-2',
      );
      expect(postReplace.reserved, isFalse);
      expect(postReplace.reason, 'lease store unavailable');
      setLeaseWriteObserverForTesting(null);

      final restarted = makeStore();
      final committed = restarted
          .active(210)
          .firstWhere((lease) => lease.idempotencyKey == 'crash-key-2');
      expect(committed.provider, 'claude');
      expect(committed.account, 'work');
      expect(committed.expiresAt, 270);

      // Retrying with the same idempotency key reuses exact committed lease.
      final retrySame = restarted.selectAndReserve(
        select: (_) => fail('idempotent retry must not re-select'),
        now: 220,
        leaseSeconds: 90,
        weightPercent: 20,
        idempotencyKey: 'crash-key-2',
        reuseWhere: (lease) => lease.provider == 'claude',
      );
      expect(retrySame.reserved, isTrue);
      expect(retrySame.reused, isTrue);
      expect(retrySame.lease!.id, committed.id);
      expect(retrySame.lease!.expiresAt, 270);

      // Retrying with the same key against a mismatched scope fails closed.
      final retryConflict = restarted.selectAndReserve(
        select: (_) => fail('conflicting scope must not re-select'),
        now: 220,
        leaseSeconds: 90,
        weightPercent: 20,
        idempotencyKey: 'crash-key-2',
        reuseWhere: (lease) => lease.provider == 'codex',
      );
      expect(retryConflict.reserved, isFalse);
      expect(retryConflict.reused, isFalse);

      // 5. Crash before_replace on renew preserves prior expiry; crash
      // after_replace commits the extended expiry even though caller got error.
      setLeaseWriteObserverForTesting((phase, _) {
        if (phase == 'before_replace') {
          throw StateError('injected renew crash before_replace');
        }
      });
      expect(
        restarted
            .renew(leaseId: committed.id, now: 225, leaseSeconds: 120)
            .renewed,
        isFalse,
      );
      setLeaseWriteObserverForTesting(null);
      expect(
        restarted
            .active(225)
            .firstWhere((lease) => lease.id == committed.id)
            .expiresAt,
        270,
      );

      setLeaseWriteObserverForTesting((phase, _) {
        if (phase == 'after_replace') {
          throw StateError('injected renew crash after_replace');
        }
      });
      expect(
        restarted
            .renew(leaseId: committed.id, now: 225, leaseSeconds: 120)
            .renewed,
        isFalse,
      );
      setLeaseWriteObserverForTesting(null);
      expect(
        restarted
            .active(225)
            .firstWhere((lease) => lease.id == committed.id)
            .expiresAt,
        345,
      );

      // 6. Crash before_replace on release keeps owner active; crash
      // after_replace removes owner so a retry sees lease not found.
      setLeaseWriteObserverForTesting((phase, _) {
        if (phase == 'before_replace') {
          throw StateError('injected release crash before_replace');
        }
      });
      expect(
          restarted.release(leaseId: baselineId, now: 230).released, isFalse);
      setLeaseWriteObserverForTesting(null);
      expect(
        restarted.active(230).any((lease) => lease.id == baselineId),
        isTrue,
      );

      setLeaseWriteObserverForTesting((phase, _) {
        if (phase == 'after_replace') {
          throw StateError('injected release crash after_replace');
        }
      });
      expect(
          restarted.release(leaseId: baselineId, now: 230).released, isFalse);
      setLeaseWriteObserverForTesting(null);
      expect(
        restarted.active(230).any((lease) => lease.id == baselineId),
        isFalse,
      );
      expect(
          restarted.release(leaseId: baselineId, now: 230).released, isFalse);
    });

    test(
        'seeded crash-and-retry schedules on FileRouteLeaseStore match the ownership model',
        () {
      addTearDown(() => setLeaseWriteObserverForTesting(null));
      final rng = Random(20261228);
      var seq = 0;
      const keys = ['caller-1', 'caller-2', 'caller-3'];
      const targets = ['home', 'work', 'lab'];
      var now = 1000;
      final owners = <String, _Owner>{};
      final handles = <String, String>{};
      final staleHandles = <String>[];
      final issued = <String>{};
      final observedCrashPhases = <String>{};
      const crashPhases = ['before_write', 'before_replace', 'after_replace'];
      var nextCrashIndex = 0;

      for (var step = 0; step < 18; step++) {
        final store = FileRouteLeaseStore(
          dirFactory: () => dir,
          idFactory: () => 'lease-file-${++seq}',
        );
        final key = keys[rng.nextInt(keys.length)];
        final target = targets[rng.nextInt(targets.length)];
        final owner = owners[key];
        final handle = handles[key] ?? 'missing-lease-id';
        final op = step < 6 ? step % 2 : rng.nextInt(6);
        // Inject deterministic crashes across all three write boundaries.
        final shouldCrash = op < 4 && (step.isOdd);
        final crashPhase = shouldCrash
            ? crashPhases[nextCrashIndex % crashPhases.length]
            : null;
        setLeaseWriteObserverForTesting(
          crashPhase == null
              ? null
              : (phase, _) {
                  if (phase == crashPhase) {
                    observedCrashPhases.add(phase);
                    nextCrashIndex++;
                    throw StateError('injected $crashPhase at step $step');
                  }
                },
        );
        switch (op) {
          case 0: // reserve
            final res = store.reserve(
              provider: 'codex',
              account: target,
              now: now,
              leaseSeconds: 30,
              weightPercent: 15,
              idempotencyKey: key,
            );
            final committed =
                crashPhase == null || crashPhase == 'after_replace';
            if (crashPhase != null) {
              expect(res.reserved, isFalse);
              if (crashPhase == 'after_replace' && owner == null) {
                // Discover the committed owner from disk after missed reply.
                setLeaseWriteObserverForTesting(null);
                final disk = store
                    .active(now)
                    .firstWhere((l) => l.idempotencyKey == key);
                expect(issued.add(disk.id), isTrue);
                handles[key] = disk.id;
                owners[key] = (
                  id: disk.id,
                  target: target,
                  expires: now + 30,
                );
              }
            } else {
              expect(
                res.reserved,
                owner == null || owner.target == target,
              );
              expect(res.reused, owner != null && owner.target == target);
              if (committed && owner == null) {
                final id = res.lease!.id;
                expect(issued.add(id), isTrue);
                handles[key] = id;
                owners[key] = (id: id, target: target, expires: now + 30);
              }
            }
          case 1: // selectAndReserve with scope check
            final res = store.selectAndReserve(
              select: (_) => RouteLeaseSelection.selected(
                RouteLeaseTarget(provider: 'codex', account: target),
              ),
              now: now,
              leaseSeconds: 30,
              weightPercent: 15,
              idempotencyKey: key,
              reuseWhere: (lease) => lease.account == target,
            );
            if (crashPhase != null) {
              expect(res.reserved, isFalse);
              if (crashPhase == 'after_replace' && owner == null) {
                setLeaseWriteObserverForTesting(null);
                final disk = store
                    .active(now)
                    .firstWhere((l) => l.idempotencyKey == key);
                expect(issued.add(disk.id), isTrue);
                handles[key] = disk.id;
                owners[key] = (
                  id: disk.id,
                  target: target,
                  expires: now + 30,
                );
              }
            } else {
              expect(
                res.reserved,
                owner == null || owner.target == target,
              );
              expect(res.reused, owner != null && owner.target == target);
              if (owner == null) {
                final id = res.lease!.id;
                expect(issued.add(id), isTrue);
                handles[key] = id;
                owners[key] = (id: id, target: target, expires: now + 30);
              }
            }
          case 2: // renew current handle
            final res = store.renew(
              leaseId: handle,
              now: now,
              leaseSeconds: 30,
            );
            if (crashPhase != null) {
              expect(res.renewed, isFalse);
              if (crashPhase == 'after_replace' && owner != null) {
                owners[key] = (
                  id: owner.id,
                  target: owner.target,
                  expires: now + 30,
                );
              }
            } else {
              expect(res.renewed, owner != null);
              if (owner != null) {
                owners[key] = (
                  id: owner.id,
                  target: owner.target,
                  expires: now + 30,
                );
              }
            }
          case 3: // release current handle
            final res = store.release(leaseId: handle, now: now);
            if (crashPhase != null) {
              expect(res.released, isFalse);
              if (crashPhase == 'after_replace' && owner != null) {
                staleHandles.add(owner.id);
                owners.remove(key);
              }
            } else {
              expect(res.released, owner != null);
              if (owner != null) {
                staleHandles.add(owner.id);
                owners.remove(key);
              }
            }
          case 4: // stale handle attack (must never mutate active owners)
            if (staleHandles.isNotEmpty) {
              final staleId = staleHandles[rng.nextInt(staleHandles.length)];
              expect(store.renew(leaseId: staleId, now: now).renewed, isFalse);
              expect(
                  store.release(leaseId: staleId, now: now).released, isFalse);
            }
          case 5: // advance clock
            setLeaseWriteObserverForTesting(null);
            now += rng.nextBool() ? 15 : 30;
            owners.removeWhere((_, lease) {
              if (lease.expires <= now) {
                staleHandles.add(lease.id);
                return true;
              }
              return false;
            });
        }

        setLeaseWriteObserverForTesting(null);
        final state =
            FileRouteLeaseStore(dirFactory: () => dir).activeState(now);
        expect(state.available, isTrue, reason: 'step $step');
        final live = state.activeLeases;
        expect(live.length, owners.length, reason: 'step $step');
        for (final lease in live) {
          expect(
            owners[lease.idempotencyKey],
            (id: lease.id, target: lease.account, expires: lease.expiresAt),
            reason: 'step $step',
          );
        }
        expect(live.map((l) => l.id).toSet().length, live.length);
      }
      expect(
        observedCrashPhases,
        containsAll(['before_write', 'before_replace', 'after_replace']),
      );
      expect(
        FileRouteLeaseStore(dirFactory: () => dir).active(now + 60),
        isEmpty,
      );
    });
  });

  group('longer multi-actor concurrent schedules', () {
    test(
        '256 seeded 32-step three-caller schedules preserve ownership, scope isolation and stale-handle safety',
        () {
      const keys = ['request-a', 'request-b', 'request-c'];
      const targets = ['home', 'work', 'lab'];
      var totalTransitions = 0;

      for (var seed = 0; seed < 256; seed++) {
        final rng = Random(seed + 10000);
        var now = 500;
        var seq = 0;
        final store = InMemoryRouteLeaseStore(
          idFactory: () => 'lease-$seed-${++seq}',
        );
        final owners = <String, _Owner>{};
        final handles = <String, String>{};
        final staleHandles = <String>[];
        final issued = <String>{};

        for (var step = 0; step < 32; step++) {
          totalTransitions++;
          final key = keys[rng.nextInt(keys.length)];
          final target = targets[rng.nextInt(targets.length)];
          final owner = owners[key];
          final handle = handles[key] ?? 'missing-id';
          final action = rng.nextInt(7);
          switch (action) {
            case 0: // reserve
              final res = store.reserve(
                provider: 'codex',
                account: target,
                now: now,
                leaseSeconds: 30,
                weightPercent: 15,
                idempotencyKey: key,
              );
              expect(res.reserved, owner == null || owner.target == target);
              expect(res.reused, owner != null && owner.target == target);
              if (owner == null) {
                final id = res.lease!.id;
                expect(issued.add(id), isTrue);
                handles[key] = id;
                owners[key] = (id: id, target: target, expires: now + 30);
              } else {
                expect(res.lease?.id, res.reused ? owner.id : null);
              }
            case 1: // selectAndReserve with scope predicate
              final res = store.selectAndReserve(
                select: (active) {
                  // Pick least-discounted target deterministically.
                  var best = targets.first;
                  var bestDiscount = double.infinity;
                  for (final candidate in targets) {
                    final d = leaseDiscountFor(active, 'codex', candidate);
                    if (d < bestDiscount) {
                      bestDiscount = d;
                      best = candidate;
                    }
                  }
                  return RouteLeaseSelection.selected(
                    RouteLeaseTarget(provider: 'codex', account: best),
                  );
                },
                now: now,
                leaseSeconds: 30,
                weightPercent: 15,
                idempotencyKey: key,
                reuseWhere: (lease) => lease.account == target,
              );
              expect(res.reserved, owner == null || owner.target == target);
              expect(res.reused, owner != null && owner.target == target);
              if (owner == null) {
                final id = res.lease!.id;
                expect(issued.add(id), isTrue);
                handles[key] = id;
                owners[key] = (
                  id: id,
                  target: res.lease!.account,
                  expires: now + 30,
                );
              }
            case 2: // renew active handle
              final res = store.renew(
                leaseId: handle,
                now: now,
                leaseSeconds: 30,
              );
              expect(res.renewed, owner != null);
              if (owner != null) {
                owners[key] = (
                  id: owner.id,
                  target: owner.target,
                  expires: now + 30,
                );
              }
            case 3: // release active handle
              final res = store.release(leaseId: handle, now: now);
              expect(res.released, owner != null);
              if (owner != null) {
                staleHandles.add(owner.id);
                owners.remove(key);
              }
            case 4: // stale handle renew/release must be rejected
              if (staleHandles.isNotEmpty) {
                final stale = staleHandles[rng.nextInt(staleHandles.length)];
                expect(store.renew(leaseId: stale, now: now).renewed, isFalse);
                expect(
                    store.release(leaseId: stale, now: now).released, isFalse);
              }
            case 5: // tick 15s
              now += 15;
              owners.removeWhere((_, lease) {
                if (lease.expires <= now) {
                  staleHandles.add(lease.id);
                  return true;
                }
                return false;
              });
            case 6: // expire 30s
              now += 30;
              owners.removeWhere((_, lease) {
                if (lease.expires <= now) {
                  staleHandles.add(lease.id);
                  return true;
                }
                return false;
              });
          }

          final live = store.active(now);
          expect(live.length, owners.length);
          for (final lease in live) {
            expect(
              owners[lease.idempotencyKey],
              (id: lease.id, target: lease.account, expires: lease.expiresAt),
            );
          }
          expect(live.map((l) => l.id).toSet().length, live.length);
        }
        expect(store.active(now + 30), isEmpty);
      }
      expect(totalTransitions, 8192);
    });

    test(
        'two concurrent isolates executing multi-step reserve, retry, renew and release waves preserve ledger integrity',
        () async {
      final concurrentDir =
          Directory.systemTemp.createTempSync('quotabot-lease-concurrent-');
      addTearDown(() {
        if (concurrentDir.existsSync()) {
          concurrentDir.deleteSync(recursive: true);
        }
      });

      final wave1 = await Future.wait([
        for (var worker = 0; worker < 2; worker++)
          Isolate.run(
            () => _runConcurrentLeaseReserveWave(concurrentDir.path, worker),
          ),
      ]).timeout(const Duration(seconds: 30));

      for (final summary in wave1) {
        expect(summary['reserved'], isTrue);
        expect(summary['reused'], isTrue);
        expect(summary['sameId'], isTrue);
      }
      final ids = [for (final s in wave1) s['id'] as String];
      final targets = {for (final s in wave1) s['account'] as String};
      expect(ids.toSet(), hasLength(2));
      // Each isolate selected the least-discounted target under the file lock,
      // so concurrent callers spread across distinct accounts without dogpiling.
      expect(targets, hasLength(2));

      final wave2 = await Future.wait([
        for (var worker = 0; worker < 2; worker++)
          Isolate.run(
            () => _runConcurrentLeaseRenewAndReleaseWave(
              concurrentDir.path,
              ids[worker],
            ),
          ),
      ]).timeout(const Duration(seconds: 30));

      for (final summary in wave2) {
        expect(summary['renewed'], isTrue);
        expect(summary['released'], isTrue);
        expect(summary['secondRelease'], isFalse);
      }

      final store = FileRouteLeaseStore(dirFactory: () => concurrentDir);
      final state = store.activeState(1020);
      expect(state.available, isTrue);
      expect(state.activeLeases, isEmpty);
    });
  });
}

Map<String, Object> _runConcurrentLeaseReserveWave(
  String dirPath,
  int worker,
) {
  final dir = Directory(dirPath);
  var seq = 0;
  final store = FileRouteLeaseStore(
    dirFactory: () => dir,
    idFactory: () => 'worker-$worker-lease-${++seq}',
  );
  const accounts = ['home', 'work'];
  final key = 'worker-$worker-op1';

  final first = store.selectAndReserve(
    select: (active) {
      var best = accounts.first;
      var bestDiscount = double.infinity;
      for (final account in accounts) {
        final d = leaseDiscountFor(active, 'codex', account);
        if (d < bestDiscount) {
          bestDiscount = d;
          best = account;
        }
      }
      return RouteLeaseSelection.selected(
        RouteLeaseTarget(provider: 'codex', account: best),
      );
    },
    now: 1000,
    leaseSeconds: 60,
    weightPercent: 20,
    idempotencyKey: key,
  );

  final retry = store.selectAndReserve(
    select: (_) => const RouteLeaseSelection.selected(
      RouteLeaseTarget(provider: 'codex', account: 'fallback'),
    ),
    now: 1005,
    leaseSeconds: 60,
    weightPercent: 20,
    idempotencyKey: key,
  );

  return {
    'reserved': first.reserved,
    'reused': retry.reused,
    'sameId': first.lease?.id == retry.lease?.id,
    'id': first.lease?.id ?? '',
    'account': first.lease?.account ?? '',
  };
}

Map<String, Object> _runConcurrentLeaseRenewAndReleaseWave(
  String dirPath,
  String leaseId,
) {
  final store = FileRouteLeaseStore(dirFactory: () => Directory(dirPath));
  final renewed = store.renew(leaseId: leaseId, now: 1010, leaseSeconds: 90);
  final released = store.release(leaseId: leaseId, now: 1015);
  final secondRelease = store.release(leaseId: leaseId, now: 1016);
  return {
    'renewed': renewed.renewed && renewed.lease?.expiresAt == 1100,
    'released': released.released,
    'secondRelease': secondRelease.released,
  };
}
