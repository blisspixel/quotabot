import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quotabot_collector/adapters/codex.dart';
import 'package:quotabot_collector/auth/provider_disconnect.dart';
import 'package:quotabot_collector/parsing.dart';
import 'package:quotabot_collector/util.dart';
import 'package:test/test.dart';

import 'support/cli_process.dart';

void main() {
  final now = DateTime.utc(2026, 12, 2);
  Map<String, Object?> bucket(String date, Object? tokens) =>
      {'start_date': date, 'tokens': tokens};
  Map<String, Object?> profile(List<Object?>? buckets, {Object? metadata}) => {
        'stats': {
          'daily_usage_buckets': buckets,
          'top_invocations': ['private name']
        },
        'profile': {'display_name': 'private identity'},
        'metadata': metadata,
      };

  test('provider dates preserve absent, explicit zero and partial data', () {
    final partial = codexAccountActivity(
        profile([
          bucket('2026-11-29', 12),
          bucket('2026-12-01', 0),
        ], metadata: {
          'stats_as_of': '2026-12-01',
          'stats_error': 'private reason'
        }),
        now);
    expect(partial.state, 'partial');
    expect(partial.dates['2026-12-01'], 0);
    expect(partial.dates['2026-11-30'], isNull);
    expect(partial.week, isNull);
    expect(partial.lines.join(' '), contains('Daily activity is partial'));
    final json = jsonEncode(partial.toJson(now));
    expect(json, isNot(contains('private')));
    expect(json, isNot(contains('today')));
    expect(partial.statsAsOf, '2026-12-01');
    expect(codexAccountActivity(profile(null), now).state, 'no_buckets');
    expect(
        codexAccountActivity(
                profile(null, metadata: {'stats_error': false}), now)
            .state,
        'invalid_profile');
    expect(codexAccountActivity(profile([]), now).week, isNull);
  });

  test('observations never fill later provider dates with zero', () {
    final result = codexAccountActivity(
        profile([bucket('2026-11-20', 5), bucket('2026-11-21', 0)],
            metadata: {'stats_as_of': '2026-11-20'}),
        now);
    expect(result.state, 'partial');
    expect(result.dates.keys.last, '2026-11-20');
    expect(result.week, isNull);
    final ahead = codexAccountActivity(
        profile([bucket('2026-11-22', 0)],
            metadata: {'stats_as_of': '2026-11-20T16:00:00Z'}),
        now);
    expect(ahead.state, 'partial');
    expect(ahead.dates, isEmpty);
  });

  test('sum requires a complete provider week relative to the latest bucket',
      () {
    final result = codexAccountActivity(
        profile([
          for (var day = 28; day >= 22; day--) bucket('2026-11-$day', 2),
          bucket('2026-09-12', 500),
        ], metadata: {
          'stats_as_of': '2026-11-28T14:13:00Z'
        }),
        now);
    expect(result.week, 14);
    expect(result.dates.keys.first, '2026-11-22');
    expect(result.lines.join(' '), contains('14 tokens'));
    final incomplete =
        codexAccountActivity(profile([bucket('2026-12-01', 5)]), now);
    expect(incomplete.dates.values.whereType<int>(), [5]);
    expect(incomplete.week, isNull);
  });

  test('rejects dates, duplicate and unsafe counts without coercion', () {
    for (final rows in [
      [bucket('2026-02-30', 1)],
      [bucket('2026-12-04', 1)],
      [bucket('2026-01-01', 0), bucket('2026-01-01', 0)],
      for (final bad in <Object?>[false, -1, 1 << 52, 5.5, '9', null])
        [bucket('2026-12-01', bad)],
    ]) {
      expect(codexAccountActivity(profile(rows), now).state, 'invalid_profile');
    }
    for (final bad in <Object?>[
      'private diagnostics',
      '2099-01-01',
      '2026-12-02T01:00:00Z',
      '2026-02-31',
      '2026-12-01T99:00:00Z',
      false
    ]) {
      expect(
          codexAccountActivity(profile([], metadata: {'stats_as_of': bad}), now)
              .state,
          'invalid_profile');
    }
  });

  group('account transport', () {
    late Directory root;
    late File auth;
    setUp(() {
      root = Directory.systemTemp.createTempSync('quotabot_account_activity_');
      setQuotabotDirOverrideForTesting(Directory('${root.path}/quotabot'));
      auth = File('${root.path}/auth.json');
    });
    tearDown(() {
      setQuotabotDirOverrideForTesting(null);
      root.deleteSync(recursive: true);
    });
    void login(Map<String, Object?> fields) =>
        auth.writeAsStringSync(jsonEncode({
          ...fields,
          'tokens': {
            'access_token': 'test-access',
            'account_id': 'test-account'
          },
        }));

    test('uses the current host account, no redirects or host writes',
        () async {
      login({'auth_mode': 'chatgpt'});
      final before = auth.readAsStringSync();
      var calls = 0;
      final adapter = CodexAdapter(
          authFile: auth,
          client: MockClient((req) async {
            calls++;
            expect(req.method, 'GET');
            expect(req.url.toString(),
                'https://chatgpt.com/backend-api/wham/profiles/me');
            expect(req.headers['Authorization'], 'Bearer test-access');
            expect(req.headers['chatgpt-account-id'], 'test-account');
            expect(req.followRedirects, isFalse);
            return http.Response(
                jsonEncode(profile([bucket('2026-04-15', 6)])), 200);
          }),
          grantCredential: () => fail('unrequested grant'));
      expect((await adapter.readAccountActivity()).dates.values.last, 6);
      expect(auth.readAsStringSync(), before);
      expect(calls, 1);
    });

    test(
        'disconnect, API key, future modes, absent and oversized logins are local failures',
        () async {
      final adapter = CodexAdapter(
          authFile: auth,
          client: MockClient((_) => fail('network')),
          grantCredential: () => fail('grant'));
      expect((await adapter.readAccountActivity()).state, 'no_account_login');
      for (final fields in <Map<String, Object?>>[
        {'auth_mode': 'apikey'},
        {'OPENAI_API_KEY': 'some-key'},
        {'personal_access_token': 'alternate'},
        {'bedrock_api_key': 'alternate'},
        {
          'bedrock_access_keys': {'another': 'identity'}
        },
        {'auth_mode': 'future'}
      ]) {
        login(fields);
        expect((await adapter.readAccountActivity()).state, 'no_account_login');
      }
      for (final invalid in <Object>['', ' ', 42, 'bad\nheader']) {
        auth.writeAsStringSync(jsonEncode({
          'tokens': {'access_token': 'test', 'account_id': invalid}
        }));
        expect((await adapter.readAccountActivity()).state, 'no_account_login');
      }
      auth.writeAsStringSync(' ' * (128 * 1024 + 1));
      expect((await adapter.readAccountActivity()).state, 'no_account_login');
      login({'auth_mode': 'chatgpt'});
      ProviderDisconnectStore.markDisconnected('codex');
      expect((await adapter.readAccountActivity()).state, 'disconnected');
    });

    test(
        'failed auth uses provider gate without fallback or leaked error content',
        () async {
      login({});
      var calls = 0;
      final adapter = CodexAdapter(
          authFile: auth,
          client: MockClient((req) async {
            calls++;
            return http.Response('private failure', 401);
          }),
          grantCredential: () => fail('unrequested grant'));
      final first = await adapter.readAccountActivity();
      expect(first.state, 'auth_required');
      expect(jsonEncode(first.toJson(now)), isNot(contains('private')));
      expect((await adapter.readAccountActivity()).state, 'deferred');
      expect(calls, 1);
    });

    test('a throttled read honors the credential-scoped cooldown', () async {
      login({});
      var requests = 0;
      final reader = CodexAdapter(
          authFile: auth,
          client: MockClient((_) async {
            requests++;
            return http.Response('', 429, headers: {'retry-after': '120'});
          }));
      final first = await reader.readAccountActivity();
      expect(first.state, 'unavailable');
      expect(first.reason, 'http_429');
      final deferred = await reader.readAccountActivity();
      expect(deferred.state, 'deferred');
      expect(deferred.reason, 'rate_limited');
      expect(deferred.retryAfterSeconds, greaterThan(0));
      expect(deferred.lines.join(' '), contains('Retry in'));
      expect(requests, 1);
    });

    test('a profile over the byte limit yields no activity', () async {
      login({});
      final reader = CodexAdapter(
          authFile: auth,
          client: MockClient(
              (_) async => http.Response(' ' * (256 * 1024 + 1), 200)));
      final result = await reader.readAccountActivity();
      expect(result.dates, isEmpty);
      expect(result.state, 'unavailable');
    });

    test('normal CLI selects the account view on any OS without Omarchy',
        () async {
      final result = await runCollectCli([
        'activity',
        '--codex-account',
        '--json'
      ], environment: {
        'CODEX_HOME': root.path,
        'LOCALAPPDATA': root.path,
        'XDG_CONFIG_HOME': root.path,
      });
      expectExitCode(result, 0);
      final value = jsonDecode(result.stdout as String) as Map<String, dynamic>;
      expect(value['schema'], 'quotabot.account_activity.v1');
      expect(value['state'], 'no_account_login');
      expect(value['scope'], 'account');
      expect(value['timezone'], isNull);
      expect(value.containsKey('today_tokens'), isFalse);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
