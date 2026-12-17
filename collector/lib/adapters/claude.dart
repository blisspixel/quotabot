import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../auth/anthropic_auth.dart';
import '../auth/provider_disconnect.dart';
import '../auth/tokens.dart';
import '../cache.dart';
import '../credential_pool_store.dart';
import '../drift.dart';
import '../http_client.dart';
import '../models.dart';
import '../parsing.dart';
import '../provider_ids.dart';
import '../provider_read_gate.dart';
import '../util.dart';

/// Fetches a fresh access token from quotabot's own Claude grant, or null when
/// no grant is connected. Injectable for tests.
typedef ClaudeGrantToken = Future<String?> Function();

/// Fetches a usable Claude grant together with its opaque evidence identity.
/// Injectable for tests that need to model credential replacement precisely.
typedef ClaudeGrantCredential = Future<ClaudeCredential?> Function();

/// A Claude access token paired with an irreversible local identity for that
/// credential generation. The identity is safe for quota cache keys; the token
/// remains confined to the request header.
class ClaudeCredential {
  final String accessToken;
  final String identity;

  const ClaudeCredential({
    required this.accessToken,
    required this.identity,
  });
}

/// Reads Claude (Anthropic) usage live from the OAuth usage endpoint. This is
/// the account-wide `/usage` data, so it already reflects usage on other
/// machines. It resolves auth in priority order:
///   1. the access token Claude Code stores in ~/.claude/.credentials.json,
///      while it is unexpired - the zero-setup path for a machine you actively
///      use Claude Code on;
///   2. quotabot's own refreshable grant from `quotabot login claude` - the
///      idle-machine path designed to keep the account-wide read live when the
///      host app has not refreshed its token here. Callers still verify the
///      resulting live observation rather than inferring success from a grant.
/// When the host token is long expired and no grant is connected, the desktop
/// app's saved `plan-usage-history.json` sample supplies the seven-day percent
/// for that same host account. A live read still wins.
/// Both OAuth calls are zero-cost metadata reads; quotabot never calls a
/// generation endpoint and never writes the desktop history file.
class ClaudeAdapter {
  static const id = claudeProviderId;
  static const name = claudeProviderName;
  static const _endpoint = 'https://api.anthropic.com/api/oauth/usage';
  static const _profileEndpoint = 'https://api.anthropic.com/api/oauth/profile';

  /// The usage endpoint puts an unrecognized agent in a separate 429 bucket.
  /// The same bearer returns the account windows with the Claude Code prefix.
  /// Community captures of this metadata call still documented that header in
  /// September 2026. A quota read does not call a model.
  static const metadataUserAgent = 'claude-code/2.1';
  static const _profileDeadline = Duration(seconds: 4);
  static const _maxProfileBodyBytes = 64 * 1024;
  static const _duplicateFallbackDeadline = Duration(seconds: 8);

  /// Host access tokens more than five minutes past their recorded expiry are
  /// skipped before contacting Anthropic's OAuth endpoints. Sending
  /// long-expired tokens triggers edge HTTP 429 cooldowns instead of returning
  /// 401, masking the actual refresh step for up to an hour. Tokens within the
  /// grace window still get a last-chance read in case of modest clock skew.
  static const hostTokenExpiredSkipGraceSeconds = 300;
  static final _poolStore = CredentialPoolStore(id);

  final http.Client? _http;
  final File? _credentialsFile;
  final File? _planUsageHistoryFile;
  final ClaudeGrantCredential _grantCredential;
  final bool Function()? _disconnectReader;
  final Duration _grantResolutionDeadline;
  final ProviderReadGate _readGate;

  ClaudeAdapter({
    http.Client? client,
    File? credentialsFile,
    File? planUsageHistoryFile,
    ClaudeGrantToken? grantToken,
    ClaudeGrantCredential? grantCredential,
    bool Function()? disconnectReader,
    ProviderReadGate? readGate,
    Duration grantResolutionDeadline = const Duration(seconds: 8),
  })  : assert(
          grantToken == null || grantCredential == null,
          'provide grantToken or grantCredential, not both',
        ),
        assert(grantResolutionDeadline.inMicroseconds > 0),
        _http = client,
        _credentialsFile = credentialsFile,
        _planUsageHistoryFile = planUsageHistoryFile,
        _disconnectReader = disconnectReader,
        _readGate = readGate ??
            ProviderReadGate(
              acquisitionTimeout: const Duration(seconds: 12),
              minimumLiveInterval:
                  ProviderReadGate.claudeUsageMinimumLiveInterval(),
            ),
        _grantResolutionDeadline = grantResolutionDeadline,
        _grantCredential = grantCredential ??
            (grantToken != null
                ? () async {
                    final token = await grantToken();
                    if (token == null || token.isEmpty) return null;
                    return ClaudeCredential(
                      accessToken: token,
                      identity: opaqueCredentialIdentity(id, token),
                    );
                  }
                : () async {
                    final credential =
                        await AnthropicAuth(client: client).freshCredential();
                    return credential == null
                        ? null
                        : ClaudeCredential(
                            accessToken: credential.accessToken,
                            identity: credential.identity,
                          );
                  });

