import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'file_guard.dart';
import 'leases.dart';
import 'models.dart';
import 'profiles.dart';
import 'provider_adapters.dart';
import 'provider_ids.dart';
import 'schema_contracts.dart';
import 'util.dart';

const litellmMetricsFileName = 'litellm-metrics.jsonl';
const routedRequestSummarySchema = 'quotabot.routed_requests.v1';
const harnessOutcomesFileName = 'harness-outcomes.jsonl';
const int harnessOutcomesMaxBytes = 1024 * 1024;
const int harnessOutcomesKeepTailLines = 2000;
const int _maxHarnessAccountBytes = 128;
const litellmSpendLocal = 'local';
const litellmSpendQuotaPlan = 'quota_plan';
const litellmSpendPaidApi = 'paid_api';
const litellmSpendUnknown = 'unknown';
const litellmEventSuccess = 'success';
const litellmEventFailure = 'failure';
const litellmPipeHealthNoData = providerPipeHealthNoData;
const litellmPipeHealthHealthy = providerPipeHealthHealthy;
const litellmPipeHealthThrottled = providerPipeHealthThrottled;
const litellmPipeHealthDegraded = providerPipeHealthDegraded;
const litellmRecentPipePenaltyMaxAgeSeconds = 15 * 60;
const litellmThrottlePenaltyPercent = providerPipeThrottlePenaltyPercent;
const litellmDegradedPenaltyPercent = providerPipeDegradedPenaltyPercent;

/// The default JSONL file written by the LiteLLM integration. The Python plugin
/// constrains metrics paths to `~/.quotabot`, so the reader uses the same root
/// rather than quotabot's platform-specific config directory.
File defaultLiteLlmMetricsFile() =>
    File('${home()}/.quotabot/$litellmMetricsFileName');

/// Canonical storage location for content-free harness outcome reports,
/// rooted inside [quotabotDir] so tests isolate cleanly via
/// [setQuotabotDirOverrideForTesting].
File defaultHarnessOutcomesFile() =>
    File('${quotabotDir('').path}/$harnessOutcomesFileName');

/// Closed outcome enum accepted from external agent harness hooks. Free text
/// and message payloads are rejected at every boundary.
enum HarnessOutcomeKind {
  rateLimit('rate_limit'),
  serverError('server_error'),
  billingError('billing_error'),
  accountOnHold('account_on_hold'),
  authenticationFailed('authentication_failed'),
  failed('failed'),
  error('error'),
  completed('completed'),
  cancelled('cancelled');

  final String wireName;

  const HarnessOutcomeKind(this.wireName);

  static HarnessOutcomeKind? fromWire(Object? value) {
    if (value is! String) return null;
    final normalized = value.trim().toLowerCase().replaceAll('-', '_');
    for (final kind in values) {
      if (kind.wireName == normalized) return kind;
    }
    return null;
  }

  bool get isFailure => this != completed && this != cancelled;

  bool get isThrottle => this == rateLimit;
}

/// Closed harness source identifier attached to an outcome report.
enum HarnessSourceKind {
  claudeCode('claude_code'),
  codex('codex'),
  opencode('opencode'),
  antigravity('antigravity'),
  other('other');

  final String wireName;

  const HarnessSourceKind(this.wireName);

  static HarnessSourceKind? fromWire(Object? value) {
    if (value is! String) return null;
    final normalized = value.trim().toLowerCase().replaceAll('-', '_');
    if (normalized == 'claude') return claudeCode;
    for (final kind in values) {
      if (kind.wireName == normalized) return kind;
    }
    return null;
  }
}

/// Content-free outcome record appended to `harness-outcomes.jsonl`.
class HarnessOutcomeRecord {
  final int at;
  final String provider;
  final String? account;
  final HarnessOutcomeKind outcome;
  final HarnessSourceKind? harness;
  final int? httpStatus;
  final int? retryAfterSeconds;

  const HarnessOutcomeRecord({
    required this.at,
    required this.provider,
    this.account,
    required this.outcome,
    this.harness,
    this.httpStatus,
    this.retryAfterSeconds,
  });

  bool get failed => outcome.isFailure || httpStatus == 429;

  bool get throttled => outcome.isThrottle || httpStatus == 429;

  String get pipeHealth {
    if (throttled) return litellmPipeHealthThrottled;
    if (failed) return litellmPipeHealthDegraded;
    return litellmPipeHealthHealthy;
  }

  Map<String, dynamic> toJson() => {
        'schema': quotabotHarnessOutcomeV1SchemaId,
        'source': 'harness',
        'at': at,
        'provider': provider,
        if (account != null) 'account': account,
        'outcome': outcome.wireName,
        if (harness != null) 'harness': harness!.wireName,
        if (httpStatus != null) 'http_status': httpStatus,
        if (retryAfterSeconds != null) 'retry_after_seconds': retryAfterSeconds,
      };
}

/// Aggregate counters for `source: "harness"` in `quotabot.routed_requests.v1`.
class HarnessOutcomeSummary {
  final int total;
  final int completed;
  final int cancelled;
  final int throttled;
  final int degraded;
  final int? firstAt;
  final int? lastAt;

  const HarnessOutcomeSummary({
    required this.total,
    required this.completed,
    required this.cancelled,
    required this.throttled,
    required this.degraded,
    required this.firstAt,
    required this.lastAt,
  });

