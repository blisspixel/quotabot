import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quotabot_collector/adapters/claude.dart';
import 'package:quotabot_collector/auth/provider_disconnect.dart';
import 'package:quotabot_collector/auth/tokens.dart';
import 'package:quotabot_collector/cache.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/provider_adapters.dart';
import 'package:quotabot_collector/provider_read_gate.dart';
import 'package:quotabot_collector/util.dart';
import 'package:test/test.dart';

void main() {
  const hostRefreshToken = 'host-refresh-token';
  late Directory temp;
  late File credentials;
  late ProviderReadGate readGate;
  late int gateNow;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('quotabot_claude_adapter_');
    setQuotabotDirOverrideForTesting(Directory('${temp.path}/quotabot'));
    gateNow = nowEpoch();
    readGate = ProviderReadGate(
      directory: Directory('${temp.path}/read-gates'),
      clock: () => gateNow,
      jitter: (_) => 0,
      hardenDirectory: (_) {},
      hardenFile: (_) {},
    );
    credentials = File('${temp.path}/credentials.json');
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': 'claude-token',
        'refreshToken': hostRefreshToken,
        'subscriptionType': 'max',
        'expiresAt': (nowEpoch() + 3600) * 1000,
      },
    }));
  });

  tearDown(() {
    setQuotabotDirOverrideForTesting(null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  String hostIdentity([String refreshToken = hostRefreshToken]) =>
      opaqueCredentialIdentity(ClaudeAdapter.id, refreshToken);

  String profileIdentity(String accountUuid, [String? organizationUuid]) =>
      opaqueCredentialIdentity(
        ClaudeAdapter.id,
        organizationUuid == null
            ? 'account-id:$accountUuid'
            : 'account-id:$accountUuid\u0000organization-id:$organizationUuid',
      );

  test('disconnect blocks host and grant credentials before network work',
      () async {
    var grantReads = 0;
    var networkReads = 0;
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      disconnectReader: () => true,
      grantToken: () async {
        grantReads++;
        return 'grant-token';
      },
      client: MockClient((_) async {
        networkReads++;
        return http.Response('{}', 200);
      }),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.error, providerDisconnectedMessage(ClaudeAdapter.id));
    expect(grantReads, 0);
    expect(networkReads, 0);
  });

  test(
      'profile cooldown preserves healthy usage without fresh profile evidence',
      () async {
    credentials.deleteSync();
    var profiles = 0;
    var usages = 0;
    final identity =
        opaqueCredentialIdentity('claude', 'profile-cooldown-grant');
    final adapter = ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'synthetic-access',
        identity: identity,
      ),
      client: MockClient((request) async {
        if (_isProfileRequest(request)) {
          profiles++;
          return profiles == 1
              ? http.Response('{}', 429, headers: {'retry-after': '120'})
              : http.Response(
                  _profileBody(
                    accountUuid: 'profile-recovered',
                    hasMax: true,
                  ),
                  200);
        }
        usages++;
        return http.Response(_usageBody(), 200);
      }),
    );
    for (final elapsed in [0, 30, 89]) {
      gateNow += elapsed;
      final quota = await adapter.collect();
      expect(quota.ok, isTrue);
      expect(quota.account, identity);
      expect(quota.plan, isNull);
      expect(quota.planEvidenceSource, isNull);
    }
    expect(profiles, 1);
    expect(usages, 3);
    gateNow++;
    final recovered = await adapter.collect();
    expect(recovered.ok, isTrue);
    expect(recovered.account, profileIdentity('profile-recovered'));
    expect(recovered.plan, 'max');
    expect(recovered.planEvidenceSource,
        ProviderPlanEvidenceSource.providerMetadata);
    expect(profiles, 2);
    expect(usages, 4);
  });

  test('profile success cannot clear usage cooldown or enable token fallback',
      () async {
    var profiles = 0;
    var usages = 0;
    var grants = 0;
    final adapter = ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async {
        grants++;
        return 'unused-grant';
      },
      client: MockClient((request) async {
        if (_isProfileRequest(request)) {
          profiles++;
          return http.Response(_profileBody(accountUuid: 'cooldown-pool'), 200);
        }
        usages++;
        return http.Response('synthetic-private-detail', 429,
            headers: {'retry-after': '7200'});
      }),
    );
    final first = await adapter.collect();
    expect(first.httpStatus, 429);
    gateNow += 60;
    final deferred = await adapter.collect();
    expect(deferred.ok, isFalse);
    expect(deferred.windows, isEmpty);
    expect(deferred.account, first.account);
    expect(deferred.httpStatus, 429);
    expect(deferred.retryAfterSeconds, 7140);
    expect(deferred.pipeHealth, providerPipeHealthThrottled);
    expect(jsonEncode(deferred.toJson()),
        isNot(contains('synthetic-private-detail')));
    // Deferred cooldown reads reuse the cached pool identity without firing
    // another outbound /profile request during the usage 429 window.
    expect(profiles, 1);
    expect(usages, 1);
    expect(grants, 0);
  });

  test('access-token rotation keeps the same credential usage deadline',
      () async {
    var usageReads = 0;
    final client = MockClient((request) async {
      if (_isProfileRequest(request)) {
        return http.Response(_profileBody(accountUuid: 'rotating-pool'), 200);
      }
      usageReads++;
      return http.Response('{}', 503, headers: {'retry-after': '300'});
    });
    final first = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();
    final saved = jsonDecode(credentials.readAsStringSync()) as Map;
    (saved['claudeAiOauth'] as Map)['accessToken'] = 'rotated-access';
    credentials.writeAsStringSync(jsonEncode(saved));
    gateNow += 20;
    final second = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();
    expect(first.httpStatus, 503);
    expect(second.httpStatus, 503);
    expect(second.retryAfterSeconds, 280);
    expect(second.account, first.account);
    expect(usageReads, 1);
  });

  test(
      'default gate stores only scoped metadata under the isolated quotabot root',
      () async {
    var requests = 0;
    final adapter = ClaudeAdapter(
      credentialsFile: credentials,
      client: MockClient((_) async {
        requests++;
        return http.Response('{}', 503, headers: {'retry-after': '300'});
      }),
    );
    expect((await adapter.collect()).httpStatus, 503);
    expect((await adapter.collect()).httpStatus, 503);
    expect(requests, 2);
    final gateDirectory = quotabotDir('provider_read_gates');
    final records = gateDirectory
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.json'))
        .toList();
    expect(records, hasLength(2));
    for (final file in records) {
      final wire = file.readAsStringSync();
      expect(wire, isNot(contains('claude-token')));
      expect(wire, isNot(contains(hostRefreshToken)));
      expect(wire, isNot(contains(hostIdentity())));
    }
  });

  test('preserves throttled metadata from the usage endpoint', () async {
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer claude-token');
        expect(
          request.headers['User-Agent'],
          ClaudeAdapter.metadataUserAgent,
        );
        expect(request.headers['anthropic-beta'], 'oauth-2025-04-20');
        return http.Response(
          '{}',
          429,
          headers: {'retry-after': '120'},
        );
      }),
    ).collect();

    expect(q.ok, isFalse);
    expect(q.error, 'HTTP 429');
    expect(q.account, hostIdentity());
    expect(q.plan, 'max');
    expect(q.pipeHealth, providerPipeHealthThrottled);
    expect(q.httpStatus, 429);
    expect(q.retryAfterSeconds, 120);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test(
      'preserves degraded metadata without treating auth failures as pipe health',
      () async {
    final degraded = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => http.Response('{}', 529)),
    ).collect();

    expect(degraded.ok, isFalse);
    expect(degraded.pipeHealth, providerPipeHealthDegraded);
    expect(degraded.httpStatus, 529);

    // A new read after the cooldown can expose an auth failure.
    gateNow += 1200;
    final expired = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => http.Response('{}', 401)),
    ).collect();

    expect(expired.ok, isFalse);
    expect(expired.error, contains('token expired'));
    expect(expired.account, hostIdentity());
    expect(expired.pipeHealth, isNull);
    expect(expired.httpStatus, 401);
  });

  void writeCreds({
    required int expiresAtMs,
    String accessToken = 'host-token',
    String refreshToken = hostRefreshToken,
    String plan = 'max',
  }) {
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'subscriptionType': plan,
        'expiresAt': expiresAtMs,
      },
    }));
  }

  test('uses a fresh host token first without touching the grant', () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    var grantCalled = false;
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async {
        grantCalled = true;
        return 'grant-token';
      },
      client: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer host-token');
        return http.Response(_usageBody(), 200);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.hasWindows, isTrue);
    expect(q.perMachine, isFalse);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
    expect(
      q.planEvidenceSource,
      ProviderPlanEvidenceSource.hostCredential,
    );
    expect(q.planEvidenceAsOf, isNotNull);
    expect(grantCalled, isFalse);
  });

  test('collectAccounts refreshes distinct host and grant identities',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'independent-grant');
    final attempted = <String>[];
    final quotas = await collectClaudeProviderAccounts(
      ClaudeAdapter(
        readGate: readGate,
        credentialsFile: credentials,
        grantCredential: () async => ClaudeCredential(
          accessToken: 'grant-token',
          identity: grantIdentity,
        ),
        client: MockClient((request) async {
          attempted.add(request.headers['Authorization']!);
          if (_isProfileRequest(request)) {
            final host =
                request.headers['Authorization'] == 'Bearer host-token';
            return http.Response(
              _profileBody(
                accountUuid: host ? 'account-host' : 'account-grant',
              ),
              200,
            );
          }
          return http.Response(_usageBody(), 200);
        }),
      ),
    );

    expect(quotas, hasLength(2));
    expect(quotas.every((quota) => quota.ok && quota.hasWindows), isTrue);
    expect(quotas.map((quota) => quota.account).toSet(), {
      profileIdentity('account-host'),
      profileIdentity('account-grant'),
    });
    expect(attempted.toSet(), {'Bearer host-token', 'Bearer grant-token'});
    expect(attempted, hasLength(4));
  });

  test('collectAccounts emits one row for an exact duplicate identity',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    var requests = 0;
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'duplicate-grant-token',
        identity: hostIdentity(),
      ),
      client: MockClient((request) async {
        if (!_isProfileRequest(request)) requests++;
        expect(request.headers['Authorization'], 'Bearer host-token');
        return http.Response(
          _isProfileRequest(request)
              ? _profileBody(accountUuid: 'account-shared')
              : _usageBody(),
          200,
        );
      }),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.account, profileIdentity('account-shared'));
    expect(quotas.single.ok, isTrue);
    expect(requests, 1);
  });

  test('collectAccounts uses a duplicate grant after host failure', () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final attempted = <String>[];
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'duplicate-grant-token',
        identity: hostIdentity(),
      ),
      client: MockClient((request) async {
        final authorization = request.headers['Authorization']!;
        if (!_isProfileRequest(request)) attempted.add(authorization);
        return authorization == 'Bearer host-token'
            ? http.Response('{}', 401)
            : http.Response(
                _isProfileRequest(request)
                    ? _profileBody(accountUuid: 'account-shared')
                    : _usageBody(),
                200,
              );
      }),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isTrue);
    expect(quotas.single.account, profileIdentity('account-shared'));
    expect(attempted, [
      'Bearer host-token',
      'Bearer duplicate-grant-token',
    ]);
  });

  test('collectAccounts preserves a duplicate host throttle without retrying',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    var requests = 0;
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'duplicate-grant-token',
        identity: hostIdentity(),
      ),
      client: MockClient((request) async {
        if (!_isProfileRequest(request)) requests++;
        expect(request.headers['Authorization'], 'Bearer host-token');
        return http.Response(
          '{}',
          429,
          headers: {'retry-after': '120'},
        );
      }),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isFalse);
    expect(quotas.single.account, hostIdentity());
    expect(quotas.single.error, 'HTTP 429');
    expect(quotas.single.pipeHealth, providerPipeHealthThrottled);
    expect(quotas.single.httpStatus, 429);
    expect(quotas.single.retryAfterSeconds, 120);
    expect(requests, 1);
  });

  test('collectAccounts preserves host evidence when grant refresh stalls',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'stalled-grant');
    TokenStore.saveDefaultOwnedBy(
      ClaudeAdapter.id,
      Tokens(
        accessToken: 'stored-grant',
        refreshToken: 'stored-refresh',
        expiresAt: nowEpoch() + 3600,
      ),
      grantIdentity,
    );
    final pending = Completer<ClaudeCredential?>();
    final stopwatch = Stopwatch()..start();
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () => pending.future,
      grantResolutionDeadline: const Duration(milliseconds: 20),
      client: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer host-token');
        return http.Response(_usageBody(), 200);
      }),
    ).collectAccounts();
    stopwatch.stop();

    // Five seconds stays under the eight-second default deadline, so a
    // missed override still fails, and a slow CI process can pass.
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isTrue);
    expect(quotas.single.account, hostIdentity());
  });

  test('collectAccounts keeps the live credential when the other fails',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'healthy-grant');
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'grant-token',
        identity: grantIdentity,
      ),
      client: MockClient((request) async =>
          request.headers['Authorization'] == 'Bearer host-token'
              ? http.Response('{}', 503)
              : http.Response(_usageBody(), 200)),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.account, grantIdentity);
    expect(quotas.single.ok, isTrue);
    expect(quotas.single.hasWindows, isTrue);
  });

  test('an expired host throttle cannot obscure a healthy grant', () async {
    writeCreds(expiresAtMs: (nowEpoch() - 10) * 1000);
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'healthy-grant');
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'grant-token',
        identity: grantIdentity,
      ),
      client: MockClient((request) async {
        if (_isProfileRequest(request)) {
          return http.Response(
            _profileBody(accountUuid: 'account-shared'),
            200,
          );
        }
        if (request.headers['Authorization'] == 'Bearer host-token') {
          return http.Response(
            '{}',
            429,
            headers: {'retry-after': '120'},
          );
        }
        return http.Response(_usageBody(), 200);
      }),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isTrue);
    expect(quotas.single.account, profileIdentity('account-shared'));
    expect(quotas.single.hasWindows, isTrue);
    expect(quotas.single.error, isNull);
  });

  test('collectAccounts represents an indexed grant refresh failure', () async {
    credentials.deleteSync();
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'unavailable-grant');
    TokenStore.saveDefaultOwnedBy(
      ClaudeAdapter.id,
      Tokens(
        accessToken: 'stored-grant',
        refreshToken: 'stored-refresh',
        expiresAt: nowEpoch() + 3600,
      ),
      grantIdentity,
    );

    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => null,
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isFalse);
    expect(quotas.single.account, grantIdentity);
    expect(quotas.single.error, contains('unable to refresh Claude grant'));
  });

  test('maps the current limits payload to live quota windows', () async {
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => http.Response(_currentUsageBody(), 200)),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.windows.map((window) => window.label), ['5h', 'weekly']);
    expect(q.windows.map((window) => window.usedPercent), [45, 17]);
    expect(q.windows.every((window) => window.resetsAt != null), isTrue);
    expect(q.modelQuotas.map((quota) => quota.model), ['Fable']);
    expect(q.modelQuotas.single.usedPercent, 26);
    expect(q.modelQuotas.single.resetsAt, isNotNull);
    expect(q.modelQuotas.single.windowLabel, 'weekly');
    expect(q.perMachine, isFalse);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test('current provider plan metadata overrides the local host label',
      () async {
    final payload = (jsonDecode(_currentUsageBody()) as Map<String, dynamic>)
      ..['subscription_type'] = 'team_premium';
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => http.Response(jsonEncode(payload), 200)),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.plan, 'team_premium');
    expect(
      q.planEvidenceSource,
      ProviderPlanEvidenceSource.providerMetadata,
    );
    expect(q.planEvidenceAsOf, q.asOf);
  });

  test('current Claude profile proves a Max plan when usage omits it',
      () async {
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request)
                ? _profileBody(
                    accountUuid: 'account-max',
                    hasMax: true,
                  )
                : _currentUsageBody(),
            200,
          )),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.plan, 'max');
    expect(
      q.planEvidenceSource,
      ProviderPlanEvidenceSource.providerMetadata,
    );
    expect(q.planEvidenceAsOf, q.asOf);
  });

  test('current Claude profile proves a Team Premium plan', () async {
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request)
                ? _profileBody(
                    accountUuid: 'account-team',
                    organizationUuid: 'organization-team',
                    organizationType: 'claude_team',
                    rateLimitTier: 'default_claude_max_20x',
                  )
                : _currentUsageBody(),
            200,
          )),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.plan, 'team_premium');
    expect(
      q.planEvidenceSource,
      ProviderPlanEvidenceSource.providerMetadata,
    );
    expect(q.planEvidenceAsOf, q.asOf);
  });

  for (final scenario in [
    (
      name: 'Pro',
      expectedPlan: 'pro',
      hasPro: true,
      organizationUuid: null,
      organizationType: null,
      rateLimitTier: null,
    ),
    (
      name: 'Team Standard',
      expectedPlan: 'team_standard',
      hasPro: false,
      organizationUuid: 'organization-standard',
      organizationType: 'claude_team',
      rateLimitTier: 'default_claude_team',
    ),
  ]) {
    test('current Claude profile proves a ${scenario.name} plan', () async {
      final q = await ClaudeAdapter(
        readGate: readGate,
        credentialsFile: credentials,
        client: MockClient((request) async => http.Response(
              _isProfileRequest(request)
                  ? _profileBody(
                      accountUuid: 'account-plan',
                      organizationUuid: scenario.organizationUuid,
                      hasPro: scenario.hasPro,
                      organizationType: scenario.organizationType,
                      rateLimitTier: scenario.rateLimitTier,
                    )
                  : _currentUsageBody(),
              200,
            )),
      ).collect();

      expect(q.ok, isTrue);
      expect(q.plan, scenario.expectedPlan);
      expect(
        q.planEvidenceSource,
        ProviderPlanEvidenceSource.providerMetadata,
      );
      expect(q.planEvidenceAsOf, q.asOf);
    });
  }

  test('malformed provider plan metadata cannot fall back to the host label',
      () async {
    final payload = (jsonDecode(_currentUsageBody()) as Map<String, dynamic>)
      ..['subscription_type'] = {'unexpected': 'max'};
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request)
                ? _profileBody(
                    accountUuid: 'account-max',
                    hasMax: true,
                  )
                : jsonEncode(payload),
            200,
          )),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.hasWindows, isTrue);
    expect(q.plan, isNull);
    expect(q.planEvidenceSource, isNull);
    expect(q.planEvidenceAsOf, isNull);
  });

  test('same provider account collapses distinct local credentials', () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'grant-token',
        identity: opaqueCredentialIdentity(
          ClaudeAdapter.id,
          'different-local-generation',
        ),
      ),
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request)
                ? _profileBody(
                    accountUuid: 'account-shared',
                    organizationUuid: 'organization-shared',
                  )
                : _usageBody(),
            200,
          )),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isTrue);
    expect(
      quotas.single.account,
      profileIdentity('account-shared', 'organization-shared'),
    );
    expect(
      ClaudeAdapter.currentCredentialIdentities(credentialsFile: credentials),
      {profileIdentity('account-shared', 'organization-shared')},
    );
  });

  test('provider pool identity survives local credential replacement',
      () async {
    writeCreds(
      expiresAtMs: (nowEpoch() + 3600) * 1000,
      accessToken: 'host-token-a',
      refreshToken: 'host-refresh-a',
    );
    final client = MockClient((request) async => http.Response(
          _isProfileRequest(request)
              ? _profileBody(
                  accountUuid: 'account-stable',
                  organizationUuid: 'organization-stable',
                )
              : _usageBody(),
          200,
        ));
    final first = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();

    writeCreds(
      expiresAtMs: (nowEpoch() + 3600) * 1000,
      accessToken: 'host-token-b',
      refreshToken: 'host-refresh-b',
    );
    final second = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();

    final expected = profileIdentity('account-stable', 'organization-stable');
    expect(first.account, expected);
    expect(second.account, expected);
    expect(first.account, second.account);
  });

  test('distinct provider accounts remain separately routable', () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'distinct-grant');
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'grant-token',
        identity: grantIdentity,
      ),
      client: MockClient((request) async {
        if (!_isProfileRequest(request)) {
          return http.Response(_usageBody(), 200);
        }
        final host = request.headers['Authorization'] == 'Bearer host-token';
        return http.Response(
          _profileBody(accountUuid: host ? 'account-host' : 'account-grant'),
          200,
        );
      }),
    ).collectAccounts();

    expect(quotas, hasLength(2));
    expect(quotas.every((quota) => quota.ok), isTrue);
    expect(quotas.map((quota) => quota.account).toSet(), {
      profileIdentity('account-host'),
      profileIdentity('account-grant'),
    });
  });

  test('multiple successes fail closed when profile identity is unavailable',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'unidentified-grant');
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'grant-token',
        identity: grantIdentity,
      ),
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request) ? '{}' : _usageBody(),
            200,
          )),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isTrue);
    expect(quotas.single.hasWindows, isTrue);
  });

  test('collectAccounts collapses two failed credentials to one Claude row',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'failed-grant');
    final quotas = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'grant-token',
        identity: grantIdentity,
      ),
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request)
                ? _profileBody(accountUuid: 'account-host')
                : '{}',
            200,
          )),
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(quotas.single.ok, isFalse);
    expect(quotas.single.error, 'invalid Claude usage response');
  });

  test('malformed profile identity never leaks provider identifiers', () async {
    const rawAccount = 'account-secret';
    const rawOrganization = 'organization-secret';
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request)
                ? jsonEncode({
                    'account': {
                      'uuid': '$rawAccount\n',
                      'has_claude_max': true,
                      'has_claude_pro': false,
                    },
                    'organization': {'uuid': rawOrganization},
                  })
                : _usageBody(),
            200,
          )),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.plan, 'max');
    final encoded = jsonEncode(q.toJson());
    expect(encoded, isNot(contains(rawAccount)));
    expect(encoded, isNot(contains(rawOrganization)));
  });

  test('rejects a canonical response missing the binding weekly row', () async {
    final body = jsonDecode(_currentUsageBody()) as Map<String, dynamic>;
    (body['limits'] as List).removeWhere(
      (row) => row is Map && row['kind'] == 'weekly_all',
    );
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => http.Response(jsonEncode(body), 200)),
    ).collect();

    expect(q.ok, isFalse);
    expect(q.error, 'invalid Claude usage response');
    expect(q.windows, isEmpty);
    expect(q.modelQuotas, isEmpty);
  });

  test('rejects valid Fable quota beside a malformed scoped sibling', () async {
    final body = jsonDecode(_currentUsageBody()) as Map<String, dynamic>;
    (body['limits'] as List).add({
      'kind': 'weekly_scoped',
      'group': 'weekly',
      'percent': '99',
      'resets_at': '2030-01-02T00:00:00Z',
      'scope': {
        'model': {'display_name': 'Fable'},
      },
    });
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => http.Response(jsonEncode(body), 200)),
    ).collect();

    expect(q.ok, isFalse);
    expect(q.error, 'invalid Claude usage response');
    expect(q.windows, isEmpty);
    expect(q.modelQuotas, isEmpty);
  });

  test('keeps canonical windows when a legacy block next to limits is unusable',
      () async {
    final body = jsonDecode(_currentUsageBody()) as Map<String, dynamic>
      ..['seven_day'] = {
        'utilization': 17,
        'resets_at': 'not-a-date',
      };
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => http.Response(jsonEncode(body), 200)),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.windows.map((window) => window.label), ['5h', 'weekly']);
    expect(q.windows.map((window) => window.usedPercent), [45, 17]);
  });

  test('an unusable 200 usage body uses the profile pool identity', () async {
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((request) async => http.Response(
            _isProfileRequest(request)
                ? _profileBody(accountUuid: 'account-host')
                : '{}',
            200,
          )),
    ).collect();

    expect(q.ok, isFalse);
    expect(q.error, 'invalid Claude usage response');
    expect(q.account, profileIdentity('account-host'));
  });

  test('retries one unusable 200 usage body', () async {
    var usageCalls = 0;
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((request) async {
        if (_isProfileRequest(request)) {
          return http.Response(
            _profileBody(accountUuid: 'account-host'),
            200,
          );
        }
        usageCalls++;
        if (usageCalls == 1) {
          return http.Response('<html>front-end</html>', 200);
        }
        return http.Response(_usageBody(), 200);
      }),
    ).collect();

    expect(usageCalls, 2);
    expect(q.ok, isTrue);
    expect(q.hasWindows, isTrue);
    expect(q.account, profileIdentity('account-host'));
  });

  for (final firstBodyUnusable in [false, true]) {
    for (final status in [429, 403, 503]) {
      test(
          '${firstBodyUnusable ? 'second' : 'first'} usage HTTP $status '
          'preserves diagnostics without retrying or using a duplicate grant',
          () async {
        writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
        final attempted = <String>[];
        var profileCalls = 0;
        final quotas = await collectClaudeProviderAccounts(
          ClaudeAdapter(
            readGate: readGate,
            credentialsFile: credentials,
            grantCredential: () async => ClaudeCredential(
              accessToken: 'duplicate-grant-token',
              identity: hostIdentity(),
            ),
            client: MockClient((request) async {
              expect(request.headers['Authorization'], 'Bearer host-token');
              if (_isProfileRequest(request)) {
                profileCalls++;
                return http.Response(
                  _profileBody(accountUuid: 'account-shared', hasMax: true),
                  200,
                );
              }
              attempted.add(request.headers['Authorization']!);
              if (firstBodyUnusable && attempted.length == 1) {
                return http.Response('<html>temporary response</html>', 200);
              }
              return http.Response(
                'untrusted response body',
                status,
                headers: {'retry-after': '120'},
              );
            }),
          ),
        );

        final quota = quotas.single;
        expect(attempted,
            List.filled(firstBodyUnusable ? 2 : 1, 'Bearer host-token'));
        expect(profileCalls, 1);
        expect(quota.ok, isFalse);
        expect(quota.hasWindows, isFalse);
        expect(quota.error, 'HTTP $status');
        expect(quota.httpStatus, status);
        expect(quota.retryAfterSeconds, 120);
        expect(
            quota.pipeHealth,
            switch (status) {
              429 => providerPipeHealthThrottled,
              503 => providerPipeHealthDegraded,
              _ => null,
            });
        expect(quota.account, profileIdentity('account-shared'));
        expect(quota.plan, 'max');
        expect(jsonEncode(quota.toJson()),
            isNot(contains('untrusted response body')));
      });
    }
  }

  test('second usage 401 allows the authorized duplicate credential fallback',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final attempted = <String>[];
    final quotas = await collectClaudeProviderAccounts(
      ClaudeAdapter(
        readGate: readGate,
        credentialsFile: credentials,
        grantCredential: () async => ClaudeCredential(
          accessToken: 'duplicate-grant-token',
          identity: hostIdentity(),
        ),
        client: MockClient((request) async {
          if (_isProfileRequest(request)) {
            return http.Response(
              _profileBody(accountUuid: 'account-shared', hasMax: true),
              200,
            );
          }
          final authorization = request.headers['Authorization']!;
          attempted.add(authorization);
          if (authorization == 'Bearer duplicate-grant-token') {
            return http.Response(_usageBody(), 200);
          }
          return http.Response('{}', attempted.length == 1 ? 200 : 401);
        }),
      ),
    );

    expect(attempted, [
      'Bearer host-token',
      'Bearer host-token',
      'Bearer duplicate-grant-token',
    ]);
    expect(quotas.single.ok, isTrue);
    expect(quotas.single.hasWindows, isTrue);
    expect(quotas.single.account, profileIdentity('account-shared'));
    expect(quotas.single.httpStatus, isNull);
  });

  test('second usage 401 remains an authentication error without a fallback',
      () async {
    var usageCalls = 0;
    final quota = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: MockClient((request) async {
        if (_isProfileRequest(request)) {
          return http.Response(_profileBody(accountUuid: 'account-host'), 200);
        }
        usageCalls++;
        return http.Response('{}', usageCalls == 1 ? 200 : 401);
      }),
    ).collect();

    expect(usageCalls, 2);
    expect(quota.ok, isFalse);
    expect(quota.error, contains('token expired'));
    expect(quota.httpStatus, 401);
    expect(quota.pipeHealth, isNull);
    expect(quota.account, profileIdentity('account-host'));
  });

  test('second usage timeout remains a slow read without credential fallback',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    var usageCalls = 0;
    final quotas = await collectClaudeProviderAccounts(
      ClaudeAdapter(
        readGate: readGate,
        credentialsFile: credentials,
        grantCredential: () async => ClaudeCredential(
          accessToken: 'duplicate-grant-token',
          identity: hostIdentity(),
        ),
        client: MockClient((request) async {
          expect(request.headers['Authorization'], 'Bearer host-token');
          if (_isProfileRequest(request)) {
            return http.Response(
                _profileBody(accountUuid: 'account-shared'), 200);
          }
          usageCalls++;
          if (usageCalls == 1) return http.Response('{}', 200);
          throw TimeoutException('untrusted exception detail');
        }),
      ),
    );

    final quota = quotas.single;
    expect(usageCalls, 2);
    expect(quota.ok, isFalse);
    expect(quota.error, 'Claude usage read timed out');
    expect(quota.pipeHealth, providerPipeHealthThrottled);
    expect(quota.httpStatus, isNull);
    expect(quota.retryAfterSeconds, isNull);
    expect(quota.account, profileIdentity('account-shared'));
    expect(jsonEncode(quota.toJson()),
        isNot(contains('untrusted exception detail')));
  });

  test('two unusable 200 usage bodies stop after one parse retry', () async {
    var usageCalls = 0;
    final quota = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: MockClient((request) async {
        if (_isProfileRequest(request)) {
          return http.Response(_profileBody(accountUuid: 'account-host'), 200);
        }
        usageCalls++;
        return http.Response('{}', 200);
      }),
    ).collect();

    expect(usageCalls, 2);
    expect(quota.ok, isFalse);
    expect(quota.error, 'invalid Claude usage response');
    expect(quota.httpStatus, isNull);
    expect(quota.pipeHealth, isNull);
    expect(quota.retryAfterSeconds, isNull);
  });

  test('host identity is opaque and stable across access-token rotation',
      () async {
    writeCreds(
      expiresAtMs: (nowEpoch() + 3600) * 1000,
      accessToken: 'host-access-a',
    );
    final client = MockClient((_) async => http.Response(_usageBody(), 200));
    final first = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();

    writeCreds(
      expiresAtMs: (nowEpoch() + 3600) * 1000,
      accessToken: 'host-access-b',
    );
    final second = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();

    expect(first.account, hostIdentity());
    expect(second.account, first.account);
    expect(isOpaqueCredentialIdentity(first.account), isTrue);
    expect(first.account, isNot(contains('host-access')));
    expect(first.account, isNot(contains(hostRefreshToken)));
  });

  test('same-plan host credential replacement gets a new identity', () async {
    final client = MockClient((_) async => http.Response(_usageBody(), 200));
    writeCreds(
      expiresAtMs: (nowEpoch() + 3600) * 1000,
      refreshToken: 'host-grant-a',
    );
    final first = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();

    writeCreds(
      expiresAtMs: (nowEpoch() + 3600) * 1000,
      refreshToken: 'host-grant-b',
    );
    final second = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: client,
    ).collect();

    expect(first.plan, 'max');
    expect(second.plan, 'max');
    expect(first.account, hostIdentity('host-grant-a'));
    expect(second.account, hostIdentity('host-grant-b'));
    expect(second.account, isNot(first.account));
  });

  test('independent grant replacements get distinct identities', () async {
    credentials.deleteSync();
    final client = MockClient((_) async => http.Response(_usageBody(), 200));
    Future<ProviderQuota> read(String token) => ClaudeAdapter(
          readGate: readGate,
          credentialsFile: credentials,
          grantToken: () async => token,
          client: client,
        ).collect();

    final first = await read('grant-generation-a');
    final second = await read('grant-generation-b');

    expect(first.account, isNot(second.account));
    expect(isOpaqueCredentialIdentity(first.account), isTrue);
    expect(isOpaqueCredentialIdentity(second.account), isTrue);
    expect(first.plan, isNull);
    expect(second.plan, isNull);
  });

  test('current account index contains only opaque credential identities', () {
    final accounts = ClaudeAdapter.currentCredentialIdentities(
      credentialsFile: credentials,
    );

    expect(accounts, {hostIdentity()});
    expect(accounts.every(isOpaqueCredentialIdentity), isTrue);
  });

  test('network failures retain the attempted credential identity', () async {
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      client: MockClient((_) async => throw StateError('offline')),
    ).collect();

    expect(q.ok, isFalse);
    expect(q.account, hostIdentity());
    expect(q.error, 'unable to read Claude usage');
  });

  test('a throwing grant loader cannot break a fresh host-token read',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => throw StateError('grant refresh unavailable'),
      client: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer host-token');
        return http.Response(_usageBody(), 200);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.hasWindows, isTrue);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test('a malformed host credential falls through to the independent grant',
      () async {
    credentials.writeAsStringSync('{not valid json');
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => 'grant-token',
      client: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer grant-token');
        return http.Response(_usageBody(), 200);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.hasWindows, isTrue);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test('falls through to the grant when the host token is expired', () async {
    writeCreds(expiresAtMs: (nowEpoch() - 10) * 1000);
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => 'grant-token',
      client: MockClient((request) async {
        // The expired host token is demoted below the grant, so the grant is
        // the first token tried.
        expect(request.headers['Authorization'], 'Bearer grant-token');
        return http.Response(_usageBody(), 200);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test('keeps the stale host token as a last chance after grant auth fails',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() - 10) * 1000);
    final tried = <String>[];
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => 'grant-token',
      client: MockClient((request) async {
        final auth = request.headers['Authorization']!;
        if (!_isProfileRequest(request)) tried.add(auth);
        if (auth == 'Bearer host-token') {
          return http.Response(_usageBody(), 200);
        }
        return http.Response('{}', 401);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(tried, ['Bearer grant-token', 'Bearer host-token']);
  });

  test('keeps the stale host token as a last chance when grant loading throws',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() - 10) * 1000);
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => throw StateError('grant store unavailable'),
      client: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer host-token');
        return http.Response(_usageBody(), 200);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(q.hasWindows, isTrue);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test('falls through to the grant on a 401 from a fresh host token', () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final tried = <String>[];
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => 'grant-token',
      client: MockClient((request) async {
        final auth = request.headers['Authorization']!;
        if (!_isProfileRequest(request)) tried.add(auth);
        if (auth == 'Bearer grant-token') {
          return http.Response(_usageBody(), 200);
        }
        return http.Response('{}', 401);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(tried, ['Bearer host-token', 'Bearer grant-token']);
  });

  test('independent grant never borrows failed host identity', () async {
    writeCreds(expiresAtMs: (nowEpoch() + 3600) * 1000);
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => 'other-account-grant',
      client: MockClient((request) async {
        if (request.headers['Authorization'] == 'Bearer host-token') {
          return http.Response('{}', 401);
        }
        expect(
          request.headers['Authorization'],
          'Bearer other-account-grant',
        );
        return http.Response(_usageBody(), 200);
      }),
    ).collect();

    expect(q.ok, isTrue);
    expect(
      q.account,
      opaqueCredentialIdentity(ClaudeAdapter.id, 'other-account-grant'),
    );
    expect(q.plan, isNull);
    expect(q.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test('points at both recovery paths when expired with no grant', () async {
    writeCreds(expiresAtMs: (nowEpoch() - 10) * 1000);
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: MockClient((_) async => http.Response('{}', 401)),
    ).collect();

    expect(q.ok, isFalse);
    expect(q.error, contains('re-run claude'));
    expect(q.error, contains('quotabot login claude'));
  });

  test('preserves throttle metadata without a false expiration diagnosis',
      () async {
    writeCreds(expiresAtMs: (nowEpoch() - 10) * 1000);
    final q = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: MockClient((_) async => http.Response(
            '{}',
            429,
            headers: {'retry-after': '120'},
          )),
    ).collect();

    expect(q.ok, isFalse);
    expect(q.error, 'HTTP 429');
    expect(q.error, isNot(contains('expired')));
    expect(q.account, hostIdentity());
    expect(q.plan, 'max');
    expect(q.pipeHealth, providerPipeHealthThrottled);
    expect(q.httpStatus, 429);
    expect(q.retryAfterSeconds, 120);
  });

  test(
      'skips network calls for long-expired host token with valid refresh token',
      () async {
    final now = nowEpoch();
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': 'stale-host-token',
        'refreshToken': hostRefreshToken,
        'subscriptionType': 'max',
        'expiresAt': (now - 3600) * 1000,
        'refreshTokenExpiresAt': (now + 86400) * 1000,
      },
    }));
    var requests = 0;
    final client = MockClient((_) async {
      requests++;
      return http.Response('{}', 429, headers: {'retry-after': '3600'});
    });

    final single = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: client,
    ).collect();
    final accounts = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: client,
    ).collectAccounts();

    expect(requests, 0);
    for (final q in [single, accounts.single]) {
      expect(q.ok, isFalse);
      expect(
        q.error,
        'token expired (open claude to refresh, or run: quotabot login claude)',
      );
      expect(q.httpStatus, isNull);
      expect(q.account, hostIdentity());
      expect(q.plan, 'max');
    }
  });

  test(
      'skips network calls for long-expired host token without valid refresh token',
      () async {
    final now = nowEpoch();
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': 'stale-host-token',
        'refreshToken': hostRefreshToken,
        'subscriptionType': 'pro',
        'expiresAt': (now - 3600) * 1000,
        'refreshTokenExpiresAt': (now - 60) * 1000,
      },
    }));
    var requests = 0;
    final accounts = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: MockClient((_) async {
        requests++;
        return http.Response('{}', 429);
      }),
    ).collectAccounts();

    expect(requests, 0);
    expect(accounts, hasLength(1));
    expect(accounts.single.ok, isFalse);
    expect(
      accounts.single.error,
      'token expired (re-run claude, or quotabot login claude)',
    );
    expect(accounts.single.plan, 'pro');
  });

  test('uses Claude desktop history when the host token is long expired',
      () async {
    final now = nowEpoch();
    const org = '11111111-1111-1111-1111-111111111111';
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': 'stale-host-token',
        'refreshToken': hostRefreshToken,
        'subscriptionType': 'max',
        'expiresAt': (now - 3600) * 1000,
        'refreshTokenExpiresAt': (now + 86400) * 1000,
        'organizationUuid': org,
      },
    }));
    final history = File('${temp.path}/plan-usage-history.json');
    history.writeAsStringSync(jsonEncode({
      'version': 2,
      'samples': [
        {
          't': (now - 120) * 1000,
          'org': org,
          'u': {'sd': 100, 'xu': 12.5},
        },
      ],
    }));
    var requests = 0;
    final adapter = ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      planUsageHistoryFile: history,
      grantToken: () async => null,
      client: MockClient((_) async {
        requests++;
        return http.Response('{}', 401);
      }),
    );

    final single = await adapter.collect();
    final accounts = await adapter.collectAccounts();

    expect(requests, 0);
    for (final quota in [single, accounts.single]) {
      expect(quota.ok, isTrue);
      expect(quota.source, claudeDesktopPlanUsageSource);
      expect(quota.sourceClass, ProviderSourceClass.thisMachineFallback);
      expect(quota.perMachine, isTrue);
      expect(quota.sourceClassViolation, isNull);
      expect(quota.sourceClass, isNot(ProviderSourceClass.authoritativeLive));
      expect(quota.windows.map((window) => window.label), ['weekly']);
      expect(quota.windows.single.usedPercent, 100);
      expect(quota.windows.single.resetsAt, isNull);
      expect(quota.modelQuotas, isEmpty);
      expect(quota.plan, 'max');
      expect(quota.account, hostIdentity());
      expect(quota.asOf, now - 120);
      expect(quota.details, [
        'Claude desktop usage history',
        'Extra usage 12.5% of credits',
      ]);
    }
  });

  test('carries the last live weekly reset onto desktop history', () async {
    final now = nowEpoch();
    const org = '11111111-1111-1111-1111-111111111111';
    final anchor = now + 3 * 86400;
    saveHistory(
      ProviderQuota(
        provider: ClaudeAdapter.id,
        displayName: 'Claude',
        account: hostIdentity(),
        asOf: now - 3600,
        windows: [
          QuotaWindow(label: 'weekly', usedPercent: 73, resetsAt: anchor),
        ],
      ),
    );
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': 'stale-host-token',
        'refreshToken': hostRefreshToken,
        'subscriptionType': 'max',
        'expiresAt': (now - 3600) * 1000,
        'refreshTokenExpiresAt': (now + 86400) * 1000,
        'organizationUuid': org,
      },
    }));
    final history = File('${temp.path}/plan-usage-history.json');
    history.writeAsStringSync(jsonEncode({
      'version': 2,
      'samples': [
        {
          't': (now - 120) * 1000,
          'org': org,
          'u': {'sd': 100},
        },
      ],
    }));

    final quota = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      planUsageHistoryFile: history,
      grantToken: () async => null,
      client: MockClient((_) async => http.Response('{}', 401)),
    ).collect();

    expect(quota.ok, isTrue);
    expect(quota.sourceClass, ProviderSourceClass.thisMachineFallback);
    expect(quota.perMachine, isTrue);
    expect(quota.sourceClassViolation, isNull);
    expect(quota.windows.single.label, 'weekly');
    expect(quota.windows.single.usedPercent, 100);
    expect(quota.windows.single.resetsAt, anchor);
  });

  test('ignores Claude desktop history for a different organization', () async {
    final now = nowEpoch();
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': 'stale-host-token',
        'refreshToken': hostRefreshToken,
        'subscriptionType': 'max',
        'expiresAt': (now - 3600) * 1000,
        'refreshTokenExpiresAt': (now + 86400) * 1000,
        'organizationUuid': '11111111-1111-1111-1111-111111111111',
      },
    }));
    final history = File('${temp.path}/plan-usage-history.json');
    history.writeAsStringSync(jsonEncode({
      'version': 2,
      'samples': [
        {
          't': (now - 120) * 1000,
          'org': '22222222-2222-2222-2222-222222222222',
          'u': {'sd': 100},
        },
      ],
    }));
    final quota = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      planUsageHistoryFile: history,
      grantToken: () async => null,
      client: MockClient((_) async => http.Response('{}', 401)),
    ).collect();

    expect(quota.ok, isFalse);
    expect(
      quota.error,
      'token expired (open claude to refresh, or run: quotabot login claude)',
    );
  });

  test('desktop history lookup stays inside the test root', () {
    final file = claudeDesktopPlanUsageHistoryFile();
    expect(file.path, contains(temp.path));
    expect(file.path, endsWith('plan-usage-history.json'));

    String joined(List<String> parts) => parts.join(Platform.pathSeparator);
    expect(
      claudeDesktopPlanUsageHistoryFileAt(
        homePath: r'C:\Users\tester',
        appDataPath: r'C:\Users\tester\AppData\Roaming',
        xdgConfigPath: null,
        windows: true,
        macOS: false,
      ).path,
      joined([
        r'C:\Users\tester\AppData\Roaming',
        'Claude',
        'plan-usage-history.json',
      ]),
    );
    expect(
      claudeDesktopPlanUsageHistoryFileAt(
        homePath: '/Users/tester',
        appDataPath: null,
        xdgConfigPath: null,
        windows: false,
        macOS: true,
      ).path,
      joined([
        '/Users/tester',
        'Library',
        'Application Support',
        'Claude',
        'plan-usage-history.json',
      ]),
    );
    expect(
      claudeDesktopPlanUsageHistoryFileAt(
        homePath: '/home/tester',
        appDataPath: null,
        xdgConfigPath: null,
        windows: false,
        macOS: false,
      ).path,
      joined([
        '/home/tester/.config',
        'Claude',
        'plan-usage-history.json',
      ]),
    );
  });

  test(
      'long-expired host token does not hit network when independent grant succeeds',
      () async {
    final now = nowEpoch();
    credentials.writeAsStringSync(jsonEncode({
      'claudeAiOauth': {
        'accessToken': 'stale-host-token',
        'refreshToken': hostRefreshToken,
        'subscriptionType': 'max',
        'expiresAt': (now - 7200) * 1000,
        'refreshTokenExpiresAt': (now + 86400) * 1000,
      },
    }));
    final seenAuth = <String>[];
    final grantIdentity =
        opaqueCredentialIdentity(ClaudeAdapter.id, 'fresh-grant');
    final accounts = await ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantCredential: () async => ClaudeCredential(
        accessToken: 'grant-token',
        identity: grantIdentity,
      ),
      client: MockClient((request) async {
        final auth = request.headers['Authorization']!;
        seenAuth.add(auth);
        if (_isProfileRequest(request)) {
          return http.Response(_profileBody(accountUuid: 'account-live'), 200);
        }
        return http.Response(_usageBody(), 200);
      }),
    ).collectAccounts();

    expect(seenAuth, isNotEmpty);
    expect(seenAuth, everyElement('Bearer grant-token'));
    expect(accounts, hasLength(1));
    expect(accounts.single.ok, isTrue);
    expect(accounts.single.hasWindows, isTrue);
    expect(accounts.single.account, profileIdentity('account-live'));
  });

  test('deferred usage cooldown does not fire outbound profile HTTP requests',
      () async {
    var profileRequests = 0;
    var usageRequests = 0;
    final adapter = ClaudeAdapter(
      readGate: readGate,
      credentialsFile: credentials,
      grantToken: () async => null,
      client: MockClient((request) async {
        if (_isProfileRequest(request)) {
          profileRequests++;
          return http.Response(_profileBody(accountUuid: 'account-429'), 200);
        }
        usageRequests++;
        return http.Response('{}', 429, headers: {'retry-after': '120'});
      }),
    );

    final first = await adapter.collectAccounts();
    expect(first.single.httpStatus, 429);
    expect(usageRequests, 1);
    final profileAfterFirst = profileRequests;

    // Second call during cooldown is deferred: must make 0 new HTTP calls.
    final second = await adapter.collectAccounts();
    expect(second.single.httpStatus, 429);
    expect(usageRequests, 1);
    expect(profileRequests, profileAfterFirst);
  });
}

