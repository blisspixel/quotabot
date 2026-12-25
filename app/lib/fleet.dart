import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/cache.dart';
import 'package:quotabot_collector/drift.dart';
import 'package:quotabot_collector/insights.dart';
import 'package:quotabot_collector/litellm_metrics.dart';
import 'package:quotabot_collector/models.dart';

import 'profile_ui.dart'
    show
        distinctProviderAccountCounts,
        quotaDisplayKey,
        quotaShouldShowAccountLabel;
import 'provider_display.dart' show desktopProviderDisplayHeadroom;
import 'theme_spec.dart';
import 'typography.dart';

/// Health color from the loaded theme (input is remaining free %).
Color fleetColor(num freePct, {AppChromeTheme? chrome}) {
  final theme = chrome ?? AppChromeTheme.forSpec(Brightness.dark, appThemeDark);
  return theme.headroom(freePct);
}

/// Health color for text on the current Analytics card surface.
Color fleetTextColor(
  num freePct, {
  required bool dark,
  AppChromeTheme? chrome,
}) {
  final theme =
      chrome ??
      AppChromeTheme.forSpec(
        dark ? Brightness.dark : Brightness.light,
        dark ? appThemeDark : appThemeLight,
      );
  return theme.headroom(freePct);
}

/// The time window the dashboard is showing.
enum FleetRange {
  now('Now', null),
  week('7d', 7),
  quarter('90d', 90);

  const FleetRange(this.label, this.days);
  final String label;
  final int? days; // null = live snapshot
}

/// One provider reduced to the numbers a chart needs.
class _Node {
  final String label;
  final double free; // remaining headroom percent, 0..100
  final int? resetsAt;
  Insights? insights; // filled per range for historical views
  _Node(this.label, this.free, this.resetsAt);
  double get used => (100 - free).clamp(0, 100);
}

/// Analytics over the whole fleet, switchable by time range. Rendered as a
/// body inside the main dashboard, under the same header and menu as the
/// quota view, so switching views never changes the window chrome. The Now
/// view is a live read; the 7d/90d views recompute from the raw history
/// buckets.
class FleetScreen extends StatefulWidget {
  final List<ProviderQuota> data;
  final Map<String, List<HeadroomBucket>> buckets;
  final RoutedRequestSummary? routedRequests;
  final bool dark;
  final bool showAccounts;
  final FleetRange initialRange;
  final List<AnalyticsStorageNotice> analyticsNotices;
  final List<AnalyticsStorageIncident> analyticsIncidents;
  final bool analyticsIncidentInventoryPartial;

  const FleetScreen({
    super.key,
    required this.data,
    required this.buckets,
    required this.dark,
    this.routedRequests,
    this.showAccounts = false,
    this.initialRange = FleetRange.now,
    this.analyticsNotices = const [],
    this.analyticsIncidents = const [],
    this.analyticsIncidentInventoryPartial = false,
  });

  @override
  State<FleetScreen> createState() => _FleetScreenState();
}

class _FleetScreenState extends State<FleetScreen> {
  late FleetRange _range = widget.initialRange;
  final ScrollController _scrollController = ScrollController();

  bool get dark => widget.dark;
  AppChromeTheme get _chrome => AppChromeTheme.of(context);
  Color get _blueText => _chrome.info;
  Color get _greenText => _chrome.success;
  Color get _amberText => _chrome.warning;
  Color get _orangeText => _chrome.caution;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  /// The history buckets for [q], keyed the way the dashboard stores them
  /// (provider|account when the account is specific), with a plain provider-id
  /// fallback for callers that key by provider only when exactly one account
  /// makes that legacy history unambiguous.
  List<HeadroomBucket> _bucketsFor(ProviderQuota q) {
    final displayKey = quotaDisplayKey(q);
    final accountCounts = distinctProviderAccountCounts(widget.data);
    final allowProviderFallback = accountCounts[q.provider] == 1;
    if (displayKey != q.provider) {
      final exact = widget.buckets[displayKey];
      if (exact != null) return exact;
    }
    if (allowProviderFallback) {
      return widget.buckets[q.provider] ?? const <HeadroomBucket>[];
    }
    return const <HeadroomBucket>[];
  }