  Map<String, dynamic> toJson() => {
        'source': 'harness',
        'total': total,
        'completed': completed,
        'cancelled': cancelled,
        'throttled': throttled,
        'degraded': degraded,
        if (firstAt != null) 'first_at': firstAt,
        if (lastAt != null) 'last_at': lastAt,
      };
}

/// Bounded response envelope from [recordHarnessOutcome].
class HarnessOutcomeWriteResult {
  final bool recorded;
  final String? reason;
  final HarnessOutcomeRecord? record;
  final String pipeHealth;
  final double routingPenaltyPercent;
  final int asOf;

  const HarnessOutcomeWriteResult({
    required this.recorded,
    this.reason,
    this.record,
    required this.pipeHealth,
    required this.routingPenaltyPercent,
    required this.asOf,
  });

  Map<String, dynamic> toJson() => {
        'schema': quotabotHarnessOutcomeReportV1SchemaId,
        'as_of': asOf,
        'recorded': recorded,
        if (reason != null) 'reason': reason,
        if (record != null) 'provider': record!.provider,
        if (record?.account != null) 'account': record!.account,
        if (record != null) 'outcome': record!.outcome.wireName,
        if (record?.harness != null) 'harness': record!.harness!.wireName,
        if (record?.httpStatus != null) 'http_status': record!.httpStatus,
        if (record?.retryAfterSeconds != null)
          'retry_after_seconds': record!.retryAfterSeconds,
        'pipe_health': pipeHealth,
        'routing_penalty_percent':
            double.parse(routingPenaltyPercent.toStringAsFixed(1)),
      };
}

class LiteLlmRouteMetric {
  final int at;
  final String? provider;
  final String? account;
  final String? requestedModel;
  final String? servedModel;
  final int promptTokens;
  final int completionTokens;
  final double cost;
  final String spend;
  final String event;
  final int? httpStatus;
  final int? retryAfterSeconds;
  final int? latencyMs;
  final String? errorType;

  const LiteLlmRouteMetric({
    required this.at,
    this.provider,
    this.account,
    required this.requestedModel,
    required this.servedModel,
    required this.promptTokens,
    required this.completionTokens,
    required this.cost,
    this.spend = litellmSpendUnknown,
    this.event = litellmEventSuccess,
    this.httpStatus,
    this.retryAfterSeconds,
    this.latencyMs,
    this.errorType,
  });

  int get totalTokens => promptTokens + completionTokens;

  bool get wasRouted =>
      requestedModel != null &&
      servedModel != null &&
      requestedModel != servedModel;

  String get normalizedSpend => normalizeLiteLlmSpend(spend);
  String get normalizedEvent => normalizeLiteLlmEvent(event);
  bool get failed => normalizedEvent == litellmEventFailure;
  bool get throttled => failed && httpStatus == 429;

  Map<String, dynamic> toJson() => {
        'at': at,
        'event': normalizedEvent,
        if (provider != null) 'provider': provider,
        if (account != null) 'account': account,
        if (requestedModel != null) 'requested_model': requestedModel,
        if (servedModel != null) 'served_model': servedModel,
        'spend': normalizedSpend,
        'prompt_tokens': promptTokens,
        'completion_tokens': completionTokens,
        'total_tokens': totalTokens,
        'cost': cost,
        'routed': wasRouted,
        if (httpStatus != null) 'http_status': httpStatus,
        if (retryAfterSeconds != null) 'retry_after_seconds': retryAfterSeconds,
        if (latencyMs != null) 'latency_ms': latencyMs,
        if (errorType != null) 'error_type': errorType,
      };
}

class RoutedModelCount {
  final String model;
  final int count;

  const RoutedModelCount(this.model, this.count);

  Map<String, dynamic> toJson() => {
        'model': model,
        'count': count,
      };
}

class ProviderPipeHealth {
  final String provider;
  final String? account;
  final int totalRequests;
  final int failedRequests;
  final int throttledRequests;
  final int degradedRequests;
  final int? maxRetryAfterSeconds;
  final int? retryUntil;
  final int? lastProblemAt;
  final int? lastAt;
  final String? source;
  final double? flatPenaltyPercent;

  const ProviderPipeHealth({
    required this.provider,
    this.account,
    required this.totalRequests,
    required this.failedRequests,
    required this.throttledRequests,
    required this.degradedRequests,
    required this.maxRetryAfterSeconds,
    required this.retryUntil,
    required this.lastProblemAt,
    required this.lastAt,
    this.source,
    this.flatPenaltyPercent,
  });

  String get key => liteLlmProviderPipeKey(provider, account);

  String get pipeHealth {
    if (totalRequests <= 0) return litellmPipeHealthNoData;
    if (throttledRequests > 0) return litellmPipeHealthThrottled;
    if (degradedRequests > 0 || failedRequests > 0) {
      return litellmPipeHealthDegraded;
    }
    return litellmPipeHealthHealthy;
  }

