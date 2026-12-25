import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quotabot_collector/adapters/antigravity.dart';
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/auth/google_auth.dart';
import 'package:quotabot_collector/auth/provider_disconnect.dart';
import 'package:quotabot_collector/auth/tokens.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/parsing.dart';
import 'package:quotabot_collector/provider_read_gate.dart';
import 'package:quotabot_collector/util.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'ag_proto_builder.dart';

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('quotabot_antigravity_adapter_');
    setQuotabotDirOverrideForTesting(temp);
  });

  tearDown(() {
    setQuotabotDirOverrideForTesting(null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  AntigravityAccountCandidate candidate(
    String account, {
    String? plan,
    String? ideAccessToken,
    String? localModel,
    String? localNote,
    List<ModelQuota> modelQuotas = const [],
    bool useCliToken = false,
  }) =>
      (
        account: account,
        plan: plan,
        ideAccessToken: ideAccessToken,
        localModel: localModel,
        localNote: localNote,
        modelQuotas: modelQuotas,
        useCliToken: useCliToken,
      );

  test('disconnect blocks all account discovery and live credential work',
      () async {
    var discoveries = 0;
    var tokenReads = 0;
    var liveReads = 0;
    final quotas = await AntigravityAdapter(
      disconnectReader: () => true,
      accountSource: () {
        discoveries++;
        return [
          candidate('first@example.com', ideAccessToken: 'first-host-token'),
          candidate('second@example.com', ideAccessToken: 'second-host-token'),
        ];
      },
      tokenResolver: (_, __) async {
        tokenReads++;
        return 'quotabot-token';
      },
      loadCodeAssist: (_) async {
        liveReads++;
        return <String, dynamic>{};
      },
    ).collectAccounts();

    expect(quotas, hasLength(1));
    expect(
      quotas.single.error,
      providerDisconnectedMessage(AntigravityAdapter.id),
    );
    expect(discoveries, 0);
    expect(tokenReads, 0);
    expect(liveReads, 0);
  });

  List<int> fieldString(String value) {
    final bytes = utf8.encode(value);
    final out = <int>[0x0a];
    var len = bytes.length;
    while (true) {
      final b = len & 0x7f;
      len >>= 7;
      if (len == 0) {
        out.add(b);
        break;
      }
      out.add(b | 0x80);
    }
    out.addAll(bytes);
    return out;
  }

  String localStatus({
    required String email,
    required String plan,
    required String model,
  }) {
    final nested = fieldString(
      '$email $model $plan subscribers get higher rate limits',
    );
    return base64Encode(fieldString(base64Encode(nested)));
  }

  File writeDb(
    String name, {
    String? email,
    String? token,
    String? userStatus,
  }) {
    final file = File('${temp.path}/$name.vscdb');
    final db = sqlite3.open(file.path);
    try {
      db.execute('CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT)');
      if (email != null) {
        db.execute(
          'INSERT INTO ItemTable (key, value) VALUES (?, ?)',
          [
            'antigravityAuthStatus',
            jsonEncode({'email': email}),
          ],
        );
      }
      if (token != null) {
        db.execute(
          'INSERT INTO ItemTable (key, value) VALUES (?, ?)',
          [
            'antigravityUnifiedStateSync.oauthToken',
            base64Encode(utf8.encode('wrapped $token')),
          ],
        );
      }
      if (userStatus != null) {
        db.execute(
          'INSERT INTO ItemTable (key, value) VALUES (?, ?)',
          [
            'antigravityUnifiedStateSync.userStatus',
            userStatus,
          ],
        );
      }
    } finally {
      db.close();
    }
    return file;
  }

  String tokenSuffix(String char) => List.filled(31, char).join();

  Map<String, dynamic> load({
    String? project,
    String? email,
    String tierId = 'PRO',
    String tierName = 'AI Pro',
  }) =>
      {
        if (project != null) 'cloudaicompanionProject': {'id': project},
        if (email != null) 'userEmail': email,
        'allowedTiers': [
          {'id': tierId, 'isDefault': true}
        ],
        'currentTier': {'id': tierId, 'name': tierName},
      };

  Map<String, dynamic> models(double remainingFraction) => {
        'models': {
          'gemini': {
            'quotaInfo': {
              'remainingFraction': remainingFraction,
              'resetTime': DateTime.now()
                  .add(const Duration(hours: 2))
                  .toUtc()
                  .toIso8601String(),
            }
          }
        }
      };

  Map<String, dynamic> summary(double remainingFraction) => {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini-weekly',
                'displayName': 'Weekly Limit Remaining',
                'window': 'weekly',
                'remainingFraction': remainingFraction,
                'resetTime': DateTime.now()
                    .add(const Duration(days: 3))
                    .toUtc()
                    .toIso8601String(),
              },
              {
                'bucketId': 'gemini-5h',
                'displayName': 'Five Hour Limit Remaining',
                'window': '5h',
                'remainingFraction': remainingFraction,
                'resetTime': DateTime.now()
                    .add(const Duration(hours: 2))
                    .toUtc()
                    .toIso8601String(),
              },
            ],
          },
        ],
      };

  test('collectAccounts reads every active account in order', () async {
    final tokenCalls = <String>[];
    final loadTokens = <String>[];
    final onboardCalls = <String>[];
    final fetchCalls = <String>[];

    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('a@example.com'),
        candidate('b@example.com', ideAccessToken: 'ide-b'),
        candidate('c@example.com', ideAccessToken: 'ide-c'),
      ],
      tokenResolver: (account, allowDefault) async {
        tokenCalls.add('$account:$allowDefault');
        if (account == 'b@example.com') return 'grant-b';
        return allowDefault ? 'default-token' : null;
      },
      // The first account uses the default grant; its email resolves to that
      // account, so the cross-check confirms it (rather than failing closed).
      emailResolver: (access, _, __) async =>
          access == 'default-token' ? 'a@example.com' : null,
      loadCodeAssist: (access) async {
        loadTokens.add(access);
        return load(project: 'load-$access');
      },
      onboardUser: (access, tier) async {
        onboardCalls.add('$access:$tier');
        return 'onboard-$access';
      },
      fetchModels: (access, project) async {
        fetchCalls.add('$access:$project');
        return models(access == 'ide-c' ? 0.25 : 0.75);
      },
    ).collectAccounts();

    expect(q.map((p) => p.account).toList(), [
      'a@example.com',
      'b@example.com',
      'c@example.com',
    ]);
    expect(q.map((p) => p.windows.single.usedPercent).toList(), [25, 25, 75]);
    expect(q.every((p) => !p.perMachine), isTrue);
    expect(
      q.every((p) => p.sourceClass == ProviderSourceClass.authoritativeLive),
      isTrue,
    );
    expect(
      tokenCalls,
      unorderedEquals([
        // The first account tries its own grant, then the default fallback.
        'a@example.com:false',
        'a@example.com:true',
        'b@example.com:false',
        'c@example.com:false',
      ]),
    );
    expect(
      loadTokens,
      unorderedEquals(['default-token', 'grant-b', 'ide-c']),
    );
    expect(onboardCalls, isEmpty);
    expect(
      fetchCalls,
      unorderedEquals([
        'default-token:load-default-token',
        'grant-b:load-grant-b',
        'ide-c:load-ide-c',
      ]),
    );
  });

  test('collectAccounts overlaps live reads for several accounts', () async {
    final started = <String>[];
    final release = Completer<void>();
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('a@example.com', ideAccessToken: 'ide-a'),
        candidate('b@example.com', ideAccessToken: 'ide-b'),
      ],
      tokenResolver: (_, __) async => null,
      loadCodeAssist: (access) async {
        started.add(access);
        if (started.length == 2) release.complete();
        await release.future;
        return load(project: 'load-$access');
      },
      fetchModels: (access, project) async => models(0.4),
    ).collectAccounts();

    expect(q.map((p) => p.account).toList(), [
      'a@example.com',
      'b@example.com',
    ]);
    expect(q.map((p) => p.windows.single.usedPercent).toList(), [60, 60]);
  });

  test(
      'a default grant with an unverifiable email fails closed, not mislabeled',
      () async {
    // The first account has no own grant, so it borrows the (not owner-stamped)
    // default grant, which may belong to a different account. When the email
    // cannot be resolved to confirm ownership, quotabot must not show that
    // token's quota under this account's label.
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('a@example.com')],
      tokenResolver: (account, allowDefault) async =>
          allowDefault ? 'default-token' : null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(project: 'p'),
      onboardUser: (_, __) async => 'proj',
      fetchModels: (_, __) async => models(0.5),
    ).collectAccounts();

    final a = q.single;
    expect(a.account, 'a@example.com');
    expect(a.windows, isEmpty, reason: 'unverified default grant is not shown');
    expect(a.error, contains('could not verify'));
  });

  test('an account-specific grant is shown without an email cross-check',
      () async {
    // The token stored for this account is this account's by construction, so a
    // failed email lookup must not hide it (no false fail-closed).
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('a@example.com')],
      tokenResolver: (account, _) async =>
          account == 'a@example.com' ? 'own-grant' : null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(project: 'p'),
      onboardUser: (_, __) async => 'proj',
      fetchModels: (_, __) async => models(0.5),
    ).collectAccounts();

    expect(q.single.account, 'a@example.com');
    expect(q.single.windows.single.usedPercent, 50);
  });

  test('injected empty account discovery is fail-soft', () async {
    final q = await AntigravityAdapter(
      activeAccountSource: () => null,
      dbPathSource: () => const [],
      hasGeminiCreds: () => false,
    ).collectAccounts();

    expect(q.single.error, 'Antigravity not installed');
  });

  test('agy CLI discovery is not doubled by a matching Connect grant',
      () async {
    final q = await AntigravityAdapter(
      activeAccountSource: () => null,
      dbPathSource: () => const [],
      hasGeminiCreds: () => true,
      storedGrantAccounts: () => ['agy@example.com'],
      tokenResolver: (_, allowDefault) async =>
          allowDefault ? 'cli-or-grant' : null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(email: 'agy@example.com'),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.2),
    ).collectAccounts();

    expect(q, hasLength(1));
    expect(q.single.account, 'agy@example.com');
  });

  test('stored Connect grants are discovered without IDE or agy files',
      () async {
    final q = await AntigravityAdapter(
      activeAccountSource: () => null,
      dbPathSource: () => const [],
      hasGeminiCreds: () => false,
      storedGrantAccounts: () => ['agy@example.com'],
      tokenResolver: (account, _) async =>
          account == 'agy@example.com' ? 'grant-token' : null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(email: 'agy@example.com'),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.2),
    ).collectAccounts();

    expect(q.single.account, 'agy@example.com');
    expect(q.single.windows, isNotEmpty);
    expect(q.single.error, isNull);
  });

  test('installed agy without a signed-in account asks to sign in', () async {
    final q = await AntigravityAdapter(
      activeAccountSource: () => null,
      dbPathSource: () => const [],
      hasGeminiCreds: () => false,
      looksInstalled: () => true,
    ).collectAccounts();

    expect(q.single.error, AntigravityAdapter.installedUnsignedInError);
  });

  test('stored Antigravity grants are resolved by account and default scope',
      () async {
    TokenStore.clear(GoogleAuth.provider);
    TokenStore.clearAccounts(GoogleAuth.provider);
    addTearDown(() {
      TokenStore.clear(GoogleAuth.provider);
      TokenStore.clearAccounts(GoogleAuth.provider);
    });
    final expiry = nowEpoch() + 3600;
    TokenStore.save(
      GoogleAuth.provider,
      Tokens(accessToken: 'default-token', expiresAt: expiry),
    );
    TokenStore.save(
      GoogleAuth.provider,
      Tokens(accessToken: 'work-token', expiresAt: expiry),
      account: 'work-grant@example.com',
    );
    final loaded = <String>[];

    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('primary-grant@example.com'),
        candidate('work-grant@example.com'),
        candidate('missing-grant@example.com'),
      ],
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (access) async {
        loaded.add(access);
        return load();
      },
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.7),
    ).collectAccounts();

    expect(loaded, unorderedEquals(['default-token', 'work-token']));
    expect(q.last.account, 'missing-grant@example.com');
    expect(q.last.error, contains('quotabot login antigravity'));
  });

  test('discovers active CLI and every profile database account', () async {
    final workDb = writeDb(
      'work',
      email: 'work@example.com',
      token: 'ya29.${tokenSuffix('A')}',
    );
    final homeDb = writeDb(
      'home',
      email: 'home@example.com',
      token: 'ya29.${tokenSuffix('B')}',
    );
    final tokenCalls = <String>[];

    final q = await AntigravityAdapter(
      dbPathSource: () => [workDb.path, homeDb.path],
      activeAccountSource: () => 'active@example.com',
      hasGeminiCreds: () => false,
      tokenResolver: (account, allowDefault) async {
        tokenCalls.add('$account:$allowDefault');
        return 'grant-$account';
      },
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.7),
    ).collectAccounts();

    expect(q.map((p) => p.account).toList(), [
      'active@example.com',
      'work@example.com',
      'home@example.com',
    ]);
    expect(
      tokenCalls,
      unorderedEquals([
        'active@example.com:false',
        'work@example.com:false',
        'home@example.com:false',
      ]),
    );
  });

  test('active CLI account is not replaced by a default grant', () async {
    final loaded = <String>[];

    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate(
          'active-cli@example.com',
          ideAccessToken: 'cli-session-token',
          useCliToken: true,
        ),
      ],
      tokenResolver: (_, allowDefault) async =>
          allowDefault ? 'wrong-default-grant' : null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (access) async {
        loaded.add(access);
        return load();
      },
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.7),
    ).collectAccounts();

    expect(loaded, ['cli-session-token']);
    expect(q.single.account, 'active-cli@example.com');
    expect(q.single.windows.single.usedPercent, closeTo(30, 0.001));
  });

  test('discovers Antigravity IDE local status without authStatus', () async {
    final db = writeDb(
      'antigravity-ide',
      userStatus: localStatus(
        email: 'blisspixel@gmail.com',
        plan: 'Google AI Pro',
        model: 'Gemini 3.1 Pro (High)',
      ),
    );

    final q = await AntigravityAdapter(
      dbPathSource: () => [db.path],
      activeAccountSource: () => null,
      hasGeminiCreds: () => false,
      tokenResolver: (_, __) async => null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(),
    ).collectAccounts();

    expect(q.single.account, 'blisspixel@gmail.com');
    expect(q.single.plan, 'Google AI Pro');
    expect(q.single.status, 'Gemini 3.1 Pro (High)');
    expect(q.single.details,
        contains('Local Antigravity status reports higher rate limits'));
    expect(
      q.single.error,
      'no live quota (this machine only) - run: quotabot login antigravity (then sign in with this account)',
    );
    expect(q.single.perMachine, isTrue);
    expect(q.single.sourceClass, ProviderSourceClass.thisMachineFallback);
  });

  test('explicit local status is not overwritten by a mismatched token',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate(
          'blisspixel@gmail.com',
          plan: 'Google AI Pro',
          localModel: 'Gemini 3.1 Pro (High)',
        ),
      ],
      tokenResolver: (_, allowDefault) async =>
          allowDefault ? 'stale-default-token' : null,
      emailResolver: (_, __, ___) async => 'other@example.com',
      loadCodeAssist: (_) async => load(),
    ).collectAccounts();

    expect(q.single.account, 'blisspixel@gmail.com');
    expect(q.single.plan, 'Google AI Pro');
    expect(q.single.status, 'Gemini 3.1 Pro (High)');
    expect(
      q.single.error,
      'local Antigravity status found (this machine only); live quota token is signed in to another account',
    );
    expect(q.single.windows, isEmpty);
    expect(q.single.perMachine, isTrue);
  });

  test('discovery keeps a default database account when no email exists',
      () async {
    final db = writeDb('default', token: 'ya29.${tokenSuffix('C')}');

    final q = await AntigravityAdapter(
      dbPathSource: () => [db.path],
      activeAccountSource: () => null,
      hasGeminiCreds: () => false,
      tokenResolver: (_, __) async => null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(email: 'from-db-token@example.com'),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.65),
    ).collectAccounts();

    expect(q.single.account, 'from-db-token@example.com');
    expect(q.single.windows.single.usedPercent, closeTo(35, 0.001));
  });

  test('discovery falls back to a default CLI account with only credentials',
      () async {
    final q = await AntigravityAdapter(
      dbPathSource: () => const [],
      activeAccountSource: () => null,
      hasGeminiCreds: () => true,
      tokenResolver: (_, allowDefault) async =>
          allowDefault ? 'default-grant' : null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(email: 'default@example.com'),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.55),
    ).collectAccounts();

    expect(q.single.account, 'default@example.com');
    expect(q.single.windows.single.usedPercent, closeTo(45, 0.001));
  });

  test('default Cloud Code flow posts load, onboard, and model requests',
      () async {
    final methods = <String>[];
    final projects = <String?>[];
    final client = MockClient((req) async {
      expect(req.headers['Authorization'], 'Bearer api-token');
      expect(req.headers['Content-Type'], 'application/json');
      expect(req.headers['User-Agent'], 'antigravity');
      final method = req.url.toString().split(':').last;
      methods.add(method);
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      switch (method) {
        case 'loadCodeAssist':
          expect(body['metadata'], isA<Map<String, dynamic>>());
          return http.Response(jsonEncode(load()), 200);
        case 'onboardUser':
          expect(body['tierId'], 'PRO');
          return http.Response(
            jsonEncode({
              'done': true,
              'response': {
                'cloudaicompanionProject': {'id': 'project-api'}
              },
            }),
            200,
          );
        case 'retrieveUserQuotaSummary':
          projects.add(body['project']?.toString());
          expect(req.url.host, 'daily-cloudcode-pa.googleapis.com');
          return http.Response(jsonEncode(summary(0.4)), 200);
        case 'fetchAvailableModels':
          expect(req.url.host, 'daily-cloudcode-pa.googleapis.com');
          return http.Response(jsonEncode(models(0.4)), 200);
      }
      return http.Response('bad method', 404);
    });

    final q = await AntigravityAdapter(
      accountSource: () => [candidate('api@example.com')],
      tokenResolver: (_, __) async => 'api-token',
      emailResolver: (_, __, ___) async => null,
      client: client,
    ).collectAccounts();

    expect(methods, [
      'loadCodeAssist',
      'onboardUser',
      'retrieveUserQuotaSummary',
      'fetchAvailableModels',
    ]);
    expect(projects, ['project-api']);
    expect(q.single.windows.map((w) => w.label), ['5h', 'weekly']);
    expect(q.single.windows.first.usedPercent, 60);
  });

  test('Cloud Code request timeout stays bounded and visible', () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('slow@example.com')],
      tokenResolver: (_, __) async => 'slow-token',
      emailResolver: (_, __, ___) async => null,
      client: MockClient((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return http.Response(jsonEncode(load(project: 'project')), 200);
      }),
      requestTimeout: const Duration(milliseconds: 1),
    ).collectAccounts();

    expect(q.single.ok, isFalse);
    expect(q.single.error, 'Antigravity loadCodeAssist request timed out');
    expect(q.single.pipeHealth, providerPipeHealthThrottled);
  });

  test('Cloud Code transport failure preserves stage without raw detail',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('offline@example.com')],
      tokenResolver: (_, __) async => 'offline-token',
      emailResolver: (_, __, ___) async => null,
      client: MockClient(
        (_) async => throw http.ClientException('private network detail'),
      ),
    ).collectAccounts();

    expect(q.single.ok, isFalse);
    expect(q.single.error, 'Antigravity loadCodeAssist request failed');
    expect(q.single.error, isNot(contains('private network detail')));
    expect(q.single.pipeHealth, isNull);
    expect(q.single.httpStatus, isNull);
  });

  test('Cloud Code rate limit preserves stage status and retry delay',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('limited@example.com')],
      tokenResolver: (_, __) async => 'limited-token',
      emailResolver: (_, __, ___) async => null,
      client: MockClient(
        (_) async => http.Response(
          'private provider response',
          429,
          headers: {'retry-after': '120'},
        ),
      ),
    ).collectAccounts();

    expect(q.single.ok, isFalse);
    expect(
      q.single.error,
      'Antigravity loadCodeAssist request returned HTTP 429',
    );
    expect(q.single.error, isNot(contains('private provider response')));
    expect(q.single.pipeHealth, providerPipeHealthThrottled);
    expect(q.single.httpStatus, 429);
    expect(q.single.retryAfterSeconds, 120);

    final decoded = ProviderQuota.fromJson(q.single.toJson());
    expect(decoded.httpStatus, 429);
    expect(decoded.retryAfterSeconds, 120);
  });

  test('Cloud Code server failure preserves the quota-summary stage', () async {
    final methods = <String>[];
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('busy@example.com')],
      tokenResolver: (_, __) async => 'busy-token',
      emailResolver: (_, __, ___) async => null,
      client: MockClient((request) async {
        final method = request.url.toString().split(':').last;
        methods.add(method);
        if (method == 'loadCodeAssist') {
          return http.Response(jsonEncode(load(project: 'existing')), 200);
        }
        return http.Response(
          'internal deployment detail',
          503,
          headers: {'retry-after': '45'},
        );
      }),
    ).collectAccounts();

    expect(methods, ['loadCodeAssist', 'retrieveUserQuotaSummary']);
    expect(q.single.ok, isFalse);
    expect(
      q.single.error,
      'Antigravity retrieveUserQuotaSummary request returned HTTP 503',
    );
    expect(q.single.error, isNot(contains('internal deployment detail')));
    expect(q.single.pipeHealth, providerPipeHealthDegraded);
    expect(q.single.httpStatus, 503);
    expect(q.single.retryAfterSeconds, 45);
  });

  test('Cloud Code onboarding failure preserves the onboarding stage',
      () async {
    final methods = <String>[];
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('onboarding@example.com')],
      tokenResolver: (_, __) async => 'onboarding-token',
      emailResolver: (_, __, ___) async => null,
      client: MockClient((request) async {
        final method = request.url.toString().split(':').last;
        methods.add(method);
        if (method == 'loadCodeAssist') {
          return http.Response(jsonEncode(load()), 200);
        }
        return http.Response(
          'private onboarding response',
          429,
          headers: {'retry-after': '30'},
        );
      }),
    ).collectAccounts();

    expect(methods, ['loadCodeAssist', 'onboardUser']);
    expect(q.single.ok, isFalse);
    expect(
      q.single.error,
      'Antigravity onboardUser request returned HTTP 429',
    );
    expect(q.single.error, isNot(contains('private onboarding response')));
    expect(q.single.pipeHealth, providerPipeHealthThrottled);
    expect(q.single.httpStatus, 429);
    expect(q.single.retryAfterSeconds, 30);
  });

  test('a missing project does not query the empty quota summary', () async {
    final methods = <String>[];
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('unprovisioned@example.com')],
      tokenResolver: (_, __) async => 'unprovisioned-token',
      emailResolver: (_, __, ___) async => null,
      client: MockClient((request) async {
        final method = request.url.toString().split(':').last;
        methods.add(method);
        if (method == 'loadCodeAssist') {
          return http.Response(jsonEncode(load()), 200);
        }
        if (method == 'onboardUser') {
          return http.Response(
            jsonEncode({'done': true, 'response': <String, Object?>{}}),
            200,
          );
        }
        return http.Response(
          jsonEncode(summary(1)),
          200,
        );
      }),
    ).collectAccounts();

    expect(methods, ['loadCodeAssist', 'onboardUser']);
    expect(q.single.ok, isTrue);
    expect(q.single.windows, isEmpty);
    expect(q.single.error, contains('onboarded project'));
  });

  test('onboarding picks the first tier when none is marked default', () async {
    final tiers = <String?>[];

    final q = await AntigravityAdapter(
      accountSource: () => [candidate('tier@example.com')],
      tokenResolver: (_, __) async => 'tier-token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => {
        'allowedTiers': [
          {'id': 'FIRST'}
        ],
        'currentTier': {'id': 'CURRENT', 'name': 'AI Pro'},
      },
      onboardUser: (_, tier) async {
        tiers.add(tier);
        return 'project';
      },
      fetchModels: (_, __) async => models(0.8),
    ).collectAccounts();

    expect(tiers, ['FIRST']);
    expect(q.single.windows.single.usedPercent, closeTo(20, 0.001));
  });

  test('Cloud Code auth failure keeps local fallback and bounded evidence',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('api-fail@example.com')],
      tokenResolver: (_, __) async => 'api-token',
      emailResolver: (_, __, ___) async => null,
      client: MockClient((_) async => http.Response('denied', 403)),
    ).collectAccounts();

    expect(q.single.account, 'api-fail@example.com');
    expect(q.single.ok, isTrue);
    expect(q.single.windows, isEmpty);
    expect(
      q.single.error,
      startsWith('Antigravity loadCodeAssist request returned HTTP 403'),
    );
    expect(q.single.error, contains('quotabot login antigravity'));
    expect(q.single.error, isNot(contains('denied')));
    expect(q.single.httpStatus, 403);
    expect(q.single.pipeHealth, isNull);
  });

  test('connected account with no model quota gets an honest note', () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('empty-models@example.com')],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => {'models': <String, Object?>{}},
    ).collectAccounts();

    expect(q.single.ok, isTrue);
    expect(q.single.windows, isEmpty);
    expect(q.single.error,
        'connected (this machine only); Antigravity is not returning live quota here yet');
    expect(q.single.perMachine, isTrue);
  });

  test('a non-metered helper row does not hide the live window', () async {
    // The endpoint always lists non-metered helpers (tab-completion, chat) that
    // carry no quota block. They must be skipped, not treated as a broken table
    // that discards every real metered window next to them.
    final reset =
        DateTime.now().add(const Duration(hours: 2)).toUtc().toIso8601String();
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate(
          'partial@example.com',
          localModel: 'Gemini 3.5 Flash',
          modelQuotas: const [
            ModelQuota(model: 'Gemini 3.5 Flash', usedPercent: 60)
          ],
        ),
      ],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => {
        'models': {
          'Gemini 3.5 Flash (Medium)': {
            'quotaInfo': {
              'remainingFraction': 0.9,
              'resetTime': reset,
            },
          },
          // A real non-metered helper: a quota block with a full remaining
          // fraction and no reset window (the tab-completion and chat rows).
          'tab_flash_lite_preview': {
            'quotaInfo': {'remainingFraction': 1},
          },
        },
      },
    ).collectAccounts();

    // The helper is skipped; the metered Medium row (10% used) still yields the
    // live weekly window, which is authoritative over the local machine cache.
    expect(q.single.windows.single.usedPercent, closeTo(10, 0.001));
    expect(q.single.error, isNot(contains('not exposed')));
  });

  test('collect returns the first account snapshot', () async {
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('primary@example.com', ideAccessToken: 'token-primary'),
        candidate('other@example.com', ideAccessToken: 'token-other'),
      ],
      tokenResolver: (_, __) async => null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.9),
    ).collect();

    expect(q.account, 'primary@example.com');
    expect(q.windows.single.usedPercent, closeTo(10, 0.001));
  });

  test('account failures do not hide later account snapshots', () async {
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('signed-out@example.com'),
        candidate('live@example.com', ideAccessToken: 'live-token'),
      ],
      tokenResolver: (_, __) async => null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (access) async => access == 'live-token' ? load() : null,
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.6),
    ).collectAccounts();

    expect(q, hasLength(2));
    expect(q.first.account, 'signed-out@example.com');
    expect(q.first.ok, isTrue);
    expect(q.first.windows, isEmpty);
    expect(q.first.error, contains('quotabot login antigravity'));
    expect(q.last.account, 'live@example.com');
    expect(q.last.windows.single.usedPercent, 40);
  });

  test('duplicate account candidates are merged without duplicate cards',
      () async {
    final loaded = <String>[];

    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('dup@example.com', plan: 'Pro'),
        candidate('dup@example.com', ideAccessToken: 'ide-token'),
      ],
      tokenResolver: (_, __) async => null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (access) async {
        loaded.add(access);
        return load();
      },
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.5),
    ).collectAccounts();

    expect(q, hasLength(1));
    expect(q.single.account, 'dup@example.com');
    expect(q.single.plan, 'Pro');
    expect(loaded, ['ide-token']);
  });

  test('load response can identify a default account', () async {
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('default', ideAccessToken: 'token'),
      ],
      tokenResolver: (_, __) async => null,
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(email: 'resolved@example.com'),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.8),
    ).collectAccounts();

    expect(q.single.account, 'resolved@example.com');
  });

  test('per-model quota is read from local state even when offline', () async {
    final db = writeDb(
      'ide-models',
      email: 'me@example.com',
      userStatus: agUserStatusValue([
        agModelEntry('Gemini 3.5 Flash (Medium)',
            remaining: 0.985, reset: 1782098301, category: 'Fast'),
        agModelEntry('Gemini 3.5 Flash (High)',
            remaining: 0.985, reset: 1782098301),
        agModelEntry('Claude Opus 4.6 (Thinking)',
            remaining: 1.0, reset: 1782098733),
      ]),
    );

    final q = await AntigravityAdapter(
      dbPathSource: () => [db.path],
      activeAccountSource: () => null,
      hasGeminiCreds: () => false,
      tokenResolver: (_, __) async => null, // no live quota: offline path
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => null,
    ).collectAccounts();

    expect(q.single.account, 'me@example.com');
    // Offline for live quota, yet the per-model table is present from local
    // state (network-free), rolled up to base models.
    expect(q.single.error, contains('quotabot login antigravity'));
    expect(
      q.single.modelQuotas.map((m) => m.model),
      ['Gemini 3.5 Flash', 'Claude Opus 4.6'],
    );
    expect(q.single.modelQuotas.first.usedPercent, closeTo(1.5, 1e-9));
    expect(q.single.modelQuotas.first.category, 'Fast');
    expect(q.single.perMachine, isTrue);
  });

  test('a live read overrides the stale local per-model cache', () async {
    // The account was used on another machine, so this machine's local cache is
    // stale (shows 0% used). The authoritative live read must win.
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('me@example.com', modelQuotas: const [
          ModelQuota(model: 'Gemini 3.5 Flash', usedPercent: 0),
        ]),
      ],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.4), // live: 60% used
    ).collectAccounts();

    expect(q.single.modelQuotas.single.model, 'gemini');
    expect(q.single.modelQuotas.single.usedPercent, closeTo(60, 1e-9));
    expect(q.single.perMachine, isFalse);
    expect(q.single.sourceClass, ProviderSourceClass.authoritativeLive);
  });

  test('a live read does not merge this-machine local cache', () async {
    final q = await AntigravityAdapter(
      accountSource: () => [
        candidate('me@example.com', modelQuotas: const [
          ModelQuota(model: 'gemini', usedPercent: 90),
        ]),
      ],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(),
      onboardUser: (_, __) async => 'project',
      fetchModels: (_, __) async => models(0.4), // live: 60% used
    ).collectAccounts();

    expect(q.single.modelQuotas.single.model, 'gemini');
    expect(q.single.modelQuotas.single.usedPercent, closeTo(60, 1e-9));
    expect(q.single.windows.single.usedPercent, closeTo(60, 1e-9));
    expect(q.single.perMachine, isFalse);
  });

  test('quota summary beats a full remainingFraction model table', () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('agy@example.com')],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(project: 'p'),
      fetchModels: (_, __) async => models(1),
      fetchQuotaSummary: (_, __) async => summary(0.44),
    ).collectAccounts();

    expect(q.single.windows.map((w) => w.label), ['5h', 'weekly']);
    expect(q.single.windows.first.usedPercent, closeTo(56, 0.01));
    expect(q.single.windows.last.usedPercent, closeTo(56, 0.01));
    expect(q.single.perMachine, isFalse);
  });

  test('a malformed quota summary does not fall back to a full model table',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('agy@example.com')],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(project: 'p'),
      fetchModels: (_, __) async => models(1),
      fetchQuotaSummary: (_, __) async => {
        'groups': 'not-a-list',
      },
    ).collectAccounts();

    expect(q.single.windows, isEmpty);
    expect(q.single.error, contains('unreadable'));
    expect(q.single.perMachine, isTrue);
  });

  test('paidTier is the plan name when Code Assist reports free-tier',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('agy@example.com')],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => {
        'cloudaicompanionProject': {'id': 'p'},
        'currentTier': {'id': 'free-tier', 'name': 'Antigravity'},
        'paidTier': {'id': 'g1-pro-tier', 'name': 'Google AI Pro'},
      },
      fetchModels: (_, __) async => models(0.5),
      fetchQuotaSummary: (_, __) async => summary(0.5),
    ).collectAccounts();

    expect(q.single.plan, 'Google AI Pro');
  });

  test('empty or throwing account sources fail softly', () async {
    final empty = await AntigravityAdapter(
      accountSource: () => const [],
    ).collectAccounts();
    expect(empty.single.ok, isFalse);
    expect(empty.single.error, 'Antigravity not installed');

    final thrown = await AntigravityAdapter(
      accountSource: () => throw StateError('boom'),
    ).collectAccounts();
    expect(thrown.single.ok, isFalse);
    expect(thrown.single.error, 'unable to read Antigravity state');
  });

  test('untouched no-reset summary falls back to agy usage --json when present',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('agy@example.com')],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(project: 'p'),
      fetchModels: (_, __) async => models(0.8),
      fetchQuotaSummary: (_, __) async => {
        'groups': [
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'bucketId': '3p-weekly',
                'window': 'weekly',
                'remainingFraction': 1,
              },
            ],
          },
        ],
      },
      fetchAgyUsage: () async => summary(0.78),
    ).collectAccounts();

    expect(q.single.ok, isTrue);
    expect(q.single.source, 'agy_usage_cli');
    expect(q.single.perMachine, isFalse);
    expect(q.single.windows.map((w) => w.label), ['5h', 'weekly']);
    expect(q.single.windows.first.usedPercent, closeTo(22, 0.01));
  });

  test('untouched no-reset summary falls back to live model table without agy',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('agy@example.com')],
      tokenResolver: (_, __) async => 'token',
      emailResolver: (_, __, ___) async => null,
      loadCodeAssist: (_) async => load(project: 'p'),
      fetchModels: (_, __) async => models(0.8),
      fetchQuotaSummary: (_, __) async => {
        'groups': [
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'bucketId': '3p-weekly',
                'window': 'weekly',
                'remainingFraction': 1,
              },
            ],
          },
        ],
      },
    ).collectAccounts();

    expect(q.single.ok, isTrue);
    expect(q.single.perMachine, isFalse);
    expect(q.single.windows.single.usedPercent, closeTo(20, 0.01));
  });

  test('agy usage --json supplies live quota when Cloud Code load is absent',
      () async {
    final q = await AntigravityAdapter(
      accountSource: () => [candidate('agy@example.com', useCliToken: true)],
      tokenResolver: (_, __) async => null,
      loadCodeAssist: (_) async => null,
      fetchAgyUsage: () async => summary(0.65),
    ).collectAccounts();

    expect(q.single.ok, isTrue);
    expect(q.single.source, 'agy_usage_cli');
    expect(q.single.perMachine, isFalse);
    expect(q.single.windows.map((w) => w.label), ['5h', 'weekly']);
    expect(q.single.windows.first.usedPercent, closeTo(35, 0.01));
  });

  group('a spent pool omitted from the quota summary', () {
    String inHours(int hours) =>
        DateTime.now().add(Duration(hours: hours)).toUtc().toIso8601String();
    final geminiReset = inHours(48);
    Map<String, dynamic> openClaudeSummary() => {
          'groups': [
            {
              'displayName': 'Claude and GPT models',
              'buckets': [
                {
                  'bucketId': '3p-weekly',
                  'window': 'weekly',
                  'remainingFraction': 0.77,
                  'resetTime': inHours(150),
                },
                {
                  'bucketId': '3p-5h',
                  'window': '5h',
                  'remainingFraction': 0.53,
                  'resetTime': inHours(4),
                },
              ],
            },
          ],
        };
    // Proto3 JSON drops the zero remainingFraction of the spent Gemini rows.
    Map<String, dynamic> spentGeminiModels() => {
          'models': {
            'gemini-3-flash': {
              'quotaInfo': {'resetTime': geminiReset},
            },
            'claude-opus-5-5-medium': {
              'quotaInfo': {'remainingFraction': 1, 'resetTime': inHours(4)},
            },
          },
        };

    test('prefers agy usage, which keeps the spent group', () async {
      final q = await AntigravityAdapter(
        accountSource: () => [candidate('agy@example.com')],
        tokenResolver: (_, __) async => 'token',
        emailResolver: (_, __, ___) async => null,
        loadCodeAssist: (_) async => load(project: 'p'),
        fetchModels: (_, __) async => spentGeminiModels(),
        fetchQuotaSummary: (_, __) async => openClaudeSummary(),
        fetchAgyUsage: () async => {
          'groups': [
            ...openClaudeSummary()['groups'] as List,
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'bucketId': 'gemini-weekly',
                  'window': 'weekly',
                  'remainingFraction': 0,
                  'resetTime': geminiReset,
                },
                {
                  'bucketId': 'gemini-5h',
                  'window': '5h',
                  'disabled': true,
                  'remainingFraction': 1,
                },
              ],
            },
          ],
        },
      ).collectAccounts();

      expect(q.single.ok, isTrue);
      expect(q.single.source, 'agy_usage_cli');
      expect(q.single.windows.map((w) => w.label), ['5h', 'weekly']);
      expect(q.single.windows.last.usedPercent, closeTo(100, 0.01));
      expect(
        q.single.modelQuotas.map((m) => '${m.model} ${m.windowLabel}'),
        containsAll(['Gemini Models weekly', 'Claude and GPT models 5h']),
      );
    });

    test('keeps both resets when Claude is also spent and agy omits Gemini',
        () async {
      final summary = openClaudeSummary();
      final buckets = summary['groups'][0]['buckets'];
      buckets[1].remove('remainingFraction');
      final models = spentGeminiModels();
      models['models']['claude-opus-5-5-medium']['quotaInfo']
          .remove('remainingFraction');
      final q = await AntigravityAdapter(
        accountSource: () => [candidate('agy@example.com')],
        tokenResolver: (_, __) async => 'token',
        emailResolver: (_, __, ___) async => null,
        loadCodeAssist: (_) async => load(project: 'p'),
        fetchModels: (_, __) async => models,
        fetchQuotaSummary: (_, __) async => summary,
        fetchAgyUsage: () async => summary,
      ).collectAccounts();
      expect(q.single.windows.map((w) => w.usedPercent), [100, 100]);
      expect(q.single.modelQuotas.last.model, 'Gemini Models');
      expect(q.single.modelQuotas.last.resetsAt,
          DateTime.parse(geminiReset).millisecondsSinceEpoch ~/ 1000);
    });

    test('restores the pool from the model table without agy', () async {
      final q = await AntigravityAdapter(
        accountSource: () => [candidate('agy@example.com')],
        tokenResolver: (_, __) async => 'token',
        emailResolver: (_, __, ___) async => null,
        loadCodeAssist: (_) async => load(project: 'p'),
        fetchModels: (_, __) async => spentGeminiModels(),
        fetchQuotaSummary: (_, __) async => openClaudeSummary(),
        fetchAgyUsage: () async => null,
      ).collectAccounts();

      expect(q.single.ok, isTrue);
      expect(q.single.source, isNull);
      expect(q.single.perMachine, isFalse);
      expect(q.single.windows.map((w) => w.label), ['5h', 'weekly']);
      expect(q.single.windows.first.usedPercent, closeTo(47, 0.01));
      expect(q.single.windows.last.usedPercent, closeTo(100, 0.01));
      expect(
        q.single.modelQuotas.map((m) => '${m.model} ${m.windowLabel}'),
        ['Claude and GPT models 5h', 'Gemini Models weekly'],
      );
      expect(
        q.single.details,
        contains('Gemini Models is spent per the model table; '
            'the quota summary omitted it'),
      );
    });

    test('restores an omitted open Gemini pool beside spent Claude', () async {
      final claudeReset = inHours(72);
      final gemini5hReset = inHours(2);
      final spentClaudeSummary = {
        'groups': [
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'bucketId': '3p-weekly',
                'window': 'weekly',
                'remainingFraction': 0,
                'resetTime': claudeReset,
              },
            ],
          },
        ],
      };
      final openGeminiModels = {
        'models': {
          'gemini-3.8-flash-tiered': {
            'quotaInfo': {
              'remainingFraction': 0.52,
              'resetTime': gemini5hReset,
            },
          },
          'claude-opus-5-5-low': {
            'quotaInfo': {'remainingFraction': 1, 'resetTime': inHours(4)},
          },
        },
      };

      final withAgy = await AntigravityAdapter(
        accountSource: () => [candidate('agy@example.com')],
        tokenResolver: (_, __) async => 'token',
        emailResolver: (_, __, ___) async => null,
        loadCodeAssist: (_) async => load(project: 'p'),
        fetchModels: (_, __) async => openGeminiModels,
        fetchQuotaSummary: (_, __) async => spentClaudeSummary,
        fetchAgyUsage: () async => {
          'groups': [
            ...spentClaudeSummary['groups'] as List,
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'bucketId': 'gemini-weekly',
                  'window': 'weekly',
                  'remainingFraction': 0.58,
                  'resetTime': inHours(120),
                },
                {
                  'bucketId': 'gemini-5h',
                  'window': '5h',
                  'remainingFraction': 0.51,
                  'resetTime': gemini5hReset,
                },
              ],
            },
          ],
        },
      ).collectAccounts();

      expect(withAgy.single.ok, isTrue);
      expect(withAgy.single.source, 'agy_usage_cli');
      expect(withAgy.single.windows.map((w) => w.label), ['5h', 'weekly']);
      expect(
        withAgy.single.modelQuotas.map((m) => '${m.model} ${m.windowLabel}'),
        containsAll(['Claude and GPT models weekly', 'Gemini Models 5h']),
      );

      final withoutAgy = await AntigravityAdapter(
        accountSource: () => [candidate('agy@example.com')],
        tokenResolver: (_, __) async => 'token',
        emailResolver: (_, __, ___) async => null,
        loadCodeAssist: (_) async => load(project: 'p'),
        fetchModels: (_, __) async => openGeminiModels,
        fetchQuotaSummary: (_, __) async => spentClaudeSummary,
        fetchAgyUsage: () async => null,
      ).collectAccounts();

      expect(withoutAgy.single.ok, isTrue);
      expect(withoutAgy.single.source, isNull);
      expect(withoutAgy.single.windows.map((w) => w.label), ['5h', 'weekly']);
      expect(withoutAgy.single.windows.first.usedPercent, closeTo(48, 0.01));
      expect(withoutAgy.single.windows.last.usedPercent, closeTo(100, 0.01));
      expect(
        withoutAgy.single.modelQuotas.map((m) => '${m.model} ${m.windowLabel}'),
        ['Claude and GPT models weekly', 'Gemini Models 5h'],
      );
      expect(
        withoutAgy.single.details,
        contains('Gemini Models was restored from the model table; '
            'the quota summary omitted it'),
      );
    });

    test('shares live capture within interval via explicit ProviderReadGate',
        () async {
      final temp =
          Directory.systemTemp.createTempSync('quotabot_antigravity_shared_');
      setQuotabotDirOverrideForTesting(Directory('${temp.path}/quotabot'));
      var clock = nowEpoch();
      var fetches = 0;
      try {
        final gate = ProviderReadGate(
          directory: Directory('${temp.path}/gates'),
          clock: () => clock,
          jitter: (_) => 0,
          hardenDirectory: (_) {},
          hardenFile: (_) {},
          minimumLiveInterval: const Duration(seconds: 30),
        );
        AntigravityAdapter makeAdapter() => AntigravityAdapter(
              accountSource: () => [
                candidate('shared@example.com', ideAccessToken: 'ide-tok'),
              ],
              tokenResolver: (_, __) async => null,
              emailResolver: (_, __, ___) async => null,
              loadCodeAssist: (_) async => load(project: 'proj'),
              fetchModels: (_, __) async {
                fetches++;
                return models(0.6);
              },
              readGate: gate,
            );

        final first = await makeAdapter().collectAccounts();
        expect(first.single.ok, isTrue);
        expect(fetches, 1);

        clock += 5;
        final second = await makeAdapter().collectAccounts();
        expect(second.single.ok, isTrue);
        expect(
          second.single.toJson()['shared_from_capture_at'],
          first.single.asOf,
        );
        expect(fetches, 1);
      } finally {
        await ProviderReadGate.drainActive();
        setQuotabotDirOverrideForTesting(null);
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      }
    });

    test('refuses to open symlinked state.vscdb files', () async {
      final temp =
          Directory.systemTemp.createTempSync('quotabot_antigravity_sym_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final target = File('${temp.path}/real.vscdb')
        ..writeAsStringSync('not opened');
      final linkedPath = '${temp.path}/linked.vscdb';
      try {
        Link(linkedPath).createSync(target.path);
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        return;
      }
      final results = await AntigravityAdapter(
        dbPathSource: () => [linkedPath],
        activeAccountSource: () => null,
        hasGeminiCreds: () => false,
        storedGrantAccounts: () => const [],
        looksInstalled: () => false,
      ).collectAccounts();
      expect(results.single.ok, isFalse);
    });

    test(
        'preserves native named-pool split and accepts agy overshoot and reset jitter',
        () async {
      final claudeResetEpoch =
          (DateTime.now().add(const Duration(days: 2)).millisecondsSinceEpoch ~/
              1000);
      final claudeReset =
          DateTime.fromMillisecondsSinceEpoch(claudeResetEpoch * 1000)
              .toUtc()
              .toIso8601String();
      final claudeResetJittered =
          DateTime.fromMillisecondsSinceEpoch((claudeResetEpoch + 2) * 1000)
              .toUtc()
              .toIso8601String();
      final gemini5hReset = DateTime.now()
          .add(const Duration(hours: 4))
          .toUtc()
          .toIso8601String();
      final geminiWeeklyReset =
          DateTime.now().add(const Duration(days: 4)).toUtc().toIso8601String();

      // Native Cloud Code summary with both pools preserves the named pool rows
      // even when fetchAvailableModels returns >8 models.
      final manyModels = {
        'models': {
          for (var i = 0; i < 10; i++)
            'gemini-4-model-$i': {
              'quotaInfo': {
                'remainingFraction': 0.98,
                'resetTime': gemini5hReset,
              },
            },
          'claude-opus-5-5': {
            'quotaInfo': {'resetTime': claudeReset},
          },
        },
      };
      final nativeSplit = await AntigravityAdapter(
        accountSource: () => [candidate('native@example.com')],
        tokenResolver: (_, __) async => 'token',
        emailResolver: (_, __, ___) async => null,
        loadCodeAssist: (_) async => load(project: 'p'),
        fetchModels: (_, __) async => manyModels,
        fetchQuotaSummary: (_, __) async => {
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'bucketId': 'gemini-weekly',
                  'window': 'weekly',
                  'remainingFraction': 1.0053825,
                  'resetTime': geminiWeeklyReset,
                },
                {
                  'bucketId': 'gemini-5h',
                  'window': '5h',
                  'remainingFraction': 0.98,
                  'resetTime': gemini5hReset,
                },
              ],
            },
            {
              'displayName': 'Claude and GPT models',
              'buckets': [
                {
                  'bucketId': '3p-weekly',
                  'window': 'weekly',
                  'remainingFraction': 0.0,
                  'resetTime': claudeReset,
                },
                {
                  'bucketId': '3p-5h',
                  'window': '5h',
                  'disabled': true,
                  'remainingFraction': 1.0,
                },
              ],
            },
          ],
        },
      ).collectAccounts();

      expect(nativeSplit.single.ok, isTrue);
      expect(
        nativeSplit.single.modelQuotas.map((m) => m.model),
        containsAll(['Gemini Models', 'Claude and GPT models']),
      );
      expect(nativeSplit.single.modelQuotas, hasLength(2));
      expect(
        openDisagreementPoolHeadroom(nativeSplit.single, nowEpoch()),
        closeTo(98.0, 0.1),
      );

      // Omitted pool + 2s reset jitter accepts agy usage --json with overshoot.
      final agyFallback = await AntigravityAdapter(
        accountSource: () => [candidate('agy@example.com')],
        tokenResolver: (_, __) async => 'token',
        emailResolver: (_, __, ___) async => null,
        loadCodeAssist: (_) async => load(project: 'p'),
        fetchModels: (_, __) async => {
          'models': {
            'gemini-4-neon': {
              'quotaInfo': {
                'remainingFraction': 0.98,
                'resetTime': gemini5hReset,
              },
            },
            'claude-opus-5-5': {
              'quotaInfo': {'resetTime': claudeReset},
            },
          },
        },
        fetchQuotaSummary: (_, __) async => {
          'groups': [
            {
              'displayName': 'Claude and GPT models',
              'buckets': [
                {
                  'bucketId': '3p-weekly',
                  'window': 'weekly',
                  'remainingFraction': 0.0,
                  'resetTime': claudeReset,
                },
              ],
            },
          ],
        },
        fetchAgyUsage: () async => antigravityQuotaSummaryFromAgyUsageJson({
          'status': 'SUCCESS',
          'num_turns': 0,
          'usage': {'total_tokens': 0},
          'command': {
            'name': 'usage',
            'data': {
              'groups': [
                {
                  'name': 'Gemini Models',
                  'buckets': [
                    {
                      'id': 'gemini-weekly',
                      'window': 'weekly',
                      'remaining_fraction': 1.0053825378417969,
                      'reset_time': geminiWeeklyReset,
                    },
                    {
                      'id': 'gemini-5h',
                      'window': '5h',
                      'remaining_fraction': 0.9755,
                      'reset_time': gemini5hReset,
                    },
                  ],
                },
                {
                  'name': 'Claude and GPT models',
                  'buckets': [
                    {
                      'id': '3p-weekly',
                      'window': 'weekly',
                      'remaining_fraction': 0.0,
                      'reset_time': claudeResetJittered,
                    },
                  ],
                },
              ],
            },
          },
        }),
      ).collectAccounts();

      expect(agyFallback.single.ok, isTrue);
      expect(agyFallback.single.source, 'agy_usage_cli');
      expect(agyFallback.single.details, isEmpty);
      expect(
        openDisagreementPoolHeadroom(agyFallback.single, nowEpoch()),
        closeTo(97.55, 0.05),
      );

      // Untouched-only agy usage --json reports 100% free instead of offline.
      final untouchedAgy = await AntigravityAdapter(
        accountSource: () =>
            [candidate('fresh@example.com', useCliToken: true)],
        tokenResolver: (_, __) async => null,
        loadCodeAssist: (_) async => null,
        fetchAgyUsage: () async => antigravityQuotaSummaryFromAgyUsageJson({
          'status': 'SUCCESS',
          'num_turns': 0,
          'usage': {'total_tokens': 0},
          'command': {
            'name': 'usage',
            'data': {
              'groups': [
                {
                  'name': 'Gemini Models',
                  'buckets': [
                    {
                      'id': 'gemini-weekly',
                      'window': 'weekly',
                      'remaining_fraction': 1.0,
                      'reset_time': '1970-01-01T00:00:00Z',
                    },
                  ],
                },
              ],
            },
          },
        }),
      ).collectAccounts();

      expect(untouchedAgy.single.ok, isTrue);
      expect(untouchedAgy.single.source, 'agy_usage_cli');
      expect(untouchedAgy.single.windows.single.usedPercent, 0.0);
    });
  });
}
