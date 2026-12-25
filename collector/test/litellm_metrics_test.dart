import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/decision.dart';
import 'package:quotabot_collector/leases.dart';
import 'package:quotabot_collector/litellm_metrics.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/routing_context.dart';
import 'package:quotabot_collector/util.dart';
import 'package:test/test.dart';

void main() {
  test('parses a LiteLLM routed request metric', () {
    final metric = parseLiteLlmRouteMetric(jsonEncode({
      'at': 1782000000,
      'requested_model': 'frontier-coder',
      'served_model': 'codex-high',
      'spend': 'quota-plan',
      'prompt_tokens': 1200,
      'completion_tokens': 350,
      'cost': 0.0123,
    }));

    expect(metric, isNotNull);
    expect(metric!.wasRouted, isTrue);
    expect(metric.event, litellmEventSuccess);
    expect(metric.spend, litellmSpendQuotaPlan);
    expect(metric.totalTokens, 1550);
    expect(metric.toJson()['routed'], isTrue);
    expect(metric.toJson()['spend'], litellmSpendQuotaPlan);
    expect(metric.toJson()['event'], litellmEventSuccess);
  });

  test('parses LiteLLM failure pipe-health metadata', () {
    final metric = parseLiteLlmRouteMetric(jsonEncode({
      'at': 1782000000,
      'provider': 'claude',
      'account': 'work@example.com',
      'event': 'failure',
      'requested_model': 'frontier-coder',
      'served_model': 'claude-sonnet',
      'spend': 'quota_plan',
      'http_status': 429,
      'retry_after_seconds': 90,
      'latency_ms': 1234,
      'error_type': 'RateLimitError',
    }));

    expect(metric, isNotNull);
    expect(metric!.failed, isTrue);
    expect(metric.provider, 'claude');
    expect(metric.account, 'work@example.com');
    expect(metric.throttled, isTrue);
    expect(metric.httpStatus, 429);
    expect(metric.retryAfterSeconds, 90);
    expect(metric.latencyMs, 1234);
    expect(metric.errorType, 'RateLimitError');
    expect(metric.toJson()['event'], litellmEventFailure);
    expect(metric.toJson()['provider'], 'claude');
    expect(metric.toJson()['account'], 'work@example.com');
    expect(metric.toJson()['http_status'], 429);
  });

  test('keeps failure records even when served model is absent', () {
    final metric = parseLiteLlmRouteMetric(jsonEncode({
      'at': 1782000000,
      'event': 'failure',
      'http_status': 529,
    }));

    expect(metric, isNotNull);
    expect(metric!.failed, isTrue);
    expect(metric.servedModel, isNull);
  });

  test('normalizes absent or malformed LiteLLM spend labels to unknown', () {
    final metric = parseLiteLlmRouteMetric(jsonEncode({
      'at': 1782000000,
      'served_model': 'codex-high',
      'spend': 'not-a-spend-class',
    }));

    expect(metric, isNotNull);
    expect(metric!.spend, litellmSpendUnknown);
    expect(normalizeLiteLlmEvent('error'), litellmEventFailure);
    expect(normalizeLiteLlmEvent('anything-else'), litellmEventSuccess);
    expect(normalizeLiteLlmSpend('subscription'), litellmSpendQuotaPlan);
    expect(normalizeLiteLlmSpend('free'), litellmSpendLocal);
    expect(normalizeLiteLlmSpend('api'), litellmSpendPaidApi);
  });

  test('skips malformed or incomplete metric lines', () {
    expect(parseLiteLlmRouteMetric(''), isNull);
    expect(parseLiteLlmRouteMetric('{not json'), isNull);
    expect(parseLiteLlmRouteMetric('[]'), isNull);
    expect(parseLiteLlmRouteMetric('{"at": 1}'), isNull);
    expect(
        parseLiteLlmRouteMetric('{"at": -1,"served_model":"codex"}'), isNull);
  });

  test('HarnessSourceKind.fromWire maps claude alias to claudeCode', () {
    expect(HarnessSourceKind.fromWire('claude'), HarnessSourceKind.claudeCode);
    expect(HarnessSourceKind.fromWire('CLAUDE'), HarnessSourceKind.claudeCode);
    expect(
      HarnessSourceKind.fromWire('claude-code'),
      HarnessSourceKind.claudeCode,
    );
    expect(
      HarnessSourceKind.fromWire('claude_code'),
      HarnessSourceKind.claudeCode,
    );
  });

  test('summarizes routed request metrics', () {
    final summary = summarizeRoutedRequests([
      const LiteLlmRouteMetric(
        at: 10,
        provider: 'codex',
        account: 'work@example.com',
        requestedModel: 'frontier',
        servedModel: 'codex',
        spend: litellmSpendQuotaPlan,
        promptTokens: 100,
        completionTokens: 30,
        cost: 0.01,
        latencyMs: 100,
      ),
      const LiteLlmRouteMetric(
        at: 20,
        provider: 'codex',
        account: 'work@example.com',
        requestedModel: null,
        servedModel: 'codex',
        spend: litellmSpendPaidApi,
        promptTokens: 50,
        completionTokens: 25,
        cost: 0.02,
        latencyMs: 300,
      ),
      const LiteLlmRouteMetric(
        at: 15,
        provider: 'grok',
        requestedModel: 'bulk',
        servedModel: 'grok',
        spend: litellmSpendLocal,
        promptTokens: 10,
        completionTokens: 5,
        cost: 0,
        event: litellmEventFailure,
        httpStatus: 429,
        retryAfterSeconds: 120,
        latencyMs: 200,
      ),
    ]);

    expect(summary.totalRequests, 3);
    expect(summary.routedRequests, 2);
    expect(summary.successfulRequests, 2);
    expect(summary.failedRequests, 1);
    expect(summary.throttledRequests, 1);
    expect(summary.degradedRequests, 0);
    expect(summary.pipeHealth, litellmPipeHealthThrottled);
    expect(summary.totalTokens, 220);
    expect(summary.cost, closeTo(0.03, 0.000001));
    expect(summary.localRequests, 1);
    expect(summary.quotaPlanRequests, 1);
    expect(summary.paidApiRequests, 1);
    expect(summary.unknownSpendRequests, 0);
    expect(summary.paidApiCost, closeTo(0.02, 0.000001));
    expect(summary.firstAt, 10);
    expect(summary.lastAt, 20);
    expect(summary.averageLatencyMs, 200);
    expect(summary.maxRetryAfterSeconds, 120);
    expect(summary.topServedModels.first.model, 'codex');
    expect(summary.topServedModels.first.count, 2);
    expect(
      summary.topServedModels.any((entry) => entry.model == 'grok'),
      isFalse,
    );
    expect(summary.toJson()['schema'], routedRequestSummarySchema);
    expect(summary.toJson()['paid_api_requests'], 1);
    expect(summary.toJson()['paid_api_cost'], 0.02);
    expect(summary.toJson()['pipe_health'], litellmPipeHealthThrottled);
    expect(summary.toJson()['average_latency_ms'], 200);
    expect(summary.toJson()['max_retry_after_seconds'], 120);
    expect(summary.providerPipeHealth.length, 2);
    final codex = summary.providerPipeHealth
        .singleWhere((entry) => entry.provider == 'codex');
    expect(codex.account, 'work@example.com');
    expect(codex.pipeHealth, litellmPipeHealthHealthy);
    final grok = summary.providerPipeHealth
        .singleWhere((entry) => entry.provider == 'grok');
    expect(grok.pipeHealth, litellmPipeHealthThrottled);
    expect(grok.routingPenaltyPercent, greaterThanOrEqualTo(60));
    final penalties = summary.pipePenaltyByProvider(now: 16);
    expect(penalties['grok'], greaterThanOrEqualTo(60));
    expect(penalties['codex|work@example.com'], isNull);
  });

  test('account-scoped pipe penalties do not bleed provider-wide', () {
    final summary = summarizeRoutedRequests([
      const LiteLlmRouteMetric(
        at: 10,
        provider: 'claude',
        account: 'work@example.com',
        requestedModel: 'frontier',
        servedModel: 'claude',
        promptTokens: 0,
        completionTokens: 0,
        cost: 0,
        event: litellmEventFailure,
        httpStatus: 429,
      ),
      const LiteLlmRouteMetric(
        at: 12,
        provider: 'claude',
        account: 'home@example.com',
        requestedModel: 'frontier',
        servedModel: 'claude',
        promptTokens: 0,
        completionTokens: 0,
        cost: 0,
      ),
    ]);

    final penalties = summary.pipePenaltyByProvider(now: 20);
    expect(
      penalties[liteLlmProviderPipeKey('claude', 'work@example.com')],
      greaterThan(0),
    );
    expect(penalties, isNot(contains('claude')));
    expect(
      penalties,
      isNot(contains(liteLlmProviderPipeKey('claude', 'home@example.com'))),
    );
  });

  test('classifies non-throttle failures as degraded pipe health', () {
    final summary = summarizeRoutedRequests([
      const LiteLlmRouteMetric(
        at: 10,
        requestedModel: 'frontier',
        servedModel: 'claude',
        promptTokens: 0,
        completionTokens: 0,
        cost: 0,
        event: litellmEventFailure,
        httpStatus: 529,
      ),
    ]);

    expect(summary.pipeHealth, litellmPipeHealthDegraded);
    expect(summary.failedRequests, 1);
    expect(summary.degradedRequests, 1);
    expect(summary.throttledRequests, 0);
  });

  test('expires provider pipe penalties after the recent window', () {
    final summary = summarizeRoutedRequests([
      const LiteLlmRouteMetric(
        at: 10,
        provider: 'claude',
        requestedModel: 'frontier',
        servedModel: 'claude',
        promptTokens: 0,
        completionTokens: 0,
        cost: 0,
        event: litellmEventFailure,
        httpStatus: 529,
      ),
    ]);

    expect(summary.pipePenaltyByProvider(now: 20), contains('claude'));
    expect(
      summary.pipePenaltyByProvider(
        now: 2000,
        maxAgeSeconds: 60,
      ),
      isNot(contains('claude')),
    );
  });

  test('successful requests do not refresh an old pipe penalty', () {
    final summary = summarizeRoutedRequests([
      const LiteLlmRouteMetric(
        at: 10,
        provider: 'claude',
        requestedModel: 'frontier',
        servedModel: 'claude',
        promptTokens: 0,
        completionTokens: 0,
        cost: 0,
        event: litellmEventFailure,
        httpStatus: 529,
      ),
      const LiteLlmRouteMetric(
        at: 1000,
        provider: 'claude',
        requestedModel: 'frontier',
        servedModel: 'claude',
        promptTokens: 0,
        completionTokens: 0,
        cost: 0,
      ),
    ]);

    expect(summary.providerPipeHealth.single.lastAt, 1000);
    expect(summary.providerPipeHealth.single.lastProblemAt, 10);
    expect(
      summary.pipePenaltyByProvider(now: 1000, maxAgeSeconds: 60),
      isNot(contains('claude')),
    );
  });

  test('loads only the bounded tail of the metrics file', () {
    final temp =
        Directory.systemTemp.createTempSync('quotabot_litellm_metrics_');
    addTearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    final file = File('${temp.path}${Platform.pathSeparator}metrics.jsonl');
    file.writeAsStringSync([
      jsonEncode({
        'at': 1,
        'served_model': 'old',
        'prompt_tokens': 1,
        'padding': 'x'.padRight(400, 'x'),
      }),
      jsonEncode({
        'at': 2,
        'requested_model': 'logical',
        'served_model': 'new',
        'prompt_tokens': 3,
        'completion_tokens': 4,
      }),
    ].join('\n'));

    final all = loadLiteLlmRouteMetrics(file: file, maxBytes: 4096);
    expect(all.map((metric) => metric.servedModel), ['old', 'new']);

    final tail = loadLiteLlmRouteMetrics(file: file, maxBytes: 160);
    expect(tail.map((metric) => metric.servedModel), ['new']);
  });

  test('missing metrics file yields an empty summary', () {
    final summary = loadRoutedRequestSummary(
      file: File('definitely-not-present.jsonl'),
    );

    expect(summary.hasData, isFalse);
    expect(summary.totalRequests, 0);
    expect(summary.pipeHealth, litellmPipeHealthNoData);
  });

  group('harness outcomes', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('quotabot_harness_outcomes_');
      setQuotabotDirOverrideForTesting(temp);
    });

    tearDown(() {
      setQuotabotDirOverrideForTesting(null);
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test(
        'records content-free enums, rejects bad input, and folds flat penalties',
        () {
      const now = 1800000000;
      expect(
        recordHarnessOutcome(
          provider: 'ollama',
          outcome: 'rate_limit',
          now: now,
        ).recorded,
        isFalse,
      );
      expect(
        recordHarnessOutcome(
          provider: 'claude',
          outcome: 'arbitrary_free_text',
          now: now,
        ).recorded,
        isFalse,
      );
      expect(
        recordHarnessOutcome(
          provider: 'claude',
          outcome: 'failed',
          account: 'bad\nline',
          now: now,
        ).recorded,
        isFalse,
      );

      final res = recordHarnessOutcome(
        provider: 'claude',
        outcome: 'rate_limit',
        account: 'work-acct',
        httpStatus: 429,
        retryAfterSeconds: 150,
        harness: 'claude_code',
        now: now,
      );
      expect(res.recorded, isTrue);
      expect(res.pipeHealth, litellmPipeHealthThrottled);
      expect(res.routingPenaltyPercent, 62.5);

      // Completed harness records do not dilute the active flat penalty window.
      final completed = recordHarnessOutcome(
        provider: 'claude',
        outcome: 'completed',
        account: 'work-acct',
        harness: 'codex',
        now: now + 10,
      );
      expect(completed.recorded, isTrue);
      expect(completed.routingPenaltyPercent, 62.5);

      final summary = loadRoutedRequestSummary();
      expect(summary.totalRequests, 2);
      expect(summary.throttledRequests, 1);
      expect(summary.harnessOutcomes?.total, 2);
      expect(summary.harnessOutcomes?.throttled, 1);
      expect(summary.harnessOutcomes?.completed, 1);
      expect(summary.toJson()['harness_outcomes']['source'], 'harness');
      expect(summary.providerPipeHealth.single.source, 'harness');
      expect(
        summary.pipePenaltyByProvider(
            now: now + 20)[liteLlmProviderPipeKey('claude', 'work-acct')],
        62.5,
      );
      expect(
        summary.pipePenaltyByProvider(
          now: now + litellmRecentPipePenaltyMaxAgeSeconds + 1,
        ),
        isEmpty,
      );
    });

    test('binds lease_id to lease account and fails closed on symlinks', () {
      const now = 1800000000;
      const store = FileRouteLeaseStore();
      final reserved = store.selectAndReserve(
        select: (_) => const RouteLeaseSelection.selected(
          RouteLeaseTarget(provider: 'claude', account: 'acct-leased'),
        ),
        now: now,
        leaseSeconds: 300,
        weightPercent: 10,
      );
      expect(reserved.reserved, isTrue);
      final leaseId = reserved.lease!.id;

      final wrongProvider = recordHarnessOutcome(
        provider: 'codex',
        outcome: 'rate_limit',
        leaseId: leaseId,
        leaseStore: store,
        now: now,
      );
      expect(wrongProvider.recorded, isFalse);

      final ok = recordHarnessOutcome(
        provider: 'claude',
        outcome: 'server_error',
        leaseId: leaseId,
        leaseStore: store,
        now: now,
      );
      expect(ok.recorded, isTrue);
      expect(ok.record?.account, 'acct-leased');
      expect(ok.pipeHealth, litellmPipeHealthDegraded);
      expect(ok.routingPenaltyPercent, 30.0);

      // Symlinked outcomes file fails closed.
      final real = defaultHarnessOutcomesFile();
      final target = File('${temp.path}/redirect-target.jsonl')
        ..writeAsStringSync(real.readAsStringSync(), flush: true);
      real.deleteSync();
      try {
        Link(real.path).createSync(target.path);
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        return;
      }
      expect(
        recordHarnessOutcome(
          provider: 'codex',
          outcome: 'failed',
          now: now,
        ).recorded,
        isFalse,
      );
      expect(loadHarnessOutcomeRecords(), isEmpty);
    });

    test(
        'two parallel agents divert away from throttled route with pipe_discount_percent',
        () {
      const now = 1800000000;
      final snapshot = [
        ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: 'acct-1',
          asOf: now,
          windows: [
            QuotaWindow(label: '5h', usedPercent: 10, resetsAt: now + 3600),
          ],
        ),
        ProviderQuota(
          provider: 'codex',
          displayName: 'Codex',
          account: 'acct-2',
          asOf: now,
          windows: [
            QuotaWindow(label: '5h', usedPercent: 30, resetsAt: now + 3600),
          ],
        ),
      ];

      Decision routeAgent() => decide(
            snapshot,
            now,
            context: providerRouteDecisionContext(
              snapshot,
              now,
              pipePenaltyByProvider:
                  loadRoutedRequestSummary().pipePenaltyByProvider(now: now),
            ),
          );

      // Initially Claude wins (90% free vs 70% free).
      expect(routeAgent().route.recommended?.provider, 'claude');

      // Agent 1 hits HTTP 429 and reports rate_limit enum.
      final report = recordHarnessOutcome(
        provider: 'claude',
        outcome: 'rate_limit',
        account: 'acct-1',
        httpStatus: 429,
        harness: 'claude_code',
        now: now,
      );
      expect(report.recorded, isTrue);

      // Agent 2 immediately routes to Codex and shows pipe_discount_percent on Claude.
      final nextDecision = routeAgent();
      expect(nextDecision.route.recommended?.provider, 'codex');
      final penalized = nextDecision.route.ranked.singleWhere(
          (RouteCandidate candidate) => candidate.provider == 'claude');
      expect(penalized.pipeDiscount, 60.0);
      expect(penalized.toJson()['pipe_discount_percent'], 60.0);
    });

    test(
        'loadLiteLlmRouteMetrics and loadHarnessOutcomeRecords ignore symlinks',
        () {
      const now = 1782000000;
      final temp =
          Directory.systemTemp.createTempSync('quotabot_metrics_symlink_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final targetMetrics = File('${temp.path}/real-metrics.jsonl')
        ..writeAsStringSync(
          '${jsonEncode({
                'at': now - 10,
                'provider': 'claude',
                'outcome': 'rate_limit',
                'http_status': 429,
              })}\n',
        );
      final targetOutcomes = File('${temp.path}/real-outcomes.jsonl')
        ..writeAsStringSync(
          '${jsonEncode({
                'at': now - 10,
                'provider': 'claude',
                'outcome': 'rate_limit',
                'harness': 'claude_code',
              })}\n',
        );
      final linkedMetrics = File('${temp.path}/linked-metrics.jsonl');
      final linkedOutcomes = File('${temp.path}/linked-outcomes.jsonl');
      try {
        Link(linkedMetrics.path).createSync(targetMetrics.path);
        Link(linkedOutcomes.path).createSync(targetOutcomes.path);
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        return;
      }
      expect(loadLiteLlmRouteMetrics(file: linkedMetrics), isEmpty);
      expect(loadHarnessOutcomeRecords(file: linkedOutcomes), isEmpty);
    });

    test(
        'recordHarnessOutcome bounds unknown provider and strips control chars',
        () {
      const now = 1782000000;
      final longUnknown = 'bad\x1b[31m_${'x' * 120}';
      final res = recordHarnessOutcome(
        provider: longUnknown,
        outcome: 'rate_limit',
        now: now,
      );
      expect(res.recorded, isFalse);
      expect(res.reason, startsWith('unknown provider: '));
      expect(res.reason, isNot(contains('\x1b')));
      expect(
        res.reason!.substring('unknown provider: '.length).length,
        lessThanOrEqualTo(64),
      );
    });
  });
}