  Future<ProviderQuota> collect() async {
    final asOf = nowEpoch();
    try {
      if (_isDisconnected()) return _disconnected(asOf);
      final host = _readHostCredential();
      final hostPlan = host?.planEvidence;

      _ReadOutcome? lastError;
      // A fresh host token is the cheapest path and must stay independent of
      // quotabot's optional grant. Resolve that grant only after host auth
      // fails, or when the host token is stale or missing.
      if (host != null && host.fresh) {
        final outcome = await _read(
          host.credential,
          hostPlan,
          asOf,
        );
        if (outcome.quota != null) return outcome.quota!;
        if (!outcome.unauthorized) return outcome.error!;
        lastError = outcome;
      }

      // The optional quotabot grant is independent of Claude Code's host
      // credential. A corrupt grant file or failed refresh must not prevent a
      // stale host token from getting its documented last-chance read.
      final grantCredential = await _resolveGrantCredential();
      if (grantCredential != null) {
        final outcome = await _read(
          grantCredential,
          // The quotabot grant is independent of the host credential and may
          // belong to another Claude account. Do not borrow identity or plan
          // from a host token that was not used for this provider read.
          null,
          asOf,
        );
        if (outcome.quota != null) return outcome.quota!;
        // A 401 means "try the next token"; a non-auth HTTP/network error is
        // terminal for this collection and is reported as-is.
        if (!outcome.unauthorized) return outcome.error!;
        lastError = outcome;
      }

      // A stale host token is the last chance after the self-refreshing grant.
      // Its expiry estimate can be slightly off, so a recently expired token
      // still gets one last-chance read. Long-expired tokens skip network calls
      // so they do not trip edge HTTP 429 cooldowns.
      if (host != null && !host.fresh) {
        if (host.isDefinitivelyExpired(asOf)) {
          lastError ??= _expiredHostOutcome(host, asOf);
        } else {
          final outcome = await _read(
            host.credential,
            hostPlan,
            asOf,
          );
          if (outcome.quota != null) return outcome.quota!;
          if (!outcome.unauthorized) return outcome.error!;
          lastError = outcome;
        }
      }

      if (host == null && grantCredential == null) {
        return ProviderQuota.error(
          id,
          name,
          'no usable Claude login (run claude, or quotabot login claude)',
          asOf,
        );
      }
      final desktop = _desktopHistoryQuota(
        asOf,
        host,
        grantConnected: grantCredential != null,
      );
      if (desktop != null) return desktop;
      // Every candidate token was unauthorized.
      return lastError?.error ??
          ProviderQuota.error(
            id,
            name,
            'token expired (re-run claude, or quotabot login claude)',
            asOf,
            account: host?.identity ?? 'unknown',
            plan: hostPlan?.plan,
            planEvidenceSource: hostPlan?.source,
            planEvidenceAsOf: hostPlan?.asOf,
          );
    } catch (_) {
      return ProviderQuota.error(id, name, 'unable to read Claude usage', asOf);
    }
  }

  /// Reads every active Claude credential identity instead of treating the
  /// first successful token as evidence for the whole provider. Host and
  /// quotabot grants can belong to different accounts, so each distinct
  /// identity receives its own live result. Exact duplicate identities share a
  /// fallback chain and produce one row.
  Future<List<ProviderQuota>> collectAccounts() async {
    final asOf = nowEpoch();
    try {
      if (_isDisconnected()) return [_disconnected(asOf)];
      final host = _readHostCredential();
      final indexedGrantIdentity = AnthropicAuth.currentCredentialIdentity();

      // Start a healthy host read before resolving the independent grant. A
      // slow or broken grant must never consume the provider-wide deadline and
      // hide current host evidence. Skip long-expired host tokens before making
      // a network call so they never burn a 429 cooldown window.
      final hostOutcomeFuture = host == null
          ? null
          : host.isDefinitivelyExpired(asOf)
              ? Future.value(_expiredHostOutcome(host, asOf))
              : _read(
                  host.credential,
                  host.planEvidence,
                  asOf,
                );
      final grant = await _resolveGrantCredential().timeout(
        _grantResolutionDeadline,
        onTimeout: () => null,
      );
      final sameIdentity =
          host != null && grant != null && host.identity == grant.identity;
      final grantOutcomeFuture = grant == null || sameIdentity
          ? null
          : _read(
              grant,
              null,
              asOf,
            );

      final hostOutcome = await hostOutcomeFuture;
      if (sameIdentity) {
        if (hostOutcome!.quota != null || !hostOutcome.unauthorized) {
          return [hostOutcome.quota ?? hostOutcome.error!];
        }
        final fallback = await _read(
          grant,
          null,
          asOf,
          timeout: _duplicateFallbackDeadline,
        );
        return [fallback.quota ?? fallback.error!];
      }

      final outcomes = <_ReadOutcome>[];
      if (hostOutcome != null) {
        outcomes.add(hostOutcome);
      }
      if (grantOutcomeFuture != null) {
        final outcome = await grantOutcomeFuture;
        outcomes.add(outcome);
      }
      final results = _safeAccountRows(outcomes, asOf);
      final desktop = _desktopHistoryQuota(
        asOf,
        host,
        grantConnected: grant != null,
      );
      if (desktop != null &&
          !results.any((quota) => quota.ok && quota.hasWindows)) {
        return [desktop];
      }
      final indexedGrantAccount = indexedGrantIdentity == null
          ? null
          : _cachedAccountForCredential(indexedGrantIdentity);
      if (grantOutcomeFuture == null &&
          isOpaqueCredentialIdentity(indexedGrantIdentity) &&
          !results.any((quota) => quota.account == indexedGrantAccount) &&
          !results.any((quota) => quota.ok && quota.hasWindows)) {
        results.add(_unavailableGrant(asOf, indexedGrantAccount!));
      }
      if (results.isNotEmpty) return results;
      return [
        ProviderQuota.error(
          id,
          name,
          'no usable Claude login (run claude, or quotabot login claude)',
          asOf,
        ),
      ];
    } catch (_) {
      return [
        ProviderQuota.error(id, name, 'unable to read Claude usage', asOf),
      ];
    }
  }