  List<AnalyticsStorageNotice> get _relevantAnalyticsNotices {
    final identities = widget.data.map(quotaIdentityKeyFor).toSet();
    return [
      for (final notice in widget.analyticsNotices)
        if (identities.contains(
          quotaIdentityKey(notice.provider, notice.account),
        ))
          notice,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final c = (
      panel: chrome.card,
      fg: chrome.foreground,
      muted: chrome.muted,
      line: chrome.tileBorder,
    );

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final analyticsNotices = _relevantAnalyticsNotices;
    final analyticsIncidents = [
      for (final incident in widget.analyticsIncidents)
        if (!incident.exactAccountInSnapshot) incident,
    ];
    final hasBucketStorageConflict =
        analyticsNotices.any((notice) => notice.tiers.contains('buckets')) ||
        analyticsIncidents.any(
          (incident) => incident.tiers.contains('buckets'),
        );
    final providerCounts = _providerCounts();
    final nodes = <_Node>[];
    for (final q in widget.data) {
      if (q.isLocal || !isTrustedQuotaEvidenceAt(q, now)) continue;
      final display = desktopProviderDisplayHeadroom(q, now);
      final h = display.headroom;
      if (h == null) continue;
      final baseLabel = _providerLabel(q, providerCounts);
      nodes.add(
        _Node(
          display.partialPool ? '$baseLabel (partial)' : baseLabel,
          h,
          display.resetsAt,
        ),
      );
    }
    nodes.sort((a, b) => a.free.compareTo(b.free)); // tightest first

    return Column(
      children: [
        _tabs(c),
        Expanded(
          child: Scrollbar(
            controller: _scrollController,
            thumbVisibility: true,
            child: SingleChildScrollView(
              controller: _scrollController,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 14),
              child: _range == FleetRange.now
                  ? _liveView(nodes, now, c)
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (analyticsNotices.isNotEmpty ||
                            analyticsIncidents.isNotEmpty ||
                            widget.analyticsIncidentInventoryPartial) ...[
                          _analyticsStorageWarning(
                            analyticsNotices,
                            analyticsIncidents,
                            c,
                            inventoryPartial:
                                widget.analyticsIncidentInventoryPartial,
                          ),
                          const SizedBox(height: 10),
                        ],
                        _historyView(
                          now,
                          c,
                          hasStorageConflict: hasBucketStorageConflict,
                          hasUnverifiedStorage:
                              widget.analyticsIncidentInventoryPartial,
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ],
    );
  }

  // ---- live (Now) ------------------------------------------------------

  double? _averageHeadroom(List<_Node> nodes) {
    if (nodes.isEmpty) return null;
    return nodes.map((n) => n.free).reduce((a, b) => a + b) / nodes.length;
  }

  Map<String, int> _providerCounts() {
    final counts = <String, int>{};
    for (final quota in widget.data) {
      counts[quota.provider] = (counts[quota.provider] ?? 0) + 1;
    }
    return counts;
  }

  String _providerLabel(ProviderQuota quota, Map<String, int> providerCounts) {
    if (!widget.showAccounts ||
        !quotaShouldShowAccountLabel(quota, providerCounts)) {
      return quota.displayName;
    }
    return '${quota.displayName} '
        '(${quotaAccountDisplayLabel(quota.account)})';
  }

  Widget _liveView(
    List<_Node> nodes,
    int now,
    ({Color panel, Color fg, Color muted, Color line}) c,
  ) {
    final chrome = _chrome;
    final textScaler = MediaQuery.textScalerOf(context);
    if (nodes.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _card(c, 'HEADROOM', 'free now', _empty('no live data', c.muted)),
          _routedRequestsCard(now, c),
          _excludedEvidenceNote(now, c),
        ],
      );
    }
    final pool = _averageHeadroom(nodes)!;
    final freest = nodes.last;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _chip(
                '${pool.round()}%',
                'pool free',
                fleetTextColor(pool, dark: dark, chrome: chrome),
                c,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _chip(
                freest.label,
                'most headroom (${freest.free.round()}%)',
                fleetTextColor(freest.free, dark: dark, chrome: chrome),
                c,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _card(
          c,
          'HEADROOM',
          'free now, tightest first',
          Semantics(
            container: true,
            label: _liveHeadroomSemantics(nodes, now),
            excludeSemantics: true,
            child: SizedBox(
              height:
                  nodes.length *
                  _scaledChartRowHeight(
                    textScaler,
                    fontSize: AppType.bodySmall,
                    minimum: 30,
                    padding: 9,
                  ),
              child: CustomPaint(
                painter: _BarsPainter(
                  nodes,
                  now,
                  dark,
                  c.fg,
                  textScaler,
                  chrome,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        _card(
          c,
          'CONSUMPTION',
          'share of total usage',
          Semantics(
            container: true,
            label: _consumptionSemantics(nodes),
            excludeSemantics: true,
            child: SizedBox(
              height: _donutChartHeight(nodes, textScaler),
              child: nodes.every((n) => n.used <= 0.5)
                  ? _empty('nothing spent yet', c.muted)
                  : CustomPaint(
                      painter: _DonutPainter(
                        nodes,
                        dark,
                        c.fg,
                        c.muted,
                        textScaler,
                        chrome,
                      ),
                    ),
            ),
          ),
        ),
        _routedRequestsCard(now, c),
        _excludedEvidenceNote(now, c),
      ],
    );
  }

  String _liveHeadroomSemantics(List<_Node> nodes, int now) {
    final providers = nodes
        .map((node) {
          final reset = _reset(node.resetsAt, now);
          final resetText = reset.isEmpty ? '' : ', reset $reset';
          return '${node.label}, ${node.free.round()} percent free$resetText';
        })
        .join('; ');
    return 'Live headroom. $providers.';
  }

  String _consumptionSemantics(List<_Node> nodes) {
    final spenders = nodes.where((node) => node.used > 0.5).toList();
    final total = spenders.fold<double>(0, (sum, node) => sum + node.used);
    if (total <= 0) return 'Consumption share. Nothing spent yet.';
    final shares = spenders
        .map(
          (node) =>
              '${node.label}, ${(node.used / total * 100).round()} percent',
        )
        .join('; ');
    return 'Consumption share of used quota. $shares.';
  }

  Widget _routedRequestsCard(
    int now,
    ({Color panel, Color fg, Color muted, Color line}) c,
  ) {
    final summary = widget.routedRequests;
    if (summary == null || !summary.hasData) return const SizedBox.shrink();
    final topServed = summary.topServedModels
        .map((model) => '${model.model} (${model.count})')
        .join(', ');
    final top = topServed.isEmpty
        ? 'no served-model breakdown'
        : 'top served: $topServed';
    final last = summary.lastAt == null
        ? 'last request unknown'
        : 'last request ${_age(summary.lastAt!, now)} ago';
    final spend = _spendLine(summary);
    final pipe = _pipeLine(summary);
    final pipeColor = summary.pipeHealth == litellmPipeHealthHealthy
        ? c.muted
        : _amberText;
    final hasHarness = (summary.harnessOutcomes?.total ?? 0) > 0;
    final harnessOnly =
        hasHarness && summary.totalRequests == summary.harnessOutcomes!.total;
    final sourceSubtitle = harnessOnly
        ? 'Harness outcomes, local JSONL'
        : hasHarness
        ? 'LiteLLM proxy and harness outcomes, local JSONL'
        : 'LiteLLM proxy, local JSONL';
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: _card(
        c,
        'ROUTED REQUESTS',
        sourceSubtitle,
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: _routeMetric(
                    '${summary.totalRequests}',
                    '${summary.routedRequests} routed',
                    _blueText,
                    c,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _routeMetric(
                    _compactInt(summary.totalTokens),
                    'tokens',
                    _greenText,
                    c,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _routeMetric(
                    _money(summary.cost),
                    'tracked cost',
                    _amberText,
                    c,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              spend,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.caption,
                height: 1.3,
                color: summary.paidApiRequests > 0 ? _amberText : c.muted,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              pipe,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.caption,
                height: 1.3,
                color: pipeColor,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '$top | $last',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.caption,
                height: 1.3,
                color: c.muted,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Names provider evidence excluded from the live charts, with bounded
  /// last-known context where that context is safe to display. The full text is
  /// available on hover even when the two-line glance surface truncates it.
  Widget _excludedEvidenceNote(
    int now,
    ({Color panel, Color fg, Color muted, Color line}) c,
  ) {
    final excluded = <String>[];
    final seen = <String>{};
    final providerCounts = _providerCounts();
    for (final quota in widget.data) {
      if (quota.isLocal || isTrustedQuotaEvidenceAt(quota, now)) continue;
      final label = _excludedEvidenceLabel(quota, now, providerCounts);
      if (seen.add(label)) excluded.add(label);
    }
    if (excluded.isEmpty) return const SizedBox.shrink();
    const limit = 4;
    final shown = excluded.take(limit).join(', ');
    final remaining = excluded.length - limit;
    final message =
        'not counted as free now: $shown'
        '${remaining > 0 ? ', plus $remaining more' : ''}';
    return Padding(
      padding: const EdgeInsets.only(top: 10, left: 2, right: 2),
      child: Tooltip(
        message: message,
        child: Text(
          message,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: AppType.caption,
            color: c.muted,
            height: 1.3,
          ),
        ),
      ),
    );
  }

  String _excludedEvidenceLabel(
    ProviderQuota quota,
    int now,
    Map<String, int> providerCounts,
  ) {
    final headroom = providerHeadroom(quota, now);
    final String state;
    if (quota.driftReason != null) {
      state = headroom == null
          ? 'provider drift'
          : 'provider drift, last trusted ${headroom.round()}% free';
    } else if (quota.asOf > now + kQuotaEvidenceClockSkewSeconds) {
      state = 'future timestamp';
    } else if (quota.stale) {
      state = headroom == null
          ? 'cached'
          : 'cached, last known ${headroom.round()}% free';
    } else if (quota.asOf <= 0) {
      state = 'missing timestamp';
    } else if (!quota.ok || quota.windows.isEmpty) {
      state = 'no live quota';
    } else {
      state = 'untrusted evidence';
    }
    return '${_providerLabel(quota, providerCounts)} ($state)';
  }

  // ---- history (7d / 90d) ---------------------------------------------

  Widget _analyticsStorageWarning(
    List<AnalyticsStorageNotice> notices,
    List<AnalyticsStorageIncident> incidents,
    ({Color panel, Color fg, Color muted, Color line}) c, {
    required bool inventoryPartial,
  }) {
    final summary = notices.isEmpty && incidents.isEmpty
        ? 'History status incomplete - local analytics markers could not all '
              'be verified within the bounded inventory scan. An empty '
              'incident list does not prove that local analytics are clear. '
              'Current quota and routing are unaffected. Run quotabot doctor '
              'for details. Install the CLI first if needed.'
        : notices.isEmpty
        ? _unavailableAnalyticsStorageMessage(incidents)
        : incidents.isEmpty && notices.length == 1
        ? '${notices.single.summary} The desktop cannot perform this '
              'recovery. Install the CLI first if needed.'
        : incidents.isEmpty
        ? 'History incomplete - local analytics changed unexpectedly '
              'for ${notices.length} provider accounts. Affected analytics '
              'are quarantined. Close every older quotabot process now. '
              'Exact merge is unavailable. Run quotabot doctor for the '
              'scoped archive-and-reset path. The desktop cannot perform '
              'this recovery. Install the CLI first if needed.'
        : 'History incomplete - local analytics remain quarantined for '
              '${notices.length} current and ${incidents.length} accounts '
              'not currently available. Current quota and routing are '
              'unaffected. Close every older quotabot process now. Run '
              'quotabot doctor for current accounts. Reconnect any signed-out '
              'account for exact recovery targeting. The desktop cannot '
              'perform this recovery. Install the CLI first if needed.';
    final message = !inventoryPartial || (notices.isEmpty && incidents.isEmpty)
        ? summary
        : '$summary Inventory inspection was also incomplete, so this list '
              'may omit another local incident.';
    final amber = _chrome.warning;
    return Semantics(
      container: true,
      liveRegion: true,
      label: message,
      child: ExcludeSemantics(
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: amber.withValues(alpha: dark ? 0.12 : 0.08),
            border: Border.all(color: amber.withValues(alpha: 0.72)),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            message,
            style: TextStyle(
              color: c.fg,
              fontSize: AppType.bodySmall,
              height: 1.4,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  String _unavailableAnalyticsStorageMessage(
    List<AnalyticsStorageIncident> incidents,
  ) {
    if (incidents.length == 1) {
      final incident = incidents.single;
      final tier = incident.tiers.length == 1
          ? incident.tiers.single == 'history'
                ? 'recent history'
                : 'hourly analytics'
          : 'recent history and hourly analytics';
      return 'History incomplete - a ${incident.providerName} account not '
          'currently available has local $tier in quarantine. Current quota '
          'and routing are unaffected. If the account is signed out, reconnect '
          'it, then run quotabot doctor for exact recovery targeting. The '
          'desktop cannot perform this recovery. Install the CLI first if '
          'needed.';
    }
    return 'History incomplete - local analytics for ${incidents.length} '
        'accounts not currently available remain quarantined. Current quota '
        'and routing are unaffected. Reconnect any signed-out account, then '
        'run quotabot doctor for exact recovery targeting. The desktop cannot '
        'perform this recovery. Install the CLI first if needed.';
  }

  Widget _historyView(
    int now,
    ({Color panel, Color fg, Color muted, Color line}) c, {
    required bool hasStorageConflict,
    required bool hasUnverifiedStorage,
  }) {
    final chrome = _chrome;
    final textScaler = MediaQuery.textScalerOf(context);
    final tz = DateTime.now().timeZoneOffset;
    final days = _range.days!;
    final cutoff = now - days * 86400;

    final stats = <_Node>[];
    final grids = <List<List<double?>>>[];
    final fleetBuckets = <HeadroomBucket>[];
    final rawInsights = <String, Insights>{};
    final insightKeys = <_Node, String>{};
    var maxSamples = 0;
    var maxSpan = 0;
    final providerCounts = _providerCounts();
    for (final q in widget.data) {
      if (q.isLocal) continue;
      final all = _bucketsFor(q);
      final win = [
        for (final b in all)
          if (b.start >= cutoff) b,
      ];
      if (win.isEmpty) continue;
      fleetBuckets.addAll(win);
      final ins = Insights.from(win, now, tzOffset: tz);
      if (ins.samples == 0) continue;
      final node = _Node(_providerLabel(q, providerCounts), ins.p50 ?? 0, null)
        ..insights = ins;
      final insightKey = rawInsights.length.toString();
      rawInsights[insightKey] = ins;
      insightKeys[node] = insightKey;
      stats.add(node);
      grids.add(smoothedWeekHourHeatmap(win, tzOffset: tz));
      maxSamples = math.max(maxSamples, ins.samples);
      maxSpan = math.max(maxSpan, ins.spanDays);
    }
    final shrunkInsights = shrinkInsightsReliability(rawInsights);
    for (final node in stats) {
      node.insights = shrunkInsights[insightKeys[node]] ?? node.insights;
    }
    stats.sort(
      (a, b) => (a.insights!.p50 ?? 0).compareTo(b.insights!.p50 ?? 0),
    );

    if (stats.isEmpty) {
      return _card(
        c,
        'OVER $days DAYS',
        'history',
        _empty(
          hasStorageConflict
              ? 'affected history is unavailable'
              : hasUnverifiedStorage
              ? 'history status is unavailable'
              : 'history is still warming up',
          c.muted,
        ),
      );
    }

    final grid = _mergeGrids(grids);
    final bestWindows = bestWeekHourWindows(
      fleetBuckets,
      tzOffset: tz,
      limit: 3,
    );
    int? nextReset;
    for (final quota in widget.data) {
      if (quota.isLocal || !isTrustedQuotaEvidenceAt(quota, now)) continue;
      final reset = bindingWindow(quota, now)?.resetsAt;
      if (reset == null || reset <= now) continue;
      if (nextReset == null || reset < nextReset) nextReset = reset;
    }
    final scheduleHint = weekHourScheduleHint(
      bestWindows,
      now,
      resetsAt: nextReset,
      tzOffset: tz,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _card(
          c,
          'DISTRIBUTION',
          'free % p10-p90, median tick',
          Semantics(
            container: true,
            label: _distributionSemantics(stats),
            excludeSemantics: true,
            child: SizedBox(
              height:
                  stats.length *
                      _scaledChartRowHeight(
                        textScaler,
                        fontSize: AppType.bodySmall,
                        minimum: 26,
                        padding: 10,
                      ) +
                  math.max(14.0, textScaler.scale(AppType.micro) + 3),
              child: CustomPaint(
                painter: _DistPainter(
                  stats,
                  dark,
                  c.fg,
                  c.muted,
                  textScaler,
                  chrome,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        _card(
          c,
          'RELIABILITY & TREND',
          'usable rate, drift per day',
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final n in stats) _statRow(n.label, n.insights!, c),
            ],
          ),
        ),
        const SizedBox(height: 10),
        _card(
          c,
          'CALENDAR',
          'sampled days, oldest to newest',
          Semantics(
            container: true,
            label: _calendarSemantics(stats),
            excludeSemantics: true,
            child: SizedBox(
              height:
                  stats.length *
                  _scaledChartRowHeight(
                    textScaler,
                    fontSize: AppType.bodySmall,
                    minimum: 18,
                    padding: 6,
                  ),
              child: CustomPaint(
                painter: _CalendarPainter(
                  stats,
                  dark,
                  c.fg,
                  c.muted,
                  math.min(days, kRetentionDays),
                  textScaler,
                  chrome,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        _card(
          c,
          'BEST TIME TO RUN',
          'mean free % by weekday/hour',
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                container: true,
                label: _heatmapSemantics(grid, bestWindows),
                excludeSemantics: true,
                child: SizedBox(
                  height: _heatmapChartHeight(textScaler),
                  child: grid == null
                      ? _empty('not enough data', c.muted)
                      : CustomPaint(
                          painter: _HeatmapPainter(
                            grid,
                            dark,
                            c.muted,
                            textScaler,
                            chrome,
                          ),
                        ),
                ),
              ),
              if (bestWindows.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  _bestTimeLine(bestWindows),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.caption,
                    height: 1.25,
                    color: c.fg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              if (scheduleHint != null) ...[
                const SizedBox(height: 4),
                Text(
                  'next strong slot ${scheduleHint.summary}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.caption,
                    height: 1.25,
                    color: c.fg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              const SizedBox(height: 6),
              _legend(c.muted),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Center(
          child: Text(
            '$maxSpan-day span, up to $maxSamples samples per provider',
            style: TextStyle(fontSize: AppType.label, color: c.muted),
          ),
        ),
      ],
    );
  }

  String _distributionSemantics(List<_Node> nodes) {
    final providers = nodes
        .map((node) {
          final insights = node.insights!;
          final low = insights.p10;
          final median = insights.p50;
          final high = insights.p90;
          if (low == null || median == null || high == null) {
            return '${node.label}, insufficient distribution data';
          }
          return '${node.label}, ${low.round()} to ${high.round()} percent free, '
              'median ${median.round()} percent';
        })
        .join('; ');
    return 'Free quota distribution. $providers.';
  }

  String _calendarSemantics(List<_Node> nodes) {
    final providers = nodes
        .map((node) {
          final days = node.insights!.contributionCalendar;
          if (days.isEmpty) return '${node.label}, no sampled days';
          final samples = days.fold<int>(0, (sum, day) => sum + day.samples);
          final weightedFree = samples == 0
              ? 0.0
              : days.fold<double>(
                      0,
                      (sum, day) => sum + day.meanFreePercent * day.samples,
                    ) /
                    samples;
          final spentDays = days.where((day) => day.spent).length;
          final spentText = spentDays == 1
              ? '1 spent day'
              : '$spentDays spent days';
          return '${node.label}, ${days.length} sampled days, '
              'average ${weightedFree.round()} percent free, $spentText';
        })
        .join('; ');
    return 'Quota calendar. $providers.';
  }

  String _heatmapSemantics(
    List<List<double?>>? grid,
    List<WeekHourWindow> bestWindows,
  ) {
    if (grid == null) {
      return 'Best time heatmap. Not enough data.';
    }
    final values = [
      for (final row in grid)
        for (final value in row) ?value,
    ];
    if (values.isEmpty) return 'Best time heatmap. Not enough data.';
    final low = values.reduce(math.min).round();
    final high = values.reduce(math.max).round();
    final best = bestWindows.isEmpty
        ? ''
        : ' Best sampled window ${bestWindows.first.timeLabel}, '
              '${bestWindows.first.scoreFreePercent.round()} percent free.';
    return 'Best time heatmap. Mean free quota ranges from $low to $high '
        'percent by weekday and hour.$best';
  }

  Widget _statRow(
    String label,
    Insights ins,
    ({Color panel, Color fg, Color muted, Color line}) c,
  ) {
    final rel = ins.reliability;
    final trend = ins.trendPerDay;
    final r2 = ins.trendConfidence;
    String trendStr;
    Color trendCol;
    if (trend == null || trend.abs() < 0.05) {
      trendStr = 'flat';
      trendCol = c.muted;
    } else {
      final up = trend > 0;
      trendStr =
          '${up ? '▲' : '▼'} ${trend.abs().toStringAsFixed(1)}%/d'
          '${r2 == null ? '' : ' r2 ${r2.toStringAsFixed(2)}'}';
      trendCol = up ? _greenText : _orangeText;
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 84,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.body,
                fontWeight: FontWeight.w600,
                color: c.fg,
              ),
            ),
          ),
          Expanded(
            child: Text(
              rel == null ? '--' : 'usable ${(rel * 100).round()}%',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.bodySmall,
                color: c.fg,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              trendStr,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: AppType.bodySmall,
                fontWeight: FontWeight.w600,
                color: trendCol,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<List<double?>>? _mergeGrids(List<List<List<double?>>> grids) {
    final sum = List.generate(7, (_) => List<double>.filled(24, 0));
    final cnt = List.generate(7, (_) => List<int>.filled(24, 0));
    var any = false;
    for (final g in grids) {
      if (g.length != 7) continue;
      for (var d = 0; d < 7; d++) {
        for (var h = 0; h < 24; h++) {
          final v = g[d][h];
          if (v != null) {
            sum[d][h] += v;
            cnt[d][h]++;
            any = true;
          }
        }
      }
    }
    if (!any) return null;
    return List.generate(
      7,
      (d) => List.generate(
        24,
        (h) => cnt[d][h] == 0 ? null : sum[d][h] / cnt[d][h],
      ),
    );
  }

  String _bestTimeLine(List<WeekHourWindow> windows) =>
      'Best: ${windows.map((window) => window.summary).join(' | ')}';

  // ---- chrome ----------------------------------------------------------

  Widget _tabs(({Color panel, Color fg, Color muted, Color line}) c) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      child: Container(
        decoration: BoxDecoration(
          color: c.panel,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.line),
        ),
        padding: const EdgeInsets.all(3),
        child: Row(
          children: [
            for (final r in FleetRange.values)
              Expanded(
                child: Semantics(
                  button: true,
                  selected: _range == r,
                  label: '${r.label} analytics range',
                  excludeSemantics: true,
                  onTap: () => setState(() => _range = r),
                  child: Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      excludeFromSemantics: true,
                      borderRadius: BorderRadius.circular(6),
                      focusColor: c.line.withValues(alpha: dark ? 0.65 : 0.45),
                      hoverColor: c.line.withValues(alpha: dark ? 0.36 : 0.24),
                      onTap: () => setState(() => _range = r),
                      child: Container(
                        height: 28,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: _range == r
                              ? c.line.withValues(alpha: dark ? 0.82 : 0.58)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          r.label,
                          style: TextStyle(
                            fontSize: AppType.bodySmall,
                            fontWeight: FontWeight.w700,
                            color: _range == r ? c.fg : c.muted,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _chip(
    String value,
    String label,
    Color accent,
    ({Color panel, Color fg, Color muted, Color line}) c,
  ) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: c.panel,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: c.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppType.stat,
              fontWeight: FontWeight.w700,
              color: accent,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 1),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: AppType.caption, color: c.muted),
          ),
        ],
      ),
    );
  }

  Widget _routeMetric(
    String value,
    String label,
    Color accent,
    ({Color panel, Color fg, Color muted, Color line}) c,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: AppType.stat,
            fontWeight: FontWeight.w700,
            color: accent,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 1),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: AppType.caption, color: c.muted),
        ),
      ],
    );
  }

  Widget _card(
    ({Color panel, Color fg, Color muted, Color line}) c,
    String title,
    String subtitle,
    Widget child,
  ) {
    final largeText = MediaQuery.textScalerOf(context).scale(10) > 14;
    final titleText = Text(
      title,
      style: TextStyle(
        fontSize: AppType.bodySmall,
        fontWeight: FontWeight.w800,
        color: c.fg,
      ),
    );
    final subtitleText = Text(
      subtitle,
      maxLines: largeText ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: AppType.caption, color: c.muted),
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: c.panel,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: c.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (largeText)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [titleText, const SizedBox(height: 2), subtitleText],
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                titleText,
                const SizedBox(width: 8),
                Expanded(child: subtitleText),
              ],
            ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }

  Widget _empty(String text, Color muted) => SizedBox(
    height: 60,
    child: Center(
      child: Text(
        text,
        style: TextStyle(fontSize: AppType.bodySmall, color: muted),
      ),
    ),
  );

  Widget _legend(Color muted) => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      Text(
        'spent',
        style: TextStyle(fontSize: AppType.small, color: muted),
      ),
      const SizedBox(width: 6),
      for (final remaining in const [0, 25, 50, 100])
        Container(
          width: 16,
          height: 8,
          color: fleetColor(remaining, chrome: _chrome),
        ),
      const SizedBox(width: 6),
      Text(
        'free',
        style: TextStyle(fontSize: AppType.small, color: muted),
      ),
    ],
  );

  String _compactInt(int value) {
    if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(1)}M';
    if (value >= 1000) return '${(value / 1000).toStringAsFixed(1)}K';
    return value.toString();
  }

  String _money(double value) {
    if (value <= 0) return r'$0.00';
    if (value < 0.01) return '<\$0.01';
    return '\$${value.toStringAsFixed(2)}';
  }

  String _spendLine(RoutedRequestSummary summary) {
    final parts = [
      if (summary.localRequests > 0) '${summary.localRequests} local',
      if (summary.quotaPlanRequests > 0) '${summary.quotaPlanRequests} quota',
      if (summary.paidApiRequests > 0)
        '${summary.paidApiRequests} paid API (${_money(summary.paidApiCost)})',
      if (summary.unknownSpendRequests > 0)
        '${summary.unknownSpendRequests} unknown',
    ];
    return parts.isEmpty ? 'spend: no labels' : 'spend: ${parts.join(' | ')}';
  }

  String _pipeLine(RoutedRequestSummary summary) {
    final latency = summary.averageLatencyMs == null
        ? 'latency n/a'
        : 'avg ${summary.averageLatencyMs}ms';
    final failures = summary.failedRequests == 0
        ? 'no failures'
        : '${summary.failedRequests} failed';
    final throttled = summary.throttledRequests == 0
        ? ''
        : ', ${summary.throttledRequests} throttled';
    final retry = summary.maxRetryAfterSeconds == null
        ? ''
        : ', retry up to ${_duration(summary.maxRetryAfterSeconds!)}';
    final penalized = [
      for (final h in summary.providerPipeHealth)
        if (h.routingPenaltyPercent > 0)
          '${h.provider} -${h.routingPenaltyPercent.round()}%',
    ];
    final penaltyNote = penalized.isEmpty
        ? ''
        : '; penalties: ${penalized.join(', ')}';
    return 'pipe: ${summary.pipeHealth}, $failures$throttled, $latency$retry$penaltyNote';
  }

  String _age(int then, int now) {
    final seconds = math.max(0, now - then);
    if (seconds < 60) return '${seconds}s';
    if (seconds < 3600) return '${seconds ~/ 60}m';
    if (seconds < 86400) return '${seconds ~/ 3600}h';
    return '${seconds ~/ 86400}d';
  }

  String _duration(int seconds) {
    if (seconds < 60) return '${seconds}s';
    if (seconds < 3600) return '${seconds ~/ 60}m';
    if (seconds < 86400) return '${seconds ~/ 3600}h';
    return '${seconds ~/ 86400}d';
  }
}

double _scaledChartRowHeight(
  TextScaler textScaler, {
  required double fontSize,
  required double minimum,
  required double padding,
}) => math.max(minimum, textScaler.scale(fontSize) + padding);

double _donutChartHeight(List<_Node> nodes, TextScaler textScaler) {
  final rows = nodes.where((node) => node.used > 0.5).length;
  final lineHeight = math.max(18.0, textScaler.scale(AppType.caption) + 4);
  return math.max(150.0, rows * lineHeight + 18);
}

double _heatmapChartHeight(TextScaler textScaler) {
  final labelHeight = textScaler.scale(AppType.micro);
  return math.max(120.0, 7 * (labelHeight + 2) + labelHeight + 6);
}

// ---- painters ----------------------------------------------------------

/// Horizontal headroom bars: free % per provider with its reset, tightest first.
class _BarsPainter extends CustomPainter {
  final List<_Node> nodes;
  final int now;
  final bool dark;
  final Color fg;
  final TextScaler textScaler;
  final AppChromeTheme chrome;
  _BarsPainter(
    this.nodes,
    this.now,
    this.dark,
    this.fg,
    this.textScaler,
    this.chrome,
  );

  @override
  void paint(Canvas canvas, Size size) {
    final track = chrome.gaugeTrack;
    final rowH = size.height / nodes.length;
    final desiredLabelW = math.max(
      70.0,
      textScaler.scale(AppType.bodySmall) * 5.5,
    );
    final desiredValW = math.max(
      78.0,
      textScaler.scale(AppType.bodySmall) * 6.2,
    );
    final availableTextWidth = math.max(80.0, size.width - 28);
    final widthScale = math.min(
      1.0,
      availableTextWidth / (desiredLabelW + desiredValW),
    );
    final labelW = desiredLabelW * widthScale;
    final valW = desiredValW * widthScale;
    final barL = labelW + 6;
    final barW = math.max(1.0, size.width - barL - valW - 6);
    for (var i = 0; i < nodes.length; i++) {
      final n = nodes[i];
      final cy = i * rowH + rowH / 2;
      final bh = math.min(13.0, rowH - 9);
      _line(canvas, n.label, 0, cy, labelW, fg, FontWeight.w600, false);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(barL, cy - bh / 2, barW, bh),
          const Radius.circular(3),
        ),
        Paint()..color = track,
      );
      final w = (n.free / 100).clamp(0.0, 1.0) * barW;
      if (w > 0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(barL, cy - bh / 2, w, bh),
            const Radius.circular(3),
          ),
          Paint()..color = fleetColor(n.free, chrome: chrome),
        );
      }
      final reset = _reset(n.resetsAt, now);
      _valueLine(canvas, '${n.free.round()}%', reset, size.width, valW, cy);
    }
  }

  void _line(
    Canvas canvas,
    String s,
    double x,
    double cy,
    double width,
    Color color,
    FontWeight weight,
    bool right,
  ) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
          fontFamily: AppType.fontFamily,
          fontSize: AppType.bodySmall,
          fontWeight: weight,
          color: color,
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
      ellipsis: '...',
    )..layout(maxWidth: width);
    tp.paint(canvas, Offset(x, cy - tp.height / 2));
  }

  void _valueLine(
    Canvas canvas,
    String pct,
    String reset,
    double rightEdge,
    double width,
    double cy,
  ) {
    final tp = TextPainter(
      text: TextSpan(
        children: [
          TextSpan(
            text: pct,
            style: TextStyle(
              fontFamily: AppType.fontFamily,
              fontSize: AppType.bodySmall,
              fontWeight: FontWeight.w700,
              color: fg,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (reset.isNotEmpty)
            TextSpan(
              text: '  $reset',
              style: TextStyle(
                fontFamily: AppType.fontFamily,
                fontSize: AppType.label,
                color: chrome.muted,
              ),
            ),
        ],
      ),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      textAlign: TextAlign.right,
      maxLines: 1,
      ellipsis: '...',
    )..layout(maxWidth: width);
    tp.paint(canvas, Offset(rightEdge - tp.width, cy - tp.height / 2));
  }

  @override
  bool shouldRepaint(_BarsPainter old) =>
      old.nodes != nodes ||
      old.now != now ||
      old.dark != dark ||
      old.fg != fg ||
      old.textScaler != textScaler ||
      old.chrome.scaffold != chrome.scaffold;
}

/// Donut of consumption share: how spend concentrates across providers.
class _DonutPainter extends CustomPainter {
  final List<_Node> nodes;
  final bool dark;
  final Color fg;
  final Color muted;
  final TextScaler textScaler;
  final AppChromeTheme chrome;
  _DonutPainter(
    this.nodes,
    this.dark,
    this.fg,
    this.muted,
    this.textScaler,
    this.chrome,
  );

  @override
  void paint(Canvas canvas, Size size) {
    final spenders = [
      for (final n in nodes)
        if (n.used > 0.5) n,
    ];
    final total = spenders.fold<double>(0, (a, n) => a + n.used);
    if (total <= 0) return;
    final diameter = math.min(size.height, math.max(70.0, size.width * 0.42));
    final center = Offset(diameter / 2 + 2, size.height / 2);
    final outer = diameter / 2 - 6;
    final inner = outer * 0.58;
    var start = -math.pi / 2;
    for (var i = 0; i < spenders.length; i++) {
      final sweep = 2 * math.pi * (spenders[i].used / total);
      final gap = spenders.length > 1 && sweep > 0.04 ? 0.02 : 0.0;
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: outer),
        start,
        sweep - gap,
        true,
        Paint()..color = chrome.chart[i % chrome.chart.length],
      );
      start += sweep;
    }
    canvas.drawCircle(center, inner, Paint()..color = chrome.card);

    final lx = center.dx + outer + 14;
    final lineHeight = math.max(18.0, textScaler.scale(AppType.caption) + 4);
    var ly = center.dy - (spenders.length * lineHeight / 2);
    for (var i = 0; i < spenders.length; i++) {
      final pct = (spenders[i].used / total * 100).round();
      final tp = TextPainter(
        text: TextSpan(
          children: [
            TextSpan(
              text: '${spenders[i].label}  ',
              style: TextStyle(
                fontFamily: AppType.fontFamily,
                fontSize: AppType.caption,
                color: fg,
              ),
            ),
            TextSpan(
              text: '$pct%',
              style: TextStyle(
                fontFamily: AppType.fontFamily,
                fontSize: AppType.caption,
                fontWeight: FontWeight.w700,
                color: muted,
              ),
            ),
          ],
        ),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: 1,
        ellipsis: '...',
      )..layout(maxWidth: math.max(40, size.width - lx - 18));
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(lx, ly + (tp.height - 9) / 2, 9, 9),
          const Radius.circular(2),
        ),
        Paint()..color = chrome.chart[i % chrome.chart.length],
      );
      tp.paint(canvas, Offset(lx + 14, ly));
      ly += lineHeight;
    }
  }

  @override
  bool shouldRepaint(_DonutPainter old) =>
      old.nodes != nodes ||
      old.dark != dark ||
      old.fg != fg ||
      old.muted != muted ||
      old.textScaler != textScaler ||
      old.chrome != chrome;
}

/// Floating distribution bars: the p10..p90 free range with a p50 tick.
class _DistPainter extends CustomPainter {
  final List<_Node> nodes;
  final bool dark;
  final Color fg;
  final Color muted;
  final TextScaler textScaler;
  final AppChromeTheme chrome;
  _DistPainter(
    this.nodes,
    this.dark,
    this.fg,
    this.muted,
    this.textScaler,
    this.chrome,
  );

  @override
  void paint(Canvas canvas, Size size) {
    final track = chrome.gaugeTrack;
    final axisH = math.max(14.0, textScaler.scale(AppType.micro) + 3);
    final plotH = math.max(1.0, size.height - axisH);
    final rowH = plotH / nodes.length;
    final labelW = math.min(
      size.width * 0.45,
      math.max(70.0, textScaler.scale(AppType.bodySmall) * 5.5),
    );
    final scaleL = labelW + 6;
    final scaleW = math.max(1.0, size.width - scaleL - 8);
    double x(double pct) => scaleL + (pct / 100).clamp(0.0, 1.0) * scaleW;

    final guide = Paint()
      ..color = track
      ..strokeWidth = 1;
    for (final g in const [0.0, 50.0, 100.0]) {
      final gx = x(g);
      canvas.drawLine(Offset(gx, 0), Offset(gx, plotH), guide);
      final tp = TextPainter(
        text: TextSpan(
          text: '${g.round()}%',
          style: TextStyle(
            fontFamily: AppType.fontFamily,
            fontSize: AppType.micro,
            color: muted,
          ),
        ),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout();
      final dx = g == 0.0
          ? gx
          : g == 100.0
          ? math.max(scaleL, gx - tp.width)
          : gx - tp.width / 2;
      tp.paint(canvas, Offset(dx, plotH + 2));
    }

    for (var i = 0; i < nodes.length; i++) {
      final ins = nodes[i].insights!;
      final p10 = ins.p10, p50 = ins.p50, p90 = ins.p90;
      final cy = i * rowH + rowH / 2;
      _label(canvas, nodes[i].label, cy, labelW);
      if (p10 == null || p90 == null) continue;
      final bh = math.min(12.0, math.max(4.0, rowH - 8));
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(x(p10), cy - bh / 2, x(p90), cy + bh / 2),
          const Radius.circular(3),
        ),
        Paint()
          ..color = fleetColor(
            (p10 + p90) / 2,
            chrome: chrome,
          ).withValues(alpha: 0.55),
      );
      if (p50 != null) {
        canvas.drawRect(
          Rect.fromLTWH(x(p50) - 1, cy - bh / 2 - 2, 2, bh + 4),
          Paint()..color = fg,
        );
      }
    }
  }

  void _label(Canvas canvas, String s, double cy, double width) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
          fontFamily: AppType.fontFamily,
          fontSize: AppType.bodySmall,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
      ellipsis: '...',
    )..layout(maxWidth: width);
    tp.paint(canvas, Offset(0, cy - tp.height / 2));
  }

  @override
  bool shouldRepaint(_DistPainter old) =>
      old.nodes != nodes ||
      old.dark != dark ||
      old.fg != fg ||
      old.muted != muted ||
      old.textScaler != textScaler ||
      old.chrome != chrome;
}

/// Compact sampled-day contribution calendar, one row per provider.
class _CalendarPainter extends CustomPainter {
  final List<_Node> nodes;
  final bool dark;
  final Color fg;
  final Color muted;
  final int maxDays;
  final TextScaler textScaler;
  final AppChromeTheme chrome;

  _CalendarPainter(
    this.nodes,
    this.dark,
    this.fg,
    this.muted,
    this.maxDays,
    this.textScaler,
    this.chrome,
  );

  @override
  void paint(Canvas canvas, Size size) {
    if (nodes.isEmpty) return;
    final rowH = size.height / nodes.length;
    final labelW = math.min(
      size.width * 0.45,
      math.max(70.0, textScaler.scale(AppType.bodySmall) * 5.5),
    );
    final availableW = math.max(1.0, size.width - labelW - 8);
    for (var i = 0; i < nodes.length; i++) {
      final cy = i * rowH + rowH / 2;
      _label(canvas, nodes[i].label, cy, labelW);
      final days = nodes[i].insights!.contributionCalendar;
      if (days.isEmpty) continue;
      final requested = math.min(math.max(1, maxDays), days.length);
      final gap = requested > 45 ? 0.6 : 1.2;
      final maxFit = math.max(1, ((availableW + gap) / (1.4 + gap)).floor());
      final count = math.min(requested, maxFit);
      final visible = days.sublist(days.length - count);
      final cellW = ((availableW - gap * (count - 1)) / count).clamp(1.4, 8.0);
      final cellH = math.min(10.0, math.max(3.0, rowH - 6));
      final startX = labelW + 6;
      for (var d = 0; d < visible.length; d++) {
        final day = visible[d];
        final rect = Rect.fromLTWH(
          startX + d * (cellW + gap),
          cy - cellH / 2,
          cellW,
          cellH,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(2)),
          Paint()..color = _dayColor(day),
        );
      }
    }
  }

  Color _dayColor(ContributionDay day) {
    if (day.spent) return fleetColor(0, chrome: chrome);
    if (day.mixed) {
      return fleetColor(math.min(day.meanFreePercent, 25), chrome: chrome);
    }
    final alpha = day.intensity <= 1 ? (dark ? 0.55 : 0.65) : 0.9;
    return fleetColor(
      day.meanFreePercent,
      chrome: chrome,
    ).withValues(alpha: alpha);
  }

  void _label(Canvas canvas, String s, double cy, double width) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
          fontFamily: AppType.fontFamily,
          fontSize: AppType.bodySmall,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
      ellipsis: '...',
    )..layout(maxWidth: width);
    tp.paint(canvas, Offset(0, cy - tp.height / 2));
  }

  @override
  bool shouldRepaint(_CalendarPainter old) =>
      old.nodes != nodes ||
      old.dark != dark ||
      old.fg != fg ||
      old.muted != muted ||
      old.maxDays != maxDays ||
      old.textScaler != textScaler ||
      old.chrome != chrome;
}

/// Fleet 7x24 heatmap with weekday labels: aggregate best-time-to-run.
class _HeatmapPainter extends CustomPainter {
  final List<List<double?>> grid;
  final bool dark;
  final Color muted;
  final TextScaler textScaler;
  final AppChromeTheme chrome;
  _HeatmapPainter(
    this.grid,
    this.dark,
    this.muted,
    this.textScaler,
    this.chrome,
  );

