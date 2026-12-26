import 'dart:math' as math;

import 'drift.dart';
import 'insights.dart';
import 'model_catalog.dart';
import 'models.dart';
import 'plan_evidence.dart';
import 'provider_ids.dart';
import 'route_receipt.dart';

export 'route_receipt.dart';

/// Routing helpers over a set of provider snapshots. Pure and side-effect free.

/// Sparse model-family allowances next to shared account windows.
///
/// Claude Fable is a plan-gated family pool, so it belongs on the glance.
/// Codex Spark is an extra named `additional_rate_limit` on the shared weekly
/// and waits for opened detail, selected `top`, and doctor. Antigravity's
/// exhaustive model table is never a glance bar. A short grouped split, where
/// one named pool is open and another is spent, is a separate glance line.
List<ModelQuota> sparseScopedModelQuotas(
  ProviderQuota quota, {
  bool glance = true,
  int? now,
}) {
  if (quota.provider != claudeProviderId && quota.provider != codexProviderId) {
    return const [];
  }
  if (quota.windows.isEmpty) return const [];
  return [
    for (final modelQuota in quota.modelQuotas)
      if (modelQuota.remainingPercent != null &&
          (!glance || isClaudeFableModelLabel(modelQuota.model)) &&
          !_scopedQuotaDuplicatesSpentBinding(quota, modelQuota, now))
        modelQuota,
  ];
}

/// True when [modelQuota] is the same spent pool the shared card already
/// named. A spent Claude weekly should not also list Fable weekly spent.
bool _scopedQuotaDuplicatesSpentBinding(
  ProviderQuota quota,
  ModelQuota modelQuota,
  int? now,
) {
  if (now == null) return false;
  final binding = bindingWindow(quota, now);
  if (binding == null) return false;
  if (quotaWindowHeadroom(quota, binding, now) > kSpentHeadroomFloor) {
    return false;
  }
  final scopedLabel = modelQuota.windowLabel;
  if (scopedLabel == null || scopedLabel.isEmpty) return true;
  return scopedLabel == binding.label;
}

/// Model rows the default human status/`doctor` line should name. Claude Fable
/// stays while the shared weekly still has room; a spent weekly does not also
/// list Fable weekly spent. Codex Spark and exhaustive Antigravity tables wait
/// for opened detail, selected `top`, JSON, and MCP.
List<ModelQuota> doctorVisibleModelQuotas(
  ProviderQuota quota, {
  int? now,
}) =>
    sparseScopedModelQuotas(quota, now: now);

/// Named Antigravity pools that disagree with each other.
///
/// The account card keeps the tightest shared window. Two to eight current
/// model rows with different remaining percents are the grouped summary, not
/// an exhaustive model table, so glance surfaces may name them. A longer list
/// stays off the glance. Spent pools also differ when their resets differ.
List<ModelQuota> disagreementModelQuotas(ProviderQuota quota, int now) {
  if (quota.provider != antigravityProviderId || quota.windows.isEmpty) {
    return const [];
  }
  final rows = <ModelQuota>[
    for (final row in quota.modelQuotas)
      if (row.remainingPercent != null &&
          row.model.trim().isNotEmpty &&
          isCurrentModelQuotaEvidenceAt(row, now))
        row,
  ];
  if (rows.length < 2 || rows.length > 8) return const [];
  var lowest = rows.first.remainingPercent!;
  var highest = lowest;
  for (final row in rows.skip(1)) {
    final remaining = row.remainingPercent!;
    if (remaining < lowest) lowest = remaining;
    if (remaining > highest) highest = remaining;
  }
  final distinctSpentResets = highest <= kSpentHeadroomFloor &&
      rows.every((row) => row.windowLabel != null && row.resetsAt != null) &&
      rows.any((row) => row.resetsAt != rows.first.resetsAt);
  if (highest - lowest < 1 && !distinctSpentResets) return const [];
  rows.sort((a, b) {
    final byRemaining = a.remainingPercent!.compareTo(b.remainingPercent!);
    if (byRemaining != 0) return byRemaining;
    return _disagreementPoolName(a).compareTo(_disagreementPoolName(b));
  });
  return rows;
}

/// Highest remaining headroom across an open named pool when the account
/// card is spent (for example Antigravity with one spent pool and another
/// still open). Null when every pool is spent or there is no pool split.
double? openDisagreementPoolHeadroom(ProviderQuota quota, int now) {
  final split = disagreementModelQuotas(quota, now);
  if (split.isEmpty) return null;
  double? best;
  for (final row in split) {
    final remaining = row.remainingPercent;
    if (remaining == null || !remaining.isFinite) continue;
    if (remaining <= kSpentHeadroomFloor) continue;
    if (best == null || remaining > best) best = remaining;
  }
  return best;
}

/// One glance line when an Antigravity model table is too long for the pool
/// split and a cluster is materially more used than the account windows.
///
/// The grouped weekly bucket can stay near zero while many catalog rows record
/// the same real spend. More than eight rows stay off the card as bars. This
/// line names that tighter cluster so the account window cannot look unused.
String? crowdedModelUsageGlance(ProviderQuota quota, int now) {
  if (quota.provider != antigravityProviderId || quota.windows.isEmpty) {
    return null;
  }
  if (disagreementModelQuotas(quota, now).isNotEmpty) return null;
  final rows = <ModelQuota>[
    for (final row in quota.modelQuotas)
      if (row.usedPercent != null &&
          row.usedPercent!.isFinite &&
          row.model.trim().isNotEmpty &&
          isCurrentModelQuotaEvidenceAt(row, now))
        row,
  ];
  if (rows.length <= 8) return null;
  var accountUsed = 0.0;
  var sawWindow = false;
  for (final window in quota.windows) {
    final used = window.percent;
    if (used == null || !used.isFinite) continue;
    sawWindow = true;
    if (used > accountUsed) accountUsed = used;
  }
  if (!sawWindow) return null;
  final groups = <int, int>{};
  for (final row in rows) {
    final bucket = row.usedPercent!.round();
    groups[bucket] = (groups[bucket] ?? 0) + 1;
  }
  int? tightest;
  var count = 0;
  for (final entry in groups.entries) {
    if (tightest == null || entry.key > tightest) {
      tightest = entry.key;
      count = entry.value;
    }
  }
  if (tightest == null || tightest - accountUsed < 1) return null;
  final noun = count == 1 ? 'model is' : 'models are';
  return '$count $noun about $tightest% used, tighter than the account window';
}

String _disagreementPoolName(ModelQuota row) {
  final window = row.windowLabel;
  if (window == null || window.isEmpty) return row.model;
  return '${row.model} $window';
}

/// Orders disagreeing Antigravity pools for human display: open pools first
/// (highest remaining headroom first), then spent pools. Keeps
/// [disagreementModelQuotas]'s lowest-remaining sort order untouched for
/// existing contracts.
List<ModelQuota> orderedDisagreementPoolsForDisplay(List<ModelQuota> rows) {
  if (rows.length <= 1) return rows;
  final open = <ModelQuota>[];
  final spent = <ModelQuota>[];
  for (final row in rows) {
    final remaining = row.remainingPercent ?? 0;
    if (remaining > kSpentHeadroomFloor) {
      open.add(row);
    } else {
      spent.add(row);
    }
  }
  open.sort((a, b) {
    final byRemaining = b.remainingPercent!.compareTo(a.remainingPercent!);
    if (byRemaining != 0) return byRemaining;
    return _disagreementPoolName(a).compareTo(_disagreementPoolName(b));
  });
  return [...open, ...spent];
}

/// One glance line for [disagreementModelQuotas].
String disagreementPoolSummary(List<ModelQuota> rows,
        {String Function(int)? spentReset}) =>
    rows.map((row) {
      final remaining = row.remainingPercent!;
      final name = _disagreementPoolName(row);
      if (remaining <= kSpentHeadroomFloor) {
        final reset = row.resetsAt;
        if (reset != null && spentReset != null) {
          return '$name: spent (${spentReset(reset)})';
        }
        return '$name: spent';
      }
      final note = row.note?.trim();
      final suffix = note != null && note.isNotEmpty ? ' ($note)' : '';
      return '$name: ${remaining.round()}% left$suffix';
    }).join('; ');

String _cappedPoolNames(List<String> names) {
  if (names.length <= 3) return names.join(', ');
  return '${names.take(3).join(', ')}, and others';
}

/// Plain route clause when model-budget headroom is looser than the account
/// card. Null when the route and the card describe the same remaining quota.
///
/// [openSuffix] attaches to the open percent, for example a burn note, so it
/// does not stick to the spent-pool sentence.
String? modelBudgetRouteClause({
  required ProviderQuota quota,
  required double routeHeadroom,
  required double? accountHeadroom,
  required int now,
  String openSuffix = '',
}) {
  if (accountHeadroom != null && routeHeadroom <= accountHeadroom + 0.5) {
    return null;
  }
  final open = <String>[];
  final spent = <String>[];
  for (final row in disagreementModelQuotas(quota, now)) {
    final remaining = row.remainingPercent!;
    final name = _disagreementPoolName(row);
    if (remaining <= kSpentHeadroomFloor) {
      if (!spent.contains(name)) spent.add(name);
    } else if ((remaining - routeHeadroom).abs() <= 0.5) {
      if (!open.contains(name)) open.add(name);
    }
  }
  if (open.isEmpty) {
    return 'an open model pool has ${routeHeadroom.round()}% left$openSuffix; '
        'the account card is tighter';
  }
  final openClause =
      '${_cappedPoolNames(open)}: ${routeHeadroom.round()}% left$openSuffix';
  if (spent.isEmpty) return openClause;
  final verb = spent.length == 1 ? 'is' : 'are';
  return '$openClause. ${_cappedPoolNames(spent)} $verb spent';
}

/// Route clause for a model-budget winner, or null when that winner's
/// headroom is the same number the account card already shows.
String? _modelBudgetRouteClauseForCandidate({
  required RouteCandidate candidate,
  required List<ProviderQuota> quotas,
  required int now,
  String openSuffix = '',
}) {
  if (candidate.bindingPool != 'model_budget' || candidate.headroom == null) {
    return null;
  }
  ProviderQuota? matched;
  for (final quota in quotas) {
    if (quota.provider == candidate.provider &&
        quota.account == candidate.account) {
      matched = quota;
      break;
    }
  }
  if (matched == null) return null;
  return modelBudgetRouteClause(
    quota: matched,
    routeHeadroom: candidate.headroom!,
    accountHeadroom: providerHeadroom(matched, now),
    now: now,
    openSuffix: openSuffix,
  );
}

/// Installed-tool footnotes for doctor. Skip anything already in the table or
/// hidden, so a cancelled Kiro does not keep advertising itself after hide.
Set<String> doctorPassiveDetectedTools({
  required Iterable<String> detected,
  required Iterable<ProviderQuota> shown,
  required Set<String> hidden,
}) {
  final shownIds = {for (final quota in shown) quota.provider};
  final hiddenIds = {
    for (final target in hidden)
      if (!target.contains('|')) target,
  };
  return {
    for (final id in detected)
      if (!shownIds.contains(id) && !hiddenIds.contains(id)) id,
  };
}

/// Cloud metadata with no windows and no failure. Local runtimes and quota
/// or error rows stay out of this bucket so a ready Ollama is not buried
/// under Cursor with no live data.
bool isIdleCloudQuota(ProviderQuota quota) {
  if (quota.isLocal) return false;
  if (quota.windows.isNotEmpty || quota.modelQuotas.isNotEmpty) return false;
  if (!quota.ok || quota.driftReason != null) return false;
  if (quota.httpStatus != null || (quota.retryAfterSeconds ?? 0) > 0) {
    return false;
  }
  return true;
}

/// Human status/`doctor` order: quota-bearing (or failing) cloud, then local
/// runtimes, then idle cloud. Collection order is preserved inside each group.
List<ProviderQuota> orderProvidersForHumanStatus(
  Iterable<ProviderQuota> providers,
) {
  final list = providers.toList(growable: false);
  if (list.length <= 1) return List.of(list);
  return [
    ...list.where((quota) => !quota.isLocal && !isIdleCloudQuota(quota)),
    ...list.where((quota) => quota.isLocal),
    ...list.where(isIdleCloudQuota),
  ];
}

/// Provenance discount for measured quota derived from one machine rather than
/// an authoritative account-wide endpoint. The value is intentionally shared
/// by passive IDE state and explicit local fallback evidence.
const double kMachineScopedEvidenceConfidenceFactor = 0.7;

/// Whether a quota window has reached its reset boundary.
bool windowHasRolledOver(QuotaWindow w, int now) =>
    w.resetsAt != null && w.resetsAt! <= now;

/// Effective used percent for a context-free window. A reset timestamp alone
/// never proves the new account-wide balance, so preserve the reported value
/// until a provider observation supplies a new window.
double windowUsedPercent(QuotaWindow w, int now) =>
    (w.percent ?? 0).clamp(0, 100).toDouble();

/// Effective remaining percent for a single quota window.
double windowHeadroom(QuotaWindow w, int now) =>
    100.0 - windowUsedPercent(w, now);

