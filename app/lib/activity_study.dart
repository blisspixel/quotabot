// Fixture-only desktop study. Opening the study never starts a quota read.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot_collector/activity.dart';

({bool routeOnly, double? scale}) studyOptions(List<String> args) {
  const scales = {'--text-scale=1.5': 1.5, '--text-scale=2': 2.0};
  final options = [...args];
  final routeOnly = options.remove('--route-only');
  if (options.length > 1 ||
      (options.isNotEmpty && !scales.containsKey(options.single))) {
    throw ArgumentError(
      'Use --route-only and at most one of --text-scale=1.5 or --text-scale=2.',
    );
  }
  return (routeOnly: routeOnly, scale: scales[options.firstOrNull]);
}

void runActivityStudy(List<String> args) {
  final (:routeOnly, :scale) = studyOptions(args);
  runApp(
    MaterialApp(
      builder: (context, child) => scale == null
          ? child!
          : MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
      home: ActivityStudy(routeOnly: routeOnly),
    ),
  );
}

final _firstDate = DateTime.utc(2026, 11, 26);
final studyDates = List.generate(
  7,
  (i) => _firstDate.add(Duration(days: i)).toIso8601String().substring(0, 10),
);

// Recreate the producer's wire shape and let the shipping CLI projection
// decide which records, dates and counts survive.
ActivityReport studyReport() {
  final capture = DateTime(2026, 12, 2, 12);
  final dir = Directory.systemTemp.createTempSync('quotabot-activity-trial-');
  try {
    final usage = Directory('${dir.path}/omarchy/agents/usage')
      ..createSync(recursive: true);
    void write(String id, String scope, List<int?> counts, DateTime stamp) {
      File('${usage.path}/$id.json').writeAsStringSync(
        jsonEncode({
          'schemaVersion': 1,
          'id': id,
          'scope': scope,
          'hasLocalStats': true,
          'limitsStale': false,
          'updatedAt': stamp.toUtc().toIso8601String(),
          'todayTotalTokens': counts.last,
          'recentDays': [
            for (var i = 0; i < counts.length; i++)
              if (counts[i] != null)
                {'date': studyDates[i], 'messageCount': counts[i]},
          ],
        }),
      );
    }

    write('claude', 'device', [17, 0, 12345678, 33, 15, 99, 4], capture);
    write('cursor', 'account', [4, 55, 0, 17, 4, null, 19], capture);
    write('grok', 'device', List.filled(7, 4), DateTime(2026, 12, 1, 23, 59));
    return readActivity(now: capture, stateRoot: dir.path);
  } finally {
    dir.deleteSync(recursive: true);
  }
}

class ActivityStudy extends StatefulWidget {
  const ActivityStudy({
    super.key,
    this.read = studyReport,
    this.routeOnly = false,
  });

  final ActivityReport Function() read;

  /// Withhold disclosure only during the timed route question.
  final bool routeOnly;

  @override
  State<ActivityStudy> createState() => _ActivityStudyState();
}

class _ActivityStudyState extends State<ActivityStudy> {
  final _answer = TextEditingController();
  final _clock = Stopwatch();
  final _toggle = FocusNode();
  final _input = FocusNode();
  int _step = 0;
  bool _open = false;
  bool _openedDuringRoute = false;
  bool get _showToggle => _step != 1 || !widget.routeOnly;
  ActivityReport? _report;
  int? _routeMs, _activityMs;
  bool _routeCorrect = false, _activityCorrect = false;

  @override
  void dispose() {
    _answer.dispose();
    _toggle.dispose();
    _input.dispose();
    super.dispose();
  }

