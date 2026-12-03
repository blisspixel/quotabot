/// Display the multi-account quota observations saved by Omarchy Agents.
library;

import 'omarchy_summaries.dart';

const _providers = ['claude', 'codex', 'grok'];
final _alias = RegExp(r'^[a-z0-9]+(?:-[a-z0-9]+)*$');

class OmarchyWindow {
  final String label;
  final double usedPercent;
  final DateTime resetsAt;

  OmarchyWindow(this.label, this.usedPercent, this.resetsAt);

  Map<String, Object> toJson() => {
        'label': label,
        'used_percent': usedPercent,
        'resets_at': resetsAt.toIso8601String(),
      };
}

class OmarchyAccount {
  final int slot;
  final String? alias;
  final bool selected;
  final String state;
  final DateTime? observedAt;
  final List<OmarchyWindow> windows;
  final int omitted;

  OmarchyAccount(this.slot, this.alias, this.selected, this.state,
      this.observedAt, this.windows, this.omitted);

  Map<String, Object> toJson() => {
        'slot': slot,
        if (alias != null) 'omarchy_alias': alias!,
        'selected_at_capture': selected,
        'state': state,
        if (observedAt != null) 'limits_as_of': observedAt!.toIso8601String(),
        'windows': windows.map((window) => window.toJson()).toList(),
        'omitted_windows': omitted,
      };
}

typedef OmarchyProviderAccounts = ({
  String state,
  DateTime? recordTime,
  List<OmarchyAccount> accounts
});

class OmarchyAccountsReport {
  final DateTime now;
  final Map<String, OmarchyProviderAccounts> providers;
  OmarchyAccountsReport(this.now, this.providers);

  Map<String, Object> toJson() => {
        'schema': 'quotabot.omarchy_accounts.v1',
        'source': 'omarchy_saved_summary',
        'generated_at': now.toUtc().toIso8601String(),
        'providers': {
          for (final entry in providers.entries)
            entry.key: {
              'state': entry.value.state,
              if (entry.value.recordTime != null)
                'record_updated_at': entry.value.recordTime!.toIso8601String(),
              'accounts':
                  entry.value.accounts.map((row) => row.toJson()).toList(),
            },
        },
      };

  Iterable<String> get lines sync* {
    yield 'Accounts in saved Omarchy summaries';
    for (final entry in providers.entries) {
      final captured = entry.value.recordTime?.toIso8601String();
      yield '${entry.key}  ${entry.value.state.replaceAll('_', ' ')}${captured == null ? "" : "  captured $captured"}';
      for (final row in entry.value.accounts) {
        final name = row.alias ?? 'account ${row.slot}';
        final selection = row.selected ? ' (selected at capture)' : '';
        final time = row.observedAt?.toIso8601String();
        yield '  $name$selection  ${row.state.replaceAll('_', ' ')}${time == null ? "" : "  $time"}';
        for (final window in row.windows) {
          yield '    ${window.label}: ${window.usedPercent.toStringAsFixed(1)}% used, resets ${window.resetsAt.toIso8601String()}';
        }
        if (row.omitted > 0) {
          yield '    ${row.omitted} ${row.omitted == 1 ? 'window' : 'windows'} omitted';
        }
      }
    }
  }
}

// Provider reset timestamps can carry a UTC offset even when the summary
// wrapper uses UTC. Validate the original calendar before applying the offset.
final _offset = RegExp(r'([+-])([01][0-9]|2[0-3]):([0-5][0-9])$');

DateTime? _resetTime(Object? raw) {
  if (raw is! String) return null;
  final offset = _offset.firstMatch(raw);
  if (offset == null) return omarchyUtcTime(raw);
  final local = omarchyUtcTime('${raw.substring(0, offset.start)}Z');
  final delta =
      Duration(hours: int.parse(offset[2]!), minutes: int.parse(offset[3]!));
  return offset[1] == '+' ? local?.subtract(delta) : local?.add(delta);
}

OmarchyWindow? _window(Object? raw, DateTime now) {
  if (raw is! Map<String, dynamic> || raw.containsKey('title')) return null;
  final label = raw['label'];
  const general = {'Session (5-hour)', 'Weekly (7-day)', 'Weekly', 'Monthly'};
  if (label is! String ||
      !general.contains(label) &&
          !RegExp(r'^[1-9][0-9]{0,4}[hm] window$').hasMatch(label)) {
    return null;
  }
  final used = raw['percent'];
  final reset = _resetTime(raw['resetsAt']);
  if (used is! num ||
      !used.isFinite ||
      used < 0 ||
      used > 1 ||
      reset == null ||
      !reset.isAfter(now)) {
    return null;
  }
  return OmarchyWindow(label, used.toDouble() * 100, reset);
}

OmarchyProviderAccounts _project(
    OmarchySummary source, DateTime now, bool showAliases) {
  final record = source.record;
  if (record == null) {
    return (state: source.status, recordTime: null, accounts: []);
  }
  const invalid =
      (state: 'invalid_record', recordTime: null, accounts: <OmarchyAccount>[]);
  final stamp = omarchyUtcTime(record['updatedAt']);
  if (stamp == null || stamp.isAfter(now)) return invalid;
  final raw = record['accounts'];
  if (raw == null || raw is List && raw.isEmpty) {
    return (state: 'no_multi_account_rows', recordTime: stamp, accounts: []);
  }
  if (raw is! List || raw.length < 2 || raw.length > 64) return invalid;
  final ids = <String>{};
  final rows = <OmarchyAccount>[];
  for (final item in raw) {
    if (item is! Map<String, dynamic>) return invalid;
    final id = item['id'];
    final active = item['active'];
    final stale = item['stale'];
    final limits = item['limits'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        !ids.add(id) ||
        active is! bool ||
        stale is! bool ||
        limits is! List ||
        limits.length > 128) {
      return invalid;
    }
    final millis = item['fetchedAt'];
    final time = millis is int &&
            millis >= 1000000000000 &&
            millis <= now.millisecondsSinceEpoch &&
            millis <= stamp.millisecondsSinceEpoch
        ? DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true)
        : null;
    final windows = <OmarchyWindow>[];
    var state = 'unavailable';
    if (time != null) {
      if (stale || now.difference(time) > const Duration(minutes: 15)) {
        state = 'stale';
      } else {
        for (final limit in limits) {
          final window = _window(limit, now);
          if (window != null) windows.add(window);
        }
        if (windows.isNotEmpty) state = 'reported';
      }
    }
    final alias =
        showAliases && id.length <= 48 && _alias.hasMatch(id) ? id : null;
    rows.add(OmarchyAccount(rows.length + 1, alias, active, state, time,
        windows, limits.length - windows.length));
  }
  if (rows.where((row) => row.selected).length != 1) return invalid;
  return (state: 'reported', recordTime: stamp, accounts: rows);
}

OmarchyAccountsReport readOmarchyAccounts({
  required DateTime now,
  required String? stateRoot,
  bool showAliases = false,
}) {
  final directory = omarchyUsageDirectory(stateRoot);
  return OmarchyAccountsReport(now, {
    for (final id in _providers)
      id: _project(readOmarchySummary(directory, id), now, showAliases),
  });
}