  ProviderQuota _unavailableGrant(int asOf, String identity) =>
      ProviderQuota.error(
        id,
        name,
        'unable to refresh Claude grant (run quotabot login claude)',
        asOf,
        account: identity,
      );

  /// Last resort after a long-expired host token and no connected grant.
  /// A live OAuth error is left alone: this does not hide a 401, 429, or
  /// malformed usage body behind the desktop file.
  ProviderQuota? _desktopHistoryQuota(
    int asOf,
    _HostCredential? host, {
    required bool grantConnected,
  }) {
    if (grantConnected || host == null || !host.isDefinitivelyExpired(asOf)) {
      return null;
    }
    try {
      final raw = readBoundedLocalFile(
        _planUsageHistoryFile ?? claudeDesktopPlanUsageHistoryFile(),
        maxBytes: 256 * 1024,
      );
      if (raw == null) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final parsed = claudeDesktopPlanUsageHistory(
        decoded,
        observedAt: asOf,
        organizationId: host.organizationId,
      );
      if (parsed == null) return null;
      final plan = host.planEvidence;
      final account = _cachedAccountForCredential(host.identity);
      final weeklyAnchor = latestHistoryWindowReset(
        id,
        account: account,
        label: 'weekly',
      );
      return ProviderQuota(
        provider: id,
        displayName: name,
        account: account,
        plan: plan?.plan,
        planEvidenceSource: plan?.source,
        planEvidenceAsOf: plan?.asOf,
        source: claudeDesktopPlanUsageSource,
        sourceClass: ProviderSourceClass.thisMachineFallback,
        perMachine: true,
        asOf: parsed.observedAt,
        windows: [
          for (final window in parsed.windows)
            window.label == 'weekly' && window.resetsAt == null
                ? QuotaWindow(
                    label: window.label,
                    usedPercent: window.usedPercent,
                    used: window.used,
                    limit: window.limit,
                    resetsAt: claudeProjectedWeeklyReset(
                      anchorResetsAt: weeklyAnchor,
                      observedAt: parsed.observedAt,
                    ),
                  )
                : window,
        ],
        modelQuotas: parsed.modelQuotas,
        details: parsed.details,
      );
    } catch (_) {
      return null;
    }
  }

  _ReadOutcome _expiredHostOutcome(_HostCredential host, int asOf) {
    final cachedPool = _poolStore.lookup(host.identity)?.pool;
    final plan = host.planEvidence;
    final message = host.hasValidRefreshToken(asOf)
        ? 'token expired (open claude to refresh, or run: quotabot login claude)'
        : 'token expired (re-run claude, or quotabot login claude)';
    return _ReadOutcome.unauthorized(
      ProviderQuota.error(
        id,
        name,
        message,
        asOf,
        account: cachedPool ?? host.identity,
        plan: plan?.plan,
        planEvidenceSource: plan?.source,
        planEvidenceAsOf: plan?.asOf,
      ),
    );
  }

  bool _isDisconnected() =>
      (_disconnectReader ?? () => ProviderDisconnectStore.isDisconnected(id))();

  ProviderQuota _disconnected(int asOf) => ProviderQuota.error(
        id,
        name,
        providerDisconnectedMessage(id),
        asOf,
      );