/// The spent window a passive provider should name in its out-of-quota status.
///
/// A passive provider's windows arrive in producer order, which is not severity
/// order, so inspecting only the first one can report a healthy pool while a
/// sibling pool is fully spent. Scan every window, skip any whose reset has
/// already passed (a rolled-over percentage is last-known evidence, not proof
/// the replacement pool is spent), and prefer the latest-resetting spent window
/// so the status names the pool the user waits longest for. Null when nothing is
/// currently spent.
QuotaWindow? bindingCurrentSpentWindow(List<QuotaWindow> windows, int asOf) {
  QuotaWindow? binding;
  for (final window in windows) {
    if (!window.exhausted ||
        (window.resetsAt != null && window.resetsAt! <= asOf)) {
      continue;
    }
    if (binding == null ||
        (binding.resetsAt != null &&
            (window.resetsAt == null ||
                window.resetsAt! > binding.resetsAt!))) {
      binding = window;
    }
  }
  return binding;
}

/// Whether [w] can be treated as reset for this exact quota observation.
///
/// Reset metadata identifies the end of the observed pool, but it does not say
/// what happened afterward on this or another device. A provider quota is only
/// current again once a new observation supplies its next window, so quota-aware
/// display and routing never synthesize zero usage at the boundary.
bool quotaWindowHasRolledOver(
  ProviderQuota quota,
  QuotaWindow w,
  int now,
) =>
    false;

/// Used percent for [w], preserving the last observed value when [quota] is
/// stale or otherwise untrusted.
double quotaWindowUsedPercent(
  ProviderQuota quota,
  QuotaWindow w,
  int now,
) =>
    quotaWindowHasRolledOver(quota, w, now)
        ? 0.0
        : (w.percent ?? 0).clamp(0, 100).toDouble();

/// Remaining percent for [w] under [quota]'s evidence trust state.
double quotaWindowHeadroom(
  ProviderQuota quota,
  QuotaWindow w,
  int now,
) =>
    100.0 - quotaWindowUsedPercent(quota, w, now);

/// A passive-local metered read (Kiro, Cursor, Windsurf state files) whose window
/// has already passed its reset cannot be trusted as a fresh full balance. The
/// local file predates the reset and quotabot never observed the refresh, so the
/// post-reset usage is unknown; presenting it as a confident 100% free asserts
/// more than the evidence supports. Such a read is marked stale with a caveat, so
/// routing declines to rely on it and the glance shows it as a last-known value
/// rather than a live one. Authoritative and this-machine reads are not changed
/// by this passive-specific helper: the shared trust boundary already makes any
/// observation with a passed reset unavailable until a fresh response names the
/// current pool.
ProviderQuota flagStalePassiveRolloverEvidence(ProviderQuota q, int now) {
  if (q.sourceClass != ProviderSourceClass.passiveLocalEvidence) return q;
  if (!q.ok || q.stale || q.windows.isEmpty) return q;
  int? lastPassedReset;
  for (final w in q.windows) {
    final r = w.resetsAt;
    if (r != null &&
        r <= now &&
        (lastPassedReset == null || r > lastPassedReset)) {
      lastPassedReset = r;
    }
  }
  if (lastPassedReset == null) return q;
  return q.asStale(
    'local usage predates its reset (${_passiveRolloverAgeLabel(lastPassedReset, now)}); '
    'open ${q.displayName} to confirm current headroom',
  );
}

String _passiveRolloverAgeLabel(int then, int now) {
  final secs = now - then;
  if (secs < 3600) return 'under 1h ago';
  final hours = secs ~/ 3600;
  if (hours < 24) return '${hours}h ago';
  return '${secs ~/ 86400}d ago';
}

/// The windows worth showing at a glance: those with real usage. A fully
/// available short window (a 5-hour rate limit sitting at 0% used) carries no
/// information next to the longer window that is the actual binding constraint,
/// so it is hidden until it has been drawn on. When nothing has been used yet,
/// all windows are returned, so an all-fresh account still shows its picture
/// rather than nothing.
List<QuotaWindow> visibleWindows(List<QuotaWindow> windows, int now) {
  final used = windows.where((w) => windowUsedPercent(w, now) > 0.5).toList();
  return used.isEmpty ? windows : used;
}

/// Returns the currently active reservation discount for a provider account.
typedef LeaseDiscountProvider = double Function(
    String provider, String account);

double _noLeaseDiscount(String provider, String account) => 0;

/// Remaining headroom for a provider as a percent (0..100), governed by its
/// most constrained window. A passed reset preserves the last observed value
/// until a new provider observation names the next window. Returns null when
/// the provider has no usable windows.
double? providerHeadroom(ProviderQuota q, int now) {
  if (q.windows.isEmpty) return null;
  double minRemaining = 100;
  for (final w in q.windows) {
    final percent = w.percent;
    if (percent == null || !percent.isFinite || percent < 0 || percent > 100) {
      return null;
    }
    final remaining = quotaWindowHeadroom(q, w, now);
    if (remaining < minRemaining) minRemaining = remaining;
  }
  return minRemaining;
}

/// The provider with the most remaining headroom, for choosing where to route
/// work. Local runtimes are excluded (they read 100% and would always win; use
/// [suggestRoute] for fallback logic). Stale or integrity-rejected snapshots
/// and providers at or below the spent floor are excluded: they are evidence,
/// not current usable capacity.
ProviderQuota? providerWithMostHeadroom(List<ProviderQuota> quotas, int now) {
  ProviderQuota? best;
  double bestHeadroom = -1;
  for (final q in quotas) {
    if (q.isLocal) continue;
    final availability = providerCheckAvailability(q, now);
    if (!availability.available) continue;
    final h = availability.headroom;
    if (h != null && h > kSpentHeadroomFloor && h > bestHeadroom) {
      bestHeadroom = h;
      best = q;
    }
  }
  return best;
}

/// Availability of a single provider: usable when a fresh snapshot has more
/// than [kSpentHeadroomFloor] headroom left. Stale cached windows still return
/// their last-known headroom and reset for display, but they are not reported
/// as currently available.
/// When spent, `resetsAt` is when it becomes usable again, which is the reset of
/// the window that clears last, not the soonest (see [bindingWindow]).
({bool available, double? headroom, int? resetsAt}) providerAvailability(
  ProviderQuota q,
  int now,
) {
  final h = providerHeadroom(q, now);
  if (h == null) return (available: false, headroom: null, resetsAt: null);
  return (
    available: !q.requestAdmission.blocksRequests &&
        isTrustedQuotaEvidenceAt(q, now) &&
        h > kSpentHeadroomFloor,
    headroom: h,
    resetsAt: bindingWindow(q, now)?.resetsAt,
  );
}

/// Pool-aware availability for check, headroom, report, and MCP inspection.
///
/// Preserves [providerAvailability] for strict account-card semantics while
/// recognizing when an authoritative multi-pool provider (such as Antigravity)
/// has a spent binding window alongside an open named pool.
({bool available, double? headroom, int? resetsAt, bool partialPool})
    providerCheckAvailability(
  ProviderQuota q,
  int now,
) {
  final base = providerAvailability(q, now);
  if (base.available ||
      q.requestAdmission.blocksRequests ||
      !isTrustedQuotaEvidenceAt(q, now)) {
    return (
      available: base.available,
      headroom: base.headroom,
      resetsAt: base.resetsAt,
      partialPool: false,
    );
  }
  final openPool = openDisagreementPoolHeadroom(q, now);
  if (openPool == null) {
    return (
      available: false,
      headroom: base.headroom,
      resetsAt: base.resetsAt,
      partialPool: false,
    );
  }
  final openResets = <int>{};
  for (final row in disagreementModelQuotas(q, now)) {
    final remaining = row.remainingPercent;
    if (remaining == null || (remaining - openPool).abs() > 0.5) continue;
    final reset = row.resetsAt;
    if (reset != null) openResets.add(reset);
  }
  return (
    available: true,
    headroom: openPool,
    resetsAt: openResets.length == 1 ? openResets.single : null,
    partialPool: true,
  );
}

/// Selects one account for a provider-name availability check. An exact
/// [account] keeps the caller's existing account-specific behavior. Without an
/// account, current usable evidence wins, then current but unavailable evidence,
/// then remaining headroom, with the account key as the stable tie-breaker.
/// This keeps CLI, MCP, and loopback HTTP checks deterministic and prevents a
/// spent first account from hiding a later healthy account.
ProviderQuota? bestProviderAccountForCheck(
  Iterable<ProviderQuota> matches,
  int now, {
  String? account,
}) {
  final candidates = matches.toList();
  if (account != null) {
    for (final candidate in candidates) {
      if (candidate.account == account) return candidate;
    }
    return null;
  }
  if (candidates.isEmpty) return null;

  bool available(ProviderQuota quota) => quota.isLocal
      ? isLocalRuntimeAvailableAt(quota, now)
      : providerCheckAvailability(quota, now).available;
  bool current(ProviderQuota quota) => quota.isLocal
      ? isLocalRuntimeReachableAt(quota, now)
      : isTrustedQuotaEvidenceAt(quota, now);
  double headroom(ProviderQuota quota) => quota.isLocal && available(quota)
      ? 100
      : (quota.isLocal
              ? null
              : providerCheckAvailability(quota, now).headroom) ??
          -1;

  candidates.sort((a, b) {
    final aAvailable = available(a);
    final bAvailable = available(b);
    if (aAvailable != bAvailable) return aAvailable ? -1 : 1;
    final aCurrent = current(a);
    final bCurrent = current(b);
    if (aCurrent != bCurrent) return aCurrent ? -1 : 1;
    final byHeadroom = headroom(b).compareTo(headroom(a));
    if (byHeadroom != 0) return byHeadroom;
    final byAccount = a.account.compareTo(b.account);
    if (byAccount != 0) return byAccount;
    final byCapture = b.asOf.compareTo(a.asOf);
    if (byCapture != 0) return byCapture;
    return a.sourceClass.wireName.compareTo(b.sourceClass.wireName);
  });
  return candidates.first;
}

/// Whether a local-runtime observation proves that its daemon is reachable now.
/// This says nothing about where a represented model executes: a model marked
/// cloud-offloaded by Ollama or Lemonade is reachable through the daemon but is
/// not on-device capacity.
bool isLocalRuntimeReachableAt(ProviderQuota quota, int now) =>
    quota.isLocal &&
    quota.ok &&
    !quota.stale &&
    quota.asOf > 0 &&
    quota.asOf <= now + kQuotaEvidenceClockSkewSeconds &&
    quota.sourceClassViolation == null;

/// Legacy local-runtime eligibility after known execution and generation
/// vetoes. Reachability, absent upstream declarations, and absent embedding
/// declarations do not establish positive physical execution scope.
bool isLocalRuntimeAvailableAt(ProviderQuota quota, int now) =>
    isLocalRuntimeReachableAt(quota, now) &&
    !quota.requestAdmission.blocksRequests &&
    quota.error == null &&
    quota.hasEligibleLocalGenerationModel;

/// Whether any provider can take work right now: a running local runtime, or a
/// metered subscription with headroom left. Lets a shell or agent branch on "is
/// there anywhere to route?" through the CLI exit code.
bool anyProviderUsable(List<ProviderQuota> quotas, int now) {
  for (final q in quotas) {
    if (q.isLocal) {
      if (isLocalRuntimeAvailableAt(q, now)) return true;
    } else if (providerCheckAvailability(q, now).available) {
      return true;
    }
  }
  return false;
}

/// Returns the window that is currently the binding constraint, and whose reset
/// the display and "available again" logic should show.
///
/// While the provider still has headroom, that is the tightest (lowest-headroom)
/// window. Once it is spent, the binding constraint is instead the spent window
/// that resets *last*: the provider is not usable again until every spent window
/// has rolled over, so returning the soonest reset would understate the wait and
/// could name the wrong provider to wait for. A spent window with an unknown
/// reset is treated as furthest out, since its clear time is genuinely unknown.
QuotaWindow? bindingWindow(ProviderQuota q, int now) {
  if (q.windows.isEmpty) return null;
  final headroom = providerHeadroom(q, now);
  if (headroom == null) return null;
  final spent = headroom <= kSpentHeadroomFloor;
  if (spent) {
    QuotaWindow? latest;
    for (final w in q.windows) {
      if (quotaWindowHeadroom(q, w, now) > kSpentHeadroomFloor) continue;
      if (latest == null) {
        latest = w;
        continue;
      }
      final lr = latest.resetsAt;
      if (lr == null) continue; // current pick already unknown, i.e. furthest
      final wr = w.resetsAt;
      if (wr == null || wr > lr) latest = w;
    }
    return latest;
  }
  QuotaWindow? worst;
  double minRem = 100;
  for (final w in q.windows) {
    final remaining = quotaWindowHeadroom(q, w, now);
    if (worst == null || remaining < minRem) {
      minRem = remaining;
      worst = w;
    }
  }
  return worst;
}

/// When a provider has collapsed to a spent binding window, the still-usable
/// longer window whose status the user still needs, or null.
///
/// A spent *short* window (a 5-hour cap) clears soon, so the real question is
/// whether a *longer* window (the weekly cap) still has room after it resets.
/// Returning that window lets the display show "5h spent, resets 3h" alongside
/// "weekly 42% used" instead of hiding the weekly entirely. The reverse case - a
/// spent weekly with a healthy 5-hour - returns null, because a green short
/// window under a spent long one is unusable and must stay hidden (the same
/// reason [bindingWindow] collapses it).
///
/// "Longer" is the named period when both labels are known (`5h` < `weekly`),
/// not the reset clock. A leftover 5h that happens to reset after a spent
/// weekly is still unusable. Reset order is only the fallback when a label is
/// not a known period. An unknown reset is not evidence of a longer period
/// (unlike in [bindingWindow], where an unknown clear time is conservatively
/// the longest wait), so a null-reset healthy window is never resurfaced under
/// a spent one. When several qualify, the latest-resetting one wins.
QuotaWindow? secondaryVisibleWindow(ProviderQuota q, int now) {
  final binding = bindingWindow(q, now);
  if (binding == null) return null;
  final headroom = providerHeadroom(q, now);
  if (headroom == null || headroom > kSpentHeadroomFloor) return null;
  final bindingReset = binding.resetsAt;
  final bindingRank = quotaWindowPeriodRank(binding.label);
  QuotaWindow? best;
  for (final w in q.windows) {
    if (identical(w, binding)) continue;
    if (quotaWindowHeadroom(q, w, now) <= kSpentHeadroomFloor) continue;
    if (!_isLongerQuotaWindow(
      candidate: w,
      bindingRank: bindingRank,
      bindingReset: bindingReset,
    )) {
      continue;
    }
    final wr = w.resetsAt;
    if (best == null ||
        (wr != null && (best.resetsAt == null || wr > best.resetsAt!))) {
      best = w;
    }
  }
  return best;
}

