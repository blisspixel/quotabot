/// Activity is a projection of dated counters. It has no quota or routing inputs.
library;

import 'dart:convert';
import 'dart:io';

/// Omarchy 4.5 collectors whose aggregate contract includes token counts.
/// Grok Bot only supplies a limit.
const activityCollectorIds = [
  'agy',
  'claude',
  'codex',
  'copilot',
  'cursor',
  'deepseek',
  'devin',
  'fireworks',
  'grok',
  'hermes',
  'kimchi',
  'kimi',
  'local',
  'minimax',
  'muse',
  'ollama',
  'opencode',
  'openrouter',
  'qwen',
  'synthetic',
  'vibe',
  'zai',
];

const _fileLimit = 256 * 1024;
// Leave room for seven dates and every collector within JSON's exact integers.
const _maxCount = (1 << 45) - 1;

String? activityStateRoot(Map<String, String> env) {
  final state = env['XDG_STATE_HOME'];
  if (state != null && state.startsWith('/')) return state;
  final home = env['HOME'];
  return home != null && home.startsWith('/') ? '$home/.local/state' : null;
}

String _date(DateTime value) => value.toIso8601String().substring(0, 10);

List<String> _week(DateTime local) => [
      for (var offset = 6; offset >= 0; offset--)
        _date(DateTime.utc(local.year, local.month, local.day - offset)),
    ];

int? _count(Object? value) =>
    value is int && value >= 0 && value <= _maxCount ? value : null;

// Omarchy emits UTC ISO timestamps. DateTime.tryParse alone normalizes invalid
// calendar dates and clock fields instead of rejecting them.
final _recordClock = RegExp(
  r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|\+00:00)$',
);

DateTime? _recordTime(Object? text) {
  if (text is! String || !_recordClock.hasMatch(text)) return null;
  final time = DateTime.tryParse(text);
  return time != null &&
          time.toIso8601String().startsWith(text.substring(0, 19))
      ? time
      : null;
}

class ActivityRow {
  final String provider;
  final String scope;
  final DateTime recordTime;
  final Map<String, int> days;
  final int? prompts;
  final int? sessions;
  final bool accountProbeStale;

  const ActivityRow(this.provider, this.scope, this.recordTime, this.days,
      this.prompts, this.sessions, this.accountProbeStale);

  int get today => days.values.last;
  int? get week => days.length == 7
      ? days.values.fold<int>(0, (sum, count) => sum + count)
      : null;

  Map<String, Object?> toJson() => {
        'provider': provider,
        'scope': scope,
        'record_updated_at': recordTime.toUtc().toIso8601String(),
        'today_tokens': today,
        'today_evidence':
            today == 0 ? 'zero_reported_coverage_unknown' : 'positive_reported',
        if (accountProbeStale) 'account_probe_stale': true,
        'seven_day_tokens': week,
        'tokens_by_date': days,
        if (prompts != null) 'today_prompts': prompts,
        if (sessions != null) 'today_sessions': sessions,
      };
}

typedef _Projection = ({ActivityRow? row, String status});

_Projection _project(
    String id, Object? value, List<String> week, DateTime now) {
  if (value is! Map<String, dynamic> ||
      value['schemaVersion'] is! int ||
      value['schemaVersion'] != 1 ||
      value['id'] != id) {
    return (row: null, status: 'invalid_record');
  }
  if (value['hasLocalStats'] != true) {
    return (row: null, status: 'no_activity_evidence');
  }
  final time = _recordTime(value['updatedAt']);
  if (time == null || time.isAfter(now)) {
    return (row: null, status: 'invalid_record');
  }
  if (_date(time.toLocal()) != week.last) {
    return (row: null, status: 'previous_day');
  }
  final scope = value.containsKey('scope') ? value['scope'] : 'device';
  final accountOnly = id == 'cursor' || id == 'fireworks';
  if (scope != 'device' && scope != 'account' ||
      accountOnly && scope != 'account' ||
      !accountOnly && id != 'openrouter' && scope == 'account') {
    return (row: null, status: 'invalid_record');
  }
  final entries = value['recentDays'];
  if (entries is! List || entries.isEmpty || entries.length > week.length) {
    return (row: null, status: 'incomplete_week');
  }
  final byDate = <String, int>{};
  for (final entry in entries) {
    if (entry is! Map<String, dynamic>) {
      return (row: null, status: 'invalid_record');
    }
    final date = entry['date'];
    if (date is! String || !week.contains(date) || byDate.containsKey(date)) {
      return (row: null, status: 'incomplete_week');
    }
    final tokens = _count(entry['messageCount']);
    if (tokens == null) return (row: null, status: 'invalid_record');
    byDate[date] = tokens;
  }
  if (!byDate.containsKey(week.last)) {
    return (row: null, status: 'incomplete_week');
  }
  final days = {
    for (final date in week)
      if (byDate.containsKey(date)) date: byDate[date]!
  };
  if (_count(value['todayTotalTokens']) != days.values.last) {
    return (row: null, status: 'invalid_record');
  }
  // Templates contain seven genuine-looking zeros even on a never-used
  // machine. Require token evidence before displaying a zero-only week.
  if (days.values.every((tokens) => tokens == 0)) {
    final history = value['modelUsage'];
    const fields = [
      'inputTokens',
      'outputTokens',
      'cacheReadInputTokens',
      'cacheCreationInputTokens'
    ];
    if (history is! Map<String, dynamic> ||
        !history.values.any((bucket) =>
            bucket is Map<String, dynamic> &&
            fields.any((key) => (_count(bucket[key]) ?? 0) > 0))) {
      return (row: null, status: 'no_activity_evidence');
    }
  }
  final reportsPrompts = value['hasPromptStats'] == true;
  return (
    row: ActivityRow(
        id,
        scope == 'account' ? 'account' : 'machine',
        time,
        days,
        reportsPrompts ? _count(value['todayPrompts']) : null,
        reportsPrompts ? _count(value['todaySessions']) : null,
        scope == 'account' && value['limitsStale'] != false),
    status: 'reported'
  );
}

