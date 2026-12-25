import 'package:material_ui/material_ui.dart';
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/fitr_evidence.dart';
import 'package:quotabot_collector/labels.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/registry.dart';
import 'package:quotabot_collector/util.dart';

import 'quota_labels.dart';
import 'theme_spec.dart';
import 'typography.dart';

/// Opens details from the displayed snapshot without collecting or loading.
class LocalModelDetailsButton extends StatefulWidget {
  final ProviderQuota quota;
  final int now;
  final Map<String, FitrModelEvidence> fitrEvidence;

  const LocalModelDetailsButton({
    super.key,
    required this.quota,
    required this.now,
    this.fitrEvidence = const {},
  });

  @override
  State<LocalModelDetailsButton> createState() =>
      _LocalModelDetailsButtonState();
}

class _LocalModelDetailsButtonState extends State<LocalModelDetailsButton> {
  final _focusNode = FocusNode(debugLabel: 'Local model details');

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _showDetails() async {
    final quota = widget.quota;
    final now = widget.now;
    final fitrEvidence = widget.fitrEvidence;
    await showDialog<void>(
      context: context,
      builder: (_) => LocalModelDetailsDialog(
        quota: quota,
        now: now,
        fitrEvidence: fitrEvidence,
      ),
    );
    if (mounted) _focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) => Tooltip(
    message: 'Inspect ${widget.quota.displayName} model inventory',
    child: TextButton.icon(
      focusNode: _focusNode,
      onPressed: _showDetails,
      icon: const Icon(Icons.view_list_rounded, size: 15),
      label: Text('Models (${widget.quota.models.length})'),
      style: TextButton.styleFrom(
        foregroundColor: AppChromeTheme.of(context).accent,
        minimumSize: const Size(28, 28),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: Theme.of(context).textTheme.labelLarge
            ?.copyWith(fontSize: AppType.caption, fontWeight: FontWeight.w600),
      ),
    ),
  );
}

/// Read-only model inventory in the existing collector registry order.
class LocalModelDetailsDialog extends StatefulWidget {
  final ProviderQuota quota;
  final int now;
  final Map<String, FitrModelEvidence> fitrEvidence;

  const LocalModelDetailsDialog({
    super.key,
    required this.quota,
    required this.now,
    this.fitrEvidence = const {},
  });

  @override
  State<LocalModelDetailsDialog> createState() =>
      _LocalModelDetailsDialogState();
}

