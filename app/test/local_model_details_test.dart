import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot/local_model_details.dart';
import 'package:quotabot/main.dart';
import 'package:quotabot/prefs.dart';
import 'package:quotabot/theme_spec.dart';
import 'package:quotabot_collector/models.dart';

import 'support/tooltip_finder.dart';

const _now = 1809500000;
const _gib = 1024 * 1024 * 1024;

ProviderQuota _quota({
  List<ModelInfo> models = const [],
  LocalHardwareInfo? hardware,
  String provider = 'ollama',
  String displayName = 'Ollama',
  bool stale = false,
  bool ok = true,
  String? error,
  String? status,
  int asOf = _now,
}) => ProviderQuota(
  provider: provider,
  displayName: displayName,
  account: 'default',
  asOf: asOf,
  kind: ProviderQuotaKind.local,
  perMachine: true,
  models: models,
  localHardware: hardware,
  active: models.any((model) => model.loaded),
  stale: stale,
  ok: ok,
  error: error,
  status: status,
);

Widget _wrap(
  Widget child, {
  double textScale = 1,
  String theme = appThemeDark,
}) => MaterialApp(
  theme: (theme == appThemeLight ? ThemeData.light() : ThemeData.dark())
      .copyWith(
        extensions: [
          AppChromeTheme.forSpec(
            theme == appThemeLight ? Brightness.light : Brightness.dark,
            theme,
          ),
        ],
      ),
  builder: (context, built) => MediaQuery(
    data: MediaQuery.of(context).copyWith(
      textScaler: TextScaler.linear(textScale),
      disableAnimations: true,
    ),
    child: built!,
  ),
  home: Scaffold(body: child),
);

Widget _tile(
  ProviderQuota quota, {
  VoidCallback? onToggle,
  bool expanded = false,
}) => Align(
  alignment: Alignment.topCenter,
  child: SizedBox(
    width: 340,
    child: ProviderTile(
      quota: quota,
      cardColor: const Color(0xFF1C1F25),
      nowEpochSeconds: _now,
      expanded: expanded,
      onToggle: onToggle,
    ),
  ),
);

Future<void> _open(WidgetTester tester, ProviderQuota quota) async {
  await tester.pumpWidget(_wrap(_tile(quota)));
  await tester.tap(find.byType(LocalModelDetailsButton));
  await tester.pumpAndSettle();
}

Future<void> _scrollTo(WidgetTester tester, Finder target) async {
  final scrollable = find
      .descendant(
        of: find.byKey(const ValueKey('local-model-details-list')),
        matching: find.byType(Scrollable),
      )
      .first;
  // Registry order can place the next inspected model above the current view.
  // Start from the top when the lazy list has already discarded that target.
  final position = tester.state<ScrollableState>(scrollable).position;
  if (target.evaluate().isEmpty && position.pixels > 0) {
    position.jumpTo(0);
    await tester.pump();
  }
  await tester.scrollUntilVisible(
    target,
    160,
    maxScrolls: 200,
    scrollable: scrollable,
  );
  await tester.pumpAndSettle();
}

Finder _model(String id) => find.byWidgetPredicate(
  (widget) => widget is SelectableText && widget.data == id,
);