_Projection _read(File file, String id, List<String> week, DateTime now) {
  try {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return (row: null, status: 'missing');
    }
    if (type != FileSystemEntityType.file) {
      return (row: null, status: 'invalid_record');
    }
    final handle = file.openSync();
    try {
      final length = handle.lengthSync();
      if (length > _fileLimit) return (row: null, status: 'oversize');
      final bytes = handle.readSync(length + 1);
      if (bytes.length != length) return (row: null, status: 'invalid_record');
      return _project(id, jsonDecode(utf8.decode(bytes)), week, now);
    } finally {
      handle.closeSync();
    }
  } on FileSystemException {
    return (row: null, status: 'unreadable');
  } on FormatException {
    return (row: null, status: 'invalid_record');
  }
}

class ActivityReport {
  final DateTime now;
  final List<ActivityRow> rows;
  final Map<String, String> excluded;

  ActivityReport(this.now, this.rows, this.excluded);

  Map<String, Object?> toJson() => {
        'schema': 'quotabot.activity.v1',
        'source': 'omarchy_agents',
        'generated_at': now.toUtc().toIso8601String(),
        'local_date': _date(now.toLocal()),
        'coverage': 'reported_sources_only',
        'zero_means': 'no_tokens_reported_coverage_unknown',
        'totals_by_scope': {
          for (final scope in ['machine', 'account'])
            if (rows.any((r) => r.scope == scope))
              scope: {
                'today_tokens': _sum(scope, (row) => row.today),
                'seven_day_tokens': _weekSum(scope),
              },
        },
        'providers': rows.map((row) => row.toJson()).toList(),
        'excluded': excluded,
      };

  int _sum(String scope, int Function(ActivityRow) count) => rows
      .where((row) => row.scope == scope)
      .fold(0, (sum, row) => sum + count(row));

  int? _weekSum(String scope) {
    final group = rows.where((row) => row.scope == scope);
    if (group.any((row) => row.week == null)) return null;
    return group.fold<int>(0, (sum, row) => sum + row.week!);
  }

  Iterable<String> get lines sync* {
    yield 'Reported activity on ${_date(now.toLocal())} (Omarchy Agents)';
    if (rows.isEmpty) {
      yield 'No current token counts available. See activity --json for source coverage.';
      return;
    }
    for (final scope in ['machine', 'account']) {
      final group = rows.where((row) => row.scope == scope);
      if (group.isEmpty) continue;
      yield '$scope: ${_sum(scope, (r) => r.today)} tokens reported today, '
          '${_weekSum(scope)?.toString() ?? "unknown"} over seven local dates';
      for (final row in group) {
        final clock =
            row.recordTime.toLocal().toIso8601String().substring(11, 16);
        yield '  ${row.provider}  ${row.today} today  ${row.week?.toString() ?? "unknown"} over seven days'
            '${row.prompts == null ? "" : "  ${row.prompts} prompts"}'
            '${row.sessions == null ? "" : "  ${row.sessions} sessions"}  record $clock'
            '${row.accountProbeStale ? "  account probe stale" : ""}';
      }
    }
    yield 'Includes ${rows.length} reporting sources. Record times reflect summary writes.';
    yield 'Zero means no tokens reported for that date. Coverage can be incomplete.';
  }
}

/// Read only fixed aggregate paths. A missing producer cannot trigger collection.
ActivityReport readActivity(
    {required DateTime now, required String? stateRoot}) {
  final rows = <ActivityRow>[];
  final excluded = <String, String>{};
  final week = _week(now.toLocal());
  String? directory = stateRoot;
  if (directory != null) {
    for (final part in ['omarchy', 'agents', 'usage']) {
      directory = '$directory/$part';
      if (FileSystemEntity.typeSync(directory, followLinks: false) !=
          FileSystemEntityType.directory) {
        directory = null;
        break;
      }
    }
  }
  for (final id in activityCollectorIds) {
    final result = directory == null
        ? (row: null, status: 'missing')
        : _read(File('$directory/$id.json'), id, week, now);
    final row = result.row;
    if (row != null) {
      rows.add(row);
    } else {
      excluded[id] = result.status;
    }
  }
  return ActivityReport(now, rows, excluded);
}