  double get routingPenaltyPercent {
    var sharePenalty = 0.0;
    if (totalRequests > 0 && failedRequests > 0) {
      final throttleRate = throttledRequests / totalRequests;
      final degradedRate = degradedRequests / totalRequests;
      final floor = throttledRequests > 0
          ? 20.0
          : degradedRequests > 0 || failedRequests > 0
              ? 10.0
              : 0.0;
      final retryPenalty =
          providerPipeRetryAfterPenaltyPercent(maxRetryAfterSeconds);
      final ratePenalty = throttleRate * litellmThrottlePenaltyPercent +
          degradedRate * litellmDegradedPenaltyPercent;
      sharePenalty = math
          .max(floor, ratePenalty + retryPenalty)
          .clamp(0.0, providerPipeRoutingPenaltyMaxPercent)
          .toDouble();
    }
    final flat = flatPenaltyPercent ?? 0.0;
    return math.max(sharePenalty, flat);
  }

  Map<String, dynamic> toJson() => {
        'provider': provider,
        if (account != null) 'account': account,
        if (source != null) 'source': source,
        'total_requests': totalRequests,
        'failed_requests': failedRequests,
        'throttled_requests': throttledRequests,
        'degraded_requests': degradedRequests,
        'pipe_health': pipeHealth,
        'routing_penalty_percent':
            double.parse(routingPenaltyPercent.toStringAsFixed(1)),
        if (maxRetryAfterSeconds != null)
          'max_retry_after_seconds': maxRetryAfterSeconds,
        if (lastProblemAt != null) 'last_problem_at': lastProblemAt,
        if (lastAt != null) 'last_at': lastAt,
      };
}

class RoutedRequestSummary {
  final int totalRequests;
  final int routedRequests;
  final int successfulRequests;
  final int failedRequests;
  final int throttledRequests;
  final int degradedRequests;
  final int promptTokens;
  final int completionTokens;
  final double cost;
  final int localRequests;
  final int quotaPlanRequests;
  final int paidApiRequests;
  final int unknownSpendRequests;
  final double paidApiCost;
  final int? averageLatencyMs;
  final int? maxRetryAfterSeconds;
  final int? firstAt;
  final int? lastAt;
  final List<RoutedModelCount> topServedModels;
  final List<ProviderPipeHealth> providerPipeHealth;
  final HarnessOutcomeSummary? harnessOutcomes;

  const RoutedRequestSummary({
    required this.totalRequests,
    required this.routedRequests,
    required this.successfulRequests,
    required this.failedRequests,
    required this.throttledRequests,
    required this.degradedRequests,
    required this.promptTokens,
    required this.completionTokens,
    required this.cost,
    this.localRequests = 0,
    this.quotaPlanRequests = 0,
    this.paidApiRequests = 0,
    this.unknownSpendRequests = 0,
    this.paidApiCost = 0,
    this.averageLatencyMs,
    this.maxRetryAfterSeconds,
    required this.firstAt,
    required this.lastAt,
    required this.topServedModels,
    this.providerPipeHealth = const [],
    this.harnessOutcomes,
  });

  int get totalTokens => promptTokens + completionTokens;

  bool get hasData => totalRequests > 0;

  String get pipeHealth {
    if (!hasData) return litellmPipeHealthNoData;
    if (throttledRequests > 0) return litellmPipeHealthThrottled;
    if (degradedRequests > 0 || failedRequests > 0) {
      return litellmPipeHealthDegraded;
    }
    return litellmPipeHealthHealthy;
  }

  Map<String, dynamic> toJson() => {
        'schema': routedRequestSummarySchema,
        'total_requests': totalRequests,
        'routed_requests': routedRequests,
        'successful_requests': successfulRequests,
        'failed_requests': failedRequests,
        'throttled_requests': throttledRequests,
        'degraded_requests': degradedRequests,
        'pipe_health': pipeHealth,
        'prompt_tokens': promptTokens,
        'completion_tokens': completionTokens,
        'total_tokens': totalTokens,
        'cost': double.parse(cost.toStringAsFixed(6)),
        'local_requests': localRequests,
        'quota_plan_requests': quotaPlanRequests,
        'paid_api_requests': paidApiRequests,
        'unknown_spend_requests': unknownSpendRequests,
        'paid_api_cost': double.parse(paidApiCost.toStringAsFixed(6)),
        if (averageLatencyMs != null) 'average_latency_ms': averageLatencyMs,
        if (maxRetryAfterSeconds != null)
          'max_retry_after_seconds': maxRetryAfterSeconds,
        if (firstAt != null) 'first_at': firstAt,
        if (lastAt != null) 'last_at': lastAt,
        'top_served_models':
            topServedModels.map((entry) => entry.toJson()).toList(),
        'provider_pipe_health':
            providerPipeHealth.map((entry) => entry.toJson()).toList(),
        if (harnessOutcomes != null)
          'harness_outcomes': harnessOutcomes!.toJson(),
      };

  Map<String, double> pipePenaltyByProvider({
    required int now,
    int maxAgeSeconds = litellmRecentPipePenaltyMaxAgeSeconds,
  }) {
    final out = <String, double>{};
    for (final health in providerPipeHealth) {
      final penalty = health.routingPenaltyPercent;
      if (penalty <= 0) continue;
      final last = health.lastProblemAt;
      if (last == null) continue;
      final activeRetry = health.retryUntil != null && health.retryUntil! > now;
      final age = math.max(0, now - last);
      if (!activeRetry && age > maxAgeSeconds) continue;
      if (health.account == null || health.account!.trim().isEmpty) {
        _putMax(out, health.provider, penalty);
      } else {
        _putMax(out, health.key, penalty);
      }
    }
    return out;
  }
}

