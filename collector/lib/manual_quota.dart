import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'profiles.dart';
import 'util.dart';

const manualQuotaFileName = 'quotas.json';

const manualQuotaSchema = 'quotabot.manual.v1';
const manualQuotaSource = providerQuotaManualSource;

void Function(File file)? _restrictManualQuotaFileForTesting;

void setManualQuotaFileRestrictorForTesting(
  void Function(File file)? restrictor,
) {
  var assertsEnabled = false;
  assert(() {
    assertsEnabled = true;
    return true;
  }());
  if (!assertsEnabled) {
    throw UnsupportedError('test file restrictor is unavailable in release');
  }
  _restrictManualQuotaFileForTesting = restrictor;
}

class ManualQuotaEntry {
  final String provider;
  final String displayName;
  final String account;
  final String? plan;
  final String window;
  final double used;
  final double limit;
  final int resetsAt;
  final int updatedAt;

  const ManualQuotaEntry({
    required this.provider,
    required this.displayName,
    required this.account,
    required this.window,
    required this.used,
    required this.limit,
    required this.resetsAt,
    required this.updatedAt,
    this.plan,
  });

  ProviderQuota toQuota() => ProviderQuota(
        provider: provider,
        displayName: displayName,
        account: account,
        plan: plan,
        source: manualQuotaSource,
        asOf: updatedAt,
        details: const ['Self-reported manual quota'],
        windows: [
          QuotaWindow(
            label: window,
            used: used,
            limit: limit,
            resetsAt: resetsAt,
          ),
        ],
      );

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'display_name': displayName,
        'account': account,
        if (plan != null) 'plan': plan,
        'window': window,
        'used': used,
        'limit': limit,
        'resets_at': resetsAt,
        'updated_at': updatedAt,
      };

  factory ManualQuotaEntry.fromJson(Map<String, dynamic> json) {
    final provider = normalizeProviderId(json['provider']?.toString());
    final displayName = _text(json['display_name']) ?? provider;
    final account = _text(json['account']) ?? 'default';
    final window = _text(json['window']) ?? 'manual';
    final used = _finite(json['used']);
    final limit = _finite(json['limit']);
    final resetsAt = _int(json['resets_at']);
    final updatedAt = _int(json['updated_at']) ?? nowEpoch();
    if (provider == null ||
        displayName == null ||
        used == null ||
        limit == null ||
        resetsAt == null ||
        limit <= 0 ||
        used < 0) {
      throw const FormatException('invalid manual quota');
    }
    return ManualQuotaEntry(
      provider: provider,
      displayName: displayName,
      account: account,
      plan: _text(json['plan']),
      window: window,
      used: used.clamp(0.0, limit).toDouble(),
      limit: limit,
      resetsAt: resetsAt,
      updatedAt: updatedAt,
    );
  }
}

Directory manualQuotaDir({Directory? root, bool create = true}) {
  final dir = root ?? quotabotDir('manual', create: create);
  if (!dir.existsSync()) {
    if (!create) return dir;
    dir.createSync(recursive: true);
  }
  restrictOwnerOnlyDirectory(dir);
  return dir;
}

File manualQuotaFile({Directory? dir, bool create = true}) => File(
      '${manualQuotaDir(root: dir, create: create).path}/$manualQuotaFileName',
    );

List<ManualQuotaEntry> loadManualQuotaEntries({
  Directory? dir,
  bool create = true,
}) {
  try {
    final file = manualQuotaFile(dir: dir, create: create);
    final raw = readBoundedLocalFile(file, maxBytes: _maxManualQuotaBytes);
    if (raw == null) {
      return const [];
    }
    final decoded = jsonDecode(raw);
    final entries = decoded is Map ? decoded['entries'] : null;
    if (entries is! List) return const [];
    return [
      for (final entry in entries)
        if (entry is Map)
          tryParseManualQuotaEntry(entry.cast<String, dynamic>())
        else
          null,
    ].nonNulls.toList()
      ..sort(_compareEntries);
  } catch (_) {
    return const [];
  }
}

List<ProviderQuota> loadManualProviderQuotas({Directory? dir}) =>
    loadManualQuotaEntries(dir: dir).map((entry) => entry.toQuota()).toList();

ManualQuotaEntry? tryParseManualQuotaEntry(Map<String, dynamic> json) {
  try {
    return ManualQuotaEntry.fromJson(json);
  } catch (_) {
    return null;
  }
}

void saveManualQuotaEntries(
  Iterable<ManualQuotaEntry> entries, {
  Directory? dir,
}) {
  final normalized = <String, ManualQuotaEntry>{};
  for (final entry in entries) {
    normalized[_key(entry.provider, entry.account)] = entry;
  }
  final out = normalized.values.toList()..sort(_compareEntries);
  final file = manualQuotaFile(dir: dir);
  final restrictFile =
      _restrictManualQuotaFileForTesting ?? restrictOwnerOnlyFile;
  writeAtomicOwnerOnlyString(
    file,
    jsonEncode({
      'schema': manualQuotaSchema,
      'entries': out.map((entry) => entry.toJson()).toList(),
    }),
    hardenFile: restrictFile,
  );
  restrictFile(file);
}

ManualQuotaEntry setManualQuotaEntry(
  ManualQuotaEntry entry, {
  Directory? dir,
}) {
  final entries = loadManualQuotaEntries(dir: dir)
      .where((existing) =>
          _key(existing.provider, existing.account) !=
          _key(entry.provider, entry.account))
      .toList()
    ..add(entry);
  saveManualQuotaEntries(entries, dir: dir);
  return entry;
}

