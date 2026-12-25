import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'analysis.dart';
import 'bounded_snapshot.dart';
import 'collector.dart';
import 'identifiers.dart';
import 'local_http_auth.dart';
import 'mcp_http.dart' show isLoopbackMcpHost;
import 'util.dart';

typedef LocalQuotaSnapshotProvider = Future<List<ProviderQuota>> Function();
typedef LocalIncrementalSnapshotProvider = IncrementalQuotaCollection
    Function();
typedef LocalRoutedRequestSummaryProvider = RoutedRequestSummary Function();

const _maxLocalMutationBodyBytes = 32 * 1024;
const _maxLocalMutationDrainBytes = 64 * 1024;
const _maxLocalMutationTargets = 64;
const defaultLocalHttpRequestBodyTimeout = Duration(seconds: 15);
const _rejectedRequestSocketDestroyDelay = Duration(milliseconds: 25);

class _LocalMutationBodyTooLarge implements Exception {
  const _LocalMutationBodyTooLarge();
}

class _LocalLeaseTarget {
  final String provider;
  final String? account;

  const _LocalLeaseTarget(this.provider, this.account);
}

class _LocalReserveRequest {
  final List<_LocalLeaseTarget> targets;
  final double minimumEffectiveHeadroom;
  final int leaseSeconds;
  final double weightPercent;
  final String? client;
  final String? idempotencyKey;

  const _LocalReserveRequest({
    required this.targets,
    required this.minimumEffectiveHeadroom,
    required this.leaseSeconds,
    required this.weightPercent,
    required this.client,
    required this.idempotencyKey,
  });
}

