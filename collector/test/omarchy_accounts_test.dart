import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/omarchy_accounts.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 2, 12);
  final next = now.add(const Duration(days: 1)).toIso8601String();
  late Directory state;
  late File file;
  Map<String, Object?> account(String id, {bool active = false}) => {
        'id': id,
        'email': 'private@example.invalid',
        'label': 'Private name',
        'usageStatusText': 'private provider error',
        'active': active,
        'stale': false,
        'fetchedAt':
            now.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch,
        'limits': [
          {'label': 'Weekly (7-day)', 'percent': 0.25, 'resetsAt': next}
        ],
      };
  Map<String, Object?> record(Object? accounts) => {
        'id': 'codex',
        'schemaVersion': 1,
        'updatedAt': now.toIso8601String(),
        'accounts': accounts,
        'todayTotalTokens': 123456,
        'limits': ['private duplicate'],
      };
  void write(Object? raw) => file.writeAsStringSync(jsonEncode(raw));
  OmarchyAccountsReport read({bool aliases = false}) => readOmarchyAccounts(
      now: now, stateRoot: state.path, showAliases: aliases);
  setUp(() {
    state = Directory.systemTemp.createTempSync('quotabot_account_summary');
    final usage = Directory('${state.path}/omarchy/agents/usage')
      ..createSync(recursive: true);
    file = File('${usage.path}/codex.json');
  });
  tearDown(() => state.deleteSync(recursive: true));

  test(
      'account selection and windows use separate capture clocks and opt-in aliases',
      () {
    write(record(
        [account('work', active: true), account('second')..['stale'] = true]));
    final report = read();
    final rows = report.providers['codex']!.accounts;
    expect(rows.first.windows.single.usedPercent, 25);
    expect(rows.first.windows.single.resetsAt.toIso8601String(), next);
    expect(rows.first.observedAt, now.subtract(const Duration(minutes: 5)));
    expect(rows.first.selected, isTrue);
    expect(rows.last.state, 'stale');
    expect(rows.last.windows, isEmpty);
    final wire = jsonEncode(report.toJson());
    final text = report.lines.join('\n');
    for (final secret in [
      'work',
      'second',
      'private',
      'Private name',
      '123456'
    ]) {
      expect(wire, isNot(contains(secret)));
      expect(text, isNot(contains(secret)));
    }
    expect(text, contains('25.0% used'));
    expect(
        read(aliases: true).providers['codex']!.accounts.first.alias, 'work');
  });

  test('expired, scoped, paid and malformed windows do not imply balance', () {
    final a = account('work', active: true);
    a['limits'] = [
      {'label': 'Weekly', 'percent': 0, 'resetsAt': ''},
      {'label': 'Weekly', 'percent': 0, 'resetsAt': now.toIso8601String()},
      {
        'label': '5h window',
        'title': 'model-private',
        'percent': 0,
        'resetsAt': next
      },
      {'label': 'Spend limit', 'percent': 0, 'resetsAt': next},
      {'label': 'Monthly', 'percent': -1, 'resetsAt': next},
      {'label': 'Monthly', 'percent': 0, 'resetsAt': '2026-02-30T00:00:00Z'},
      {'label': 'Weekly', 'percent': false, 'resetsAt': next},
    ];
    write(record([a, account('other')..['fetchedAt'] = 0]));
    final rows = read().providers['codex']!.accounts;
    expect(rows.first.omitted, 7);
    expect(rows.every((r) => r.windows.isEmpty && r.state == 'unavailable'),
        isTrue);
    a['limits'] = [
      {'label': '5h window', 'percent': 0, 'resetsAt': next}
    ];
    write(record([a, account('other')]));
    expect(read().providers['codex']!.accounts.first.windows.single.usedPercent,
        0);
  });

  test('preserves provider reset offsets while rejecting invalid clocks', () {
    final times = [
      '2026-12-03T01:30:00+03:00',
      '2026-12-02T17:30:00-05:00',
      '2026-12-03T01:30:00+24:00',
      '2026-12-03T01:30:00-03:60',
      '2026-02-30T01:30:00+03:00',
      '2026-12-03T01:30:00',
    ];
    write(record([
      account('a', active: true)
        ..['limits'] = [
          for (final time in times)
            {'label': 'Weekly', 'percent': 0.5, 'resetsAt': time},
        ],
      account('b')
    ]));
    final row = read().providers['codex']!.accounts.first;
    expect(row.windows.map((w) => w.resetsAt),
        List.filled(2, DateTime.utc(2026, 12, 2, 22, 30)));
    expect(row.omitted, 4);
  });

  test('rejects an account capture later than the summary wrapper', () {
    final capture = now.subtract(const Duration(milliseconds: 500));
    write(record([
      account('a', active: true)
        ..['fetchedAt'] = capture.millisecondsSinceEpoch + 100,
      account('b')
    ])
      ..['updatedAt'] = capture.toIso8601String());
    final row = read().providers['codex']!.accounts.first;
    expect(row.state, 'unavailable');
    expect(row.windows, isEmpty);
  });

  test('old or future row time cannot borrow the summary file timestamp', () {
    final row = account('selected', active: true);
    write(record([
      row
        ..['fetchedAt'] =
            now.subtract(const Duration(minutes: 16)).millisecondsSinceEpoch,
      account('other')..['fetchedAt'] = now.millisecondsSinceEpoch + 1
    ]));
    final rows = read().providers['codex']!.accounts;
    expect(rows.map((r) => r.state), ['stale', 'unavailable']);
    expect(rows.every((r) => r.windows.isEmpty), isTrue);
  });

  test(
      'coverage distinguishes missing summaries, absent account rows and invalid records',
      () {
    expect(read().providers['codex']!.state, 'missing');
    write(record(null));
    expect(read().providers['codex']!.state, 'no_multi_account_rows');
    for (final raw in [
      record([account('one')]),
      record([account('a', active: true), account('b', active: true)]),
      record([account('same', active: true), account('same')]),
      record([account('a'), account('b')])..['id'] = 'grok',
      record(List.filled(65, account('a'))),
    ]) {
      write(raw);
      expect(read().providers['codex']!.state, 'invalid_record');
    }
    file.writeAsStringSync(' ' * (256 * 1024 + 1));
    expect(read().providers['codex']!.state, 'oversize');
  });
}
