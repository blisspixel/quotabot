part of '../../parsing.dart';

// --- Higgsfield -------------------------------------------------------------

/// Parsed balance and plan snapshot from `higgsfield account status --json`.
class HiggsfieldAccountStatus {
  final double credits;
  final String? email;
  final String? plan;

  const HiggsfieldAccountStatus({
    required this.credits,
    this.email,
    this.plan,
  });
}

/// Latest subscription grant from `higgsfield account transactions --json`.
class HiggsfieldSubscriptionGrant {
  final double credits;
  final int? createdAt;

  const HiggsfieldSubscriptionGrant({
    required this.credits,
    this.createdAt,
  });
}

const int _maxHiggsfieldAccountLength = 256;
const int _maxHiggsfieldPlanLength = 64;

String? _sanitizedHiggsfieldField(dynamic raw, int maxLength) {
  if (raw is! String) return null;
  final clean = stripTerminalControl(raw).trim();
  if (clean.isEmpty || clean.length > maxLength) return null;
  return clean;
}

/// Parses `higgsfield account status --json`. Fails closed (returns null) when
/// `credits` is missing, non-numeric, non-finite, or negative.
HiggsfieldAccountStatus? parseHiggsfieldAccountStatus(dynamic raw) {
  if (raw is! Map) return null;
  final rawCredits = raw['credits'];
  if (rawCredits is! num) return null;
  final credits = rawCredits.toDouble();
  if (!credits.isFinite || credits < 0) return null;
  final email = _sanitizedHiggsfieldField(
    raw['email'],
    _maxHiggsfieldAccountLength,
  );
  final plan = _sanitizedHiggsfieldField(
    raw['subscription_plan_type'] ?? raw['plan_type'],
    _maxHiggsfieldPlanLength,
  );
  return HiggsfieldAccountStatus(
    credits: credits,
    email: email,
    plan: plan,
  );
}

/// Extracts the most recent positive subscription grant from
/// `higgsfield account transactions --json`.
HiggsfieldSubscriptionGrant? parseHiggsfieldLatestSubscriptionGrant(
    dynamic raw) {
  if (raw is! Map) return null;
  final items = raw['items'];
  if (items is! List) return null;
  HiggsfieldSubscriptionGrant? latest;
  for (final item in items) {
    if (item is! Map) continue;
    final action = item['action']?.toString().trim().toLowerCase();
    if (action != 'grant') continue;
    final displayName = item['display_name']?.toString().trim().toLowerCase();
    if (displayName == null || !displayName.contains('subscription')) {
      continue;
    }
    final rawCredits = item['credits'];
    if (rawCredits is! num) continue;
    final credits = rawCredits.toDouble();
    if (!credits.isFinite || credits <= 0) continue;
    final createdAt = parseIsoToEpoch(item['created_at']);
    if (latest == null) {
      latest = HiggsfieldSubscriptionGrant(
        credits: credits,
        createdAt: createdAt,
      );
      continue;
    }
    if (createdAt != null &&
        (latest.createdAt == null || createdAt > latest.createdAt!)) {
      latest = HiggsfieldSubscriptionGrant(
        credits: credits,
        createdAt: createdAt,
      );
    }
  }
  return latest;
}

/// Formats credit balances cleanly with thousands separators and trimmed
/// fractional zeros (for example `3008.25 -> 3,008.25`, `3000.0 -> 3,000`).
String formatHiggsfieldCredits(double credits) {
  final fixed = credits.toStringAsFixed(2);
  final dot = fixed.indexOf('.');
  final whole = dot == -1 ? fixed : fixed.substring(0, dot);
  var fraction = dot == -1 ? '' : fixed.substring(dot + 1);
  while (fraction.endsWith('0')) {
    fraction = fraction.substring(0, fraction.length - 1);
  }
  final grouped = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) grouped.write(',');
    grouped.write(whole[i]);
  }
  return fraction.isEmpty ? grouped.toString() : '$grouped.$fraction';
}

/// Concise primary status line displayed across CLI and desktop cards.
String higgsfieldStatusLine(HiggsfieldAccountStatus status) {
  final formatted = formatHiggsfieldCredits(status.credits);
  final plan = status.plan;
  if (plan != null && plan.isNotEmpty) {
    return '$formatted credits remaining ($plan)';
  }
  return '$formatted credits remaining';
}

const List<String> _higgsfieldUtcMonths = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

String _formatHiggsfieldUtcMonthDay(int epochSeconds) {
  final dt = DateTime.fromMillisecondsSinceEpoch(
    epochSeconds * 1000,
    isUtc: true,
  );
  return '${_higgsfieldUtcMonths[dt.month - 1]} ${dt.day}';
}

/// Supplemental detail lines explaining recent subscription grants and coding
/// route exclusion.
List<String> higgsfieldDetails(
  HiggsfieldAccountStatus status, {
  HiggsfieldSubscriptionGrant? latestGrant,
}) =>
    [
      if (latestGrant != null)
        latestGrant.createdAt == null
            ? 'Latest subscription grant: ${formatHiggsfieldCredits(latestGrant.credits)} credits'
            : 'Latest subscription grant: ${formatHiggsfieldCredits(latestGrant.credits)} credits (${_formatHiggsfieldUtcMonthDay(latestGrant.createdAt!)})',
      'Media credits (excluded from coding route)',
    ];
