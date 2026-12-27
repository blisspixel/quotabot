import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';
import 'package:quotabot_collector/bounded_snapshot.dart';
import 'package:quotabot_collector/expiring_single_flight.dart';
import 'package:quotabot_collector/fitr_evidence.dart';
import 'package:quotabot_collector/identifiers.dart';
import 'package:quotabot_collector/leases.dart';
import 'package:quotabot_collector/litellm_metrics.dart';
import 'package:quotabot_collector/mcp.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/profiles.dart';
import 'package:quotabot_collector/schema_contracts.dart';
import 'package:quotabot_collector/util.dart';
import 'package:test/test.dart';

const _now = 1782000000;

ProviderQuota _q(
  String id,
  List<QuotaWindow> windows, {
  bool stale = false,
  ProviderQuotaKind kind = ProviderQuotaKind.subscription,
  List<ModelQuota> modelQuotas = const [],
}) =>
    ProviderQuota(
      provider: id,
      displayName: id,
      account: 'a',
      asOf: _now,
      windows: windows,
      stale: stale,
      kind: kind,
      modelQuotas: modelQuotas,
    );

ProviderQuota _local(String id) => ProviderQuota(
      provider: id,
      displayName: id,
      account: 'a',
      asOf: _now,
      kind: ProviderQuotaKind.local,
      models: const [ModelInfo(id: 'local-test', local: true)],
    );

ProviderQuota _accountQ(String id, String account, double usedPercent) =>
    ProviderQuota(
      provider: id,
      displayName: id,
      account: account,
      asOf: _now,
      windows: [QuotaWindow(label: 'weekly', usedPercent: usedPercent)],
    );

QuotaProfile? _noProfile(String name) => null;

/// A snapshot exercising all builders: a healthy subscription, a nearly spent
/// one, and a local runtime fallback.
List<ProviderQuota> _fixture() => [
      _q('claude', [
        QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: _now + 3600),
      ]),
      _q('codex', [QuotaWindow(label: '5h', usedPercent: 95)]),
      _local('ollama'),
    ];

/// An in-memory [Transport] pair that ferries already-parsed JSON-RPC messages
/// straight to the peer, so a real [McpClient] and [McpServer] can talk with no
/// process or socket. Delivery is via microtask to avoid synchronous reentrancy.
class _PairedTransport implements Transport {
  _PairedTransport? peer;
  bool _closed = false;

  @override
  void Function()? onclose;
  @override
  void Function(Error error)? onerror;
  @override
  void Function(JsonRpcMessage message)? onmessage;

  @override
  String? get sessionId => null;

  @override
  Future<void> start() async {}

  @override
  Future<void> send(JsonRpcMessage message, {int? relatedRequestId}) async {
    final p = peer;
    if (p == null || p._closed) return;
    scheduleMicrotask(() => p.onmessage?.call(message));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    onclose?.call();
    await peer?.close();
  }
}

/// Models independent processes that can observe the same stale pre-transaction
/// lease snapshot. Only [selectAndReserve] sees the serialized store state.
class _StaleReadRouteLeaseStore implements RouteLeaseStore {
  final InMemoryRouteLeaseStore _store;
  int directReserveCalls = 0;
  int transactionalReserveCalls = 0;

  _StaleReadRouteLeaseStore({LeaseIdFactory? idFactory})
      : _store = InMemoryRouteLeaseStore(idFactory: idFactory);

  @override
  RouteLeaseState activeState(int now) => RouteLeaseState.available(const []);

  @override
  List<RouteLease> active(int now) => const [];

  List<RouteLease> transactionalActive(int now) => _store.active(now);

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
    transactionalReserveCalls++;
    return _store.selectAndReserve(
      select: select,
      now: now,
      leaseSeconds: leaseSeconds,
      weightPercent: weightPercent,
      client: client,
      idempotencyKey: idempotencyKey,
      reuseWhere: reuseWhere,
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
    directReserveCalls++;
    return _store.reserve(
      provider: provider,
      account: account,
      now: now,
      leaseSeconds: leaseSeconds,
      weightPercent: weightPercent,
      client: client,
      idempotencyKey: idempotencyKey,
    );
  }

  @override
  RouteLeaseRelease release({required String leaseId, required int now}) =>
      _store.release(leaseId: leaseId, now: now);

  @override
  RouteLeaseRenewal renew({
    required String leaseId,
    required int now,
    int leaseSeconds = defaultLeaseSeconds,
  }) =>
      _store.renew(leaseId: leaseId, now: now, leaseSeconds: leaseSeconds);
}

class _CountingRouteLeaseStore implements RouteLeaseStore {
  final InMemoryRouteLeaseStore _store = InMemoryRouteLeaseStore();
  int activeCalls = 0;
  int activeStateCalls = 0;
  int selectAndReserveCalls = 0;
  int reserveCalls = 0;

  int get readOrWriteCalls =>
      activeCalls + activeStateCalls + selectAndReserveCalls + reserveCalls;

  @override
  List<RouteLease> active(int now) {
    activeCalls++;
    return _store.active(now);
  }