/// Known quota periods in hours, so a spent weekly never resurfaces a leftover
/// 5h just because that shorter pool resets later.
int? quotaWindowPeriodRank(String label) {
  final slug = label.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
  return switch (slug) {
    '5h' || '5hour' || 'fivehour' || 'session' => 5,
    'daily' || '1d' || '24h' => 24,
    'weekly' || '7d' || '7day' => 168,
    'monthly' || '30d' => 720,
    _ => null,
  };
}

bool _isLongerQuotaWindow({
  required QuotaWindow candidate,
  required int? bindingRank,
  required int? bindingReset,
}) {
  final candidateRank = quotaWindowPeriodRank(candidate.label);
  if (bindingRank != null && candidateRank != null) {
    return candidateRank > bindingRank;
  }
  final wr = candidate.resetsAt;
  return wr != null && bindingReset != null && wr > bindingReset;
}

/// Windows the default `doctor` line should name.
///
/// Unused short windows stay hidden when something is used. A spent binding
/// window also hides leftover shorter bars, matching desktop and `top`: a
/// green or partly-used 5h under a spent weekly is unusable.
List<QuotaWindow> doctorVisibleWindows(ProviderQuota quota, int now) {
  final binding = bindingWindow(quota, now);
  final headroom = providerHeadroom(quota, now);
  if (binding != null && headroom != null && headroom <= kSpentHeadroomFloor) {
    final secondary = secondaryVisibleWindow(quota, now);
    return [
      binding,
      if (secondary != null) secondary,
    ];
  }
  final used = [
    for (final window in quota.windows)
      if (_doctorWindowHasSignal(quota, window, now)) window,
  ];
  return used.isEmpty ? quota.windows : used;
}

bool _doctorWindowHasSignal(
  ProviderQuota quota,
  QuotaWindow window,
  int now,
) {
  final percent = window.percent;
  return percent == null ||
      !percent.isFinite ||
      percent < 0 ||
      percent > 100 ||
      quotaWindowUsedPercent(quota, window, now) > 0.5;
}

/// A ranked candidate in a routing suggestion.
class RouteCandidate {
  final int? sharedFromCaptureAt;
  final LocalRouteModelAdvice? localModel;
  final String provider;
  final String account;
  final String? plan;
  final String? source;
  final ProviderSourceClass sourceClass;
  final bool isLocal;
  final int asOf;
  final bool perMachine;

  /// Remaining headroom percent (0..100). Local runtimes report 100.
  final double? headroom;

  /// Forward-looking headroom after discounting recent burn over the routing
  /// lead time: `clamp(headroom - max(0, burnPerHour) * leadHours, 0, 100)`.
  /// Equals [headroom] when no burn signal is available. Ranking and the comfort
  /// gate use this; [available] still reflects present [headroom].
  final double? effectiveHeadroom;

  /// Recent burn in percent of quota per hour used to discount [headroom], when
  /// history was available. Null when unknown; never set for local runtimes.
  final double? burnPerHour;

  /// Temporary routing reservation discount applied to [effectiveHeadroom].
  /// Reservations do not mutate provider data; they only nudge parallel callers
  /// away from the same currently attractive account.
  final double leaseDiscount;

  /// Recent provider/account pipe-health discount applied to
  /// [effectiveHeadroom], derived from local LiteLLM failure/throttle metadata
  /// or native provider metadata diagnostics. It is additive and fail-soft: raw
  /// [headroom] and [available] still reflect quota truth, while ranking
  /// accounts for likely request success.
  final double pipeDiscount;

  /// Standard error of [burnPerHour], when estimable. Null for local runtimes or
  /// when there were too few history points to estimate it.
  final double? burnSe;

  /// Probability the binding window is spent before it resets (0..1), from a
  /// first-passage forecast. Null when burn, its error, or the reset are unknown.
  final double? strandProbability;

  /// How much to trust this candidate's numbers, in (0, 1]: a blend of freshness
  /// (cached reads count less) and burn-estimate sample adequacy.
  final double? confidence;

  /// Confidence-weighted runway score used to rank metered subscriptions. Higher
  /// means a better risk-adjusted candidate. Null for local runtimes, which are
  /// handled by the explicit fallback and local-first policy instead of this
  /// subscription score.
  final double? routingScore;

  /// Risk-adjusted runway in hours before confidence is applied. This is the
  /// direct optimizer quantity behind [routingScore]; exposing it keeps the
  /// public score auditable instead of opaque.
  final double? runwayHours;

  /// Projected included quota percent that would expire unused at reset, when
  /// recent burn and a future reset make that measurable.
  final double? projectedWastePercent;

  /// Multiplier applied to the runway score to lean into measured quota that is
  /// likely to expire unused. Omitted when no boost applies.
  final double? wasteBoost;

  /// Caller-supplied relative cost penalty for this metered subscription. This
  /// is not inferred by quotabot and is omitted unless an explicit caller policy
  /// provides it.
  final double? costPenalty;

  /// Multiplier applied to discount costly routes when an explicit cost policy
  /// is active. Omitted when no discount applies.
  final double? costDiscount;

  /// Reset epoch of the binding window, when known.
  final int? resetsAt;

  /// Stable label of the quota pool that constrained this candidate.
  final String? bindingPool;

  /// True when the default provider-route capability floor has no matching
  /// catalog model for this provider/account.
  final bool capabilityLimited;

  /// True when a matching capable model exists, but its model-specific budget
  /// gate is not usable now.
  final bool capabilityBudgetLimited;

  final bool stale;

  /// Why fresh provider evidence was rejected. Headroom is last-trusted and
  /// stale when available, or null for a migrated legacy quarantine.
  final String? driftReason;

  /// Epoch seconds when [driftReason] was observed.
  final int? driftObservedAt;

  /// True when usable right now: local, or fresh cloud headroom above the
  /// "spent" floor. Stale cached cloud quotas are last-known evidence and are
  /// not available.
  final bool available;

  /// Shared or capability-scoped admission for the requested route.
  final RequestAdmission requestAdmission;

  /// Observed local-runtime readiness used by quota-stretch routing. Null for
  /// cloud candidates or unknown load state, `loaded` when an eligible model
  /// is resident, and `cold` when all eligible models are observed unloaded.
  final String? localReadiness;

  const RouteCandidate({
    this.sharedFromCaptureAt,
    this.localModel,
    required this.provider,
    required this.account,
    required this.plan,
    required this.source,
    required this.sourceClass,
    required this.isLocal,
    required this.asOf,
    required this.perMachine,
    required this.headroom,
    required this.effectiveHeadroom,
    required this.resetsAt,
    required this.stale,
    required this.available,
    this.requestAdmission = RequestAdmission.notReported,
    this.localReadiness,
    this.bindingPool,
    this.driftReason,
    this.driftObservedAt,
    this.leaseDiscount = 0,
    this.pipeDiscount = 0,
    this.burnPerHour,
    this.burnSe,
    this.strandProbability,
    this.confidence,
    this.routingScore,
    this.runwayHours,
    this.projectedWastePercent,
    this.wasteBoost,
    this.costPenalty,
    this.costDiscount,
    this.capabilityLimited = false,
    this.capabilityBudgetLimited = false,
  });

  Map<String, dynamic> toJson() => {
        if (sharedFromCaptureAt != null && !stale)
          'shared_from_capture_at': sharedFromCaptureAt,
        if (localModel != null) 'local_model': localModel!.toJson(),
        'provider': provider,
        'account': account,
        if (plan != null) 'plan': plan,
        'source_class': sourceClass.wireName,
        'local': isLocal,
        'headroom_percent': headroom,
        'effective_headroom_percent': effectiveHeadroom,
        if (leaseDiscount > 0) 'lease_discount_percent': leaseDiscount,
        if (pipeDiscount > 0) 'pipe_discount_percent': pipeDiscount,
        if (burnPerHour != null) 'burn_percent_per_hour': burnPerHour,
        if (burnSe != null) 'burn_se_percent_per_hour': burnSe,
        if (strandProbability != null) 'strand_probability': strandProbability,
        if (confidence != null) 'confidence': confidence,
        if (routingScore != null) 'routing_score': routingScore,
        if (runwayHours != null) 'runway_hours': runwayHours,
        if (projectedWastePercent != null)
          'projected_waste_percent':
              double.parse(projectedWastePercent!.toStringAsFixed(1)),
        if (wasteBoost != null)
          'waste_boost': double.parse(wasteBoost!.toStringAsFixed(4)),
        if (costPenalty != null)
          'cost_penalty': double.parse(costPenalty!.toStringAsFixed(4)),
        if (costDiscount != null)
          'cost_discount': double.parse(costDiscount!.toStringAsFixed(4)),
        if (capabilityLimited) 'capability_limited': true,
        if (capabilityBudgetLimited) 'capability_budget_limited': true,
        if (bindingPool != null) 'binding_pool': bindingPool,
        if (resetsAt != null) 'resets_at': resetsAt,
        'stale': stale,
        if (driftReason != null) 'drift_reason': driftReason,
        if (driftObservedAt != null) 'drift_observed_at': driftObservedAt,
        'available': available,
        if (requestAdmission != RequestAdmission.notReported)
          'request_admission': requestAdmission.wireName,
        if (localReadiness != null) 'local_readiness': localReadiness,
      };

  bool get isManual => source == providerQuotaManualSource;

  String get spendClass => isLocal
      ? 'local'
      : isManual
          ? 'manual'
          : kQuotaPlanProviders.contains(provider)
              ? 'quota plan'
              : 'metered plan';

  String get spendClassWire => spendClass.replaceAll(' ', '_');

  /// True only for measured included-subscription capacity. Manual entries and
  /// providers catalogued outside the included-quota envelope never satisfy a
  /// quota-stretch threshold.
  bool get isMeasuredQuotaPlan =>
      !isLocal && !isManual && spendClassWire == 'quota_plan';

  String get spendRisk => switch (spendClassWire) {
        'local' => 'runtime_unverified',
        'manual' => 'self_reported',
        'quota_plan' => 'quota_plan',
        _ => 'metered',
      };
}

/// The closed set of fail-soft fallback actions quotabot can recommend.
enum RouteFallbackKind {
  local('local'),
  soonestReset('soonest_reset'),
  passthrough('passthrough');

  final String wireName;

  const RouteFallbackKind(this.wireName);
}

/// The fail-soft next step in a [RouteSuggestion]: what to do if the caller
/// skips the recommendation, or there is no usable recommendation at all. Always
/// present, so quotabot never leaves a caller without an actionable answer.
class RouteFallback {
  final RouteFallbackKind kind;

  /// The local runtime, or the soonest-resetting provider, when applicable.
  final String? provider;

  /// Reset epoch of [provider], for the 'soonest_reset' kind.
  final int? resetsAt;

  /// One-line human explanation.
  final String reason;

  const RouteFallback({
    required this.kind,
    this.provider,
    this.resetsAt,
    required this.reason,
  });

  Map<String, dynamic> toJson() => {
        'kind': kind.wireName,
        if (provider != null) 'provider': provider,
        if (resetsAt != null) 'resets_at': resetsAt,
        'reason': reason,
      };
}

/// A routing recommendation: which provider to use next, ranked alternatives,
/// a short human reason, and a guaranteed fail-soft [fallback]. Pure result of
/// [suggestRoute].
class RouteSuggestion {
  /// The recommended provider, or null when nothing is usable.
  final RouteCandidate? recommended;

  /// All candidates, best first. Subscriptions ranked by headroom, then locals.
  final List<RouteCandidate> ranked;

  /// One-line human explanation of the recommendation.
  final String reason;

  /// Stable, low-cardinality outcome that explains which policy branch won.
  final RouteDecisionCode decisionCode;

  /// True when the recommendation is a local fallback because every metered
  /// subscription is spent or below the comfort threshold.
  final bool usingLocalFallback;

  /// Always-present next step if the recommendation is skipped or null.
  final RouteFallback fallback;

  /// Epoch seconds the decision was made, for provenance (callers can age it).
  final int asOf;

  /// The risk aversion used: 0 ranks on mean headroom, higher discounts
  /// uncertain (high burn-error) providers more. Echoed so callers know the mode.
  final double riskZ;

  /// The routing policy used for this decision. `balanced` preserves the normal
  /// paid-headroom-first behavior, `local_first` uses local capacity whenever
  /// possible, and `quota_stretch` keeps measured included quota above its
  /// reserve threshold before moving to an on-device runtime.
  final String routingPolicy;

  /// Effective-headroom reserve used by the opt-in quota-stretch policy. The
  /// value is echoed even when another policy is active so callers can inspect
  /// the complete bounded policy configuration.
  final double quotaStretchThreshold;

