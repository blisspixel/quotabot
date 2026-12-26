/// Pure renderer for the `quotabot top` live dashboard.
///
/// [renderTopFrame] turns a snapshot into the content lines of one frame and
/// nothing else: no clock read, no terminal control codes, no I/O. The watch
/// loop in `bin/collect.dart` owns the cursor, the alternate screen, the
/// synchronized-output wrapper, and the refresh timing; keeping all of that out
/// of here means the entire layout, color logic, and binding-window collapse are
/// unit tested directly against fixtures (the repo's pure-core rule).
library;

import 'dart:convert';

import 'analysis.dart';
import 'ansi.dart';
import 'drift.dart';
import 'labels.dart';
import 'models.dart';
import 'palette.dart';
import 'profiles.dart';
import 'provenance.dart';
import 'provider_ids.dart';
import 'registry.dart';
import 'route_render.dart';
import 'util.dart';

/// Removes hidden provider/account rows before both routing and rendering.
/// Keys match the durable hide list (`provider` or `provider|account`).
List<ProviderQuota> filterHiddenProvidersForTop(
  Iterable<ProviderQuota> providers,
  Set<String> hiddenQuotaKeys,
) =>
    providers
        .where((quota) => !hiddenTargetsQuota(hiddenQuotaKeys, quota))
        .toList(growable: false);

/// Builds the OSC 52 terminal escape that asks the terminal to copy [text] to
/// the system clipboard. This needs no external process or platform clipboard
/// dependency: the terminal itself does the copy, on the many terminals that
/// support OSC 52. The watch loop writes the result to stdout. Pure.
String osc52Copy(String text) =>
    '\x1B]52;c;${base64.encode(utf8.encode(text))}\x07';

/// Moves a selection [index] within a list of [length] by [delta], clamping to
/// the valid range; an empty list has no selection (-1). Pure, so the keyboard
/// navigation in the live view is unit tested without a terminal.
int moveSelection(int index, int delta, int length) {
  if (length <= 0) return -1;
  final i = index.clamp(0, length - 1);
  return (i + delta).clamp(0, length - 1);
}

/// The orderings the interactive `top` view can cycle through with the `s` key.
/// [defaultOrder] keeps providers in collection order (the historical default);
/// the others float the most relevant provider to the top of its group by a
/// routing metric. The reorder is a pure, tested function ([sortProvidersForTop]);
/// the watch loop only holds which mode is active.
enum TopSort {
  defaultOrder('default'),
  headroom('headroom'),
  burn('burn'),
  strand('strand risk'),
  reset('reset');

  const TopSort(this.label);

  /// Short name shown in the footer keymap.
  final String label;

  /// The single token a user types for `--sort=` (every mode is one word).
  String get cliName => this == defaultOrder ? 'default' : name;

  /// The next mode in the cycle, wrapping around. Drives the `s` key.
  TopSort get next => values[(index + 1) % values.length];

  /// Parses a `--sort=` value (name or label, case-insensitive); null when
  /// unrecognized so the caller can report a usage error.
  static TopSort? parse(String s) {
    final k = s.trim().toLowerCase();
    for (final m in values) {
      if (m.name.toLowerCase() == k || m.label == k) return m;
    }
    if (k == 'fleet' || k == 'none') return defaultOrder;
    if (k == 'risk') return strand;
    return null;
  }
}

/// Reorders [providers] for display under [sort], reading each provider's routing
/// metrics from [suggestion]. The render groups rows into active, cached, and
/// idle bands; this only sets the order within a band.
///
/// Stable and total: providers the sort cannot rank (no metric yet, or a local
/// runtime under a cloud-only metric) keep their original relative order and sink
/// below the ranked ones, so a fleet with no burn history never reshuffles into
/// nonsense. Pure: no clock or I/O, [now] is supplied by the caller.
List<ProviderQuota> sortProvidersForTop(
  List<ProviderQuota> providers,
  RouteSuggestion suggestion,
  int now,
  TopSort sort,
) {
  if (sort == TopSort.defaultOrder) return List.of(providers);
  final cand = {
    for (final c in suggestion.ranked)
      quotaIdentityKey(c.provider, c.account): c
  };

  // (value, rankable). Lower value sorts first; unrankable rows sink and hold
  // their original order. Signs are chosen so each mode's "most urgent" leads.
  (double, bool) keyFor(ProviderQuota q) {
    if (q.isLocal || !isTrustedQuotaEvidenceAt(q, now)) return (0, false);
    switch (sort) {
      case TopSort.headroom:
        final h = providerHeadroom(q, now);
        return (-(h ?? 0), h != null); // most free first
      case TopSort.burn:
        final b = cand[quotaIdentityKeyFor(q)]?.burnPerHour;
        return (-(b ?? 0), b != null && b > 0); // fastest burn first
      case TopSort.strand:
        final p = cand[quotaIdentityKeyFor(q)]?.strandProbability;
        return (-(p ?? 0), p != null); // most likely to strand first
      case TopSort.reset:
        final r = bindingWindow(q, now)?.resetsAt;
        return ((r ?? 0).toDouble(), r != null); // soonest reset first
      case TopSort.defaultOrder:
        return (0, false);
    }
  }

  final decorated = [
    for (var i = 0; i < providers.length; i++)
      (i, providers[i], keyFor(providers[i])),
  ];
  decorated.sort((a, b) {
    final ka = a.$3, kb = b.$3;
    if (ka.$2 != kb.$2) return ka.$2 ? -1 : 1; // ranked rows before unranked
    if (ka.$2) {
      final c = ka.$1.compareTo(kb.$1);
      if (c != 0) return c;
    }
    return a.$1.compareTo(b.$1); // original index keeps the sort stable
  });
  return [for (final d in decorated) d.$2];
}

/// One painted run of text with a known visible width. [paint] is applied only
/// when color is on; it never changes the visible length, so layout math can
/// work in plain characters and still produce correct colored output.
class _Cell {
  final String text;
  final String Function(AnsiStyle, String)? paint;
  const _Cell(this.text, [this.paint]);
}

/// Joins [cells] into a line exactly [width] visible columns wide: truncating
/// when the cells overflow (so a frame never wraps and corrupts the redraw) and
/// padding with spaces when they fall short (so stale text from a previous,
/// longer frame is fully overwritten).
String _line(List<_Cell> cells, int width, AnsiStyle s) {
  final out = StringBuffer();
  var used = 0;
  for (final c in cells) {
    if (used >= width) break;
    // Defense in depth: cell text must never carry raw control bytes, so a
    // provider-sourced string cannot inject escape sequences or skew the
    // width math. quotabot's own styling is applied by paint(), never here.
    var t = stripTerminalControl(c.text);
    if (used + t.length > width) t = t.substring(0, width - used);
    if (t.isEmpty) continue;
    used += t.length;
    out.write(c.paint == null ? t : c.paint!(s, t));
  }
  if (used < width) out.write(' ' * (width - used));
  return out.toString();
}

/// A left side and a right side separated by stretch space, for the header and
/// footer. The right side is dropped before the left if the line is too narrow.
String _justify(List<_Cell> left, List<_Cell> right, int width, AnsiStyle s) {
  int vis(List<_Cell> cells) => cells.fold(0, (n, c) => n + c.text.length);
  final lw = vis(left);
  final rw = vis(right);
  if (lw + 1 + rw > width) return _line(left, width, s);
  return _line([
    ...left,
    _Cell(' ' * (width - lw - rw)),
    ...right,
  ], width, s);
}

const _nameW =
    12; // one wider than the longest provider name, so labels never touch
const _labelW = 8;
const _barMax = 40;

// Row column costs, used to decide what fits before anything is drawn:
// indent(2) name label = the row head; brackets+space(3) "100% free"(10)
// around the bar; then the optional trailing columns.
const _rowCore = 2 + _nameW + _labelW + 3 + 10;
const _resetCost = 2 + 13; // "  resets 4d12h"
const _forecastCost = 13; // "  strand 76%" / "  ~4h left"
const _minReadableBar = 10;

/// Width at or above which the comfortable meter is protected from tags.
const _tagReserveWidth = 100;
const _minBar = 6;

/// Which trailing columns fit at [width], decided once per frame so every row
/// drops the same columns and stays aligned. Under width pressure whole
/// columns yield, forecast first and the reset countdown second, so the view
/// narrows the story instead of clipping words mid-letter.
({bool reset, bool forecast}) topColumnsFor(
  int width, {
  required bool hasForecast,
  bool hasReset = true,
}) {
  final reset = hasReset && width >= _rowCore + _minReadableBar + _resetCost;
  final forecast = hasForecast &&
      (hasReset
          ? reset &&
              width >= _rowCore + _minReadableBar + _resetCost + _forecastCost
          : width >= _rowCore + _minReadableBar + _forecastCost);
  return (reset: reset, forecast: forecast);
}