  /// Keeps independently proven provider accounts separate while preventing
  /// two credential generations for one subscription from becoming two
  /// routable quota pools. If profile identity is unavailable for any of
  /// several successful reads, only one remains routable until the provider's
  /// profile metadata recovers. This deliberately favors under-routing over
  /// spending the same subscription twice through parallel leases.
  List<ProviderQuota> _safeAccountRows(
    List<_ReadOutcome> outcomes,
    int asOf,
  ) {
    final successes =
        outcomes.where((outcome) => outcome.quota != null).toList();
    if (outcomes.isEmpty) return <ProviderQuota>[];
    if (successes.isEmpty) {
      // Host and grant can fail together for the same Max account (a leftover
      // usage shape, an expired token). Two untitled Claude cards is worse than
      // one honest error. Prefer the host row: that is the CLI the user is in.
      return [outcomes.first.error!];
    }

    if (successes.length == 1) {
      final success = successes.single;
      return [
        success.quota!,
        for (final outcome in outcomes)
          if (outcome.quota == null &&
              outcome.poolIdentity != null &&
              outcome.poolIdentity != success.poolIdentity)
            outcome.error!,
      ];
    }

    final allIdentified =
        successes.every((outcome) => outcome.poolIdentity != null);
    if (allIdentified) {
      final seenPools = <String>{};
      return [
        for (final outcome in outcomes)
          if (outcome.quota == null)
            outcome.error!
          else if (seenPools.add(outcome.poolIdentity!))
            outcome.quota!,
      ];
    }

    final primary = successes.firstWhere(
      (outcome) => outcome.poolIdentity != null,
      orElse: () => successes.first,
    );
    // A second success without a pool identity is fail-closed for routing, but
    // it is not a second Claude the user should see. Keep the one proven row.
    return [primary.quota!];
  }

  Future<ClaudeCredential?> _resolveGrantCredential() async {
    try {
      final candidate = await _grantCredential();
      if (candidate != null &&
          candidate.accessToken.isNotEmpty &&
          isOpaqueCredentialIdentity(candidate.identity)) {
        return candidate;
      }
    } catch (_) {
      // A corrupt or unavailable independent grant must not suppress the host
      // credential's live metadata read.
    }
    return null;
  }

  /// Reads usage with one bearer token. Returns a quota on success, an
  /// `unauthorized` marker on 401 (caller should try the next token), or a
  /// terminal error for any other non-200.
  Future<_ReadOutcome> _read(
    ClaudeCredential credential,
    _PlanEvidence? fallbackPlanEvidence,
    int asOf, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final knownAccount = _cachedAccountForCredential(credential.identity);
    // Profile metadata is a zero-cost provider read using the same credential.
    // Start it alongside usage so stable account-pool identity and current plan
    // proof add no serial network round trip. Await it on every path so a bad
    // usage body still keys last-known cache by the same pool as a live read.
    Future<_ProfileEvidence?>? profileFuture;
    Future<_ProfileEvidence?> profileRead() =>
        profileFuture ??= _readProfile(credential, asOf);
    final generation = DateTime.now().microsecondsSinceEpoch;

    return _readGate.run<_ReadOutcome>(
      provider: id,
      credentialIdentity: credential.identity,
      purpose: ProviderReadPurpose.usage,
      loadShared: (capture) {
        final account = _cachedAccountForCredential(credential.identity);
        final stored = loadAccountSnapshot(id, account);
        final cached =
            stored == null ? null : attachProviderDriftObservation(stored);
        final now = nowEpoch();
        if (cached == null ||
            cached.asOf != capture.asOf ||
            sha256
                    .convert(utf8.encode(jsonEncode(cached.toJson())))
                    .toString() !=
                capture.digest ||
            cached.sourceClass != ProviderSourceClass.authoritativeLive ||
            !isTrustedQuotaEvidenceAt(cached, now) ||
            cached.windows.any((window) =>
                window.resetsAt != null && window.resetsAt! <= now)) {
          return null;
        }
        return _ReadOutcome.ok(
          ProviderQuota.fromJson(
              {...cached.toJson(), 'shared_from_capture_at': capture.asOf}),
          poolIdentity: account == credential.identity ? null : account,
        );
      },
      saveShared: (outcome) {
        final quota = outcome.quota;
        if (quota == null ||
            outcome.poolIdentity == null ||
            !isTrustedQuotaEvidenceAt(quota, nowEpoch())) {
          return null;
        }
        final admitted = admitAndCacheQuotaEvidence(quota,
            observedAt: nowEpoch(), observedAtMicros: generation);
        final digest =
            sha256.convert(utf8.encode(jsonEncode(quota.toJson()))).toString();
        return isTrustedQuotaEvidenceAt(admitted, nowEpoch()) &&
                admitted.asOf == quota.asOf &&
                sha256
                        .convert(utf8.encode(jsonEncode(admitted.toJson())))
                        .toString() ==
                    digest
            ? SharedReadCapture(admitted.asOf, digest)
            : null;
      },
      attempt: (operation) => _readUsage(
        credential,
        fallbackPlanEvidence,
        asOf,
        profileRead(),
        operation,
        timeout: timeout,
      ),
      classify: (outcome) {
        if (outcome.quota != null || outcome.unauthorized) {
          return const ProviderReadDisposition.completed();
        }
        final error = outcome.error!;
        final status = error.httpStatus;
        if (status != null) {
          return ProviderReadDisposition.httpFailure(
            status,
            retryAfterSeconds: error.retryAfterSeconds,
          );
        }
        return ProviderReadDisposition.failed(
          error.pipeHealth == providerPipeHealthThrottled
              ? ProviderReadFailure.timedOut
              : ProviderReadFailure.unavailable,
        );
      },
      deferred: (deferral) => _finishReadError(
        profileFuture ?? Future.value(null),
        credential: credential,
        knownAccount: knownAccount,
        fallbackPlanEvidence: fallbackPlanEvidence,
        asOf: asOf,
        message: switch (deferral.reason) {
          ProviderReadDeferralReason.cooldown => 'Claude usage read deferred',
          ProviderReadDeferralReason.busy =>
            'Claude usage read already in progress',
          ProviderReadDeferralReason.storageUnavailable =>
            'Claude usage read coordination unavailable',
          ProviderReadDeferralReason.failed => 'unable to read Claude usage',
        },
        httpStatus: deferral.httpStatus,
        retryAfterSeconds: deferral.retryAfterSeconds,
        pipeHealth: switch (deferral.failure) {
          ProviderReadFailure.rateLimited ||
          ProviderReadFailure.timedOut =>
            providerPipeHealthThrottled,
          ProviderReadFailure.serviceUnavailable => providerPipeHealthDegraded,
          _ => null,
        },
      ),
    );
  }