  /// Weight applied to the projected-waste multiplier in the routing score.
  final double wasteWeight;

  /// Projected-waste floor required before a route gets a waste boost.
  final double wasteThresholdPercent;

  /// Reset horizon, in hours, for projected-waste route boosting.
  final int wasteMaxHours;

  /// Weight applied to caller-supplied cost penalties in the routing score.
  final double costWeight;

  /// Effective-headroom floor required for the normal comfortable route.
  final double comfortThreshold;

  /// Planning horizon used for the burn and risk adjustment.
  final double leadHours;

  /// Provenance of the snapshot evaluated by this decision.
  final String snapshotSource;
  final int? snapshotAsOf;
  final bool snapshotStale;

  const RouteSuggestion({
    required this.recommended,
    required this.ranked,
    required this.reason,
    required this.decisionCode,
    required this.usingLocalFallback,
    required this.fallback,
    required this.asOf,
    required this.riskZ,
    this.routingPolicy = 'balanced',
    this.quotaStretchThreshold = kDefaultQuotaStretchThreshold,
    this.wasteWeight = kDefaultRoutingWasteWeight,
    this.wasteThresholdPercent = kDefaultExpiringQuotaWasteThreshold,
    this.wasteMaxHours = kDefaultExpiringQuotaMaxHours,
    this.costWeight = kDefaultRoutingCostWeight,
    this.comfortThreshold = 15,
    this.leadHours = 1,
    this.snapshotSource = 'live',
    this.snapshotAsOf,
    this.snapshotStale = false,
  });

  /// A shared plain-language answer to what won, why, evidence trust and age,
  /// spend classification, and the fail-soft fallback.
  String get explanation {
    final parts = <String>[reason];
    final winner = recommended;
    if (winner != null) {
      final age = (asOf - winner.asOf).clamp(0, 1 << 31).toInt();
      final state = switch (snapshotSource) {
        'disk' => 'cached disk',
        'memory' => 'cached memory',
        'simulation' => 'simulation',
        _ => winner.driftReason != null
            ? 'provider drift'
            : winner.stale
                ? 'cached'
                : winner.sharedFromCaptureAt != null
                    ? 'live shared'
                    : 'live',
      };
      final ageLabel = age < 1 ? 'just now' : 'captured ${age}s ago';
      parts.add(
        'Evidence: $state ${winner.sourceClass.label}, $ageLabel.',
      );
      if (winner.bindingPool != null && winner.bindingPool != 'model_budget') {
        parts.add('Binding pool: ${winner.bindingPool}.');
      }
      parts.add(switch (winner.spendRisk) {
        'runtime_unverified' =>
          'Spend: runtime classified; execution location and cost are not independently verified.',
        'self_reported' => 'Spend: self-reported manual budget.',
        'quota_plan' => 'Spend: measured quota-plan budget.',
        _ => 'Spend: metered plan; this route may create metered spend.',
      });
      if (winner.localModel != null && fallback.provider != winner.provider) {
        parts.add(winner.localModel!.reason);
      }
    }
    parts.add('Fallback: ${fallback.reason}');
    return parts.join(' ');
  }

  RouteDecisionReceipt get receipt => _decisionReceiptFor(this);

  Map<String, dynamic> toJson() => {
        'schema': 'quotabot.suggest.v1',
        'as_of': asOf,
        'decision_code': decisionCode.wireName,
        'risk_z': riskZ,
        'routing_policy': routingPolicy,
        'quota_stretch_threshold_percent': quotaStretchThreshold,
        'waste_weight': wasteWeight,
        'waste_threshold_percent': wasteThresholdPercent,
        'waste_max_hours': wasteMaxHours,
        'cost_weight': costWeight,
        'recommended': recommended?.toJson(),
        'reason': reason,
        'explanation': explanation,
        'using_local_fallback': usingLocalFallback,
        'fallback': fallback.toJson(),
        'ranked': ranked.map((c) => c.toJson()).toList(),
        'receipt': receipt.toJson(),
      };
}

RouteDecisionReceipt _decisionReceiptFor(RouteSuggestion suggestion) {
  RouteCandidateReceipt candidateReceipt(RouteCandidate candidate) {
    final raw = candidate.headroom;
    final effective = candidate.effectiveHeadroom;
    final adjustments = <RouteAdjustmentReceipt>[];
    if (raw != null && effective != null) {
      final burnRisk =
          raw - effective - candidate.leaseDiscount - candidate.pipeDiscount;
      if (burnRisk > 0.0001) {
        adjustments.add(RouteAdjustmentReceipt(
          kind: RouteAdjustmentKind.burnRisk,
          value: burnRisk,
        ));
      }
    }
    if (candidate.leaseDiscount > 0) {
      adjustments.add(RouteAdjustmentReceipt(
        kind: RouteAdjustmentKind.lease,
        value: candidate.leaseDiscount,
      ));
    }
    if (candidate.pipeDiscount > 0) {
      adjustments.add(RouteAdjustmentReceipt(
        kind: RouteAdjustmentKind.pipeHealth,
        value: candidate.pipeDiscount,
      ));
    }
    final confidence = candidate.confidence;
    if (confidence != null && confidence < 0.9999) {
      adjustments.add(RouteAdjustmentReceipt(
        kind: RouteAdjustmentKind.confidence,
        value: confidence,
      ));
    }
    final wasteBoost = candidate.wasteBoost;
    if (wasteBoost != null && wasteBoost > 1) {
      adjustments.add(RouteAdjustmentReceipt(
        kind: RouteAdjustmentKind.projectedWaste,
        value: wasteBoost,
      ));
    }
    final costDiscount = candidate.costDiscount;
    if (costDiscount != null && costDiscount < 1) {
      adjustments.add(RouteAdjustmentReceipt(
        kind: RouteAdjustmentKind.cost,
        value: costDiscount,
      ));
    }

    final confidenceReasons = <String>[];
    if (candidate.driftReason != null) {
      confidenceReasons.add('provider_drift');
    }
    if (candidate.stale) confidenceReasons.add('stale_evidence');
    if (candidate.perMachine) confidenceReasons.add('machine_scoped');
    if (candidate.isManual) confidenceReasons.add('self_reported');
    if (confidence != null &&
        confidence < 0.9999 &&
        confidenceReasons.isEmpty) {
      confidenceReasons.add('limited_history_or_age');
    }
    if (confidenceReasons.isEmpty) confidenceReasons.add('no_discount');

    return RouteCandidateReceipt(
      provider: candidate.provider,
      account: candidate.account,
      sourceClass: candidate.sourceClass.wireName,
      spendClass: candidate.spendClassWire,
      spendRisk: candidate.spendRisk,
      bindingPool: candidate.bindingPool,
      rawHeadroomPercent: candidate.headroom,
      effectiveHeadroomPercent: candidate.effectiveHeadroom,
      evidenceAsOf: candidate.asOf,
      evidenceAgeSeconds:
          (suggestion.asOf - candidate.asOf).clamp(0, 1 << 31).toInt(),
      resetsAt: candidate.resetsAt,
      available: candidate.available,
      requestAdmission: candidate.requestAdmission,
      stale: candidate.stale,
      confidence: candidate.confidence,
      confidenceReasons: confidenceReasons,
      verdict: _receiptVerdict(candidate, suggestion),
      adjustments: adjustments,
    );
  }

  RouteCandidateReceipt? winner;
  final alternatives = <RouteCandidateReceipt>[];
  for (final candidate in suggestion.ranked) {
    final receipt = candidateReceipt(candidate);
    if (identical(candidate, suggestion.recommended)) {
      winner = receipt;
    } else {
      alternatives.add(receipt);
    }
  }
  final snapshotAsOf = suggestion.snapshotAsOf;
  return RouteDecisionReceipt.create(
    asOf: suggestion.asOf,
    outcome: suggestion.decisionCode,
    explanation: suggestion.explanation,
    snapshot: RouteSnapshotReceipt(
      source: suggestion.snapshotSource,
      asOf: snapshotAsOf,
      ageSeconds: snapshotAsOf == null
          ? null
          : (suggestion.asOf - snapshotAsOf).clamp(0, 1 << 31).toInt(),
      stale: suggestion.snapshotStale,
    ),
    policy: RoutePolicyReceipt(
      routing: suggestion.routingPolicy,
      spendOrder: switch (suggestion.routingPolicy) {
        'local_first' => const ['local', 'subscription'],
        'quota_stretch' => const [
            'included_subscription_above_stretch_threshold',
            'local',
            'included_subscription_below_stretch_threshold',
          ],
        _ => const ['subscription', 'local_fallback'],
      },
      comfortThresholdPercent: suggestion.comfortThreshold,
      quotaStretchThresholdPercent: suggestion.quotaStretchThreshold,
      leadHours: suggestion.leadHours,
      riskZ: suggestion.riskZ,
    ),
    winner: winner,
    alternatives: alternatives,
    fallback: RouteFallbackReceipt(
      kind: suggestion.fallback.kind.wireName,
      provider: suggestion.fallback.provider,
      resetsAt: suggestion.fallback.resetsAt,
      reason: suggestion.fallback.reason,
    ),
  );
}

RouteCandidateVerdict _receiptVerdict(
  RouteCandidate candidate,
  RouteSuggestion suggestion,
) {
  if (identical(candidate, suggestion.recommended)) {
    return RouteCandidateVerdict.selected;
  }
  if (candidate.driftReason != null) {
    return RouteCandidateVerdict.providerDrift;
  }
  if (candidate.stale) return RouteCandidateVerdict.stale;
  if (candidate.requestAdmission == RequestAdmission.denied) {
    return RouteCandidateVerdict.requestDenied;
  }
  if (candidate.requestAdmission == RequestAdmission.unresolved) {
    return RouteCandidateVerdict.requestAdmissionUnresolved;
  }
  if (candidate.capabilityLimited) {
    return RouteCandidateVerdict.noCapableModel;
  }
  if (candidate.capabilityBudgetLimited) {
    return RouteCandidateVerdict.modelBudgetSpent;
  }
  if (!candidate.available) {
    return (candidate.headroom ?? 0) <= kSpentHeadroomFloor
        ? RouteCandidateVerdict.spent
        : RouteCandidateVerdict.unavailable;
  }
  if (!candidate.isLocal &&
      (candidate.headroom ?? 0) > kSpentHeadroomFloor &&
      (candidate.effectiveHeadroom ?? 0) <= kSpentHeadroomFloor) {
    return RouteCandidateVerdict.adjustedHeadroomDepleted;
  }
  if (suggestion.routingPolicy == 'quota_stretch' &&
      !candidate.isLocal &&
      !candidate.isMeasuredQuotaPlan) {
    return RouteCandidateVerdict.outsideIncludedQuota;
  }
  if (suggestion.routingPolicy == 'quota_stretch' &&
      candidate.isMeasuredQuotaPlan &&
      (candidate.effectiveHeadroom ?? 0) < suggestion.quotaStretchThreshold) {
    return RouteCandidateVerdict.belowStretch;
  }
  if (candidate.isLocal && suggestion.recommended?.isLocal != true) {
    return RouteCandidateVerdict.localFallbackOnly;
  }
  if (!candidate.isLocal &&
      (candidate.effectiveHeadroom ?? 0) < suggestion.comfortThreshold) {
    return RouteCandidateVerdict.belowComfort;
  }
  if (suggestion.decisionCode == RouteDecisionCode.preferredProvider) {
    return RouteCandidateVerdict.lowerPreference;
  }
  return RouteCandidateVerdict.lowerRunway;
}

/// Builds the always-present fail-soft fallback from the available candidates:
/// a running local runtime if present, else the soonest-resetting subscription
/// with a known matching capability, else a passthrough to the model the caller
/// requested.
RouteFallback _fallbackFor(
  List<RouteCandidate> subs,
  List<RouteCandidate> locals,
) {
  if (locals.isNotEmpty) {
    final l = locals.first;
    return RouteFallback(
      kind: RouteFallbackKind.local,
      provider: l.provider,
      reason: 'Use ${l.provider}'
          '${l.localModel?.modelId == null ? '' : ' ${l.localModel!.modelId}'}'
          ' through its reachable local-runtime adapter; '
          'execution location and cost are not independently verified.'
          '${l.localModel == null ? '' : ' ${l.localModel!.reason}'}',
    );
  }
  final resetting = subs
      .where((c) =>
          !c.available &&
          !c.stale &&
          !c.capabilityLimited &&
          (!c.requestAdmission.blocksRequests ||
              (c.headroom ?? 0) <= kSpentHeadroomFloor) &&
          c.resetsAt != null)
      .toList()
    ..sort((a, b) => a.resetsAt!.compareTo(b.resetsAt!));
  if (resetting.isNotEmpty) {
    final s = resetting.first;
    return RouteFallback(
      kind: RouteFallbackKind.soonestReset,
      provider: s.provider,
      resetsAt: s.resetsAt,
      reason: '${s.provider} resets soonest - wait for it.',
    );
  }
  return const RouteFallback(
    kind: RouteFallbackKind.passthrough,
    reason: 'No quota signal - use the model you requested.',
  );
}

/// A short ", ~N% after burn" note when recent burn materially discounts a
/// candidate's headroom (by at least one point), else an empty string.
String _effectiveHeadroomNote(RouteCandidate c) {
  final h = c.headroom, e = c.effectiveHeadroom;
  if (h == null || e == null) return '';
  if ((c.burnPerHour == null || c.burnPerHour! <= 0) &&
      c.leaseDiscount <= 0 &&
      c.pipeDiscount <= 0) {
    return '';
  }
  if (h - e < 1) return '';
  final causes = _effectiveHeadroomCauses(c);
  return ', ~${e.round()}% after ${causes.join('/')}';
}

