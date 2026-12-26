import 'package:quotabot_collector/labels.dart';
import 'package:quotabot_collector/models.dart';
import 'package:test/test.dart';

void main() {
  test('remaining headroom keeps the free scale when evidence is qualified',
      () {
    expect(remainingHeadroomPhrase(100), '100% free');
    expect(remainingHeadroomPhrase(100, 'last known'), '100% free, last known');
    expect(
      remainingHeadroomPhrase(40, 'last trusted'),
      '40% free, last trusted',
    );
    expect(remainingHeadroomPhrase(40, 'unverified'), '40% free, unverified');
    expect(remainingHeadroomPhrase(80, 'live shared'), '80% free, live shared');
  });

  test('local headlines preserve diagnostics but cannot invent cold state', () {
    ProviderQuota quota({String? status, List<ModelInfo> models = const []}) =>
        ProviderQuota(
          provider: 'ollama',
          displayName: 'Ollama',
          account: 'default',
          asOf: 123,
          kind: ProviderQuotaKind.local,
          status: status,
          models: models,
        );
    expect(
        localRuntimeStatusLabel(quota(status: 'reachable - cloud routes only')),
        'reachable - cloud routes only');
    expect(localRuntimeStatusLabel(quota()), 'No eligible generation model');
    expect(
        localRuntimeStatusLabel(quota(models: const [ModelInfo(id: 'cold')])),
        'ready - no model loaded');
    expect(
        localRuntimeStatusLabel(
            quota(models: const [ModelInfo(id: 'warm', loaded: true)])),
        'loaded');
    expect(
        localRuntimeStatusLabel(quota(
          status: 'ready - no model loaded',
          models: const [ModelInfo(id: 'unknown', loadedStateKnown: false)],
        )),
        'reachable - load state unknown');
  });

  group('resetCountdownLabel', () {
    test('unknown, reached, and whole-unit labels', () {
      expect(resetCountdownLabel(null, 1000), 'soon');
      expect(resetCountdownLabel(1000, 1000), 'now');
      expect(resetCountdownLabel(500, 1000), 'now'); // already passed
      expect(resetCountdownLabel(1000 + 3 * 86400, 1000), '3d');
      expect(resetCountdownLabel(1000 + 5 * 3600, 1000), '5h');
      expect(resetCountdownLabel(1000 + 90 * 60, 1000), '1h'); // 1.5h floors
      expect(resetCountdownLabel(1000 + 45 * 60, 1000), '45m');
      expect(resetCountdownLabel(1059, 1000), '<1m');
    });
  });

  group('compactAge', () {
    test('rounds to the nearest single unit with an optional suffix', () {
      expect(compactAge(45), '45s');
      expect(compactAge(45, suffix: ' ago'), '45s ago');
      expect(compactAge(100), '2m'); // 100s rounds to 2m
      expect(compactAge(3600), '60m'); // still under the 5400 cutoff
      expect(compactAge(7200), '2h');
      expect(compactAge(3 * 86400), '3d');
    });

    test('floorNow reads sub-minute as now and drops the seconds unit', () {
      expect(compactAge(30, floorNow: true), 'now');
      expect(compactAge(59, floorNow: true), 'now');
      expect(compactAge(75, floorNow: true), '1m');
    });
  });

  group('capturedAgeLabel', () {
    test('uses natural copy only for an exact current capture', () {
      expect(capturedAgeLabel(1000, 1000), 'captured just now');
      expect(capturedAgeLabel(999, 1000), 'captured 1s ago');
      expect(capturedAgeLabel(940, 1000), 'captured 60s ago');
    });

    test('keeps missing and future captures explicit', () {
      expect(capturedAgeLabel(0, 1000), isEmpty);
      expect(capturedAgeLabel(1001, 1000), 'captured in the future');
    });
  });

  group('countdown', () {
    test('reached, day+hour, and hour+minute forms', () {
      expect(countdown(1000, 1000), 'now');
      expect(countdown(500, 1000), 'now');
      expect(countdown(1000 + 2 * 86400 + 3 * 3600, 1000), '2d3h');
      expect(countdown(1000 + 3 * 3600 + 20 * 60, 1000), '3h20m');
      expect(countdown(1000 + 45 * 60, 1000), '45m');
      expect(countdown(1059, 1000), '<1m');
    });
  });

  group('provider failure labels', () {
    ProviderQuota failure({
      required String pipeHealth,
      int? httpStatus,
      int? retryAfterSeconds,
    }) =>
        ProviderQuota.error(
          'antigravity',
          'Antigravity',
          'bounded diagnostic',
          1000,
          pipeHealth: pipeHealth,
          httpStatus: httpStatus,
          retryAfterSeconds: retryAfterSeconds,
        );

    test('distinguishes timeout rate limit and service error', () {
      expect(
        providerFailureSummary(
          failure(pipeHealth: providerPipeHealthThrottled),
        ),
        'quota check delayed',
      );
      expect(
        providerFailureSummary(
          failure(
            pipeHealth: providerPipeHealthThrottled,
            httpStatus: 429,
            retryAfterSeconds: 120,
          ),
        ),
        'quota check rate limited',
      );
      expect(
        providerFailureSummary(
          failure(
            pipeHealth: providerPipeHealthDegraded,
            httpStatus: 503,
            retryAfterSeconds: 45,
          ),
          showingLastKnown: true,
        ),
        'quota service error, showing last known',
      );
    });

    test('keeps auth and ordinary failures outside temporary copy', () {
      final auth = ProviderQuota.error(
        'antigravity',
        'Antigravity',
        'bounded auth diagnostic',
        1000,
        httpStatus: 403,
      );
      final ordinary = ProviderQuota.error(
        'antigravity',
        'Antigravity',
        'invalid response',
        1000,
      );

      expect(providerRetrySummary(auth), isNull);
      expect(providerFailureSummary(auth), 'live quota needs reconnecting');
      expect(providerFailureSummary(ordinary), 'invalid response');
    });

    test('keeps a bare Grok HTTP 403 diagnostic when reconnect is unavailable',
        () {
      final quota = ProviderQuota.error(
        'grok',
        'Grok',
        'Grok quota request failed (HTTP 403)',
        1000,
        httpStatus: 403,
      );

      expect(
        providerFailureSummary(quota),
        'Grok quota request failed (HTTP 403)',
      );
    });

    test('a gRPC resource-exhausted throttle is labeled rate limited', () {
      expect(
        providerFailureSummary(
          ProviderQuota.error(
            'grok',
            'Grok',
            'gRPC status 8',
            1000,
            pipeHealth: providerPipeHealthThrottled,
            httpStatus: 200,
          ),
        ),
        'quota check rate limited',
      );
    });

    test('an expired-login message is never displaced by the reconnect line',
        () {
      const message =
          'token expired (HTTP 403; open Grok to refresh, or run: quotabot '
          'login grok) - account only';
      final quota = ProviderQuota(
        provider: 'grok',
        displayName: 'Grok',
        account: 'a@example.com',
        asOf: 1000,
        ok: true,
        error: message,
        httpStatus: 403,
        windows: const [],
      );
      expect(providerFailureSummary(quota), message);
    });
  });

  group('spent window copy', () {
    const now = 1700000000;

    QuotaWindow weekly(double used, int? resetsAt) => QuotaWindow(
          label: 'weekly',
          usedPercent: used,
          resetsAt: resetsAt,
        );

    ProviderQuota claude({
      required double used,
      int? resetsAt,
      bool stale = false,
      String? error,
      String? pipeHealth,
      int? httpStatus,
    }) =>
        ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: 'a',
          asOf: now,
          windows: [weekly(used, resetsAt)],
          stale: stale,
          error: error,
          pipeHealth: pipeHealth,
          httpStatus: httpStatus,
        );

    test('a far spent reset names the day and clock', () {
      expect(
        spentResetPhrase(now + 3 * 86400, now),
        matches(
          RegExp(
            r'^resets (Mon|Tue|Wed|Thu|Fri|Sat|Sun) \d{1,2}:\d{2} [AP]M$',
          ),
        ),
      );
    });

    test('a near spent reset stays a countdown', () {
      expect(
        spentResetPhrase(now + 3 * 3600 + 20 * 60, now),
        'resets 3h20m',
      );
    });

    test('a spent reset a week out includes the date', () {
      expect(
        spentResetPhrase(now + 9 * 86400, now),
        matches(
          RegExp(
            r'^resets (Mon|Tue|Wed|Thu|Fri|Sat|Sun) \d{1,2}/\d{1,2} '
            r'\d{1,2}:\d{2} [AP]M$',
          ),
        ),
      );
    });

    test('a cached spent window names the spend and the reset', () {
      final detail = doctorWindowDetail(
        weekly(100.0, now + 3 * 86400),
        now,
        'cached',
      );
      expect(detail, startsWith('weekly spent; resets '));
      expect(detail, isNot(contains('last known')));
      expect(
        detail,
        matches(RegExp(r'resets (Mon|Tue|Wed|Thu|Fri|Sat|Sun) ')),
      );
    });

    test('a cached percentage still says last known', () {
      expect(
        doctorWindowDetail(weekly(40.0, now + 3 * 86400), now, 'cached'),
        contains('40% used (last known)'),
      );
    });

    test('a passed cached reset still asks for confirmation', () {
      expect(
        doctorWindowDetail(weekly(100.0, now - 60), now, 'cached'),
        'weekly spent (last known); reset passed, refresh to confirm',
      );
    });

    test('a passed manual reset asks for a new time', () {
      expect(
        doctorWindowDetail(
          weekly(40.0, now - 60),
          now,
          'UNVERIFIED',
          manual: true,
        ),
        'weekly 40% used (unverified); reset is already past; set a new time',
      );
    });

    test('a generic refresh note repeats a spent window', () {
      final deferred = claude(
        used: 100.0,
        resetsAt: now + 3 * 86400,
        stale: true,
        error: 'Claude usage read deferred',
      );
      final limited = claude(
        used: 100.0,
        resetsAt: now + 3 * 86400,
        stale: true,
        error: 'HTTP 429',
        pipeHealth: providerPipeHealthThrottled,
        httpStatus: 429,
      );
      final open = claude(
        used: 40.0,
        resetsAt: now + 3 * 86400,
        stale: true,
        error: 'Claude usage read deferred',
      );
      final signIn = claude(
        used: 100.0,
        resetsAt: now + 3 * 86400,
        stale: true,
        error: 'token expired',
      );

      expect(staleRefreshRepeatsSpentWindow(deferred, now), isTrue);
      expect(spentWindowRefreshNote(deferred, now), isNull);
      expect(staleRefreshRepeatsSpentWindow(limited, now), isFalse);
      expect(spentWindowRefreshNote(limited, now), 'quota check rate limited');
      expect(staleRefreshRepeatsSpentWindow(open, now), isFalse);
      expect(spentWindowRefreshNote(open, now), isNull);
      expect(staleRefreshRepeatsSpentWindow(signIn, now), isFalse);
      expect(spentWindowRefreshNote(signIn, now), isNull);
    });

    test('cached partial-pool refresh note stays visible when a pool is open',
        () {
      final partial = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'blisspixel@gmail.com',
        asOf: now - 1800,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: now + 3600),
          QuotaWindow(label: '5h', usedPercent: 62, resetsAt: now + 1800),
        ],
        modelQuotas: [
          ModelQuota(
            model: 'Gemini Models',
            usedPercent: 62,
            resetsAt: now + 3600,
            windowLabel: 'weekly',
            note: '5h 88% left',
          ),
          ModelQuota(
            model: 'Claude and GPT models',
            usedPercent: 100,
            resetsAt: now + 3600,
            windowLabel: 'weekly',
          ),
        ],
        stale: true,
        error: 'Antigravity usage read already in progress',
      );
      final allSpent = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'blisspixel@gmail.com',
        asOf: now - 1800,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 100, resetsAt: now + 3600),
        ],
        modelQuotas: [
          ModelQuota(
            model: 'Gemini Models',
            usedPercent: 100,
            resetsAt: now + 3600,
            windowLabel: 'weekly',
          ),
          ModelQuota(
            model: 'Claude and GPT models',
            usedPercent: 100,
            resetsAt: now + 3600,
            windowLabel: 'weekly',
          ),
        ],
        stale: true,
        error: 'Antigravity usage read already in progress',
      );

      expect(staleRefreshRepeatsSpentWindow(partial, now), isFalse);
      expect(staleRefreshRepeatsSpentWindow(allSpent, now), isTrue);
    });
  });

  group('local runtime glance details', () {
    const hardware = LocalHardwareInfo(
      asOf: 1000,
      gpuMemoryTotalBytes: 12 * 1024 * 1024 * 1024,
      gpuMemoryAvailableBytes: 8 * 1024 * 1024 * 1024,
    );

    ProviderQuota local({
      List<String> details = const [],
      LocalHardwareInfo? localHardware,
    }) =>
        ProviderQuota(
          provider: 'ollama',
          displayName: 'Ollama',
          account: '14 models',
          asOf: 1000,
          kind: ProviderQuotaKind.local,
          status: 'qwen loaded',
          details: details,
          localHardware: localHardware,
        );

    test('keeps free VRAM and extra loaded models on the glance', () {
      final quota = local(
        localHardware: hardware,
        details: const [
          '4 GB GPU resident . 32K running context',
          '+2 more loaded',
          '14 installed . 203.3 GB on disk',
          'Local host RAM 32.8 GB of 63.9 GB used (51%)',
          'Local host VRAM 4.0 GB of 12.0 GB used (33%) . NVIDIA GeForce RTX 4090',
          'Local host GPU utilization 27%',
        ],
      );

      expect(
        localRuntimeVramFreeLabel(hardware),
        'VRAM 8.0 GB free of 12.0 GB',
      );
      expect(localRuntimeGlanceDetails(quota), [
        'VRAM 8.0 GB free of 12.0 GB',
        '+2 more loaded',
      ]);
      expect(localRuntimeExpandedDetails(quota), [
        '4 GB GPU resident . 32K running context',
        '14 installed . 203.3 GB on disk',
        'Local host RAM 32.8 GB of 63.9 GB used (51%)',
        'Local host VRAM 4.0 GB of 12.0 GB used (33%) . NVIDIA GeForce RTX 4090',
        'Local host GPU utilization 27%',
      ]);
    });

    test('falls back to the host VRAM line when free bytes are unknown', () {
      final quota = local(
        details: const [
          '3 installed . 18 GB on disk',
          'Local host VRAM 4.0 GB of 12.0 GB used (33%)',
        ],
      );

      expect(localRuntimeVramFreeLabel(null), isNull);
      expect(localRuntimeGlanceDetails(quota), [
        'Local host VRAM 4.0 GB of 12.0 GB used (33%)',
      ]);
      expect(localRuntimeExpandedDetails(quota), [
        '3 installed . 18 GB on disk',
      ]);
    });
  });

  group('classifyProviderFailure and plainFailureCause', () {
    const now = 1782000000;

    test('covers all failure categories without confusing 5xx with throttling',
        () {
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'a',
            asOf: now,
            windows: [
              QuotaWindow(
                  label: 'weekly', usedPercent: 20, resetsAt: now + 3600)
            ],
          ),
          now: now,
        ),
        FailureCategory.none,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'a',
            asOf: now + 600,
          ),
          now: now,
        ),
        FailureCategory.clockInvalid,
      );
      final drifted = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'a',
        asOf: now - 60,
        driftReason: 'weekly reset moved earlier',
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 20, resetsAt: now + 3600)
        ],
      );
      expect(classifyProviderFailure(drifted, now: now),
          FailureCategory.providerDrift);
      expect(plainFailureCause(drifted, now: now), contains('quotabot verify'));

      expect(
        classifyProviderFailure(
          ProviderQuota.error('antigravity', 'Antigravity', 'HTTP 403', now,
              httpStatus: 403),
          now: now,
        ),
        FailureCategory.authRequired,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota.error('claude', 'Claude', 'HTTP 429', now,
              pipeHealth: providerPipeHealthThrottled, httpStatus: 429),
          now: now,
        ),
        FailureCategory.rateLimited,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'a',
            asOf: now,
            windows: [
              QuotaWindow(
                  label: 'weekly', usedPercent: 10, resetsAt: now + 3600)
            ],
          ),
          now: now,
          activePipePenalty: 60,
        ),
        FailureCategory.rateLimited,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'llamacpp',
            displayName: 'llama.cpp',
            account: 'local',
            kind: ProviderQuotaKind.local,
            asOf: now,
            ok: true,
            status: 'configured host is not loopback',
            error:
                'non-loopback runtime host is not eligible as local capacity',
          ),
          now: now,
        ),
        FailureCategory.configurationError,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'a',
            asOf: now - 600,
            ok: true,
            stale: true,
            windows: [
              QuotaWindow(
                  label: 'weekly', usedPercent: 20, resetsAt: now + 3600)
            ],
          ),
          now: now,
        ),
        FailureCategory.staleCache,
      );
      final serviceErr = ProviderQuota.error(
        'antigravity',
        'Antigravity',
        'HTTP 503',
        now,
        pipeHealth: providerPipeHealthDegraded,
        httpStatus: 503,
      );
      expect(classifyProviderFailure(serviceErr, now: now),
          FailureCategory.networkUnavailable);
      expect(plainFailureCause(serviceErr, now: now),
          isNot(contains('rate limit')));
      expect(
          plainFailureCause(serviceErr, now: now), isNot(contains('throttl')));
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'codex',
            displayName: 'Codex',
            account: 'a',
            asOf: now,
            requestAdmission: RequestAdmission.unresolved,
            windows: [
              QuotaWindow(
                  label: 'weekly', usedPercent: 10, resetsAt: now + 3600)
            ],
          ),
          now: now,
        ),
        FailureCategory.unverified,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'a',
            asOf: now,
            windows: [
              QuotaWindow(
                  label: 'weekly', usedPercent: 100, resetsAt: now + 3600)
            ],
          ),
          now: now,
        ),
        FailureCategory.quotaExhausted,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'antigravity',
            displayName: 'Antigravity',
            account: 'a',
            asOf: now,
            windows: [
              QuotaWindow(
                  label: 'weekly', usedPercent: 100, resetsAt: now + 3600)
            ],
            modelQuotas: [
              ModelQuota(
                model: 'Claude and GPT models',
                usedPercent: 100,
                resetsAt: now + 3600,
                windowLabel: 'weekly',
              ),
              ModelQuota(
                model: 'Gemini Models',
                usedPercent: 80,
                resetsAt: now + 4 * 86400,
                windowLabel: 'weekly',
              ),
            ],
          ),
          now: now,
        ),
        FailureCategory.none,
      );
      expect(
        classifyProviderFailure(
          ProviderQuota(
            provider: 'antigravity',
            displayName: 'Antigravity',
            account: 'a',
            asOf: now,
            windows: [
              QuotaWindow(
                  label: 'weekly', usedPercent: 100, resetsAt: now + 3600)
            ],
            modelQuotas: [
              ModelQuota(
                model: 'Claude and GPT models',
                usedPercent: 100,
                resetsAt: now + 3600,
                windowLabel: 'weekly',
              ),
              ModelQuota(
                model: 'Gemini Models',
                usedPercent: 100,
                resetsAt: now + 4 * 86400,
                windowLabel: 'weekly',
              ),
            ],
          ),
          now: now,
        ),
        FailureCategory.quotaExhausted,
      );
    });

    test('authRequired guidance tells claude users to re-run claude', () {
      const now = 1782000000;
      final claudeAuth = ProviderQuota.error(
        'claude',
        'Claude',
        'HTTP 401',
        now,
        httpStatus: 401,
      );
      expect(
        classifyProviderFailure(claudeAuth, now: now),
        FailureCategory.authRequired,
      );
      expect(
        plainFailureCause(claudeAuth, now: now),
        'Claude Code sign-in needs attention; re-run claude to refresh.',
      );
      final codexAuth = ProviderQuota.error(
        'codex',
        'Codex',
        'HTTP 401',
        now,
        httpStatus: 401,
      );
      expect(
        plainFailureCause(codexAuth, now: now),
        'Provider sign-in needs attention; run quotabot login codex.',
      );
    });
  });
}
