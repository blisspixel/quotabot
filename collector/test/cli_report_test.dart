import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/auth/tokens.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/demo.dart' as demo;
import 'package:test/test.dart';

import '../bin/collect.dart' as cli;

import 'support/cli_process.dart';

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('quotabot_cli_report_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  Future<ProcessResult> runCli(List<String> args) {
    return runCollectCli(
      args,
      environment: {
        'LOCALAPPDATA': temp.path,
        'QUOTABOT_DEMO': '1',
      },
    );
  }

  test('report prints markdown by default', () async {
    final result = await runCli(['report']);

    expectExitCode(result, 0);
    final output = result.stdout as String;
    expect(output, startsWith('# quotabot weekly quota health'));
    expect(output, contains('Recommendation:'));
    expect(output, contains('Decision: qb-'));
    expect(output, contains('Accounts: anonymized'));
    expect(output, isNot(contains('you@example.com')));
    expect(output, contains('| Provider | Account | State | Trust |'));
    expect(output, contains('captured'));
    expect(output, contains('| Streak | Pace |'));
  });

  test('report --json prints the structured report', () async {
    final result = await runCli(['report', '--json']);

    expectExitCode(result, 0);
    final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    expect(json['schema'], 'quotabot.report.v1');
    expect(json['decision_code'], isA<String>());
    expect(json['decision_id'], startsWith('qb-'));
    expect((json['receipt'] as Map)['schema'], 'quotabot.receipt.v1');
    expect(json.containsKey('recommended_account'), isTrue);
    expect(json['providers'], isNotEmpty);
    final providers = json['providers'] as List;
    for (final provider in providers.cast<Map<String, dynamic>>()) {
      expect(provider['ok'], isA<bool>());
      expect(provider['as_of'], isA<int>());
      expect(provider['staleness_seconds'], isA<int>());
      expect(provider['stale'], isA<bool>());
      expect(provider['per_machine'], isA<bool>());
    }
    expect(
      providers.any(
        (provider) => (provider as Map<String, dynamic>)
            .containsKey('weekly_usable_day_streak'),
      ),
      isTrue,
    );
    expect(
      providers.any(
        (provider) => (provider as Map<String, dynamic>)
            .containsKey('weekly_contribution_calendar'),
      ),
      isTrue,
    );
    expect(
      providers.any(
        (provider) => (provider as Map<String, dynamic>)
            .containsKey('weekly_best_time_windows'),
      ),
      isTrue,
    );
  });

  test('report includes exact account labels only by explicit request',
      () async {
    final redacted = await runCli(['report']);
    final included = await runCli(['report', '--include-accounts']);

    expectExitCode(redacted, 0);
    expectExitCode(included, 0);
    expect(redacted.stdout as String, isNot(contains('you@example.com')));
    expect(included.stdout as String, contains('you@example.com'));
    expect(
      included.stdout as String,
      contains('Accounts: included by explicit request'),
    );
  });

  test('report rejects account inclusion on exact JSON output', () async {
    final result = await runCli([
      'report',
      '--json',
      '--include-accounts',
    ]);

    expectExitCode(result, 64);
    expect(
      result.stderr as String,
      contains('--include-accounts applies to Markdown output only'),
    );
  });

  test('stats prints sampled-day streaks', () async {
    final cache = Directory('${temp.path}/quotabot/cache')
      ..createSync(recursive: true);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final today = now - (now % Duration.secondsPerDay);
    File('${cache.path}/buckets_codex.json').writeAsStringSync(jsonEncode([
      _bucket(today - 2 * Duration.secondsPerDay, 80),
      _bucket(today - Duration.secondsPerDay, 75),
      _bucket(today, 70),
    ]));

    final result = await runCli(['stats']);

    expectExitCode(result, 0);
    final output = result.stdout as String;
    expect(output, contains('sampled days'));
    expect(output, contains('usable streak'));
    expect(output, contains('calendar .++'));
    expect(output, contains('best '));
    expect(output, contains('raw '));
    expect(output, contains('support='));
  });

  test('stats series keep duplicate provider accounts separate', () {
    ProviderQuota quota(String account) => ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: account,
          asOf: 1000,
          windows: [
            QuotaWindow(label: '5h', usedPercent: 10),
          ],
        );
    final loaded = <String>[];

    final duplicateRows = cli.buildStatsSeries(
      [quota('work'), quota('home')],
      null,
      (provider, {account, fallbackToProvider = true}) {
        loaded.add('$provider/${account ?? ''}/$fallbackToProvider');
        return const <HeadroomBucket>[];
      },
    );

    expect(
      duplicateRows.map((row) => row.key).toList(),
      ['claude:home', 'claude:work'],
    );
    expect(
      duplicateRows.map((row) => row.label).toList(),
      ['claude (home)', 'claude (work)'],
    );
    expect(loaded, ['claude/home/false', 'claude/work/false']);
    loaded.clear();

    final singleRows = cli.buildStatsSeries(
      [quota('work')],
      null,
      (provider, {account, fallbackToProvider = true}) {
        loaded.add('$provider/${account ?? ''}/$fallbackToProvider');
        return const <HeadroomBucket>[];
      },
    );

    expect(singleRows.single.key, 'claude');
    expect(singleRows.single.label, 'claude');
    expect(loaded, ['claude/work/true']);
  });

  test('stats keys keep raw identities while labels abbreviate them', () {
    final first = opaqueCredentialIdentity('claude', 'stats-grant-a');
    final second = opaqueCredentialIdentity('claude', 'stats-grant-b');
    ProviderQuota quota(String account) => ProviderQuota(
          provider: 'claude',
          displayName: 'Claude',
          account: account,
          asOf: 1000,
          windows: [QuotaWindow(label: 'weekly', usedPercent: 10)],
        );

    final rows = cli.buildStatsSeries(
      [quota(first), quota(second)],
      null,
      (_, {account, fallbackToProvider = true}) => const <HeadroomBucket>[],
    );

    expect(
      rows.map((row) => row.key).toSet(),
      {'claude:$first', 'claude:$second'},
    );
    expect(
      rows.map((row) => row.label).toSet(),
      {
        'claude (${quotaAccountDisplayLabel(first)})',
        'claude (${quotaAccountDisplayLabel(second)})',
      },
    );
    expect(rows.any((row) => row.label.contains(first)), isFalse);
    expect(rows.any((row) => row.label.contains(second)), isFalse);
  });

  test('stats json includes a reset-aware schedule hint when supported',
      () async {
    final cache = Directory('${temp.path}/quotabot/cache')
      ..createSync(recursive: true);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    File('${cache.path}/buckets_codex.json').writeAsStringSync(jsonEncode([
      _scheduleBucket(now).toJson(),
    ]));
    final result = await runCli(['stats', '--json']);

    expectExitCode(result, 0);
    final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    final codex = json['codex'] as Map<String, dynamic>;
    expect(codex, isNot(contains('storage_notice')));
    final hint = codex['schedule_hint'] as Map<String, dynamic>;
    expect(hint['summary'], contains('before reset'));
    expect(hint['window'], isA<Map<String, dynamic>>());
    expect(hint['scheduled_at'], lessThan(hint['resets_at'] as int));
    expect(hint['wait_seconds'], greaterThan(0));
  });

  test('schedule fixture stays before reset when CLI startup crosses an hour',
      () {
    final fixtureNow =
        DateTime.utc(2026, 9, 5, 8, 59, 59).millisecondsSinceEpoch ~/ 1000;
    final buckets = [_scheduleBucket(fixtureNow)];
    for (final delay in [0, 3]) {
      final cliNow = fixtureNow + delay;
      final codex = demo.demoProviders(cliNow).firstWhere(
            (quota) => quota.provider == 'codex',
          );
      final reset = bindingWindow(codex, cliNow)!.resetsAt!;
      final windows = Insights.from(buckets, cliNow).bestTimeWindows;
      final hint = weekHourScheduleHint(windows, cliNow, resetsAt: reset);

      expect(hint, isNotNull,
          reason: 'CLI starts $delay seconds after fixture');
      expect(hint!.scheduledAt, lessThan(reset));
      expect(hint.waitSeconds, greaterThan(0));
      expect(
        weekHourScheduleHint(windows, cliNow, resetsAt: hint.scheduledAt),
        isNull,
        reason: 'A slot starting exactly at reset must remain excluded',
      );
    }
  });

  test('stats json includes explicit tier fit analysis', () async {
    final cache = Directory('${temp.path}/quotabot/cache')
      ..createSync(recursive: true);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final aligned = now - (now % 3600);
    // 65 five-hour windows climbing from 100 -> 55% free (45% peak used) with
    // clear refills between windows, so Lite (50% cap) is certified under 15%.
    final buckets = <Map<String, dynamic>>[];
    const windows = 65;
    const hoursPerWindow = 5;
    final startHour = aligned - windows * hoursPerWindow * 3600;
    for (var w = 0; w < windows; w++) {
      for (var h = 0; h < hoursPerWindow; h++) {
        final t = startHour + (w * hoursPerWindow + h) * 3600;
        final headroom = 100.0 - 45.0 * h / (hoursPerWindow - 1);
        buckets.add(_bucket(t, headroom));
      }
    }
    File('${cache.path}/buckets_codex.json')
        .writeAsStringSync(jsonEncode(buckets));

    final result = await runCli([
      'stats',
      '--json',
      '--tier-plan=Starter:30:5,Lite:50:10,Current:100:20',
      '--current-price=20',
      '--tier-risk=0.15',
    ]);

    expectExitCode(result, 0);
    final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    final fit = (json['codex'] as Map<String, dynamic>)['tier_fit']
        as Map<String, dynamic>;
    expect(fit['windows'], windows);
    expect(fit['sample_count'], windows * hoursPerWindow);
    final recommended = fit['recommended'] as Map<String, dynamic>;
    expect(recommended['name'], 'Lite');
    expect(recommended['monthly_delta'], -10);
    expect(recommended['breach_upper_bound'], lessThanOrEqualTo(0.15));
    final options = (fit['options'] as List).cast<Map<String, dynamic>>();
    expect(
      options.firstWhere(
          (option) => option['name'] == 'Starter')['meets_risk_tolerance'],
      isFalse,
    );
  });

  test('stats rejects malformed tier fit policy', () async {
    final result = await runCli(['stats', '--tier-plan=codex']);

    expectExitCode(result, 64);
    expect(
      result.stderr as String,
      contains('--tier-plan entries must be name:cap[:monthly_price]'),
    );
  });
}

Map<String, dynamic> _bucket(int start, double headroom) => {
      's': start - (start % Duration.secondsPerHour),
      'n': 1,
      'sum': headroom,
      'sq': headroom * headroom,
      'min': headroom,
      'max': headroom,
      'x': 0,
      'h': [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0],
    };

HeadroomBucket _scheduleBucket(int now) {
  // Leave a full hour for CLI startup even when fixture creation is just
  // before the next hour. A slot that has already started rolls to next week.
  final scheduledAt =
      now - (now % Duration.secondsPerHour) + 2 * Duration.secondsPerHour;
  return HeadroomBucket(start: scheduledAt - 7 * Duration.secondsPerDay)
    ..add(92)
    ..add(92);
}
