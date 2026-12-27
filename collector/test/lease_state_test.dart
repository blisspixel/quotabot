import 'dart:convert';
import 'dart:io';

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
  });
}