/// The width of the bar for this frame, shared by every row so they align.
/// The forecast column is reserved only when a forecast exists and fits, and
/// [tagWidth] reserves room for the widest trailing trust/account tag in the
/// fleet, so a fleet with no burn history and no annotations keeps full-width
/// meters while an annotated fleet shrinks its meters instead of clipping.
int _barWidth(int width,
    {required ({bool reset, bool forecast}) columns, int tagWidth = 0}) {
  final overhead = _rowCore +
      (columns.reset ? _resetCost : 0) +
      (columns.forecast ? _forecastCost : 0) +
      tagWidth;
  return (width - overhead).clamp(_minBar, _barMax);
}

/// A compact forward-looking note for a provider's binding window, derived from
/// its routing candidate: the strand probability (chance the window is spent
/// before it resets) when that is material, otherwise a time-to-empty estimate
/// when the provider is visibly burning. Null when there is no burn signal - no
/// history yet, or headroom is steady - so quotabot never invents a forecast.
/// [sev] grades urgency for color: 2 likely to strand, 1 watch, 0 informational.
({String text, int sev})? _forecast(RouteCandidate? c) {
  if (c == null) return null;
  if (c.stale) return null;
  final f = classifyForecast(
    strandProbability: c.strandProbability,
    burnPerHour: c.burnPerHour,
    headroom: c.headroom,
  );
  if (f == null) return null;
  final text = switch (f.kind) {
    ForecastKind.strand => 'strand ${(f.strandProbability! * 100).round()}%',
    ForecastKind.timeToEmpty => _runwayTerse(f.hoursToEmpty!),
  };
  return (text: text, sev: f.severity);
}

/// The compact runway wording for the width-constrained dashboard column.
String _runwayTerse(double hours) => hours >= 24
    ? '~${(hours / 24).round()}d left'
    : hours >= 1
        ? '~${hours.round()}h left'
        : '~${(hours * 60).round()}m left';

/// Paints a forecast note by urgency: red when a strand is likely, orange when
/// it bears watching, dim for a calm time-to-empty estimate.
String _forecastPaint(AnsiStyle s, int sev, String t) =>
    sev == 2 ? s.red(t) : (sev == 1 ? s.orange(t) : s.dim(t));

/// Paints [t] in the palette's headroom color for [remaining] on a truecolor
/// terminal, falling back to the standard named headroom color otherwise.
String _healthPaint(AnsiStyle s, Palette p, double remaining, String t) {
  if (!s.truecolor) return s.health(remaining, t);
  final c = p.rgbFor(remaining);
  return s.rgb(c.r, c.g, c.b, t);
}

/// Paints [t] bold, and in the palette accent on a truecolor terminal. Used for
/// the wordmark and the route arrow.
String _accent(AnsiStyle s, Palette p, String t) {
  final bolded = s.bold(t);
  return s.truecolor
      ? s.rgb(p.accent.r, p.accent.g, p.accent.b, bolded)
      : bolded;
}

/// A horizontal meter: filled to the used fraction. On a truecolor terminal the
/// fill is a palette gradient (cells nearer the used frontier run toward the
/// spent color, so the bar visibly "heats up" toward exhaustion); otherwise it
/// falls back to a single headroom-colored fill. htop-style, btop-grade gradient.
List<_Cell> _bar(
    double usedPct, double remaining, int barW, AnsiStyle s, Palette p,
    {required bool paintHealth}) {
  final filled = ((usedPct.clamp(0, 100) / 100) * barW).round().clamp(0, barW);
  final cells = <_Cell>[_Cell('[', (s, t) => s.dim(t))];
  if (!paintHealth) {
    cells.add(_Cell('█' * filled, (s, t) => s.dim(t)));
  } else if (s.truecolor) {
    for (var i = 0; i < filled; i++) {
      final cellRemaining = 100.0 * (1 - (i + 1) / barW);
      cells.add(_Cell('█', (s, t) => _healthPaint(s, p, cellRemaining, t)));
    }
  } else {
    cells.add(_Cell('█' * filled, (s, t) => s.health(remaining, t)));
  }
  cells.add(_Cell('░' * (barW - filled), (s, t) => s.dim(t)));
  cells.add(_Cell(']', (s, t) => s.dim(t)));
  return cells;
}

/// Compact trust annotation for a provider row. It stays on the first row only
/// and is included in width planning, so spend class and stale state are visible
/// without wrapping the dashboard. A local headline already states loaded or
/// ready, so its tag names only the evidence class instead of repeating state.
String _topTrustTag(ProviderQuota q, int now, {double pipePenalty = 0}) {
  if (q.isLocal) {
    return ' (${q.sourceClass.label})';
  }
  final parts = <String>[
    _topReadState(q, now, pipePenalty: pipePenalty),
    q.sourceClass.label,
  ];
  final admission = requestAdmissionLabel(q.requestAdmission);
  if (admission != null) parts.add(admission);
  final spendClass = providerSpendClass(q);
  if (spendClass != null) parts.add(spendClass);
  return ' (${parts.join(', ')})';
}

/// True when a row is an ordinary, current, account-wide read with nothing
/// unusual to disclose, so its provenance tag repeats what the band heading and
/// the meter already say. Cached, drifted, this-machine, passive, status-only,
/// penalized, and failed rows are never routine: those tags are the whole point.
bool _isRoutineLiveRead(ProviderQuota q, int now, {double pipePenalty = 0}) =>
    q.ok &&
    pipePenalty <= 0 &&
    !q.requestAdmission.blocksRequests &&
    !q.stale &&
    !q.isLocal &&
    !q.perMachine &&
    q.driftReason == null &&
    q.suspect == null &&
    q.sourceClassViolation == null &&
    q.sourceClass == ProviderSourceClass.authoritativeLive &&
    q.windows.isNotEmpty &&
    isTrustedQuotaEvidenceAt(q, now);

String _topReadState(ProviderQuota q, int now, {double pipePenalty = 0}) {
  if (q.driftReason != null) {
    final age = q.asOf > 0 && now > q.asOf
        ? ' ${compactAge(now - q.asOf, floorNow: true)}'
        : '';
    return 'provider drift$age';
  }
  if (!q.ok) return 'error';
  if (q.sourceClassViolation != null) return 'invalid evidence';
  if (q.isLocal) {
    if (q.stale) return _cachedTopState(q, now);
    if (q.asOf <= 0 || q.asOf > now + kQuotaEvidenceClockSkewSeconds) {
      return 'unverified';
    }
    if (!isLocalRuntimeReachableAt(q, now) || q.error != null) {
      return 'unavailable';
    }
    return switch (q.localGenerationReadiness) {
      'loaded' => 'loaded',
      'cold' => 'ready',
      _ => 'reachable',
    };
  }
  if (q.stale) {
    return _cachedTopState(q, now);
  }
  if (q.suspect != null) return 'review reading';
  if (q.windows.isEmpty && (q.status ?? '').isEmpty) return 'no live data';
  if (q.windows.isEmpty) return 'metadata';
  if (!isTrustedQuotaEvidenceAt(q, now)) return 'unverified';
  if (pipePenalty > 0) return 'live, -${pipePenalty.round()}% pipe';
  return 'live';
}

String _cachedTopState(ProviderQuota q, int now) {
  final age = q.asOf > 0 && now > q.asOf
      ? ' ${compactAge(now - q.asOf, floorNow: true)}'
      : '';
  return 'cached$age';
}

String? _topEvidenceLabel(ProviderQuota q, int now) {
  if (q.driftReason != null) return 'last trusted';
  if (q.stale) return 'last known';
  if (q.windows.isNotEmpty && !isTrustedQuotaEvidenceAt(q, now)) {
    return 'unverified';
  }
  if (q.sharedFromCaptureAt == q.asOf) return 'live shared';
  return null;
}

bool _isCollapsedSpent(ProviderQuota q, int now) {
  final binding = bindingWindow(q, now);
  final headroom = providerHeadroom(q, now);
  return binding != null && headroom != null && headroom <= kSpentHeadroomFloor;
}

/// The three bands the `top` dashboard groups providers into, borrowing htop's
/// "read the shape, not the digits" idea: usable-now floats up, has-evidence-but-
/// not-live sits in the middle, and dead weight collapses to a single line.
enum TopSection {
  /// Live, trusted quota - including a spent live window that is out of quota.
  active,