class _LocalModelDetailsDialogState extends State<LocalModelDetailsDialog> {
  final _scroll = ScrollController();
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'Find model');
  late final _entries = buildModelRegistry(
    [widget.quota],
    widget.now,
    fitrEvidence: widget.fitrEvidence,
  );
  String _query = '';
  bool _compareMode = false;
  final List<String> _compareIds = <String>[];

  void _filter(String value) {
    setState(() => _query = value.trim().toLowerCase());
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _clearSearch() {
    _search.clear();
    _filter('');
    _searchFocus.requestFocus();
  }

  void _toggleCompareMode() {
    setState(() {
      _compareMode = !_compareMode;
      if (_compareMode && _compareIds.isEmpty) {
        _compareIds.addAll(_entries.take(2).map((entry) => entry.model.id));
      }
    });
    if (_compareMode && _scroll.hasClients) _scroll.jumpTo(0);
  }

  void _toggleCompareModel(String id) {
    setState(() {
      if (_compareIds.contains(id)) {
        _compareIds.remove(id);
      } else {
        if (_compareIds.length >= 2) {
          _compareIds.removeAt(0);
        }
        _compareIds.add(id);
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final inventoryCurrent =
        isLocalRuntimeReachableAt(widget.quota, widget.now) &&
        widget.quota.error == null &&
        widget.quota.driftReason == null;
    final entryById = {for (final entry in _entries) entry.model.id: entry};
    final comparedEntries = <ModelEntry>[
      for (final id in _compareIds) ?entryById[id],
    ];
    final visible = _query.isEmpty
        ? _entries
        : _entries
              .where((entry) {
                final model = entry.model;
                return model.id.toLowerCase().contains(_query) ||
                    (model.displayName?.toLowerCase().contains(_query) ??
                        false);
              })
              .toList(growable: false);
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      constraints: const BoxConstraints(maxWidth: 560),
      backgroundColor: chrome.scaffold,
      child: SizedBox(
        width: 560,
        height: 640,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
          child: LayoutBuilder(
            builder: (context, constraints) {
              // In short windows, let the heading scroll with the inventory so
              // search and Close remain reachable at larger text sizes.
              final headingInList = constraints.maxHeight < 400;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!headingInList) _heading(chrome),
                  if (_entries.isNotEmpty) ...[
                    TextField(
                      key: const ValueKey('local-model-search'),
                      controller: _search,
                      focusNode: _searchFocus,
                      autocorrect: false,
                      enableSuggestions: false,
                      enableIMEPersonalizedLearning: false,
                      onChanged: _filter,
                      style: TextStyle(
                        fontSize: AppType.body,
                        color: chrome.foreground,
                      ),
                      decoration: InputDecoration(
                        labelText: 'Find model',
                        hintText: 'Name or ID',
                        labelStyle: TextStyle(color: chrome.muted),
                        hintStyle: TextStyle(color: chrome.muted),
                        isDense: true,
                        filled: true,
                        fillColor: chrome.card,
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          size: 18,
                          color: chrome.muted,
                        ),
                        suffixIcon: _search.text.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Clear search',
                                onPressed: _clearSearch,
                                icon: const Icon(Icons.close_rounded, size: 18),
                                color: chrome.foreground,
                              ),
                        enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: chrome.tileBorder),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderSide: BorderSide(
                            color: chrome.accent,
                            width: 2,
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                    ),
                    if (_query.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          '${visible.length} of ${_entries.length} models',
                          style: TextStyle(
                            fontSize: AppType.caption,
                            color: chrome.muted,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                  ],
                  Expanded(
                    child: Scrollbar(
                      controller: _scroll,
                      thumbVisibility: true,
                      child: ListView.builder(
                        key: const ValueKey('local-model-details-list'),
                        controller: _scroll,
                        padding: const EdgeInsets.only(right: 8),
                        itemCount: visible.length + 1,
                        itemBuilder: (context, index) => index == 0
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _inventorySummary(
                                    chrome,
                                    noMatches:
                                        visible.isEmpty && _entries.isNotEmpty,
                                    headingInList: headingInList,
                                  ),
                                  if (_compareMode && _entries.length >= 2)
                                    _ModelComparePanel(
                                      entries: comparedEntries,
                                      chrome: chrome,
                                      inventoryCurrent: inventoryCurrent,
                                    ),
                                ],
                              )
                            : _ModelDetail(
                                entry: visible[index - 1],
                                chrome: chrome,
                                inventoryCurrent: inventoryCurrent,
                                compareMode:
                                    _compareMode && _entries.length >= 2,
                                isCompared: _compareIds.contains(
                                  visible[index - 1].model.id,
                                ),
                                onToggleCompare: () => _toggleCompareModel(
                                  visible[index - 1].model.id,
                                ),
                              ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        if (_entries.length >= 2)
                          OutlinedButton(
                            key: const ValueKey('local-model-compare-toggle'),
                            onPressed: _toggleCompareMode,
                            child: Text(
                              _compareMode ? 'Done comparing' : 'Compare',
                            ),
                          ),
                        TextButton(
                          onPressed: () => Navigator.of(context).pop(),
                          style: TextButton.styleFrom(
                            foregroundColor: chrome.accent,
                          ),
                          child: const Text('Close'),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _heading(AppChromeTheme chrome) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Semantics(
        header: true,
        child: Text(
          '${widget.quota.displayName} models',
          style: TextStyle(
            fontSize: AppType.title,
            fontWeight: FontWeight.w700,
            color: chrome.foreground,
          ),
        ),
      ),
      const SizedBox(height: 4),
      Text(
        '${_entries.length} reported. '
        '${_captureLabel(widget.quota.asOf, widget.now)}.',
        style: TextStyle(fontSize: AppType.caption, color: chrome.muted),
      ),
      const SizedBox(height: 12),
    ],
  );

  Widget _inventorySummary(
    AppChromeTheme chrome, {
    required bool noMatches,
    required bool headingInList,
  }) {
    final hardware = widget.quota.localHardware;
    final ramTotal = hardware?.systemMemoryTotalBytes;
    final gpuName = hardware?.gpuName;
    final gpuTotal = hardware?.gpuMemoryTotalBytes;
    final gpuUtil = hardware?.gpuUtilizationPercent;
    final hostFacts = <String>[
      if (ramTotal != null)
        'RAM: ${_memoryLabel(ramTotal, hardware?.systemMemoryAvailableBytes)}',
      if (gpuName != null) 'GPU: $gpuName',
      if (gpuTotal != null)
        'GPU memory: ${_memoryLabel(gpuTotal, hardware?.gpuMemoryAvailableBytes)}',
      if (gpuUtil != null) 'GPU activity: $gpuUtil%',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (noMatches) ...[
            Text(
              'No matching models. Try another name or clear the search.',
              style: TextStyle(
                fontSize: AppType.body,
                color: chrome.foreground,
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (headingInList) _heading(chrome),
          Text(
            'Listed models may run on another device. '
            'Context may be a configured or maximum limit.',
            style: TextStyle(
              fontSize: AppType.caption,
              height: 1.4,
              color: chrome.muted,
            ),
          ),
          if (hostFacts.isNotEmpty) ...[
            const SizedBox(height: 4),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              minTileHeight: 32,
              iconColor: chrome.muted,
              collapsedIconColor: chrome.muted,
              shape: const Border(),
              collapsedShape: const Border(),
              title: Text(
                'This computer',
                style: TextStyle(
                  fontSize: AppType.caption,
                  fontWeight: FontWeight.w600,
                  color: chrome.foreground,
                ),
              ),
              children: [
                Text(
                  '${hostFacts.join('\n')}\n'
                  '${_captureLabel(hardware!.asOf, widget.now)}. '
                  'Models running elsewhere use that device\'s memory.',
                  style: TextStyle(
                    fontSize: AppType.caption,
                    height: 1.4,
                    color: chrome.muted,
                  ),
                ),
              ],
            ),
          ],
          if (_entries.isEmpty) ...[
            const SizedBox(height: 12),
            Text(
              'No models were reported in this snapshot. '
              'Use Refresh on the dashboard after the runtime inventory changes.',
              style: TextStyle(
                fontSize: AppType.body,
                color: chrome.foreground,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ModelDetail extends StatelessWidget {
  final ModelEntry entry;
  final AppChromeTheme chrome;
  final bool inventoryCurrent;
  final bool compareMode;
  final bool isCompared;
  final VoidCallback? onToggleCompare;

  const _ModelDetail({
    required this.entry,
    required this.chrome,
    required this.inventoryCurrent,
    this.compareMode = false,
    this.isCompared = false,
    this.onToggleCompare,
  });

  @override
  Widget build(BuildContext context) {
    final model = entry.model;
    // Request admission and generation eligibility do not age an otherwise
    // current metadata observation or prove that its runtime is unreachable.
    final lastObserved = !inventoryCurrent;
    final residency = _residencyLabel(model);
    final exclusions = _modelExclusions(
      entry,
      inventoryCurrent: inventoryCurrent,
    );
    final contextLabel = model.contextTokens == null
        ? 'unknown'
        : '${formatContextTokens(model.contextTokens!)} tokens';
    final quant = model.quant?.trim();
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: chrome.card,
        border: Border.all(color: chrome.tileBorder),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            model.id,
            style: TextStyle(
              fontSize: AppType.subtitle,
              fontWeight: FontWeight.w600,
              color: chrome.foreground,
            ),
          ),
          if (model.displayName != null && model.displayName != model.id)
            _line(model.displayName!),
          const SizedBox(height: 6),
          Text(
            lastObserved ? '$residency (last observed)' : residency,
            style: TextStyle(
              fontSize: AppType.caption,
              fontWeight: FontWeight.w600,
              color: chrome.foreground,
            ),
          ),
          _line('Reported context: $contextLabel'),
          _line(
            'Quantization: ${quant?.isNotEmpty == true ? quant : 'unknown'}',
          ),
          _line(
            'Tools: ${_capability(model.tools)}. '
            'Vision: ${_capability(model.vision)}. '
            'Reasoning: ${_reasoningLabel(model.reasoning)}.',
          ),
          if (model.sizeBytes != null)
            _line('Model size: ${formatCompactBytes(model.sizeBytes!)}'),
          if (model.loaded && model.vramBytes != null)
            _line(
              'Reported GPU memory: ${formatCompactBytes(model.vramBytes!)}',
            ),
          const SizedBox(height: 6),
          _line(_fitLabel(entry, lastObserved: lastObserved)),
          for (final exclusion in exclusions) ...[
            const SizedBox(height: 4),
            _line(exclusion, emphasized: true),
          ],
          if (compareMode) ...[
            const SizedBox(height: 8),
            Wrap(
              children: [
                Semantics(
                  selected: isCompared,
                  child: FilterChip(
                    key: ValueKey('compare-model-${model.id}'),
                    selected: isCompared,
                    label: Text(isCompared ? 'Comparing' : 'Compare'),
                    onSelected: onToggleCompare == null
                        ? null
                        : (_) => onToggleCompare!(),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _line(String text, {bool emphasized = false}) => Text(
    text,
    style: TextStyle(
      fontSize: AppType.caption,
      height: 1.4,
      fontWeight: emphasized ? FontWeight.w600 : FontWeight.normal,
      color: emphasized ? chrome.foreground : chrome.muted,
    ),
  );
}

class _ModelComparePanel extends StatelessWidget {
  final List<ModelEntry> entries;
  final AppChromeTheme chrome;
  final bool inventoryCurrent;

  const _ModelComparePanel({
    required this.entries,
    required this.chrome,
    required this.inventoryCurrent,
  });

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    return Container(
      key: const ValueKey('local-model-compare-panel'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: chrome.card,
        border: Border.all(color: chrome.accent),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              'Comparing ${entries.length} of 2',
              style: TextStyle(
                fontSize: AppType.caption,
                fontWeight: FontWeight.w700,
                color: chrome.foreground,
              ),
            ),
          ),
          const SizedBox(height: 6),
          if (entries.isEmpty)
            Text(
              'Select up to 2 models below to compare.',
              style: TextStyle(fontSize: AppType.caption, color: chrome.muted),
            )
          else if (entries.length == 1) ...[
            _CompareModelCard(
              entry: entries.single,
              chrome: chrome,
              inventoryCurrent: inventoryCurrent,
            ),
            const SizedBox(height: 6),
            Text(
              'Select 1 more model below to compare side by side.',
              style: TextStyle(fontSize: AppType.caption, color: chrome.muted),
            ),
          ] else
            LayoutBuilder(
              builder: (context, constraints) {
                final sideBySide =
                    constraints.maxWidth >= 420 && textScale <= 1.35;
                if (sideBySide) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: _CompareModelCard(
                          entry: entries[0],
                          chrome: chrome,
                          inventoryCurrent: inventoryCurrent,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _CompareModelCard(
                          entry: entries[1],
                          chrome: chrome,
                          inventoryCurrent: inventoryCurrent,
                        ),
                      ),
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _CompareModelCard(
                      entry: entries[0],
                      chrome: chrome,
                      inventoryCurrent: inventoryCurrent,
                    ),
                    const SizedBox(height: 8),
                    _CompareModelCard(
                      entry: entries[1],
                      chrome: chrome,
                      inventoryCurrent: inventoryCurrent,
                    ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

class _CompareModelCard extends StatelessWidget {
  final ModelEntry entry;
  final AppChromeTheme chrome;
  final bool inventoryCurrent;

  const _CompareModelCard({
    required this.entry,
    required this.chrome,
    required this.inventoryCurrent,
  });

  @override
  Widget build(BuildContext context) {
    final model = entry.model;
    final lastObserved = !inventoryCurrent;
    final residency = _residencyLabel(model);
    final contextLabel = model.contextTokens == null
        ? 'unknown'
        : '${formatContextTokens(model.contextTokens!)} tokens';
    final quant = model.quant?.trim();
    final sizeParts = <String>[
      if (model.sizeBytes != null) formatCompactBytes(model.sizeBytes!),
      if (quant != null && quant.isNotEmpty) quant,
      if (model.loaded && model.vramBytes != null)
        'VRAM ${formatCompactBytes(model.vramBytes!)}',
    ];
    final sizeLabel = sizeParts.isEmpty ? 'unknown' : sizeParts.join(' - ');
    final exclusions = _modelExclusions(
      entry,
      inventoryCurrent: inventoryCurrent,
    );
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: chrome.scaffold,
        border: Border.all(color: chrome.tileBorder),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            model.id,
            style: TextStyle(
              fontSize: AppType.caption,
              fontWeight: FontWeight.w700,
              color: chrome.foreground,
            ),
          ),
          if (model.displayName != null && model.displayName != model.id)
            _compareLine(model.displayName!),
          const SizedBox(height: 4),
          _compareLine(
            lastObserved ? '$residency (last observed)' : residency,
            emphasized: true,
          ),
          _compareLine('Context: $contextLabel'),
          _compareLine('Size: $sizeLabel'),
          _compareLine(
            'Tools: ${_capability(model.tools)} - '
            'Vision: ${_capability(model.vision)} - '
            'Reasoning: ${_reasoningLabel(model.reasoning)}',
          ),
          _compareLine(_fitLabel(entry, lastObserved: lastObserved)),
          for (final exclusion in exclusions)
            _compareLine(exclusion, emphasized: true),
        ],
      ),
    );
  }

  Widget _compareLine(String text, {bool emphasized = false}) => Text(
    text,
    style: TextStyle(
      fontSize: AppType.caption,
      height: 1.35,
      fontWeight: emphasized ? FontWeight.w600 : FontWeight.normal,
      color: emphasized ? chrome.foreground : chrome.muted,
    ),
  );
}

String _residencyLabel(ModelInfo model) {
  final upstream = model.upstreamRouting;
  if (!model.loadedStateKnown) return 'Load state unknown';
  if (upstream != UpstreamRouting.notReported) {
    return model.loaded
        ? 'Runtime reports loaded'
        : 'No runtime residency reported';
  }
  return model.loaded ? 'Loaded' : 'Cold';
}

List<String> _modelExclusions(
  ModelEntry entry, {
  required bool inventoryCurrent,
}) {
  final model = entry.model;
  final upstream = model.upstreamRouting;
  return <String>[
    ?requestAdmissionDetail(entry.requestAdmission),
    if (model.cloudOffloaded)
      'Cloud-offloaded. Excluded from local and quota budgets.',
    if (upstream == UpstreamRouting.declared && !model.cloudOffloaded)
      'Upstream configured. Execution location and cost are unverified. '
          'Excluded from local and quota budgets.',
    if (upstream == UpstreamRouting.unresolved)
      'Upstream configuration is unresolved. Excluded from routing.',
    if (model.embedding == true)
      'Embedding model. Excluded from generation routing.',
    if (model.textGeneration == false && model.embedding != true)
      'Non-text deployment. Excluded from generation routing.',
    if (entry.stale)
      'Stale inventory. Excluded from routing.'
    else if (entry.driftReason != null)
      'Untrusted inventory. Excluded from routing.'
    else if (!inventoryCurrent)
      'Runtime unavailable. Excluded from routing.',
  ];
}

String _capability(bool? value) => switch (value) {
  true => 'supported',
  false => 'not supported',
  null => 'unknown',
};

String _reasoningLabel(String? value) {
  final label = value?.trim();
  if (label == null || label.isEmpty) return 'unknown';
  return label.toLowerCase() == 'reasoning' ? 'supported' : label;
}

String _fitLabel(ModelEntry entry, {required bool lastObserved}) {
  if (entry.model.cloudOffloaded) {
    return 'Advisory host fit: not applicable to cloud execution.';
  }
  if (entry.model.upstreamRouting != UpstreamRouting.notReported) {
    return 'Advisory host fit: unavailable for upstream configuration.';
  }
  final fit = entry.hardwareFit;
  final prefix = lastObserved ? 'Last observed advisory fit' : 'Advisory fit';
  if (!entry.model.loadedStateKnown) {
    return '$prefix: unknown. Runtime load state could not be verified.';
  }
  if (fit == null || fit.status == LocalHardwareFitStatus.unknown) {
    return '$prefix: unknown. Model size or host memory evidence is incomplete.';
  }
  if (fit.status == LocalHardwareFitStatus.loaded) {
    return '$prefix: runtime reports loaded; memory pool unknown.';
  }
  final pool = switch (fit.basis) {
    'system_memory' => 'system RAM',
    'gpu_memory' => 'one GPU memory pool',
    _ => 'unknown memory pool',
  };
  final estimate = fit.estimatedMemoryBytes == null
      ? ''
      : ' Estimated requirement: ${formatCompactBytes(fit.estimatedMemoryBytes!)}.';
  return '$prefix: ${fit.status.wireName} using $pool.$estimate '
      'Context and runtime overhead can vary.';
}

String _memoryLabel(int total, int? available) => available == null
    ? '${formatCompactBytes(total)} total; availability unknown'
    : '${formatCompactBytes(available)} available of ${formatCompactBytes(total)}';

String _captureLabel(int asOf, int now) => asOf <= 0
    ? 'Capture time unknown'
    : asOf > now
    ? 'Capture time ahead of this clock'
    : 'Captured ${ageLabel(asOf, now)} ago';