const emptyRoutedRequestSummary = RoutedRequestSummary(
  totalRequests: 0,
  routedRequests: 0,
  successfulRequests: 0,
  failedRequests: 0,
  throttledRequests: 0,
  degradedRequests: 0,
  promptTokens: 0,
  completionTokens: 0,
  cost: 0,
  firstAt: null,
  lastAt: null,
  topServedModels: [],
  providerPipeHealth: [],
);

/// Reads the local LiteLLM routed-request JSONL file and summarizes recent
/// records. The read is bounded to the tail of the file so a long-running proxy
/// cannot make the desktop widget scan an unbounded metrics log on refresh.
RoutedRequestSummary loadRoutedRequestSummary({
  File? file,
  File? harnessOutcomesFile,
  int maxRecords = 5000,
  int maxBytes = 1024 * 1024,
}) {
  try {
    final metrics = loadLiteLlmRouteMetrics(
      file: file,
      maxRecords: maxRecords,
      maxBytes: maxBytes,
    );
    final outcomesSource = harnessOutcomesFile ??
        (file == null ? defaultHarnessOutcomesFile() : null);
    final outcomes = outcomesSource == null
        ? const <HarnessOutcomeRecord>[]
        : loadHarnessOutcomeRecords(
            file: outcomesSource,
            maxRecords: maxRecords,
            maxBytes: maxBytes,
          );
    return summarizeRoutedRequests(metrics, harnessOutcomes: outcomes);
  } on FileSystemException {
    return emptyRoutedRequestSummary;
  }
}

List<LiteLlmRouteMetric> loadLiteLlmRouteMetrics({
  File? file,
  int maxRecords = 5000,
  int maxBytes = 1024 * 1024,
}) {
  final source = file ?? defaultLiteLlmMetricsFile();
  if (FileSystemEntity.typeSync(source.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return const [];
  }
  final text = _readTail(source, math.max(1, maxBytes));
  final out = <LiteLlmRouteMetric>[];
  for (final line in text.split(RegExp(r'\r?\n'))) {
    final metric = parseLiteLlmRouteMetric(line);
    if (metric == null) continue;
    out.add(metric);
    if (out.length > maxRecords) out.removeAt(0);
  }
  return out;
}

({String? value, String? error}) _validateHarnessAccount(Object? raw) {
  if (raw == null) return (value: null, error: null);
  if (raw is! String) return (value: null, error: 'account must be a string');
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      utf8.encode(trimmed).length > _maxHarnessAccountBytes ||
      stripTerminalControl(trimmed) != trimmed ||
      trimmed.contains('\u0000')) {
    return (value: null, error: 'account must be 1..128 safe characters');
  }
  return (value: trimmed, error: null);
}

/// Parses one content-free `quotabot.harness_outcome.v1` JSONL line. Rejects
/// invalid schemas, unknown outcomes, local runtimes, or malformed metadata.
HarnessOutcomeRecord? parseHarnessOutcomeRecord(String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(trimmed);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  if (decoded['schema'] != quotabotHarnessOutcomeV1SchemaId) return null;
  if (decoded['source'] != 'harness') return null;
  final at = _nonNegativeInt(decoded['at']);
  final rawProvider = _string(decoded['provider']);
  final provider = rawProvider == null
      ? null
      : normalizeProviderId(rawProvider) ?? rawProvider.toLowerCase();
  if (at == null ||
      at <= 0 ||
      provider == null ||
      !kCurrentProviderIds.contains(provider) ||
      providerAdapterById(provider)?.localRuntime == true) {
    return null;
  }
  final outcome = HarnessOutcomeKind.fromWire(decoded['outcome']);
  if (outcome == null) return null;
  final accountCheck = _validateHarnessAccount(decoded['account']);
  if (accountCheck.error != null) return null;
  HarnessSourceKind? harness;
  if (decoded['harness'] != null) {
    harness = HarnessSourceKind.fromWire(decoded['harness']);
    if (harness == null) return null;
  }
  int? statusCode;
  if (decoded['http_status'] != null) {
    statusCode = _statusCode(decoded['http_status']);
    if (statusCode == null) return null;
  }
  int? retryAfter;
  if (decoded['retry_after_seconds'] != null) {
    retryAfter = _nonNegativeInt(decoded['retry_after_seconds']);
    if (retryAfter == null || retryAfter > 86400) return null;
  }
  return HarnessOutcomeRecord(
    at: at,
    provider: provider,
    account: accountCheck.value,
    outcome: outcome,
    harness: harness,
    httpStatus: statusCode,
    retryAfterSeconds: retryAfter,
  );
}