  static Map<String, String> _metadataHeaders(ClaudeCredential credential) => {
        'Authorization': 'Bearer ${credential.accessToken}',
        'anthropic-beta': 'oauth-2025-04-20',
        'anthropic-version': '2023-06-01',
        'User-Agent': metadataUserAgent,
      };

  Future<_ReadOutcome> _readUsage(
    ClaudeCredential credential,
    _PlanEvidence? fallbackPlanEvidence,
    int asOf,
    Future<_ProfileEvidence?> profileFuture,
    ProviderReadOperation operation, {
    required Duration timeout,
  }) async {
    final knownAccount = _cachedAccountForCredential(credential.identity);

    Future<http.Response> getUsage() {
      return operation.get(
        _http ?? sharedHttpClient,
        Uri.parse(_endpoint),
        headers: _metadataHeaders(credential),
        timeout: timeout,
      );
    }

    Future<_ReadOutcome> fail({
      required String message,
      bool unauthorized = false,
      String? pipeHealth,
      int? httpStatus,
      int? retryAfter,
    }) {
      return _finishReadError(
        profileFuture,
        credential: credential,
        knownAccount: knownAccount,
        fallbackPlanEvidence: fallbackPlanEvidence,
        asOf: asOf,
        message: message,
        unauthorized: unauthorized,
        pipeHealth: pipeHealth,
        httpStatus: httpStatus,
        retryAfterSeconds: retryAfter,
      );
    }

    Map<String, dynamic>? decoded;
    ClaudeLiveUsage? usage;
    // Only an unusable successful body earns one parse retry. Classify both
    // attempts identically so the second response retains its auth, throttle,
    // service or timeout evidence instead of becoming a parsing failure.
    for (var attempt = 0; attempt < 2; attempt++) {
      http.Response resp;
      try {
        resp = await getUsage();
      } catch (e) {
        final health = providerPipeHealthForReadError(e);
        return fail(
          message: health == providerPipeHealthThrottled
              ? 'Claude usage read timed out'
              : 'unable to read Claude usage',
          pipeHealth: health,
        );
      }

      if (resp.statusCode == 401) {
        return fail(
          message: 'token expired (re-run claude, or quotabot login claude)',
          unauthorized: true,
          httpStatus: resp.statusCode,
        );
      }
      if (resp.statusCode != 200) {
        final retryAfter =
            retryAfterSeconds(resp.headers['retry-after'], now: asOf);
        return fail(
          message: 'HTTP ${resp.statusCode}',
          pipeHealth: providerPipeHealthForHttpStatus(resp.statusCode),
          httpStatus: resp.statusCode,
          retryAfter: retryAfter,
        );
      }

      decoded = _decodeClaudeUsageMap(resp.body);
      usage =
          decoded == null ? null : claudeLiveUsage(decoded, observedAt: asOf);
      if (usage != null) break;
    }
    if (decoded == null || usage == null) {
      return fail(message: 'invalid Claude usage response');
    }

    final profile = await profileFuture;
    // Only this read's profile proves a live pool. A stored association can
    // recover stale cache after failure, never identify an unproved success.
    final poolIdentity = profile?.poolIdentity;
    final account = poolIdentity ?? credential.identity;
    final planEvidence = decoded.containsKey('subscription_type')
        ? _providerPlanEvidence(decoded, asOf)
        : profile?.planEvidence ?? fallbackPlanEvidence;
    return _ReadOutcome.ok(
      ProviderQuota(
        provider: id,
        displayName: name,
        account: account,
        plan: planEvidence?.plan,
        planEvidenceSource: planEvidence?.source,
        planEvidenceAsOf: planEvidence?.asOf,
        asOf: asOf,
        windows: usage.windows,
        modelQuotas: usage.modelQuotas,
        details: claudeUsageDetails(decoded),
      ),
      poolIdentity: poolIdentity,
    );
  }