Future<HttpServer> startLocalQuotabotServer({
  int port = 8721,
  InternetAddress? address,
  required LocalQuotaSnapshotProvider snapshotProvider,
  LocalIncrementalSnapshotProvider? incrementalSnapshotProvider,
  CachedSnapshotProvider? cachedSnapshotProvider,
  LocalRoutedRequestSummaryProvider routeSummaryProvider =
      loadRoutedRequestSummary,
  RouteLeaseStore leaseStore = const NoopRouteLeaseStore(),
  String? mutationToken,
  int maxConcurrentRequests = 32,
  Duration requestBodyTimeout = defaultLocalHttpRequestBodyTimeout,
  int Function() now = nowEpoch,
  void Function(String message)? log,

  /// Catalog paired with [snapshotProvider]. Defaults to the committed catalog.
  Map<String, List<ModelInfo>> catalog = kModelCatalog,
}) async {
  if (maxConcurrentRequests < 1) {
    throw ArgumentError.value(
      maxConcurrentRequests,
      'maxConcurrentRequests',
      'must be at least 1',
    );
  }
  if (requestBodyTimeout <= Duration.zero) {
    throw ArgumentError.value(
      requestBodyTimeout,
      'requestBodyTimeout',
      'must be greater than zero',
    );
  }
  if (mutationToken != null && !isValidLocalHttpMutationToken(mutationToken)) {
    throw ArgumentError.value(
      mutationToken.length,
      'mutationToken',
      'must be a 32..128 character base64url token',
    );
  }
  final bindAddress = address ?? InternetAddress.loopbackIPv4;
  if (!bindAddress.isLoopback) {
    throw ArgumentError.value(
      bindAddress.address,
      'address',
      'local server must bind to a loopback address',
    );
  }
  final server = await HttpServer.bind(bindAddress, port);
  log?.call(
    'quotabot local server listening on http://localhost:${server.port}/',
  );
  log?.call('serves current quota snapshot and routing metadata as JSON');
  if (mutationToken != null) {
    log?.call('authenticated loopback lease mutations are enabled');
  }
  log?.call('press ctrl-c to stop\n');

  // Throttle: every endpoint can make authenticated provider calls. Cache the
  // snapshot briefly so a busy local client cannot drive repeated outbound calls
  // and trip provider rate limits.
  final liveSnapshots = createQuotaSnapshotSingleFlight(
    snapshotProvider,
    incrementalSource: incrementalSnapshotProvider,
    now: now,
  );
  Future<List<ProviderQuota>> snapshot() => liveSnapshots.read();
  final cachedSnapshot = cachedSnapshotProvider ??
      diskOrMemoryCachedSnapshotProvider(liveSnapshots);
  Future<BoundedQuotaSnapshot> boundedSnapshot(
    Duration deadline, {
    int maxAgeSeconds = defaultBoundedSnapshotMaxAgeSeconds,
  }) =>
      resolveBoundedQuotaSnapshot(
        singleFlight: liveSnapshots,
        cachedSnapshot: cachedSnapshot,
        now: now,
        deadline: deadline,
        maxAgeSeconds: maxAgeSeconds,
      );

  bool constantTimeEquals(String actual, String expected) {
    final left = utf8.encode(actual);
    final right = utf8.encode(expected);
    final length = left.length > right.length ? left.length : right.length;
    var difference = left.length ^ right.length;
    for (var i = 0; i < length; i++) {
      final leftByte = i < left.length ? left[i] : 0;
      final rightByte = i < right.length ? right[i] : 0;
      difference |= leftByte ^ rightByte;
    }
    return difference == 0;
  }

  bool ownerAuthenticated(HttpRequest request) {
    final token = mutationToken;
    if (token == null) return false;
    final values = request.headers[HttpHeaders.authorizationHeader];
    if (values == null || values.length != 1) return false;
    return constantTimeEquals(values.single, 'Bearer $token');
  }

  final accountPseudonymKey = utf8.encode(
    mutationToken ?? randomLocalHttpMutationToken(),
  );

  String pseudonymizeAccount(String provider, String account) {
    final identity =
        'quotabot-account-pseudonym-v1\u0000${provider.trim().toLowerCase()}\u0000${account.trim()}';
    final digest = Hmac(sha256, accountPseudonymKey)
        .convert(utf8.encode(identity))
        .toString();
    return 'account:${digest.substring(0, 24)}';
  }

  Object? protectAccountIdentity(Object? value) {
    if (value is List) return value.map(protectAccountIdentity).toList();
    if (value is! Map) return value;
    final provider =
        value['provider'] is String ? value['provider'] as String : '';
    return value.map((key, nested) {
      if (key == 'account' && nested is String && nested.contains('@')) {
        return MapEntry(key, pseudonymizeAccount(provider, nested));
      }
      return MapEntry(key, protectAccountIdentity(nested));
    });
  }

  List<int> jsonResponseBytes(HttpRequest req, Object data) {
    final responseData =
        ownerAuthenticated(req) ? data : protectAccountIdentity(data);
    return utf8.encode(
      const JsonEncoder.withIndent('  ').convert(responseData),
    );
  }

  void setJsonResponseHeaders(
    HttpRequest request,
    int status, {
    int? contentLength,
  }) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('X-Content-Type-Options', 'nosniff');
    if (contentLength != null) {
      request.response.headers.contentLength = contentLength;
    }
  }

  void writeJson(HttpRequest req, Object data, [int status = HttpStatus.ok]) {
    final bytes = jsonResponseBytes(req, data);
    setJsonResponseHeaders(req, status);
    req.response.add(bytes);
  }

  bool requestMayHaveBody(HttpRequest request) =>
      request.contentLength > 0 || request.headers.chunkedTransferEncoding;

  Future<void> rejectWithoutReadingBody(
    HttpRequest request,
    Object data,
    int status,
  ) async {
    if (!requestMayHaveBody(request)) {
      writeJson(request, data, status);
      return;
    }
    final bytes = jsonResponseBytes(request, data);
    setJsonResponseHeaders(request, status, contentLength: bytes.length);
    request.response.headers.set(HttpHeaders.connectionHeader, 'close');
    Socket? socket;
    try {
      socket = await request.response.detachSocket(writeHeaders: true);
      if (request.method != 'HEAD') socket.add(bytes);
      await socket.flush();
      unawaited(socket.close());
      Timer(_rejectedRequestSocketDestroyDelay, socket.destroy);
    } catch (_) {
      socket?.destroy();
    }
  }

  bool rejectUnknownQuery(HttpRequest request) {
    final unknownParameters = request.uri.queryParametersAll.keys.toList()
      ..sort();
    if (unknownParameters.isEmpty) return false;
    writeJson(
      request,
      {
        'error': 'unknown query parameter: ${unknownParameters.join(', ')}',
      },
      HttpStatus.badRequest,
    );
    return true;
  }

  bool authorizedMutation(HttpRequest request) {
    return ownerAuthenticated(request);
  }

  Future<({Map<String, dynamic>? body, String? error, int status})>
      readMutationBody(HttpRequest request) async {
    try {
      final bytes = BytesBuilder(copy: false);
      var tooLarge = false;
      final total = await request.fold<int>(0, (total, chunk) {
        final nextTotal = total + chunk.length;
        if (nextTotal > _maxLocalMutationDrainBytes) {
          throw const _LocalMutationBodyTooLarge();
        }
        if (nextTotal > _maxLocalMutationBodyBytes) {
          tooLarge = true;
          bytes.clear();
        } else if (!tooLarge) {
          bytes.add(chunk);
        }
        return nextTotal;
      }).timeout(requestBodyTimeout);
      if (tooLarge) {
        return (body: null, error: 'request body too large', status: 413);
      }
      if (total == 0) {
        return (body: null, error: 'request body is required', status: 400);
      }
      final decoded = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (decoded is! Map || decoded.keys.any((key) => key is! String)) {
        return (
          body: null,
          error: 'request body must be an object',
          status: 400
        );
      }
      return (
        body: Map<String, dynamic>.from(decoded),
        error: null,
        status: 200,
      );
    } on FormatException {
      return (
        body: null,
        error: 'request body must be valid JSON',
        status: 400
      );
    } on _LocalMutationBodyTooLarge {
      request.response.headers.set(HttpHeaders.connectionHeader, 'close');
      return (body: null, error: 'request body too large', status: 413);
    } on TimeoutException {
      request.response.headers.set(HttpHeaders.connectionHeader, 'close');
      return (body: null, error: 'request body timed out', status: 408);
    }
  }

  String? rejectUnknownFields(
    Map<String, dynamic> body,
    Set<String> allowed,
  ) {
    final unknown = body.keys.where((key) => !allowed.contains(key)).toList()
      ..sort();
    return unknown.isEmpty ? null : 'unknown field: ${unknown.join(', ')}';
  }

  ({_LocalReserveRequest? request, String? error}) parseReserveRequest(
    Map<String, dynamic> body,
  ) {
    final unknown = rejectUnknownFields(body, const {
      'targets',
      'minimum_effective_headroom',
      'lease_seconds',
      'weight_percent',
      'client',
      'idempotency_key',
    });
    if (unknown != null) return (request: null, error: unknown);

    final rawTargets = body['targets'];
    if (rawTargets is! List ||
        rawTargets.isEmpty ||
        rawTargets.length > _maxLocalMutationTargets) {
      return (
        request: null,
        error: 'targets must contain 1..$_maxLocalMutationTargets entries',
      );
    }
    final targets = <_LocalLeaseTarget>[];
    final seenTargets = <String>{};
    for (final rawTarget in rawTargets) {
      if (rawTarget is! Map || rawTarget.keys.any((key) => key is! String)) {
        return (request: null, error: 'each target must be an object');
      }
      final target = Map<String, dynamic>.from(rawTarget);
      final targetUnknown = rejectUnknownFields(
        target,
        const {'provider', 'account'},
      );
      if (targetUnknown != null) return (request: null, error: targetUnknown);
      final parsedProvider = parseExactProviderSelector(target['provider']);
      final provider = parsedProvider.value;
      if (parsedProvider.error != null || provider == null) {
        return (request: null, error: 'target provider is invalid');
      }
      final rawAccount = target['account'];
      String? account;
      if (rawAccount != null) {
        final parsedAccount = parseExactAccountSelector(rawAccount);
        if (parsedAccount.error != null || parsedAccount.value == null) {
          return (request: null, error: 'target account is invalid');
        }
        account = parsedAccount.value;
      }
      final identity = '$provider\u0000${account ?? '*'}';
      if (seenTargets.add(identity)) {
        targets.add(_LocalLeaseTarget(provider, account));
      }
    }

    final rawMinimum = body['minimum_effective_headroom'];
    final minimum = rawMinimum == null ? 0.5 : _finiteDouble(rawMinimum);
    if (minimum == null || minimum < 0 || minimum > 100) {
      return (
        request: null,
        error: 'minimum_effective_headroom must be between 0 and 100',
      );
    }
    final parsedSeconds = parseLeaseSeconds(body['lease_seconds']);
    if (parsedSeconds.error != null || parsedSeconds.value == null) {
      return (request: null, error: parsedSeconds.error);
    }
    final seconds = parsedSeconds.value!;
    final parsedWeight = parseLeaseWeight(body['weight_percent']);
    if (parsedWeight.error != null || parsedWeight.value == null) {
      return (request: null, error: parsedWeight.error);
    }
    final weight = parsedWeight.value!;
    final parsedClient = parseLeaseClient(body['client']);
    if (parsedClient.error != null) {
      return (request: null, error: parsedClient.error);
    }
    final client = parsedClient.value;
    final parsedIdempotency = parseIdempotencyKey(body['idempotency_key']);
    if (parsedIdempotency.error != null) {
      return (request: null, error: 'idempotency_key is invalid');
    }

    return (
      request: _LocalReserveRequest(
        targets: List.unmodifiable(targets),
        minimumEffectiveHeadroom: minimum,
        leaseSeconds: seconds,
        weightPercent: weight,
        client: client,
        idempotencyKey: parsedIdempotency.value,
      ),
      error: null,
    );
  }

  List<String>? queryValues(Uri uri, String snakeName, String kebabName) {
    final values = snakeName == kebabName
        ? [...?uri.queryParametersAll[snakeName]]
        : [
            ...?uri.queryParametersAll[snakeName],
            ...?uri.queryParametersAll[kebabName],
          ];
    return values.isEmpty ? null : values;
  }

  String? repeatedSingletonQueryParameter(Uri uri) {
    const repeatableParameters = {'exclude', 'cost_penalty'};
    final counts = <String, int>{};
    for (final entry in uri.queryParametersAll.entries) {
      final canonical = entry.key.replaceAll('-', '_');
      if (repeatableParameters.contains(canonical)) continue;
      counts[canonical] = (counts[canonical] ?? 0) + entry.value.length;
    }
    final repeated = [
      for (final entry in counts.entries)
        if (entry.value > 1) entry.key,
    ]..sort();
    return repeated.isEmpty
        ? null
        : '${repeated.first} may be specified only once';
  }

  ({bool value, String? error}) queryBoolean(
    Uri uri,
    String snakeName,
    String kebabName,
  ) {
    final values = queryValues(uri, snakeName, kebabName);
    if (values == null) return (value: false, error: null);
    final normalized = values.last.trim().toLowerCase();
    if (normalized.isEmpty ||
        normalized == '1' ||
        normalized == 'true' ||
        normalized == 'yes' ||
        normalized == 'on') {
      return (value: true, error: null);
    }
    if (normalized == '0' ||
        normalized == 'false' ||
        normalized == 'no' ||
        normalized == 'off') {
      return (value: false, error: null);
    }
    return (value: false, error: '$snakeName must be a boolean');
  }

  ({double weight, String? error}) queryCostWeight(
    Uri uri,
    bool hasPenalties,
  ) {
    final values = queryValues(uri, 'cost_weight', 'cost-weight');
    if (values == null) return (weight: hasPenalties ? 1.0 : 0.0, error: null);
    final raw = values.last.trim();
    final weight = double.tryParse(raw);
    if (weight == null ||
        !weight.isFinite ||
        weight < 0 ||
        weight > kMaxRoutingCostWeight) {
      return (
        weight: 0.0,
        error: 'cost_weight must be between 0 and 10',
      );
    }
    return (weight: weight, error: null);
  }

  ({double threshold, String? error}) queryQuotaStretchThreshold(
    Uri uri,
    bool enabled,
  ) {
    final values = queryValues(
      uri,
      'quota_stretch_threshold_percent',
      'quota-stretch-threshold-percent',
    );
    if (values == null) {
      return (threshold: kDefaultQuotaStretchThreshold, error: null);
    }
    if (!enabled) {
      return (
        threshold: kDefaultQuotaStretchThreshold,
        error: 'quota_stretch_threshold_percent requires quota_stretch=true',
      );
    }
    final threshold = double.tryParse(values.last.trim());
    if (threshold == null ||
        !threshold.isFinite ||
        threshold < kMinQuotaStretchThreshold ||
        threshold > kMaxQuotaStretchThreshold) {
      return (
        threshold: kDefaultQuotaStretchThreshold,
        error: 'quota_stretch_threshold_percent must be between '
            '${kMinQuotaStretchThreshold.round()} and '
            '${kMaxQuotaStretchThreshold.round()}',
      );
    }
    return (threshold: threshold, error: null);
  }

  ({ModelRequirements? requirements, String? error}) queryRouteRequirements(
    Uri uri,
  ) {
    final taskValues = queryValues(uri, 'task', 'task');
    final contextValues = queryValues(uri, 'min_context', 'min-context');
    final tierFloorValues = queryValues(uri, 'tier_floor', 'tier-floor');
    final tierCeilingValues = queryValues(uri, 'tier_ceiling', 'tier-ceiling');
    final budgetValues = queryValues(uri, 'budget', 'budget');
    final tools = queryBoolean(uri, 'require_tools', 'require-tools');
    final vision = queryBoolean(uri, 'require_vision', 'require-vision');
    final reasoning =
        queryBoolean(uri, 'require_reasoning', 'require-reasoning');
    for (final flag in [tools, vision, reasoning]) {
      if (flag.error != null) {
        return (requirements: null, error: flag.error);
      }
    }
    final hasRequirements = taskValues != null ||
        contextValues != null ||
        tools.value ||
        vision.value ||
        reasoning.value ||
        tierFloorValues != null ||
        tierCeilingValues != null ||
        budgetValues != null;
    if (!hasRequirements) return (requirements: null, error: null);
    final rawTask = taskValues?.last.trim().toLowerCase();
    const taskChoices = {'simple', 'standard', 'hard', 'complex', 'reasoning'};
    if (rawTask != null && !taskChoices.contains(rawTask)) {
      return (requirements: null, error: 'unknown task profile: "$rawTask"');
    }
    final rawBudget = budgetValues?.last.trim().toLowerCase();
    if (rawBudget != null && rawBudget.isEmpty) {
      return (requirements: null, error: 'unknown budget policy: ""');
    }
    final budget = rawBudget == null
        ? ModelBudgetPolicy.any
        : modelBudgetPolicyFromName(rawBudget);
    if (budget == null) {
      return (
        requirements: null,
        error: 'unknown budget policy: "$rawBudget"',
      );
    }
    final rawContext = contextValues?.last.trim();
    final minContext = rawContext == null ? null : int.tryParse(rawContext);
    if (rawContext != null &&
        (minContext == null || minContext <= 0 || minContext > 1 << 31)) {
      return (
        requirements: null,
        error: 'min_context must be a positive integer up to ${1 << 31}',
      );
    }
    const tierRanks = {'light': 0, 'standard': 1, 'flagship': 2};
    final tierFloor = tierFloorValues?.last.trim().toLowerCase();
    final tierCeiling = tierCeilingValues?.last.trim().toLowerCase();
    if (tierFloor != null && !tierRanks.containsKey(tierFloor)) {
      return (requirements: null, error: 'unknown tier_floor: "$tierFloor"');
    }
    if (tierCeiling != null && !tierRanks.containsKey(tierCeiling)) {
      return (
        requirements: null,
        error: 'unknown tier_ceiling: "$tierCeiling"'
      );
    }
    if (tierFloor != null &&
        tierCeiling != null &&
        tierRanks[tierFloor]! > tierRanks[tierCeiling]!) {
      return (
        requirements: null,
        error: 'tier_floor cannot be higher than tier_ceiling',
      );
    }
    final profile = taskProfile(rawTask);
    final explicit = ModelRequirements(
      minContextTokens: minContext,
      requireTools: tools.value,
      requireVision: vision.value,
      requireReasoning: reasoning.value,
      tierFloor: tierFloor,
      tierCeiling: tierCeiling,
      budgetPolicy: budget,
    );
    final parsed = profile.merge(explicit);
    if (parsed.isEmpty && rawBudget == null) {
      return (requirements: null, error: null);
    }
    final requirements = rawBudget == null
        ? const ModelRequirements(budgetPolicy: ModelBudgetPolicy.quota)
            .merge(parsed)
        : parsed;
    return (requirements: requirements, error: null);
  }

  List<Map<String, dynamic>> activeLeaseJson(List<RouteLease> leases) =>
      leaseDiscounts(leases)
          .map((discount) => discount.toJson())
          .toList(growable: false);

  Future<void> handleReserveMutation(
    HttpRequest request,
    Map<String, dynamic> body,
  ) async {
    final parsed = parseReserveRequest(body);
    if (parsed.error != null) {
      writeJson(request, {'error': parsed.error}, HttpStatus.badRequest);
      return;
    }
    final reserveRequest = parsed.request!;
    final collected = await snapshot();
    // Collection can involve bounded provider metadata calls. Timestamp the
    // decision and TTL after it completes so a slow read cannot create a lease
    // that is already partly or fully expired when returned.
    final current = now();
    final candidates = collected
        .where((quota) =>
            !quota.isLocal &&
            _matchesLocalLeaseTarget(quota, reserveRequest.targets))
        .toList(growable: false);
    if (candidates.isEmpty) {
      final active = leaseStore.active(current);
      writeJson(request, {
        'schema': 'quotabot.reserve.v1',
        'as_of': current,
        'reserved': false,
        'reused': false,
        'reason': 'no requested provider account is available',
        'lease': null,
        'selected': null,
        'active_leases': activeLeaseJson(active),
      });
      return;
    }

    final burnStats = recentBurnStatsByQuota(candidates, current);
    final fitrEvidence = loadFitrEvidenceMap(now: current);
    final admissionGates = providerRouteCapabilityGates(
      candidates,
      current,
      catalog: catalog,
    ).requestAdmissionByQuotaKey;
    final pipePenalties = routeSummaryProvider().pipePenaltyByProvider(
      now: current,
    );
    Decision evaluate(List<RouteLease> activeLeases) => decide(
          candidates,
          current,
          context: providerRouteDecisionContext(
            candidates,
            current,
            comfortThreshold: reserveRequest.minimumEffectiveHeadroom,
            burnStatsByProvider: burnStats,
            activeLeases: activeLeases,
            pipePenaltyByProvider: pipePenalties,
            catalog: catalog,
            fitrEvidence: fitrEvidence,
          ),
        );

    RouteCandidate? selected;
    RouteSuggestion? selectionRoute;
    final reservation = leaseStore.selectAndReserve(
      select: (activeLeases) {
        final route = evaluate(activeLeases).route;
        final target = route.recommended;
        if (target == null) {
          return const RouteLeaseSelection.unavailable(
            'no reservable provider available',
          );
        }
        final effective = target.effectiveHeadroom;
        if (target.isLocal ||
            !target.available ||
            effective == null ||
            effective <= kSpentHeadroomFloor ||
            effective < reserveRequest.minimumEffectiveHeadroom) {
          return const RouteLeaseSelection.unavailable(
            'no requested provider has enough effective headroom',
          );
        }
        selected = target;
        selectionRoute = route;
        return RouteLeaseSelection.selected(
          RouteLeaseTarget(
            provider: target.provider,
            account: target.account,
          ),
        );
      },
      now: current,
      leaseSeconds: reserveRequest.leaseSeconds,
      weightPercent: reserveRequest.weightPercent,
      client: reserveRequest.client,
      idempotencyKey: reserveRequest.idempotencyKey,
      reuseWhere: (lease) => candidates.any(
        (quota) =>
            normalizeLeaseProvider(quota.provider) == lease.provider &&
            normalizeLeaseAccount(quota.account) == lease.account &&
            !quota.requestAdmission.blocksRequests &&
            !(admissionGates[quotaIdentityKeyFor(quota)]?.blocksRequests ??
                false),
      ),
    );

    final lease = reservation.lease;
    if (reservation.reserved && lease != null) {
      if (selected == null || !_routeCandidateMatchesLease(selected!, lease)) {
        final beforeThisLease = reservation.activeLeases
            .where((active) => active.id != lease.id)
            .toList(growable: false);
        final route = evaluate(beforeThisLease).route;
        for (final candidate in route.ranked) {
          if (_routeCandidateMatchesLease(candidate, lease)) {
            selected = candidate;
            selectionRoute = route;
            break;
          }
        }
      }
      if (selected == null && !reservation.reused) {
        final released = leaseStore.release(leaseId: lease.id, now: current);
        writeJson(request, {
          'schema': 'quotabot.reserve.v1',
          'as_of': current,
          'reserved': false,
          'reused': false,
          'reason': 'reserved target could not be verified',
          'lease': null,
          'selected': null,
          'active_leases': activeLeaseJson(released.activeLeases),
        });
        return;
      }
    }

    writeJson(request, {
      'schema': 'quotabot.reserve.v1',
      'as_of': current,
      'reserved': reservation.reserved && selected != null,
      'reused': reservation.reused,
      'reason': reservation.reason,
      'lease': reservation.lease?.toJson(),
      'selected': selected?.toJson(),
      if (selectionRoute != null)
        'decision_id': selectionRoute!.receipt.decisionId,
      'active_leases': activeLeaseJson(reservation.activeLeases),
    });
  }

  void handleReleaseMutation(
    HttpRequest request,
    Map<String, dynamic> body,
  ) {
    final unknown = rejectUnknownFields(body, const {'lease_id'});
    final parsedId = parseLeaseId(body['lease_id']);
    if (unknown != null || parsedId.error != null || parsedId.value == null) {
      writeJson(
        request,
        {'error': unknown ?? parsedId.error ?? 'lease_id is invalid'},
        HttpStatus.badRequest,
      );
      return;
    }
    final current = now();
    final release = leaseStore.release(leaseId: parsedId.value!, now: current);
    writeJson(request, {
      'schema': 'quotabot.release.v1',
      'as_of': current,
      'released': release.released,
      'reason': release.reason,
      'lease_id': parsedId.value,
      'lease': release.lease?.toJson(),
      'active_leases': activeLeaseJson(release.activeLeases),
    });
  }

  void handleRenewMutation(
    HttpRequest request,
    Map<String, dynamic> body,
  ) {
    final unknown =
        rejectUnknownFields(body, const {'lease_id', 'lease_seconds'});
    final parsedId = parseLeaseId(body['lease_id']);
    final parsedSeconds = parseLeaseSeconds(body['lease_seconds']);
    final error = unknown ?? parsedId.error ?? parsedSeconds.error;
    if (error != null ||
        parsedId.value == null ||
        parsedSeconds.value == null) {
      writeJson(request, {'error': error}, HttpStatus.badRequest);
      return;
    }
    final current = now();
    final renewal = leaseStore.renew(
      leaseId: parsedId.value!,
      now: current,
      leaseSeconds: parsedSeconds.value!,
    );
    writeJson(request, {
      'schema': 'quotabot.renew.v1',
      'as_of': current,
      'renewed': renewal.renewed,
      'reason': renewal.reason,
      'lease_id': parsedId.value,
      'lease': renewal.lease?.toJson(),
      'active_leases': activeLeaseJson(renewal.activeLeases),
    });
  }

  void handleOutcomeReportMutation(
    HttpRequest request,
    Map<String, dynamic> body,
  ) {
    final unknown = rejectUnknownFields(body, const {
      'provider',
      'outcome',
      'account',
      'lease_id',
      'http_status',
      'retry_after_seconds',
      'harness',
    });
    if (unknown != null) {
      writeJson(request, {'error': unknown}, HttpStatus.badRequest);
      return;
    }
    final current = now();
    final result = recordHarnessOutcome(
      provider: body['provider'],
      outcome: body['outcome'],
      account: body['account'],
      leaseId: body['lease_id'],
      httpStatus: body['http_status'],
      retryAfterSeconds: body['retry_after_seconds'],
      harness: body['harness'],
      leaseStore: leaseStore,
      now: current,
    );
    if (!result.recorded) {
      writeJson(
        request,
        {'error': result.reason ?? 'outcome report is invalid'},
        HttpStatus.badRequest,
      );
      return;
    }
    writeJson(request, result.toJson(), HttpStatus.ok);
  }

  ({int? deadlineMs, String? error}) queryDeadlineMs(Uri uri) {
    final values = queryValues(uri, 'deadline_ms', 'deadline-ms');
    if (values == null) return (deadlineMs: null, error: null);
    final raw = values.last.trim();
    final parsed = int.tryParse(raw);
    return parseDeadlineMs(parsed ?? raw);
  }

  Map<String, dynamic> boundedQueryMetadata(
    BoundedQuotaSnapshot bounded,
    List<ProviderQuota> filtered,
    Set<String> excludedProviders,
    int current,
  ) {
    final filteredRefreshing = [
      for (final id in bounded.refreshingProviders)
        if (!excludedProviders.contains(id)) id,
    ];
    final sameScope = filtered.length == bounded.providers.length &&
        filteredRefreshing.length == bounded.refreshingProviders.length;
    final asOf = filtered.length == bounded.providers.length
        ? bounded.snapshotAsOf
        : oldestPositiveSnapshotAsOf(filtered);
    final ageSeconds =
        asOf == null ? null : (current - asOf).clamp(0, 1 << 31).toInt();
    final stale = sameScope
        ? bounded.snapshotStale
        : isSnapshotStaleAt(
            filtered,
            asOf,
            ageSeconds,
            current,
            defaultBoundedSnapshotMaxAgeSeconds,
          );
    return {
      'answered_from': bounded.answeredFrom.wireName,
      'refreshing_providers': List<String>.unmodifiable(filteredRefreshing),
      'snapshot_as_of': asOf,
      'snapshot_age_seconds': ageSeconds,
      'snapshot_stale': stale,
      'snapshot_stale_scope': bounded.snapshotStaleScope,
    };
  }

  Future<void> handleSnapshot(HttpRequest request) async {
    const allowedQueryParameters = {'exclude', 'deadline_ms', 'deadline-ms'};
    final unknownParameters = request.uri.queryParametersAll.keys
        .where((name) => !allowedQueryParameters.contains(name))
        .toList()
      ..sort();
    if (unknownParameters.isNotEmpty) {
      writeJson(
        request,
        {
          'error': 'unknown query parameter: ${unknownParameters.join(', ')}',
        },
        HttpStatus.badRequest,
      );
      return;
    }
    final repeatedParameter = repeatedSingletonQueryParameter(request.uri);
    if (repeatedParameter != null) {
      writeJson(
        request,
        {'error': repeatedParameter},
        HttpStatus.badRequest,
      );
      return;
    }
    final exclusions = parseProviderExclusions(
      request.uri.queryParametersAll['exclude'],
    );
    if (!exclusions.ok) {
      writeJson(request, {'error': exclusions.error}, HttpStatus.badRequest);
      return;
    }
    final deadline = queryDeadlineMs(request.uri);
    if (deadline.error != null) {
      writeJson(request, {'error': deadline.error}, HttpStatus.badRequest);
      return;
    }
    if (deadline.deadlineMs != null) {
      final bounded = await boundedSnapshot(
        Duration(milliseconds: deadline.deadlineMs!),
      );
      final current = now();
      final results = filterExcludedProviders(
        bounded.providers,
        exclusions.providers,
      );
      writeJson(request, {
        'schema': 'quotabot.v1',
        'generated_at': current,
        ...boundedQueryMetadata(
          bounded,
          results,
          exclusions.providers,
          current,
        ),
        'providers': results.map((r) => r.toJson()).toList(),
      });
      return;
    }
    final results = filterExcludedProviders(
      await snapshot(),
      exclusions.providers,
    );
    writeJson(request, {
      'schema': 'quotabot.v1',
      'generated_at': now(),
      'providers': results.map((r) => r.toJson()).toList(),
    });
  }

  Future<void> handleMutation(HttpRequest request) async {
    if (!authorizedMutation(request)) {
      request.response.headers.set(
        HttpHeaders.wwwAuthenticateHeader,
        'Bearer realm="quotabot-local"',
      );
      await rejectWithoutReadingBody(
        request,
        {'error': 'unauthorized'},
        HttpStatus.unauthorized,
      );
      return;
    }
    if (request.uri.hasQuery) {
      await rejectWithoutReadingBody(
        request,
        {'error': 'query parameters are not allowed'},
        HttpStatus.badRequest,
      );
      return;
    }
    final contentType = request.headers.contentType;
    if (contentType == null ||
        contentType.mimeType.toLowerCase() != 'application/json') {
      await rejectWithoutReadingBody(
        request,
        {'error': 'content type must be application/json'},
        HttpStatus.unsupportedMediaType,
      );
      return;
    }
    if (request.contentLength > _maxLocalMutationDrainBytes) {
      await rejectWithoutReadingBody(
        request,
        {'error': 'request body too large'},
        HttpStatus.requestEntityTooLarge,
      );
      return;
    }
    final decoded = await readMutationBody(request);
    if (decoded.error != null) {
      writeJson(request, {'error': decoded.error}, decoded.status);
      return;
    }
    switch (request.uri.path) {
      case '/leases/reserve':
        await handleReserveMutation(request, decoded.body!);
      case '/leases/renew':
        handleRenewMutation(request, decoded.body!);
      case '/leases/release':
        handleReleaseMutation(request, decoded.body!);
      case '/outcomes/report':
        handleOutcomeReportMutation(request, decoded.body!);
    }
  }

  // Answers the /suggest route: parse and validate the routing query, then write
  // the decision. Each validation failure writes a 400 and returns; the caller
  // owns closing the response, so no handler closes it here.
  Future<void> handleSuggest(HttpRequest request) async {
    const allowedQueryParameters = {
      'exclude',
      'deadline_ms',
      'deadline-ms',
      'cost_penalty',
      'cost-penalty',
      'cost_weight',
      'cost-weight',
      'task',
      'min_context',
      'min-context',
      'require_tools',
      'require-tools',
      'require_vision',
      'require-vision',
      'require_reasoning',
      'require-reasoning',
      'tier_floor',
      'tier-floor',
      'tier_ceiling',
      'tier-ceiling',
      'budget',
      'local_first',
      'local-first',
      'quota_stretch',
      'quota-stretch',
      'quota_stretch_threshold_percent',
      'quota-stretch-threshold-percent',
    };
    final unknownParameters = request.uri.queryParametersAll.keys
        .where((name) => !allowedQueryParameters.contains(name))
        .toList()
      ..sort();
    if (unknownParameters.isNotEmpty) {
      writeJson(
        request,
        {
          'error': 'unknown query parameter: ${unknownParameters.join(', ')}',
        },
        HttpStatus.badRequest,
      );
      return;
    }
    final repeatedParameter = repeatedSingletonQueryParameter(request.uri);
    if (repeatedParameter != null) {
      writeJson(
        request,
        {'error': repeatedParameter},
        HttpStatus.badRequest,
      );
      return;
    }
    final exclusions = parseProviderExclusions(
      request.uri.queryParametersAll['exclude'],
    );
    if (!exclusions.ok) {
      writeJson(request, {'error': exclusions.error}, HttpStatus.badRequest);
      return;
    }
    final costPenalties = parseProviderCostPenalties(
      queryValues(request.uri, 'cost_penalty', 'cost-penalty'),
    );
    if (!costPenalties.ok) {
      writeJson(request, {'error': costPenalties.error}, HttpStatus.badRequest);
      return;
    }
    final costWeight = queryCostWeight(
      request.uri,
      costPenalties.penalties.isNotEmpty,
    );
    if (costWeight.error != null) {
      writeJson(request, {'error': costWeight.error}, HttpStatus.badRequest);
      return;
    }
    final routeRequirements = queryRouteRequirements(request.uri);
    if (routeRequirements.error != null) {
      writeJson(
        request,
        {'error': routeRequirements.error},
        HttpStatus.badRequest,
      );
      return;
    }
    final localFirst = queryBoolean(
      request.uri,
      'local_first',
      'local-first',
    );
    if (localFirst.error != null) {
      writeJson(
        request,
        {'error': localFirst.error},
        HttpStatus.badRequest,
      );
      return;
    }
    final quotaStretch = queryBoolean(
      request.uri,
      'quota_stretch',
      'quota-stretch',
    );
    if (quotaStretch.error != null) {
      writeJson(
        request,
        {'error': quotaStretch.error},
        HttpStatus.badRequest,
      );
      return;
    }
    if (localFirst.value && quotaStretch.value) {
      writeJson(
        request,
        {'error': 'local_first and quota_stretch are mutually exclusive'},
        HttpStatus.badRequest,
      );
      return;
    }
    final stretchThreshold = queryQuotaStretchThreshold(
      request.uri,
      quotaStretch.value,
    );
    if (stretchThreshold.error != null) {
      writeJson(
        request,
        {'error': stretchThreshold.error},
        HttpStatus.badRequest,
      );
      return;
    }
    final deadline = queryDeadlineMs(request.uri);
    if (deadline.error != null) {
      writeJson(request, {'error': deadline.error}, HttpStatus.badRequest);
      return;
    }
    final BoundedQuotaSnapshot? bounded = deadline.deadlineMs == null
        ? null
        : await boundedSnapshot(
            Duration(milliseconds: deadline.deadlineMs!),
          );
    final rawSnap = bounded == null ? await snapshot() : bounded.providers;
    final snap = filterExcludedProviders(rawSnap, exclusions.providers);
    final current = now();
    final boundedMeta = bounded == null
        ? const <String, dynamic>{}
        : boundedQueryMetadata(
            bounded,
            snap,
            exclusions.providers,
            current,
          );
    final activeLeases = leaseStore.active(current);
    writeJson(
      request,
      {
        ...decide(
          snap,
          current,
          context: providerRouteDecisionContext(
            snap,
            current,
            burnStatsByProvider: recentBurnStatsByQuota(snap, current),
            activeLeases: activeLeases,
            preferLocal: localFirst.value,
            quotaStretch: quotaStretch.value,
            quotaStretchThreshold: stretchThreshold.threshold,
            costPenaltyByProvider: costPenalties.penalties,
            costWeight: costWeight.weight,
            pipePenaltyByProvider: routeSummaryProvider().pipePenaltyByProvider(
              now: current,
            ),
            catalog: catalog,
            routeRequirements: routeRequirements.requirements,
            fitrEvidence: loadFitrEvidenceMap(now: current),
            snapshotSource:
                bounded == null ? 'live' : bounded.answeredFrom.wireName,
            snapshotAsOf: boundedMeta['snapshot_as_of'] as int?,
            snapshotStale: boundedMeta['snapshot_stale'] as bool?,
          ),
        ).route.toJson(),
        ...boundedMeta,
      },
    );
  }

  void handleServerProof(HttpRequest request) {
    final token = mutationToken;
    if (token == null) {
      writeJson(request, {'error': 'not found'}, HttpStatus.notFound);
      return;
    }
    final query = request.uri.queryParametersAll;
    if (query.length != 1 ||
        !query.containsKey('nonce') ||
        query['nonce']!.length != 1 ||
        !isValidLocalHttpServerProofNonce(query['nonce']!.single)) {
      writeJson(
          request, {'error': 'invalid proof nonce'}, HttpStatus.badRequest);
      return;
    }
    if (!server.address.isLoopback) {
      writeJson(request, {'error': 'server identity unavailable'},
          HttpStatus.internalServerError);
      return;
    }
    final nonce = query['nonce']!.single;
    final endpoint = localHttpServerEndpoint(
      server.address,
      server.port,
    );
    writeJson(request, {
      'schema': localHttpServerProofSchema,
      'nonce': nonce,
      'proof': localHttpServerProof(
        token: token,
        nonce: nonce,
        endpoint: endpoint,
      ),
    });
  }

  // Routes one request to its handler. Handlers only write a response; they
  // never close it, so [serve] can own closing exactly once. A rejected Host or
  // method short-circuits before any snapshot or provider work.
  Future<void> handleRequest(HttpRequest request) async {
    // Reject unsafe browser authority, Origin, and Fetch Metadata before doing
    // any provider work. Host blocks DNS rebinding. Origin and Sec-Fetch-Site
    // block a public web page from making a blind cross-origin subresource
    // request that triggers collection or cache writes even though CORS keeps
    // it from reading the response.
    final hostValues = request.headers['host'];
    if (hostValues != null &&
        (hostValues.length != 1 || !_isLoopbackHost(hostValues.single))) {
      await rejectWithoutReadingBody(
        request,
        {'error': 'forbidden host'},
        HttpStatus.forbidden,
      );
      return;
    }
    final origins = request.headers['origin'];
    if (origins != null &&
        (origins.length != 1 || !_isLoopbackOrigin(origins.single))) {
      await rejectWithoutReadingBody(
        request,
        {'error': 'forbidden origin'},
        HttpStatus.forbidden,
      );
      return;
    }
    if (origins == null && !_allowsOriginlessFetchMetadata(request.headers)) {
      await rejectWithoutReadingBody(
        request,
        {'error': 'forbidden fetch metadata'},
        HttpStatus.forbidden,
      );
      return;
    }
    final path = request.uri.path;
    final mutationPath = path == '/leases/reserve' ||
        path == '/leases/renew' ||
        path == '/leases/release' ||
        path == '/outcomes/report';
    if (mutationPath) {
      if (mutationToken == null) {
        await rejectWithoutReadingBody(
          request,
          {'error': 'not found'},
          HttpStatus.notFound,
        );
        return;
      }
      if (request.method != 'POST') {
        request.response.headers.set(HttpHeaders.allowHeader, 'POST');
        await rejectWithoutReadingBody(
          request,
          {'error': 'method not allowed'},
          HttpStatus.methodNotAllowed,
        );
        return;
      }
      await handleMutation(request);
      return;
    }
    if (request.method != 'GET') {
      request.response.headers.set(HttpHeaders.allowHeader, 'GET');
      await rejectWithoutReadingBody(
        request,
        {'error': 'method not allowed'},
        HttpStatus.methodNotAllowed,
      );
      return;
    }
    if (requestMayHaveBody(request)) {
      await rejectWithoutReadingBody(
        request,
        {'error': 'request body is not allowed'},
        HttpStatus.badRequest,
      );
      return;
    }
    switch (path) {
      case '/':
        await handleSnapshot(request);
      case '/suggest':
        await handleSuggest(request);
      case localHttpServerProofPath:
        handleServerProof(request);
      case '/health':
        if (rejectUnknownQuery(request)) return;
        writeJson(request, {'ok': true, 'generated_at': now()});
      default:
        if (path.startsWith('/providers/')) {
          final unknownParameters = request.uri.queryParametersAll.keys
              .where((name) => name != 'deadline_ms' && name != 'deadline-ms')
              .toList()
            ..sort();
          if (unknownParameters.isNotEmpty) {
            writeJson(
              request,
              {
                'error':
                    'unknown query parameter: ${unknownParameters.join(', ')}',
              },
              HttpStatus.badRequest,
            );
            return;
          }
          final repeatedParameter =
              repeatedSingletonQueryParameter(request.uri);
          if (repeatedParameter != null) {
            writeJson(
              request,
              {'error': repeatedParameter},
              HttpStatus.badRequest,
            );
            return;
          }
          final deadline = queryDeadlineMs(request.uri);
          if (deadline.error != null) {
            writeJson(
              request,
              {'error': deadline.error},
              HttpStatus.badRequest,
            );
            return;
          }
          final rawName = path.substring('/providers/'.length);
          final parsed = parseExactProviderSelector(rawName);
          if (parsed.error != null || parsed.value == null) {
            writeJson(
              request,
              {'error': parsed.error ?? 'provider is invalid'},
              HttpStatus.badRequest,
            );
            return;
          }
          final BoundedQuotaSnapshot? bounded = deadline.deadlineMs == null
              ? null
              : await boundedSnapshot(
                  Duration(milliseconds: deadline.deadlineMs!),
                );
          final providers =
              bounded == null ? await snapshot() : bounded.providers;
          final current = now();
          final matched = providers.where((r) => r.provider == parsed.value);
          final match = bestProviderAccountForCheck(matched, current);
          if (match == null) {
            writeJson(
              request,
              {
                'error': 'unknown provider',
                if (bounded != null)
                  ...boundedQueryMetadata(
                    bounded,
                    matched.toList(growable: false),
                    const {},
                    current,
                  ),
              },
              HttpStatus.notFound,
            );
          } else {
            writeJson(request, {
              ...match.toJson(),
              if (bounded != null)
                ...boundedQueryMetadata(
                  bounded,
                  matched.toList(growable: false),
                  const {},
                  current,
                ),
            });
          }
        } else {
          writeJson(request, {'error': 'not found'}, HttpStatus.notFound);
        }
    }
  }

  Future<void> process(HttpRequest request) async {
    // Every request is answered and its response closed exactly once, here:
    // handlers only write, so no route can leak an open socket or double
    // close. A write or close can itself throw if the client disconnected
    // mid-response; guard both so one ill-timed abort cannot stop the server.
    try {
      await handleRequest(request);
    } catch (error) {
      // Do not leak internal exception detail to the client.
      final safePath = stripTerminalControl(request.uri.path);
      final boundedPath = safePath.length <= 160
          ? safePath
          : '${safePath.substring(0, 160)}...';
      log?.call(
        'local server ${stripTerminalControl(request.method)} $boundedPath '
        'failed: ${error.runtimeType}',
      );
      try {
        writeJson(
          request,
          {'error': 'internal error'},
          HttpStatus.internalServerError,
        );
      } catch (_) {}
    }
    try {
      await request.response.close();
    } catch (_) {}
  }

  Future<void> serve() async {
    var activeRequests = 0;
    await for (final request in server) {
      if (activeRequests >= maxConcurrentRequests) {
        try {
          request.response.headers
            ..set(HttpHeaders.retryAfterHeader, '1')
            ..set(HttpHeaders.connectionHeader, 'close');
          await rejectWithoutReadingBody(
            request,
            {'error': 'server busy'},
            HttpStatus.serviceUnavailable,
          );
          await request.response.close();
        } catch (_) {}
        continue;
      }
      // Do not let a slow provider metadata read head-of-line block /health or
      // unrelated clients. Snapshot-backed routes still share the single
      // in-flight collection above, so concurrency cannot multiply provider
      // calls during the throttle window. The active limit bounds pending
      // response futures if clients or a provider read stall.
      activeRequests++;
      unawaited(process(request).whenComplete(() => activeRequests--));
    }
  }

  unawaited(serve());
  return server;
}