  /// Has quota evidence but is not a live observation: stale/cached, drifted,
  /// unverified, or a failed fetch. Rendered as compact one-liners.
  cached,

  /// No live quota to show at all (no windows, not configured, unreachable
  /// local runtime). Each keeps a single compact row, without the verbose setup
  /// hint, so these never dominate the frame.
  idle,
}

/// Classifies one provider into its [TopSection] at [now]. Pure and total, so
/// the renderer and the cursor-navigation model can agree on ordering by both
/// calling it over the same sorted list.
TopSection topSectionFor(ProviderQuota q, int now) {
  // A failure is never idle: a signed-out provider, a rejected read, quarantined
  // evidence, or a provider pushing back is the most actionable thing on the
  // screen, so it keeps its own full row (error, recovery hint, and diagnostic)
  // in the middle band. An HTTP status or retry hint marks a read that actually
  // reached the provider and failed, which separates a 403 that needs
  // reconnecting from a passively detected tool that simply has no quota API.
  final failing = !q.ok ||
      q.driftReason != null ||
      q.httpStatus != null ||
      (q.retryAfterSeconds ?? 0) > 0;
  if (q.isLocal) {
    if (isLocalRuntimeAvailableAt(q, now)) return TopSection.active;
    return failing ? TopSection.cached : TopSection.idle;
  }
  if (q.windows.isEmpty) return failing ? TopSection.cached : TopSection.idle;
  final headroom = providerHeadroom(q, now);
  if (headroom == null) return TopSection.cached;
  final liveUsable = q.ok &&
      !q.stale &&
      q.driftReason == null &&
      isTrustedQuotaEvidenceAt(q, now);
  if (liveUsable) return TopSection.active;
  // Ancient last-known with its meter already withdrawn is unused inventory,
  // not a live failure. Keep signed-out, drifted, and recent cached rows in
  // the attention band.
  final withdrawnIdle = q.ok &&
      q.stale &&
      q.driftReason == null &&
      q.httpStatus == null &&
      (q.retryAfterSeconds ?? 0) <= 0 &&
      (q.error == null || q.error!.isEmpty) &&
      !hasDisplayableStaleMeterAt(q, now);
  return withdrawnIdle ? TopSection.idle : TopSection.cached;
}

/// A snapshot partitioned into the three [TopSection] bands, order preserved
/// from the input (so an already-sorted list stays sorted within each band).
class TopSectionGroups {
  final List<ProviderQuota> active;
  final List<ProviderQuota> cached;
  final List<ProviderQuota> idle;

  const TopSectionGroups({
    required this.active,
    required this.cached,
    required this.idle,
  });

  /// The rows a cursor can land on: active then cached, in render order. Idle
  /// providers collapse to one shared line and are not individually selectable.
  List<ProviderQuota> get selectable => [...active, ...cached];
}

/// Splits [providers] into active/cached/idle bands, preserving input order.
TopSectionGroups partitionTopSections(List<ProviderQuota> providers, int now) {
  final active = <ProviderQuota>[];
  final cached = <ProviderQuota>[];
  final idle = <ProviderQuota>[];
  for (final q in providers) {
    switch (topSectionFor(q, now)) {
      case TopSection.active:
        active.add(q);
      case TopSection.cached:
        cached.add(q);
      case TopSection.idle:
        idle.add(q);
    }
  }
  return TopSectionGroups(active: active, cached: cached, idle: idle);
}

/// The width a provenance tag may claim on a quota row.
///
/// The meter is the reason this view exists: it is what the eye reads first and
/// what makes a full window legible at a glance. Budgeting tags against the bare
/// minimum bar let a long tag such as "(live, authoritative, quota plan)" - which
/// repeats on every healthy row and says the same thing each time - shrink the
/// meter to a stub on a mid-width terminal, so a wider terminal could render a
/// worse frame than a narrow one. Reserve a comfortable meter first and let tags
/// have what is genuinely left over, so a tag appears only when it costs nothing
/// that matters. Nothing is lost when it does not fit: the same provenance is on
/// the selected row's detail and in doctor.
int _trailingTagBudget(
  int width,
  ({bool reset, bool forecast}) columns,
) =>
    width -
    _rowCore -
    _minBar -
    (columns.reset ? _resetCost : 0) -
    (columns.forecast ? _forecastCost : 0);

({String trustTag, String accountTag}) _visibleCloudTags({
  required String trustTag,
  required String accountTag,
  required int budget,
}) {
  if (trustTag.length + accountTag.length <= budget) {
    return (trustTag: trustTag, accountTag: accountTag);
  }
  if (accountTag.length <= budget) {
    return (trustTag: '', accountTag: accountTag);
  }
  return (trustTag: '', accountTag: '');
}

({String trustTag, String accountTag}) _visibleInlineTags({
  required int width,
  required String text,
  required String trustTag,
  required String accountTag,
}) {
  final budget = width - (2 + _nameW + _labelW) - text.length;
  return _visibleCloudTags(
    trustTag: trustTag,
    accountTag: accountTag,
    budget: budget,
  );
}

String _routeAccountTag(
  RouteCandidate c,
  Map<String, int> providerCounts,
) =>
    (providerCounts[c.provider] ?? 0) > 1 &&
            quotaAccountBelongsOnGlance(c.account)
        ? ' @${quotaAccountDisplayLabel(c.account)}'
        : '';

String _visibleRouteAccountTag({
  required String accountTag,
  required int width,
  required int fixedHeadWidth,
  required int minReasonWidth,
}) =>
    fixedHeadWidth + accountTag.length + minReasonWidth <= width
        ? accountTag
        : '';

/// The leading columns of a data row: cursor, provider name (only on the first
/// window of a provider), then the window label. The selected provider's name
/// takes the palette accent so the cursor row reads at a glance.
List<_Cell> _rowHead(String name, String label,
        {bool selected = false, Palette? palette}) =>
    [
      _Cell(selected ? '> ' : '  ', (s, t) => s.bold(t)),
      _Cell(
          name.padRight(_nameW),
          selected && palette != null
              ? (s, t) => _accent(s, palette, t)
              : (s, t) => s.bold(t)),
      _Cell(label.padRight(_labelW), (s, t) => s.dim(t)),
    ];