  Future<_ReadOutcome> _finishReadError(
    Future<_ProfileEvidence?> profileFuture, {
    required ClaudeCredential credential,
    required String knownAccount,
    required _PlanEvidence? fallbackPlanEvidence,
    required int asOf,
    required String message,
    bool unauthorized = false,
    String? pipeHealth,
    int? httpStatus,
    int? retryAfterSeconds,
  }) async {
    final profile = await profileFuture;
    final poolIdentity = profile?.poolIdentity;
    final cachedPool = _poolStore.lookup(credential.identity)?.pool;
    final plan = profile?.planEvidence ?? fallbackPlanEvidence;
    final error = ProviderQuota.error(
      id,
      name,
      message,
      asOf,
      account: poolIdentity ?? cachedPool ?? knownAccount,
      plan: plan?.plan,
      planEvidenceSource: plan?.source,
      planEvidenceAsOf: plan?.asOf,
      pipeHealth: pipeHealth,
      httpStatus: httpStatus,
      retryAfterSeconds: retryAfterSeconds,
    );
    return unauthorized
        ? _ReadOutcome.unauthorized(error, poolIdentity: poolIdentity)
        : _ReadOutcome.error(error, poolIdentity: poolIdentity);
  }

  Future<_ProfileEvidence?> _readProfile(
    ClaudeCredential credential,
    int asOf,
  ) async {
    final result = await _readGate.run<_ProfileReadOutcome>(
      provider: id,
      credentialIdentity: credential.identity,
      purpose: ProviderReadPurpose.profile,
      attempt: (operation) async {
        final requestStartedAtMicros = DateTime.now().microsecondsSinceEpoch;
        try {
          final response = await operation.get(
            _http ?? sharedHttpClient,
            Uri.parse(_profileEndpoint),
            headers: {
              ..._metadataHeaders(credential),
              'Content-Type': 'application/json',
            },
            timeout: _profileDeadline,
          );
          if (response.statusCode != 200) {
            return _ProfileReadOutcome(
              null,
              // A fresh access token for the same authorized credential can
              // recover a 401. A 429 or 403 never earns that immediate retry.
              response.statusCode == 401
                  ? const ProviderReadDisposition.completed()
                  : ProviderReadDisposition.httpFailure(
                      response.statusCode,
                      retryAfterSeconds: retryAfterSeconds(
                        response.headers['retry-after'],
                        now: asOf,
                      ),
                    ),
            );
          }
          if (response.bodyBytes.length > _maxProfileBodyBytes) {
            return const _ProfileReadOutcome.unavailable();
          }
          final decoded = jsonDecode(
            utf8.decode(response.bodyBytes, allowMalformed: false),
          );
          if (decoded is! Map<String, dynamic>) {
            return const _ProfileReadOutcome.unavailable();
          }
          final evidence = _profileEvidence(decoded, asOf);
          return evidence == null
              ? const _ProfileReadOutcome.unavailable()
              : _ProfileReadOutcome(
                  evidence,
                  const ProviderReadDisposition.completed(),
                  observedAtMicros: requestStartedAtMicros,
                );
        } catch (error) {
          return _ProfileReadOutcome(
            null,
            ProviderReadDisposition.failed(
              error is TimeoutException
                  ? ProviderReadFailure.timedOut
                  : ProviderReadFailure.unavailable,
            ),
          );
        }
      },
      classify: (result) => result.disposition,
      deferred: (_) => const _ProfileReadOutcome.unavailable(),
    );
    final evidence = result.evidence;
    if (evidence != null) {
      _poolStore.remember(
        credential.identity,
        evidence.poolIdentity,
        observedAtMicros: result.observedAtMicros!,
      );
    }
    return evidence;
  }

  /// Reads the host access token and its freshness from the Claude Code
  /// credentials file. `expiresAt` there is epoch milliseconds; treat the token
  /// as fresh only with a 60s safety margin so a token about to expire is
  /// demoted below the self-refreshing grant.
  _HostCredential? _readHostCredential() {
    final credFile =
        _credentialsFile ?? File('${home()}/.claude/.credentials.json');
    return _readHostCredentialFile(credFile);
  }

  /// Credential generations currently present on this machine. The usage
  /// endpoint alone has no stable account id, so persisted cache admission uses
  /// these opaque identities even though a successful companion profile read
  /// can detect duplicate live subscription pools.
  static Set<String> get currentAccounts => currentCredentialIdentities();

  static Set<String> currentCredentialIdentities({File? credentialsFile}) =>
      currentCredentialGenerations(credentialsFile: credentialsFile)
          .map(_cachedAccountForCredential)
          .toSet();