/// True when a request's Host header names a loopback host, ignoring the port.
/// A missing Host header (HTTP/1.0, some raw clients) is allowed because the
/// socket already only accepts loopback connections; the guard exists to defeat
/// browser DNS rebinding, which always sends the attacker's Host.
bool _isLoopbackHost(String? host) {
  if (host == null || host.isEmpty) return true;
  var hostname = host.trim();
  if (hostname.startsWith('[')) {
    final close = hostname.indexOf(']');
    if (close < 0) return false;
    final suffix = hostname.substring(close + 1);
    if (suffix.isNotEmpty && !_isValidHostPort(suffix)) return false;
    hostname = hostname.substring(1, close);
  } else {
    final firstColon = hostname.indexOf(':');
    if (firstColon >= 0) {
      if (hostname.indexOf(':', firstColon + 1) >= 0) return false;
      final suffix = hostname.substring(firstColon);
      if (!_isValidHostPort(suffix)) return false;
      hostname = hostname.substring(0, firstColon);
    }
  }
  return isLoopbackMcpHost(hostname);
}

bool _isValidHostPort(String suffix) {
  if (!suffix.startsWith(':')) return false;
  final rawPort = suffix.substring(1);
  if (!RegExp(r'^[0-9]+$').hasMatch(rawPort)) return false;
  final port = int.tryParse(rawPort);
  return port != null && port >= 1 && port <= 65535;
}