/// The rows for one cloud (metered) provider, honoring the binding-window
/// collapse: when the most constrained window is spent, the whole provider
/// collapses to a single "<label> spent" line instead of showing a misleading
/// healthy shorter window. [columns] carries the frame-wide decision of which
/// trailing columns fit; [trustTag] carries read/spend provenance, and
/// [accountTag] labels this row's account when the fleet holds more than one
/// account of the same provider.
List<String> _providerRows(ProviderQuota q, int now, int width, AnsiStyle s,
    Palette p, int barW, ({String text, int sev})? forecast,
    {bool selected = false,
    ({bool reset, bool forecast}) columns = (reset: true, forecast: true),
    String trustTag = '',
    String accountTag = '',
    bool compact = false,
    double pipePenalty = 0}) {
  if (!q.ok) {
    final retry = providerRetrySummary(q);
    final text = q.driftReason != null
        ? 'legacy evidence quarantined'
        : retry ?? (q.error?.isNotEmpty == true ? q.error! : 'read failed');
    final visibleTags = _visibleInlineTags(
      width: width,
      text: text,
      trustTag: trustTag,
      accountTag: accountTag,
    );
    return [
      _line([
        ..._rowHead(q.displayName, '', selected: selected, palette: p),
        _Cell(text, retry == null ? (s, t) => s.red(t) : (s, t) => s.yellow(t)),
        _Cell(visibleTags.trustTag, (s, t) => s.dim(t)),
        _Cell(visibleTags.accountTag, (s, t) => s.dim(t)),
      ], width, s),
      if (retry != null && q.error?.isNotEmpty == true)
        _line([
          const _Cell('  '),
          _Cell(' ' * (_nameW + _labelW)),
          _Cell('diagnostic: ${q.error}', (s, t) => s.dim(t)),
        ], width, s),
    ];
  }
  if (q.windows.isEmpty) {
    final status = q.status?.isNotEmpty == true ? q.status! : 'no live data';
    final authRecovery = (q.httpStatus == 401 || q.httpStatus == 403) &&
            q.provider == 'antigravity'
        ? 'live quota needs reconnecting - run: quotabot login antigravity'
        : null;
    final failureSummary = authRecovery ?? providerFailureSummary(q);
    final visibleTags = _visibleInlineTags(
      width: width,
      text: status,
      trustTag: trustTag,
      accountTag: accountTag,
    );
    return [
      _line([
        ..._rowHead(q.displayName, '', selected: selected, palette: p),
        _Cell(status, (s, t) => s.dim(t)),
        _Cell(visibleTags.trustTag, (s, t) => s.dim(t)),
        _Cell(visibleTags.accountTag, (s, t) => s.dim(t)),
      ], width, s),
      if (!compact && q.error?.isNotEmpty == true && failureSummary != q.error)
        _line([
          const _Cell('  '),
          _Cell(' ' * (_nameW + _labelW)),
          _Cell(failureSummary, (s, t) => s.yellow(t)),
        ], width, s),
      if (!compact && q.error?.isNotEmpty == true)
        _line([
          const _Cell('  '),
          _Cell(' ' * (_nameW + _labelW)),
          _Cell('diagnostic: ${q.error}', (s, t) => s.dim(t)),
        ], width, s),
    ];
  }

  final binding = bindingWindow(q, now);
  final headroom = providerHeadroom(q, now);
  final evidenceLabel = _topEvidenceLabel(q, now);
  final trusted = evidenceLabel == null && isTrustedQuotaEvidenceAt(q, now);
  // Last-known numbers still use the headroom scale: a weekly pool at 6% free
  // is red even when the live read is deferred. Drift (last trusted) stays dim
  // because those values were rejected.
  final paintHealth = q.driftReason == null;
  // Unbounded stale evidence keeps its last known number but loses the meter:
  // a bar drawn from a reading no reset boundary can invalidate asserts a
  // currency the evidence does not have. See [hasDisplayableStaleMeterAt].
  final showMeter = hasDisplayableStaleMeterAt(q, now);
  if (headroom == null) {
    const text = 'quota balance unavailable';
    final visibleTags = _visibleInlineTags(
      width: width,
      text: text,
      trustTag: trustTag,
      accountTag: accountTag,
    );
    return [
      _line([
        ..._rowHead(q.displayName, '', selected: selected, palette: p),
        _Cell(text, (s, t) => s.dim(t)),
        _Cell(visibleTags.trustTag, (s, t) => s.dim(t)),
        _Cell(visibleTags.accountTag, (s, t) => s.dim(t)),
      ], width, s),
      ..._detailRows(q, width, s, now: now, selected: selected),
    ];
  }
  if (binding != null && headroom <= kSpentHeadroomFloor) {
    // A cached spend with its reset still ahead is the same fact as a live
    // spend: name the window as spent and say when it resets. "was spent
    // (last known)" plus a second refresh-failed line says that twice.
    final knownSpend = evidenceLabel == 'last known' &&
        binding.resetsAt != null &&
        binding.resetsAt! > now;
    final reset = !columns.reset || binding.resetsAt == null
        ? ''
        : !trusted && binding.resetsAt! <= now
            ? passedResetAdvice(manual: q.isManual)
            : knownSpend || trusted
                ? spentResetPhrase(binding.resetsAt!, now)
                : 'reset ${countdown(binding.resetsAt!, now)}';
    final openPool = openDisagreementPoolHeadroom(q, now);
    final isPartial = openPool != null && (trusted || knownSpend);
    final state = isPartial
        ? 'partial (${openPool.round()}% open)'
        : trusted || knownSpend
            ? 'spent'
            : 'was spent (${evidenceLabel!})';
    final text = '$state${reset.isEmpty ? '' : '   $reset'}';
    final visibleTags = _visibleInlineTags(
      width: width,
      text: text,
      trustTag: trustTag,
      accountTag: accountTag,
    );
    final rows = <String>[
      _line([
        ..._rowHead(q.displayName, binding.label,
            selected: selected, palette: p),
        _Cell(
          state,
          (s, t) => q.driftReason != null
              ? s.dim(t)
              : isPartial
                  ? s.yellow(t)
                  : s.red(t),
        ),
        if (reset.isNotEmpty) _Cell('   $reset', (s, t) => s.dim(t)),
        _Cell(visibleTags.trustTag, (s, t) => s.dim(t)),
        _Cell(visibleTags.accountTag, (s, t) => s.dim(t)),
      ], width, s),
    ];
    // A spent short window clears soon; if a longer window still has room, show
    // it so the glance answers "is it worth waiting?" instead of hiding the
    // weekly cap behind the spent 5-hour line. Partial Antigravity rows
    // surface the named pools and their secondary window notes directly below,
    // so skip repeating an anonymous secondary window bar here.
    final secondary = isPartial ? null : secondaryVisibleWindow(q, now);
    if (secondary != null) {
      final used = quotaWindowUsedPercent(q, secondary, now);
      final remaining = 100 - used;
      final secReset = secondary.resetsAt == null
          ? ''
          : trusted
              ? '   resets ${countdown(secondary.resetsAt!, now)}'
              : secondary.resetsAt! <= now
                  ? '   ${passedResetAdvice(manual: q.isManual)}'
                  : '   reset ${countdown(secondary.resetsAt!, now)}';
      rows.add(_line([
        ..._rowHead('', secondary.label, palette: p),
        _Cell(
            '${remaining.round().toString().padLeft(3)}% '
            '${evidenceLabel ?? 'free'}$secReset',
            (s, t) =>
                paintHealth ? _healthPaint(s, p, remaining, t) : s.dim(t)),
      ], width, s));
    }
    _addScopedQuotaRows(
      rows,
      q,
      now: now,
      width: width,
      s: s,
      p: p,
      barW: barW,
      columns: columns,
      evidenceLabel: evidenceLabel,
      paintHealth: paintHealth,
      showMeter: showMeter,
      first: false,
      selected: selected,
    );
    rows.addAll(_detailRows(q, width, s,
        now: now, selected: selected, pipePenalty: pipePenalty));
    return rows;
  }

  final lines = <String>[];
  var first = true;
  for (final w in q.windows) {
    final used = quotaWindowUsedPercent(q, w, now);
    final remaining = 100 - used;
    final reset = w.resetsAt == null
        ? ''
        : trusted
            ? 'resets ${countdown(w.resetsAt!, now)}'
            : w.resetsAt! <= now
                ? passedResetAdvice(manual: q.isManual)
                : 'reset ${countdown(w.resetsAt!, now)}';
    final showForecast = trusted &&
        columns.forecast &&
        forecast != null &&
        w.label == binding?.label;
    final headroomNumber = remaining.round().toString().padLeft(3);
    final headroomText = evidenceLabel == null
        ? '$headroomNumber% free'
        : '$headroomNumber% free, $evidenceLabel';
    lines.add(_line([
      ..._rowHead(first ? q.displayName : '', w.label,
          selected: first && selected, palette: p),
      if (showMeter)
        ..._bar(used, remaining, barW, s, p, paintHealth: paintHealth)
      else
        // Hold the meter's exact width so every column right of it stays
        // aligned with the rows that still draw one.
        _Cell(' ' * (barW + 2)),
      _Cell(' '),
      _Cell(headroomText,
          (s, t) => paintHealth ? _healthPaint(s, p, remaining, t) : s.dim(t)),
      // The reset column is padded to its reserved width so the forecast and
      // Trust/account tags line up vertically across every row.
      if (columns.reset) ...[
        const _Cell('  '),
        _Cell(reset.padRight(_resetCost - 2), (s, t) => s.dim(t)),
      ],
      if (columns.forecast) ...[
        const _Cell('  '),
        if (showForecast)
          _Cell(forecast.text.padRight(_forecastCost - 2),
              (s, t) => _forecastPaint(s, forecast.sev, t))
        else
          _Cell(' ' * (_forecastCost - 2)),
      ],
      if (first) _Cell(trustTag, (s, t) => s.dim(t)),
      if (first) _Cell(accountTag, (s, t) => s.dim(t)),
    ], width, s));
    first = false;
  }
  _addScopedQuotaRows(
    lines,
    q,
    now: now,
    width: width,
    s: s,
    p: p,
    barW: barW,
    columns: columns,
    evidenceLabel: evidenceLabel,
    paintHealth: paintHealth,
    showMeter: showMeter,
    first: first,
    selected: selected,
  );
  lines.addAll(_detailRows(q, width, s,
      now: now, selected: selected, pipePenalty: pipePenalty));
  return lines;
}

String _scopedTopLabel(ModelQuota quota) {
  final name = quota.model.trim();
  if (name.isEmpty) return 'scoped';
  final compact = name.toLowerCase().startsWith('fable') ? 'fable' : name;
  return compact.length <= _labelW ? compact : compact.substring(0, _labelW);
}