  void _next() {
    final value = _answer.text.trim().toLowerCase();
    if (_step != 0 && (value.isEmpty || !_clock.isRunning)) return;
    final elapsed = _clock.elapsedMilliseconds;
    _clock.stop();
    setState(() {
      if (_step == 1) {
        _routeMs = elapsed;
        _routeCorrect = value == 'codex';
      } else if (_step == 2) {
        _activityMs = elapsed;
        _activityCorrect = value == 'unknown';
      }
      _open = false;
      _answer.clear();
      _step++;
    });
    if (_step <= 2) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          (_showToggle ? _toggle : _input).requestFocus();
          _clock
            ..reset()
            ..start();
        }
      });
    }
  }

  void _disclose(bool open) {
    if (open && _step == 1) _openedDuringRoute = true;
    if (open) _report ??= widget.read();
    setState(() => _open = open);
    if (!open) _toggle.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context).textTheme;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_open) _disclose(false);
        },
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Quota and activity study')),
        body: SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Research fixture with synthetic accounts and dates',
                    ),
                    const SizedBox(height: 12),
                    if (_step == 0) ...[
                      const Text(
                        'Answer two questions using the information on screen. '
                        'Each timer starts when its question appears. Only correctness '
                        'and elapsed time appear in the result.',
                      ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: FilledButton(
                          autofocus: true,
                          onPressed: _next,
                          child: const Text('Start study'),
                        ),
                      ),
                    ] else if (_step < 3) ...[
                      Semantics(
                        header: true,
                        child: Text(
                          _step == 1
                              ? 'Which provider is recommended for the next request?'
                              : 'How many tokens did Cursor report on December 1? '
                                    'Enter a number or unknown.',
                          style: theme.titleLarge,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text('Next   Codex   63% free', style: theme.titleMedium),
                      const Text(
                        'Binding weekly window resets December 3 at 16:00 local time.',
                      ),
                      const SizedBox(height: 8),
                      if (_showToggle)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: OutlinedButton(
                            focusNode: _toggle,
                            onPressed: () => _disclose(!_open),
                            child: Text(
                              _open ? 'Hide activity' : 'Show activity',
                            ),
                          ),
                        ),
                      if (_open)
                        _StudyTable(
                          report: _report!,
                          close: () => _disclose(false),
                        ),
                      TextField(
                        key: ValueKey(_step),
                        focusNode: _input,
                        controller: _answer,
                        maxLength: 32,
                        onSubmitted: (_) => _next(),
                        decoration: const InputDecoration(
                          labelText: 'Your answer',
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: FilledButton(
                          onPressed: _next,
                          child: const Text('Submit answer'),
                        ),
                      ),
                    ] else ...[
                      Text('Study result', style: theme.titleLarge),
                      SelectableText(
                        'First question: ${widget.routeOnly ? "route only" : "optional activity"}\n'
                        'Activity opened during first question: ${_openedDuringRoute ? "yes" : "no"}\n'
                        'Route: ${_routeCorrect ? "correct" : "incorrect"}, $_routeMs ms\n'
                        'Activity: ${_activityCorrect ? "correct" : "incorrect"}, $_activityMs ms',
                      ),
                      const Text(
                        'Report the input method and text scale with these results.',
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StudyTable extends StatelessWidget {
  const _StudyTable({required this.report, required this.close});
  final ActivityReport report;
  final VoidCallback close;

  @override
  Widget build(BuildContext context) {
    final number = MaterialLocalizations.of(context).formatDecimal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Text(
            'Reported tokens by local date',
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        const Text(
          'Omarchy Agents. Unknown means the source omitted that date. '
          'Zero means the source reported zero.',
        ),
        for (final row in report.rows)
          Text(
            '${row.provider} (${row.scope}), summary updated ${row.recordTime.toIso8601String()}',
          ),
        if (report.excluded['grok'] == 'previous_day')
          const Text(
            'Grok omitted: its summary is from the previous local date.',
          ),
        LayoutBuilder(
          builder: (context, constraints) {
            final stacked =
                constraints.maxWidth <
                MediaQuery.textScalerOf(context).scale(440);
            String amount(ActivityRow row, String date) {
              final value = row.days[date];
              return value == null ? 'Unknown' : number(value);
            }

            if (stacked) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final date in studyDates) ...[
                    const SizedBox(height: 8),
                    Semantics(header: true, child: Text(date)),
                    for (final row in report.rows)
                      Text(
                        '${row.provider} (${row.scope}): ${amount(row, date)}',
                      ),
                  ],
                ],
              );
            }
            return Table(
              children: [
                TableRow(
                  children: [
                    const Text('Local date'),
                    for (final row in report.rows)
                      Text('${row.provider} (${row.scope})'),
                  ],
                ),
                for (final date in studyDates)
                  TableRow(
                    children: [
                      Text(date),
                      for (final row in report.rows)
                        Semantics(
                          label:
                              '$date, ${row.provider}, ${row.scope}, ${amount(row, date)}',
                          excludeSemantics: true,
                          child: Text(amount(row, date)),
                        ),
                    ],
                  ),
              ],
            );
          },
        ),
        TextButton(onPressed: close, child: const Text('Close activity')),
      ],
    );
  }
}
