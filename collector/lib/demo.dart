/// Synthetic provider data for previews and screenshots (`QUOTABOT_DEMO=1`).
///
/// The numbers are invented and the accounts are fake; nothing here reads a real
/// account. It mirrors the desktop app's demo fleet so the CLI and the widget
/// tell the same made-up story in documentation. `collectAll` returns this and
/// skips analytics writes when the env var is set, so demo runs never pollute
/// real history.
library;

import 'adapters/ollama.dart';
import 'models.dart';

/// Synthetic recent-burn estimates for the demo fleet, so previews and the
/// README screenshot show quotabot's forward-looking forecast - strand risk and
/// time-to-empty - without any real history. Keyed by provider id; providers not
/// listed simply show no forecast, the same as a fleet with steady headroom.
Map<String, BurnStat> demoBurnStats() => const {
      // Claude's tight 5h window is being drawn down fast: a likely strand
      // before it resets, with enough samples to be confident about it.
      'claude': BurnStat(perHour: 18, sePerHour: 4, samples: 12),
      // Codex is burning steadily but with no error estimate yet, so quotabot
      // shows a plain time-to-empty rather than a strand probability.
      'codex': BurnStat(perHour: 8, samples: 4),
    };

/// A believable full fleet of made-up quota for demos: a few metered
/// subscriptions at various headrooms and a few local runtimes.
List<ProviderQuota> demoProviders(int now) {
  QuotaWindow w(String label, double usedPercent, int resetInSecs) =>
      QuotaWindow(
        label: label,
        usedPercent: usedPercent,
        resetsAt: now + resetInSecs,
      );

  ProviderQuota sub(
    String id,
    String name,
    String account,
    String plan,
    List<QuotaWindow> windows, {
    List<String> details = const [],
  }) {
    final sourceClass = inferProviderSourceClass(
      provider: id,
      source: null,
      isLocal: false,
      perMachine: false,
    );
    return ProviderQuota(
      provider: id,
      displayName: name,
      account: account,
      plan: plan,
      asOf: now,
      windows: windows,
      details: details,
      sourceClass: sourceClass,
      perMachine: sourceClass.isMachineScoped,
    );
  }

  LocalModel m(
    String name, {
    int? bytes,
    String? param,
    String? quant,
    int? vram,
    int? ctx,
    bool? tools,
    bool? vision,
    bool? embedding,
  }) =>
      (
        name: name,
        bytes: bytes,
        param: param,
        quant: quant,
        vramBytes: vram,
        expiresAt: null,
        context: ctx,
        cloud: false,
        upstreamRouting: UpstreamRouting.notReported,
        tools: tools,
        vision: vision,
        reasoning: null,
        embedding: embedding,
        textGeneration: null,
        digest: null,
        kvBytesPerToken: null,
      );

  const gb = 1024 * 1024 * 1024;
  return [
    sub('claude', 'Claude', 'default', 'max', [
      w('5h', 81, 4500), // 19% free, resets ~1h15m
      w('weekly', 52, 388800), // 48% free, resets ~4d12h
    ]),
    sub('codex', 'Codex', 'default', 'pro', [
      w('5h', 44, 11400), // 56% free, resets ~3h10m
      w('weekly', 68, 294000), // 32% free, resets ~3d10h
    ]),
    sub('antigravity', 'Antigravity', 'you@example.com', 'ai pro', [
      w('5h', 9, 9600), // 91% free, resets ~2h40m
      w('weekly', 21, 468000), // 79% free, resets ~5d10h
    ]),
    sub('grok', 'Grok', 'you@example.com', 'supergrok', [
      w('weekly', 57, 540000), // 43% free, resets ~6d6h
    ], details: const [
      'Category split of this weekly pool: 31%, 19%, 7%',
    ]),
    sub('cursor', 'Cursor', 'default', 'pro', [
      w('monthly', 38, 745200), // 62% free, resets ~8d15h
    ]),
    localRuntimeQuota(
      id: 'ollama',
      name: 'Ollama',
      asOf: now,
      now: now,
      // Capabilities mirror what these runtimes actually declare: Ollama, LM
      // Studio, and Lemonade publish extended per-model metadata, while a
      // generic OpenAI-compatible listing declares nothing and stays
      // unfiltered-out only under a profile that asks for no capability.
      installed: [
        m('qwen2.5-coder:7b',
            bytes: 4 * gb, tools: true, vision: false, embedding: false),
        m('llama3:8b',
            bytes: 5 * gb, tools: true, vision: false, embedding: false),
        m('phi3:mini',
            bytes: 2 * gb, tools: false, vision: false, embedding: false),
      ],
      loaded: [
        m('qwen2.5-coder:7b',
            param: '7B', quant: 'Q4_K_M', vram: 4 * gb, ctx: 32768),
      ],
    ).withLocalHardware(
      LocalHardwareInfo(
        asOf: now,
        systemMemoryTotalBytes: 64 * gb,
        systemMemoryAvailableBytes: 48 * gb,
        gpuMemoryTotalBytes: 12 * gb,
        gpuMemoryAvailableBytes: 8 * gb,
        gpuUtilizationPercent: 27,
        gpuCount: 1,
        gpuName: 'GeForce RTX 4070',
      ),
      detailLines: const [
        'Local host RAM 16.0 GB of 64.0 GB used (25%)',
        'Local host VRAM 4.0 GB of 12.0 GB used (33%) . GeForce RTX 4070',
        'Local host GPU utilization 27%',
      ],
    ),
    localRuntimeQuota(
      id: 'lmstudio',
      name: 'LM Studio',
      asOf: now,
      now: now,
      installed: [
        m('llama-3.1-8b',
            bytes: 5 * gb, tools: true, vision: false, embedding: false),
        m('mistral-7b',
            bytes: 4 * gb, tools: false, vision: false, embedding: false),
      ],
      loaded: [m('llama-3.1-8b', vram: 5 * gb, ctx: 16384)],
    ),
    localRuntimeQuota(
      id: 'lemonade',
      name: 'Lemonade',
      asOf: now,
      now: now,
      installed: [m('gpt-oss-20b', bytes: 12 * gb)],
      loaded: const [],
    ),
  ];
}