void _addScopedQuotaRows(
  List<String> lines,
  ProviderQuota q, {
  required int now,
  required int width,
  required AnsiStyle s,
  required Palette p,
  required int barW,
  required ({bool reset, bool forecast}) columns,
  required String? evidenceLabel,
  required bool paintHealth,
  required bool showMeter,
  required bool first,
  required bool selected,
}) {
  var leading = first;
  for (final modelQuota
      in sparseScopedModelQuotas(q, glance: !selected, now: now)) {
    final remaining = modelQuota.remainingPercent!;
    final used = 100 - remaining;
    final reset = modelQuota.resetsAt == null
        ? ''
        : evidenceLabel == null && modelQuota.resetsAt! > now
            ? 'resets ${countdown(modelQuota.resetsAt!, now)}'
            : modelQuota.resetsAt! <= now
                ? passedResetAdvice(manual: q.isManual)
                : 'reset ${countdown(modelQuota.resetsAt!, now)}';
    final scopedLabel = evidenceLabel == null &&
            modelQuota.resetsAt != null &&
            modelQuota.resetsAt! <= now
        ? 'last observed'
        : evidenceLabel;
    final headroomText =
        '${remaining.round().toString().padLeft(3)}% ${scopedLabel ?? 'free'}';
    lines.add(_line([
      ..._rowHead(leading ? q.displayName : '', _scopedTopLabel(modelQuota),
          palette: p),
      if (showMeter)
        ..._bar(used, remaining, barW, s, p, paintHealth: paintHealth)
      else
        _Cell(' ' * (barW + 2)),
      _Cell(' '),
      _Cell(headroomText,
          (s, t) => paintHealth ? _healthPaint(s, p, remaining, t) : s.dim(t)),
      if (columns.reset) ...[
        const _Cell('  '),
        _Cell(reset.padRight(_resetCost - 2), (s, t) => s.dim(t)),
      ],
      if (columns.forecast) ...[
        const _Cell('  '),
        _Cell(' ' * (_forecastCost - 2)),
      ],
    ], width, s));
    leading = false;
  }
}

/// The rows for one local runtime: a headline (what is loaded) plus free VRAM
/// on the glance. Selected rows add host RAM, utilization, disk, and
/// loaded-model context, matching an opened desktop card. The trust tag yields
/// on narrow terminals so the status itself never clips.
List<String> _localRows(
  ProviderQuota q,
  int now,
  int width,
  AnsiStyle s,
  Palette p, {
  bool selected = false,
}) {
  final reachable = isLocalRuntimeReachableAt(q, now) && q.error == null;
  final available = isLocalRuntimeAvailableAt(q, now);
  final status = reachable
      ? localRuntimeStatusLabel(q)
      : (q.error?.isNotEmpty == true ? q.error! : 'unreachable');
  // The trust tag renders only when the whole row fits, so a long model list on
  // a narrow terminal keeps its status text intact instead of clipping the tag.
  const head = 2 + _nameW + _labelW;
  final trustTag = _topTrustTag(q, now);
  final showTrust = head + status.length + 2 + trustTag.length <= width;
  final lines = <String>[
    _line([
      ..._rowHead(q.displayName, 'local', selected: selected, palette: p),
      _Cell(
          status,
          (s, t) => !q.ok || q.error != null
              ? s.red(t)
              : (available && q.localGenerationReadiness == 'loaded'
                  ? s.cyan(t)
                  : s.dim(t))),
      if (showTrust) ...[
        const _Cell('  '),
        _Cell(trustTag, (s, t) => s.dim(t)),
      ],
    ], width, s),
  ];
  lines.addAll(_detailRows(q, width, s, now: now, selected: selected));
  return lines;
}

/// The provider's annotation lines (for example Codex's redeemable reset-credit
/// escape hatch, or Antigravity's higher-local-limit note), indented under the
/// headline the same way the desktop app and `doctor` render them. Kept as a
/// shared helper so every card - a healthy quota row, a spent one, and a local
/// runtime - surfaces the same detail instead of dropping it. A spent card in
/// particular must still show an available reset so the glance answers "is there
/// a way to keep working now?" and not only "when does it come back?".
List<String> _detailRows(
  ProviderQuota q,
  int width,
  AnsiStyle s, {
  required int now,
  bool selected = false,
  double pipePenalty = 0,
}) {
  final rows = <String>[];
  // Detail text is indented past the name and label columns, so it must be
  // trimmed against the space that actually remains. Yielding at a word boundary
  // with an ellipsis keeps a recovery hint readable instead of clipping it
  // mid-word at the frame edge.
  final detailRoom = width - 2 - (_nameW + _labelW);
  String fit(String text) => _fitReason(text, detailRoom);
  if (pipePenalty > 0 && !q.isLocal) {
    final text =
        'active pipe penalty (-${pipePenalty.round()}% in routing); check quota or retry-after';
    for (final line in _wrapReason(text, detailRoom)) {
      rows.add(_line([
        const _Cell('  '),
        _Cell(' ' * (_nameW + _labelW)),
        _Cell(line, (s, t) => s.yellow(t)),
      ], width, s));
    }
  }
  // A redeemable off-cycle reset leads in green: it is the way to keep working
  // now, so it must not read as one more dim note under a spent card.
  final poolSplit = disagreementModelQuotas(q, now);
  final crowded = crowdedModelUsageGlance(q, now);
  if (poolSplit.isNotEmpty || crowded != null) {
    final summary = poolSplit.isNotEmpty
        ? disagreementPoolSummary(
            orderedDisagreementPoolsForDisplay(poolSplit),
            spentReset: (reset) => spentResetPhrase(reset, now),
          )
        : crowded!;
    for (final line in _wrapReason(summary, detailRoom)) {
      rows.add(_line([
        const _Cell('  '),
        _Cell(' ' * (_nameW + _labelW)),
        _Cell(line, (s, t) => s.dim(t)),
      ], width, s));
    }
  }
  final reset = resetAvailableMessage(q);
  if (reset != null) {
    rows.add(_line([
      const _Cell('  '),
      _Cell(' ' * (_nameW + _labelW)),
      _Cell(reset, (s, t) => s.green(t)),
    ], width, s));
  }
  if (q.driftReason != null && selected) {
    final cause = plainFailureCause(
      q,
      now: now,
      activePipePenalty: pipePenalty,
    );
    if (cause != null) {
      for (final line in _wrapReason(cause, detailRoom)) {
        rows.add(_line([
          const _Cell('  '),
          _Cell(' ' * (_nameW + _labelW)),
          _Cell(line, (s, t) => s.yellow(t)),
        ], width, s));
      }
    }
  }
  if (!q.isLocal &&
      q.stale &&
      q.driftReason == null &&
      q.error?.isNotEmpty == true &&
      !staleRefreshRepeatsSpentWindow(q, now)) {
    final quietSpend = spentResetStillAhead(q, now);
    final retry = providerRetrySummary(
      q,
      showingLastKnown: !quietSpend,
    );
    final text = retry == null
        ? 'live read failed: ${q.error}'
        : quietSpend
            ? retry
            : '$retry: ${q.error}';
    // The repair step is the payload of this row, so it wraps rather than
    // losing its second half to an ellipsis.
    for (final line in _wrapReason(text, detailRoom)) {
      rows.add(_line([
        const _Cell('  '),
        _Cell(' ' * (_nameW + _labelW)),
        _Cell(line, (s, t) => retry != null ? s.yellow(t) : s.red(t)),
      ], width, s));
    }
  }
  final details = q.isLocal
      ? [
          ...localRuntimeGlanceDetails(q),
          if (selected) ...localRuntimeExpandedDetails(q),
        ]
      : selected
          ? q.details
          : const <String>[];
  for (final d in details) {
    rows.add(_line([
      const _Cell('  '),
      _Cell(' ' * (_nameW + _labelW)),
      _Cell(fit(d), (s, t) => s.dim(t)),
    ], width, s));
  }
  return rows;
}

/// One footer chunk with its yield order under width pressure. Chunks with a
/// higher [drop] value disappear first; -1 never drops. Whole chunks yield so
/// a narrow footer never shows a clipped, unusable key hint.
class _Seg {
  final List<_Cell> cells;
  final int drop;
  const _Seg(this.cells, this.drop);
}