List<String> _effectiveHeadroomCauses(RouteCandidate c) => <String>[
      if (c.burnPerHour != null && c.burnPerHour! > 0) 'burn',
      if (c.leaseDiscount > 0) 'leases',
      if (c.pipeDiscount > 0) 'pipe',
    ];

String _localFallbackSubscriptionNote(RouteCandidate? candidate) {
  if (candidate == null) return '';
  final headroom = candidate.headroom?.round();
  if (candidate.driftReason != null) {
    return headroom == null
        ? ' (${candidate.provider} provider drift has no trusted headroom)'
        : ' (${candidate.provider} provider drift; last-trusted headroom '
            '$headroom%)';
  }
  if (candidate.stale) {
    return ' (best subscription ${candidate.provider} has cached last-known '
        'headroom ${headroom ?? 0}%)';
  }
  if (candidate.requestAdmission.blocksRequests) {
    return ' (${candidate.provider} request admission is '
        '${candidate.requestAdmission.wireName}; measured headroom '
        '${headroom ?? 0}%)';
  }
  return ' (best subscription ${candidate.provider} only '
      '${headroom ?? 0}% free)';
}

/// Floor burn, in percent of quota per hour, used to convert headroom into a
/// finite runway score when burn is unknown or effectively flat.
const double _burnFloorPercentPerHour = 1.0;

/// Default use-it-or-lose-it route boost. A full projected-waste fraction raises
/// the score by 25%, enough to break ties without overriding safety gates.
const double kDefaultRoutingWasteWeight = 0.25;

/// Default caller-supplied cost penalty weight. Zero means quotabot never
/// invents cost preferences; callers must opt into cost-aware ranking.
const double kDefaultRoutingCostWeight = 0.0;

/// Maximum accepted caller-supplied cost penalty weight.
const double kMaxRoutingCostWeight = 10.0;

/// Existing balanced-policy reserve. A subscription below this effective
/// headroom is low enough that balanced routing prefers local capacity.
const double kDefaultComfortThreshold = 15.0;

/// Default quota-stretch reserve. This matches the shipped amber headroom
/// boundary: included quota at or above 25% remains usable, while a lower value
/// allows an on-device runtime to preserve the remaining subscription reserve.
const double kDefaultQuotaStretchThreshold = 25.0;

/// Caller overrides retain at least a five-point reserve above the comfort
/// floor and never abandon subscription quota while it is still green.
const double kMinQuotaStretchThreshold = 20.0;
const double kMaxQuotaStretchThreshold = 50.0;

double boundedQuotaStretchThreshold(double value) {
  if (!value.isFinite) return kDefaultQuotaStretchThreshold;
  return value
      .clamp(kMinQuotaStretchThreshold, kMaxQuotaStretchThreshold)
      .toDouble();
}

/// The optimizer provenance behind a metered subscription's route score.
class RoutingScoreBreakdown {
  /// Risk-adjusted runway before trust is applied.
  final double runwayHours;

  /// Trust multiplier applied to [runwayHours].
  final double confidence;

  /// Projected-waste fraction of remaining headroom, 0..1.
  final double wasteFraction;

  /// Use-it-or-lose-it multiplier applied after confidence.
  final double wasteBoost;

  /// Caller-supplied relative cost penalty.
  final double costPenalty;

  /// Discount multiplier applied after waste when an explicit cost policy is
  /// active. 1 means no cost discount.
  final double costDiscount;

  /// Final score used for subscription ranking.
  final double score;

  const RoutingScoreBreakdown({
    required this.runwayHours,
    required this.confidence,
    required this.wasteFraction,
    required this.wasteBoost,
    required this.costPenalty,
    required this.costDiscount,
    required this.score,
  });
}

/// Default toggle for adding the Brownian process-noise term `s_d^2 * T` to
/// forecast spread in [riskAdjustedHeadroom] and [strandProbability]. Enabled
/// by default because held-out Brier improves on the corrected calibration
/// ledger under stochastic depletion, while noiseless linear series (`s_d = 0`)
/// and `riskZ = 0` routing remain unchanged.
const bool kDefaultIncludeProcessNoise = true;

/// Forecast spread over horizon [tHours] combining parameter error (`burnSe * T`)
/// and optional Brownian process diffusion (`processSd * sqrt(T)`).
double _forecastSpread(double burnSe, double? processSd, double tHours) {
  final paramVar = burnSe * burnSe * tHours * tHours;
  final procVar = (processSd != null && processSd.isFinite && processSd > 0)
      ? processSd * processSd * tHours
      : 0.0;
  return math.sqrt(paramVar + procVar);
}

/// Headroom discounted by the expected burn over [leadHours] and, when [z] > 0
/// and a burn standard error [burnSe] is known, by [z] standard deviations of
/// forecast uncertainty (`z * sqrt(burnSe^2 * L^2 + processSd^2 * L)`). At
/// `z = 0` this is exactly `headroom - burn * leadHours`, the risk-neutral
/// effective headroom we already ship, so a caller that does not opt into risk
/// sees identical numbers.
double riskAdjustedHeadroom(
  double headroom,
  double? burn,
  double? burnSe,
  double leadHours,
  double z, {
  double? processSd,
}) {
  final lead = leadHours.isFinite && leadHours > 0 ? leadHours : 0.0;
  final b = (burn != null && burn.isFinite && burn > 0) ? burn : 0.0;
  final risk = (z.isFinite && z > 0 && burnSe != null && lead > 0)
      ? z * _forecastSpread(burnSe, processSd, lead)
      : 0.0;
  return (headroom - b * lead - risk).clamp(0.0, 100.0);
}

/// Confidence-weighted runway score for ranking metered subscriptions.
///
/// The numerator is already the risk-adjusted effective headroom after burn,
/// forecast uncertainty, and active local lease discounts. The denominator is
/// recent burn, floored so calm or unknown burn stays finite and comparable.
/// The confidence factor folds in stale reads, manual entries, and thin burn
/// estimates. Local runtimes return null because balanced routing treats them
/// as a fallback, not as metered subscriptions competing on quota runway.
double? routingScore({
  required bool isLocal,
  double? headroom,
  required double? effectiveHeadroom,
  required double? burnPerHour,
  required double? confidence,
  double? projectedWastePercent,
  double wasteWeight = kDefaultRoutingWasteWeight,
  double costPenalty = 0,
  double costWeight = kDefaultRoutingCostWeight,
}) =>
    routingScoreBreakdown(
      isLocal: isLocal,
      headroom: headroom,
      effectiveHeadroom: effectiveHeadroom,
      burnPerHour: burnPerHour,
      confidence: confidence,
      projectedWastePercent: projectedWastePercent,
      wasteWeight: wasteWeight,
      costPenalty: costPenalty,
      costWeight: costWeight,
    )?.score;

/// Returns the route score and its first optimizer components for metered
/// subscriptions. Local runtimes return null because they are handled by the
/// explicit fallback or local-first policy, not the subscription index.
RoutingScoreBreakdown? routingScoreBreakdown({
  required bool isLocal,
  double? headroom,
  required double? effectiveHeadroom,
  required double? burnPerHour,
  required double? confidence,
  double? projectedWastePercent,
  double wasteWeight = kDefaultRoutingWasteWeight,
  double costPenalty = 0,
  double costWeight = kDefaultRoutingCostWeight,
}) {
  if (isLocal || effectiveHeadroom == null) return null;
  final effective = effectiveHeadroom.clamp(0.0, 100.0).toDouble();
  final rawHeadroom = (headroom ?? effectiveHeadroom).clamp(0.0, 100.0);
  final burn = burnPerHour != null && burnPerHour.isFinite && burnPerHour > 0
      ? burnPerHour
      : _burnFloorPercentPerHour;
  final runwayHours = effective / math.max(burn, _burnFloorPercentPerHour);
  final trust = (confidence ?? 0.6).clamp(0.0, 1.0).toDouble();
  final waste = (projectedWastePercent ?? 0).clamp(0.0, 100.0).toDouble();
  final wasteFraction =
      rawHeadroom <= 0 ? 0.0 : (waste / rawHeadroom).clamp(0.0, 1.0).toDouble();
  final safeWasteWeight =
      wasteWeight.isFinite ? math.max(0.0, wasteWeight) : 0.0;
  final wasteBoost = 1 + safeWasteWeight * wasteFraction;
  final penalty =
      costPenalty.isFinite ? costPenalty.clamp(0.0, 100.0).toDouble() : 0.0;
  final weight = costWeight.isFinite
      ? costWeight.clamp(0.0, kMaxRoutingCostWeight).toDouble()
      : 0.0;
  final costDiscount = 1 / (1 + weight * penalty);
  return RoutingScoreBreakdown(
    runwayHours: runwayHours,
    confidence: trust,
    wasteFraction: wasteFraction,
    wasteBoost: wasteBoost,
    costPenalty: penalty,
    costDiscount: costDiscount,
    score: runwayHours * trust * wasteBoost * costDiscount,
  );
}

/// Probability the binding window is spent before it resets, from a Gaussian
/// first-passage approximation: `Phi((expectedBurn - headroom) / sd(T))` with
/// `T` the hours to reset and `sd(T) = sqrt((burnSe * T)^2 + (processSd)^2 * T)`
/// when [processSd] is supplied (reducing to `burnSe * T` when omitted). Null
/// when burn, its error, or the reset are unknown, or when there is no
/// positive expected burn.
double? strandProbabilityFromExpectedBurn(
  double headroom,
  double? expectedBurn,
  double? burnSe,
  int? resetsAt,
  int now, {
  double? processSd,
  bool allowZeroBurn = false,
}) {
  if (expectedBurn == null || burnSe == null || resetsAt == null) {
    return null;
  }
  if (expectedBurn < 0 || (!allowZeroBurn && expectedBurn == 0)) {
    return null;
  }
  final tHours = (resetsAt - now) / 3600.0;
  if (tHours <= 0) return null;
  final sd = _forecastSpread(burnSe, processSd, tHours);
  if (sd <= 0) return expectedBurn >= headroom ? 1.0 : 0.0;
  return _normalCdf((expectedBurn - headroom) / sd);
}

/// Probability the binding window is spent before it resets, from a constant
/// burn rate [burn]: `Phi((burn * T - headroom) / sd(T))`.
double? strandProbability(
  double headroom,
  double? burn,
  double? burnSe,
  int? resetsAt,
  int now, {
  double? processSd,
}) {
  if (burn == null || burn <= 0 || resetsAt == null) return null;
  final tHours = (resetsAt - now) / 3600.0;
  if (tHours <= 0) return null;
  return strandProbabilityFromExpectedBurn(
    headroom,
    burn * tHours,
    burnSe,
    resetsAt,
    now,
    processSd: processSd,
  );
}

/// A strand probability must reach this before it leads a forecast; below it the
/// risk is too faint to state plainly.
const double _strandMateriality = 0.15;

/// At or above this strand probability a window is judged more likely than not
/// to be spent before it resets, which is the most urgent forecast severity.
const double _strandLikely = 0.5;

/// Minimum burn (percent of quota per hour) for a runway estimate to be worth
/// stating; a window draining slower than this is effectively calm.
const double _visibleBurnPerHour = 0.5;

/// The kind of forward-looking statement a window's forecast makes.
enum ForecastKind {
  /// At material risk of being spent before it resets; the lead number is a
  /// probability.
  strand,

  /// Visibly draining but not at strand risk; the lead number is an estimated
  /// runway (hours of usage left at the current burn).
  timeToEmpty,
}

/// One window's forward-looking forecast: the shared decision behind every
/// surface's forecast note (the `top` dashboard and the desktop widget). It
/// carries the classification and the lead number, not the wording, so each
/// surface phrases it in its own register from a single source of truth. Built
/// by [classifyForecast]; null there means there is no signal to forecast.
class WindowForecast {
  final ForecastKind kind;

  /// Set when [kind] is [ForecastKind.strand]: the chance (0..1) the window is
  /// spent before it resets.
  final double? strandProbability;

  /// Set when [kind] is [ForecastKind.timeToEmpty]: estimated hours of usage
  /// left at the current burn.
  final double? hoursToEmpty;

  /// Urgency for coloring: 0 informational, 1 worth watching, 2 likely to strand.
  final int severity;

  const WindowForecast._({
    required this.kind,
    required this.severity,
    this.strandProbability,
    this.hoursToEmpty,
  });
}

/// Classifies a window's forward-looking forecast from its already-computed
/// [strandProbability] (see the function of the same name) and its current
/// [burnPerHour] and [headroom]. A material strand risk leads; otherwise a
/// visible burn gives a runway estimate; a calm window gets nothing (null), so
/// quotabot never invents a forecast where there is no signal. Pure, so the CLI
/// and the widget share one decision and differ only in how they word it.
WindowForecast? classifyForecast({
  required double? strandProbability,
  required double? burnPerHour,
  required double? headroom,
}) {
  final strand = strandProbability;
  if (strand != null && strand >= _strandMateriality) {
    return WindowForecast._(
      kind: ForecastKind.strand,
      strandProbability: strand,
      severity: strand >= _strandLikely ? 2 : 1,
    );
  }
  if (burnPerHour != null &&
      burnPerHour > _visibleBurnPerHour &&
      headroom != null &&
      headroom > 0) {
    return WindowForecast._(
      kind: ForecastKind.timeToEmpty,
      hoursToEmpty: headroom / burnPerHour,
      severity: 0,
    );
  }
  return null;
}

