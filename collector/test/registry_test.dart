import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/decision.dart';
import 'package:quotabot_collector/model_catalog.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/parsing.dart';
import 'package:quotabot_collector/plan_evidence.dart';
import 'package:quotabot_collector/provider_ids.dart';
import 'package:quotabot_collector/registry.dart';
import 'package:quotabot_collector/routing_context.dart';
import 'package:test/test.dart';

const _now = kClaudeFableIncludedQuotaEffectiveAt + 86400;

ProviderQuota _cloud(
  String id,
  double usedPercent, {
  bool stale = false,
  String? source,
  int? resetsAt,
  String account = 'a',
  bool? perMachine,
  String? plan,
  ProviderPlanEvidenceSource? planEvidenceSource,
  int? planEvidenceAsOf,
  int asOf = _now,
  List<ModelQuota> modelQuotas = const [],
}) =>
    ProviderQuota(
      provider: id,
      displayName: id,
      account: account,
      plan: plan,
      planEvidenceSource: planEvidenceSource,
      planEvidenceAsOf: planEvidenceAsOf,
      asOf: asOf,
      perMachine:
          perMachine ?? const {'cursor', 'windsurf', 'kiro'}.contains(id),
      stale: stale,
      source: source,
      modelQuotas: modelQuotas,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: usedPercent,
          resetsAt: resetsAt,
        ),
      ],
    );

ProviderQuota _local(
  String id,
  List<ModelInfo> models, {
  LocalHardwareInfo? hardware,
}) =>
    ProviderQuota(
      provider: id,
      displayName: id,
      account: 'local',
      asOf: _now,
      kind: ProviderQuotaKind.local,
      models: models,
      localHardware: hardware,
    );