/// Fits [segs] into [width] by removing whole segments in drop order.
List<_Cell> _fitSegments(List<_Seg> segs, int width) {
  final kept = List.of(segs);
  int vis() =>
      kept.fold(0, (n, g) => n + g.cells.fold(0, (m, c) => m + c.text.length));
  while (vis() > width) {
    _Seg? worst;
    for (final g in kept) {
      if (g.drop < 0) continue;
      if (worst == null || g.drop > worst.drop) worst = g;
    }
    if (worst == null) break;
    kept.remove(worst);
  }
  return [for (final g in kept) ...g.cells];
}

/// Trims [reason] to fit [available] columns, cutting at a word boundary and
/// ending with an ellipsis, so the route line never clips mid-word at the
/// frame edge.
String _fitReason(String reason, int available) {
  if (reason.length <= available) return reason;
  if (available <= 3) return '';
  var cut = reason.substring(0, available - 3);
  final space = cut.lastIndexOf(' ');
  if (space > available ~/ 2) cut = cut.substring(0, space);
  return '${cut.trimRight()}...';
}

/// Wraps [text] across at most [maxLines] rows of [available] columns, breaking
/// at word boundaries.
///
/// A recovery instruction is the most actionable string in the frame, and
/// ellipsizing it at the first line delivers the diagnosis without the fix
/// ("open Kiro and refresh its usage view before..."). Wrapping spends one more
/// row to finish the sentence. The line budget stays small so a long provider
/// error still cannot dominate the frame; only the last line can be ellipsized.
List<String> _wrapReason(String text, int available, {int maxLines = 2}) {
  if (available <= 3) return const [];
  if (text.length <= available) return [text];
  final words = text.split(' ').where((word) => word.isNotEmpty).toList();
  final lines = <String>[];
  var index = 0;
  while (index < words.length && lines.length < maxLines) {
    // The last line carries whatever is left, trimmed with an ellipsis if the
    // budget still cannot hold it.
    if (lines.length == maxLines - 1) {
      lines.add(_fitReason(words.sublist(index).join(' '), available));
      break;
    }
    var line = '';
    while (index < words.length) {
      final candidate = line.isEmpty ? words[index] : '$line ${words[index]}';
      if (candidate.length > available) break;
      line = candidate;
      index++;
    }
    if (line.isEmpty) {
      // A single word wider than the column cannot be wrapped at a boundary.
      lines.add(_fitReason(words.sublist(index).join(' '), available));
      break;
    }
    lines.add(line);
  }
  return lines.where((line) => line.isNotEmpty).toList();
}

/// Average remaining headroom across cloud providers that have live numbers, for
/// the header pool gauge. Null when nothing metered is readable.
double? _poolHeadroom(List<ProviderQuota> providers, int now) {
  var sum = 0.0;
  var n = 0;
  for (final q in providers) {
    if (q.isLocal || !isTrustedQuotaEvidenceAt(q, now)) continue;
    final h = providerHeadroom(q, now);
    if (h != null) {
      sum += h;
      n++;
    }
  }
  return n == 0 ? null : sum / n;
}

/// Upper bound so a large local inventory cannot push the route line and
/// footer off a typical terminal. Registry order already puts loaded models
/// first; the remainder count points at the rest.
const _maxInspectModels = 8;

List<String> _modelInspectSection(
  ProviderQuota? selected,
  int now,
  int width,
  AnsiStyle s,
  Palette p, {
  bool compareModels = false,
}) {
  final lines = <String>[];
  if (selected == null || !selected.isLocal) {
    lines.add(_sectionHeader('MODELS', 0, width, s, p));
    for (final line in _wrapReason(
      'Select a local runtime, then m. Cloud rows keep shared windows on the card.',
      width - 2,
    )) {
      lines.add(_line([
        const _Cell('  '),
        _Cell(line, (style, text) => style.dim(text)),
      ], width, s));
    }
    return lines;
  }
  final entries = buildModelRegistry([selected], now);
  final inventoryCurrent = isLocalRuntimeReachableAt(selected, now) &&
      selected.error == null &&
      selected.driftReason == null;
  if (compareModels && entries.length >= 2) {
    return _modelCompareSection(entries, inventoryCurrent, width, s, p);
  }
  final shown = entries.take(_maxInspectModels).toList(growable: false);
  final remainder = entries.length - shown.length;
  lines.add(_sectionHeader('MODELS', entries.length, width, s, p));
  final intro = remainder > 0
      ? 'Loaded first, then installed. Showing ${shown.length} of ${entries.length}. Host RAM and GPU stay on the selected row.'
      : 'Loaded first, then installed. Host RAM and GPU stay on the selected row.';
  for (final line in _wrapReason(intro, width - 2)) {
    lines.add(_line([
      const _Cell('  '),
      _Cell(line, (style, text) => style.dim(text)),
    ], width, s));
  }
  if (compareModels && entries.length < 2) {
    lines.add(_line([
      const _Cell('  '),
      _Cell(
        _fitReason(
          'compare needs at least 2 models; showing standard inventory',
          width - 2,
        ),
        (style, text) => style.dim(text),
      ),
    ], width, s));
  }
  if (shown.isEmpty) {
    lines.add(_line([
      const _Cell('  '),
      _Cell('no models reported', (style, text) => style.dim(text)),
    ], width, s));
    return lines;
  }
  for (final entry in shown) {
    lines.add(_line([
      const _Cell('  '),
      _Cell(
        _fitReason(_modelInspectSummary(entry, inventoryCurrent), width - 2),
        (style, text) =>
            entry.model.loaded ? style.cyan(text) : style.dim(text),
      ),
    ], width, s));
  }
  if (remainder > 0) {
    lines.add(_line([
      const _Cell('  '),
      _Cell(
        '+$remainder more in quotabot models',
        (style, text) => style.dim(text),
      ),
    ], width, s));
  }
  return lines;
}

List<String> _modelCompareSection(
  List<ModelEntry> entries,
  bool inventoryCurrent,
  int width,
  AnsiStyle s,
  Palette p,
) {
  final lines = <String>[];
  final count = width >= 120 ? 3 : 2;
  final compared = entries.take(count).toList(growable: false);
  lines.add(_sectionHeader('MODELS COMPARE', entries.length, width, s, p));
  final intro =
      'Loaded first. Comparing ${compared.length} of ${entries.length}. Host RAM and GPU stay on the selected row.';
  for (final line in _wrapReason(intro, width - 2)) {
    lines.add(_line([
      const _Cell('  '),
      _Cell(line, (style, text) => style.dim(text)),
    ], width, s));
  }
  if (width < 88) {
    for (final entry in compared) {
      final model = entry.model;
      final state = _modelInspectState(model, inventoryCurrent);
      final ctx = _modelInspectContext(model);
      final size = _modelCompareSize(model);
      final caps = _modelInspectCaps(model);
      final status = _modelInspectWhy(entry, inventoryCurrent);
      lines.add(_line([
        const _Cell('  '),
        _Cell(
          _fitReason('${model.id}  $state', width - 2),
          (style, text) => model.loaded ? style.cyan(text) : style.bold(text),
        ),
      ], width, s));
      lines.add(_line([
        const _Cell('    '),
        _Cell(
          _fitReason('$ctx  $size  caps:$caps  $status', width - 4),
          (style, text) => style.dim(text),
        ),
      ], width, s));
    }
    return lines;
  }

  const labelWidth = 8;
  const gap = 2;
  final colWidth =
      (width - 2 - labelWidth - gap * compared.length) ~/ compared.length;
  String cellText(String raw) => _fitReason(raw, colWidth).padRight(colWidth);

  void addCompareRow(
    String label,
    List<String> values, {
    bool styleModels = false,
    bool muted = true,
  }) {
    final cells = <_Cell>[
      const _Cell('  '),
      _Cell(label.padRight(labelWidth), (style, text) => style.dim(text)),
    ];
    for (var i = 0; i < compared.length; i++) {
      final entry = compared[i];
      cells.add(const _Cell('  '));
      cells.add(_Cell(
        cellText(values[i]),
        (style, text) {
          if (styleModels) {
            return entry.model.loaded ? style.cyan(text) : style.bold(text);
          }
          return muted ? style.dim(text) : text;
        },
      ));
    }
    lines.add(_line(cells, width, s));
  }

  addCompareRow(
    'Model',
    [for (final entry in compared) entry.model.id],
    styleModels: true,
    muted: false,
  );
  addCompareRow(
    'State',
    [
      for (final entry in compared)
        _modelInspectState(entry.model, inventoryCurrent),
    ],
    muted: false,
  );
  addCompareRow(
    'Context',
    [for (final entry in compared) _modelInspectContext(entry.model)],
  );
  addCompareRow(
    'Size',
    [for (final entry in compared) _modelCompareSize(entry.model)],
  );
  addCompareRow(
    'Caps',
    [for (final entry in compared) _modelInspectCaps(entry.model)],
  );
  addCompareRow(
    'Status',
    [
      for (final entry in compared) _modelInspectWhy(entry, inventoryCurrent),
    ],
  );
  return lines;
}