List<HarnessOutcomeRecord> loadHarnessOutcomeRecords({
  File? file,
  int maxRecords = 5000,
  int maxBytes = harnessOutcomesMaxBytes,
}) {
  final source = file ?? defaultHarnessOutcomesFile();
  if (FileSystemEntity.typeSync(source.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return const [];
  }
  final text = _readTail(source, math.max(1, maxBytes));
  final out = <HarnessOutcomeRecord>[];
  for (final line in text.split(RegExp(r'\r?\n'))) {
    final record = parseHarnessOutcomeRecord(line);
    if (record == null) continue;
    out.add(record);
    if (out.length > maxRecords) out.removeAt(0);
  }
  return out;
}

/// Validates and appends one content-free harness outcome record to local
/// storage, enforcing owner-only file permissions and bounded log rotation.
HarnessOutcomeWriteResult recordHarnessOutcome({
  required Object? provider,
  required Object? outcome,
  Object? account,
  Object? leaseId,
  Object? httpStatus,
  Object? retryAfterSeconds,
  Object? harness,
  RouteLeaseStore leaseStore = const FileRouteLeaseStore(),
  File? file,
  int? now,
}) {
  final current = now ?? nowEpoch();
  HarnessOutcomeWriteResult invalid(String reason) => HarnessOutcomeWriteResult(
        recorded: false,
        reason: reason,
        pipeHealth: litellmPipeHealthNoData,
        routingPenaltyPercent: 0,
        asOf: current,
      );

  if (provider is! String || provider.trim().isEmpty) {
    return invalid('provider is required');
  }
  final normalizedProvider =
      normalizeProviderId(provider) ?? provider.trim().toLowerCase();
  if (!kCurrentProviderIds.contains(normalizedProvider)) {
    final cleanProvider = stripTerminalControl(provider.trim());
    final boundedProvider = cleanProvider.length <= 64
        ? cleanProvider
        : cleanProvider.substring(0, 64);
    return invalid('unknown provider: $boundedProvider');
  }
  if (providerAdapterById(normalizedProvider)?.localRuntime == true) {
    return invalid('local runtimes do not support outcome penalties');
  }

  final parsedOutcome = outcome is HarnessOutcomeKind
      ? outcome
      : HarnessOutcomeKind.fromWire(outcome);
  if (parsedOutcome == null) {
    return invalid('outcome must be a recognized content-free enum value');
  }

  HarnessSourceKind? parsedHarness;
  if (harness != null) {
    parsedHarness = harness is HarnessSourceKind
        ? harness
        : HarnessSourceKind.fromWire(harness);
    if (parsedHarness == null) {
      return invalid(
        'harness must be one of claude_code, codex, opencode, antigravity, or other',
      );
    }
  }

  final accountCheck = _validateHarnessAccount(account);
  if (accountCheck.error != null) return invalid(accountCheck.error!);
  var parsedAccount = accountCheck.value;

  if (leaseId != null) {
    final parsedLease = parseLeaseId(leaseId);
    if (parsedLease.error != null || parsedLease.value == null) {
      return invalid(parsedLease.error ?? 'lease_id is invalid');
    }
    final leaseState = leaseStore.activeState(current);
    if (!leaseState.available) {
      return invalid(leaseState.reason ?? 'lease store unavailable');
    }
    RouteLease? matchedLease;
    for (final candidate in leaseState.activeLeases) {
      if (candidate.id == parsedLease.value) {
        matchedLease = candidate;
        break;
      }
    }
    if (matchedLease == null) {
      return invalid('unknown or expired lease_id');
    }
    if (matchedLease.provider != normalizedProvider) {
      return invalid(
        'lease_id belongs to ${matchedLease.provider}, not $normalizedProvider',
      );
    }
    if (parsedAccount != null && matchedLease.account != parsedAccount) {
      return invalid('account does not match lease_id');
    }
    parsedAccount = matchedLease.account;
  }

  int? parsedStatus;
  if (httpStatus != null) {
    if (httpStatus is! int || httpStatus < 100 || httpStatus > 599) {
      return invalid('http_status must be an integer between 100 and 599');
    }
    parsedStatus = httpStatus;
  }

  int? parsedRetryAfter;
  if (retryAfterSeconds != null) {
    if (retryAfterSeconds is! int ||
        retryAfterSeconds < 0 ||
        retryAfterSeconds > 86400) {
      return invalid(
        'retry_after_seconds must be an integer between 0 and 86400',
      );
    }
    parsedRetryAfter = retryAfterSeconds;
  }

  final record = HarnessOutcomeRecord(
    at: current,
    provider: normalizedProvider,
    account: parsedAccount,
    outcome: parsedOutcome,
    harness: parsedHarness,
    httpStatus: parsedStatus,
    retryAfterSeconds: parsedRetryAfter,
  );

  final target = file ?? defaultHarnessOutcomesFile();
  try {
    final parent = target.parent;
    final parentType =
        FileSystemEntity.typeSync(parent.path, followLinks: false);
    if (parentType == FileSystemEntityType.notFound) {
      parent.createSync(recursive: true);
    }
    if (FileSystemEntity.typeSync(parent.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return invalid('invalid outcome storage directory');
    }
    enforceOwnerOnlyDirectory(parent);

    final lockFile = File('${target.path}.lock');
    final targetLockType =
        FileSystemEntity.typeSync(lockFile.path, followLinks: false);
    if (targetLockType != FileSystemEntityType.file &&
        targetLockType != FileSystemEntityType.notFound) {
      return invalid('invalid outcome lock file');
    }
    if (targetLockType == FileSystemEntityType.file) {
      enforceOwnerOnlyFile(lockFile);
    }
    final guard = acquireInterprocessFileGuardSync(
      lockFile,
      hardenClaim: enforceOwnerOnlyFile,
      acquisitionTimeout: const Duration(seconds: 5),
    );
    try {
      final existingType =
          FileSystemEntity.typeSync(target.path, followLinks: false);
      if (existingType == FileSystemEntityType.notFound) {
        target.createSync(exclusive: true);
      } else if (existingType != FileSystemEntityType.file) {
        return invalid('outcome storage path is not a regular file');
      }
      enforceOwnerOnlyFile(target);
      final sink = target.openSync(mode: FileMode.append);
      try {
        sink.writeStringSync('${jsonEncode(record.toJson())}\n');
        sink.flushSync();
      } finally {
        sink.closeSync();
      }
      if (target.lengthSync() > harnessOutcomesMaxBytes) {
        _trimHarnessOutcomesUnlocked(target);
      }
    } finally {
      guard.release();
    }

    final records = loadHarnessOutcomeRecords(file: target);
    final summary = summarizeRoutedRequests(const [], harnessOutcomes: records);
    final key = liteLlmProviderPipeKey(normalizedProvider, parsedAccount);
    ProviderPipeHealth? matchedHealth;
    for (final item in summary.providerPipeHealth) {
      if (item.key == key) {
        matchedHealth = item;
        break;
      }
    }
    return HarnessOutcomeWriteResult(
      recorded: true,
      record: record,
      pipeHealth: matchedHealth?.pipeHealth ?? record.pipeHealth,
      routingPenaltyPercent: matchedHealth?.routingPenaltyPercent ?? 0,
      asOf: current,
    );
  } catch (_) {
    return invalid('unable to persist harness outcome');
  }
}

void _trimHarnessOutcomesUnlocked(File target) {
  final lines = const LineSplitter()
      .convert(_readTail(target, harnessOutcomesMaxBytes))
      .where((line) => line.trim().isNotEmpty)
      .toList();
  final kept = lines.length <= harnessOutcomesKeepTailLines
      ? lines
      : lines.sublist(lines.length - harnessOutcomesKeepTailLines);
  writeAtomicOwnerOnlyString(
    target,
    kept.isEmpty ? '' : '${kept.join('\n')}\n',
    hardenFile: enforceOwnerOnlyFile,
    hardenDirectory: enforceOwnerOnlyDirectory,
  );
}

LiteLlmRouteMetric? parseLiteLlmRouteMetric(String line) {
  final trimmed = line.trim();
  if (trimmed.isEmpty) return null;
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is! Map<String, dynamic>) return null;
    final at = _positiveInt(decoded['at']);
    final served = _string(decoded['served_model']);
    final event = normalizeLiteLlmEvent(decoded['event']);
    if (at == null || (served == null && event == litellmEventSuccess)) {
      return null;
    }
    return LiteLlmRouteMetric(
      at: at,
      provider: _string(decoded['provider']),
      account: _string(decoded['account']),
      requestedModel: _string(decoded['requested_model']),
      servedModel: served,
      spend: normalizeLiteLlmSpend(decoded['spend']),
      event: event,
      promptTokens: _nonNegativeInt(decoded['prompt_tokens']) ?? 0,
      completionTokens: _nonNegativeInt(decoded['completion_tokens']) ?? 0,
      cost: _nonNegativeDouble(decoded['cost']) ?? 0,
      httpStatus: _statusCode(decoded['http_status']),
      retryAfterSeconds: _nonNegativeInt(decoded['retry_after_seconds']),
      latencyMs: _nonNegativeInt(decoded['latency_ms']),
      errorType: _string(decoded['error_type']),
    );
  } catch (_) {
    return null;
  }
}