bool _isLoopbackOrigin(String origin) {
  final uri = Uri.tryParse(origin);
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
    return false;
  }
  if (!uri.hasAuthority ||
      uri.userInfo.isNotEmpty ||
      uri.path.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return false;
  }
  try {
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return false;
  } on FormatException {
    return false;
  }
  final host = uri.host.toLowerCase();
  if (host == 'localhost') return true;
  final address = InternetAddress.tryParse(host);
  if (address == null) return false;
  return switch (address.type) {
    InternetAddressType.IPv4 => address.address.startsWith('127.'),
    InternetAddressType.IPv6 => address.address == '::1',
    _ => false,
  };
}

bool _allowsOriginlessFetchMetadata(HttpHeaders headers) {
  final site = _singleFetchMetadataValue(headers, 'sec-fetch-site');
  if (site == null) {
    // Non-browser clients do not send Fetch Metadata. The loopback socket and
    // Host guard remain the authority boundary for those clients.
    return headers['sec-fetch-site'] == null;
  }
  if (site == 'same-origin' || site == 'none') return true;
  if (site != 'same-site' && site != 'cross-site') return false;

  // Preserve an explicit user-activated top-level navigation. Subresources,
  // scripts, and automatic navigations do not carry this complete tuple.
  return _singleFetchMetadataValue(headers, 'sec-fetch-mode') == 'navigate' &&
      _singleFetchMetadataValue(headers, 'sec-fetch-dest') == 'document' &&
      _singleFetchMetadataValue(headers, 'sec-fetch-user') == '?1';
}

String? _singleFetchMetadataValue(HttpHeaders headers, String name) {
  final values = headers[name];
  if (values == null || values.length != 1) return null;
  final value = values.single.trim().toLowerCase();
  return value.isEmpty ? null : value;
}

double? _finiteDouble(Object? value) {
  if (value is! num) return null;
  final parsed = value.toDouble();
  return parsed.isFinite ? parsed : null;
}

bool _matchesLocalLeaseTarget(
  ProviderQuota quota,
  List<_LocalLeaseTarget> targets,
) {
  final provider = normalizeLeaseProvider(quota.provider);
  final account = normalizeLeaseAccount(quota.account);
  return targets.any(
    (target) =>
        target.provider == provider &&
        (target.account == null || target.account == account),
  );
}

bool _routeCandidateMatchesLease(RouteCandidate candidate, RouteLease lease) =>
    normalizeLeaseProvider(candidate.provider) == lease.provider &&
    normalizeLeaseAccount(candidate.account) == lease.account;