String _modelInspectState(ModelInfo model, bool inventoryCurrent) {
  final residency = !model.loadedStateKnown
      ? 'load-unknown'
      : model.upstreamRouting != UpstreamRouting.notReported
          ? (model.loaded ? 'reported-loaded' : 'no-residency')
          : (model.loaded ? 'loaded' : 'cold');
  return inventoryCurrent ? residency : '$residency last-observed';
}

String _modelInspectContext(ModelInfo model) => model.contextTokens == null
    ? 'ctx?'
    : formatContextTokens(model.contextTokens!);

String _modelInspectCaps(ModelInfo model) {
  final caps = <String>[
    if (model.tools == true) 'tools',
    if (model.vision == true) 'vision',
    if ((model.reasoning ?? '').trim().isNotEmpty) 'reason',
    if (model.embedding == true) 'embed',
  ];
  return caps.isEmpty ? '-' : caps.join(' ');
}

String _modelCompareSize(ModelInfo model) {
  final quant = model.quant?.trim();
  final parts = <String>[
    if (model.sizeBytes != null) formatCompactBytes(model.sizeBytes!),
    if (quant != null && quant.isNotEmpty) quant,
    if (model.loaded && model.vramBytes != null)
      'vram ${formatCompactBytes(model.vramBytes!)}',
  ];
  return parts.isEmpty ? '-' : parts.join(' ');
}

String _modelInspectSummary(ModelEntry entry, bool inventoryCurrent) {
  final model = entry.model;
  final observed = _modelInspectState(model, inventoryCurrent);
  final context = _modelInspectContext(model);
  final caps = _modelInspectCaps(model);
  final why = _modelInspectWhy(entry, inventoryCurrent);
  return '${model.id}  $observed  $context  $caps  $why';
}

String _modelInspectWhy(ModelEntry entry, bool inventoryCurrent) {
  final model = entry.model;
  if (model.cloudOffloaded) return 'cloud-offloaded; not local budget';
  if (model.upstreamRouting == UpstreamRouting.declared) {
    return 'upstream; location unverified';
  }
  if (model.upstreamRouting == UpstreamRouting.unresolved) {
    return 'upstream unresolved; excluded';
  }
  if (model.embedding == true) return 'embedding; excluded from generation';
  if (model.textGeneration == false) {
    return 'non-text deployment; excluded from generation';
  }
  if (entry.stale) return 'stale inventory; excluded';
  if (entry.driftReason != null) return 'untrusted inventory; excluded';
  if (!inventoryCurrent) return 'runtime unavailable; excluded';
  final admission = requestAdmissionDetail(entry.requestAdmission);
  if (admission != null) return admission;
  if (!entry.available) return 'excluded';
  if (!model.loadedStateKnown) return 'load state unknown; fit unknown';
  final fit = entry.hardwareFit;
  if (fit == null || fit.status == LocalHardwareFitStatus.unknown) {
    return 'fit unknown';
  }
  return 'fit ${fit.status.wireName}';
}

/// A labeled band divider, e.g. "  ACTIVE 3 ─────────────". The rule runs to the
/// frame edge so the eye tracks one horizontal group at a time, the way htop
/// separates its meters from its process list.
String _sectionHeader(
  String label,
  int count,
  int width,
  AnsiStyle s,
  Palette p,
) {
  final head = '  $label $count ';
  final fill = width - head.length;
  return _line([
    const _Cell('  '),
    _Cell(label, (s, t) => _accent(s, p, t)),
    _Cell(' $count ', (s, t) => s.dim(t)),
    if (fill > 0) _Cell('─' * fill, (s, t) => s.dim(t)),
  ], width, s);
}