RoutedRequestSummary summarizeRoutedRequests(
  Iterable<LiteLlmRouteMetric> metrics, {
  Iterable<HarnessOutcomeRecord> harnessOutcomes = const [],
  int topModelLimit = 3,
}) {
  var total = 0;
  var routed = 0;
  var successful = 0;
  var failed = 0;
  var throttled = 0;
  var degraded = 0;
  var prompt = 0;
  var completion = 0;
  var cost = 0.0;
  var local = 0;
  var quotaPlan = 0;
  var paidApi = 0;
  var unknownSpend = 0;
  var paidApiCost = 0.0;
  var latencyTotal = 0;
  var latencySamples = 0;
  int? maxRetryAfter;
  int? first;
  int? last;
  final byModel = <String, int>{};
  final byProvider = <String, _ProviderPipeHealthAccumulator>{};
  var harnessTotal = 0;
  var harnessCompleted = 0;
  var harnessCancelled = 0;
  var harnessThrottled = 0;
  var harnessDegraded = 0;
  int? harnessFirst;
  int? harnessLast;
  for (final metric in metrics) {
    total++;
    if (metric.wasRouted) routed++;
    if (metric.failed) {
      failed++;
      if (metric.throttled) {
        throttled++;
      } else {
        degraded++;
      }
    } else {
      successful++;
    }
    prompt += metric.promptTokens;
    completion += metric.completionTokens;
    cost += metric.cost;
    switch (metric.normalizedSpend) {
      case litellmSpendLocal:
        local++;
        break;
      case litellmSpendQuotaPlan:
        quotaPlan++;
        break;
      case litellmSpendPaidApi:
        paidApi++;
        paidApiCost += metric.cost;
        break;
      default:
        unknownSpend++;
    }
    if (metric.latencyMs != null) {
      latencyTotal += metric.latencyMs!;
      latencySamples++;
    }
    if (metric.retryAfterSeconds != null) {
      final retryAfter = metric.retryAfterSeconds!;
      maxRetryAfter = maxRetryAfter == null
          ? retryAfter
          : math.max(maxRetryAfter, retryAfter).toInt();
    }
    first = first == null ? metric.at : math.min(first, metric.at);
    last = last == null ? metric.at : math.max(last, metric.at);
    final served = metric.servedModel;
    if (!metric.failed && served != null) {
      byModel[served] = (byModel[served] ?? 0) + 1;
    }
    final provider = metric.provider;
    if (provider != null) {
      final key = liteLlmProviderPipeKey(provider, metric.account);
      final acc = byProvider.putIfAbsent(
        key,
        () => _ProviderPipeHealthAccumulator(provider, metric.account),
      );
      acc.add(metric);
    }
  }
  for (final record in harnessOutcomes) {
    harnessTotal++;
    harnessFirst =
        harnessFirst == null ? record.at : math.min(harnessFirst, record.at);
    harnessLast =
        harnessLast == null ? record.at : math.max(harnessLast, record.at);
    first = first == null ? record.at : math.min(first, record.at);
    last = last == null ? record.at : math.max(last, record.at);
    if (record.outcome == HarnessOutcomeKind.cancelled) {
      harnessCancelled++;
      continue;
    }
    total++;
    if (record.failed) {
      failed++;
      if (record.throttled) {
        throttled++;
        harnessThrottled++;
      } else {
        degraded++;
        harnessDegraded++;
      }
    } else {
      successful++;
      harnessCompleted++;
    }
    if (record.retryAfterSeconds != null) {
      final retryAfter = record.retryAfterSeconds!;
      maxRetryAfter = maxRetryAfter == null
          ? retryAfter
          : math.max(maxRetryAfter, retryAfter).toInt();
    }
    final key = liteLlmProviderPipeKey(record.provider, record.account);
    final acc = byProvider.putIfAbsent(
      key,
      () => _ProviderPipeHealthAccumulator(record.provider, record.account),
    );
    acc.addHarness(record);
  }
  final top = byModel.entries.toList()
    ..sort((a, b) {
      final count = b.value.compareTo(a.value);
      return count == 0 ? a.key.compareTo(b.key) : count;
    });
  return RoutedRequestSummary(
    totalRequests: total,
    routedRequests: routed,
    successfulRequests: successful,
    failedRequests: failed,
    throttledRequests: throttled,
    degradedRequests: degraded,
    promptTokens: prompt,
    completionTokens: completion,
    cost: cost,
    localRequests: local,
    quotaPlanRequests: quotaPlan,
    paidApiRequests: paidApi,
    unknownSpendRequests: unknownSpend,
    paidApiCost: paidApiCost,
    averageLatencyMs:
        latencySamples == 0 ? null : (latencyTotal / latencySamples).round(),
    maxRetryAfterSeconds: maxRetryAfter,
    firstAt: first,
    lastAt: last,
    topServedModels: [
      for (final entry in top.take(topModelLimit))
        RoutedModelCount(entry.key, entry.value),
    ],
    providerPipeHealth: _providerPipeHealth(byProvider),
    harnessOutcomes: harnessTotal == 0
        ? null
        : HarnessOutcomeSummary(
            total: harnessTotal,
            completed: harnessCompleted,
            cancelled: harnessCancelled,
            throttled: harnessThrottled,
            degraded: harnessDegraded,
            firstAt: harnessFirst,
            lastAt: harnessLast,
          ),
  );
}