/// How much to trust a candidate's numbers, in (0, 1]: a stale (cached) read is
/// half-trusted, and a metered provider with a fitted burn estimate is weighted
/// by sample adequacy `n / (n + 4)` whether or not an OLS standard error exists
/// yet (so adding a third sample never drops confidence). When no fitted burn
/// sample count is available, adequacy defaults to 0.6. Local runtimes need no
/// burn, so only freshness.
double _confidence(
  ProviderQuota q,
  bool hasFittedBurn,
  int samples,
  int now,
) {
  final fresh = q.isLocal || isTrustedQuotaEvidenceAt(q, now) ? 1.0 : 0.5;
  if (q.isLocal) return fresh;
  if (q.isManual) return fresh * 0.35;
  final adequacy = hasFittedBurn && samples > 0 ? samples / (samples + 4) : 0.6;
  final provenance = q.sourceClass.isMachineScoped
      ? kMachineScopedEvidenceConfidenceFactor
      : 1.0;
  return (fresh * adequacy * provenance).clamp(0.0, 1.0).toDouble();
}

/// Standard normal CDF via the Abramowitz & Stegun 7.1.26 erf approximation
/// (max abs error ~1.5e-7), so routing needs no statistics dependency.
double _normalCdf(double x) => 0.5 * (1 + _erf(x / math.sqrt2));

double _erf(double x) {
  final sign = x < 0 ? -1.0 : 1.0;
  final ax = x.abs();
  final t = 1.0 / (1.0 + 0.3275911 * ax);
  final y = 1.0 -
      (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t -
                      0.284496736) *
                  t +
              0.254829592) *
          t *
          math.exp(-ax * ax);
  return sign * y;
}

int _compareSubscriptionCandidates(RouteCandidate a, RouteCandidate b) {
  if (a.stale != b.stale) return a.stale ? 1 : -1;
  if (a.available != b.available) return a.available ? -1 : 1;
  final score = (b.routingScore ?? -1).compareTo(a.routingScore ?? -1);
  if (score != 0) return score;
  final effective =
      (b.effectiveHeadroom ?? -1).compareTo(a.effectiveHeadroom ?? -1);
  if (effective != 0) return effective;
  final raw = (b.headroom ?? -1).compareTo(a.headroom ?? -1);
  if (raw != 0) return raw;
  final provider = a.provider.compareTo(b.provider);
  if (provider != 0) return provider;
  return a.account.compareTo(b.account);
}

/// Recommends where to route the next request.
///
/// Policy: prefer the metered subscription with the strongest risk-adjusted
/// runway score, as long as it clears [comfortThreshold] percent after burn and
/// leases (so we don't burn the last sliver of a cap). If no subscription clears
/// the threshold, recommend an available runtime-classified fallback. Adapter
/// reachability alone does not prove execution location or cost. If there is no
/// local fallback either, recommend the least-bad
/// fresh subscription that still has headroom above the spent floor; otherwise
/// the one that resets soonest. Cached stale windows remain visible in ranked
/// evidence but are never recommended as usable capacity.
///
/// The comfort gate uses *effective* headroom: present headroom
/// discounted by each provider's recent burn over the [leadHours] planning
/// horizon ([burnByProvider], percent of quota per hour). Account-scoped
/// [burnStatsByProvider] entries are preferred when present. A provider being
/// drawn down fast is therefore a less safe pick than its instantaneous headroom
/// suggests. Ranking uses [routingScore], a confidence-weighted runway derived
/// from that same effective headroom, with a modest projected-waste multiplier
/// when local burn evidence says included quota would otherwise expire unused.
/// Availability still reflects present headroom on a fresh read: a provider
/// with quota now is usable now, just ranked lower.
///
/// Local runtimes never "win" on headroom (they would always read 100%); they
/// are only chosen when the paid budget is too tight to be comfortable.
/// Among already-viable, score-ordered [viable] candidates, the one the user's
/// [preferenceOrder] ranks highest (earliest in the list wins). Returns null
/// when the preference is empty or names none of the viable providers, so the
/// caller keeps its score-based pick.
///
/// Preference reorders only genuinely viable options - the caller passes the
/// available, above-comfort set - so it can never revive an unavailable, spent,
/// or spend-blocked route; it just breaks the choice among ones already worth
/// picking. Iteration is stable and a rank must strictly improve to win, so
/// several accounts of one preferred provider keep their incoming score order.
RouteCandidate? preferredViableCandidate(
  List<RouteCandidate> viable,
  List<String> preferenceOrder,
) {
  if (preferenceOrder.isEmpty) return null;
  RouteCandidate? best;
  var bestRank = preferenceOrder.length;
  for (final c in viable) {
    final rank = preferenceOrder.indexOf(c.provider);
    if (rank >= 0 && rank < bestRank) {
      bestRank = rank;
      best = c;
    }
  }
  return best;
}

/// The capability-gate verdict for one routing candidate. A gate is only present
/// when the caller supplied capability key sets. [limited] means no catalog model
/// meets the requirement floor for this account (routed around entirely);
/// [budgetLimited] means a capable model exists but its model budget is spent.
/// [resetsAt] is the reset the candidate should surface: none while capability
/// limited, the model-budget reset while budget limited, else the normal
/// availability reset.
({bool limited, bool budgetLimited, bool blocked, int? resetsAt})
    capabilityVerdict(
  ProviderQuota q, {
  required String quotaKey,
  required Set<String>? knownQuotaKeys,
  required Set<String>? availableQuotaKeys,
  required Map<String, int> budgetResetByQuotaKey,
  required int? availabilityResetsAt,
  bool gateLocalCapabilities = false,
}) {
  // Either set alone still defines the gate; fall back to the other when one is
  // absent so a caller may supply only "known" or only "available".
  final known = knownQuotaKeys ?? availableQuotaKeys;
  final available = availableQuotaKeys ?? knownQuotaKeys;
  final hasGate = (!q.isLocal || gateLocalCapabilities) &&
      (known != null || available != null);
  final limited = hasGate && !(known?.contains(quotaKey) ?? false);
  final budgetLimited =
      hasGate && !limited && !(available?.contains(quotaKey) ?? false);
  return (
    limited: limited,
    budgetLimited: budgetLimited,
    blocked: limited || budgetLimited,
    resetsAt: limited
        ? null
        : budgetLimited
            ? budgetResetByQuotaKey[quotaKey]
            : availabilityResetsAt,
  );
}