/// Builds the content lines of one `top` frame. [clock] is supplied by the
/// caller (the only time-of-day text), [width] is the terminal width, and
/// [color] turns ANSI styling on or off. [inspectModels] adds a bounded local
/// model inventory for the selected runtime, using the same registry order as
/// the desktop dialog.
List<String> renderTopFrame({
  required List<ProviderQuota> providers,
  required RouteSuggestion suggestion,
  required int now,
  required int width,
  required bool color,
  required String clock,
  ColorDepth depth = ColorDepth.none,
  Palette palette = kDefaultPalette,
  bool applyPalette = false,
  String updated = '',
  String sort = '',
  String? selected,
  String? selectedAccount,
  int hidden = 0,
  String copied = '',
  bool inspectModels = false,
  bool compareModels = false,
  Set<String> hiddenTargets = const {},
  Map<String, double> pipePenaltyByProvider = const {},
}) {
  final w = width < 1 ? 1 : width;
  final paintDepth = !applyPalette && depth == ColorDepth.truecolor
      ? ColorDepth.ansi256
      : depth;
  final s = AnsiStyle(color, depth: paintDepth);
  final p = palette;
  final lines = <String>[];

  final pool = _poolHeadroom(providers, now);
  final poolText = pool == null ? 'pool --' : 'pool ${pool.round()}% free';
  lines.add(_justify(
    [_Cell('quotabot', (s, t) => _accent(s, p, t))],
    [
      _Cell(poolText,
          (s, t) => pool == null ? s.dim(t) : _healthPaint(s, p, pool, t)),
      const _Cell('   '),
      _Cell(clock, (s, t) => s.dim(t)),
    ],
    w,
    s,
  ));
  lines.add(_line([_Cell('─' * w, (s, t) => s.dim(t))], w, s));

  final cloud = providers.where((q) => !q.isLocal).toList();
  final local = providers.where((q) => q.isLocal).toList();
  if (cloud.isEmpty && local.isEmpty) {
    lines.add(_line([
      const _Cell('  '),
      _Cell('no providers detected - run quotabot doctor for setup guidance',
          (s, t) => s.dim(t)),
    ], w, s));
  }
  // A forward-looking note per provider, from its routing candidate. The bar
  // only yields width when at least one provider has a forecast to show.
  final byIdentity = {
    for (final c in suggestion.ranked)
      quotaIdentityKey(c.provider, c.account): c
  };
  final forecasts = <ProviderQuota, ({String text, int sev})?>{
    for (final q in cloud) q: _forecast(byIdentity[quotaIdentityKeyFor(q)]),
  };
  final hasReset = cloud.any(
    (q) => q.windows.any((window) => window.resetsAt != null),
  );
  final columns = topColumnsFor(
    w,
    hasForecast: forecasts.values.any((f) => f != null),
    hasReset: hasReset,
  );
  // Multi-account fleets label duplicate rows with glance-friendly accounts
  // (emails, manual names). Opaque credential digests stay off this view.
  final providerCounts = <String, int>{};
  for (final q in cloud) {
    providerCounts[q.provider] = (providerCounts[q.provider] ?? 0) + 1;
  }
  String accountTagFor(ProviderQuota q) =>
      (providerCounts[q.provider] ?? 0) > 1 &&
              quotaAccountBelongsOnGlance(q.account)
          ? ' @${quotaAccountDisplayLabel(q.account)}'
          : '';
  // Reserve room for the widest trailing annotation so tags never clip.
  // Untrusted quota labels such as "last trusted" are wider than the normal
  // "free" label included in _rowCore. Account for that difference before
  // deciding whether a whole trust tag fits.
  final evidenceWidthExtra = cloud.fold<int>(0, (widest, q) {
    if (!q.ok || q.windows.isEmpty || _isCollapsedSpent(q, now)) return widest;
    final label = _topEvidenceLabel(q, now);
    if (label == null) return widest;
    final extra = label.length + 2;
    return extra > widest ? extra : widest;
  });
  var tagWidth = 0;
  final trustTags = <ProviderQuota, ({String trustTag, String accountTag})>{};
  final tagBudget = _trailingTagBudget(w, columns) - evidenceWidthExtra;
  for (final q in cloud) {
    final pipePenalty = pipePenaltyForQuota(q, pipePenaltyByProvider);
    // On a terminal with room to spare, a routine tag costs meter width while
    // saying the same thing on every healthy row. Drop it there and let the
    // meter grow; rows with something to disclose always keep their tag, and a
    // narrow terminal keeps every tag because the meter is short regardless.
    final rawTrustTag = w >= _tagReserveWidth &&
            _isRoutineLiveRead(q, now, pipePenalty: pipePenalty)
        ? ''
        : _topTrustTag(q, now, pipePenalty: pipePenalty);
    final rawAccountTag = accountTagFor(q);
    final usesInlineTagFit =
        !q.ok || q.windows.isEmpty || _isCollapsedSpent(q, now);
    final visibleTags = usesInlineTagFit
        ? (trustTag: rawTrustTag, accountTag: rawAccountTag)
        : _visibleCloudTags(
            trustTag: rawTrustTag,
            accountTag: rawAccountTag,
            budget: tagBudget,
          );
    trustTags[q] = visibleTags;
    if (!usesInlineTagFit) {
      final t = visibleTags.trustTag.length + visibleTags.accountTag.length;
      if (t > tagWidth) tagWidth = t;
    }
  }
  final barW = _barWidth(
    w,
    columns: columns,
    tagWidth: tagWidth + evidenceWidthExtra,
  );
  // A selection names a provider and, in multi-account fleets, the account,
  // so two rows of the same provider never both carry the cursor.
  bool isSelected(ProviderQuota q) =>
      q.provider == selected &&
      (selectedAccount == null || q.account == selectedAccount);
  // Group by what the user can act on. Live routes float to the top, evidence
  // that is not a live route sits below them, and providers with no live quota
  // collapse to a single line instead of a screenful of diagnostics.
  final groups = partitionTopSections([...cloud, ...local], now);

  void renderRow(ProviderQuota q, {bool compact = false}) {
    if (q.isLocal) {
      lines.addAll(_localRows(q, now, w, s, p, selected: isSelected(q)));
      return;
    }
    final visibleTags =
        trustTags[q] ?? (trustTag: '', accountTag: accountTagFor(q));
    final pipePenalty = pipePenaltyForQuota(q, pipePenaltyByProvider);
    final rows = _providerRows(q, now, w, s, p, barW, forecasts[q],
        selected: isSelected(q),
        columns: columns,
        trustTag: visibleTags.trustTag,
        accountTag: visibleTags.accountTag,
        compact: compact,
        pipePenalty: pipePenalty);
    lines.addAll(rows);
    final admission = requestAdmissionLabel(q.requestAdmission);
    if (admission != null && !rows.any((row) => row.contains(admission))) {
      // A narrow terminal may omit an entire optional provenance tag. Access
      // denial remains actionable even when that tag cannot fit beside a bar.
      lines.add(_line([
        const _Cell('  '),
        _Cell(admission, (style, text) => style.yellow(text)),
      ], w, s));
    }
  }

  // Headers only earn their line when they separate something. A fleet that is
  // entirely one band reads better as a plain list.
  final populated = [
    if (groups.active.isNotEmpty) 1,
    if (groups.cached.isNotEmpty) 1,
    if (groups.idle.isNotEmpty) 1,
  ].length;
  final showSections = populated > 1;

  if (groups.active.isNotEmpty) {
    if (showSections) {
      lines.add(_sectionHeader('ACTIVE', groups.active.length, w, s, p));
    }
    groups.active.forEach(renderRow);
  }
  if (groups.cached.isNotEmpty) {
    if (showSections) {
      // The band holds stale evidence and hard failures alike, so it is named
      // for what they share - nothing here was confirmed on this pass - rather
      // than for a cache a signed-out or errored provider never had.
      lines.add(
          _sectionHeader('NEEDS ATTENTION', groups.cached.length, w, s, p));
    }
    groups.cached.forEach(renderRow);
  }
  if (groups.idle.isNotEmpty) {
    if (showSections) {
      lines.add(_sectionHeader('IDLE', groups.idle.length, w, s, p));
    }
    // These providers have nothing to act on, so each keeps a single compact
    // row: name, status, and provenance stay visible (they are still evidence),
    // but the verbose setup hint that used to wrap and clip mid-word is dropped.
    // The hint remains available in full from quotabot doctor.
    for (final q in groups.idle) {
      renderRow(q, compact: true);
    }
  }

  ProviderQuota? selectedQuota;
  for (final q in [...cloud, ...local]) {
    if (isSelected(q)) {
      selectedQuota = q;
      break;
    }
  }
  if (inspectModels) {
    lines.addAll(
      _modelInspectSection(
        selectedQuota,
        now,
        w,
        s,
        p,
        compareModels: compareModels,
      ),
    );
  }

  lines.add(_line([_Cell('─' * w, (s, t) => s.dim(t))], w, s));
  final r = suggestion.recommended;
  // The route line names the pick in the shared glance. A long reason yields
  // at a word boundary instead of clipping at the frame edge. The account tag
  // drops as a whole token when the line cannot keep a reason fragment.
  final glanceWidth = humanRouteGlance(
    suggestion,
    now,
    hiddenTargets: hiddenTargets,
  );
  final routeAccountTag = r == null
      ? ''
      : _visibleRouteAccountTag(
          accountTag: _routeAccountTag(r, providerCounts),
          width: w,
          fixedHeadWidth:
              '  next  ${providerDisplayName(r.provider)}  ${glanceWidth.detail}  '
                  .length,
          minReasonWidth: 8,
        );
  final glance = humanRouteGlance(
    suggestion,
    now,
    accountLabel: routeAccountTag,
    hiddenTargets: hiddenTargets,
  );
  final routeHead = <_Cell>[
    const _Cell('  '),
    _Cell('next  ', (s, t) => s.cyan(t)),
    _Cell(glance.providerLabel, (s, t) => s.bold(t)),
    if (routeAccountTag.isNotEmpty) _Cell(routeAccountTag, (s, t) => s.dim(t)),
    if (glance.detail.isNotEmpty)
      _Cell(
        glance.providerLabel == 'your usual model'
            ? ' (${glance.detail})'
            : '  ${glance.detail}',
        (s, t) => s.dim(t),
      ),
    const _Cell('  '),
  ];
  final routeHeadWidth = routeHead.fold(0, (n, c) => n + c.text.length);
  if (routeHeadWidth >= w) {
    lines.add(_line([
      _Cell(_fitReason('  ${glance.signature}', w), (s, t) => s.dim(t)),
    ], w, s));
  } else {
    lines.add(_line([
      ...routeHead,
      _Cell(
        _fitReason(glance.reasonTail, w - routeHeadWidth),
        (s, t) => s.dim(t),
      ),
    ], w, s));
  }
  lines.add(_line(
    _fitSegments([
      _Seg([
        const _Cell('  '),
        _Cell('q', (s, t) => s.bold(t)),
        _Cell(' quit  ', (s, t) => s.dim(t)),
        _Cell('r', (s, t) => s.bold(t)),
        _Cell(' refresh  ', (s, t) => s.dim(t)),
      ], -1),
      if (sort.isNotEmpty)
        _Seg([
          _Cell('s', (s, t) => s.bold(t)),
          _Cell(' sort:$sort  ', (s, t) => s.dim(t)),
        ], 6),
      _Seg([
        _Cell('j/k', (s, t) => s.bold(t)),
        _Cell(' move  ', (s, t) => s.dim(t)),
      ], 8),
      _Seg([
        _Cell('x', (s, t) => s.bold(t)),
        _Cell(' hide  ', (s, t) => s.dim(t)),
      ], 7),
      if (hidden > 0)
        _Seg([
          _Cell('u', (s, t) => s.bold(t)),
          _Cell(' show($hidden)  ', (s, t) => s.dim(t)),
        ], 4),
      _Seg([
        _Cell('c', (s, t) => s.bold(t)),
        _Cell(
          inspectModels && selectedQuota != null && selectedQuota.isLocal
              ? (compareModels ? ' compare:on  ' : ' compare  ')
              : ' copy  ',
          (s, t) => s.dim(t),
        ),
      ], 5),
      _Seg([
        _Cell('m', (s, t) => s.bold(t)),
        _Cell(inspectModels ? ' models:on  ' : ' models  ', (s, t) => s.dim(t)),
      ], 2),
      if (copied.isNotEmpty)
        _Seg([
          _Cell('copy requested $copied  ', (s, t) => _accent(s, p, t)),
        ], 3),
      if (updated.isNotEmpty)
        _Seg([
          _Cell('$updated  ', (s, t) => s.dim(t)),
        ], 9),
      _Seg([
        _Cell('0 usage tokens', (s, t) => s.dim(t)),
      ], 10),
    ], w),
    w,
    s,
  ));

  return lines;
}