String liteLlmProviderPipeKey(String provider, String? account) {
  final normalizedProvider = provider.trim().toLowerCase();
  final normalizedAccount = account?.trim();
  if (normalizedAccount == null || normalizedAccount.isEmpty) {
    return normalizedProvider;
  }
  return '$normalizedProvider\u0000$normalizedAccount';
}

String normalizeLiteLlmSpend(Object? value) {
  if (value is! String) return litellmSpendUnknown;
  final normalized = value.trim().toLowerCase().replaceAll('-', '_');
  return switch (normalized) {
    'local' || 'free' => litellmSpendLocal,
    'quota' ||
    'quota_plan' ||
    'subscription' ||
    'subscription_quota' =>
      litellmSpendQuotaPlan,
    'paid_api' || 'paid' || 'api' => litellmSpendPaidApi,
    _ => litellmSpendUnknown,
  };
}

String normalizeLiteLlmEvent(Object? value) {
  if (value is! String) return litellmEventSuccess;
  final normalized = value.trim().toLowerCase().replaceAll('-', '_');
  return switch (normalized) {
    'failure' || 'failed' || 'error' => litellmEventFailure,
    _ => litellmEventSuccess,
  };
}

String _readTail(File file, int maxBytes) {
  final length = file.lengthSync();
  if (length <= 0) return '';
  final start = math.max(0, length - maxBytes);
  final raf = file.openSync();
  try {
    raf.setPositionSync(start);
    final bytes = raf.readSync(length - start);
    var text = utf8.decode(bytes, allowMalformed: true);
    if (start > 0) {
      final newline = text.indexOf('\n');
      text = newline < 0 ? '' : text.substring(newline + 1);
    }
    return text;
  } finally {
    raf.closeSync();
  }
}