  /// Exact credential generations currently configured, without pool aliases.
  /// Used only to prevent a fresh unproved read acquiring a duplicate stale row.
  static Set<String> currentCredentialGenerations({File? credentialsFile}) {
    if (ProviderDisconnectStore.isDisconnected(id)) return const {};
    final found = <String>{};
    final host = _readHostCredentialFile(
      credentialsFile ?? File('${home()}/.claude/.credentials.json'),
    );
    if (host != null) {
      found.add(host.identity);
    }
    final grant = AnthropicAuth.currentCredentialIdentity();
    if (isOpaqueCredentialIdentity(grant)) {
      found.add(grant!);
    }
    return found;
  }

  /// This label is for failed-read cache lookup and current-account discovery.
  /// Successful reads require their own profile evidence to claim a pool.
  static String _cachedAccountForCredential(String identity) =>
      _poolStore.lookup(identity)?.pool ?? identity;

  static _HostCredential? _readHostCredentialFile(File credFile) {
    final raw = readBoundedLocalFile(credFile);
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final oauth = decoded['claudeAiOauth'];
      if (oauth is! Map) return null;
      final token = oauth['accessToken'];
      if (token is! String || token.isEmpty) return null;
      final refreshToken = oauth['refreshToken'];
      final identityMaterial = refreshToken is String && refreshToken.isNotEmpty
          ? refreshToken
          : token;
      final plan = _boundedPlanLabel(oauth['subscriptionType']);
      int? planEvidenceAsOf;
      if (plan != null) {
        final modified =
            credFile.lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
        if (modified > 0 && modified <= nowEpoch() + 300) {
          planEvidenceAsOf = modified;
        }
      }
      final expiresAtMs = oauth['expiresAt'];
      final expiresAt = expiresAtMs is int ? expiresAtMs ~/ 1000 : null;
      final organizationId = _boundedProfileId(oauth['organizationUuid']);
      final refreshExpiresAtMs = oauth['refreshTokenExpiresAt'];
      final refreshTokenExpiresAt =
          refreshExpiresAtMs is int ? refreshExpiresAtMs ~/ 1000 : null;
      final now = nowEpoch();
      final fresh = expiresAt != null && expiresAt > now + 60;
      return _HostCredential(
        credential: ClaudeCredential(
          accessToken: token,
          identity: opaqueCredentialIdentity(id, identityMaterial),
        ),
        planEvidence: plan == null || planEvidenceAsOf == null
            ? null
            : _PlanEvidence(
                plan: plan,
                source: ProviderPlanEvidenceSource.hostCredential,
                asOf: planEvidenceAsOf,
              ),
        fresh: fresh,
        expiresAt: expiresAt,
        refreshTokenExpiresAt: refreshTokenExpiresAt,
        organizationId: organizationId,
      );
    } catch (_) {
      // A partially-written or corrupt host credential must not mask
      // quotabot's independent refreshable grant.
      return null;
    }
  }
}

class _HostCredential {
  final ClaudeCredential credential;
  final _PlanEvidence? planEvidence;
  final bool fresh;
  final int? expiresAt;
  final int? refreshTokenExpiresAt;
  final String? organizationId;
  _HostCredential({
    required this.credential,
    this.planEvidence,
    required this.fresh,
    this.expiresAt,
    this.refreshTokenExpiresAt,
    this.organizationId,
  });

  String get identity => credential.identity;

  bool isDefinitivelyExpired(int now) =>
      expiresAt != null &&
      expiresAt! < now - ClaudeAdapter.hostTokenExpiredSkipGraceSeconds;

  bool hasValidRefreshToken(int now) =>
      refreshTokenExpiresAt != null && refreshTokenExpiresAt! > now;
}

class _PlanEvidence {
  final String plan;
  final ProviderPlanEvidenceSource source;
  final int asOf;

  const _PlanEvidence({
    required this.plan,
    required this.source,
    required this.asOf,
  });
}

class _ProfileEvidence {
  final String poolIdentity;
  final _PlanEvidence? planEvidence;

  const _ProfileEvidence({
    required this.poolIdentity,
    required this.planEvidence,
  });
}

