/// Normalized provenance classes for provider observations.
library;

import 'provider_ids.dart';

/// Legacy origin hint retained for manual-entry wire compatibility.
const providerQuotaManualSource = 'manual';

/// `source` value for Claude desktop `plan-usage-history.json`.
///
/// That file is the desktop app's saved copy of utilization. It has percents,
/// no reset timestamps, and no model-scoped rows. It is a this-machine
/// fallback, never an account-wide live read.
const claudeDesktopPlanUsageSource = 'claude_desktop_plan_usage';

/// True when [source] is Claude desktop history for the Claude provider.
///
/// The provider check keeps another adapter from inheriting this scope if it
/// ever repeats the origin string.
bool claudeDesktopHistoryIsMachineScoped(String provider, String? source) =>
    provider.trim().toLowerCase() == claudeProviderId &&
    source == claudeDesktopPlanUsageSource;

/// Resolves the class a snapshot is allowed to claim.
///
/// An explicit class is kept, except Claude desktop history: an older writer
/// stamped that file `authoritative_live`. Loading it must not upgrade a
/// saved desktop percent into an account-wide live read.
ProviderSourceClass resolveProviderSourceClass({
  required String provider,
  required String? source,
  required bool isLocal,
  required bool perMachine,
  ProviderSourceClass? explicit,
}) {
  if (claudeDesktopHistoryIsMachineScoped(provider, source)) {
    return ProviderSourceClass.thisMachineFallback;
  }
  return explicit ??
      inferProviderSourceClass(
        provider: provider,
        source: source,
        isLocal: isLocal,
        perMachine: perMachine,
      );
}

/// What a provider observation proves and where its quota evidence originated.
///
/// The wire names are a stable additive contract. They deliberately remain
/// separate from the legacy `source` hint, the subscription/local `kind`, and
/// the `per_machine` scope flag because none of those fields can express this
/// trust boundary on its own.
enum ProviderSourceClass {
  authoritativeLive('authoritative_live', 'authoritative'),
  thisMachineFallback('this_machine_fallback', 'this-machine fallback'),
  passiveLocalEvidence('passive_local_evidence', 'passive local'),
  localRuntime('local_runtime', 'local runtime'),
  statusOnly('status_only', 'status only'),
  manual('manual', 'manual');

  const ProviderSourceClass(this.wireName, this.label);

  final String wireName;
  final String label;

  static const wireValues = [
    'authoritative_live',
    'this_machine_fallback',
    'passive_local_evidence',
    'local_runtime',
    'status_only',
    'manual',
  ];

  bool get isMachineScoped =>
      this == ProviderSourceClass.thisMachineFallback ||
      this == ProviderSourceClass.passiveLocalEvidence;

  bool get carriesMeasuredQuota =>
      this == ProviderSourceClass.authoritativeLive ||
      this == ProviderSourceClass.thisMachineFallback ||
      this == ProviderSourceClass.passiveLocalEvidence;

  static ProviderSourceClass fromWire(String? value) {
    for (final sourceClass in values) {
      if (sourceClass.wireName == value) return sourceClass;
    }
    throw FormatException('unknown provider source class: $value');
  }
}

const kAuthoritativeLiveSourceClasses = {
  ProviderSourceClass.authoritativeLive,
};
const kLiveOrMachineFallbackSourceClasses = {
  ProviderSourceClass.authoritativeLive,
  ProviderSourceClass.thisMachineFallback,
};
const kPassiveLocalSourceClasses = {
  ProviderSourceClass.passiveLocalEvidence,
};
const kLocalRuntimeSourceClasses = {
  ProviderSourceClass.localRuntime,
};
const kStatusOnlySourceClasses = {
  ProviderSourceClass.statusOnly,
};

/// Canonical source classes admitted for a built-in provider id, or null for a
/// user-defined/manual provider. The adapter registry declares the same sets and
/// tests keep the compile-time admission table synchronized with this low-level
/// routing and cache boundary.
///
/// Claude live OAuth stays authoritative. Claude desktop history is the only
/// this-machine class that provider admits. Codex and Grok stay live-only.
Set<ProviderSourceClass>? builtInProviderSourceClasses(String provider) =>
    switch (provider.trim().toLowerCase()) {
      claudeProviderId ||
      antigravityProviderId =>
        kLiveOrMachineFallbackSourceClasses,
      codexProviderId || grokProviderId => kAuthoritativeLiveSourceClasses,
      cursorProviderId ||
      windsurfProviderId ||
      kiroProviderId =>
        kPassiveLocalSourceClasses,
      ollamaProviderId ||
      lmStudioProviderId ||
      lemonadeProviderId ||
      llamacppProviderId =>
        kLocalRuntimeSourceClasses,
      nvidiaProviderId || higgsfieldProviderId => kStatusOnlySourceClasses,
      _ => null,
    };

/// Infers provenance only when adapting a legacy document or an older call
/// site that predates `source_class`.
///
/// New provider admission is still explicit in the adapter registry. This
/// compatibility function is intentionally deterministic and provider-aware so
/// old caches cannot silently upgrade passive local evidence to authoritative
/// account-wide quota.
ProviderSourceClass inferProviderSourceClass({
  required String provider,
  required String? source,
  required bool isLocal,
  required bool perMachine,
}) {
  if (source == providerQuotaManualSource) return ProviderSourceClass.manual;
  if (isLocal) return ProviderSourceClass.localRuntime;

  return switch (provider.trim().toLowerCase()) {
    cursorProviderId ||
    windsurfProviderId ||
    kiroProviderId =>
      ProviderSourceClass.passiveLocalEvidence,
    nvidiaProviderId || higgsfieldProviderId => ProviderSourceClass.statusOnly,
    _ when perMachine => ProviderSourceClass.thisMachineFallback,
    _ => ProviderSourceClass.authoritativeLive,
  };
}