RouteSuggestion suggestRoute(
  List<ProviderQuota> quotas,
  int now, {
  double comfortThreshold = kDefaultComfortThreshold,
  Map<String, double?> burnByProvider = const {},
  double leadHours = 1.0,
  Map<String, BurnStat> burnStatsByProvider = const {},
  double riskZ = 0,
  LeaseDiscountProvider leaseDiscountFor = _noLeaseDiscount,
  bool preferLocal = false,
  bool quotaStretch = false,
  double quotaStretchThreshold = kDefaultQuotaStretchThreshold,
  double wasteWeight = kDefaultRoutingWasteWeight,
  double wasteThresholdPercent = kDefaultExpiringQuotaWasteThreshold,
  int wasteMaxHours = kDefaultExpiringQuotaMaxHours,
  Map<String, double> costPenaltyByProvider = const {},
  double costWeight = kDefaultRoutingCostWeight,
  Map<String, double> pipePenaltyByProvider = const {},
  Set<String>? capabilityKnownQuotaKeys,
  Set<String>? capabilityAvailableQuotaKeys,
  Map<String, int> capabilityBudgetResetByQuotaKey = const {},
  Map<String, double> capabilityHeadroomByQuotaKey = const {},
  Map<String, int> capabilityHeadroomResetByQuotaKey = const {},
  Map<String, RequestAdmission> capabilityRequestAdmissionByQuotaKey = const {},
  bool gateLocalCapabilities = false,
  Map<String, String> capabilityLocalReadinessByQuotaKey = const {},
  Map<String, LocalRouteModelAdvice> localModelAdviceByQuotaKey = const {},
  List<String> preferenceOrder = const [],
  String snapshotSource = 'live',
  int? snapshotAsOf,
  bool? snapshotStale,
  bool includeProcessNoise = kDefaultIncludeProcessNoise,
}) {
  // Local-first is the stronger explicit policy when internal callers supply
  // both switches. User-facing surfaces reject that ambiguous combination.
  final useQuotaStretch = quotaStretch && !preferLocal;
  final boundedStretchThreshold =
      boundedQuotaStretchThreshold(quotaStretchThreshold);
  final activePolicy = preferLocal
      ? 'local_first'
      : useQuotaStretch
          ? 'quota_stretch'
          : 'balanced';
  final measuredProviderCounts = <String, int>{};
  for (final q in quotas) {
    if (q.isLocal || q.isManual || !isTrustedQuotaEvidenceAt(q, now)) {
      continue;
    }
    measuredProviderCounts[q.provider] =
        (measuredProviderCounts[q.provider] ?? 0) + 1;
  }

  RouteCandidate toCandidate(ProviderQuota q) {
    final a = providerAvailability(q, now);
    final binding = q.isLocal ? null : bindingWindow(q, now);
    final headroom = q.isLocal ? 100.0 : a.headroom;
    final quotaKey = quotaIdentityKeyFor(q);
    final capabilityAdmission = capabilityRequestAdmissionByQuotaKey[quotaKey];
    final admission = capabilityAdmission == null
        ? q.requestAdmission
        : q.requestAdmission.combine(capabilityAdmission);
    final cap = capabilityVerdict(
      q,
      quotaKey: quotaKey,
      knownQuotaKeys: capabilityKnownQuotaKeys,
      availableQuotaKeys: capabilityAvailableQuotaKeys,
      budgetResetByQuotaKey: capabilityBudgetResetByQuotaKey,
      availabilityResetsAt: a.resetsAt,
      gateLocalCapabilities: gateLocalCapabilities,
    );
    final capabilityLimited = cap.limited;
    final capabilityBudgetLimited = cap.budgetLimited;
    final capabilityBlocked = cap.blocked;
    final rawCapabilityHeadroom = capabilityHeadroomByQuotaKey[quotaKey];
    // Capability-scoped headroom is supplied only when the model registry has
    // proved an eligible current model pool. It may replace a provider's
    // synthetic worst-pool summary, but never revive stale, drifted, unknown, or
    // otherwise blocked evidence.
    final capabilityHeadroom = !q.isLocal &&
            !capabilityBlocked &&
            (capabilityAvailableQuotaKeys?.contains(quotaKey) ?? false) &&
            !admission.blocksRequests &&
            isTrustedQuotaEvidenceAt(q, now) &&
            rawCapabilityHeadroom != null &&
            rawCapabilityHeadroom.isFinite &&
            rawCapabilityHeadroom >= 0 &&
            rawCapabilityHeadroom <= 100
        ? rawCapabilityHeadroom
        : null;
    final routeHeadroom = capabilityHeadroom ?? headroom;
    final routeAvailable = capabilityHeadroom == null
        ? a.available
        : capabilityHeadroom > kSpentHeadroomFloor;
    // The synthetic provider reset can belong to the unrelated tightest model.
    // Keep a reset only when capability gates proved a single unambiguous one
    // for the overridden model-budget headroom.
    final candidateResetsAt = capabilityHeadroom == null
        ? cap.resetsAt
        : capabilityHeadroomResetByQuotaKey[quotaKey];
    final accountStat = q.isLocal ? null : burnStatsByProvider[quotaKey];
    final providerStat = q.isLocal ? null : burnStatsByProvider[q.provider];
    final stat = q.isLocal ? null : (accountStat ?? providerStat);
    final burn =
        q.isLocal ? null : (stat?.perHour ?? burnByProvider[q.provider]);
    final burnSe = stat?.sePerHour;
    final processSd = stat?.processSdPerHour;
    final samples = stat?.samples ?? 0;
    final leaseDiscount = q.isLocal
        ? 0.0
        : leaseDiscountFor(q.provider, q.account).clamp(0.0, 100.0).toDouble();
    final pipeDiscount = q.isLocal
        ? 0.0
        : math.max(
            pipePenaltyForQuota(q, pipePenaltyByProvider),
            _nativePipePenaltyFor(q),
          );
    final effective = capabilityBlocked || routeHeadroom == null
        ? null
        : (riskAdjustedHeadroom(
                  routeHeadroom,
                  burn,
                  burnSe,
                  leadHours,
                  riskZ,
                  processSd: includeProcessNoise ? processSd : null,
                ) -
                leaseDiscount -
                pipeDiscount)
            .clamp(0.0, 100.0)
            .toDouble();
    final strand = routeHeadroom == null
        ? null
        : strandProbability(
            routeHeadroom,
            burn,
            burnSe,
            candidateResetsAt,
            now,
            processSd: includeProcessNoise ? processSd : null,
          );
    final confidence = _confidence(q, stat?.perHour != null, samples, now);
    final wasteBurn = accountStat ??
        ((measuredProviderCounts[q.provider] ?? 0) == 1 ? providerStat : null);
    final projectedWaste = _projectedWastePercent(
      q,
      (
        available: routeAvailable && !capabilityBlocked,
        headroom: routeHeadroom,
        resetsAt: candidateResetsAt,
      ),
      routeHeadroom,
      wasteBurn?.perHour,
      now,
      thresholdPercent: wasteThresholdPercent,
      maxHoursToReset: wasteMaxHours,
    );
    final rawCostPenalty = q.isLocal
        ? 0.0
        : (costPenaltyByProvider[quotaIdentityKeyFor(q)] ??
            costPenaltyByProvider[q.provider] ??
            0.0);
    final costPenalty = rawCostPenalty.isFinite
        ? rawCostPenalty.clamp(0.0, 100.0).toDouble()
        : 0.0;
    final score = routingScoreBreakdown(
      isLocal: q.isLocal,
      headroom: routeHeadroom,
      effectiveHeadroom: effective,
      burnPerHour: burn,
      confidence: confidence,
      projectedWastePercent: projectedWaste,
      wasteWeight: wasteWeight,
      costPenalty: costPenalty,
      costWeight: costWeight,
    );
    return RouteCandidate(
      sharedFromCaptureAt: q.sharedFromCaptureAt,
      localModel: q.isLocal ? localModelAdviceByQuotaKey[quotaKey] : null,
      provider: q.provider,
      account: q.account,
      plan: q.plan,
      source: q.source,
      sourceClass: q.sourceClass,
      isLocal: q.isLocal,
      asOf: q.asOf,
      perMachine: q.perMachine,
      headroom: routeHeadroom,
      effectiveHeadroom: effective,
      burnPerHour: burn,
      burnSe: burnSe,
      strandProbability: strand,
      confidence: confidence,
      routingScore: score?.score,
      runwayHours: score?.runwayHours,
      projectedWastePercent: projectedWaste,
      wasteBoost:
          score == null || score.wasteBoost <= 1 ? null : score.wasteBoost,
      costPenalty: costPenalty > 0 ? costPenalty : null,
      costDiscount:
          score == null || score.costDiscount >= 1 ? null : score.costDiscount,
      bindingPool: q.isLocal
          ? 'runtime'
          : capabilityHeadroom != null
              ? 'model_budget'
              : capabilityBudgetLimited
                  ? 'model_budget'
                  : binding?.label,
      resetsAt: candidateResetsAt,
      stale: q.stale,
      driftReason: q.driftReason,
      driftObservedAt: q.driftObservedAt,
      available: q.isLocal
          ? isLocalRuntimeAvailableAt(q, now) && !capabilityBlocked
          : routeAvailable && !capabilityBlocked && !admission.blocksRequests,
      requestAdmission: admission,
      localReadiness: q.isLocal && gateLocalCapabilities
          ? capabilityLocalReadinessByQuotaKey[quotaKey]
          : q.localGenerationReadiness,
      leaseDiscount: leaseDiscount,
      pipeDiscount: pipeDiscount,
      capabilityLimited: capabilityLimited,
      capabilityBudgetLimited: capabilityBudgetLimited,
    );
  }

  // Include providers that expose quota evidence (or are local). Stale cached
  // providers stay in the ranked evidence with available=false, but later
  // recommendation branches only choose fresh candidates.
  final usable = quotas
      .where(
        (q) =>
            isLocalRuntimeAvailableAt(q, now) ||
            q.driftReason != null ||
            (q.suspect == null &&
                (q.stale || isTrustedQuotaEvidenceAt(q, now)) &&
                providerHeadroom(q, now) != null),
      )
      .map(toCandidate)
      .toList();

  // Live snapshots rank ahead of stale ones; within each, the unified runway
  // score wins. This stops an hours-old 99% cache from being recommended over a
  // live 80%, while letting a slow-burn provider beat a fast-draining one.
  final subs = usable.where((c) => !c.isLocal).toList()
    ..sort(_compareSubscriptionCandidates);
  final localCandidates = usable.where((c) => c.isLocal).toList();
  final locals = [
    ...localCandidates.where((candidate) => candidate.available),
    ...localCandidates.where((candidate) => !candidate.available),
  ];
  final orderedLocals = useQuotaStretch
      ? (List<RouteCandidate>.of(locals)
        ..sort((a, b) {
          if (a.available != b.available) return a.available ? -1 : 1;
          final readiness = (a.localReadiness == 'loaded' ? 0 : 1)
              .compareTo(b.localReadiness == 'loaded' ? 0 : 1);
          if (readiness != 0) return readiness;
          final provider = a.provider.compareTo(b.provider);
          return provider != 0 ? provider : a.account.compareTo(b.account);
        }))
      : locals;
  final policyLocals =
      orderedLocals.where((candidate) => candidate.available).toList();

  // Ranked view: normal mode leads with subscriptions. Local-first mode is an
  // explicit cost-safety request, so locals lead when present.
  final ranked =
      preferLocal ? [...locals, ...subs] : [...subs, ...orderedLocals];

  // The fail-soft fallback is always present, so a caller that skips the pick
  // (or gets a null recommendation) still has an actionable next step. The
  // closure threads the shared [ranked] and [fallback] into every branch.
  final policyEvidenceSubs = useQuotaStretch
      ? subs.where((candidate) => candidate.isMeasuredQuotaPlan).toList()
      : subs;
  final fallback = _fallbackFor(policyEvidenceSubs, policyLocals);
  RouteSuggestion result(
    RouteCandidate? recommended,
    String reason, {
    required RouteDecisionCode decisionCode,
    bool usingLocalFallback = false,
  }) =>
      RouteSuggestion(
        recommended: recommended,
        ranked: ranked,
        reason: reason,
        decisionCode: decisionCode,
        usingLocalFallback: usingLocalFallback,
        fallback: fallback,
        asOf: now,
        riskZ: riskZ,
        routingPolicy: activePolicy,
        quotaStretchThreshold: boundedStretchThreshold,
        wasteWeight: wasteWeight,
        wasteThresholdPercent:
            wasteThresholdPercent.clamp(0.0, 100.0).toDouble(),
        wasteMaxHours: wasteMaxHours.clamp(0, 24 * 14).toInt(),
        costWeight: costWeight.isFinite
            ? costWeight.clamp(0.0, kMaxRoutingCostWeight).toDouble()
            : 0.0,
        comfortThreshold: comfortThreshold.clamp(0.0, 100.0).toDouble(),
        leadHours: leadHours.isFinite ? math.max(0.0, leadHours) : 0.0,
        snapshotSource: _receiptSnapshotSource(snapshotSource),
        snapshotAsOf: snapshotAsOf ?? (snapshotSource == 'live' ? now : null),
        snapshotStale: snapshotStale ??
            quotas.any((quota) =>
                quota.stale ||
                quota.driftReason != null ||
                quota.suspect != null),
      );

  if (usable.isEmpty) {
    return result(
      null,
      'No live quota data. Run quotabot doctor for provider-specific recovery steps.',
      decisionCode: RouteDecisionCode.noData,
    );
  }

  if (preferLocal) {
    RouteCandidate? localPick;
    for (final candidate in locals) {
      if (candidate.available) {
        localPick = candidate;
        break;
      }
    }
    if (localPick != null) {
      return result(
        localPick,
        'Local-first policy: use local ${localPick.provider} and keep subscription quota untouched.',
        decisionCode: RouteDecisionCode.localFirst,
        usingLocalFallback: true,
      );
    }
  }

  final liveSubs = subs.where((c) => !c.stale).toList();
  final routingSubs = useQuotaStretch
      ? liveSubs.where((candidate) => candidate.isMeasuredQuotaPlan).toList()
      : liveSubs;
  final activeThreshold =
      useQuotaStretch ? boundedStretchThreshold : comfortThreshold;
  final comfy = routingSubs
      .where(
        (c) => c.available && (c.effectiveHeadroom ?? 0) >= activeThreshold,
      )
      .toList();
  if (comfy.isNotEmpty) {
    // A user preference orders only genuinely viable candidates: [comfy] is
    // already the available, above-comfort set, so preferring within it never
    // revives an unavailable or spent route. When the preference names none of
    // them, the score-based pick stands.
    final preferred = preferredViableCandidate(comfy, preferenceOrder);
    final best = preferred ?? comfy.first;
    final note = best.stale ? ' (cached)' : '';
    final burnNote = _effectiveHeadroomNote(best);
    final poolClause = _modelBudgetRouteClauseForCandidate(
      candidate: best,
      quotas: quotas,
      now: now,
      openSuffix: burnNote,
    );
    // Name the preference only when it actually changed the pick - when the
    // preferred candidate differs from the one the risk-adjusted score would
    // have chosen. If preference merely agreed with the top score, it decided
    // nothing, so do not claim it did.
    final byPreference =
        preferred != null && !identical(preferred, comfy.first);
    final lead = byPreference
        ? 'Use ${best.provider}$note - first by your preference'
        : 'Use ${best.provider}$note - best risk-adjusted runway';
    final policyLead = useQuotaStretch
        ? 'Quota-stretch policy: $lead; effective headroom meets the '
            '${boundedStretchThreshold.round()}% stretch threshold'
        : lead;
    final reason = poolClause == null
        ? '$policyLead (${best.headroom!.round()}% free$burnNote).'
        : useQuotaStretch
            ? 'Quota-stretch policy: Use ${best.provider}$note - '
                '$poolClause. Effective headroom meets the '
                '${boundedStretchThreshold.round()}% stretch threshold.'
            : byPreference
                ? 'Use ${best.provider}$note - first by your preference - '
                    '$poolClause.'
                : 'Use ${best.provider}$note - $poolClause.';
    return result(
      best,
      reason,
      decisionCode: byPreference
          ? RouteDecisionCode.preferredProvider
          : RouteDecisionCode.bestRunway,
    );
  }

  // No subscription is comfortable. Prefer a free local runtime if present.
  if (policyLocals.isNotEmpty) {
    final best = policyLocals.first;
    final tightest =
        policyEvidenceSubs.isNotEmpty ? policyEvidenceSubs.first : null;
    final subNote = _localFallbackSubscriptionNote(tightest);
    return result(
      best,
      useQuotaStretch
          ? policyEvidenceSubs.isEmpty
              ? 'Quota-stretch policy: no measured included subscription quota '
                  'is available - use local ${best.provider}.'
              : 'Quota-stretch policy: preserve the last '
                  '${boundedStretchThreshold.round()}% of included subscription '
                  'quota - use ${best.localReadiness ?? 'reachable'} local '
                  '${best.provider}$subNote.'
          : policyEvidenceSubs.isEmpty
              ? 'No subscription quota is available - use local ${best.provider}.'
              : 'Subscriptions are low - fall back to local ${best.provider}$subNote.',
      decisionCode: useQuotaStretch
          ? RouteDecisionCode.quotaStretch
          : RouteDecisionCode.localFallback,
      usingLocalFallback: true,
    );
  }

  if (useQuotaStretch && routingSubs.isEmpty) {
    return result(
      null,
      'Quota-stretch policy found no fresh measured included-subscription '
      'capacity and no reachable on-device runtime. Manual, metered, stale, '
      'and drifted evidence cannot satisfy this policy.',
      decisionCode: RouteDecisionCode.noData,
    );
  }

  // No local fallback. Recommend the best subscription whose effective
  // headroom remains above the spent floor after burn, leases, and pipe health.
  final withAny = routingSubs
      .where(
        (c) => c.available && (c.effectiveHeadroom ?? 0) > kSpentHeadroomFloor,
      )
      .toList();
  if (withAny.isNotEmpty) {
    final best = withAny.first;
    final adjustmentNote = _effectiveHeadroomNote(best);
    final poolClause = _modelBudgetRouteClauseForCandidate(
      candidate: best,
      quotas: quotas,
      now: now,
      openSuffix: adjustmentNote,
    );
    final String reason;
    if (poolClause == null) {
      reason = useQuotaStretch
          ? 'Quota-stretch policy: no on-device runtime is available, so use '
              '${best.provider} below the ${boundedStretchThreshold.round()}% '
              'stretch threshold (${best.headroom!.round()}% free'
              '$adjustmentNote).'
          : 'All subscriptions are low; ${best.provider} has the best runway '
              '(${best.headroom!.round()}% free$adjustmentNote).';
    } else if (useQuotaStretch) {
      reason = 'Quota-stretch policy: no on-device runtime is available, so '
          'use ${best.provider} below the '
          '${boundedStretchThreshold.round()}% stretch threshold - '
          '$poolClause.';
    } else {
      reason = 'All subscriptions are low; ${best.provider} still has an open '
          'pool - $poolClause.';
    }
    return result(
      best,
      reason,
      decisionCode: RouteDecisionCode.lowQuota,
    );
  }

  final adjustedDepleted = routingSubs
      .where(
        (c) =>
            c.available &&
            (c.headroom ?? 0) > kSpentHeadroomFloor &&
            (c.effectiveHeadroom ?? 0) <= kSpentHeadroomFloor,
      )
      .toList();
  if (adjustedDepleted.isNotEmpty) {
    final best = adjustedDepleted.first;
    final causes = _effectiveHeadroomCauses(best);
    final cause = causes.isEmpty ? 'routing adjustments' : causes.join('/');
    return result(
      null,
      'No subscription has usable effective headroom after routing '
      'adjustments; ${best.provider} has ${best.headroom!.round()}% raw but '
      '${best.effectiveHeadroom!.round()}% after $cause. Wait for those '
      'adjustments to clear before routing.',
      decisionCode: RouteDecisionCode.adjustedHeadroomDepleted,
    );
  }

  final admissionBlocked = [...routingSubs, ...locals]
      .where((candidate) =>
          !candidate.stale &&
          candidate.driftReason == null &&
          candidate.requestAdmission.blocksRequests &&
          (candidate.headroom ?? 0) > kSpentHeadroomFloor)
      .toList();
  if (admissionBlocked.isNotEmpty) {
    return result(
      null,
      admissionBlocked.any((candidate) => candidate.isLocal)
          ? 'The models that meet the requested capability profile have denied '
              'or unresolved request admission. Check the provider before retrying.'
          : 'Measured quota remains visible, but request admission is denied or '
              'unresolved for the remaining routes. Check the provider before retrying.',
      decisionCode: RouteDecisionCode.requestBlocked,
    );
  }

  final capabilityBlocked = [...routingSubs, ...locals]
      .where((c) =>
          (c.capabilityLimited || c.capabilityBudgetLimited) &&
          (c.headroom ?? 0) > kSpentHeadroomFloor)
      .toList();
  if (capabilityBlocked.isNotEmpty) {
    final hasKnown = capabilityBlocked.any((c) => c.capabilityBudgetLimited);
    return result(
      null,
      capabilityBlocked.any((candidate) => candidate.isLocal)
          ? 'No provider has an available generation model that meets the '
              'requested capability profile; inspect quotabot models or adjust '
              'the requirements.'
          : hasKnown
              ? 'Providers have quota, but no default-capable model has budget right now; use quotabot models or wait for the model gate to reset.'
              : 'Providers have quota, but none has a catalog model that meets the default capability floor; use quotabot models or pass an explicit task profile.',
      decisionCode: hasKnown
          ? RouteDecisionCode.capabilityBudgetBlocked
          : RouteDecisionCode.capabilityBlocked,
    );
  }

  final drifted = policyEvidenceSubs
      .where((candidate) => candidate.driftReason != null)
      .toList();
  final driftOnly =
      drifted.isNotEmpty && drifted.length == policyEvidenceSubs.length;
  if (driftOnly) {
    final best = drifted.first;
    final evidence = best.headroom == null
        ? 'legacy evidence is quarantined and no trusted quota snapshot is available'
        : 'last-trusted headroom is ${best.headroom!.round()}%';
    return result(
      null,
      'Provider drift rejected the only quota evidence; ${best.provider} is '
      'not routable because $evidence. Run quotabot verify and compare the '
      'provider view.',
      decisionCode: RouteDecisionCode.providerDrift,
    );
  }
  final staleWithLastKnown =
      policyEvidenceSubs.where((c) => c.stale && c.headroom != null).toList();
  if (staleWithLastKnown.isNotEmpty) {
    final best = staleWithLastKnown.first;
    return result(
      null,
      'Only cached quota evidence is present; ${best.provider} last-known headroom was ${best.headroom!.round()}%. Reconnect before routing from that number.',
      decisionCode: RouteDecisionCode.staleEvidence,
    );
  }

  // Everything in the active policy pool is spent. Point at whatever
  // measured, in-policy subscription resets soonest. Credit-backed or
  // manual rows cannot satisfy quota_stretch, so they must not win the wait.
  final resetting = policyEvidenceSubs
      .where((c) => !c.stale && c.resetsAt != null)
      .toList()
    ..sort((a, b) => a.resetsAt!.compareTo(b.resetsAt!));
  if (resetting.isNotEmpty) {
    final soonest = resetting.first;
    return result(
      null,
      'Everything is spent. ${soonest.provider} resets soonest - wait for it.',
      decisionCode: RouteDecisionCode.spentWait,
    );
  }

  return result(
    null,
    'Everything is spent and no reset time is known.',
    decisionCode: RouteDecisionCode.spentUnknownReset,
  );
}