String _usageBody() => jsonEncode({
      'five_hour': {'utilization': 30, 'resets_at': '2030-01-01T00:00:00Z'},
      'seven_day': {'utilization': 20, 'resets_at': '2030-01-02T00:00:00Z'},
    });

String _currentUsageBody() => jsonEncode({
      'limits': [
        {
          'kind': 'session',
          'group': 'session',
          'percent': 45,
          'resets_at': '2030-01-01T00:00:00Z',
          'scope': null,
          'is_active': true,
        },
        {
          'kind': 'weekly_all',
          'group': 'weekly',
          'percent': 17,
          'resets_at': '2030-01-02T00:00:00Z',
          'scope': null,
          'is_active': false,
        },
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': 26,
          'resets_at': '2030-01-02T00:00:00Z',
          'scope': {
            'model': {'id': null, 'display_name': 'Fable'},
            'surface': null,
          },
          'is_active': false,
        },
      ],
    });

bool _isProfileRequest(http.Request request) =>
    request.url.path.endsWith('/profile');

String _profileBody({
  required String accountUuid,
  String? organizationUuid,
  bool hasMax = false,
  bool hasPro = false,
  String? organizationType,
  String? rateLimitTier,
}) =>
    jsonEncode({
      'account': {
        'uuid': accountUuid,
        'has_claude_max': hasMax,
        'has_claude_pro': hasPro,
      },
      if (organizationUuid != null)
        'organization': {
          'uuid': organizationUuid,
          if (organizationType != null) 'organization_type': organizationType,
          if (rateLimitTier != null) 'rate_limit_tier': rateLimitTier,
        },
    });