void main() {
  test('cloud models come from the catalog and inherit provider budget', () {
    final reg = buildModelRegistry(
      [_cloud('claude', 20)],
      _now,
      catalog: {
        'claude': [
          const ModelInfo(id: 'claude-opus', contextTokens: 200000),
        ],
      },
    );
    expect(reg, hasLength(1));
    final e = reg.first;
    expect(e.provider, 'claude');
    expect(e.sourceClass, ProviderSourceClass.authoritativeLive);
    expect(e.toJson()['source_class'], 'authoritative_live');
    expect(e.local, isFalse);
    expect(e.headroomPercent, 80);
    expect(e.gatingWindow, 'weekly');
    expect(e.available, isTrue);
    expect(e.model.contextTokens, 200000);
  });

  test('invalid local provenance cannot make a model available', () {
    final invalid = ProviderQuota(
      provider: 'ollama',
      displayName: 'Ollama',
      account: 'local',
      asOf: _now,
      kind: ProviderQuotaKind.local,
      sourceClass: ProviderSourceClass.authoritativeLive,
      models: const [ModelInfo(id: 'unsafe-local', local: true)],
    );

    final registry = buildModelRegistry([invalid], _now);
    final suggestion = suggestModel([invalid], _now);

    expect(registry, hasLength(1));
    expect(registry.single.available, isFalse);
    expect(suggestion.recommended, isNull);
    expect(suggestion.ranked.single.available, isFalse);
  });

  test('a capability filter admits a local model the runtime declares', () {
    final snapshot = [
      _local('ollama', const [
        ModelInfo(id: 'seer:24b', local: true, tools: true, vision: true),
        ModelInfo(id: 'coder:32b', local: true, tools: true, vision: false),
        ModelInfo(id: 'legacy:7b', local: true),
      ]),
    ];

    List<String> idsFor(ModelRequirements r) =>
        buildModelRegistry(snapshot, _now, requirements: r)
            .map((e) => e.model.id)
            .toList();

    expect(
      idsFor(const ModelRequirements(requireTools: true)),
      unorderedEquals(['seer:24b', 'coder:32b']),
    );
    expect(idsFor(const ModelRequirements(requireVision: true)), ['seer:24b']);
    // A model whose runtime declared nothing is never assumed capable.
    expect(
      idsFor(const ModelRequirements(requireTools: true)),
      isNot(contains('legacy:7b')),
    );
  });

  test('a declared local model can win a capability-filtered suggestion', () {
    final suggestion = suggestModel(
      [
        _local('ollama', const [
          ModelInfo(id: 'legacy:7b', local: true),
          ModelInfo(id: 'seer:24b', local: true, tools: true, vision: true),
        ]),
      ],
      _now,
      requirements: const ModelRequirements(
        requireVision: true,
        budgetPolicy: ModelBudgetPolicy.local,
      ),
    );

    expect(suggestion.recommended?.model.id, 'seer:24b');
    expect(suggestion.ranked.map((e) => e.model.id), ['seer:24b']);
  });

  test('a declared embedding model is listed but never recommended', () {
    final snapshot = [
      _local('lmstudio', const [
        // Small enough to outrank the generator on hardware fit, which is
        // exactly how it used to win a local suggestion.
        ModelInfo(
          id: 'nomic-embed-text',
          local: true,
          embedding: true,
          sizeBytes: 84106624,
        ),
        ModelInfo(
          id: 'coder-8b',
          local: true,
          embedding: false,
          sizeBytes: 5000000000,
        ),
      ]),
    ];

    // Listing is inspection, so the embedding model stays visible.
    final listed = buildModelRegistry(snapshot, _now).map((e) => e.model.id);
    expect(listed, containsAll(['nomic-embed-text', 'coder-8b']));

    final suggestion = suggestModel(snapshot, _now);
    expect(suggestion.recommended?.model.id, 'coder-8b');
    expect(
      suggestion.ranked.map((e) => e.model.id),
      isNot(contains('nomic-embed-text')),
    );
  });

  test('an embedding-only runtime explains why it cannot be routed to', () {
    final suggestion = suggestModel(
      [
        _local('lmstudio', const [
          ModelInfo(id: 'nomic-embed-text', local: true, embedding: true),
        ]),
      ],
      _now,
    );

    expect(suggestion.recommended, isNull);
    expect(suggestion.ranked, isEmpty);
    expect(suggestion.reason, contains('embedding models'));
    expect(suggestion.reason, contains('cannot'));
  });

  test('an undeclared model kind stays routable', () {
    // A runtime that lists only names says nothing about kind. Absent evidence
    // must never remove a route that works today.
    final suggestion = suggestModel(
      [
        _local('lemonade', const [ModelInfo(id: 'gpt-oss-20b', local: true)]),
      ],
      _now,
    );

    expect(suggestion.recommended?.model.id, 'gpt-oss-20b');
  });

  test('stale local runtime evidence cannot make a model available', () {
    final stale = _local(
      'ollama',
      const [ModelInfo(id: 'stale-local', local: true)],
    ).asStale('runtime not rechecked');

    final registry = buildModelRegistry([stale], _now);
    final suggestion = suggestModel([stale], _now);

    expect(registry.single.available, isFalse);
    expect(suggestion.recommended, isNull);
  });

  test('model quotas gate entries and exact matches beat family quotas', () {
    final reset = _now + 3600;
    final reg = buildModelRegistry(
      [
        _cloud(
          'antigravity',
          20,
          resetsAt: _now + 7200,
          modelQuotas: [
            ModelQuota(
              model: 'gemini',
              usedPercent: 100,
              resetsAt: _now + 7200,
            ),
            ModelQuota(
              model: 'Gemini 3.1 Pro',
              usedPercent: 10,
              resetsAt: reset,
            ),
          ],
        ),
      ],
      _now,
      catalog: const {
        'antigravity': [
          ModelInfo(
            id: 'gemini-3.1-pro',
            displayName: 'Gemini 3.1 Pro',
            reasoning: 'reasoning',
            tier: 'flagship',
          ),
          ModelInfo(
            id: 'gemini-3-flash',
            displayName: 'Gemini 3 Flash',
            tier: 'standard',
          ),
        ],
      },
    );

    final pro = reg.firstWhere((e) => e.model.id == 'gemini-3.1-pro');
    final flash = reg.firstWhere((e) => e.model.id == 'gemini-3-flash');
    expect(pro.headroomPercent, 90);
    expect(pro.resetsAt, reset);
    expect(pro.gatingWindow, '5h');
    expect(pro.available, isTrue);
    expect(flash.headroomPercent, 0);
    expect(flash.resetsAt, _now + 7200);
    expect(flash.gatingWindow, '5h');
    expect(flash.available, isFalse);
  });

  test('an exhausted Antigravity pool does not block a healthy sibling', () {
    final antigravity = _cloud(
      antigravityProviderId,
      100,
      resetsAt: _now + 7200,
      modelQuotas: const [
        ModelQuota(
          model: 'Gemini 3.1 Pro',
          usedPercent: 100,
          resetsAt: _now + 7200,
        ),
        ModelQuota(
          model: 'Gemini 3 Flash',
          usedPercent: 20,
          resetsAt: _now + 3600,
        ),
      ],
    );
    const catalog = {
      antigravityProviderId: [
        ModelInfo(
          id: 'gemini-3.1-pro',
          displayName: 'Gemini 3.1 Pro',
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
          id: 'gemini-3-flash',
          displayName: 'Gemini 3 Flash',
          tier: 'standard',
        ),
      ],
    };

    expect(providerAvailability(antigravity, _now).available, isFalse);
    final registry = buildModelRegistry(
      [antigravity],
      _now,
      catalog: catalog,
    );
    final pro = registry.singleWhere(
      (entry) => entry.model.id == 'gemini-3.1-pro',
    );
    final flash = registry.singleWhere(
      (entry) => entry.model.id == 'gemini-3-flash',
    );

    expect(pro.available, isFalse);
    expect(pro.headroomPercent, 0);
    expect(flash.available, isTrue);
    expect(flash.headroomPercent, 80);
  });

  test('Antigravity summary group names cover their catalog pools', () {
    final antigravity = _cloud(
      antigravityProviderId,
      100,
      resetsAt: _now + 5 * 86400,
      modelQuotas: [
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 100,
          resetsAt: _now + 5 * 86400,
          windowLabel: 'weekly',
        ),
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 0,
          resetsAt: _now + 6 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );
    const catalog = {
      antigravityProviderId: [
        ModelInfo(
          id: 'gemini-3.1-pro',
          displayName: 'Gemini 3.1 Pro',
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
          id: 'claude-sonnet-4.6-thinking',
          displayName: 'Claude Sonnet 4.6 (thinking)',
          reasoning: 'reasoning',
          tier: 'standard',
        ),
        ModelInfo(
          id: 'gpt-oss-120b',
          displayName: 'GPT-OSS-120B',
          tier: 'standard',
        ),
      ],
    };

    expect(providerAvailability(antigravity, _now).available, isFalse);
    final registry = buildModelRegistry(
      [antigravity],
      _now,
      catalog: catalog,
    );
    final gemini = registry.singleWhere(
      (entry) => entry.model.id == 'gemini-3.1-pro',
    );
    final claude = registry.singleWhere(
      (entry) => entry.model.id == 'claude-sonnet-4.6-thinking',
    );
    final gpt = registry.singleWhere(
      (entry) => entry.model.id == 'gpt-oss-120b',
    );
    expect(gemini.available, isFalse);
    expect(gemini.headroomPercent, 0);
    expect(claude.available, isTrue);
    expect(claude.headroomPercent, 100);
    expect(gpt.available, isTrue);
    expect(gpt.headroomPercent, 100);

    final gates = modelCapabilityGates(
      [antigravity],
      _now,
      catalog: catalog,
    );
    final key = quotaIdentityKey(antigravityProviderId, 'a');
    expect(gates.availableQuotaKeys, contains(key));
    expect(gates.headroomByQuotaKey[key], 100);
    expect(gates.headroomResetByQuotaKey[key], _now + 6 * 86400);
  });

  test('Antigravity capability route uses conservative eligible headroom', () {
    final antigravity = _cloud(
      antigravityProviderId,
      100,
      resetsAt: _now + 7200,
      modelQuotas: const [
        ModelQuota(
          model: 'Gemini 3.1 Pro',
          usedPercent: 40,
          resetsAt: _now + 3600,
        ),
        ModelQuota(
          model: 'Gemini 3.2 Pro',
          usedPercent: 20,
          resetsAt: _now + 5400,
        ),
        ModelQuota(
          model: 'Gemini 3 Flash',
          usedPercent: 100,
          resetsAt: _now + 7200,
        ),
      ],
    );
    const catalog = {
      antigravityProviderId: [
        ModelInfo(
          id: 'gemini-3.1-pro',
          displayName: 'Gemini 3.1 Pro',
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
          id: 'gemini-3.2-pro',
          displayName: 'Gemini 3.2 Pro',
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
          id: 'gemini-3-flash',
          displayName: 'Gemini 3 Flash',
          tier: 'standard',
        ),
      ],
    };
    final gates = providerRouteCapabilityGates(
      [antigravity],
      _now,
      catalog: catalog,
    );
    final key = quotaIdentityKeyFor(antigravity);

    expect(providerAvailability(antigravity, _now).headroom, 0);
    expect(gates.availableQuotaKeys, contains(key));
    expect(gates.headroomByQuotaKey[key], 60);

    final route = suggestRoute(
      [antigravity],
      _now,
      capabilityKnownQuotaKeys: gates.knownQuotaKeys,
      capabilityAvailableQuotaKeys: gates.availableQuotaKeys,
      capabilityBudgetResetByQuotaKey: gates.budgetResetByQuotaKey,
      capabilityHeadroomByQuotaKey: gates.headroomByQuotaKey,
    );

    expect(route.recommended?.provider, antigravityProviderId);
    expect(route.recommended?.available, isTrue);
    expect(route.recommended?.headroom, 60);
    expect(route.recommended?.bindingPool, 'model_budget');
    expect(route.recommended?.resetsAt, isNull);
    expect(
        route.reason,
        'Use antigravity - Gemini 3.1 Pro: 60% left. '
        'Gemini 3 Flash is spent.');
    expect(route.reason, isNot(contains('60% free')));
    expect(route.reason, isNot(contains('Gemini 3.2 Pro')));
    expect(route.explanation, isNot(contains('Binding pool: model_budget')));

    final staleRoute = suggestRoute(
      [antigravity.asStale('cached')],
      _now,
      capabilityKnownQuotaKeys: gates.knownQuotaKeys,
      capabilityAvailableQuotaKeys: gates.availableQuotaKeys,
      capabilityBudgetResetByQuotaKey: gates.budgetResetByQuotaKey,
      capabilityHeadroomByQuotaKey: gates.headroomByQuotaKey,
    );
    expect(staleRoute.recommended, isNull);
    expect(staleRoute.ranked.single.available, isFalse);
    expect(staleRoute.ranked.single.headroom, 0);
  });

  test('a low Antigravity model pool does not read as provider percent free',
      () {
    final antigravity = _cloud(
      antigravityProviderId,
      100,
      resetsAt: _now + 7200,
      modelQuotas: const [
        ModelQuota(
          model: 'Gemini 3.1 Pro',
          usedPercent: 90,
          resetsAt: _now + 3600,
        ),
        ModelQuota(
          model: 'Gemini 3 Flash',
          usedPercent: 100,
          resetsAt: _now + 7200,
        ),
      ],
    );
    const catalog = {
      antigravityProviderId: [
        ModelInfo(
          id: 'gemini-3.1-pro',
          displayName: 'Gemini 3.1 Pro',
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
          id: 'gemini-3-flash',
          displayName: 'Gemini 3 Flash',
          tier: 'standard',
        ),
      ],
    };
    final gates = providerRouteCapabilityGates(
      [antigravity],
      _now,
      catalog: catalog,
    );
    final route = suggestRoute(
      [antigravity],
      _now,
      capabilityKnownQuotaKeys: gates.knownQuotaKeys,
      capabilityAvailableQuotaKeys: gates.availableQuotaKeys,
      capabilityBudgetResetByQuotaKey: gates.budgetResetByQuotaKey,
      capabilityHeadroomByQuotaKey: gates.headroomByQuotaKey,
    );

    expect(route.recommended?.headroom, 10);
    expect(route.decisionCode, RouteDecisionCode.lowQuota);
    expect(
      route.reason,
      'All subscriptions are low; antigravity still has an open pool - '
      'Gemini 3.1 Pro: 10% left. Gemini 3 Flash is spent.',
    );
    expect(route.reason, isNot(contains('% free')));
  });

  test('equal-best Antigravity variants aggregate independently of order', () {
    const catalog = {
      antigravityProviderId: [
        ModelInfo(
          id: 'gemini-3.5-flash',
          displayName: 'Gemini 3.5 Flash',
          tier: 'standard',
        ),
      ],
    };
    const medium = ModelQuota(
      model: 'Gemini 3.5 Flash (Medium)',
      usedPercent: 10,
      resetsAt: _now + 3600,
    );
    const high = ModelQuota(
      model: 'Gemini 3.5 Flash (High)',
      usedPercent: 90,
      resetsAt: _now + 7200,
    );

    for (final variants in const [
      [medium, high],
      [high, medium],
    ]) {
      final entry = buildModelRegistry(
        [
          _cloud(
            antigravityProviderId,
            20,
            resetsAt: _now + 7200,
            modelQuotas: variants,
          ),
        ],
        _now,
        catalog: catalog,
      ).single;

      expect(entry.headroomPercent, 10);
      expect(entry.resetsAt, _now + 7200);
      expect(entry.available, isTrue);
    }
  });

  test('an incomplete Antigravity sibling cannot advertise 90% headroom', () {
    final response = {
      'models': {
        'Gemini 3.5 Flash (Medium)': {
          'quotaInfo': {
            'remainingFraction': 0.9,
            'resetTime': _now + 3600,
          },
        },
        'Gemini 3.5 Flash (High)': <String, Object?>{},
      },
    };
    final quota = ProviderQuota(
      provider: antigravityProviderId,
      displayName: 'Antigravity',
      account: 'a',
      asOf: _now,
      windows: antigravityWindows(response, _now),
      modelQuotas: antigravityModelQuotasFromLive(response),
    );

    final registry = buildModelRegistry(
      [quota],
      _now,
      catalog: const {
        antigravityProviderId: [
          ModelInfo(
            id: 'gemini-3.5-flash',
            displayName: 'Gemini 3.5 Flash',
            tier: 'standard',
          ),
        ],
      },
    );

    expect(registry, isEmpty);
  });

  test('equal-best unknown or expired variants fail closed', () {
    const catalog = {
      antigravityProviderId: [
        ModelInfo(
          id: 'gemini-3.5-flash',
          displayName: 'Gemini 3.5 Flash',
          tier: 'standard',
        ),
      ],
    };

    ModelEntry entry(List<ModelQuota> variants) => buildModelRegistry(
          [
            _cloud(
              antigravityProviderId,
              20,
              resetsAt: _now + 7200,
              modelQuotas: variants,
            ),
          ],
          _now,
          catalog: catalog,
        ).single;

    for (final variants in const [
      [
        ModelQuota(
          model: 'Gemini 3.5 Flash (Medium)',
          resetsAt: _now + 3600,
        ),
        ModelQuota(
          model: 'Gemini 3.5 Flash (High)',
          usedPercent: 20,
          resetsAt: _now + 7200,
        ),
      ],
      [
        ModelQuota(
          model: 'Gemini 3.5 Flash (High)',
          usedPercent: 20,
          resetsAt: _now + 7200,
        ),
        ModelQuota(
          model: 'Gemini 3.5 Flash (Medium)',
          resetsAt: _now + 3600,
        ),
      ],
    ]) {
      final unknown = entry(variants);
      expect(unknown.headroomPercent, isNull);
      expect(unknown.available, isFalse);
    }

    for (final variants in const [
      [
        ModelQuota(
          model: 'Gemini 3.5 Flash (Medium)',
          usedPercent: 10,
          resetsAt: _now,
        ),
        ModelQuota(
          model: 'Gemini 3.5 Flash (High)',
          usedPercent: 20,
          resetsAt: _now + 7200,
        ),
      ],
      [
        ModelQuota(
          model: 'Gemini 3.5 Flash (High)',
          usedPercent: 20,
          resetsAt: _now + 7200,
        ),
        ModelQuota(
          model: 'Gemini 3.5 Flash (Medium)',
          usedPercent: 10,
          resetsAt: _now,
        ),
      ],
    ]) {
      final expired = entry(variants);
      expect(expired.headroomPercent, 80);
      expect(expired.resetsAt, _now);
      expect(expired.available, isFalse);
    }
  });

  test('expired Antigravity model quota cannot win on live provider quota', () {
    const catalog = {
      antigravityProviderId: [
        ModelInfo(
          id: 'gemini-3.1-pro',
          displayName: 'Gemini 3.1 Pro',
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
          id: 'gemini-3-flash',
          displayName: 'Gemini 3 Flash',
          tier: 'standard',
        ),
      ],
    };
    final antigravity = _cloud(
      antigravityProviderId,
      20,
      resetsAt: _now + 7200,
      modelQuotas: const [
        ModelQuota(
          model: 'Gemini 3.1 Pro',
          usedPercent: 1,
          resetsAt: _now,
        ),
        ModelQuota(
          model: 'Gemini 3 Flash',
          usedPercent: 40,
          resetsAt: _now + 3600,
        ),
      ],
    );

    expect(providerAvailability(antigravity, _now).available, isTrue);
    final suggestion = suggestModel(
      [antigravity],
      _now,
      catalog: catalog,
    );

    expect(suggestion.recommended?.model.id, 'gemini-3-flash');
    final expired = suggestion.ranked.singleWhere(
      (entry) => entry.model.id == 'gemini-3.1-pro',
    );
    expect(expired.available, isFalse);
    expect(expired.headroomPercent, 99);
    expect(expired.resetsAt, _now);
  });

  test('per-model quota cannot bypass provider integrity rejection', () {
    final suspect = _cloud(
      'antigravity',
      20,
      modelQuotas: const [
        ModelQuota(model: 'gemini', usedPercent: 5, resetsAt: _now + 3600),
      ],
    ).withSuspect('legacy drift concern');
    final suggestion = suggestModel(
      [suspect],
      _now,
      catalog: const {
        'antigravity': [ModelInfo(id: 'gemini-3.5-pro')],
      },
    );

    expect(suggestion.recommended, isNull);
    expect(suggestion.ranked.single.available, isFalse);
  });

  test('unmatched per-model quota does not inherit provider headroom', () {
    final reg = buildModelRegistry(
      [
        _cloud(
          'antigravity',
          20,
          modelQuotas: const [
            ModelQuota(model: 'Gemini 3 Flash', usedPercent: 0),
          ],
        ),
      ],
      _now,
      catalog: const {
        'antigravity': [
          ModelInfo(
            id: 'gemini-3.1-pro',
            displayName: 'Gemini 3.1 Pro',
            reasoning: 'reasoning',
            tier: 'flagship',
          ),
        ],
      },
    );

    expect(reg.single.headroomPercent, isNull);
    expect(reg.single.resetsAt, isNull);
    expect(reg.single.gatingWindow, isNull);
    expect(reg.single.available, isFalse);
  });

  test('unknown model budget never sorts as full headroom', () {
    final suggestion = suggestModel(
      [
        _cloud(
          'antigravity',
          20,
          modelQuotas: const [
            ModelQuota(model: 'Gemini 3 Flash', usedPercent: 100),
          ],
        ),
      ],
      _now,
      catalog: const {
        'antigravity': [
          ModelInfo(
            id: 'gemini-3-flash',
            displayName: 'Gemini 3 Flash',
            tier: 'standard',
          ),
          ModelInfo(
            id: 'gemini-3.1-pro',
            displayName: 'Gemini 3.1 Pro',
            tier: 'standard',
          ),
        ],
      },
    );

    expect(suggestion.recommended, isNull);
    expect(
      suggestion.ranked.map((entry) => entry.model.id),
      ['gemini-3-flash', 'gemini-3.1-pro'],
    );
    expect(suggestion.ranked.first.headroomPercent, 0);
    expect(suggestion.ranked.last.headroomPercent, isNull);
  });

  test('Claude Fable quota is a sparse overlay on shared provider quota', () {
    final providerReset = _now + 5 * 86400;
    final fableReset = _now + 24 * 3600;
    final claude = _cloud(
      claudeProviderId,
      20,
      resetsAt: providerReset,
      modelQuotas: [
        ModelQuota(
          model: 'Fable',
          usedPercent: 100,
          resetsAt: fableReset,
        ),
      ],
    );
    final reg = buildModelRegistry(
      [claude],
      _now,
      catalog: const {
        claudeProviderId: [
          ModelInfo(
            id: 'claude-fable-5',
            displayName: 'Claude Fable 5',
            reasoning: 'adaptive',
            tier: 'flagship',
          ),
          ModelInfo(
            id: 'claude-opus-4-8',
            displayName: 'Claude Opus 4.8',
            reasoning: 'adaptive',
            tier: 'flagship',
          ),
        ],
      },
    );

    final fable = reg.firstWhere((entry) => entry.model.id == 'claude-fable-5');
    final opus = reg.firstWhere((entry) => entry.model.id == 'claude-opus-4-8');
    expect(fable.headroomPercent, 0);
    expect(fable.resetsAt, fableReset);
    expect(fable.gatingWindow, 'daily');
    expect(fable.available, isFalse);
    expect(opus.headroomPercent, 80);
    expect(opus.resetsAt, providerReset);
    expect(opus.gatingWindow, 'weekly');
    expect(opus.available, isTrue);

    final gates = modelCapabilityGates(
      [claude],
      _now,
      catalog: const {
        claudeProviderId: [
          ModelInfo(
            id: 'claude-fable-5',
            reasoning: 'adaptive',
            tier: 'flagship',
          ),
          ModelInfo(
            id: 'claude-opus-4-8',
            reasoning: 'adaptive',
            tier: 'flagship',
          ),
        ],
      },
    );
    final key = quotaIdentityKey(claudeProviderId, 'a');
    expect(gates.knownQuotaKeys, contains(key));
    expect(gates.availableQuotaKeys, contains(key));
  });

  test('Codex scoped quota overlays shared quota without blocking siblings',
      () {
    final providerReset = _now + 5 * 86400;
    final sparkReset = _now + 24 * 3600;
    final codex = _cloud(
      codexProviderId,
      63,
      resetsAt: providerReset,
      modelQuotas: [
        ModelQuota(
          model: 'GPT-5.3-Codex-Spark',
          usedPercent: 90,
          resetsAt: sparkReset,
          windowLabel: 'weekly',
        ),
      ],
    );
    const catalog = {
      codexProviderId: [
        ModelInfo(
          id: 'gpt-5.3-codex-spark',
          displayName: 'GPT-5.3-Codex-Spark',
        ),
        ModelInfo(id: 'gpt-5.5', displayName: 'GPT-5.5'),
      ],
    };

    final registry = buildModelRegistry([codex], _now, catalog: catalog);
    final spark = registry.singleWhere(
      (entry) => entry.model.id == 'gpt-5.3-codex-spark',
    );
    final shared = registry.singleWhere((entry) => entry.model.id == 'gpt-5.5');

    expect(spark.headroomPercent, 10);
    expect(spark.resetsAt, sparkReset);
    expect(spark.gatingWindow, 'weekly');
    expect(spark.available, isTrue);
    expect(shared.headroomPercent, 37);
    expect(shared.resetsAt, providerReset);
    expect(shared.available, isTrue);
  });

  test('Codex Spark needs a live scoped pool', () {
    final registry = buildModelRegistry(
      [_cloud(codexProviderId, 20)],
      _now,
      catalog: const {
        codexProviderId: [
          ModelInfo(
            id: 'gpt-5.3-codex-spark',
            displayName: 'GPT-5.3-Codex-Spark',
          ),
        ],
      },
    );

    expect(registry.single.headroomPercent, isNull);
    expect(registry.single.available, isFalse);
    expect(registry.single.quotaBacked, isFalse);
  });

  test('retired Spark is absent even when an old scoped pool remains', () {
    final registry = buildModelRegistry(
      [
        _cloud(
          codexProviderId,
          20,
          modelQuotas: [
            ModelQuota(
              model: 'GPT-5.3-Codex-Spark',
              usedPercent: 0,
              resetsAt: _now + 3600,
            ),
          ],
        ),
      ],
      _now,
      catalog: kModelCatalog,
    );
    expect(registry, isNotEmpty);
    expect(
      registry.map((entry) => entry.model.id),
      isNot(contains('gpt-5.3-codex-spark')),
    );
  });

  test('light Claude advice selects Haiku 5.5', () {
    final suggestion = suggestModel(
      [_cloud(claudeProviderId, 20)],
      _now,
      catalog: kModelCatalog,
      requirements: const ModelRequirements(
        tierCeiling: 'light',
        budgetPolicy: ModelBudgetPolicy.quota,
      ),
    );
    final recommended = suggestion.recommended?.model;
    expect(recommended?.id, 'claude-haiku-5-5');
    expect(recommended?.contextTokens, 1000000);
    expect(recommended?.maxOutputTokens, 128000);
  });

  test('standard Codex advice includes GPT-6.1 Terra', () {
    final suggestion = suggestModel(
      [_cloud(codexProviderId, 20)],
      _now,
      catalog: kModelCatalog,
      requirements: const ModelRequirements(
        tierFloor: 'standard',
        tierCeiling: 'standard',
        budgetPolicy: ModelBudgetPolicy.quota,
      ),
    );
    final terra = suggestion.ranked
        .singleWhere((entry) => entry.model.id == 'gpt-6.1-terra')
        .model;
    expect(terra.contextTokens, 1050000);
    expect(terra.maxOutputTokens, 128000);
    expect(terra.tier, 'standard');
  });

  test('retired Antigravity ids are not summary-pool routes', () {
    final antigravity = _cloud(
      antigravityProviderId,
      100,
      resetsAt: _now + 5 * 86400,
      modelQuotas: [
        ModelQuota(
          model: 'Gemini Models',
          usedPercent: 100,
          resetsAt: _now + 5 * 86400,
          windowLabel: 'weekly',
        ),
        ModelQuota(
          model: 'Claude and GPT models',
          usedPercent: 0,
          resetsAt: _now + 6 * 86400,
          windowLabel: 'weekly',
        ),
      ],
    );
    final registry = buildModelRegistry(
      [antigravity],
      _now,
      catalog: kModelCatalog,
    );
    final ids = registry.map((entry) => entry.model.id).toSet();
    expect(ids, isNot(contains('claude-sonnet-4.6-thinking')));
    expect(ids, isNot(contains('claude-opus-4.6-thinking')));
    expect(ids, isNot(contains('gpt-oss-120b')));
    expect(ids, isNot(contains('gemini-3.5-flash-lite')));
    expect(
      ids,
      containsAll([
        'gemini-4-carbon',
        'gemini-4-neon',
        'gemini-4-hydrogen',
        'claude-opus-5-5',
        'claude-sonnet-5-5',
      ]),
    );
    expect(ids, isNot(contains('gemini-4-argon')));

    final suggestion = suggestModel(
      [antigravity],
      _now,
      catalog: kModelCatalog,
    );
    final available = suggestion.ranked
        .where((entry) => entry.available)
        .map((entry) => entry.model.id);
    expect(available, containsAll(['claude-opus-5-5', 'claude-sonnet-5-5']));
    expect(available, isNot(contains('claude-sonnet-4.6-thinking')));
    expect(available, isNot(contains('claude-opus-4.6-thinking')));
    expect(available, isNot(contains('gpt-oss-120b')));
    expect(suggestion.recommended?.model.id, 'claude-sonnet-5-5');
  });

  test(
      'Gemini 4 Hydrogen, Neon, and legacy Argon per-model quotas resolve cleanly',
      () {
    ProviderQuota quota(List<ModelQuota> rows) => _cloud(
          antigravityProviderId,
          80,
          resetsAt: _now + 5 * 86400,
          modelQuotas: rows,
        );
    const hydrogen = ModelQuota(
      model: 'gemini-4-hydrogen-xhigh',
      usedPercent: 25,
      resetsAt: _now + 3600,
      windowLabel: 'weekly',
    );
    const neon = ModelQuota(
      model: 'gemini-4-neon-xhigh',
      usedPercent: 15,
      resetsAt: _now + 3600,
      windowLabel: 'weekly',
    );
    const argon = ModelQuota(
      model: 'gemini-4-argon-high',
      usedPercent: 10,
      resetsAt: _now + 3600,
      windowLabel: 'weekly',
    );
    const carbon = ModelQuota(
      model: 'gemini-4-carbon-high',
      usedPercent: 40,
      resetsAt: _now + 3600,
      windowLabel: 'weekly',
    );

    final both = suggestModel(
      [
        quota(const [hydrogen, neon, argon])
      ],
      _now,
      catalog: kModelCatalog,
    );
    final hydrogenEntry = both.ranked.singleWhere(
      (entry) => entry.model.id == 'gemini-4-hydrogen',
    );
    final neonEntry = both.ranked.singleWhere(
      (entry) => entry.model.id == 'gemini-4-neon',
    );
    final carbonEntry = both.ranked.singleWhere(
      (entry) => entry.model.id == 'gemini-4-carbon',
    );
    expect(hydrogenEntry.available, isTrue);
    expect(hydrogenEntry.headroomPercent, 75);
    expect(hydrogenEntry.model.contextTokens, 1048576);
    expect(hydrogenEntry.model.maxOutputTokens, 65536);
    expect(neonEntry.available, isTrue);
    expect(neonEntry.headroomPercent, 85);
    expect(neonEntry.model.contextTokens, 1048576);
    expect(neonEntry.model.maxOutputTokens, 65536);
    // Legacy gemini-4-argon-high attributes to gemini-4-carbon when no native
    // gemini-4-carbon row is reported.
    expect(carbonEntry.available, isTrue);
    expect(carbonEntry.headroomPercent, 90);
    expect(carbonEntry.model.contextTokens, 1048576);
    expect(both.recommended?.model.id, 'gemini-4-hydrogen');

    // A native gemini-4-carbon row takes precedence over a legacy argon row.
    final carbonAndArgon = suggestModel(
      [
        quota(const [carbon, argon])
      ],
      _now,
      catalog: kModelCatalog,
    );
    final carbonPreferred = carbonAndArgon.ranked.singleWhere(
      (entry) => entry.model.id == 'gemini-4-carbon',
    );
    expect(carbonPreferred.available, isTrue);
    expect(carbonPreferred.headroomPercent, 60);

    final onlyArgon = suggestModel(
      [
        quota(const [argon])
      ],
      _now,
      catalog: kModelCatalog,
    );
    expect(onlyArgon.recommended?.model.id, 'gemini-4-carbon');
    expect(
      onlyArgon.ranked
          .singleWhere((entry) => entry.model.id == 'gemini-4-hydrogen')
          .available,
      isFalse,
    );
  });

  test('production catalog matches the dated supported provider lineups', () {
    expect(kCatalogUpdated, '2026-12-07');
    expect(
      kModelCatalog[claudeProviderId]!.map((model) => model.id),
      [
        'claude-fable-5-2',
        'claude-opus-5-5',
        'claude-sonnet-5-5',
        'claude-haiku-5-5',
      ],
    );
    expect(
      kModelCatalog[codexProviderId]!.map((model) => model.id),
      [
        'gpt-6.1-sol',
        'gpt-6.1-terra',
        'gpt-6-luna',
        'gpt-6-astra',
      ],
    );
    expect(
      kModelCatalog[grokProviderId]!.map((model) => model.id),
      ['grok-4.7'],
    );
    expect(
      kModelCatalog[antigravityProviderId]!.map((model) => model.id),
      [
        'gemini-4-carbon',
        'gemini-4-neon',
        'gemini-4-hydrogen',
        'gemini-3.8-flash',
        'claude-opus-5-5',
        'claude-sonnet-5-5',
      ],
    );
    final opus = kModelCatalog[antigravityProviderId]!
        .firstWhere((model) => model.id == 'claude-opus-5-5');
    final sonnet = kModelCatalog[antigravityProviderId]!
        .firstWhere((model) => model.id == 'claude-sonnet-5-5');
    expect(opus.displayName, 'Claude Opus 5.5 (thinking)');
    expect(sonnet.displayName, 'Claude Sonnet 5.5 (thinking)');
    expect(opus.contextTokens, isNull);
    expect(sonnet.contextTokens, isNull);
    expect(opus.maxOutputTokens, isNull);
    expect(sonnet.maxOutputTokens, isNull);
  });

  test('Claude Fable uses the tighter shared or scoped quota gate', () {
    const catalog = {
      claudeProviderId: [
        ModelInfo(
          id: 'claude-fable-5',
          displayName: 'Claude Fable 5',
        ),
      ],
    };
    final scopedReset = _now + 24 * 3600;
    final providerReset = _now + 5 * 86400;

    final scopedTighter = buildModelRegistry(
      [
        _cloud(
          claudeProviderId,
          20,
          resetsAt: providerReset,
          modelQuotas: [
            ModelQuota(
              model: 'Fable',
              usedPercent: 30,
              resetsAt: scopedReset,
            ),
          ],
        ),
      ],
      _now,
      catalog: catalog,
    ).single;
    expect(scopedTighter.headroomPercent, 70);
    expect(scopedTighter.resetsAt, scopedReset);
    expect(scopedTighter.gatingWindow, 'daily');

    final sharedTighter = buildModelRegistry(
      [
        _cloud(
          claudeProviderId,
          90,
          resetsAt: providerReset,
          modelQuotas: [
            ModelQuota(
              model: 'Fable',
              usedPercent: 30,
              resetsAt: scopedReset,
            ),
          ],
        ),
      ],
      _now,
      catalog: catalog,
    ).single;
    expect(sharedTighter.headroomPercent, 10);
    expect(sharedTighter.resetsAt, providerReset);
    expect(sharedTighter.gatingWindow, 'weekly');
  });

  for (final provider in const [claudeProviderId, codexProviderId]) {
    for (final sample in const [
      (
        name: 'equally spent scoped pool resets later',
        sharedUsed: 100.0,
        sharedReset: _now + 3600,
        scopedUsed: 100.0,
        scopedReset: _now + 86400,
        expectedReset: _now + 86400,
        expectedWindow: 'daily',
      ),
      (
        name: 'equally spent shared pool resets later',
        sharedUsed: 100.0,
        sharedReset: _now + 86400,
        scopedUsed: 100.0,
        scopedReset: _now + 3600,
        expectedReset: _now + 86400,
        expectedWindow: 'weekly',
      ),
      (
        name: 'shared pool at the spent floor resets later',
        sharedUsed: 100 - kSpentHeadroomFloor,
        sharedReset: _now + 86400,
        scopedUsed: 100.0,
        scopedReset: _now + 3600,
        expectedReset: _now + 86400,
        expectedWindow: 'weekly',
      ),
      (
        name: 'scoped pool at the spent floor resets later',
        sharedUsed: 100.0,
        sharedReset: _now + 3600,
        scopedUsed: 100 - kSpentHeadroomFloor,
        scopedReset: _now + 86400,
        expectedReset: _now + 86400,
        expectedWindow: 'daily',
      ),
      (
        name: 'spent scoped pool has an unknown reset',
        sharedUsed: 100.0,
        sharedReset: _now + 3600,
        scopedUsed: 99.0,
        scopedReset: null,
        expectedReset: null,
        expectedWindow: 'daily',
      ),
      (
        name: 'spent shared pool has an unknown reset',
        sharedUsed: 99.0,
        sharedReset: null,
        scopedUsed: 100.0,
        scopedReset: _now + 3600,
        expectedReset: null,
        expectedWindow: 'weekly',
      ),
      (
        name: 'healthy scoped pool does not delay a spent shared pool',
        sharedUsed: 100.0,
        sharedReset: _now + 3600,
        scopedUsed: 10.0,
        scopedReset: _now + 86400,
        expectedReset: _now + 3600,
        expectedWindow: 'weekly',
      ),
      (
        name: 'healthy shared pool does not hide a spent scoped pool',
        sharedUsed: 10.0,
        sharedReset: null,
        scopedUsed: 100.0,
        scopedReset: _now + 3600,
        expectedReset: _now + 3600,
        expectedWindow: 'daily',
      ),
    ]) {
      test('$provider ${sample.name} preserves the binding reset', () {
        final model = ModelInfo(
          id: provider == claudeProviderId ? 'claude-fable-5' : 'gpt-6',
          displayName:
              provider == claudeProviderId ? 'Claude Fable 5' : 'GPT-6',
          reasoning: 'reasoning',
          tier: 'standard',
        );
        final catalog = {
          provider: [model],
        };
        final quota = _cloud(
          provider,
          sample.sharedUsed,
          plan: 'max',
          planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
          planEvidenceAsOf: _now,
          resetsAt: sample.sharedReset,
          modelQuotas: [
            ModelQuota(
              model: model.displayName!,
              usedPercent: sample.scopedUsed,
              resetsAt: sample.scopedReset,
              windowLabel: 'daily',
            ),
          ],
        );

        final entry =
            buildModelRegistry([quota], _now, catalog: catalog).single;
        expect(entry.available, isFalse);
        expect(entry.headroomPercent, 0);
        expect(entry.resetsAt, sample.expectedReset);
        expect(entry.gatingWindow, sample.expectedWindow);

        final route = decide(
          [quota],
          _now,
          context:
              providerRouteDecisionContext([quota], _now, catalog: catalog),
        ).route;
        expect(route.recommended, isNull);
        expect(route.ranked.single.resetsAt, sample.expectedReset);
        expect(route.fallback.resetsAt, sample.expectedReset);
        expect(
          route.fallback.kind,
          sample.expectedReset == null
              ? RouteFallbackKind.passthrough
              : RouteFallbackKind.soonestReset,
        );
      });
    }
  }

  test(
      'a later spent shared reset preserves the tighter measured model percent',
      () {
    final quota = _cloud(
      codexProviderId,
      99,
      resetsAt: _now + 86400,
      modelQuotas: const [
        ModelQuota(
          model: 'GPT-6',
          usedPercent: 99.5,
          resetsAt: _now + 3600,
          windowLabel: 'daily',
        ),
      ],
    );
    final entry = buildModelRegistry(
      [quota],
      _now,
      catalog: const {
        codexProviderId: [ModelInfo(id: 'gpt-6')],
      },
    ).single;
    expect(entry.available, isFalse);
    expect(entry.headroomPercent, 0.5);
    expect(entry.resetsAt, _now + 86400);
    expect(entry.gatingWindow, 'weekly');
  });

  for (final nonText in const [
    ModelInfo(
      id: 'non-text-deployment',
      textGeneration: false,
      reasoning: 'reasoning',
      tier: 'standard',
    ),
    ModelInfo(
      id: 'embedding-deployment',
      embedding: true,
      reasoning: 'reasoning',
      tier: 'standard',
    ),
  ]) {
    test('${nonText.id} cannot satisfy a provider generation gate', () {
      final quota = _cloud(codexProviderId, 10);
      final catalog = {
        codexProviderId: [nonText],
      };

      expect(buildModelRegistry([quota], _now, catalog: catalog), hasLength(1));
      expect(suggestModel([quota], _now, catalog: catalog).recommended, isNull);
      final route = decide(
        [quota],
        _now,
        context: providerRouteDecisionContext([quota], _now, catalog: catalog),
      ).route;
      expect(route.recommended, isNull);
      expect(route.ranked.single.capabilityLimited, isTrue);
      expect(route.fallback.kind, RouteFallbackKind.passthrough);

      final withTextSibling = {
        codexProviderId: [
          nonText,
          const ModelInfo(
            id: 'text-deployment',
            textGeneration: true,
            reasoning: 'reasoning',
            tier: 'standard',
          ),
        ],
      };
      final siblingRoute = decide(
        [quota],
        _now,
        context: providerRouteDecisionContext(
          [quota],
          _now,
          catalog: withTextSibling,
        ),
      ).route;
      expect(siblingRoute.recommended?.provider, codexProviderId);
      expect(siblingRoute.ranked.single.capabilityLimited, isFalse);
    });
  }

  test('Claude Fable reset never synthesizes full scoped headroom', () {
    const catalog = {
      claudeProviderId: [
        ModelInfo(id: 'claude-fable-5', displayName: 'Claude Fable 5'),
        ModelInfo(id: 'claude-opus-4-8', displayName: 'Claude Opus 4.8'),
      ],
    };
    final claude = _cloud(
      claudeProviderId,
      30,
      plan: 'max',
      planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
      planEvidenceAsOf: _now,
      resetsAt: _now + 5 * 86400,
      modelQuotas: const [
        ModelQuota(
          model: 'Fable',
          usedPercent: 51,
          resetsAt: _now,
        ),
      ],
    );
    final reg = buildModelRegistry([claude], _now, catalog: catalog);

    final fable =
        reg.singleWhere((entry) => entry.model.id == 'claude-fable-5');
    final opus =
        reg.singleWhere((entry) => entry.model.id == 'claude-opus-4-8');
    expect(fable.headroomPercent, 49);
    expect(fable.available, isFalse);
    expect(opus.headroomPercent, 70);
    expect(opus.available, isTrue);

    final suggestion = suggestModel([claude], _now, catalog: catalog);
    expect(suggestion.recommended?.model.id, 'claude-opus-4-8');
    final rankedFable = suggestion.ranked
        .singleWhere((entry) => entry.model.id == 'claude-fable-5');
    expect(rankedFable.headroomPercent, 49);
    expect(rankedFable.available, isFalse);
  });

  test('Claude legacy family labels match only their scoped catalog model', () {
    final reg = buildModelRegistry(
      [
        _cloud(
          claudeProviderId,
          20,
          resetsAt: _now + 5 * 86400,
          modelQuotas: const [
            ModelQuota(model: 'Opus', usedPercent: 50),
          ],
        ),
      ],
      _now,
      catalog: const {
        claudeProviderId: [
          ModelInfo(id: 'claude-opus-4-8', displayName: 'Claude Opus 4.8'),
          ModelInfo(
            id: 'claude-sonnet-5',
            displayName: 'Claude Sonnet 5',
          ),
        ],
      },
    );

    final opus = reg.firstWhere((entry) => entry.model.id == 'claude-opus-4-8');
    final sonnet = reg.firstWhere(
      (entry) => entry.model.id == 'claude-sonnet-5',
    );
    expect(opus.headroomPercent, 50);
    expect(opus.available, isTrue);
    expect(sonnet.headroomPercent, 80);
    expect(sonnet.gatingWindow, 'weekly');
    expect(sonnet.available, isTrue);
  });

  test('model capability gates separate known capability from available budget',
      () {
    final gates = modelCapabilityGates(
      [
        _cloud(
          'antigravity',
          10,
          modelQuotas: [
            ModelQuota(
              model: 'gemini',
              usedPercent: 100,
              resetsAt: _now + 3600,
            ),
            ModelQuota(model: 'Gemini 3 Flash', usedPercent: 0),
          ],
        ),
        _cloud('claude', 40),
      ],
      _now,
      catalog: const {
        'antigravity': [
          ModelInfo(
            id: 'gemini-3.1-pro',
            displayName: 'Gemini 3.1 Pro',
            reasoning: 'reasoning',
            tier: 'flagship',
          ),
          ModelInfo(
            id: 'gemini-3-flash',
            displayName: 'Gemini 3 Flash',
            tier: 'standard',
          ),
        ],
        'claude': [
          ModelInfo(
            id: 'claude-opus',
            displayName: 'Claude Opus',
            reasoning: 'reasoning',
            tier: 'flagship',
          ),
        ],
      },
    );

    final antigravityKey = quotaIdentityKey('antigravity', 'a');
    final claudeKey = quotaIdentityKey('claude', 'a');
    expect(gates.knownQuotaKeys, containsAll([antigravityKey, claudeKey]));
    expect(gates.availableQuotaKeys, contains(claudeKey));
    expect(gates.availableQuotaKeys, isNot(contains(antigravityKey)));
    expect(gates.budgetResetByQuotaKey[antigravityKey], _now + 3600);
  });

  test('entries keep capture provenance without changing JSON shape', () {
    final reg = buildModelRegistry(
      [_cloud('claude', 20, stale: true, perMachine: true)],
      _now,
      catalog: {
        'claude': [
          const ModelInfo(id: 'claude-opus', contextTokens: 200000),
        ],
      },
    );

    final e = reg.single;
    expect(e.stale, isTrue);
    expect(e.available, isFalse);
    expect(e.headroomPercent, 80);
    expect(e.asOf, _now);
    expect(e.perMachine, isTrue);
    expect(e.toJson().containsKey('as_of'), isFalse);
    expect(e.toJson().containsKey('per_machine'), isFalse);
  });

  test('Claude catalog backs Fable only with live scoped quota evidence', () {
    final withScopedQuota = buildModelRegistry(
      [
        _cloud(
          claudeProviderId,
          20,
          plan: 'max',
          planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
          planEvidenceAsOf: _now,
          modelQuotas: const [
            ModelQuota(model: 'Fable', usedPercent: 25),
          ],
        ),
      ],
      _now,
      catalog: kModelCatalog,
    );
    final fable = withScopedQuota.singleWhere(
      (entry) => entry.model.id == 'claude-fable-5-2',
    );
    expect(fable.model.displayName, 'Claude Fable 5.2');
    expect(fable.model.contextTokens, 1000000);
    expect(fable.model.maxOutputTokens, 128000);
    expect(fable.model.toJson().containsKey('quota_included_until'), isFalse);
    expect(fable.quotaBacked, isTrue);
    expect(fable.available, isTrue);
    expect(fable.headroomPercent, 75);

    final withoutScopedQuota = buildModelRegistry(
      [_cloud(claudeProviderId, 20)],
      _now,
      catalog: kModelCatalog,
      requirements: const ModelRequirements(
        budgetPolicy: ModelBudgetPolicy.quota,
      ),
    );
    expect(
      withoutScopedQuota.map((entry) => entry.model.id),
      isNot(contains('claude-fable-5-2')),
    );
    expect(
      withoutScopedQuota.map((entry) => entry.model.id),
      contains('claude-sonnet-5-5'),
    );

    final fableWithoutEvidence = buildModelRegistry(
      [_cloud(claudeProviderId, 20)],
      _now,
      catalog: kModelCatalog,
    ).singleWhere((entry) => entry.model.id == 'claude-fable-5-2');
    expect(fableWithoutEvidence.quotaBacked, isFalse);
    expect(fableWithoutEvidence.available, isFalse);
    expect(fableWithoutEvidence.headroomPercent, isNull);
  });

  test('Fable quota budget requires current provider plan evidence', () {
    const scoped = [
      ModelQuota(model: 'Fable', usedPercent: 25, windowLabel: 'weekly'),
    ];
    const cases = <String?, bool>{
      'max': true,
      ' MAX ': false,
      'team_premium': true,
      'Team Premium': true,
      'pro': false,
      'team_standard': false,
      'team': false,
      'enterprise': false,
      'm.a.x': false,
      'ma\u0000x': false,
      '': false,
      null: false,
    };

    for (final entry in cases.entries) {
      final allBudgets = buildModelRegistry(
        [
          _cloud(
            claudeProviderId,
            20,
            plan: entry.key,
            planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
            planEvidenceAsOf: _now,
            modelQuotas: scoped,
          ),
        ],
        _now,
        catalog: kModelCatalog,
      );
      final fable = allBudgets.singleWhere(
        (candidate) => candidate.model.id == 'claude-fable-5-2',
      );
      expect(
        fable.quotaBacked,
        entry.value,
        reason: 'plan ${entry.key} must have explicit included-quota evidence',
      );
      expect(fable.available, isTrue);
      expect(fable.headroomPercent, 75);

      final quotaBudget = buildModelRegistry(
        [
          _cloud(
            claudeProviderId,
            20,
            plan: entry.key,
            planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
            planEvidenceAsOf: _now,
            modelQuotas: scoped,
          ),
        ],
        _now,
        catalog: kModelCatalog,
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.quota,
        ),
      );
      expect(
        quotaBudget.any(
          (candidate) => candidate.model.id == 'claude-fable-5-2',
        ),
        entry.value,
      );
    }

    for (final source in const <ProviderPlanEvidenceSource?>[
      null,
      ProviderPlanEvidenceSource.hostCredential,
    ]) {
      final fable = buildModelRegistry(
        [
          _cloud(
            claudeProviderId,
            20,
            plan: 'max',
            planEvidenceSource: source,
            planEvidenceAsOf: source == null ? null : _now,
            modelQuotas: scoped,
          ),
        ],
        _now,
        catalog: kModelCatalog,
      ).singleWhere(
        (candidate) => candidate.model.id == 'claude-fable-5-2',
      );
      expect(fable.available, isTrue);
      expect(fable.quotaBacked, isFalse);
    }

    final mismatchedCapture = buildModelRegistry(
      [
        _cloud(
          claudeProviderId,
          20,
          plan: 'max',
          planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
          planEvidenceAsOf: _now - 1,
          modelQuotas: scoped,
        ),
      ],
      _now,
      catalog: kModelCatalog,
    ).singleWhere((candidate) => candidate.model.id == 'claude-fable-5-2');
    expect(mismatchedCapture.quotaBacked, isFalse);
  });

  test('Fable quota budget cannot activate before the policy boundary', () {
    const before = kClaudeFableIncludedQuotaEffectiveAt - 1;
    const scoped = [
      ModelQuota(model: 'Fable', usedPercent: 25, windowLabel: 'weekly'),
    ];
    final allBudgets = buildModelRegistry(
      [
        _cloud(
          claudeProviderId,
          20,
          plan: 'max',
          planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
          planEvidenceAsOf: before,
          asOf: before,
          modelQuotas: scoped,
        ),
      ],
      before,
      catalog: kModelCatalog,
    );
    final fable = allBudgets.singleWhere(
      (candidate) => candidate.model.id == 'claude-fable-5-2',
    );
    expect(fable.available, isTrue);
    expect(fable.quotaBacked, isFalse);

    final safeBudget = buildModelRegistry(
      [
        _cloud(
          claudeProviderId,
          20,
          plan: 'max',
          planEvidenceSource: ProviderPlanEvidenceSource.providerMetadata,
          planEvidenceAsOf: before,
          asOf: before,
          modelQuotas: scoped,
        ),
      ],
      before,
      catalog: kModelCatalog,
      requirements: const ModelRequirements(
        budgetPolicy: ModelBudgetPolicy.quota,
      ),
    );
    expect(
      safeBudget.any(
        (candidate) => candidate.model.id == 'claude-fable-5-2',
      ),
      isFalse,
    );
  });

  test('default model suggestion cannot select credit-backed Fable', () {
    const fableOnly = {
      claudeProviderId: [
        ModelInfo(id: 'claude-fable-5', displayName: 'Claude Fable 5'),
      ],
    };
    final pro = _cloud(
      claudeProviderId,
      20,
      plan: 'pro',
      modelQuotas: const [
        ModelQuota(model: 'Fable', usedPercent: 25, windowLabel: 'weekly'),
      ],
    );

    final safeDefault = suggestModel([pro], _now, catalog: fableOnly);
    expect(safeDefault.budgetPolicy, ModelBudgetPolicy.quota);
    expect(safeDefault.recommended, isNull);
    expect(safeDefault.ranked, isEmpty);

    final explicitAny = suggestModel(
      [pro],
      _now,
      catalog: fableOnly,
      requirements: const ModelRequirements(
        budgetPolicy: ModelBudgetPolicy.any,
      ),
    );
    expect(explicitAny.recommended?.model.id, 'claude-fable-5');
    expect(explicitAny.recommended?.quotaBacked, isFalse);
    expect(explicitAny.reason, contains('included quota is not proven'));
    expect(explicitAny.toJson(_now)['budget_policy'], 'any');
  });

  test('local models come from the snapshot, no catalog needed', () {
    final reg = buildModelRegistry(
      [
        _local('ollama', const [
          ModelInfo(id: 'llama3:8b', local: true, loaded: true),
        ]),
      ],
      _now,
    );
    expect(reg, hasLength(1));
    expect(reg.first.local, isTrue);
    expect(reg.first.headroomPercent, isNull);
    expect(reg.first.available, isTrue);
  });

  test('available cloud leads, local is the tail fallback', () {
    final reg = buildModelRegistry(
      [
        _cloud('codex', 10), // 90% free
        _cloud('claude', 95), // 5% free, still available
        _local('ollama', const [ModelInfo(id: 'm', local: true)]),
      ],
      _now,
      catalog: {
        'codex': [const ModelInfo(id: 'codex-x')],
        'claude': [const ModelInfo(id: 'claude-x')],
      },
    );
    expect(reg.map((e) => e.model.id).toList(), ['codex-x', 'claude-x', 'm']);
  });

  test('a spent cloud model sorts below an available local fallback', () {
    final reg = buildModelRegistry(
      [
        _cloud('claude', 100), // spent
        _local('ollama', const [ModelInfo(id: 'local-m', local: true)]),
      ],
      _now,
      catalog: {
        'claude': [const ModelInfo(id: 'claude-x')],
      },
    );
    expect(reg.first.model.id, 'local-m'); // available beats spent
    expect(reg.last.available, isFalse);
  });

  test('a stale cloud model sorts below an available local fallback', () {
    final reg = buildModelRegistry(
      [
        _cloud('claude', 20, stale: true),
        _local('ollama', const [ModelInfo(id: 'local-m', local: true)]),
      ],
      _now,
      catalog: {
        'claude': [const ModelInfo(id: 'claude-x')],
      },
    );
    expect(reg.first.model.id, 'local-m');
    expect(reg.last.model.id, 'claude-x');
    expect(reg.last.available, isFalse);
    expect(reg.last.headroomPercent, 80);
  });

  test('loaded local models sort ahead of cold local models', () {
    final reg = buildModelRegistry(
      [
        _local('ollama', const [
          ModelInfo(id: 'z-cold', local: true),
          ModelInfo(id: 'a-loaded', local: true, loaded: true),
        ]),
      ],
      _now,
    );
    expect(reg.map((e) => e.model.id).toList(), ['a-loaded', 'z-cold']);
    expect(reg.first.toJson()['local_readiness'], 'loaded');
    expect(reg.last.toJson()['local_readiness'], 'cold');
  });

  test('unknown load state preserves inventory without context or fit claims',
      () {
    const gib = 1024 * 1024 * 1024;
    final quota = _local(
      'ollama',
      const [
        ModelInfo(
          id: 'inventory-only',
          local: true,
          loadedStateKnown: false,
          contextTokens: 131072,
          sizeBytes: 4 * gib,
        ),
      ],
      hardware: const LocalHardwareInfo(
        asOf: _now,
        systemMemoryTotalBytes: 16 * gib,
        systemMemoryAvailableBytes: 12 * gib,
      ),
    );
    final entry = buildModelRegistry([quota], _now).single;
    expect(entry.available, isTrue);
    expect(entry.model.contextTokens, 131072,
        reason: 'declared context remains inspectable');
    expect(entry.localReadiness, isNull);
    expect(entry.toJson(), isNot(contains('local_readiness')));
    expect(entry.hardwareFit!.status, LocalHardwareFitStatus.unknown);
    expect(entry.hardwareFit!.basis, 'load_state_unreported');
    expect(entry.hardwareFit!.estimatedMemoryBytes, isNull);

    final suggestion = suggestModel([quota], _now);
    expect(suggestion.recommended?.model.id, 'inventory-only');
    expect(suggestion.reason, contains('load state is unknown'));
    expect(suggestion.reason, contains('running context unverified'));
    expect(suggestion.reason, contains('runtime load state is unavailable'));
    expect(suggestion.reason, isNot(contains('cold start')));
    const requirements = ModelRequirements(minContextTokens: 65536);
    expect(
        buildModelRegistry([quota], _now, requirements: requirements), isEmpty);
    expect(suggestModel([quota], _now, requirements: requirements).recommended,
        isNull);
  });

  test('known cold capacity and observed running context retain their gates',
      () {
    final quota = _local('ollama', const [
      ModelInfo(id: 'known-cold', contextTokens: 131072),
      ModelInfo(
        id: 'known-loaded',
        local: true,
        loaded: true,
        contextTokens: 8192,
      ),
    ]);
    final matching = buildModelRegistry(
      [quota],
      _now,
      requirements: const ModelRequirements(minContextTokens: 65536),
    );
    expect(matching.map((entry) => entry.model.id), ['known-cold']);
    expect(matching.single.localReadiness, 'cold');
    expect(matching.single.toJson()['local'], isTrue);
    expect(matching.single.toJson()['loaded_state_known'], isTrue,
        reason: 'provider-kind local entries preserve trusted load evidence');
    final suggestion = suggestModel(
      [quota],
      _now,
      requirements: const ModelRequirements(minContextTokens: 65536),
    );
    expect(suggestion.recommended?.model.id, 'known-cold');
    expect(suggestion.reason, contains('128K max context'));
  });

  test('cold local models sort by passive hardware fit', () {
    const gib = 1024 * 1024 * 1024;
    final reg = buildModelRegistry(
      [
        _local(
          'ollama',
          const [
            ModelInfo(
              id: 'a-constrained',
              local: true,
              sizeBytes: 14 * gib,
            ),
            ModelInfo(id: 'm-unknown', local: true),
            ModelInfo(
              id: 'z-comfortable',
              local: true,
              sizeBytes: 4 * gib,
            ),
          ],
          hardware: const LocalHardwareInfo(
            asOf: _now,
            systemMemoryTotalBytes: 16 * gib,
            systemMemoryAvailableBytes: 12 * gib,
          ),
        ),
      ],
      _now,
    );

    expect(reg.map((e) => e.model.id), [
      'z-comfortable',
      'm-unknown',
      'a-constrained',
    ]);
    expect(reg[0].toJson()['hardware_fit'], 'comfortable');
    expect(reg[1].toJson()['hardware_fit'], 'unknown');
    expect(reg[2].toJson()['hardware_fit'], 'constrained');
  });

  test('hardware fit chooses the strongest observed memory pool', () {
    const gib = 1024 * 1024 * 1024;
    const model = ModelInfo(
      id: 'local-model',
      local: true,
      sizeBytes: 4 * gib,
    );
    const hardware = LocalHardwareInfo(
      asOf: _now,
      systemMemoryTotalBytes: 32 * gib,
      systemMemoryAvailableBytes: 4 * gib,
      gpuMemoryTotalBytes: 12 * gib,
      gpuMemoryAvailableBytes: 10 * gib,
      gpuCount: 1,
    );

    final fit = localModelHardwareFit(model, hardware);
    final json = fit.toJson();

    expect(fit.status, LocalHardwareFitStatus.comfortable);
    expect(fit.basis, 'gpu_memory');
    expect(fit.estimateBasis, 'size_only');
    expect(fit.estimatedMemoryBytes, 5 * gib);
    expect(json['hardware_fit_estimate_basis'], 'size_only');
    expect(json['fit_available_bytes'], 10 * gib);
    expect(json['fit_total_bytes'], 12 * gib);
    expect(json['hardware_observed_at'], _now);
  });

  test('hardware fit accounts for KV cache at required context (#268)', () {
    const gib = 1024 * 1024 * 1024;
    // Qwen3-8B Q4_K_M: 5,027,783,488 bytes, 36 layers, 8 KV heads, head_dim 128
    // -> 147,456 bytes/token at F16 (~4.5 GiB at 32K -> ~9.2 GiB total).
    const qwen3 = ModelInfo(
      id: 'qwen3:8b',
      local: true,
      contextTokens: 40960,
      sizeBytes: 5027783488,
      kvBytesPerToken: 147456,
    );
    const gpu8 = LocalHardwareInfo(
      asOf: _now,
      gpuMemoryTotalBytes: 8 * gib,
      gpuMemoryAvailableBytes: (7.5 * gib) ~/ 1,
      gpuCount: 1,
    );

    final fit32k = localModelHardwareFit(
      qwen3,
      gpu8,
      requiredContext: 32768,
    );
    expect(fit32k.status, LocalHardwareFitStatus.constrained);
    expect(fit32k.basis, 'gpu_memory');
    expect(fit32k.estimateBasis, 'weights_and_kv_cache');
    expect(fit32k.contextTokens, 32768);
    expect(fit32k.estimatedMemoryBytes! / gib, closeTo(9.245, 0.05));
    expect(
        fit32k.toJson()['hardware_fit_estimate_basis'], 'weights_and_kv_cache');
    expect(fit32k.toJson()['hardware_fit_context_tokens'], 32768);

    // Without KV architecture metadata, keeps the size-only estimate and marks
    // the basis context-blind.
    const unknownArch = ModelInfo(
      id: 'qwen3:8b-no-arch',
      local: true,
      contextTokens: 40960,
      sizeBytes: 5027783488,
    );
    final fitSizeOnly = localModelHardwareFit(
      unknownArch,
      gpu8,
      requiredContext: 32768,
    );
    expect(fitSizeOnly.status, LocalHardwareFitStatus.comfortable);
    expect(fitSizeOnly.estimateBasis, 'size_only');
    expect(fitSizeOnly.contextTokens, isNull);
    expect(fitSizeOnly.estimatedMemoryBytes! / gib, closeTo(5.85, 0.05));
    expect(fitSizeOnly.toJson()['hardware_fit_estimate_basis'], 'size_only');

    // ModelInfo round-trips kv_bytes_per_token cleanly through JSON.
    final roundTripped = ModelInfo.fromJson(qwen3.toJson());
    expect(roundTripped.kvBytesPerToken, 147456);
  });

  test('hardware fit distinguishes tight, constrained, unknown, and loaded',
      () {
    const gib = 1024 * 1024 * 1024;
    const hardware = LocalHardwareInfo(
      asOf: _now,
      systemMemoryTotalBytes: 16 * gib,
      systemMemoryAvailableBytes: 8 * gib,
    );

    expect(
      localModelHardwareFit(
        const ModelInfo(id: 'tight', local: true, sizeBytes: 10 * gib),
        hardware,
      ).status,
      LocalHardwareFitStatus.tight,
    );
    expect(
      localModelHardwareFit(
        const ModelInfo(id: 'large', local: true, sizeBytes: 14 * gib),
        hardware,
      ).status,
      LocalHardwareFitStatus.constrained,
    );
    expect(
      localModelHardwareFit(
        const ModelInfo(id: 'unknown', local: true),
        hardware,
      ).status,
      LocalHardwareFitStatus.unknown,
    );
    expect(
      localModelHardwareFit(
        const ModelInfo(id: 'loaded', local: true, loaded: true),
        null,
      ).status,
      LocalHardwareFitStatus.loaded,
    );
  });

  test('on-device local entries sort ahead of cloud-offloaded daemon entries',
      () {
    final reg = buildModelRegistry(
      [
        _local('ollama', const [
          ModelInfo(
            id: 'a-cloud',
            local: true,
            cloudOffloaded: true,
          ),
          ModelInfo(id: 'z-on-device', local: true),
        ]),
      ],
      _now,
    );

    expect(reg.map((e) => e.model.id), ['z-on-device', 'a-cloud']);
    expect(reg.first.hardwareFit?.status, LocalHardwareFitStatus.unknown);
    expect(reg.last.hardwareFit, isNull);
  });

  test('any budget still exposes a cloud-only daemon model explicitly', () {
    final reg = buildModelRegistry(
      [
        _local('ollama', const [
          ModelInfo(
            id: 'qwen:480b-cloud',
            local: true,
            cloudOffloaded: true,
          ),
        ]),
      ],
      _now,
      requirements: const ModelRequirements(
        budgetPolicy: ModelBudgetPolicy.any,
      ),
    );

    expect(reg, hasLength(1));
    expect(reg.single.model.id, 'qwen:480b-cloud');
    expect(reg.single.model.cloudOffloaded, isTrue);
    expect(reg.single.available, isTrue);
  });

  test('a cloud provider absent from the catalog contributes no models', () {
    final reg = buildModelRegistry([_cloud('grok', 30)], _now);
    expect(reg, isEmpty);
  });

  test('a status-only cloud provider contributes no routable models', () {
    final reg = buildModelRegistry(
      [
        ProviderQuota(
          provider: 'nvidia',
          displayName: 'NVIDIA NIM',
          account: 'default',
          asOf: _now,
          status: 'free trial available; balance unknown',
          windows: const [],
        ),
      ],
      _now,
      catalog: {
        'nvidia': [const ModelInfo(id: 'nvidia-test-model')],
      },
    );
    expect(reg, isEmpty);
  });

  group('requirement filtering', () {
    final providers = [_cloud('claude', 20)];
    const catalog = {
      'claude': [
        ModelInfo(
          id: 'opus',
          contextTokens: 200000,
          tools: true,
          vision: true,
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
            id: 'haiku', contextTokens: 200000, tools: true, tier: 'light'),
        ModelInfo(
          id: 'sonnet',
          contextTokens: 200000,
          tools: true,
          reasoning: 'reasoning',
          tier: 'standard',
        ),
      ],
    };

    List<String> ids(ModelRequirements r) => buildModelRegistry(
          providers,
          _now,
          catalog: catalog,
          requirements: r,
        ).map((e) => e.model.id).toList();

    test('no requirements returns everything', () {
      expect(
          ids(const ModelRequirements()).toSet(), {'opus', 'haiku', 'sonnet'});
    });

    test('require-reasoning keeps only reasoning models', () {
      expect(ids(const ModelRequirements(requireReasoning: true)),
          ['opus', 'sonnet']);
    });

    test('require-vision filters by declared capability', () {
      expect(ids(const ModelRequirements(requireVision: true)), ['opus']);
    });

    test('a tier floor excludes lighter tiers', () {
      expect(ids(const ModelRequirements(tierFloor: 'flagship')), ['opus']);
    });

    test('a tier ceiling excludes heavier tiers', () {
      expect(ids(const ModelRequirements(tierCeiling: 'light')), ['haiku']);
    });

    test('min-context excludes models below the requirement', () {
      expect(ids(const ModelRequirements(minContextTokens: 500000)), isEmpty);
      expect(ids(const ModelRequirements(minContextTokens: 100000)).toSet(),
          {'opus', 'haiku', 'sonnet'});
    });

    test('a local budget keeps only local-runtime models', () {
      final reg = buildModelRegistry(
        [
          _cloud('claude', 20),
          _local('ollama', const [ModelInfo(id: 'local-m', local: true)]),
        ],
        _now,
        catalog: catalog,
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.local,
        ),
      );
      expect(reg.map((e) => e.model.id).toList(), ['local-m']);
    });

    test('a local budget excludes a cloud-offloaded local model', () {
      // An Ollama `-cloud` model is reachable via the local daemon but runs in
      // the provider cloud, so a local-only budget must drop it while keeping
      // the on-device model.
      final reg = buildModelRegistry(
        [
          _local('ollama', const [
            ModelInfo(id: 'on-device', local: true),
            ModelInfo(id: 'qwen:480b-cloud', local: true, cloudOffloaded: true),
          ]),
        ],
        _now,
        catalog: catalog,
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.local,
        ),
      );
      expect(reg.map((e) => e.model.id).toList(), ['on-device']);
    });

    test('a quota budget also excludes a cloud-offloaded local model', () {
      // budget=quota admits on-device local plus measured quota plans; a
      // cloud-offloaded local model is neither, so it must not slip through.
      final reg = buildModelRegistry(
        [
          _local('ollama', const [
            ModelInfo(id: 'on-device', local: true),
            ModelInfo(id: 'qwen:480b-cloud', local: true, cloudOffloaded: true),
          ]),
        ],
        _now,
        catalog: catalog,
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.quota,
        ),
      );
      expect(reg.map((e) => e.model.id).toList(), ['on-device']);
    });

    test('a quota budget rejects self-reported manual cloud quotas', () {
      final reg = buildModelRegistry(
        [
          _cloud('claude', 20, source: providerQuotaManualSource),
          _cloud('grok', 0),
          _cloud('codex', 30),
          _local('ollama', const [ModelInfo(id: 'local-m', local: true)]),
        ],
        _now,
        catalog: {
          ...catalog,
          'codex': [const ModelInfo(id: 'codex-x')],
          'grok': [const ModelInfo(id: 'grok-x')],
        },
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.quota,
        ),
      );
      expect(
        reg.map((e) => e.model.id).toList(),
        ['grok-x', 'codex-x', 'local-m'],
      );
    });

    test('a quota budget rejects credit-pool providers even when cataloged',
        () {
      // Cursor meters a monthly credit pool, not an included-quota plan. If a
      // future catalog update lists its models, --budget=quota must still
      // reject them; only kQuotaPlanProviders can be quota-backed.
      final reg = buildModelRegistry(
        [
          _cloud('cursor', 40),
          _cloud('codex', 30),
        ],
        _now,
        catalog: {
          ...catalog,
          'cursor': [const ModelInfo(id: 'composer-x')],
          'codex': [const ModelInfo(id: 'codex-x')],
        },
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.quota,
        ),
      );
      expect(reg.map((e) => e.model.id).toList(), ['codex-x']);

      // Without the budget cap the cursor model is listed, but never marked
      // quota-backed.
      final unfiltered = buildModelRegistry(
        [_cloud('cursor', 40)],
        _now,
        catalog: {
          'cursor': [const ModelInfo(id: 'composer-x')],
        },
      );
      expect(unfiltered.single.quotaBacked, isFalse);
    });

    test('the hard task profile requires reasoning', () {
      expect(ids(taskProfile('hard')).toSet(), {'opus', 'sonnet'});
    });

    test('the simple task profile caps the tier', () {
      expect(ids(taskProfile('simple')).toSet(), {'haiku', 'sonnet'});
    });

    test('the standard task profile keeps standard-tier models', () {
      expect(ids(taskProfile('standard')), ['sonnet']);
    });

    test('merge overlays explicit flags on a task profile', () {
      final merged = taskProfile('simple')
          .merge(const ModelRequirements(requireTools: true));
      expect(merged.tierCeiling, 'standard');
      expect(merged.requireTools, isTrue);
    });

    test('an unknown task label adds no constraints', () {
      expect(taskProfile('banana').isEmpty, isTrue);
    });
  });

  group('suggestModel', () {
    final providers = [
      _cloud('claude', 20), // 80% free, available
      _local('ollama', const [ModelInfo(id: 'qwen', local: true)]),
    ];
    const catalog = {
      'claude': [
        ModelInfo(
          id: 'opus',
          contextTokens: 200000,
          tools: true,
          reasoning: 'reasoning',
          tier: 'flagship',
        ),
        ModelInfo(
            id: 'haiku', contextTokens: 200000, tools: true, tier: 'light'),
      ],
    };
    ModelSuggestion sg(ModelRequirements r) =>
        suggestModel(providers, _now, catalog: catalog, requirements: r);

    test('a simple task prefers the local-runtime model', () {
      final s = sg(taskProfile('simple'));
      expect(s.recommended?.local, isTrue);
      expect(s.recommended?.model.id, 'qwen');
    });

    test('a hard task escalates past local to the qualifying cloud model', () {
      final s = sg(taskProfile('hard')); // reasoning + tier >= standard
      expect(s.recommended?.local, isFalse);
      expect(s.recommended?.model.id, 'opus'); // only opus declares reasoning
    });

    test('a hard task skips an exhausted capable per-model pool', () {
      final s = suggestModel(
        [
          _cloud(
            'antigravity',
            10,
            modelQuotas: const [
              ModelQuota(model: 'gemini', usedPercent: 100),
              ModelQuota(model: 'Gemini 3 Flash', usedPercent: 0),
            ],
          ),
          _cloud('claude', 40),
        ],
        _now,
        catalog: {
          ...catalog,
          'antigravity': const [
            ModelInfo(
              id: 'gemini-3.1-pro',
              displayName: 'Gemini 3.1 Pro',
              reasoning: 'reasoning',
              tier: 'flagship',
            ),
            ModelInfo(
              id: 'gemini-3-flash',
              displayName: 'Gemini 3 Flash',
              tier: 'standard',
            ),
          ],
        },
        requirements: taskProfile('hard'),
      );

      expect(s.recommended?.provider, 'claude');
      expect(s.recommended?.model.id, 'opus');
      final antigravity = s.ranked.firstWhere(
        (entry) => entry.provider == 'antigravity',
      );
      expect(antigravity.model.id, 'gemini-3.1-pro');
      expect(antigravity.available, isFalse);
      expect(antigravity.headroomPercent, 0);
    });

    test('the lightest cloud tier wins when several qualify', () {
      final s = sg(const ModelRequirements(requireTools: true));
      expect(s.recommended?.model.id, 'haiku'); // light beats flagship
    });

    test('a loaded local model beats a cold local model', () {
      final s = suggestModel(
        [
          _local('ollama', const [
            ModelInfo(id: 'z-cold', local: true),
            ModelInfo(
              id: 'a-loaded',
              local: true,
              loaded: true,
              contextTokens: 32768,
              vramBytes: 4 * 1024 * 1024 * 1024,
              quant: 'Q4_K_M',
            ),
          ]),
        ],
        _now,
      );
      expect(s.recommended?.model.id, 'a-loaded');
      expect(s.reason, contains('loaded and ready now'));
      expect(s.reason, contains('4.0 GB GPU resident'));
      expect(s.reason, contains('32K running context'));
      expect(s.reason, contains('Q4_K_M'));
    });

    test('a cold local model recommendation includes installed size evidence',
        () {
      final s = suggestModel(
        [
          _local('ollama', const [
            ModelInfo(
              id: 'cold-local',
              local: true,
              sizeBytes: 5 * 1024 * 1024 * 1024,
            ),
          ]),
        ],
        _now,
      );
      expect(s.recommended?.model.id, 'cold-local');
      expect(s.reason, contains('cold start may be required'));
      expect(s.reason, contains('5.0 GB on disk'));
      expect(s.reason, contains('hardware fit is unknown'));
    });

    test('a cold local recommendation explains its hardware-fit evidence', () {
      const gib = 1024 * 1024 * 1024;
      final s = suggestModel(
        [
          _local(
            'ollama',
            const [
              ModelInfo(
                id: 'fit-local',
                local: true,
                sizeBytes: 4 * gib,
              ),
            ],
            hardware: const LocalHardwareInfo(
              asOf: _now,
              gpuMemoryTotalBytes: 12 * gib,
              gpuMemoryAvailableBytes: 10 * gib,
              gpuCount: 1,
            ),
          ),
        ],
        _now,
      );
      final json = s.toJson(_now);

      expect(s.recommended?.model.id, 'fit-local');
      expect(s.reason, contains('comfortable metadata-only hardware fit'));
      expect(s.reason, contains('5.0 GB estimated'));
      expect(s.reason, contains('10.0 GB available of 12.0 GB GPU memory'));
      expect(json['recommended']['hardware_fit'], 'comfortable');
      expect(json['recommended']['hardware_fit_basis'], 'gpu_memory');
      expect(json['recommended']['estimated_memory_bytes'], 5 * gib);
    });

    test('no model with budget yields a null pick and a reason', () {
      final s = suggestModel(
        [_cloud('claude', 100)], // spent
        _now,
        catalog: catalog,
        requirements: const ModelRequirements(requireReasoning: true),
      );
      expect(s.recommended, isNull);
      expect(s.reason, isNotEmpty);
    });

    test('provider drift remains visible on unavailable model candidates', () {
      final drifted = _cloud('claude', 20).withProviderDrift(
        'weekly reset moved earlier',
        _now + 30,
      );
      final s = suggestModel(
        [drifted],
        _now + 60,
        catalog: catalog,
        requirements: const ModelRequirements(requireReasoning: true),
      );
      final candidate = s.ranked.single;
      final json = candidate.toJson();

      expect(s.recommended, isNull);
      expect(s.reason, contains('provider drift'));
      expect(s.reason, contains('quotabot verify'));
      expect(candidate.available, isFalse);
      expect(candidate.stale, isTrue);
      expect(candidate.driftReason, 'weekly reset moved earlier');
      expect(candidate.driftObservedAt, _now + 30);
      expect(json['drift_reason'], 'weekly reset moved earlier');
      expect(json['drift_observed_at'], _now + 30);
    });

    test('legacy drift quarantine explains the missing model budget', () {
      final legacy = _cloud('claude', 20)
          .withSuspect('legacy drift concern')
          .asProviderDriftQuarantine(
            'unresolved legacy provider drift: legacy drift concern',
            _now + 30,
          );
      final suggestion = suggestModel(
        [legacy],
        _now + 60,
        catalog: catalog,
        requirements: const ModelRequirements(requireReasoning: true),
      );

      expect(suggestion.recommended, isNull);
      expect(suggestion.ranked, isEmpty);
      expect(suggestion.reason, contains('Provider drift'));
      expect(suggestion.reason, contains('no trusted model-budget evidence'));
      expect(suggestion.reason, contains('quotabot verify'));
    });

    test('the model suggestion JSON names the active budget policy', () {
      final s = suggestModel(
        providers,
        _now,
        catalog: catalog,
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.local,
        ),
      );
      expect(s.toJson(_now)['budget_policy'], 'local');
    });

    test('expiring included quota can beat local when explicitly requested',
        () {
      final reset = _now + 10 * 3600;
      final cloud = _cloud('claude', 10, resetsAt: reset);
      final local =
          _local('ollama', const [ModelInfo(id: 'qwen', local: true)]);
      final signals = expiringQuotaSignals(
        [cloud, local],
        _now,
        burnStatsByProvider: const {
          'claude': BurnStat(perHour: 2, samples: 6),
        },
      );

      final s = suggestModel(
        [cloud, local],
        _now,
        catalog: catalog,
        useExpiringQuota: true,
        expiringQuotaByProvider: signals,
      );
      final json = s.toJson(_now);

      expect(s.recommended?.provider, 'claude');
      expect(s.recommended?.local, isFalse);
      expect(s.reason, contains('expire 70% unused'));
      expect(json['use_expiring_quota'], isTrue);
      expect(json['expiring_quota']['provider'], 'claude');
      expect(json['expiring_quota']['account'], 'a');
      expect(json['expiring_quota']['projected_waste_percent'], 70.0);
    });

    test('expiring quota policy still honors a hard local budget', () {
      final reset = _now + 10 * 3600;
      final cloud = _cloud('claude', 10, resetsAt: reset);
      final local =
          _local('ollama', const [ModelInfo(id: 'qwen', local: true)]);
      final signals = expiringQuotaSignals(
        [cloud, local],
        _now,
        burnStatsByProvider: const {
          'claude': BurnStat(perHour: 2, samples: 6),
        },
      );

      final s = suggestModel(
        [cloud, local],
        _now,
        catalog: catalog,
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.local,
        ),
        useExpiringQuota: true,
        expiringQuotaByProvider: signals,
      );

      expect(s.recommended?.local, isTrue);
      expect(s.expiringQuotaUsed, isNull);
    });

    test('budget any does not rank a cloud-offloaded daemon model as local',
        () {
      final s = suggestModel(
        [
          _cloud('claude', 20),
          _local('ollama', const [
            ModelInfo(
              id: 'kimi-k2.5:cloud',
              local: true,
              cloudOffloaded: true,
            ),
          ]),
        ],
        _now,
        catalog: catalog,
        requirements: const ModelRequirements(
          budgetPolicy: ModelBudgetPolicy.any,
        ),
      );

      expect(s.recommended?.provider, 'claude');
      expect(s.recommended?.local, isFalse);
      expect(s.recommended?.model.cloudOffloaded, isNot(isTrue));
      expect(s.reason, isNot(contains('local-runtime entry')));
    });
  });

  group('expiringQuotaSignals', () {
    test('requires measured available quota near reset with projected waste',
        () {
      final reset = _now + 10 * 3600;
      final signals = expiringQuotaSignals(
        [
          _cloud('claude', 10, resetsAt: reset),
          _cloud(
            'manual',
            10,
            source: providerQuotaManualSource,
            resetsAt: reset,
          ),
          _cloud('stale', 10, stale: true, resetsAt: reset),
          _cloud('later', 10, resetsAt: _now + 48 * 3600),
          _local('ollama', const [ModelInfo(id: 'qwen', local: true)]),
        ],
        _now,
        burnStatsByProvider: const {
          'claude': BurnStat(perHour: 2, samples: 6),
          'manual': BurnStat(perHour: 2, samples: 6),
          'stale': BurnStat(perHour: 2, samples: 6),
          'later': BurnStat(perHour: 2, samples: 6),
        },
      );

      expect(signals.values.map((signal) => signal.provider).toList(), [
        'claude',
      ]);
      expect(signals.values.single.wastedAtReset, closeTo(70, 0.001));
    });

    test('skips multi-account providers while burn stats are provider-scoped',
        () {
      final reset = _now + 10 * 3600;
      final signals = expiringQuotaSignals(
        [
          _cloud('claude', 10, resetsAt: reset, account: 'a'),
          _cloud('claude', 10, resetsAt: reset, account: 'b'),
        ],
        _now,
        burnStatsByProvider: const {
          'claude': BurnStat(perHour: 2, samples: 6),
        },
      );

      expect(signals, isEmpty);
    });

    test('uses account-scoped burn for multi-account providers', () {
      final reset = _now + 10 * 3600;
      final signals = expiringQuotaSignals(
        [
          _cloud('claude', 10, resetsAt: reset, account: 'a'),
          _cloud('claude', 40, resetsAt: reset, account: 'b'),
        ],
        _now,
        burnStatsByProvider: {
          quotaIdentityKey('claude', 'a'):
              const BurnStat(perHour: 2, samples: 6),
          quotaIdentityKey('claude', 'b'):
              const BurnStat(perHour: 10, samples: 6),
        },
      );

      expect(signals.values.map((signal) => signal.account).toList(), ['a']);
      expect(signals.values.single.wastedAtReset, closeTo(70, 0.001));
    });
  });

  test('entry JSON merges the model with its budget', () {
    final json = buildModelRegistry(
      [_cloud('claude', 20)],
      _now,
      catalog: {
        'claude': [const ModelInfo(id: 'claude-opus', tools: true)],
      },
    ).first.toJson();
    expect(json['id'], 'claude-opus');
    expect(json['tools'], isTrue);
    expect(json['provider'], 'claude');
    expect(json['source_class'], 'authoritative_live');
    expect(json['headroom_percent'], 80);
    expect(json['gating_window'], 'weekly');
    expect(json['quota_backed'], isTrue);
  });

  test('registry JSON names the active budget policy', () {
    final json = modelRegistryJson(
      [
        _local('ollama', const [ModelInfo(id: 'local-m', local: true)])
      ],
      _now,
      requirements: const ModelRequirements(
        budgetPolicy: ModelBudgetPolicy.local,
      ),
    );
    expect(json['budget_policy'], 'local');
  });
}