Map<String, dynamic>? _decodeClaudeUsageMap(String body) {
  try {
    final decoded = jsonDecode(body);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

_ProfileEvidence? _profileEvidence(
  Map<String, dynamic> profile,
  int asOf,
) {
  final account = profile['account'];
  if (account is! Map) return null;
  final accountId = _boundedProfileId(account['uuid']);
  if (accountId == null) return null;

  String? organizationId;
  String? organizationType;
  String? rateLimitTier;
  final organization = profile['organization'];
  if (organization != null) {
    if (organization is! Map) return null;
    organizationId = _boundedProfileId(organization['uuid']);
    if (organizationId == null) return null;
    organizationType = _boundedProfileLabel(organization['organization_type']);
    rateLimitTier = _boundedProfileLabel(organization['rate_limit_tier']);
  }

  final hasMax = account['has_claude_max'];
  final hasPro = account['has_claude_pro'];
  String? plan;
  if (hasMax is bool && hasPro is bool && hasMax != hasPro) {
    plan = hasMax ? 'max' : 'pro';
  } else if (hasMax == false &&
      hasPro == false &&
      organizationType?.toLowerCase() == 'claude_team') {
    plan = rateLimitTier?.toLowerCase().contains('claude_max') == true
        ? 'team_premium'
        : 'team_standard';
  }

  final poolMaterial = organizationId == null
      ? 'account-id:$accountId'
      : 'account-id:$accountId\u0000organization-id:$organizationId';
  return _ProfileEvidence(
    poolIdentity: opaqueCredentialIdentity(ClaudeAdapter.id, poolMaterial),
    planEvidence: plan == null
        ? null
        : _PlanEvidence(
            plan: plan,
            source: ProviderPlanEvidenceSource.providerMetadata,
            asOf: asOf,
          ),
  );
}

String? _boundedProfileId(Object? value) {
  if (value is! String) return null;
  final id = value.trim();
  if (id.isEmpty ||
      id.length > 128 ||
      stripTerminalControl(id) != id ||
      !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]*$').hasMatch(id)) {
    return null;
  }
  return id;
}

String? _boundedProfileLabel(Object? value) {
  if (value is! String) return null;
  final label = value.trim();
  if (label.isEmpty ||
      label.length > 128 ||
      stripTerminalControl(label) != label) {
    return null;
  }
  return label;
}

_PlanEvidence? _providerPlanEvidence(
  Map<String, dynamic> usage,
  int asOf,
) {
  final plan = _boundedPlanLabel(usage['subscription_type']);
  if (plan == null) return null;
  return _PlanEvidence(
    plan: plan,
    source: ProviderPlanEvidenceSource.providerMetadata,
    asOf: asOf,
  );
}

String? _boundedPlanLabel(Object? value) {
  if (value is! String) return null;
  final plan = value.trim();
  if (plan.isEmpty || plan.length > 64 || stripTerminalControl(plan) != plan) {
    return null;
  }
  return plan;
}

/// Claude desktop `plan-usage-history.json` for this user.
///
/// Package tests isolate this under the quotabot test root so they never read
/// the developer's Claude profile. Production reads the desktop app's user-data
/// file and does not write it.
File claudeDesktopPlanUsageHistoryFile() {
  if (quotabotTestRootIsOverridden()) {
    return File(
      '${quotabotDir('claude-desktop', create: false).path}'
      '${Platform.pathSeparator}plan-usage-history.json',
    );
  }
  return claudeDesktopPlanUsageHistoryFileAt(
    homePath: home(),
    appDataPath: Platform.environment['APPDATA'],
    xdgConfigPath: Platform.environment['XDG_CONFIG_HOME'],
    windows: Platform.isWindows,
    macOS: Platform.isMacOS,
  );
}

/// Resolves the desktop history path from explicit platform facts.
File claudeDesktopPlanUsageHistoryFileAt({
  required String homePath,
  required String? appDataPath,
  required String? xdgConfigPath,
  required bool windows,
  required bool macOS,
}) {
  const name = 'plan-usage-history.json';
  if (windows) {
    final appData = appDataPath ?? '$homePath/AppData/Roaming';
    return File('$appData${Platform.pathSeparator}Claude'
        '${Platform.pathSeparator}$name');
  }
  if (macOS) {
    return File(
      '$homePath${Platform.pathSeparator}Library'
      '${Platform.pathSeparator}Application Support'
      '${Platform.pathSeparator}Claude${Platform.pathSeparator}$name',
    );
  }
  final config = xdgConfigPath ?? '$homePath/.config';
  return File('$config${Platform.pathSeparator}Claude'
      '${Platform.pathSeparator}$name');
}

class _ProfileReadOutcome {
  final _ProfileEvidence? evidence;
  final ProviderReadDisposition disposition;
  final int? observedAtMicros;

  const _ProfileReadOutcome(this.evidence, this.disposition,
      {this.observedAtMicros});

  const _ProfileReadOutcome.unavailable()
      : evidence = null,
        observedAtMicros = null,
        disposition = const ProviderReadDisposition.failed(
          ProviderReadFailure.unavailable,
        );
}

class _ReadOutcome {
  final ProviderQuota? quota;
  final ProviderQuota? error;
  final bool unauthorized;
  final String? poolIdentity;
  _ReadOutcome._(
    this.quota,
    this.error,
    this.unauthorized,
    this.poolIdentity,
  );
  factory _ReadOutcome.ok(
    ProviderQuota q, {
    String? poolIdentity,
  }) =>
      _ReadOutcome._(q, null, false, poolIdentity);
  factory _ReadOutcome.error(ProviderQuota e, {String? poolIdentity}) =>
      _ReadOutcome._(null, e, false, poolIdentity);
  factory _ReadOutcome.unauthorized(ProviderQuota e, {String? poolIdentity}) =>
      _ReadOutcome._(null, e, true, poolIdentity);
}