void main() {
  testWidgets('unknown residency card reports reachability without ready', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        _tile(
          _quota(
            models: const [
              ModelInfo(id: 'unobserved', local: true, loadedStateKnown: false),
            ],
          ),
        ),
      ),
    );
    expect(find.text('reachable'), findsWidgets);
    expect(find.text('ready'), findsNothing);
    expect(find.text('loaded'), findsNothing);
    expect(find.text('reachable - load state unknown'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'legacy cold headline cannot override unknown cached load state',
    (tester) async {
      final quota = ProviderQuota.fromJson({
        ..._quota().toJson(),
        'status': 'ready - no model loaded',
        'models': [
          {'id': 'legacy', 'local': true},
        ],
      });
      await tester.pumpWidget(_wrap(_tile(quota)));
      expect(find.text('reachable - load state unknown'), findsOneWidget);
      expect(find.text('ready - no model loaded'), findsNothing);
      expect(find.text('ready'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final stale in [false, true]) {
    testWidgets('unknown load state stays explicit when stale=$stale', (
      tester,
    ) async {
      await _open(
        tester,
        _quota(
          stale: stale,
          models: const [
            ModelInfo(
              id: 'load-unobserved',
              local: true,
              loadedStateKnown: false,
              sizeBytes: _gib,
            ),
          ],
          hardware: const LocalHardwareInfo(
            asOf: _now,
            systemMemoryTotalBytes: 32 * _gib,
            systemMemoryAvailableBytes: 24 * _gib,
          ),
        ),
      );
      expect(
        find.text(
          stale ? 'Load state unknown (last observed)' : 'Load state unknown',
        ),
        findsOneWidget,
      );
      expect(find.text('Cold'), findsNothing);
      expect(find.text('Loaded'), findsNothing);
      await _scrollTo(tester, find.textContaining('Runtime load state'));
      expect(
        find.textContaining('Runtime load state could not be verified.'),
        findsOneWidget,
      );
      expect(find.textContaining('comfortable using'), findsNothing);
      expect(find.text('Reported context: unknown'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final value in ['denied', 'future-admission']) {
    testWidgets(
      '$value local inventory retains metadata with the access exclusion',
      (tester) async {
        final quota = ProviderQuota.fromJson({
          ..._quota(
            models: const [
              ModelInfo(
                id: 'inspected-model',
                local: true,
                loaded: true,
                sizeBytes: _gib,
              ),
            ],
          ).toJson(),
          'request_admission': value,
        });
        await _open(tester, quota);
        expect(_model('inspected-model'), findsOneWidget);
        expect(find.textContaining('Model size:'), findsOneWidget);
        expect(
          find.textContaining(
            value == 'denied'
                ? 'The provider denies requests'
                : 'Request availability could not be verified',
          ),
          findsOneWidget,
        );
        expect(find.text('Loaded'), findsOneWidget);
        expect(find.textContaining('last observed'), findsNothing);
        expect(find.textContaining('Last observed advisory fit'), findsNothing);
        expect(
          find.text('Runtime unavailable. Excluded from routing.'),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('shows loaded and cold models with reported capabilities', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        models: const [
          ModelInfo(id: 'cold-model', local: true, sizeBytes: 4 * _gib),
          ModelInfo(
            id: 'loaded-model',
            displayName: 'Loaded model label',
            local: true,
            loaded: true,
            contextTokens: 32768,
            quant: 'Q4_K_M',
            tools: true,
            vision: false,
            reasoning: 'reasoning',
            sizeBytes: 8 * _gib,
            vramBytes: 6 * _gib,
          ),
          ModelInfo(
            id: 'second-loaded',
            local: true,
            loaded: true,
            reasoning: 'high',
          ),
        ],
        hardware: const LocalHardwareInfo(
          asOf: _now - 10,
          systemMemoryTotalBytes: 32 * _gib,
          systemMemoryAvailableBytes: 24 * _gib,
          gpuMemoryTotalBytes: 12 * _gib,
          gpuMemoryAvailableBytes: 4 * _gib,
          gpuName: 'Host GPU',
          gpuCount: 1,
          gpuUtilizationPercent: 20,
        ),
      ),
    );

    expect(find.text('Ollama models'), findsOneWidget);
    expect(find.text('3 reported. Captured 0s ago.'), findsOneWidget);
    expect(find.text('This computer'), findsOneWidget);
    await tester.tap(find.text('This computer'));
    await tester.pumpAndSettle();
    expect(find.textContaining('GPU activity: 20%'), findsOneWidget);
    expect(_model('loaded-model'), findsOneWidget);
    expect(find.text('Loaded model label'), findsOneWidget);
    expect(find.text('Reported context: 32K tokens'), findsOneWidget);
    expect(find.text('Quantization: Q4_K_M'), findsOneWidget);
    expect(
      find.text(
        'Tools: supported. Vision: not supported. Reasoning: supported.',
      ),
      findsOneWidget,
    );
    expect(find.text('Reported GPU memory: 6.0 GB'), findsOneWidget);
    expect(
      find.text('Advisory fit: runtime reports loaded; memory pool unknown.'),
      findsWidgets,
    );

    await _scrollTo(tester, _model('second-loaded'));
    expect(_model('second-loaded'), findsOneWidget);
    expect(find.textContaining('Reasoning: high.'), findsOneWidget);
    await _scrollTo(tester, _model('cold-model'));
    expect(find.text('Cold'), findsOneWidget);
    expect(
      find.textContaining('Advisory fit: comfortable using system RAM.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'unknown context, quantization, capabilities and fit stay visible',
    (tester) async {
      await _open(
        tester,
        _quota(models: const [ModelInfo(id: 'unknown', local: true)]),
      );

      expect(find.text('Reported context: unknown'), findsOneWidget);
      expect(find.text('Quantization: unknown'), findsOneWidget);
      expect(
        find.text('Tools: unknown. Vision: unknown. Reasoning: unknown.'),
        findsOneWidget,
      );
      expect(find.textContaining('Advisory fit: unknown.'), findsOneWidget);
      expect(find.text('This computer'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cloud and non-text exclusions remain visible in inventory', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        models: const [
          ModelInfo(id: 'embedding-model', local: true, embedding: true),
          ModelInfo(id: 'image-model', local: true, textGeneration: false),
          ModelInfo(id: 'remote-cloud', local: true, cloudOffloaded: true),
        ],
      ),
    );

    expect(
      find.text('Embedding model. Excluded from generation routing.'),
      findsOneWidget,
    );
    await _scrollTo(tester, _model('image-model'));
    expect(
      find.text('Non-text deployment. Excluded from generation routing.'),
      findsOneWidget,
    );
    await _scrollTo(tester, _model('remote-cloud'));
    expect(
      find.text('Cloud-offloaded. Excluded from local and quota budgets.'),
      findsOneWidget,
    );
    expect(
      find.text('Advisory host fit: not applicable to cloud execution.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('stale inventory keeps last-observed residency excluded', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        stale: true,
        asOf: _now - 3600,
        models: const [ModelInfo(id: 'was-loaded', local: true, loaded: true)],
      ),
    );

    expect(find.text('1 reported. Captured 1h ago.'), findsOneWidget);
    expect(find.text('Loaded (last observed)'), findsOneWidget);
    expect(
      find.text('Stale inventory. Excluded from routing.'),
      findsOneWidget,
    );
    expect(find.textContaining('Last observed advisory fit:'), findsOneWidget);
    expect(find.text('Loaded'), findsNothing);
  });

  testWidgets(
    'private upstream stays inspectable without a local fit promise',
    (tester) async {
      await _open(
        tester,
        _quota(
          models: const [
            ModelInfo(
              id: 'upstream-alias',
              local: true,
              loaded: true,
              sizeBytes: 4 * _gib,
              upstreamRouting: UpstreamRouting.declared,
            ),
          ],
          hardware: const LocalHardwareInfo(
            asOf: _now,
            systemMemoryTotalBytes: 32 * _gib,
            systemMemoryAvailableBytes: 24 * _gib,
          ),
        ),
      );

      expect(_model('upstream-alias'), findsOneWidget);
      expect(find.text('Runtime reports loaded'), findsOneWidget);
      expect(
        find.text(
          'Upstream configured. Execution location and cost are unverified. '
          'Excluded from local and quota budgets.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Advisory host fit: unavailable for upstream configuration.'),
        findsOneWidget,
      );
      expect(find.textContaining('Cloud-offloaded.'), findsNothing);
      expect(find.textContaining('Advisory fit: comfortable'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unresolved upstream explains exclusion without blaming runtime',
    (tester) async {
      await _open(
        tester,
        _quota(
          models: const [
            ModelInfo(
              id: 'unresolved-alias',
              local: true,
              upstreamRouting: UpstreamRouting.unresolved,
            ),
          ],
        ),
      );

      expect(_model('unresolved-alias'), findsOneWidget);
      expect(
        find.text(
          'Upstream configuration is unresolved. Excluded from routing.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Advisory host fit: unavailable for upstream configuration.'),
        findsOneWidget,
      );
      expect(
        find.text('Runtime unavailable. Excluded from routing.'),
        findsNothing,
      );
      expect(find.text('Cold'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final model in const [
    ModelInfo(
      id: 'configured-upstream',
      local: true,
      loaded: true,
      upstreamRouting: UpstreamRouting.declared,
    ),
    ModelInfo(
      id: 'cloud-only',
      local: true,
      loaded: true,
      cloudOffloaded: true,
    ),
    ModelInfo(id: 'embedding-only', local: true, loaded: true, embedding: true),
  ]) {
    testWidgets('${model.id} cannot make the runtime card look locally ready', (
      tester,
    ) async {
      await tester.pumpWidget(_wrap(_tile(_quota(models: [model]))));

      expect(find.text('reachable'), findsOneWidget);
      expect(find.text('No eligible generation model'), findsOneWidget);
      expect(find.text('ready'), findsNothing);
      expect(find.text('loaded'), findsNothing);
      expect(find.byType(LocalModelDetailsButton), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('loaded upstream does not upgrade a cold eligible model', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        _tile(
          _quota(
            models: const [
              ModelInfo(
                id: 'loaded-upstream',
                local: true,
                loaded: true,
                upstreamRouting: UpstreamRouting.declared,
              ),
              ModelInfo(id: 'cold-local', local: true),
            ],
          ),
        ),
      ),
    );

    expect(find.text('ready'), findsOneWidget);
    expect(find.text('loaded'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final status in [
    'reachable - no local models installed',
    'reachable - cloud routes only',
    'reachable - upstream routing unresolved',
    'reachable - no generation models',
  ]) {
    testWidgets('runtime card preserves $status instead of a generic status', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          _tile(
            _quota(
              status: status,
              models: const [
                ModelInfo(id: 'cloud-only', local: true, cloudOffloaded: true),
              ],
            ),
          ),
        ),
      );
      expect(find.text(status), findsOneWidget);
      expect(find.text('ready'), findsNothing);
      expect(find.text('loaded'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('unavailable runtime inventory remains inspectable', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        ok: false,
        error: 'server unavailable',
        models: const [ModelInfo(id: 'retained-model', local: true)],
      ),
    );

    expect(_model('retained-model'), findsOneWidget);
    expect(find.text('Cold (last observed)'), findsOneWidget);
    expect(
      find.text('Runtime unavailable. Excluded from routing.'),
      findsOneWidget,
    );
  });

  testWidgets('GPU fit names its selected pool and unknown availability', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        models: const [
          ModelInfo(id: 'gpu-fit', local: true, sizeBytes: 4 * _gib),
        ],
        hardware: const LocalHardwareInfo(
          asOf: _now,
          gpuMemoryTotalBytes: 12 * _gib,
          gpuCount: 1,
        ),
      ),
    );

    await tester.tap(find.text('This computer'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('12.0 GB total; availability unknown'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Advisory fit: tight using one GPU memory pool.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Estimated requirement: 5.0 GB.'),
      findsOneWidget,
    );
  });

  testWidgets('LM Studio inventory does not promise on-device execution', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        provider: 'lmstudio',
        displayName: 'LM Studio',
        models: const [
          ModelInfo(id: 'linked-model', local: true, loaded: true),
        ],
      ),
    );

    expect(find.text('LM Studio models'), findsOneWidget);
    expect(
      find.textContaining('Listed models may run on another device.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Context may be a configured or maximum limit.'),
      findsOneWidget,
    );
  });

  testWidgets('empty inventory gives a snapshot-specific repair', (
    tester,
  ) async {
    await _open(tester, _quota());

    expect(find.text('0 reported. Captured 0s ago.'), findsOneWidget);
    expect(
      find.textContaining('No models were reported in this snapshot.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(LocalModelDetailsDialog), findsNothing);
    expect(find.byKey(const ValueKey('local-model-search')), findsNothing);
  });

  testWidgets('model search matches IDs and names without changing order', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        models: const [
          ModelInfo(id: 'unrelated', local: true),
          ModelInfo(
            id: 'catalog/model-b',
            displayName: 'Beta second',
            local: true,
          ),
          ModelInfo(
            id: 'catalog/model-a',
            displayName: 'Beta first',
            local: true,
            loaded: true,
          ),
        ],
      ),
    );
    final search = find.byKey(const ValueKey('local-model-search'));
    for (final query in ['  CaTaLoG/  ', 'BETA']) {
      await tester.enterText(search, query);
      await tester.pumpAndSettle();
      expect(find.text('2 of 3 models'), findsOneWidget);
      expect(_model('unrelated'), findsNothing);
      expect(_model('catalog/model-a'), findsOneWidget);
      expect(_model('catalog/model-b'), findsOneWidget);
      expect(
        tester.getTopLeft(_model('catalog/model-a')).dy,
        lessThan(tester.getTopLeft(_model('catalog/model-b')).dy),
      );
    }
    await tester.enterText(search, 'model-b');
    await tester.pumpAndSettle();
    expect(find.text('1 of 3 models'), findsOneWidget);
    expect(_model('catalog/model-a'), findsNothing);
    expect(find.text('Cold'), findsOneWidget);
    await tester.tap(find.byMaterialTooltip('Clear search'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).controller!.text, isEmpty);
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    expect(find.textContaining('of 3 models'), findsNothing);
    await _scrollTo(tester, _model('unrelated'));
    expect(_model('unrelated'), findsOneWidget);
  });

  testWidgets('unmatched search preserves capture and resets when reopened', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(models: const [ModelInfo(id: 'available-model', local: true)]),
    );
    await tester.enterText(
      find.byKey(const ValueKey('local-model-search')),
      'not-in-inventory',
    );
    await tester.pumpAndSettle();
    expect(find.text('1 reported. Captured 0s ago.'), findsOneWidget);
    expect(find.text('0 of 1 models'), findsOneWidget);
    expect(
      find.text('No matching models. Try another name or clear the search.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('No models were reported in this snapshot.'),
      findsNothing,
    );
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(LocalModelDetailsButton));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('local-model-search')))
          .controller!
          .text,
      isEmpty,
    );
    expect(_model('available-model'), findsOneWidget);
  });

  testWidgets('search keeps stale and remote execution warnings visible', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        stale: true,
        models: const [
          ModelInfo(id: 'local-model', local: true),
          ModelInfo(
            id: 'remote-model:cloud',
            local: true,
            loaded: true,
            cloudOffloaded: true,
          ),
        ],
      ),
    );
    await tester.enterText(
      find.byKey(const ValueKey('local-model-search')),
      'remote',
    );
    await tester.pumpAndSettle();
    expect(_model('local-model'), findsNothing);
    expect(_model('remote-model:cloud'), findsOneWidget);
    expect(find.text('Loaded (last observed)'), findsOneWidget);
    expect(
      find.text('Cloud-offloaded. Excluded from local and quota budgets.'),
      findsOneWidget,
    );
    expect(
      find.text('Stale inventory. Excluded from routing.'),
      findsOneWidget,
    );
    expect(find.text('Reported context: unknown'), findsOneWidget);
  });

  testWidgets('filtering a scrolled inventory brings the match into view', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(
        models: [
          for (var index = 0; index < 32; index++)
            ModelInfo(
              id: 'model-${index.toString().padLeft(2, '0')}',
              local: true,
            ),
        ],
      ),
    );
    await _scrollTo(tester, _model('model-29'));
    await tester.enterText(
      find.byKey(const ValueKey('local-model-search')),
      'model-00',
    );
    await tester.pumpAndSettle();
    final viewport = tester.getRect(
      find.byKey(const ValueKey('local-model-details-list')),
    );
    expect(viewport.contains(tester.getCenter(_model('model-00'))), isTrue);
    expect(find.text('1 of 32 models'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('focused model search closes with Escape and restores focus', (
    tester,
  ) async {
    await _open(
      tester,
      _quota(models: const [ModelInfo(id: 'keyboard-model', local: true)]),
    );
    final search = find.byKey(const ValueKey('local-model-search'));
    await tester.enterText(search, 'keyboard');
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(LocalModelDetailsDialog), findsNothing);
    final button = tester.widget<TextButton>(
      find.descendant(
        of: find.byType(LocalModelDetailsButton),
        matching: find.byType(TextButton),
      ),
    );
    expect(button.focusNode!.hasFocus, isTrue);
  });

  testWidgets('keyboard opens and closes details with focus restored', (
    tester,
  ) async {
    var toggles = 0;
    await tester.pumpWidget(
      _wrap(
        _tile(
          _quota(models: const [ModelInfo(id: 'keyboard-model', local: true)]),
          expanded: true,
          onToggle: () => toggles++,
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final button = tester.widget<TextButton>(
      find.descendant(
        of: find.byType(LocalModelDetailsButton),
        matching: find.byType(TextButton),
      ),
    );
    expect(button.focusNode!.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(LocalModelDetailsDialog), findsOneWidget);
    expect(toggles, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(LocalModelDetailsDialog), findsNothing);
    expect(button.focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byType(LocalModelDetailsDialog), findsOneWidget);
    expect(toggles, 0);
  });

  for (final theme in [appThemeLight, appThemeDark, appThemeHacker]) {
    testWidgets('$theme model details meet desktop accessibility guidelines', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          _wrap(
            _tile(
              _quota(
                models: const [ModelInfo(id: 'readable-model', local: true)],
                hardware: const LocalHardwareInfo(
                  asOf: _now,
                  systemMemoryTotalBytes: 32 * _gib,
                  systemMemoryAvailableBytes: 20 * _gib,
                ),
              ),
            ),
            theme: theme,
          ),
        );
        await tester.tap(find.byType(LocalModelDetailsButton));
        await tester.pumpAndSettle();
        await tester.tap(find.text('This computer'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('local-model-search')),
          'readable',
        );
        await tester.pumpAndSettle();
        for (final guideline in [
          labeledTapTargetGuideline,
          const MinimumTapTargetGuideline(
            size: Size(28, 28),
            link: 'https://learn.microsoft.com/windows/apps/design/input/guidelines-for-targeting',
          ),
          textContrastGuideline,
        ]) {
          await expectLater(tester, meetsGuideline(guideline));
        }
      } finally {
        semantics.dispose();
      }
    });
  }

  testWidgets(
    'compact dashboard can expand to model details without collecting',
    (tester) async {
      var collects = 0;
      final quota = _quota(
        asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        models: const [ModelInfo(id: 'compact-model', local: true)],
      );
      await tester.pumpWidget(
        _wrap(
          Dashboard.test(
            demoMode: false,
            prefs: const Prefs(
              compact: true,
              setupDone: true,
              enableNotifications: false,
              cadence: Cadence.h1,
            ),
            collector: () async {
              collects++;
              return [quota];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(LocalModelDetailsButton), findsNothing);
      await tester.tap(find.byMaterialTooltip('Expand'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ProviderTile));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(LocalModelDetailsButton));
      await tester.pumpAndSettle();
      expect(_model('compact-model'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('local-model-search')),
        'not-in-inventory',
      );
      await tester.pumpAndSettle();
      expect(find.text('0 of 1 models'), findsOneWidget);
      await tester.tap(find.byMaterialTooltip('Clear search'));
      await tester.pumpAndSettle();
      expect(_model('compact-model'), findsOneWidget);
      expect(collects, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final height in [540.0, 360.0]) {
    testWidgets(
      'narrow scaled details scroll long IDs at height $height without clipping controls',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(260, height);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        final longId = 'model-${'long-identifier-' * 16}';
        final quota = _quota(
          models: [
            for (var index = 0; index < 12; index++)
              ModelInfo(id: '$index-$longId', local: true),
          ],
        );
        await tester.pumpWidget(_wrap(_tile(quota), textScale: 2));
        await tester.tap(find.byType(LocalModelDetailsButton));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await _scrollTo(tester, _model('9-$longId'));
        expect(_model('9-$longId'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.enterText(
          find.byKey(const ValueKey('local-model-search')),
          'not-in-inventory',
        );
        await tester.pumpAndSettle();
        expect(find.text('0 of 12 models'), findsOneWidget);
        final viewport = tester.getRect(
          find.byKey(const ValueKey('local-model-details-list')),
        );
        expect(
          viewport.contains(
            tester.getTopLeft(
              find.text(
                'No matching models. Try another name or clear the search.',
              ),
            ),
          ),
          isTrue,
        );
        expect(tester.takeException(), isNull);
        await tester.tap(find.byMaterialTooltip('Clear search'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final close = find.text('Close');
        expect(tester.getRect(close).bottom, lessThan(height));
        await tester.tap(close);
        await tester.pumpAndSettle();
        expect(find.byType(LocalModelDetailsDialog), findsNothing);
      },
    );
  }

  testWidgets('opening and inspecting details does not invoke collection', (
    tester,
  ) async {
    var collects = 0;
    final quota = _quota(
      asOf: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      models: const [ModelInfo(id: 'snapshot-model', local: true)],
    );
    await tester.pumpWidget(
      _wrap(
        Dashboard.test(
          demoMode: false,
          prefs: const Prefs(
            setupDone: true,
            enableNotifications: false,
            cadence: Cadence.h1,
          ),
          collector: () async {
            collects++;
            return [quota];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(collects, 1);
    await tester.tap(find.byType(ProviderTile));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(LocalModelDetailsButton));
    await tester.pumpAndSettle();
    expect(_model('snapshot-model'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(collects, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'open details retain one snapshot through refresh and provider removal',
    (tester) async {
      final displayed = ValueNotifier<ProviderQuota?>(
        _quota(
          asOf: _now - 8,
          models: const [ModelInfo(id: 'original-model', local: true)],
          hardware: const LocalHardwareInfo(
            asOf: _now - 8,
            systemMemoryTotalBytes: 32 * _gib,
            gpuName: 'Original GPU',
          ),
        ),
      );
      addTearDown(displayed.dispose);
      var displayedNow = _now;
      final host = ValueListenableBuilder<ProviderQuota?>(
        valueListenable: displayed,
        builder: (context, quota, child) => quota == null
            ? const Text('Provider removed')
            : LocalModelDetailsButton(quota: quota, now: displayedNow),
      );
      await tester.pumpWidget(_wrap(host));
      await tester.tap(find.byType(LocalModelDetailsButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('This computer'));
      await tester.pumpAndSettle();

      void expectOriginalSnapshot() {
        expect(find.text('Ollama models'), findsOneWidget);
        expect(find.text('1 reported. Captured 8s ago.'), findsOneWidget);
        expect(find.textContaining('32.0 GB total'), findsOneWidget);
        expect(find.textContaining('GPU: Original GPU'), findsOneWidget);
        expect(_model('original-model'), findsOneWidget);
        expect(_model('replacement-model'), findsNothing);
        expect(find.textContaining('Replacement GPU'), findsNothing);
        expect(tester.takeException(), isNull);
      }

      expectOriginalSnapshot();
      displayedNow = _now + 300;
      displayed.value = _quota(
        displayName: 'Updated runtime',
        asOf: displayedNow,
        models: const [
          ModelInfo(id: 'replacement-model', local: true),
          ModelInfo(id: 'additional-model', local: true),
        ],
        hardware: const LocalHardwareInfo(
          asOf: _now + 300,
          systemMemoryTotalBytes: 64 * _gib,
          gpuName: 'Replacement GPU',
        ),
      );
      await tester.pumpAndSettle();
      // Rebuilding the Navigator's inherited theme also rebuilds its routes.
      await tester.pumpWidget(_wrap(host, theme: appThemeLight));
      await tester.pumpAndSettle();
      expectOriginalSnapshot();

      displayed.value = null;
      await tester.pumpAndSettle();
      expect(find.byType(LocalModelDetailsButton), findsNothing);
      await tester.pumpWidget(_wrap(host));
      await tester.pumpAndSettle();
      expectOriginalSnapshot();
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Provider removed'), findsOneWidget);
      expect(find.byType(LocalModelDetailsDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('hides compare toggle when fewer than two models are reported', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        LocalModelDetailsDialog(
          now: _now,
          quota: _quota(
            models: const [ModelInfo(id: 'solo-model', local: true)],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('local-model-compare-toggle')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('compares at most two selected models and swaps cleanly', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        LocalModelDetailsDialog(
          now: _now,
          quota: _quota(
            models: const [
              ModelInfo(
                id: 'model-a',
                local: true,
                loaded: true,
                contextTokens: 32768,
                quant: 'Q4_K_M',
                sizeBytes: 4 * _gib,
                tools: true,
              ),
              ModelInfo(
                id: 'model-b',
                local: true,
                loaded: false,
                contextTokens: 16384,
                quant: 'Q5_K_M',
                sizeBytes: 6 * _gib,
              ),
              ModelInfo(
                id: 'model-c',
                local: true,
                loaded: false,
                contextTokens: 8192,
                vision: true,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('local-model-compare-toggle'));
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    final panel = find.byKey(const ValueKey('local-model-compare-panel'));
    expect(panel, findsOneWidget);
    expect(
      find.descendant(of: panel, matching: find.text('Comparing 2 of 2')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('model-a')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('model-b')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('model-c')),
      findsNothing,
    );

    final listScrollable = find
        .descendant(
          of: find.byKey(const ValueKey('local-model-details-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    final chipC = find.byKey(const ValueKey('compare-model-model-c'));
    await tester.scrollUntilVisible(chipC, 120, scrollable: listScrollable);
    await tester.ensureVisible(chipC);
    await tester.pumpAndSettle();
    await tester.tap(chipC);
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(panel, -200, scrollable: listScrollable);
    await tester.ensureVisible(panel);
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: panel, matching: find.text('Comparing 2 of 2')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('model-a')),
      findsNothing,
    );
    expect(
      find.descendant(of: panel, matching: find.text('model-b')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('model-c')),
      findsOneWidget,
    );

    final chipB = find.byKey(const ValueKey('compare-model-model-b'));
    await tester.scrollUntilVisible(chipB, 120, scrollable: listScrollable);
    await tester.ensureVisible(chipB);
    await tester.pumpAndSettle();
    await tester.tap(chipB);
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(panel, -200, scrollable: listScrollable);
    await tester.ensureVisible(panel);
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: panel, matching: find.text('Comparing 1 of 2')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: panel,
        matching: find.text(
          'Select 1 more model below to compare side by side.',
        ),
      ),
      findsOneWidget,
    );

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compare layout has no overflow at 2.0x text scale on 360x640', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      _wrap(
        LocalModelDetailsDialog(
          now: _now,
          quota: _quota(
            models: const [
              ModelInfo(
                id: 'llama3.3:70b-instruct-q4_K_M',
                local: true,
                loaded: true,
                contextTokens: 131072,
                quant: 'Q4_K_M',
                sizeBytes: 42 * _gib,
                tools: true,
                vision: false,
                reasoning: 'reasoning',
              ),
              ModelInfo(
                id: 'qwen2.5-coder:32b-instruct-q5_K_M',
                local: true,
                loaded: false,
                contextTokens: 65536,
                quant: 'Q5_K_M',
                sizeBytes: 22 * _gib,
                tools: true,
              ),
            ],
          ),
        ),
        textScale: 2.0,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('local-model-compare-toggle')));
    await tester.pumpAndSettle();

    final panel = find.byKey(const ValueKey('local-model-compare-panel'));
    expect(panel, findsOneWidget);
    expect(
      find.descendant(
        of: panel,
        matching: find.text('llama3.3:70b-instruct-q4_K_M'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    final listScrollable = find
        .descendant(
          of: find.byKey(const ValueKey('local-model-details-list')),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.byKey(
        const ValueKey('compare-model-qwen2.5-coder:32b-instruct-q5_K_M'),
      ),
      120,
      scrollable: listScrollable,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