String? _string(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

int? _positiveInt(Object? value) {
  final parsed = _nonNegativeInt(value);
  return parsed == null || parsed <= 0 ? null : parsed;
}

int? _nonNegativeInt(Object? value) {
  if (value is int && value >= 0) return value;
  if (value is double &&
      value.isFinite &&
      value >= 0 &&
      value == value.roundToDouble()) {
    return value.toInt();
  }
  return null;
}

void _putMax(Map<String, double> out, String key, double value) {
  final existing = out[key];
  if (existing == null || value > existing) out[key] = value;
}

List<ProviderPipeHealth> _providerPipeHealth(
  Map<String, _ProviderPipeHealthAccumulator> byProvider,
) {
  final out = byProvider.values.map((acc) => acc.toPipeHealth()).toList()
    ..sort((a, b) {
      final provider = a.provider.compareTo(b.provider);
      if (provider != 0) return provider;
      return (a.account ?? '').compareTo(b.account ?? '');
    });
  return out;
}

class _ProviderPipeHealthAccumulator {
  final String provider;
  final String? account;
  var totalRequests = 0;
  var failedRequests = 0;
  var throttledRequests = 0;
  var degradedRequests = 0;
  var liteLlmCount = 0;
  var harnessCount = 0;
  var harnessThrottled = 0;
  var harnessDegraded = 0;
  int? harnessMaxRetryAfter;
  int? maxRetryAfterSeconds;
  int? retryUntil;
  int? lastProblemAt;
  int? lastAt;

  _ProviderPipeHealthAccumulator(this.provider, this.account);

  void add(LiteLlmRouteMetric metric) {
    liteLlmCount++;
    totalRequests++;
    if (metric.failed) {
      failedRequests++;
      lastProblemAt = lastProblemAt == null
          ? metric.at
          : math.max(lastProblemAt!, metric.at);
      if (metric.throttled) {
        throttledRequests++;
      } else {
        degradedRequests++;
      }
    }
    if (metric.retryAfterSeconds != null) {
      final retry = metric.retryAfterSeconds!;
      maxRetryAfterSeconds = maxRetryAfterSeconds == null
          ? retry
          : math.max(maxRetryAfterSeconds!, retry).toInt();
      final until = metric.at + retry;
      retryUntil = retryUntil == null ? until : math.max(retryUntil!, until);
    }
    lastAt = lastAt == null ? metric.at : math.max(lastAt!, metric.at);
  }

  void addHarness(HarnessOutcomeRecord record) {
    harnessCount++;
    totalRequests++;
    if (record.failed) {
      failedRequests++;
      lastProblemAt = lastProblemAt == null
          ? record.at
          : math.max(lastProblemAt!, record.at);
      if (record.throttled) {
        throttledRequests++;
        harnessThrottled++;
      } else {
        degradedRequests++;
        harnessDegraded++;
      }
    }
    if (record.retryAfterSeconds != null) {
      final retry = record.retryAfterSeconds!;
      maxRetryAfterSeconds = maxRetryAfterSeconds == null
          ? retry
          : math.max(maxRetryAfterSeconds!, retry).toInt();
      harnessMaxRetryAfter = harnessMaxRetryAfter == null
          ? retry
          : math.max(harnessMaxRetryAfter!, retry).toInt();
      final until = record.at + retry;
      retryUntil = retryUntil == null ? until : math.max(retryUntil!, until);
    }
    lastAt = lastAt == null ? record.at : math.max(lastAt!, record.at);
  }

  ProviderPipeHealth toPipeHealth() {
    final source = liteLlmCount > 0 && harnessCount > 0
        ? 'mixed'
        : harnessCount > 0
            ? 'harness'
            : liteLlmCount > 0
                ? 'litellm'
                : null;
    double? flatPenalty;
    if (harnessThrottled > 0) {
      flatPenalty = providerPipeHealthRoutingPenaltyPercent(
        providerPipeHealthThrottled,
        retryAfterSeconds: harnessMaxRetryAfter,
      );
    } else if (harnessDegraded > 0) {
      flatPenalty = providerPipeHealthRoutingPenaltyPercent(
        providerPipeHealthDegraded,
        retryAfterSeconds: harnessMaxRetryAfter,
      );
    }
    return ProviderPipeHealth(
      provider: provider,
      account: account,
      totalRequests: totalRequests,
      failedRequests: failedRequests,
      throttledRequests: throttledRequests,
      degradedRequests: degradedRequests,
      maxRetryAfterSeconds: maxRetryAfterSeconds,
      retryUntil: retryUntil,
      lastProblemAt: lastProblemAt,
      lastAt: lastAt,
      source: source,
      flatPenaltyPercent: flatPenalty,
    );
  }
}

double? _nonNegativeDouble(Object? value) {
  if (value is num) {
    final parsed = value.toDouble();
    if (parsed.isFinite && parsed >= 0) return parsed;
  }
  return null;
}

int? _statusCode(Object? value) {
  final parsed = _nonNegativeInt(value);
  if (parsed == null || parsed < 100 || parsed > 599) return null;
  return parsed;
}