  @override
  RouteLeaseState activeState(int now) {
    activeStateCalls++;
    return _store.activeState(now);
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
    selectAndReserveCalls++;
    return _store.selectAndReserve(
      select: select,
      now: now,
      leaseSeconds: leaseSeconds,
      weightPercent: weightPercent,
      client: client,
      idempotencyKey: idempotencyKey,
      reuseWhere: reuseWhere,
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
    reserveCalls++;
    return _store.reserve(
      provider: provider,
      account: account,
      now: now,
      leaseSeconds: leaseSeconds,
      weightPercent: weightPercent,
      client: client,
      idempotencyKey: idempotencyKey,
    );
  }

  @override
  RouteLeaseRelease release({required String leaseId, required int now}) =>
      _store.release(leaseId: leaseId, now: now);

  @override
  RouteLeaseRenewal renew({
    required String leaseId,
    required int now,
    int leaseSeconds = defaultLeaseSeconds,
  }) =>
      _store.renew(leaseId: leaseId, now: now, leaseSeconds: leaseSeconds);
}

void main() {
  group('response builders', () {
    test('quotasSnapshot carries schema, time, and every provider', () {
      final snap = quotasSnapshot(_fixture(), _now);
      expect(snap['schema'], 'quotabot.v1');
      expect(snap['generated_at'], _now);
      final providers = snap['providers'] as List;
      expect(providers, hasLength(3));
      expect((providers.first as Map)['provider'], 'claude');
      expect((providers.first as Map)['source_class'], 'authoritative_live');
      expect(validateQuotabotV1Snapshot(snap), isEmpty);
    });

    test('quotasSnapshot of nothing is still a valid empty snapshot', () {
      final snap = quotasSnapshot(const [], _now);
      expect(snap['providers'], isEmpty);
    });

    test('mostHeadroomResponse names the freest provider', () {
      final r = mostHeadroomResponse(_fixture(), _now);
      expect(r['provider'], 'claude');
      expect(r['source_class'], 'authoritative_live');
      expect(r['headroom_percent'], 80);
      expect(r['stale'], isFalse);
    });

    test('mostHeadroomResponse reports null with a reason when none usable',
        () {
      final r = mostHeadroomResponse(const [], _now);
      expect(r['provider'], isNull);
      expect(r['reason'], isNotEmpty);
    });

    test('mostHeadroomResponse ignores stale cached quota', () {
      final r = mostHeadroomResponse([
        _q(
          'grok',
          [QuotaWindow(label: 'weekly', usedPercent: 1)],
          stale: true,
        ),
      ], _now);
      expect(r['provider'], isNull);
      expect(r['reason'], isNotEmpty);
    });

    test('decideNow rejects a cache that crossed its reset boundary', () {
      final response = decideNowResponse(
        CachedQuotaSnapshot(
          providers: [
            ProviderQuota(
              provider: 'claude',
              displayName: 'Claude',
              account: 'max',
              asOf: _now - 10,
              windows: [
                QuotaWindow(
                  label: 'weekly',
                  usedPercent: 80,
                  resetsAt: _now,
                ),
              ],
            ),
          ],
          asOf: _now - 10,
          source: 'memory',
        ),
        _now,
      );

      expect(response['snapshot_stale'], isTrue);
      expect(response['snapshot_stale_scope'], 'snapshot');
      expect(response['recommended'], isNull);
      final claude = (response['ranked'] as List).single as Map;
      expect(claude['headroom_percent'], 20);
      expect(claude['stale'], isTrue);
      expect(claude['available'], isFalse);
    });

    test('decideNow rejects an implausibly distant shared reset', () {
      final response = decideNowResponse(
        CachedQuotaSnapshot(
          providers: [
            ProviderQuota(
              provider: 'claude',
              displayName: 'Claude',
              account: 'max',
              asOf: _now - 10,
              windows: [
                QuotaWindow(
                  label: 'weekly',
                  usedPercent: 30,
                  resetsAt: _now + 401 * 86400,
                ),
              ],
            ),
          ],
          asOf: _now - 10,
          source: 'memory',
        ),
        _now,
      );

      expect(response['snapshot_stale'], isTrue);
      expect(response['recommended'], isNull);
      final claude = (response['ranked'] as List).single as Map;
      expect(claude['headroom_percent'], 70);
      expect(claude['stale'], isTrue);
      expect(claude['available'], isFalse);
    });

    test('mostHeadroomResponse ignores rounded-one-percent slivers', () {
      final r = mostHeadroomResponse([
        _q(
          'claude',
          [QuotaWindow(label: '5h', usedPercent: 98.6)],
        ),
      ], _now);
      expect(r['provider'], isNull);
      expect(r['reason'], isNotEmpty);
    });

    test('suggestResponse returns the versioned suggestion shape', () {
      final r = suggestResponse(_fixture(), _now);
      expect(r['schema'], 'quotabot.suggest.v1');
      expect(r['routing_policy'], 'balanced');
      final recommended = r['recommended'] as Map<String, dynamic>;
      expect(recommended['provider'], 'claude');
      expect(recommended['source_class'], 'authoritative_live');
      expect(r['fallback'], isA<Map<String, dynamic>>());
      expect(r['ranked'], isA<List<Object?>>());
    });

    test('suggestResponse can prefer local runtime explicitly', () {
      final r = suggestResponse(_fixture(), _now, preferLocal: true);
      expect(r['routing_policy'], 'local_first');
      expect((r['recommended'] as Map)['provider'], 'ollama');
      expect(r['using_local_fallback'], isTrue);
    });

    test('suggestResponse exposes quota-stretch policy and receipt', () {
      final r = suggestResponse(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 80),
          ]),
          _local('ollama'),
        ],
        _now,
        quotaStretch: true,
        quotaStretchThreshold: 30,
      );

      expect(r['routing_policy'], 'quota_stretch');
      expect(r['quota_stretch_threshold_percent'], 30.0);
      expect((r['recommended'] as Map)['provider'], 'ollama');
      final policy = (r['receipt'] as Map)['policy'] as Map;
      expect(policy['routing'], 'quota_stretch');
      expect(policy['quota_stretch_threshold_percent'], 30.0);
    });

    test('suggestResponse applies pipe-health discounts', () {
      final r = suggestResponse(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 10)]),
          _q('codex', [QuotaWindow(label: 'weekly', usedPercent: 40)]),
        ],
        _now,
        pipePenaltyByProvider: const {'claude': 60},
      );

      expect((r['recommended'] as Map)['provider'], 'codex');
      final claude = (r['ranked'] as List<Object?>)
          .cast<Map<String, dynamic>>()
          .firstWhere((entry) => entry['provider'] == 'claude');
      expect(claude['pipe_discount_percent'], 60);
    });

    test('suggestResponse uses default model capability budget gates', () {
      final r = suggestResponse(
        [
          _q(
            'antigravity',
            [QuotaWindow(label: 'weekly', usedPercent: 10)],
            modelQuotas: const [
              ModelQuota(model: 'gemini', usedPercent: 100),
              ModelQuota(model: 'Gemini 3 Flash', usedPercent: 0),
            ],
          ),
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 40)]),
        ],
        _now,
      );

      expect((r['recommended'] as Map)['provider'], 'claude');
      final antigravity = (r['ranked'] as List<Object?>)
          .cast<Map<String, dynamic>>()
          .firstWhere((entry) => entry['provider'] == 'antigravity');
      expect(antigravity['available'], isFalse);
      expect(antigravity['capability_budget_limited'], isTrue);
    });

    test('availabilityResponse answers for a known provider', () {
      final r = availabilityResponse(_fixture(), _now, 'CLAUDE', null);
      expect(r['provider'], 'claude');
      expect(r['source_class'], 'authoritative_live');
      expect(r['available'], isTrue);
      expect(r['headroom_percent'], 80);
    });

    test(
        'availabilityResponse selects a live account after a spent first match',
        () {
      final r = availabilityResponse(
        [
          _accountQ('claude', 'spent', 100),
          _accountQ('claude', 'live', 20),
        ],
        _now,
        'claude',
        null,
      );

      expect(r['account'], 'live');
      expect(r['available'], isTrue);
      expect(r['headroom_percent'], 80);
    });

    test('availabilityResponse resolves equal accounts by stable account key',
        () {
      for (final accounts in const [
        ['zeta', 'alpha'],
        ['alpha', 'zeta'],
      ]) {
        final r = availabilityResponse(
          [
            _accountQ('claude', accounts[0], 20),
            _accountQ('claude', accounts[1], 20),
          ],
          _now,
          'claude',
          null,
        );

        expect(r['account'], 'alpha');
      }
    });

    test('availabilityResponse preserves an exact spent account request', () {
      final r = availabilityResponse(
        [
          _accountQ('claude', 'spent', 100),
          _accountQ('claude', 'live', 20),
        ],
        _now,
        'claude',
        'spent',
      );

      expect(r['account'], 'spent');
      expect(r['available'], isFalse);
      expect(r['headroom_percent'], 0);
    });

    test(
        'availabilityResponse and mostHeadroomResponse surface open partial pool',
        () {
      final partial = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'user@example.com',
        asOf: _now,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 2, resetsAt: _now + 3600),
          QuotaWindow(
            label: 'weekly',
            usedPercent: 100,
            resetsAt: _now + 3 * 86400,
          ),
        ],
        modelQuotas: const [
          ModelQuota(
            model: 'Claude and GPT models',
            usedPercent: 100,
            resetsAt: _now + 3 * 86400,
            windowLabel: 'weekly',
          ),
          ModelQuota(
            model: 'Gemini Models',
            usedPercent: 2,
            resetsAt: _now + 3600,
            windowLabel: '5h',
          ),
        ],
      );
      final check = availabilityResponse([partial], _now, 'antigravity', null);
      expect(check['available'], isTrue);
      expect(check['partial_pool'], isTrue);
      expect(check['headroom_percent'], 98);
      expect(check['resets_at'], _now + 3600);

      final top = mostHeadroomResponse([partial], _now);
      expect(top['provider'], 'antigravity');
      expect(top['headroom_percent'], 98);
      expect(top['resets_at'], _now + 3600);
    });

    test('availabilityResponse does not treat stale quota as available', () {
      final r = availabilityResponse(
        [
          _q(
            'grok',
            [QuotaWindow(label: 'weekly', usedPercent: 66)],
          ).asStale('provider metadata endpoint unavailable'),
        ],
        _now,
        'grok',
        null,
      );
      expect(r['provider'], 'grok');
      expect(r['available'], isFalse);
      expect(r['stale'], isTrue);
      expect(r['headroom_percent'], 34);
      expect(r['error'], 'provider metadata endpoint unavailable');
    });

    test('availabilityResponse does not treat stale local runtime as available',
        () {
      final stale = _local('ollama').asStale('runtime not rechecked');

      final r = availabilityResponse([stale], _now, 'ollama', null);

      expect(r['provider'], 'ollama');
      expect(r['available'], isFalse);
      expect(r['stale'], isTrue);
    });

    test('availabilityResponse carries additive provider-drift evidence', () {
      final trusted = _q(
        'claude',
        [QuotaWindow(label: 'weekly', usedPercent: 40)],
      );
      final r = availabilityResponse(
        [trusted.withProviderDrift('weekly reset moved earlier', _now - 30)],
        _now,
        'claude',
        null,
      );

      expect(r['available'], isFalse);
      expect(r['stale'], isTrue);
      expect(r['headroom_percent'], 60);
      expect(r['drift_reason'], 'weekly reset moved earlier');
      expect(r['drift_observed_at'], _now - 30);
    });

    test(
      'availabilityResponse treats rounded-one-percent headroom as unavailable',
      () {
        final r = availabilityResponse([
          _q(
            'claude',
            [QuotaWindow(label: '5h', usedPercent: 98.6)],
          ),
        ], _now, 'claude', null);
        expect(r['provider'], 'claude');
        expect(r['available'], isFalse);
        expect(r['headroom_percent'], closeTo(1.4, 1e-9));
      },
    );

    test('availabilityResponse flags an unknown provider', () {
      expect(
        availabilityResponse(_fixture(), _now, 'nope', null)['error'],
        'unknown provider',
      );
      expect(
        availabilityResponse(_fixture(), _now, null, null)['error'],
        'provider is required',
      );
    });
  });

  group('registered server (real round-trip)', () {
    late McpServer server;
    late McpClient client;
    late QuotaResourceSubscriptionHub subscriptions;

    Future<void> connect(
      List<ProviderQuota> snapshot, {
      SnapshotProvider? snapshotProvider,
      ProfileLoader profileLoader = _noProfile,
      CachedSnapshotProvider cachedSnapshot = emptyCachedSnapshot,
      RouteLeaseStore leaseStore = const NoopRouteLeaseStore(),
      BurnProvider? burnProvider,
      bool enableSubscriptionTimers = false,
      int Function()? now,
      Map<String, List<ModelInfo>> catalog = const {
        'claude': [
          ModelInfo(
            id: 'claude-test',
            contextTokens: 200000,
            reasoning: 'reasoning',
            tier: 'standard',
            tools: true,
          ),
        ],
        'codex': [
          ModelInfo(
            id: 'codex-test',
            contextTokens: 200000,
            reasoning: 'reasoning',
            tier: 'standard',
            tools: true,
          ),
        ],
      },
    }) async {
      final serverT = _PairedTransport();
      final clientT = _PairedTransport();
      serverT.peer = clientT;
      clientT.peer = serverT;

      server = McpServer(
        const Implementation(name: 'quotabot', version: 'test'),
        options: McpServerOptions(
          protocol: McpProtocol.legacy,
          capabilities: ServerCapabilities(
            tools: ServerCapabilitiesTools(),
            resources: ServerCapabilitiesResources(),
          ),
        ),
      );
      subscriptions = registerQuotabotTools(
        server,
        snapshot: snapshotProvider ?? () async => snapshot,
        burnByProvider:
            burnProvider ?? ((providers, now) => const <String, BurnStat>{}),
        cachedSnapshot: cachedSnapshot,
        leaseStore: leaseStore,
        enableSubscriptionTimers: enableSubscriptionTimers,
        now: now ?? () => _now,
        profileLoader: profileLoader,
        catalog: catalog,
      );
      await server.connect(serverT);

      client = McpClient(const Implementation(name: 'test', version: '1.0.0'));
      await client.connect(clientT);
      expect(client.getProtocolVersion(), '2025-11-25');
    }

    tearDown(() async {
      await client.close();
      await server.close();
    });

    void isolateAdmissionMetadata() {
      final directory = Directory.systemTemp.createTempSync('mcp_admission_');
      setQuotabotDirOverrideForTesting(directory);
      addTearDown(() {
        setQuotabotDirOverrideForTesting(null);
        directory.deleteSync(recursive: true);
      });
    }

    test('request admission survives real MCP schemas and rejects route advice',
        () async {
      isolateAdmissionMetadata();
      await connect([
        ProviderQuota(
          provider: 'codex',
          displayName: 'Codex',
          account: 'a',
          asOf: _now,
          requestAdmission: RequestAdmission.denied,
          windows: [
            QuotaWindow(label: 'weekly', usedPercent: 50, resetsAt: _now + 3600)
          ],
        ),
      ]);
      final quotas =
          await client.callTool(const CallToolRequest(name: 'list_quotas'));
      expect(quotas.isError, isFalse);
      final provider =
          (quotas.structuredContent!['providers'] as List).single as Map;
      expect(provider['request_admission'], 'denied');
      expect((provider['windows'] as List).single['used_percent'], 50);
      final availability = await client.callTool(const CallToolRequest(
          name: 'check_provider_availability',
          arguments: {'provider': 'codex'}));
      expect(availability.isError, isFalse);
      expect(availability.structuredContent!['request_admission'], 'denied');
      expect(availability.structuredContent!['available'], isFalse);
      expect(availability.structuredContent!['headroom_percent'], 50);
      final headroom = await client
          .callTool(const CallToolRequest(name: 'provider_with_most_headroom'));
      expect(headroom.isError, isFalse);
      expect(headroom.structuredContent!['provider'], isNull);
      final models = await client.callTool(const CallToolRequest(
          name: 'list_models', arguments: {'budget': 'any'}));
      expect(models.isError, isFalse);
      final model = (models.structuredContent!['models'] as List).single as Map;
      expect(model['request_admission'], 'denied');
      expect(model['available'], isFalse);
      expect(model['headroom_percent'], 50);
      final suggested =
          await client.callTool(const CallToolRequest(name: 'suggest_model'));
      expect(suggested.isError, isFalse);
      expect(suggested.structuredContent!['recommended'], isNull);
      expect(suggested.structuredContent!['reason'],
          contains('request admission'));
      final route = await client
          .callTool(const CallToolRequest(name: 'suggest_provider'));
      expect(route.isError, isFalse);
      expect(route.structuredContent!['recommended'], isNull);
      expect(route.structuredContent!['decision_code'], 'request_blocked');
      final rejected =
          ((route.structuredContent!['receipt'] as Map)['alternatives'] as List)
              .single as Map;
      expect(rejected['request_admission'], 'denied');
      expect(rejected['verdict'], 'request_denied');
    });

    for (final explicit in [false, true]) {
      for (final scope in [
        'shared denied',
        'shared unresolved',
        'model denied'
      ]) {
        test(
            'request admission $scope blocks ${explicit ? "explicit" : "auto"} lease creation and reuse',
            () async {
          isolateAdmissionMetadata();
          var admission = RequestAdmission.allowed;
          final store =
              InMemoryRouteLeaseStore(idFactory: () => 'admission-lease');
          ProviderQuota snapshot() => ProviderQuota(
                provider: 'codex',
                displayName: 'Codex',
                account: 'a',
                asOf: _now,
                requestAdmission: scope == 'model denied'
                    ? RequestAdmission.allowed
                    : admission,
                windows: [
                  QuotaWindow(
                      label: 'weekly', usedPercent: 50, resetsAt: _now + 3600)
                ],
                modelQuotas: scope == 'model denied'
                    ? [
                        ModelQuota(
                          model: 'codex-test',
                          usedPercent: 10,
                          resetsAt: _now + 3600,
                          requestAdmission: admission,
                        )
                      ]
                    : const [],
              );
          await connect([],
              snapshotProvider: () async => [snapshot()], leaseStore: store);
          final arguments = <String, dynamic>{
            if (explicit) 'provider': 'codex',
            'idempotency_key': 'admission-retry',
          };
          final first = await client.callTool(
              CallToolRequest(name: 'reserve_provider', arguments: arguments));
          expect(first.isError, isFalse);
          expect(first.structuredContent!['reserved'], isTrue);
          admission = scope == 'shared unresolved'
              ? RequestAdmission.unresolved
              : RequestAdmission.denied;
          final retry = await client.callTool(
              CallToolRequest(name: 'reserve_provider', arguments: arguments));
          expect(retry.isError, isFalse);
          expect(retry.structuredContent!['reserved'], isFalse);
          expect(retry.structuredContent!['reused'], isFalse);
          expect(retry.structuredContent!['lease'], isNull);
          final fresh = await client
              .callTool(CallToolRequest(name: 'reserve_provider', arguments: {
            ...arguments,
            'idempotency_key': 'new-admission-retry',
          }));
          expect(fresh.isError, isFalse);
          expect(fresh.structuredContent!['reserved'], isFalse);
          expect(store.active(_now), hasLength(1),
              reason:
                  'denial prevents reuse or a new lease; existing ledger remains intact');
        });
      }
    }

    test('upstream model evidence survives real MCP output and budget gates',
        () async {
      await connect([
        ProviderQuota(
          provider: 'ollama',
          displayName: 'Ollama',
          account: 'fixture',
          asOf: _now,
          kind: ProviderQuotaKind.local,
          active: true,
          models: const [
            ModelInfo(
                id: 'declared-alias',
                local: true,
                loaded: true,
                upstreamRouting: UpstreamRouting.declared),
            ModelInfo(
                id: 'unresolved-alias',
                local: true,
                loaded: true,
                upstreamRouting: UpstreamRouting.unresolved),
          ],
        )
      ]);
      final inspected = await client.callTool(const CallToolRequest(
          name: 'list_models', arguments: {'budget': 'any'}));
      expect(inspected.isError, isFalse);
      final models = inspected.structuredContent!['models'] as List;
      expect(models, hasLength(2));
      final declared =
          models.singleWhere((model) => model['id'] == 'declared-alias') as Map;
      final unresolved = models
          .singleWhere((model) => model['id'] == 'unresolved-alias') as Map;
      expect(declared['upstream_routing'], 'declared');
      expect(declared['execution_location'], 'remote');
      expect(declared['available'], isTrue);
      expect(unresolved['upstream_routing'], 'unresolved');
      expect(unresolved['execution_location'], 'remote');
      expect(unresolved['available'], isFalse);
      for (final model in [declared, unresolved]) {
        expect(model, isNot(contains('local_readiness')));
        expect(model, isNot(contains('hardware_fit')));
        expect(model, isNot(contains('headroom_percent')));
        expect(model['quota_backed'], isFalse);
      }
      for (final budget in ['local', 'quota']) {
        final filtered = await client.callTool(CallToolRequest(
            name: 'list_models', arguments: {'budget': budget}));
        expect(filtered.isError, isFalse);
        expect(filtered.structuredContent!['models'], isEmpty);
      }
      final routed = await client.callTool(const CallToolRequest(
          name: 'suggest_provider', arguments: {'local_first': true}));
      expect(routed.isError, isFalse);
      expect(routed.structuredContent!['recommended'], isNull);
      expect((routed.structuredContent!['fallback'] as Map)['kind'],
          'passthrough');
      final modelSuggestion = await client.callTool(const CallToolRequest(
          name: 'suggest_model', arguments: {'budget': 'any'}));
      expect(modelSuggestion.isError, isFalse);
      expect(modelSuggestion.structuredContent!['reason'],
          contains('execution location and cost are unverified'));
    });

    test(
        'unknown residency survives MCP tools and their declared output schema',
        () async {
      await connect([
        ProviderQuota(
          provider: 'ollama',
          displayName: 'Ollama',
          account: 'fixture',
          asOf: _now,
          kind: ProviderQuotaKind.local,
          models: const [
            ModelInfo(
              id: 'unobserved',
              local: true,
              loadedStateKnown: false,
              contextTokens: 131072,
              tools: true,
            ),
          ],
        ),
      ]);
      final tools = await client.listTools();
      final listing =
          tools.tools.singleWhere((tool) => tool.name == 'list_models');
      final properties = listing.outputSchema!.toJson()['properties'] as Map;
      final modelProperties = (((properties['models'] as Map)['items']
          as Map)['properties'] as Map);
      expect((modelProperties['loaded_state_known'] as Map)['type'], 'boolean');
      expect((modelProperties['hardware_fit_basis'] as Map)['enum'],
          contains('load_state_unreported'));
      for (final name in ['list_models', 'suggest_model']) {
        final result = await client.callTool(CallToolRequest(
          name: name,
          arguments: const {'budget': 'local', 'require_tools': true},
        ));
        expect(result.isError, isFalse);
        final payload = result.structuredContent!;
        final model = name == 'list_models'
            ? (payload['models'] as List).single as Map
            : payload['recommended'] as Map;
        expect(model['loaded_state_known'], isFalse);
        expect(model['execution_location'], 'unknown');
        expect(model, isNot(contains('loaded')));
        expect(model, isNot(contains('local_readiness')));
        expect(model['available'], isTrue);
        expect(model['hardware_fit'], 'unknown');
        expect(model['hardware_fit_basis'], 'load_state_unreported');
        final filtered = await client.callTool(CallToolRequest(
          name: name,
          arguments: const {'budget': 'local', 'min_context': 65536},
        ));
        expect(filtered.isError, isFalse);
        expect(
            filtered.structuredContent![
                name == 'list_models' ? 'models' : 'recommended'],
            name == 'list_models' ? isEmpty : isNull);
      }
    });

    test('tool annotations reflect live collection and local writes', () async {
      await connect(_fixture());
      final tools = await client.listTools();
      final byName = {for (final t in tools.tools) t.name: t};
      expect(
        byName.keys,
        containsAll([
          'list_quotas',
          'provider_with_most_headroom',
          'suggest_provider',
          'decide_now',
          'reserve_provider',
          'release_provider',
          'renew_lease',
          'report_outcome',
          'check_provider_availability',
        ]),
      );
      const liveCollectionTools = {
        'list_quotas',
        'provider_with_most_headroom',
        'suggest_provider',
        'reserve_provider',
        'list_models',
        'suggest_model',
        'check_provider_availability',
      };
      for (final t in tools.tools) {
        if (liveCollectionTools.contains(t.name)) {
          expect(t.annotations?.readOnlyHint, isFalse, reason: t.name);
          expect(t.annotations?.idempotentHint, isFalse, reason: t.name);
          expect(t.annotations?.openWorldHint, isTrue, reason: t.name);
        } else if (t.name == 'release_provider') {
          expect(t.annotations?.readOnlyHint, isFalse, reason: t.name);
          expect(t.annotations?.idempotentHint, isTrue, reason: t.name);
          expect(t.annotations?.openWorldHint, isFalse, reason: t.name);
        } else if (t.name == 'decide_now' ||
            t.name == 'renew_lease' ||
            t.name == 'report_outcome') {
          expect(t.annotations?.readOnlyHint, isFalse, reason: t.name);
          expect(t.annotations?.idempotentHint, isFalse, reason: t.name);
          expect(t.annotations?.openWorldHint, isFalse, reason: t.name);
        } else {
          fail('unclassified MCP tool annotations: ${t.name}');
        }
        expect(t.annotations?.destructiveHint, isFalse, reason: t.name);
        expect(t.outputSchema, isNotNull, reason: t.name);
      }
      final listModelsProperties = byName['list_models']!
          .outputSchema!
          .toJson()['properties'] as Map<String, dynamic>;
      final modelProperties = (((listModelsProperties['models'] as Map)['items']
          as Map)['properties'] as Map);
      expect(
        modelProperties.keys,
        containsAll([
          'size_bytes',
          'vram_bytes',
          'quant',
          'hardware_fit',
          'hardware_fit_basis',
          'estimated_memory_bytes',
          'fit_available_bytes',
          'fit_total_bytes',
          'hardware_observed_at',
          'execution_location',
          'drift_reason',
          'drift_observed_at',
        ]),
      );
      final quotaProperties = byName['list_quotas']!
          .outputSchema!
          .toJson()['properties'] as Map<String, dynamic>;
      final providerProperties =
          (((quotaProperties['providers'] as Map)['items'] as Map)['properties']
              as Map);
      expect(
        providerProperties.keys,
        containsAll([
          'drift_reason',
          'drift_observed_at',
          'local_hardware',
        ]),
      );
      final modelQuotaProperties = (((providerProperties['model_quotas']
          as Map)['items'] as Map)['properties'] as Map);
      expect(modelQuotaProperties, contains('window_label'));
      final modelQuotaWindowLabel = modelQuotaProperties['window_label'] as Map;
      expect(modelQuotaWindowLabel['minLength'], 1);
      expect(
        modelQuotaWindowLabel['maxLength'],
        kMaxModelQuotaWindowLabelCharacters,
      );
      final suggestModelProperties = byName['suggest_model']!
          .outputSchema!
          .toJson()['properties'] as Map<String, dynamic>;
      expect(
        suggestModelProperties.keys,
        containsAll(['use_expiring_quota', 'expiring_quota']),
      );
      final listModelsInput = byName['list_models']!
          .inputSchema
          .toJson()['properties'] as Map<String, dynamic>;
      final suggestModelInput = byName['suggest_model']!
          .inputSchema
          .toJson()['properties'] as Map<String, dynamic>;
      expect(listModelsInput, isNot(contains('use_expiring_quota')));
      expect(suggestModelInput, contains('use_expiring_quota'));
      expect(
        byName['list_models']!.description,
        allOf(
          contains('providers represented in the current registry'),
          contains('excludes cloud-offloaded models'),
          contains('declared or unresolved upstream routing'),
          contains('does not prove execution location'),
          isNot(contains('every model')),
        ),
      );
      expect(
        byName['list_quotas']!.description,
        allOf(
          contains(
            'normalized quota and runtime evidence for every connected provider',
          ),
          contains('source_class, ok/stale'),
          isNot(contains('(Codex, Claude')),
        ),
      );
      expect(
        byName['suggest_model']!.description,
        allOf(
          contains('does not compare model prices'),
          isNot(contains('cheapest model')),
        ),
      );
      expect(
        byName['reserve_provider']!.description,
        allOf(
          contains('Target selection performs live metadata collection'),
          contains('never calls a model'),
          isNot(contains('writes only local metadata')),
        ),
      );
      final suggestProviderInput = byName['suggest_provider']!
          .inputSchema
          .toJson()['properties'] as Map<String, dynamic>;
      expect(
        suggestProviderInput.keys,
        containsAll([
          'cost_penalties',
          'cost_weight',
          'quota_stretch',
          'quota_stretch_threshold_percent',
          'task',
          'min_context',
          'require_reasoning',
          'budget',
        ]),
      );
      final suggestProviderOutput = byName['suggest_provider']!
          .outputSchema!
          .toJson()['properties'] as Map<String, dynamic>;
      expect(
        suggestProviderOutput.keys,
        containsAll(['cost_weight', 'quota_stretch_threshold_percent']),
      );
      final candidateProperties = (((suggestProviderOutput['ranked']
          as Map)['items'] as Map)['properties'] as Map);
      expect(
        candidateProperties.keys,
        containsAll(['drift_reason', 'drift_observed_at']),
      );
      final availabilityProperties = byName['check_provider_availability']!
          .outputSchema!
          .toJson()['properties'] as Map<String, dynamic>;
      expect(availabilityProperties, contains('error'));
      final decideProperties = byName['decide_now']!
          .outputSchema!
          .toJson()['properties'] as Map<String, dynamic>;
      expect(decideProperties, contains('snapshot_stale_scope'));
      expect(
        byName['decide_now']!.description,
        allOf(
          contains('whole snapshot after any profile, account, and exclude'),
          contains('provider-level staleness'),
          isNot(contains('fleet-wide')),
        ),
      );
      for (final name in [
        'list_quotas',
        'provider_with_most_headroom',
        'suggest_provider',
        'decide_now',
        'reserve_provider',
        'list_models',
        'suggest_model',
        'check_provider_availability',
      ]) {
        final properties = byName[name]!.inputSchema.toJson()['properties']
            as Map<String, dynamic>;
        final account = properties['account'] as Map<String, dynamic>;
        expect(account['minLength'], 1, reason: name);
        expect(
          account['maxLength'],
          maxExactAccountSelectorCharacters,
          reason: name,
        );
      }
      for (final name in [
        'suggest_provider',
        'decide_now',
        'list_models',
        'suggest_model'
      ]) {
        final properties =
            byName[name]!.inputSchema.toJson()['properties'] as Map;
        for (final flag in [
          'require_tools',
          'require_vision',
          'require_reasoning'
        ]) {
          expect((properties[flag] as Map)['description'],
              contains('False or omitted'),
              reason: '$name.$flag');
        }
      }
      for (final name in ['reserve_provider', 'check_provider_availability']) {
        final properties = byName[name]!.inputSchema.toJson()['properties']
            as Map<String, dynamic>;
        final provider = properties['provider'] as Map<String, dynamic>;
        expect(provider['minLength'], 1, reason: name);
        expect(
          provider['maxLength'],
          maxExactProviderSelectorCharacters,
          reason: name,
        );
        expect(provider['pattern'], isNotEmpty, reason: name);
      }
      final reserveProperties = byName['reserve_provider']!
          .inputSchema
          .toJson()['properties'] as Map<String, dynamic>;
      final idempotency =
          reserveProperties['idempotency_key'] as Map<String, dynamic>;
      expect(idempotency['minLength'], minIdempotencyKeyCharacters);
      expect(idempotency['maxLength'], maxIdempotencyKeyCharacters);
      expect(idempotency['pattern'], isNotEmpty);
    });

    // A schema/payload mismatch makes the server (and the client) raise, so a
    // clean call across the wire is proof the structuredContent conforms.
    test('each tool returns schema-valid structured content', () async {
      await connect(_fixture());

      final quotas = await client.callTool(
        const CallToolRequest(name: 'list_quotas'),
      );
      expect(quotas.isError, isFalse);
      expect(quotas.structuredContent?['schema'], 'quotabot.v1');

      final headroom = await client.callTool(
        const CallToolRequest(name: 'provider_with_most_headroom'),
      );
      expect(headroom.structuredContent?['provider'], 'claude');

      final suggest = await client.callTool(
        const CallToolRequest(name: 'suggest_provider'),
      );
      expect(suggest.structuredContent?['schema'], 'quotabot.suggest.v1');
      expect(
        (suggest.structuredContent?['recommended'] as Map)['provider'],
        'claude',
      );

      final localFirst = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'local_first': true},
        ),
      );
      expect(localFirst.structuredContent?['routing_policy'], 'local_first');
      expect(
        (localFirst.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );

      final quotaStretch = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {
            'quota_stretch': true,
            'quota_stretch_threshold_percent': 30,
            'exclude': ['claude'],
          },
        ),
      );
      expect(
          quotaStretch.structuredContent?['routing_policy'], 'quota_stretch');
      expect(
        quotaStretch.structuredContent?['quota_stretch_threshold_percent'],
        30.0,
      );
      expect(
        (quotaStretch.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );

      final known = await client.callTool(
        const CallToolRequest(
          name: 'check_provider_availability',
          arguments: {'provider': 'claude'},
        ),
      );
      expect(known.structuredContent?['available'], isTrue);

      final unknown = await client.callTool(
        const CallToolRequest(
          name: 'check_provider_availability',
          arguments: {'provider': 'nope'},
        ),
      );
      expect(unknown.structuredContent?['error'], 'unknown provider');

      final models = await client.callTool(
        const CallToolRequest(name: 'list_models'),
      );
      expect(models.structuredContent?['schema'], 'quotabot.models.v1');
      expect(models.structuredContent?['budget_policy'], 'any');
      // The fixture catalog gives claude one model, gated by its live budget.
      final list = models.structuredContent?['models'] as List;
      final claude = list.firstWhere((m) => (m as Map)['id'] == 'claude-test');
      expect((claude as Map)['provider'], 'claude');
      expect(claude['headroom_percent'], 80);

      // A capability filter the fixture model does not meet excludes it.
      final filtered = await client.callTool(
        const CallToolRequest(
          name: 'list_models',
          arguments: {'require_vision': true},
        ),
      );
      expect(filtered.structuredContent?['models'], isEmpty);

      final localOnly = await client.callTool(
        const CallToolRequest(
          name: 'list_models',
          arguments: {'budget': 'local'},
        ),
      );
      expect(localOnly.structuredContent?['budget_policy'], 'local');
      final localModels = localOnly.structuredContent?['models'] as List;
      expect(localModels, hasLength(1));
      expect((localModels.single as Map)['provider'], 'ollama');
      expect((localModels.single as Map)['id'], 'local-test');

      final pick = await client.callTool(
        const CallToolRequest(name: 'suggest_model'),
      );
      expect(pick.structuredContent?['schema'], 'quotabot.suggest_model.v1');
      expect(pick.structuredContent?['budget_policy'], 'quota');
      final pickedModel = pick.structuredContent?['recommended'] as Map;
      expect(pickedModel['id'], 'local-test');
      expect(pickedModel['provider'], 'ollama');

      final unrestrictedPick = await client.callTool(
        const CallToolRequest(
          name: 'suggest_model',
          arguments: {'budget': 'any'},
        ),
      );
      expect(unrestrictedPick.structuredContent?['budget_policy'], 'any');

      final badBudget = await client.callTool(
        const CallToolRequest(
          name: 'suggest_model',
          arguments: {'budget': 'paid_api'},
        ),
      );
      expect(badBudget.isError, isFalse);
      expect(
        badBudget.structuredContent?['error'],
        'unknown budget policy: "paid_api"',
      );
      expect(badBudget.structuredContent?['ranked'], isEmpty);

      // Back-compat: structured tools also serialize a text content block.
      expect(quotas.content, isNotEmpty);
    });

    test('list_quotas schema accepts additive provider-drift evidence',
        () async {
      final trusted = _q(
        'claude',
        [QuotaWindow(label: 'weekly', usedPercent: 40)],
      );
      await connect([
        trusted.withProviderDrift('weekly reset moved earlier', _now - 30),
      ]);

      final quotas = await client.callTool(
        const CallToolRequest(name: 'list_quotas'),
      );

      expect(quotas.isError, isFalse);
      final provider =
          (quotas.structuredContent?['providers'] as List).single as Map;
      expect(provider['stale'], isTrue);
      expect(provider['drift_reason'], 'weekly reset moved earlier');
      expect(provider['drift_observed_at'], _now - 30);
    });

    test('agent routing tools preserve provider-drift evidence', () async {
      final trusted = ProviderQuota(
        provider: 'claude',
        displayName: 'claude',
        account: 'a',
        asOf: _now - 60,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 40),
        ],
      );
      final drifted = trusted.withProviderDrift(
        'weekly reset moved earlier',
        _now - 30,
      );
      await connect(
        [drifted],
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: [drifted],
          asOf: drifted.asOf,
          source: 'disk',
        ),
      );

      final suggestion = await client.callTool(
        const CallToolRequest(name: 'suggest_provider'),
      );
      expect(suggestion.isError, isFalse);
      expect(suggestion.structuredContent?['recommended'], isNull);
      expect(
          suggestion.structuredContent?['reason'], contains('Provider drift'));
      final route =
          (suggestion.structuredContent?['ranked'] as List).single as Map;
      expect(route['available'], isFalse);
      expect(route['drift_reason'], 'weekly reset moved earlier');
      expect(route['drift_observed_at'], _now - 30);

      final decision = await client.callTool(
        const CallToolRequest(name: 'decide_now'),
      );
      expect(decision.isError, isFalse);
      expect(decision.structuredContent?['recommended'], isNull);
      expect(decision.structuredContent?['reason'], contains('Provider drift'));
      final cachedRoute =
          (decision.structuredContent?['ranked'] as List).single as Map;
      expect(cachedRoute['drift_reason'], 'weekly reset moved earlier');
      expect(cachedRoute['drift_observed_at'], _now - 30);

      final models = await client.callTool(
        const CallToolRequest(name: 'list_models'),
      );
      expect(models.isError, isFalse);
      final model = (models.structuredContent?['models'] as List).single as Map;
      expect(model['available'], isFalse);
      expect(model['drift_reason'], 'weekly reset moved earlier');
      expect(model['drift_observed_at'], _now - 30);

      final modelSuggestion = await client.callTool(
        const CallToolRequest(name: 'suggest_model'),
      );
      expect(modelSuggestion.isError, isFalse);
      expect(modelSuggestion.structuredContent?['recommended'], isNull);
      expect(
        modelSuggestion.structuredContent?['reason'],
        contains('provider drift'),
      );
      final rankedModel =
          (modelSuggestion.structuredContent?['ranked'] as List).single as Map;
      expect(rankedModel['drift_reason'], 'weekly reset moved earlier');
      expect(rankedModel['drift_observed_at'], _now - 30);
    });

    test('invalid routing filters fail before live collection', () async {
      var liveCalls = 0;
      await connect(
        const [],
        snapshotProvider: () async {
          liveCalls += 1;
          return _fixture();
        },
      );

      final invalidTask = await client.callTool(
        const CallToolRequest(
          name: 'list_models',
          arguments: {'task': 'banana'},
        ),
      );
      expect(invalidTask.isError, isFalse);
      expect(invalidTask.structuredContent?['error'], contains('task must be'));

      final invalidContext = await client.callTool(
        const CallToolRequest(
          name: 'suggest_model',
          arguments: {'min_context': 0},
        ),
      );
      expect(invalidContext.isError, isFalse);
      expect(
        invalidContext.structuredContent?['error'],
        contains('min_context must be'),
      );

      final emptyBudget = await client.callTool(
        const CallToolRequest(
          name: 'list_models',
          arguments: {'budget': ''},
        ),
      );
      expect(emptyBudget.isError, isFalse);
      expect(
        emptyBudget.structuredContent?['error'],
        'unknown budget policy: ""',
      );

      final invertedTiers = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {
            'tier_floor': 'flagship',
            'tier_ceiling': 'light',
          },
        ),
      );
      expect(invertedTiers.isError, isFalse);
      expect(
        invertedTiers.structuredContent?['error'],
        contains('tier_floor cannot be higher'),
      );

      final invalidCost = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'cost_weight': 11},
        ),
      );
      expect(invalidCost.isError, isFalse);
      expect(invalidCost.structuredContent?['error'], contains('cost_weight'));

      final ambiguousPolicy = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'local_first': true, 'quota_stretch': true},
        ),
      );
      expect(ambiguousPolicy.isError, isFalse);
      expect(
        ambiguousPolicy.structuredContent?['error'],
        contains('mutually exclusive'),
      );

      final invalidThreshold = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {
            'quota_stretch': true,
            'quota_stretch_threshold_percent': 51,
          },
        ),
      );
      expect(invalidThreshold.isError, isFalse);
      expect(
        invalidThreshold.structuredContent?['error'],
        contains('between 20 and 50'),
      );
      expect(liveCalls, 0);
    });

    test('suggest_provider applies explicit cost policy', () async {
      await connect([
        _q('claude', [
          QuotaWindow(label: 'weekly', usedPercent: 20),
        ]),
        _q('codex', [
          QuotaWindow(label: 'weekly', usedPercent: 30),
        ]),
      ]);

      final suggestion = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {
            'cost_penalties': {'claude': 1},
          },
        ),
      );

      expect(suggestion.structuredContent?['cost_weight'], 1.0);
      expect(
        (suggestion.structuredContent?['recommended']
            as Map<String, dynamic>)['provider'],
        'codex',
      );
      final ranked = suggestion.structuredContent?['ranked'] as List<Object?>;
      final claude = ranked.cast<Map<String, dynamic>>().firstWhere(
            (entry) => entry['provider'] == 'claude',
          );
      expect(claude['cost_penalty'], 1.0);
      expect(claude['cost_discount'], 0.5);
    });

    test('suggest_provider uses the injected model catalog', () async {
      await connect(
        _fixture(),
        catalog: const {
          'claude': [
            ModelInfo(id: 'claude-test', contextTokens: 200000, tools: true),
          ],
        },
      );

      final suggestion = await client.callTool(
        const CallToolRequest(name: 'suggest_provider'),
      );

      expect(
        (suggestion.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );
      final rankedRoutes = suggestion.structuredContent?['ranked'] as List;
      final claude = rankedRoutes
          .cast<Map<String, dynamic>>()
          .firstWhere((route) => route['provider'] == 'claude');
      expect(claude['capability_limited'], isTrue);

      final typoSuggestion = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'task': 'typo'},
        ),
      );
      expect(typoSuggestion.structuredContent?['recommended'], isNull);
      expect(typoSuggestion.structuredContent?['error'], contains('task must'));
    });

    test('suggest_provider applies supplied provider-route task context',
        () async {
      await connect(
        _fixture(),
        catalog: const {
          'claude': [
            ModelInfo(
              id: 'claude-test',
              contextTokens: 200000,
              tier: 'standard',
              tools: true,
            ),
          ],
        },
      );

      final suggestion = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'task': 'simple'},
        ),
      );

      expect(
        (suggestion.structuredContent?['recommended'] as Map)['provider'],
        'claude',
      );
      final rankedRoutes = suggestion.structuredContent?['ranked'] as List;
      final claude = rankedRoutes
          .cast<Map<String, dynamic>>()
          .firstWhere((route) => route['provider'] == 'claude');
      expect(claude.containsKey('capability_limited'), isFalse);
    });

    test('live and cached provider profiles cannot bypass local capabilities',
        () async {
      final snapshot = _fixture();
      await connect(
        snapshot,
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: snapshot,
          asOf: _now,
          source: 'memory',
        ),
        catalog: const {
          'claude': [
            ModelInfo(
              id: 'claude-test',
              contextTokens: 200000,
              vision: true,
              reasoning: 'reasoning',
              tier: 'standard',
            ),
          ],
        },
      );

      for (final tool in const ['suggest_provider', 'decide_now']) {
        for (final profile in const [
          {'require_vision': true, 'local_first': true},
          {'task': 'hard', 'local_first': true},
        ]) {
          final response = await client.callTool(
            CallToolRequest(name: tool, arguments: profile),
          );
          expect(response.isError, isNot(true));
          expect(
            (response.structuredContent?['recommended'] as Map)['provider'],
            'claude',
          );
          final local = (response.structuredContent?['ranked'] as List)
              .cast<Map<String, dynamic>>()
              .singleWhere((candidate) => candidate['local'] == true);
          expect(local['available'], isFalse);
          expect(local['capability_limited'], isTrue);
          expect(
            (response.structuredContent?['fallback'] as Map)['kind'],
            isNot('local'),
          );
        }
      }
    });

    test('suggest_model can prefer expiring included quota when requested',
        () async {
      final snapshot = [
        _q('claude', [
          QuotaWindow(
            label: 'weekly',
            usedPercent: 10,
            resetsAt: _now + 10 * 3600,
          ),
        ]),
        ProviderQuota(
          provider: 'ollama',
          displayName: 'ollama',
          account: 'local',
          asOf: _now,
          kind: ProviderQuotaKind.local,
          models: const [ModelInfo(id: 'qwen', local: true)],
        ),
      ];
      await connect(
        snapshot,
        burnProvider: (providers, now) => const {
          'claude': BurnStat(perHour: 2, samples: 8),
        },
      );

      final pick = await client.callTool(
        const CallToolRequest(
          name: 'suggest_model',
          arguments: {'use_expiring_quota': true},
        ),
      );

      expect(pick.structuredContent?['use_expiring_quota'], isTrue);
      expect(
        (pick.structuredContent?['recommended'] as Map)['provider'],
        'claude',
      );
      expect(
        pick.structuredContent?['expiring_quota']['projected_waste_percent'],
        70.0,
      );
      expect(pick.structuredContent?['expiring_quota']['account'], 'a');
    });

    test('profile arguments filter tools without changing default calls',
        () async {
      await connect(
        _fixture(),
        profileLoader: (name) => switch (name) {
          'local' => const QuotaProfile(
              name: 'local',
              routingPolicy: ProfileRoutingPolicy.localOnly,
            ),
          'stretch' => const QuotaProfile(
              name: 'stretch',
              providers: {'codex', 'ollama'},
              routingPolicy: ProfileRoutingPolicy.quotaStretch,
            ),
          _ => null,
        },
      );

      final all = await client.callTool(
        const CallToolRequest(name: 'list_quotas'),
      );
      expect(all.structuredContent?['profile'], isNull);
      expect(all.structuredContent?['providers'] as List, hasLength(3));

      final filtered = await client.callTool(
        const CallToolRequest(
          name: 'list_quotas',
          arguments: {'profile': 'local'},
        ),
      );
      expect(filtered.isError, isFalse);
      expect(filtered.structuredContent?['profile'], 'local');
      final providers = filtered.structuredContent?['providers'] as List;
      expect(providers, hasLength(1));
      expect((providers.single as Map)['provider'], 'ollama');

      final suggestion = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'profile': 'local'},
        ),
      );
      expect(suggestion.structuredContent?['profile'], 'local');
      expect(suggestion.structuredContent?['using_local_fallback'], isTrue);
      expect(
        (suggestion.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );

      final stretch = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'profile': 'stretch'},
        ),
      );
      expect(stretch.structuredContent?['profile'], 'stretch');
      expect(stretch.structuredContent?['routing_policy'], 'quota_stretch');
      expect(
        (stretch.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );
    });

    test('quota-stretch honors an exact account filter before routing',
        () async {
      await connect([
        _accountQ('claude', 'personal', 10),
        _accountQ('claude', 'work', 80),
        ProviderQuota(
          provider: 'ollama',
          displayName: 'ollama',
          account: 'work',
          asOf: _now,
          kind: ProviderQuotaKind.local,
          models: const [ModelInfo(id: 'local-test', local: true)],
        ),
      ]);

      final unfiltered = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'quota_stretch': true},
        ),
      );
      final work = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'quota_stretch': true, 'account': 'work'},
        ),
      );

      expect(
        (unfiltered.structuredContent?['recommended'] as Map)['account'],
        'personal',
      );
      expect(work.structuredContent?['account_filter'], 'work');
      expect(
        (work.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );
    });

    test('profile preference_order reorders MCP suggest and decide_now',
        () async {
      // codex has more free headroom; without preference it would win. A named
      // profile that prefers claude must win on both live suggest_provider and
      // cache-only decide_now - the same rule the CLI applies for profiles.
      final providers = [
        _q('codex', [
          QuotaWindow(label: 'weekly', usedPercent: 10, resetsAt: _now + 3600),
        ]),
        _q('claude', [
          QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: _now + 3600),
        ]),
      ];
      await connect(
        providers,
        profileLoader: (name) => name == 'prefer-claude'
            ? const QuotaProfile(
                name: 'prefer-claude',
                preferenceOrder: ['claude', 'codex'],
              )
            : null,
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: providers,
          asOf: _now,
          source: 'memory',
        ),
      );

      final withoutProfile = await client.callTool(
        const CallToolRequest(name: 'suggest_provider'),
      );
      expect(
        (withoutProfile.structuredContent?['recommended'] as Map)['provider'],
        'codex',
      );

      final withProfile = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'profile': 'prefer-claude'},
        ),
      );
      expect(withProfile.isError, isFalse);
      expect(withProfile.structuredContent?['profile'], 'prefer-claude');
      expect(
        (withProfile.structuredContent?['recommended'] as Map)['provider'],
        'claude',
      );
      expect(
        withProfile.structuredContent?['reason'],
        contains('first by your preference'),
      );
      expect(
        withProfile.structuredContent?['decision_code'],
        'preferred_provider',
      );

      final decideNow = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {'profile': 'prefer-claude'},
        ),
      );
      expect(decideNow.isError, isFalse);
      expect(
        (decideNow.structuredContent?['recommended'] as Map)['provider'],
        'claude',
      );
      expect(
        decideNow.structuredContent?['reason'],
        contains('first by your preference'),
      );
      expect(
        decideNow.structuredContent?['receipt'],
        isA<Map<String, Object?>>(),
      );
    });

    test('account arguments scope routing queries after profile filtering',
        () async {
      await connect([
        _accountQ('claude', 'work@example.com', 20),
        _accountQ('codex', 'home@example.com', 10),
      ]);

      final quotas = await client.callTool(
        const CallToolRequest(
          name: 'list_quotas',
          arguments: {'account': 'work@example.com'},
        ),
      );
      expect(quotas.structuredContent?['account_filter'], 'work@example.com');
      final providers = quotas.structuredContent?['providers'] as List;
      expect(providers, hasLength(1));
      expect((providers.single as Map)['provider'], 'claude');

      final suggestion = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'account': 'home@example.com'},
        ),
      );
      expect(
          suggestion.structuredContent?['account_filter'], 'home@example.com');
      expect(
        (suggestion.structuredContent?['recommended'] as Map)['provider'],
        'codex',
      );

      final missingAccount = await client.callTool(
        const CallToolRequest(
          name: 'check_provider_availability',
          arguments: {
            'provider': 'claude',
            'account': 'home@example.com',
          },
        ),
      );
      expect(
        missingAccount.structuredContent?['error'],
        'unknown provider/account',
      );
    });

    test('maximum account identity remains exact across every MCP path',
        () async {
      final account = 'a' * maxExactAccountSelectorCharacters;
      final idempotencyKey = 'k' * maxIdempotencyKeyCharacters;
      final providers = [
        ProviderQuota(
          provider: 'claude',
          displayName: 'claude',
          account: account,
          asOf: _now,
          windows: [
            QuotaWindow(label: 'weekly', usedPercent: 20),
          ],
        ),
      ];
      final store = InMemoryRouteLeaseStore(idFactory: () => 'lease-long');
      await connect(
        providers,
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: providers,
          asOf: _now,
          source: 'memory',
        ),
        leaseStore: store,
      );

      for (final name in [
        'list_quotas',
        'provider_with_most_headroom',
        'suggest_provider',
        'decide_now',
        'list_models',
        'suggest_model',
      ]) {
        final result = await client.callTool(
          CallToolRequest(name: name, arguments: {'account': account}),
        );
        expect(result.isError, isFalse, reason: name);
        expect(result.structuredContent?['account_filter'], account,
            reason: name);
        expect(result.structuredContent?['error'], isNull, reason: name);
      }

      final availability = await client.callTool(
        CallToolRequest(
          name: 'check_provider_availability',
          arguments: {'provider': 'claude', 'account': account},
        ),
      );
      expect(availability.structuredContent?['account'], account);
      expect(availability.structuredContent?['available'], isTrue);

      final reservation = await client.callTool(
        CallToolRequest(
          name: 'reserve_provider',
          arguments: {
            'provider': 'claude',
            'account': account,
            'idempotency_key': idempotencyKey,
          },
        ),
      );
      expect(reservation.structuredContent?['reserved'], isTrue);
      expect(
        (reservation.structuredContent?['lease'] as Map)['account'],
        account,
      );
      expect(
        (reservation.structuredContent?['lease'] as Map)['idempotency_key'],
        idempotencyKey,
      );
      expect(store.active(_now).single.account, account);
    });

    test('invalid MCP identities fail before collection, cache, or leases',
        () async {
      var liveCollections = 0;
      var cacheReads = 0;
      final store = _CountingRouteLeaseStore();
      await connect(
        const [],
        snapshotProvider: () async {
          liveCollections++;
          return _fixture();
        },
        cachedSnapshot: () async {
          cacheReads++;
          return CachedQuotaSnapshot(
            providers: _fixture(),
            asOf: _now,
            source: 'memory',
          );
        },
        leaseStore: store,
      );

      for (final name in [
        'list_quotas',
        'provider_with_most_headroom',
        'suggest_provider',
        'decide_now',
        'reserve_provider',
        'list_models',
        'suggest_model',
        'check_provider_availability',
      ]) {
        final arguments = <String, dynamic>{'account': '   '};
        if (name == 'check_provider_availability') {
          arguments['provider'] = 'claude';
        }
        final result = await client.callTool(
          CallToolRequest(name: name, arguments: arguments),
        );
        expect(result.isError, isFalse, reason: name);
        expect(result.structuredContent?['error'], contains('account'),
            reason: name);
      }

      Future<void> expectProtocolRejection(
        Map<String, dynamic> arguments,
      ) async {
        final result = await client.callTool(
          CallToolRequest(name: 'reserve_provider', arguments: arguments),
        );
        expect(result.isError, isTrue, reason: arguments.toString());
        expect(result.content.whereType<TextContent>().single.text,
            contains('Invalid arguments'));
      }

      await expectProtocolRejection({'provider': ' '});
      await expectProtocolRejection({'provider': 'a' * 65});
      await expectProtocolRejection({'idempotency_key': 'short'});
      await expectProtocolRejection({'idempotency_key': 'k' * 121});
      expect(liveCollections, 0);
      expect(cacheReads, 0);
      expect(store.readOrWriteCalls, 0);
    });

    test('exclude arguments filter MCP routing and model tools', () async {
      await connect(_fixture());

      final quotas = await client.callTool(
        const CallToolRequest(
          name: 'list_quotas',
          arguments: {
            'exclude': ['claude'],
          },
        ),
      );
      final providers = quotas.structuredContent?['providers'] as List;
      expect(providers.map((p) => (p as Map)['provider']),
          isNot(contains('claude')));

      final suggestion = await client.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {
            'exclude': ['claude'],
          },
        ),
      );
      expect(
        (suggestion.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );

      final models = await client.callTool(
        const CallToolRequest(
          name: 'list_models',
          arguments: {
            'exclude': ['claude'],
          },
        ),
      );
      final modelProviders = (models.structuredContent?['models'] as List)
          .map((model) => (model as Map)['provider']);
      expect(modelProviders, contains('codex'));
      expect(modelProviders, isNot(contains('claude')));
    });

    test('malformed MCP exclude arguments return a structured error', () async {
      await connect(_fixture());

      final quotas = await client.callTool(
        const CallToolRequest(
          name: 'list_quotas',
          arguments: {
            'exclude': ['../bad'],
          },
        ),
      );

      expect(quotas.structuredContent?['error'],
          'invalid exclude provider: ../bad');
      expect(quotas.structuredContent?['providers'], isEmpty);
    });

    test('profile preference_order steers auto reserve_provider', () async {
      // Without preference, higher-headroom codex would be auto-reserved.
      // A profile preferring claude must reserve claude so leases match suggest.
      var nextId = 0;
      final store = InMemoryRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('codex', [
            QuotaWindow(label: 'weekly', usedPercent: 10),
          ]),
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 20),
          ]),
        ],
        leaseStore: store,
        profileLoader: (name) => name == 'prefer-claude'
            ? const QuotaProfile(
                name: 'prefer-claude',
                preferenceOrder: ['claude', 'codex'],
              )
            : null,
      );

      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'profile': 'prefer-claude'},
        ),
      );
      expect(reserved.structuredContent?['reserved'], isTrue);
      expect(
        (reserved.structuredContent?['lease'] as Map)['provider'],
        'claude',
      );
    });

    test('exclude arguments filter reservation choice', () async {
      var nextId = 0;
      final store = InMemoryRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 20),
          ]),
          _q('codex', [
            QuotaWindow(label: 'weekly', usedPercent: 30),
          ]),
        ],
        leaseStore: store,
      );

      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {
            'exclude': ['claude'],
          },
        ),
      );

      expect(reserved.structuredContent?['reserved'], isTrue);
      final lease = reserved.structuredContent?['lease'] as Map;
      expect(lease['provider'], 'codex');
    });

    test('quota_stretch profile auto-reserve matches suggest, not comfort',
        () async {
      var nextId = 0;
      final store = InMemoryRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 80),
          ]),
          _local('ollama'),
        ],
        leaseStore: store,
        profileLoader: (name) => name == 'stretch'
            ? const QuotaProfile(
                name: 'stretch',
                routingPolicy: ProfileRoutingPolicy.quotaStretch,
              )
            : null,
      );

      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'profile': 'stretch'},
        ),
      );
      expect(reserved.structuredContent?['reserved'], isFalse);
      expect(
        reserved.structuredContent?['reason'],
        contains('local runtimes'),
      );
    });

    test(
      'reserve_provider validates arguments before live collection and anchors now after collection',
      () async {
        var clock = _now;
        var snapshots = 0;
        final store = InMemoryRouteLeaseStore(idFactory: () => 'slow-lease-1');
        await connect(
          const [],
          leaseStore: store,
          now: () => clock,
          snapshotProvider: () async {
            snapshots++;
            clock += 20;
            return _fixture();
          },
        );

        final badTtl = await client.callTool(
          const CallToolRequest(
            name: 'reserve_provider',
            arguments: {'lease_seconds': 5},
          ),
        );
        expect(badTtl.structuredContent?['reserved'], isFalse);
        expect(badTtl.structuredContent?['reason'], contains('lease_seconds'));
        expect(snapshots, 0);

        final badWeight = await client.callTool(
          const CallToolRequest(
            name: 'reserve_provider',
            arguments: {'weight_percent': 0},
          ),
        );
        expect(badWeight.structuredContent?['reserved'], isFalse);
        expect(
            badWeight.structuredContent?['reason'], contains('weight_percent'));
        expect(snapshots, 0);

        final reserved = await client.callTool(
          const CallToolRequest(
            name: 'reserve_provider',
            arguments: {'lease_seconds': 15},
          ),
        );
        expect(snapshots, 1);
        expect(reserved.structuredContent?['reserved'], isTrue);
        expect(reserved.structuredContent?['as_of'], _now + 20);
        final lease =
            reserved.structuredContent?['lease'] as Map<String, dynamic>;
        expect(lease['created_at'], _now + 20);
        expect(lease['expires_at'], _now + 35);

        final suggested = await client.callTool(
          const CallToolRequest(name: 'suggest_provider'),
        );
        expect(suggested.structuredContent?['as_of'], _now + 40);

        final models = await client.callTool(
          const CallToolRequest(name: 'list_models'),
        );
        expect(models.structuredContent?['generated_at'], _now + 60);

        final suggestedModel = await client.callTool(
          const CallToolRequest(name: 'suggest_model'),
        );
        expect(suggestedModel.structuredContent?['generated_at'], _now + 80);
      },
    );

    test('reserve_provider rejects an out-of-range lease TTL', () async {
      await connect(_fixture());
      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'lease_seconds': 5},
        ),
      );
      expect(reserved.structuredContent?['reserved'], isFalse);
      expect(
        reserved.structuredContent?['reason'],
        contains('lease_seconds'),
      );
    });

    test('release_provider rejects an invalid lease id', () async {
      await connect(_fixture());
      final released = await client.callTool(
        const CallToolRequest(
          name: 'release_provider',
          arguments: {'lease_id': 'short'},
        ),
      );
      expect(released.structuredContent?['released'], isFalse);
      expect(
        released.structuredContent?['reason'],
        'lease_id is invalid',
      );
    });

    test(
        'renew_lease extends an active lease and fails closed on invalid input',
        () async {
      final dir = Directory.systemTemp.createTempSync('quotabot_mcp_renew_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final store = FileRouteLeaseStore(dirFactory: () => dir);
      await connect(_fixture(), leaseStore: store);

      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'provider': 'claude', 'lease_seconds': 60},
        ),
      );
      expect(reserved.structuredContent?['reserved'], isTrue);
      final lease =
          reserved.structuredContent?['lease'] as Map<String, dynamic>;
      final leaseId = lease['id'] as String;
      final initialExpiry = lease['expires_at'] as int;

      final renewed = await client.callTool(
        CallToolRequest(
          name: 'renew_lease',
          arguments: {'lease_id': leaseId, 'lease_seconds': 300},
        ),
      );
      expect(renewed.isError, isNot(true));
      expect(renewed.structuredContent?['schema'], 'quotabot.renew.v1');
      expect(renewed.structuredContent?['renewed'], isTrue);
      final updated =
          renewed.structuredContent?['lease'] as Map<String, dynamic>;
      expect(updated['id'], leaseId);
      expect(updated['created_at'], lease['created_at']);
      expect(updated['expires_at'] as int, greaterThan(initialExpiry));

      final missing = await client.callTool(
        const CallToolRequest(
          name: 'renew_lease',
          arguments: {'lease_id': 'missing-lease-0001'},
        ),
      );
      expect(missing.structuredContent?['renewed'], isFalse);
      expect(missing.structuredContent?['reason'], 'lease not found');

      final invalidTtl = await client.callTool(
        CallToolRequest(
          name: 'renew_lease',
          arguments: {'lease_id': leaseId, 'lease_seconds': 5},
        ),
      );
      expect(invalidTtl.structuredContent?['renewed'], isFalse);
      expect(
        invalidTtl.structuredContent?['reason'],
        contains('lease_seconds'),
      );

      final malformedId = await client.callTool(
        const CallToolRequest(
          name: 'renew_lease',
          arguments: {'lease_id': 'bad\n\rid'},
        ),
      );
      expect(malformedId.structuredContent?['renewed'], isFalse);
      expect(malformedId.structuredContent?['lease_id'], '');
      expect(malformedId.structuredContent?['reason'], 'lease_id is invalid');
    });

    test('reserve_provider shifts later suggestions until release', () async {
      var nextId = 0;
      final store = InMemoryRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('claude', [
            QuotaWindow(label: 'weekly', usedPercent: 20),
          ]),
          _q('codex', [
            QuotaWindow(label: 'weekly', usedPercent: 30),
          ]),
        ],
        leaseStore: store,
      );

      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {
            'provider': 'claude',
            'weight_percent': 30,
            'lease_seconds': 120,
            'idempotency_key': 'retry-lease',
          },
        ),
      );
      expect(reserved.structuredContent?['reserved'], isTrue);
      expect(reserved.structuredContent?['reused'], isFalse);
      final lease = reserved.structuredContent?['lease'] as Map;
      expect(lease['id'], 'leaseid-1');
      expect(lease['provider'], 'claude');

      final retry = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {
            'provider': 'claude',
            'weight_percent': 30,
            'lease_seconds': 120,
            'idempotency_key': 'retry-lease',
          },
        ),
      );
      expect(retry.structuredContent?['reused'], isTrue);
      expect((retry.structuredContent?['lease'] as Map)['id'], 'leaseid-1');

      final leasedSuggestion = await client.callTool(
        const CallToolRequest(name: 'suggest_provider'),
      );
      expect(
        (leasedSuggestion.structuredContent?['recommended'] as Map)['provider'],
        'codex',
      );
      final active =
          leasedSuggestion.structuredContent?['active_leases'] as List;
      expect((active.single as Map)['discount_percent'], 30);

      final released = await client.callTool(
        const CallToolRequest(
          name: 'release_provider',
          arguments: {'lease_id': 'leaseid-1'},
        ),
      );
      expect(released.structuredContent?['released'], isTrue);
      expect(released.structuredContent?['active_leases'], isEmpty);

      final clearSuggestion = await client.callTool(
        const CallToolRequest(name: 'suggest_provider'),
      );
      expect(
        (clearSuggestion.structuredContent?['recommended'] as Map)['provider'],
        'claude',
      );
    });

    test('concurrent auto reservations select different providers', () async {
      var nextId = 0;
      final store = InMemoryRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
          _q('codex', [QuotaWindow(label: 'weekly', usedPercent: 30)]),
        ],
        leaseStore: store,
      );

      final reservations = await Future.wait([
        client.callTool(
          const CallToolRequest(
            name: 'reserve_provider',
            arguments: {'weight_percent': 30},
          ),
        ),
        client.callTool(
          const CallToolRequest(
            name: 'reserve_provider',
            arguments: {'weight_percent': 30},
          ),
        ),
      ]);

      expect(
        reservations.map(
          (reservation) =>
              (reservation.structuredContent?['lease'] as Map)['provider'],
        ),
        unorderedEquals(['claude', 'codex']),
      );
      expect(store.active(_now), hasLength(2));
    });

    test('concurrent explicit reservations select and reserve atomically',
        () async {
      var nextId = 0;
      final store = _StaleReadRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 80)]),
        ],
        leaseStore: store,
      );

      final reservations = await Future.wait([
        client.callTool(
          const CallToolRequest(
            name: 'reserve_provider',
            arguments: {'provider': 'claude', 'weight_percent': 30},
          ),
        ),
        client.callTool(
          const CallToolRequest(
            name: 'reserve_provider',
            arguments: {'provider': 'claude', 'weight_percent': 30},
          ),
        ),
      ]);
      final diagnostics = jsonEncode(
        reservations
            .map((reservation) => reservation.structuredContent)
            .toList(),
      );

      expect(
        reservations.map(
          (reservation) => reservation.structuredContent?['reserved'],
        ),
        unorderedEquals([true, false]),
        reason: diagnostics,
      );
      final rejected = reservations.singleWhere(
        (reservation) => reservation.structuredContent?['reserved'] == false,
      );
      expect(
        rejected.structuredContent?['reason'],
        'claude has no effective headroom available',
      );
      expect(store.transactionalReserveCalls, 2);
      expect(store.directReserveCalls, 0);
      expect(store.transactionalActive(_now), hasLength(1));
    });

    test('reserve_provider reuses an auto-selected lease on idempotent retry',
        () async {
      var nextId = 0;
      final store = InMemoryRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
          _q('codex', [QuotaWindow(label: 'weekly', usedPercent: 30)]),
        ],
        leaseStore: store,
      );

      // First auto-selected reservation picks the freest provider (claude).
      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {
            'weight_percent': 30,
            'lease_seconds': 120,
            'idempotency_key': 'retry-lease',
          },
        ),
      );
      expect(reserved.structuredContent?['reused'], isFalse);
      final first = reserved.structuredContent?['lease'] as Map;
      expect(first['provider'], 'claude');

      // The retry, with the same key and no explicit provider, must reuse the
      // first lease. Without the fix the discount would flip the pick to codex
      // and a second lease would be created.
      final retry = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {
            'weight_percent': 30,
            'lease_seconds': 120,
            'idempotency_key': 'retry-lease',
          },
        ),
      );
      expect(retry.structuredContent?['reused'], isTrue);
      final second = retry.structuredContent?['lease'] as Map;
      expect(second['id'], first['id']);
      expect(second['provider'], 'claude');
      // Exactly one lease exists, not two.
      expect((retry.structuredContent?['active_leases'] as List).length, 1);
    });

    test('reserve_provider does not reuse a lease excluded by this request',
        () async {
      var nextId = 0;
      final store = InMemoryRouteLeaseStore(
        idFactory: () => 'leaseid-${++nextId}',
      );
      await connect(
        [
          _q('claude', [QuotaWindow(label: 'weekly', usedPercent: 20)]),
          _q('codex', [QuotaWindow(label: 'weekly', usedPercent: 30)]),
        ],
        leaseStore: store,
      );

      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'idempotency_key': 'shared-retry'},
        ),
      );
      expect(
        (reserved.structuredContent?['lease'] as Map)['provider'],
        'claude',
      );

      final conflict = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {
            'idempotency_key': 'shared-retry',
            'exclude': ['claude'],
          },
        ),
      );
      expect(conflict.structuredContent?['reserved'], isFalse);
      expect(conflict.structuredContent?['reused'], isFalse);
      expect(conflict.structuredContent?['lease'], isNull);
      expect(
        conflict.structuredContent?['reason'],
        contains('outside this request'),
      );
      expect(store.active(_now), hasLength(1));
    });

    test('reserve_provider reports profile and explicit target failures',
        () async {
      await connect(_fixture());

      final missingProfile = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'profile': 'missing'},
        ),
      );
      expect(missingProfile.structuredContent?['reserved'], isFalse);
      expect(
        missingProfile.structuredContent?['reason'],
        'unknown profile: missing',
      );

      final missingTarget = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'provider': 'claude', 'account': 'other'},
        ),
      );
      expect(missingTarget.structuredContent?['reserved'], isFalse);
      expect(
        missingTarget.structuredContent?['reason'],
        'requested provider/account unavailable',
      );
    });

    test('reserve_provider refuses local and spent targets', () async {
      await connect([
        _local('ollama'),
        _q('claude', [
          QuotaWindow(label: 'weekly', usedPercent: 98.6),
        ]),
      ]);

      final local = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'provider': 'ollama'},
        ),
      );
      expect(local.structuredContent?['reserved'], isFalse);
      expect(
        local.structuredContent?['reason'],
        'local runtimes do not need quota leases',
      );

      final spent = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'provider': 'claude'},
        ),
      );
      expect(spent.structuredContent?['reserved'], isFalse);
      expect(
        spent.structuredContent?['reason'],
        'claude has no effective headroom available',
      );
    });

    test('reserve_provider refuses explicit targets blocked by model budget',
        () async {
      await connect(
        [
          _q(
            'antigravity',
            [QuotaWindow(label: 'weekly', usedPercent: 10)],
            modelQuotas: [
              ModelQuota(
                model: 'gemini',
                usedPercent: 100,
                resetsAt: _now + 7200,
              ),
            ],
          ),
        ],
        catalog: const {
          'antigravity': [
            ModelInfo(
              id: 'gemini-3.1-pro',
              displayName: 'Gemini 3.1 Pro',
              reasoning: 'reasoning',
              tier: 'flagship',
            ),
          ],
        },
      );

      final reserved = await client.callTool(
        const CallToolRequest(
          name: 'reserve_provider',
          arguments: {'provider': 'antigravity'},
        ),
      );

      expect(reserved.structuredContent?['reserved'], isFalse);
      expect(
        reserved.structuredContent?['reason'],
        'antigravity has no effective headroom available',
      );
    });

    test('release_provider handles a blank lease id without throwing',
        () async {
      await connect(_fixture());

      final released = await client.callTool(
        const CallToolRequest(
          name: 'release_provider',
          arguments: {'lease_id': '   '},
        ),
      );
      expect(released.structuredContent?['released'], isFalse);
      expect(released.structuredContent?['reason'], 'lease_id is required');
    });

    test('decide_now uses cached snapshot without live collection', () async {
      var liveCalls = 0;
      await connect(
        const [],
        snapshotProvider: () async {
          liveCalls++;
          throw StateError('live collection should not run');
        },
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: _fixture(),
          asOf: _now - 10,
          source: 'disk',
        ),
      );

      final decision = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {'max_age_seconds': 60, 'local_first': true},
        ),
      );
      expect(decision.structuredContent?['schema'], 'quotabot.decision.v1');
      expect(decision.structuredContent?['routing_policy'], 'local_first');
      expect(decision.structuredContent?['source'], 'disk');
      expect(decision.structuredContent?['snapshot_as_of'], _now - 10);
      expect(decision.structuredContent?['snapshot_age_seconds'], 10);
      expect(decision.structuredContent?['snapshot_stale'], isFalse);
      expect(
        decision.structuredContent?['snapshot_stale_scope'],
        'snapshot',
      );
      expect(decision.structuredContent?['decision_code'], 'local_first');
      final receipt =
          decision.structuredContent?['receipt'] as Map<String, dynamic>;
      expect(receipt['schema'], 'quotabot.receipt.v1');
      expect(receipt['outcome'], 'local_first');
      expect((receipt['snapshot'] as Map)['source'], 'disk');
      expect((receipt['snapshot'] as Map)['as_of'], _now - 10);
      expect((receipt['snapshot'] as Map)['age_seconds'], 10);
      expect((receipt['snapshot'] as Map)['stale_scope'], 'snapshot');
      expect(receipt['explanation'], contains('Evidence: cached disk'));
      expect(
        (decision.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );
      expect(liveCalls, 0);
    });

    test('decide_now recomputes provenance after every identity filter',
        () async {
      final providers = [
        ProviderQuota(
          provider: 'codex',
          displayName: 'codex',
          account: 'personal',
          asOf: _now - 5,
          windows: [
            QuotaWindow(label: 'weekly', usedPercent: 30),
          ],
        ),
        ProviderQuota(
          provider: 'claude',
          displayName: 'claude',
          account: 'work',
          asOf: _now - 120,
          windows: [
            QuotaWindow(label: 'weekly', usedPercent: 20),
          ],
        ),
      ];
      await connect(
        const [],
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: providers,
          asOf: _now - 5,
          source: 'disk',
        ),
        profileLoader: (name) => name == 'claude-only'
            ? const QuotaProfile(
                name: 'claude-only',
                providers: {'claude'},
              )
            : null,
      );

      for (final arguments in [
        <String, dynamic>{'profile': 'claude-only'},
        <String, dynamic>{'account': 'work'},
        <String, dynamic>{
          'exclude': ['codex'],
        },
      ]) {
        final decision = await client.callTool(
          CallToolRequest(name: 'decide_now', arguments: arguments),
        );
        expect(decision.structuredContent?['snapshot_as_of'], _now - 120,
            reason: arguments.toString());
        expect(decision.structuredContent?['snapshot_age_seconds'], 120,
            reason: arguments.toString());
        final receipt =
            decision.structuredContent?['receipt'] as Map<String, dynamic>;
        final receiptSnapshot = receipt['snapshot'] as Map<String, dynamic>;
        expect(receiptSnapshot['as_of'], _now - 120,
            reason: arguments.toString());
        expect(receiptSnapshot['age_seconds'], 120,
            reason: arguments.toString());
        expect(
          (decision.structuredContent?['recommended'] as Map)['provider'],
          'claude',
          reason: arguments.toString(),
        );
      }
    });

    test('decide_now exposes quota-stretch policy from the same cache core',
        () async {
      await connect(
        const [],
        snapshotProvider: () async => throw StateError('live collection'),
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: _fixture(),
          asOf: _now - 10,
          source: 'disk',
        ),
      );

      final decision = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {
            'quota_stretch': true,
            'quota_stretch_threshold_percent': 30,
            'exclude': ['claude'],
          },
        ),
      );

      expect(decision.structuredContent?['routing_policy'], 'quota_stretch');
      expect(
        decision.structuredContent?['quota_stretch_threshold_percent'],
        30.0,
      );
      expect(
        (decision.structuredContent?['recommended'] as Map)['provider'],
        'ollama',
      );
      expect(
        (decision.structuredContent?['receipt'] as Map)['policy']['routing'],
        'quota_stretch',
      );
    });

    test('decide_now rejects an old provider in a mixed-age cache', () async {
      await connect(
        const [],
        snapshotProvider: () async => throw StateError('live collection'),
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: [
            _q('codex', [
              QuotaWindow(
                label: 'weekly',
                usedPercent: 40,
                resetsAt: _now + 3600,
              ),
            ]),
            ProviderQuota(
              provider: 'claude',
              displayName: 'claude',
              account: 'a',
              asOf: _now - 7200,
              windows: [
                QuotaWindow(
                  label: 'weekly',
                  usedPercent: 1,
                  resetsAt: _now + 3600,
                ),
              ],
            ),
          ],
          asOf: _now,
          source: 'disk',
        ),
      );

      final decision = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {'max_age_seconds': 300},
        ),
      );

      expect(decision.structuredContent?['snapshot_age_seconds'], 0);
      expect(decision.structuredContent?['snapshot_stale'], isTrue);
      expect(
        (decision.structuredContent?['recommended'] as Map)['provider'],
        'codex',
      );
      final ranked = decision.structuredContent?['ranked'] as List;
      final claude = ranked.cast<Map<String, dynamic>>().singleWhere(
            (candidate) => candidate['provider'] == 'claude',
          );
      expect(claude['stale'], isTrue);
      expect(claude['available'], isFalse);
    });

    test('decide_now rejects a future-dated cached provider', () async {
      await connect(
        const [],
        snapshotProvider: () async => throw StateError('live collection'),
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: [
            ProviderQuota(
              provider: 'claude',
              displayName: 'claude',
              account: 'a',
              asOf: _now + 61,
              windows: [
                QuotaWindow(
                  label: 'weekly',
                  usedPercent: 1,
                  resetsAt: _now + 3600,
                ),
              ],
            ),
          ],
          asOf: _now,
          source: 'disk',
        ),
      );

      final decision = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {'max_age_seconds': 300},
        ),
      );

      expect(decision.structuredContent?['snapshot_stale'], isTrue);
      expect(decision.structuredContent?['recommended'], isNull);
      final ranked = decision.structuredContent?['ranked'] as List;
      final claude = ranked.cast<Map<String, dynamic>>().single;
      expect(claude['stale'], isTrue);
      expect(claude['available'], isFalse);
    });

    test('decide_now marks a future-dated cache envelope stale', () async {
      await connect(
        const [],
        snapshotProvider: () async => throw StateError('live collection'),
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: [
            _q('claude', [
              QuotaWindow(
                label: 'weekly',
                usedPercent: 20,
                resetsAt: _now + 3600,
              ),
            ]),
          ],
          asOf: _now + 61,
          source: 'disk',
        ),
      );

      final decision = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {'max_age_seconds': 300},
        ),
      );

      expect(decision.structuredContent?['snapshot_age_seconds'], 0);
      expect(decision.structuredContent?['snapshot_stale'], isTrue);
      final receipt =
          decision.structuredContent?['receipt'] as Map<String, dynamic>;
      final snapshot = receipt['snapshot'] as Map<String, dynamic>;
      expect(snapshot['stale'], isTrue);
    });

    test('decide_now applies explicit cost policy from cache', () async {
      await connect(
        const [],
        snapshotProvider: () async => throw StateError('live collection'),
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: [
            _q('claude', [
              QuotaWindow(label: 'weekly', usedPercent: 20),
            ]),
            _q('codex', [
              QuotaWindow(label: 'weekly', usedPercent: 30),
            ]),
          ],
          asOf: _now,
          source: 'memory',
        ),
      );

      final decision = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {
            'cost_penalties': {'claude': 1},
          },
        ),
      );

      expect(decision.structuredContent?['cost_weight'], 1.0);
      expect(
        (decision.structuredContent?['recommended'] as Map)['provider'],
        'codex',
      );
    });

    test('decide_now applies supplied provider-route task context', () async {
      await connect(
        const [],
        snapshotProvider: () async => throw StateError('live collection'),
        cachedSnapshot: () async => CachedQuotaSnapshot(
          providers: _fixture(),
          asOf: _now,
          source: 'memory',
        ),
        catalog: const {
          'claude': [
            ModelInfo(
              id: 'claude-test',
              contextTokens: 200000,
              tier: 'standard',
              tools: true,
            ),
          ],
        },
      );

      final decision = await client.callTool(
        const CallToolRequest(
          name: 'decide_now',
          arguments: {'task': 'simple'},
        ),
      );

      expect(
        (decision.structuredContent?['recommended'] as Map)['provider'],
        'claude',
      );
    });

    test('resource subscriptions notify when a quota alert fires', () async {
      var snapshotIndex = 0;
      final leases = InMemoryRouteLeaseStore();
      expect(
        leases
            .reserve(
              provider: 'codex',
              account: 'home@example.com',
              now: _now,
              leaseSeconds: 300,
              weightPercent: 30,
            )
            .reserved,
        isTrue,
      );
      final snapshots = [
        [
          _accountQ('claude', 'work@example.com', 20),
          _accountQ('codex', 'home@example.com', 30),
          _accountQ('grok', 'other@example.com', 35),
        ],
        [
          _accountQ('claude', 'work@example.com', 95),
          _accountQ('codex', 'home@example.com', 30),
          _accountQ('grok', 'other@example.com', 35),
        ],
      ];
      await connect(
        const [],
        snapshotProvider: () async => snapshots[snapshotIndex],
        leaseStore: leases,
        catalog: const {
          'claude': [
            ModelInfo(
              id: 'claude-test',
              contextTokens: 200000,
              tools: true,
              reasoning: 'reasoning',
              tier: 'standard',
            ),
          ],
          'codex': [
            ModelInfo(
              id: 'codex-test',
              contextTokens: 200000,
              tools: true,
              reasoning: 'reasoning',
              tier: 'standard',
            ),
          ],
          'grok': [
            ModelInfo(
              id: 'grok-test',
              contextTokens: 200000,
              tools: true,
              reasoning: 'reasoning',
              tier: 'standard',
            ),
          ],
        },
      );
      final updated = <String>[];
      client.setNotificationHandler<JsonRpcResourceUpdatedNotification>(
        Method.notificationsResourcesUpdated,
        (notification) async {
          updated.add(notification.updatedParams.uri);
        },
        (params, meta) => JsonRpcResourceUpdatedNotification.fromJson({
          'jsonrpc': '2.0',
          'method': Method.notificationsResourcesUpdated,
          'params': {
            ...?params,
            if (meta != null) '_meta': meta,
          },
        }),
      );

      await client.subscribeResource(
        const SubscribeRequest(uri: 'quotas://alerts'),
      );
      await subscriptions.pollOnce();
      expect(updated, isEmpty);

      snapshotIndex = 1;
      await subscriptions.pollOnce();
      expect(updated, ['quotas://alerts']);

      final alerts = await client.readResource(
        const ReadResourceRequest(uri: 'quotas://alerts'),
      );
      final alertJson = jsonDecode(
        (alerts.contents.first as TextResourceContents).text,
      ) as Map<String, dynamic>;
      final fired = alertJson['alerts'] as List;
      expect(fired, hasLength(1));
      expect((fired.single as Map)['kind'], 'low_quota');
      expect((fired.single as Map)['provider'], 'claude');
      expect((fired.single as Map)['severity'], 'red');
      expect((fired.single as Map)['route_to'], 'grok');

      await client.unsubscribeResource(
        const UnsubscribeRequest(uri: 'quotas://alerts'),
      );
      await subscriptions.pollOnce();
      expect(updated, ['quotas://alerts']);
    });

    test('missing profile returns a structured error', () async {
      await connect(_fixture());

      final quotas = await client.callTool(
        const CallToolRequest(
          name: 'list_quotas',
          arguments: {'profile': 'missing'},
        ),
      );

      expect(quotas.isError, isFalse);
      expect(quotas.structuredContent?['profile'], 'missing');
      expect(quotas.structuredContent?['error'], 'unknown profile: missing');
      expect(quotas.structuredContent?['providers'], isEmpty);
    });

    test('the no-data snapshot still validates against every schema', () async {
      await connect(const []);
      for (final name in [
        'list_quotas',
        'provider_with_most_headroom',
        'suggest_provider',
        'decide_now',
      ]) {
        final r = await client.callTool(CallToolRequest(name: name));
        expect(r.isError, isFalse, reason: name);
        expect(r.structuredContent, isNotNull, reason: name);
      }
    });

    test('the quotas resource serves the same snapshot JSON', () async {
      await connect(_fixture());
      final res = await client.readResource(
        const ReadResourceRequest(uri: 'quotas://current'),
      );
      final text = (res.contents.first as TextResourceContents).text;
      final decoded = jsonDecode(text) as Map<String, dynamic>;
      expect(decoded['schema'], 'quotabot.v1');
      expect((decoded['providers'] as List), hasLength(3));

      final alerts = await client.readResource(
        const ReadResourceRequest(uri: 'quotas://alerts'),
      );
      final alertJson = jsonDecode(
        (alerts.contents.first as TextResourceContents).text,
      ) as Map<String, dynamic>;
      expect(alertJson['schema'], 'quotabot.alerts.v1');
      expect(alertJson['alerts'], isEmpty);
    });

    test(
        'deadline_ms returns bounded partial/cached advice while hung refresh finishes and preserves decide_now parity',
        () async {
      var now = _now;
      var loads = 0;
      final hung = Completer<List<ProviderQuota>>();
      final cachedProviders = [
        ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: 'a',
          asOf: _now - 60,
          windows: [
            QuotaWindow(
                label: 'weekly', usedPercent: 25, resetsAt: _now + 3600),
          ],
        ),
        ProviderQuota(
          provider: 'codex',
          displayName: 'Codex',
          account: 'a',
          asOf: _now - 400, // older than 300s max_age
          windows: [
            QuotaWindow(label: '5h', usedPercent: 5, resetsAt: _now + 3600),
          ],
        ),
      ];
      final cachedSnapshot = CachedQuotaSnapshot(
        providers: cachedProviders,
        asOf: _now - 60,
        source: 'disk',
      );
      final fastLiveClaude = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'a',
        asOf: _now,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: _now + 3600),
        ],
      );

      final singleFlight = ExpiringSingleFlight<List<ProviderQuota>>(
        load: () => hung.future,
        loadIncremental: () {
          loads++;
          return ExpiringIncrementalLoad<List<ProviderQuota>>(
            future: hung.future,
            progress: () => BoundedSnapshotProgress<List<ProviderQuota>>(
              partial: const [],
              refreshing: const ['claude', 'codex'],
            ),
          );
        },
        now: () => now,
      );
      final server = buildQuotabotMcpServer(
        snapshot: () => singleFlight.read(),
        boundedSnapshot: (deadline, {maxAgeSeconds = 300}) =>
            resolveBoundedQuotaSnapshot(
          singleFlight: singleFlight,
          cachedSnapshot: () async => cachedSnapshot,
          now: () => now,
          deadline: deadline,
          maxAgeSeconds: maxAgeSeconds,
        ),
        cachedSnapshot: () async => cachedSnapshot,
        burnByProvider: (_, __) => const {},
        enableSubscriptionTimers: false,
        now: () => now,
      );
      final a = _PairedTransport();
      final b = _PairedTransport();
      a.peer = b;
      b.peer = a;
      final testClient = McpClient(
        const Implementation(name: 'deadline-test', version: '1.0'),
      );
      await server.connect(b);
      await testClient.connect(a);
      addTearDown(() async {
        await testClient.close();
        await server.close();
      });

      final tools = (await testClient.listTools()).tools;
      final byName = {for (final tool in tools) tool.name: tool};
      for (final name in [
        'list_quotas',
        'provider_with_most_headroom',
        'suggest_provider',
        'list_models',
        'suggest_model',
        'check_provider_availability',
      ]) {
        final inProps = byName[name]!.inputSchema.toJson()['properties'] as Map;
        final outProps =
            byName[name]!.outputSchema!.toJson()['properties'] as Map;
        expect(inProps, contains('deadline_ms'), reason: name);
        expect(
          outProps.keys,
          containsAll([
            'answered_from',
            'refreshing_providers',
            'snapshot_as_of',
            'snapshot_age_seconds',
            'snapshot_stale',
            'snapshot_stale_scope',
          ]),
          reason: name,
        );
      }
      for (final name in [
        'decide_now',
        'reserve_provider',
        'release_provider',
        'renew_lease'
      ]) {
        final inProps = byName[name]!.inputSchema.toJson()['properties'] as Map;
        expect(inProps, isNot(contains('deadline_ms')), reason: name);
      }

      // Out-of-range deadline fails before invoking collection.
      final invalid = await testClient.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'deadline_ms': 50},
        ),
      );
      expect(invalid.structuredContent?['error'], contains('100 and 30000'));
      expect(loads, 0);

      // When 0 adapters settled before deadline, answer matches decide_now.
      final sw = Stopwatch()..start();
      final bounded = await testClient.callTool(
        const CallToolRequest(
          name: 'suggest_provider',
          arguments: {'deadline_ms': 120},
        ),
      );
      sw.stop();
      final decNow = await testClient.callTool(
        const CallToolRequest(name: 'decide_now'),
      );
      expect(sw.elapsedMilliseconds, lessThan(1500));
      expect(bounded.structuredContent?['answered_from'], 'cache');
      expect(
        bounded.structuredContent?['refreshing_providers'],
        ['claude', 'codex'],
      );
      expect(bounded.structuredContent?['snapshot_stale'], isTrue);
      expect(
        (bounded.structuredContent?['recommended'] as Map?)?['provider'],
        (decNow.structuredContent?['recommended'] as Map?)?['provider'],
      );
      expect(
        bounded.structuredContent?['snapshot_stale'],
        decNow.structuredContent?['snapshot_stale'],
      );
      expect(loads, 1);

      // Complete hung request and verify subsequent burst reads share 1 load.
      hung.complete([fastLiveClaude]);
      await singleFlight.settle();
      for (var i = 0; i < 10; i++) {
        final r = await testClient.callTool(
          const CallToolRequest(
            name: 'check_provider_availability',
            arguments: {'provider': 'claude', 'deadline_ms': 120},
          ),
        );
        expect(r.structuredContent?['answered_from'], 'cache');
        expect(r.structuredContent?['available'], isTrue);
      }
      expect(loads, 1);
    });
  });

  group('report_outcome MCP tool', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('quotabot_mcp_outcome_');
      setQuotabotDirOverrideForTesting(temp);
    });

    tearDown(() {
      setQuotabotDirOverrideForTesting(null);
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test(
        'accepts enum-only Claude Code & Codex recipe inputs and rejects free text',
        () async {
      final server = buildQuotabotMcpServer(
        snapshot: () async => [
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'acct-a',
            asOf: _now,
            windows: [
              QuotaWindow(label: '5h', usedPercent: 10, resetsAt: _now + 3600),
            ],
          ),
          ProviderQuota(
            provider: 'codex',
            displayName: 'Codex',
            account: 'acct-b',
            asOf: _now,
            windows: [
              QuotaWindow(label: '5h', usedPercent: 30, resetsAt: _now + 3600),
            ],
          ),
        ],
        burnByProvider: (_, __) => const {},
        leaseStore: const FileRouteLeaseStore(),
        enableSubscriptionTimers: false,
        now: () => _now,
      );
      final a = _PairedTransport();
      final b = _PairedTransport();
      a.peer = b;
      b.peer = a;
      final client = McpClient(
        const Implementation(name: 'outcome-test', version: '1.0'),
      );
      await server.connect(b);
      await client.connect(a);
      addTearDown(() async {
        await client.close();
        await server.close();
      });

      // Simulate templated Claude Code StopFailure enum-only substitution.
      const claudeRecipeArgs = <String, dynamic>{
        'provider': 'claude',
        'outcome': 'rate_limit',
        'harness': 'claude_code',
      };
      final claudeResult = await client.callTool(
        const CallToolRequest(
          name: 'report_outcome',
          arguments: claudeRecipeArgs,
        ),
      );
      expect(claudeResult.isError, isNot(true));
      expect(claudeResult.structuredContent?['recorded'], isTrue);
      expect(
        claudeResult.structuredContent?['schema'],
        'quotabot.harness_outcome_report.v1',
      );
      expect(
        claudeResult.structuredContent?['pipe_health'],
        'throttled',
      );

      // Simulate templated Codex PostModelRequest enum-only substitution.
      const codexRecipeArgs = <String, dynamic>{
        'provider': 'codex',
        'outcome': 'completed',
        'harness': 'codex',
      };
      final codexResult = await client.callTool(
        const CallToolRequest(
          name: 'report_outcome',
          arguments: codexRecipeArgs,
        ),
      );
      expect(codexResult.isError, isNot(true));
      expect(codexResult.structuredContent?['recorded'], isTrue);
      expect(codexResult.structuredContent?['pipe_health'], 'healthy');

      // Ensure unknown free-text fields from un-templated hook payloads fail closed.
      for (final unsafeArgs in const <Map<String, dynamic>>[
        {
          'provider': 'claude',
          'outcome': 'rate_limit',
          'error_details': 'raw stack trace',
        },
        {
          'provider': 'claude',
          'outcome': 'rate_limit',
          'transcript_path': '/tmp/secret.jsonl',
        },
        {
          'provider': 'codex',
          'outcome': 'failed',
          'error': 'model error text',
        },
      ]) {
        final rejected = await client.callTool(
          CallToolRequest(name: 'report_outcome', arguments: unsafeArgs),
        );
        expect(rejected.isError, isTrue);
      }

      // Semantic validation errors inside the tool handler also return structured errors.
      final badProvider = await client.callTool(
        const CallToolRequest(
          name: 'report_outcome',
          arguments: {'provider': 'ollama', 'outcome': 'rate_limit'},
        ),
      );
      expect(badProvider.isError, isTrue);
      expect(badProvider.structuredContent?['recorded'], isFalse);

      // Persisted JSONL records contain zero free-text fields.
      final persisted = defaultHarnessOutcomesFile().readAsStringSync();
      expect(persisted, isNot(contains('error_details')));
      expect(persisted, isNot(contains('transcript_path')));
      expect(persisted, isNot(contains('model error text')));
    });

    test('list_models and suggest_model load fitr evidence at MCP edge',
        () async {
      const digest =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      final fitrDir = Directory.systemTemp.createTempSync('quotabot_mcp_fitr_');
      addTearDown(() {
        setFitrDirOverrideForTesting(null);
        if (fitrDir.existsSync()) fitrDir.deleteSync(recursive: true);
      });
      File('${fitrDir.path}/qwen.quotabot.json').writeAsStringSync(
        jsonEncode({
          'schema': fitrEvidenceSchema,
          'digest': digest,
          'device_class': 'test-gpu-8192mib',
          'model': 'qwen2.5-coder:7b',
          'runtime': 'ollama',
          'verdict': 'pass',
          'measured_at': _now - 600,
          'valid_until': _now + 3600,
          'tasks': ['simple', 'standard'],
          'context_tokens': 32768,
          'measured_tokens_per_second': 48.4,
        }),
      );
      setFitrDirOverrideForTesting(fitrDir);

      final server = buildQuotabotMcpServer(
        snapshot: () async => [
          ProviderQuota(
            provider: 'ollama',
            displayName: 'Ollama',
            account: 'local',
            kind: ProviderQuotaKind.local,
            asOf: _now,
            localHardware: const LocalHardwareInfo(
              asOf: _now,
              gpuName: 'Test GPU',
              gpuMemoryTotalBytes: 8 * 1024 * 1024 * 1024,
              gpuCount: 1,
            ),
            models: const [
              ModelInfo(
                id: 'qwen2.5-coder:7b',
                artifactDigest: digest,
                local: true,
                loaded: true,
                loadedStateKnown: true,
                contextTokens: 32768,
                tools: true,
              ),
            ],
          ),
        ],
        burnByProvider: (_, __) => const {},
        enableSubscriptionTimers: false,
        now: () => _now,
      );
      final a = _PairedTransport();
      final b = _PairedTransport();
      a.peer = b;
      b.peer = a;
      final testClient = McpClient(
        const Implementation(name: 'fitr-mcp-test', version: '1.0'),
      );
      await server.connect(b);
      await testClient.connect(a);
      addTearDown(() async {
        await testClient.close();
        await server.close();
      });

      final listed = await testClient.callTool(
        const CallToolRequest(name: 'list_models', arguments: {}),
      );
      expect(listed.isError, isNot(true));
      final listedModels = listed.structuredContent?['models'] as List<dynamic>;
      final entry = listedModels.single as Map<String, dynamic>;
      expect(entry['measured_evidence'], isA<Map<String, dynamic>>());

      final suggested = await testClient.callTool(
        const CallToolRequest(name: 'suggest_model', arguments: {}),
      );
      expect(suggested.isError, isNot(true));
      final rec =
          suggested.structuredContent?['recommended'] as Map<String, dynamic>?;
      expect(rec?['measured_evidence'], isA<Map<String, dynamic>>());

      File('${fitrDir.path}/qwen.quotabot.json').writeAsStringSync(
        jsonEncode({
          'schema': fitrEvidenceSchema,
          'model': 'qwen2.5-coder:7b',
          'runtime': 'ollama',
          'verdict': 'pass',
          'measured_at': _now - 600,
          'valid_until': _now + 3600,
          'tasks': ['simple'],
        }),
      );
      final unbound = await testClient.callTool(
        const CallToolRequest(name: 'suggest_model', arguments: {}),
      );
      expect(unbound.isError, isNot(true));
      final fallback = unbound.structuredContent!['recommended'] as Map;
      expect(fallback, isNot(contains('measured_evidence')));
      expect(fallback['id'], rec!['id']);
    });
  });
}