bool removeManualQuotaEntry(
  String provider, {
  String account = 'default',
  Directory? dir,
}) {
  final normalized = normalizeProviderId(provider);
  if (normalized == null) return false;
  final target = _key(normalized, account);
  final entries = loadManualQuotaEntries(dir: dir);
  final kept = [
    for (final entry in entries)
      if (_key(entry.provider, entry.account) != target) entry,
  ];
  if (kept.length == entries.length) return false;
  saveManualQuotaEntries(kept, dir: dir);
  return true;
}

int? parseManualReset(String? value) {
  final raw = value?.trim();
  if (raw == null || raw.isEmpty) return null;
  final epoch = int.tryParse(raw);
  if (epoch != null && epoch >= 0) return epoch;
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) return null;
  return parsed.toUtc().millisecondsSinceEpoch ~/ 1000;
}

/// Accepted `--reset` forms. A date alone is midnight UTC.
const manualResetFormatHint = 'use YYYY-MM-DD, an ISO-8601 date-time such as '
    '2027-01-01T00:00:00Z, or a Unix epoch in seconds';

/// A parsed manual entry, or the one reason it was refused.
typedef ManualQuotaBuild = ({ManualQuotaEntry? entry, String? error});

ManualQuotaBuild buildManualQuotaEntry({
  required String? provider,
  required String? displayName,
  required String? account,
  required String? plan,
  required String? window,
  required String? used,
  required String? limit,
  required String? reset,
  required int now,
}) {
  final normalizedProvider = normalizeProviderId(provider);
  if (normalizedProvider == null) {
    return (
      entry: null,
      error: 'provider must be a short name of letters, digits, dots, '
          'underscores, and hyphens',
    );
  }
  final usedError = _amountError('--used', used, allowZero: true);
  if (usedError != null) return (entry: null, error: usedError);
  final limitError = _amountError('--limit', limit, allowZero: false);
  if (limitError != null) return (entry: null, error: limitError);
  final parsedUsed = _finite(used)!;
  final parsedLimit = _finite(limit)!;
  if (parsedUsed > parsedLimit) {
    return (
      entry: null,
      error: '--used ${_shownNumber(parsedUsed)} is above '
          '--limit ${_shownNumber(parsedLimit)}',
    );
  }
  final resetError = _resetError(reset);
  if (resetError != null) return (entry: null, error: resetError);
  final cleanDisplayName =
      displayName == null ? normalizedProvider : _text(displayName);
  final cleanAccount = account == null ? 'default' : _text(account);
  final cleanWindow = window == null ? 'manual' : _text(window);
  final cleanPlan = plan == null ? null : _text(plan);
  if (cleanDisplayName == null) {
    return (entry: null, error: _textError('--display-name'));
  }
  if (cleanAccount == null) {
    return (entry: null, error: _textError('--account'));
  }
  if (cleanWindow == null) {
    return (entry: null, error: _textError('--window'));
  }
  if (plan != null && cleanPlan == null) {
    return (entry: null, error: _textError('--plan'));
  }
  return (
    entry: ManualQuotaEntry(
      provider: normalizedProvider,
      displayName: cleanDisplayName,
      account: cleanAccount,
      plan: cleanPlan,
      window: cleanWindow,
      used: parsedUsed,
      limit: parsedLimit,
      resetsAt: parseManualReset(reset)!,
      updatedAt: now,
    ),
    error: null,
  );
}

String? _amountError(String flag, String? raw, {required bool allowZero}) {
  if (raw == null || raw.trim().isEmpty) return '$flag is required';
  final parsed = _finite(raw);
  final minimum = allowZero ? 0 : 1;
  if (parsed == null || parsed < 0 || (!allowZero && parsed <= 0)) {
    return allowZero
        ? '$flag must be a number >= $minimum'
        : '$flag must be a number greater than 0';
  }
  return null;
}

String? _resetError(String? raw) {
  if (raw == null || raw.trim().isEmpty) {
    return '--reset is required; $manualResetFormatHint';
  }
  if (parseManualReset(raw) != null) return null;
  return '--reset: could not read "${_shown(raw)}"; $manualResetFormatHint';
}

String _textError(String flag) =>
    '$flag must be plain text, at most 128 characters';

String _shownNumber(double value) => value == value.roundToDouble()
    ? value.round().toString()
    : value.toString();

String _shown(String raw) {
  final clean = raw.trim().replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
  if (clean.length <= 64) return clean;
  return '${clean.substring(0, 61)}...';
}

const _maxManualQuotaBytes = 256 * 1024;

String _key(String provider, String account) => '$provider\x00$account';

int _compareEntries(ManualQuotaEntry a, ManualQuotaEntry b) {
  final provider = a.provider.compareTo(b.provider);
  if (provider != 0) return provider;
  return a.account.compareTo(b.account);
}

String? _text(Object? value) {
  final text = value?.toString().trim();
  if (text == null || text.isEmpty || text.length > 128) return null;
  if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(text)) return null;
  return text;
}

double? _finite(Object? value) {
  final parsed = switch (value) {
    num n => n.toDouble(),
    String s => double.tryParse(s.trim()),
    _ => null,
  };
  return parsed != null && parsed.isFinite ? parsed : null;
}

int? _int(Object? value) {
  final parsed = switch (value) {
    int n => n,
    num n => n.toInt(),
    String s => int.tryParse(s.trim()),
    _ => null,
  };
  return parsed != null && parsed >= 0 ? parsed : null;
}
