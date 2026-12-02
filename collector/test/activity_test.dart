import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/activity.dart';
import 'package:test/test.dart';

import 'support/cli_process.dart';

void main() {
  late Directory root, usage;
  final now = DateTime(2026, 11, 2, 8);
  Map<String, dynamic> record(String id, {int tokens = 9, DateTime? date}) {
    final day = date ?? now;
    return {
      'schemaVersion': 1,
      'id': id,
      'ready': true,
      'limitsStale': false,
      'hasLocalStats': true,
      'hasPromptStats': true,
      'updatedAt': day.toUtc().toIso8601String(),
      'todayTotalTokens': tokens,
      'todayPrompts': 2,
      'todaySessions': 1,
      'recentDays': [
        for (var i = 6; i >= 0; i--)
          {
            'date': DateTime.utc(day.year, day.month, day.day - i)
                .toIso8601String()
                .substring(0, 10),
            'messageCount': i == 0 ? tokens : 0,
          }
      ],
      'accounts': [
        {'email': 'someone@example.invalid'}
      ],
      'usageStatusText': 'private error details',
    };
  }

  File file(String id) => File('${usage.path}/$id.json');
  void write(String id, Object? object) =>
      file(id).writeAsStringSync(jsonEncode(object));
  ActivityReport read() => readActivity(now: now, stateRoot: root.path);

  setUp(() {
    root = Directory.systemTemp.createTempSync('quotabot_activity_');
    usage = Directory('${root.path}/omarchy/agents/usage')
      ..createSync(recursive: true);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('counts native dates and keeps scopes, PII and prompt coverage separate',
      () {
    write('claude', record('claude'));
    write(
        'cursor',
        record('cursor', tokens: 11)
          ..addAll({'scope': 'account', 'hasPromptStats': false}));
    write('grokbot', record('grokbot'));
    final report = read();
    expect(report.rows.map((r) => r.provider), ['claude', 'cursor']);
    expect(report.rows.first.days.keys.first, '2026-10-27');
    expect(report.toJson()['totals_by_scope'], {
      'machine': {'today_tokens': 9, 'seven_day_tokens': 9},
      'account': {'today_tokens': 11, 'seven_day_tokens': 11},
    });
    expect(report.rows.first.prompts, 2);
    expect(report.rows.last.toJson(), isNot(contains('today_prompts')));
    expect(report.lines.join('\n'), contains('record'));
    expect(jsonEncode(report.toJson()), isNot(contains('someone@')));
    expect(jsonEncode(report.toJson()), isNot(contains('private error')));
    expect(report.excluded['codex'], 'missing');
  });

  test('labels stale account probes and rejects normalized malformed clocks',
      () {
    write('cursor',
        record('cursor')..addAll({'scope': 'account', 'limitsStale': true}));
    write('claude', record('claude')..['updatedAt'] = '2026-10-33T01:02:03Z');
    expect(read().rows.single.accountProbeStale, isTrue);
    expect(read().excluded['claude'], 'invalid_record');
  });

  test(
      'a carried Cursor week and a lagged Claude summary cannot prove zero usage',
      () {
    for (final id in ['cursor', 'claude']) {
      final value = record(id, tokens: 0);
      (value['recentDays'] as List<Map<String, Object>>)[5]['messageCount'] = 9;
      if (id == 'cursor') value['scope'] = 'account';
      write(id, value);
    }
    final report = read();
    for (final row in report.rows) {
      expect(row.toJson()['today_evidence'], 'zero_reported_coverage_unknown');
      expect(row.week, 9);
    }
    expect(report.rows.length, 2);
    expect(report.lines.last, contains('Coverage can be incomplete'));
  });

  test(
      'a partial week preserves a corroborated today and withholds weekly sums',
      () {
    final sample = record('claude');
    (sample['recentDays'] as List<Object>).removeAt(2);
    write('claude', sample);
    final report = read();
    expect(report.rows.single.today, 9);
    expect(report.rows.single.week, isNull);
    expect(report.toJson()['totals_by_scope'], {
      'machine': {'today_tokens': 9, 'seven_day_tokens': null}
    });
    expect(report.lines.join(' '), contains('unknown over seven days'));
  });

  test(
      'a provider may report agent tokens even without an active plan or human prompt',
      () {
    write('copilot',
        record('copilot')..addAll({'ready': false, 'todayPrompts': 0}));
    expect(read().rows.single.today, 9);
  });

  test('zero-only templates need evidence of token reporting', () {
    final row = record('codex', tokens: 0);
    write('codex', row);
    expect(read().excluded['codex'], 'no_activity_evidence');
    row['modelUsage'] = {
      'private model alias': {'outputTokens': 7}
    };
    write('codex', row);
    expect(read().rows.single.week, 0);
    expect(jsonEncode(read().toJson()), isNot(contains('alias')));
    write('codex', row..['hasLocalStats'] = false);
    expect(read().rows, isEmpty);
  });

  test(
      'excludes prior dates, future writes, conflicting totals and invalid scopes',
      () {
    write('codex', record('codex', date: DateTime(2026, 11, 1, 23, 59)));
    write(
        'claude', record('claude', date: now.add(const Duration(minutes: 1))));
    write('grok', record('grok')..['todayTotalTokens'] = 10);
    write('cursor', record('cursor'));
    write('local', record('local')..['scope'] = 'account');
    write('muse', record('muse')..['schemaVersion'] = 1.0);
    write('devin', record('grok'));
    write('deepseek', record('deepseek')..['recentDays'] = <Object>[]);
    final report = read();
    expect(report.rows, isEmpty);
    expect(report.lines.last, contains('No current token counts'));
    expect(report.excluded['codex'], 'previous_day');
    expect(report.excluded['deepseek'], 'incomplete_week');
    for (final id in ['claude', 'grok', 'cursor', 'local', 'muse', 'devin']) {
      expect(report.excluded[id], 'invalid_record', reason: id);
    }
    expect(report.toJson()['totals_by_scope'], isEmpty);
  });

  test('malformed dates and counts are excluded without losing other providers',
      () {
    final sample = record('codex');
    final days = sample['recentDays'] as List<Map<String, Object>>;
    write('claude', record('claude'));
    days[0]['date'] = days.last['date']!;
    write('codex', sample);
    expect(read().excluded['codex'], 'incomplete_week');
    days[0]['date'] = '2026-10-27';
    for (final bad in [false, -1, 1 << 50, 0.5, '4']) {
      days[0]['messageCount'] = bad;
      write('codex', sample);
      expect(read().excluded['codex'], 'invalid_record');
      expect(read().rows.single.provider, 'claude');
    }
    file('codex').writeAsStringSync('{');
    expect(read().excluded['codex'], 'invalid_record');
    file('codex').writeAsStringSync(' ' * (256 * 1024 + 1));
    expect(read().excluded['codex'], 'oversize');
  });

  test('symlinked files and directories are skipped', () {
    Link(file('codex').path).createSync('${root.path}/private');
    expect(read().excluded['codex'], 'invalid_record');
    usage.renameSync('${root.path}/elsewhere');
    Link(usage.path).createSync('${root.path}/elsewhere');
    expect(read().rows, isEmpty);
  }, skip: Platform.isWindows ? 'Symlinks require Windows privileges' : false);

  test('normal command reads fixtures only and does not create quota state',
      () async {
    final recorded = DateTime.now();
    write('codex', record('codex', date: recorded));
    final home = Directory('${root.path}/home')..createSync();
    final result = await runCollectCli([
      'activity',
      '--json'
    ], environment: {
      'HOME': home.path,
      'LOCALAPPDATA': home.path,
      'XDG_CONFIG_HOME': home.path,
      'XDG_STATE_HOME': root.path,
    });
    expectExitCode(result, 0);
    final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    expect(json['schema'], 'quotabot.activity.v1');
    final providers = json['providers'] as List<dynamic>;
    // A subprocess started just before midnight can read yesterday's fixture.
    final sameDay =
        json['local_date'] == recorded.toIso8601String().substring(0, 10);
    expect(providers.length, Platform.isLinux && sameDay ? 1 : 0);
    if (Platform.isLinux && !sameDay) {
      expect(
          (json['excluded'] as Map<String, dynamic>)['codex'], 'previous_day');
    }
    expect(home.listSync(), isEmpty);
    expect(activityStateRoot({'HOME': '/a', 'XDG_STATE_HOME': 'relative'}),
        '/a/.local/state');
    expect(activityStateRoot({}), isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