String _receiptSnapshotSource(String source) => switch (source) {
      'live' || 'simulation' || 'disk' || 'memory' => source,
      _ => 'other',
    };

double _nativePipePenaltyFor(ProviderQuota q) {
  if (q.isManual) return 0.0;
  return providerPipeHealthRoutingPenaltyPercent(
    q.pipeHealth,
    retryAfterSeconds: q.retryAfterSeconds,
  );
}

double? _projectedWastePercent(
  ProviderQuota q,
  ({bool available, double? headroom, int? resetsAt}) availability,
  double? headroom,
  double? burnPerHour,
  int now, {
  required double thresholdPercent,
  required int maxHoursToReset,
}) {
  if (q.isLocal || q.isManual || q.stale || q.windows.isEmpty) {
    return null;
  }
  final reset = availability.resetsAt;
  if (!availability.available || headroom == null || reset == null) {
    return null;
  }
  final maxSeconds = maxHoursToReset.clamp(0, 24 * 14).toInt() * 3600;
  final secondsToReset = reset - now;
  if (secondsToReset <= 0 || secondsToReset > maxSeconds) return null;
  final pace = computePace(
    headroom: headroom,
    resetsAt: reset,
    burnPerHour: burnPerHour,
    now: now,
  );
  final waste = pace?.wastedAtReset;
  final threshold = thresholdPercent.clamp(0.0, 100.0).toDouble();
  if (waste == null || waste < threshold) return null;
  return waste;
}

/// Whether a failed metadata read needs a fleet-wide scheduling floor. The
/// caller supplies audited registration capabilities, never snapshot claims.
/// Covered transports enforce their own scope's deadline before outbound work.
bool needsFleetReadBackoff(
  ProviderQuota quota, {
  Set<String> providersWithUsageCooldowns = const {},
}) =>
    !providersWithUsageCooldowns.contains(quota.provider) &&
    (quota.pipeHealth == providerPipeHealthThrottled ||
        quota.pipeHealth == providerPipeHealthDegraded ||
        (quota.retryAfterSeconds ?? 0) > 0);

/// The refresh delay shared by desktop, `top`, `watch`, and MCP subscriptions.
/// Current live quota is rechecked within five minutes, including weekly-only
/// plans whose balances can change after an off-cycle reset. A recently captured
/// old window gets a bounded renewal check after its reset; its balance remains
/// unavailable until a new observation proves the replacement window.
/// [providersWithUsageCooldowns] comes from the actual adapter registrations.
/// The default retains a fleet-wide floor for every provider, including custom
/// collectors. A protected usage scope cannot slow a healthy sibling, but its
/// own transport still enforces the provider's absolute retry deadline.
/// A selected [fixedIntervalSeconds] replaces adaptive cadence, but never the
/// explicit Retry-After floor of an uncovered transport.
int nextRefreshSeconds(List<ProviderQuota> data, int now,
    {int failStreak = 0,
    int throttleStreak = 0,
    int? fixedIntervalSeconds,
    Set<String> providersWithUsageCooldowns = const {}}) {
  int? soonestReset;
  int? nearCapInterval;
  int? confirmationInterval;
  int? earliestProtectedRetry;
  var liveMeasuredQuota = false;
  var anyThrottled = false;
  var unprotectedThrottled = false;
  var retryAfterFloor = 0;
  for (final q in data) {
    final protected = providersWithUsageCooldowns.contains(q.provider);
    final throttled = q.pipeHealth == providerPipeHealthThrottled ||
        q.pipeHealth == providerPipeHealthDegraded;
    anyThrottled = anyThrottled || throttled;
    unprotectedThrottled = unprotectedThrottled || (throttled && !protected);
    final retryAfter = q.retryAfterSeconds;
    if (retryAfter != null && retryAfter > 0) {
      if (protected) {
        earliestProtectedRetry = earliestProtectedRetry == null
            ? retryAfter
            : math.min(earliestProtectedRetry, retryAfter);
      } else {
        retryAfterFloor = math.max(retryAfterFloor, retryAfter);
      }
    }
    if (q.isLocal || q.isManual) continue;

    // Admission preserves last-trusted windows on a rejected or failed read.
    // A recent capture near its known boundary can justify checking again, but
    // cannot justify availability, a new cache sample, or a fabricated refill.
    // Old, manual, passive, malformed and legacy quarantines cannot start this
    // loop. It expires fifteen minutes after the reported boundary.
    if (q.sourceClass == ProviderSourceClass.authoritativeLive &&
        hasValidQuotaEvidenceShape(q) &&
        q.suspect == null &&
        q.asOf > 0 &&
        q.asOf <= now + kQuotaEvidenceClockSkewSeconds &&
        now - q.asOf <= 20 * 60 &&
        !hasImplausibleFutureQuotaWindowAt(q, now) &&
        q.windows.every((w) => w.resetsAt == null || w.resetsAt! > 0)) {
      for (final window in q.windows) {
        final reset = window.resetsAt;
        if (reset == null || reset <= 0 || reset > now) continue;
        final age = now - reset;
        if (age >= 15 * 60) continue;
        final delay = age < 120 ? 30 : 120;
        confirmationInterval = confirmationInterval == null
            ? delay
            : math.min(confirmationInterval, delay);
      }
    }
    if (q.sourceClass == ProviderSourceClass.authoritativeLive &&
        !q.stale &&
        q.driftReason == null &&
        q.suspect == null &&
        q.pendingConfirmationObservedAt != null &&
        q.pendingConfirmationObservedAt! <=
            now + kQuotaEvidenceClockSkewSeconds) {
      final pendingAge = now - q.pendingConfirmationObservedAt!;
      if (pendingAge >= 0 && pendingAge < 15 * 60) {
        final delay = pendingAge < 120 ? 30 : 120;
        confirmationInterval = confirmationInterval == null
            ? delay
            : math.min(confirmationInterval, delay);
      }
    }
    if (!isTrustedQuotaEvidenceAt(q, now)) continue;
    liveMeasuredQuota = liveMeasuredQuota ||
        q.sourceClass == ProviderSourceClass.authoritativeLive;
    for (final w in q.windows) {
      if (w.resetsAt != null && w.resetsAt! > now) {
        final dt = w.resetsAt! - now;
        soonestReset = soonestReset == null ? dt : math.min(soonestReset, dt);
      }
    }
    // Passive sources retain their gentler adaptive cadence. Current live
    // sources have the five-minute freshness bound below, even when spent.
    final binding = bindingWindow(q, now);
    final bindingReset = binding?.resetsAt;
    final rem = providerHeadroom(q, now);
    if (rem != null &&
        bindingReset != null &&
        bindingReset > now &&
        bindingReset - now < 6 * 3600) {
      final demand = rem <= 10 ? 600 : (rem <= 40 ? 1200 : null);
      if (demand != null) {
        nearCapInterval = nearCapInterval == null
            ? demand
            : math.min(nearCapInterval, demand);
      }
    }
  }
  if (fixedIntervalSeconds != null) {
    return math.max(math.max(1, fixedIntervalSeconds), retryAfterFloor);
  }
  // Ungated reads retain their fleet-wide throttle protection. Neither a reset
  // nor an all-failed cycle can bypass an explicit provider Retry-After.
  final unexplainedThrottleStreak = throttleStreak > 0 && !anyThrottled;
  if (unprotectedThrottled || unexplainedThrottleStreak) {
    const steps = [1200, 2400, 5400];
    final idx = (throttleStreak - 1).clamp(0, steps.length - 1);
    return math.max(steps[idx], retryAfterFloor);
  }

  int base;
  if (confirmationInterval != null) {
    base = confirmationInterval;
  } else if (soonestReset != null && soonestReset < 600) {
    base = soonestReset < 120 ? 30 : 60;
  } else if (liveMeasuredQuota) {
    base = 300;
  } else if (earliestProtectedRetry != null) {
    base = math.max(30, earliestProtectedRetry);
  } else if (anyThrottled) {
    // A protected transport's first failed response may omit Retry-After. Its
    // gate still stores bounded backoff; a later fleet read cannot bypass it.
    base = 300;
  } else if (failStreak >= 2) {
    base = 6 * 3600;
  } else if (failStreak >= 1) {
    base = 3600;
  } else {
    base = nearCapInterval ??
        (soonestReset == null || soonestReset < 6 * 3600
            ? 1200
            : soonestReset < 24 * 3600
                ? 3600
                : 12 * 3600);
  }
  return math.max(base, retryAfterFloor);
}

/// Computes simple average headroom from recent history snapshots.
/// Returns null if no usable data. Pure for testability.
double? averageRecentHeadroom(List<ProviderQuota> history, int now) {
  if (history.isEmpty) return null;
  double sum = 0;
  int count = 0;
  for (final q in history) {
    final h = providerHeadroom(q, now);
    if (h != null) {
      sum += h;
      count++;
    }
  }
  if (count == 0) return null;
  return sum / count;
}

/// Positive restore predicate for confirmed quota capacity.
///
/// The passage of a window reset timestamp alone never counts as restored:
/// [quota] must be a fresh, trusted capture (authoritative live by default,
/// non-local, non-manual, undrifted, un-suppressed by early-reset
/// confirmation) captured after any reset boundary that has already elapsed,
/// with binding and overall headroom at or above [minFreePercent].
bool isCapacityRestored(
  ProviderQuota quota,
  int now, {
  double minFreePercent = 10.0,
  bool requireAuthoritativeLive = true,
}) {
  if (!minFreePercent.isFinite || minFreePercent < 0 || minFreePercent > 100) {
    return false;
  }
  if (quota.isLocal || quota.isManual || !quota.ok || quota.stale) {
    return false;
  }
  if (quota.driftReason != null ||
      quota.suspect != null ||
      quota.pendingConfirmationReason != null) {
    return false;
  }
  if (requireAuthoritativeLive &&
      quota.sourceClass != ProviderSourceClass.authoritativeLive) {
    return false;
  }
  if (!isTrustedQuotaEvidenceAt(quota, now)) {
    return false;
  }
  if (quota.windows.any(
    (w) => w.resetsAt != null && w.resetsAt! <= now && quota.asOf < w.resetsAt!,
  )) {
    return false;
  }
  final bw = bindingWindow(quota, now);
  final free = providerHeadroom(quota, now);
  if (bw == null || free == null) return false;
  return quotaWindowHeadroom(quota, bw, now) >= minFreePercent &&
      free >= minFreePercent;
}