  static const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  @override
  void paint(Canvas canvas, Size size) {
    const cols = 24, rows = 7;
    final labelW = math.min(
      size.width * 0.3,
      math.max(30.0, textScaler.scale(AppType.micro) * 3.5),
    );
    final axisH = math.max(14.0, textScaler.scale(AppType.micro) + 4);
    final gw = size.width - labelW;
    final gh = size.height - axisH;
    final cw = gw / cols, ch = gh / rows;
    final empty = chrome.gaugeTrack;
    for (var r = 0; r < rows; r++) {
      final tp = TextPainter(
        text: TextSpan(
          text: _days[r],
          style: TextStyle(
            fontFamily: AppType.fontFamily,
            fontSize: AppType.micro,
            color: muted,
          ),
        ),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout();
      tp.paint(canvas, Offset(0, r * ch + ch / 2 - tp.height / 2));
      for (var col = 0; col < cols; col++) {
        final v = grid[r][col];
        canvas.drawRect(
          Rect.fromLTWH(labelW + col * cw, r * ch, cw - 0.6, ch - 0.6),
          Paint()..color = v == null ? empty : fleetColor(v, chrome: chrome),
        );
      }
    }
    for (final hh in const [0, 6, 12, 18]) {
      final tp = TextPainter(
        text: TextSpan(
          text: hh == 0
              ? '12a'
              : (hh == 12 ? '12p' : (hh < 12 ? '${hh}a' : '${hh - 12}p')),
          style: TextStyle(
            fontFamily: AppType.fontFamily,
            fontSize: AppType.micro,
            color: muted,
          ),
        ),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
      )..layout();
      tp.paint(canvas, Offset(labelW + hh * cw, gh + 2));
    }
  }

  @override
  bool shouldRepaint(_HeatmapPainter old) =>
      old.grid != grid ||
      old.dark != dark ||
      old.muted != muted ||
      old.textScaler != textScaler ||
      old.chrome != chrome;
}

/// Compact reset countdown, e.g. "3h2m", "2d4h", "now".
String _reset(int? resetsAt, int now) {
  if (resetsAt == null) return '';
  var s = resetsAt - now;
  if (s <= 0) return 'now';
  final d = s ~/ 86400;
  s %= 86400;
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  if (d > 0) return '${d}d${h}h';
  if (h > 0) return '${h}h${m}m';
  return '${m}m';
}
