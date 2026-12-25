import 'dart:io';

import 'package:http/http.dart' as http;

import '../http_client.dart';

import '../local_runtime_config.dart';
import '../models.dart';
import '../provider_ids.dart';
import '../util.dart';
import 'local_runtime_inventory.dart';
import 'ollama.dart' show LocalModel, localRuntimeQuota;

typedef LmStudioModelInventory = ({
  List<LocalModel> installed,
  List<LocalModel> loaded,
  Set<String> unknownLoadModelNames,
});

/// Detects a local LM Studio server and reports installed and loaded models,
/// the same way the Ollama adapter does (no quota; a local runtime has nothing
/// to spend).
///
/// Prefers LM Studio's current native REST API (`GET /api/v1/models`, released
/// in 0.4.0), which reports richer per-model evidence (loaded instances with the
/// running context length, on-disk size, quantization, parameter size, and
/// capabilities). Falls back to the older native `GET /api/v0/models` (a
/// per-model loaded/not-loaded `state`), then the OpenAI-compatible
/// `GET /v1/models`, which lists models without load state. LM Studio's local
/// server defaults to 127.0.0.1:1234; honors LMSTUDIO_HOST. Reads model metadata
/// only; never loads or invokes a model.
class LmStudioAdapter {
  static const id = lmStudioProviderId;
  static const name = lmStudioProviderName;

  final http.Client? _http;
  final Map<String, String> _environment;

  LmStudioAdapter({http.Client? client, Map<String, String>? environment})
      : _http = client,
        _environment = environment ?? Platform.environment;

  static String baseUrl({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    return localBaseUrl(env['LMSTUDIO_HOST'], lmStudioDefaultPort);
  }

  Future<http.Response> _get(String path) => sendMetadataRequest(
        _http ?? sharedLoopbackHttpClient,
        Uri.parse('${baseUrl(environment: _environment)}$path'),
        followRedirects: false,
        maxResponseBytes: localRuntimeMetadataMaxResponseBytes,
        timeout: const Duration(seconds: 2),
      ).timeout(const Duration(seconds: 2));

  Future<ProviderQuota> collect() async {
    final asOf = nowEpoch();
    if (!isLoopbackRuntimeHost(_environment['LMSTUDIO_HOST'])) {
      return _nonLoopback(asOf);
    }
    final diagnostics = LocalRuntimeInventoryDiagnostics();
    try {
      final native =
          await _v1Models(diagnostics) ?? await _nativeModels(diagnostics);
      if (native != null) {
        return localRuntimeQuota(
          id: id,
          name: name,
          asOf: asOf,
          installed: native.installed,
          loaded: native.loaded,
          unknownLoadModelNames: native.unknownLoadModelNames,
        );
      }
      // Fallback: OpenAI-compatible listing has no load state.
      final compat = await _compatModels(diagnostics);
      if (compat == null) return _unavailable(asOf, diagnostics);
      return localRuntimeQuota(
        id: id,
        name: name,
        asOf: asOf,
        installed: compat,
        loaded: const [],
        loadedInventoryComplete: false,
      );
    } catch (_) {
      return _unavailable(asOf, diagnostics);
    }
  }

  Future<LmStudioModelInventory?> _v1Models(
          LocalRuntimeInventoryDiagnostics diagnostics) =>
      diagnostics.read(() => _get('/api/v1/models'), lmStudioV1FromJson);

  Future<LmStudioModelInventory?> _nativeModels(
          LocalRuntimeInventoryDiagnostics diagnostics) =>
      diagnostics.read(() => _get('/api/v0/models'), lmStudioNativeFromJson);

  Future<List<LocalModel>?> _compatModels(
    LocalRuntimeInventoryDiagnostics diagnostics,
  ) =>
      diagnostics.read(() => _get('/v1/models'), lmStudioCompatFromJson);

  ProviderQuota _unavailable(
    int asOf,
    LocalRuntimeInventoryDiagnostics diagnostics,
  ) =>
      ProviderQuota(
        provider: id,
        displayName: name,
        account: 'local',
        plan: 'local',
        kind: ProviderQuotaKind.local,
        asOf: asOf,
        ok: false,
        error: diagnostics.error,
        httpStatus: diagnostics.httpStatus,
      );

  ProviderQuota _nonLoopback(int asOf) => ProviderQuota(
        provider: id,
        displayName: name,
        account: 'local',
        plan: 'local',
        kind: ProviderQuotaKind.local,
        asOf: asOf,
        ok: true,
        status: 'configured host is not loopback',
        error: 'non-loopback runtime host is not eligible as local capacity',
      );
}

/// Parses LM Studio's current native `/api/v1/models` body (0.4.0+) into
/// installed/loaded model lists, or null when the shape is unexpected. Loaded
/// models carry one or more `loaded_instances`; each running context comes only
/// from that instance's config. The installed inventory retains the model's
/// maximum separately. Unlike v0, v1
/// exposes a real parameter size (`params_string`) and object-shaped
/// quantization. A published `type` of `decision` stays listed and is excluded
/// from generation. `capabilities.reasoning` stays undeclared: the list still
/// has no producer-device field. Checked 2026-11-17. Pure for testing; reads
/// metadata only.
LmStudioModelInventory? lmStudioV1FromJson(
  dynamic data,
) {
  final list = data is Map ? data['models'] : null;
  if (list is! List) return null;
  final installed = <LocalModel>[];
  final loaded = <LocalModel>[];
  final unknownLoadModelNames = <String>{};
  for (final m in list) {
    if (m is! Map || m['key'] is! String) continue;
    final key = (m['key'] as String).trim();
    if (key.isEmpty) continue;
    final instances = m['loaded_instances'];
    final quant = m['quantization'];
    // v1 states capabilities as an object of flags. It carries only the ones it
    // asserts, so a missing flag leaves the capability undeclared rather than
    // denied; either way it cannot satisfy a requirement for that capability.
    final capabilities = m['capabilities'];
    final declared = capabilities is Map ? capabilities : null;
    // v1's `type` separates an LLM, an embedding model, and a decision model.
    // Checked 2026-11-17 at https://lmstudio.ai/docs/developer/rest/list.
    // A decision model answers typed questions and is not a chat model, so it
    // stays listed with text generation denied. Unlike v0, v1 does not
    // distinguish a vision model by type; vision comes from the flags above.
    final type =
        m['type'] is String ? (m['type'] as String).trim().toLowerCase() : null;
    LocalModel modelWithContext(int? context) => (
          name: key,
          bytes: boundedIntFromWire(m['size_bytes'], min: 0),
          param: m['params_string'] is String
              ? m['params_string'] as String
              : null,
          quant: quant is Map && quant['name'] is String
              ? quant['name'] as String
              : null,
          vramBytes: null,
          expiresAt: null,
          context: context,
          cloud: false,
          upstreamRouting: UpstreamRouting.notReported,
          tools: _flag(declared?['trained_for_tool_use']),
          vision: _flag(declared?['vision']),
          // LM Link can serve localhost requests on another device. The current
          // model-list contract has no execution-location evidence, so do not
          // broaden local reasoning routing from its reasoning configuration yet.
          reasoning: null,
          embedding: _declaredEmbedding(type),
          textGeneration: type == 'decision' ? false : null,
          digest: null,
          kvBytesPerToken: null,
        );
    installed.add(modelWithContext(boundedIntFromWire(
      m['max_context_length'],
      min: 1,
      max: 100000000,
    )));
    if (instances is List) {
      for (final instance in instances) {
        if (instance is! Map) {
          unknownLoadModelNames.add(key);
          continue;
        }
        // The required instance identity proves this is a loaded-instance row.
        // Validate it without retaining or exposing the identifier.
        final instanceId = instance['id'];
        if (instanceId is! String ||
            instanceId.trim().isEmpty ||
            instanceId.length > 512 ||
            _invalidInstanceIdCharacters.hasMatch(instanceId)) {
          unknownLoadModelNames.add(key);
          continue;
        }
        final config = instance['config'];
        loaded.add(modelWithContext(config is Map
            ? boundedIntFromWire(config['context_length'],
                min: 1, max: 100000000)
            : null));
      }
    } else {
      unknownLoadModelNames.add(key);
    }
  }
  return (
    installed: installed,
    loaded: loaded,
    unknownLoadModelNames: unknownLoadModelNames
  );
}

/// Parses LM Studio's native `/api/v0/models` body into installed/loaded model
/// lists (loaded = those whose `state` is "loaded"), or null when the shape is
/// unexpected. Pure for testing.
LmStudioModelInventory? lmStudioNativeFromJson(
  dynamic data,
) {
  final list = data is Map ? data['data'] : null;
  if (list is! List) return null;
  final installed = <LocalModel>[];
  final loaded = <LocalModel>[];
  final unknownLoadModelNames = <String>{};
  for (final m in list) {
    if (m is! Map || m['id'] is! String) continue;
    final id = (m['id'] as String).trim();
    if (id.isEmpty) continue;
    // v0 states tool use in an exhaustive `capabilities` array, so a present
    // array that omits `tool_use` is evidence the model lacks it. Vision is not
    // in that array; v0 carries it as the model `type`, where `vlm` is a
    // vision-language model and `llm` or an embedding type is not.
    final capabilities = m['capabilities'];
    final declared = capabilities is List
        ? <String>{
            for (final c in capabilities)
              if (c is String) c.trim().toLowerCase(),
          }
        : null;
    final type =
        m['type'] is String ? (m['type'] as String).trim().toLowerCase() : null;
    LocalModel modelWithContext(int? context) => (
          name: id,
          bytes: null,
          // LM Studio's v0 model shape carries `arch` (architecture, e.g. "llama"),
          // not a parameter size, and no parameter-count field. Leave param null
          // rather than mislabel the architecture as the model's size.
          param: null,
          quant:
              m['quantization'] is String ? m['quantization'] as String : null,
          vramBytes: null,
          expiresAt: null,
          context: context,
          cloud: false,
          upstreamRouting: UpstreamRouting.notReported,
          tools: declared?.contains('tool_use'),
          vision: switch (type) {
            'vlm' => true,
            'llm' || 'embedding' || 'embeddings' => false,
            _ => null,
          },
          reasoning: null,
          embedding: _declaredEmbedding(type),
          textGeneration: null,
          digest: null,
          kvBytesPerToken: null,
        );
    installed.add(modelWithContext(boundedIntFromWire(
      m['max_context_length'],
      min: 1,
      max: 100000000,
    )));
    if (m['state'] == 'loaded') {
      loaded.add(modelWithContext(boundedIntFromWire(
        m['loaded_context_length'],
        min: 1,
        max: 100000000,
      )));
    } else if (m['state'] != 'not-loaded') {
      unknownLoadModelNames.add(id);
    }
  }
  return (
    installed: installed,
    loaded: loaded,
    unknownLoadModelNames: unknownLoadModelNames
  );
}

/// Parses an OpenAI-compatible `/v1/models` body into model names with no load
/// state. Pure for testing. The compatibility shape declares no capabilities,
/// so every entry stays undeclared and no capability filter can admit it.
List<LocalModel>? lmStudioCompatFromJson(dynamic data) {
  final list = data is Map ? data['data'] : null;
  if (list is! List) return null;
  return [
    for (final m in list)
      if (m is Map &&
          m['id'] is String &&
          (m['id'] as String).trim().isNotEmpty)
        (
          name: (m['id'] as String).trim(),
          bytes: null,
          param: null,
          quant: null,
          vramBytes: null,
          expiresAt: null,
          context: null,
          cloud: false,
          upstreamRouting: UpstreamRouting.notReported,
          tools: null,
          vision: null,
          reasoning: null,
          embedding: null,
          textGeneration: null,
          digest: null,
          kvBytesPerToken: null,
        ),
  ];
}

/// Reads a declared boolean flag, ignoring any other type a drifted runtime
/// might send. An absent or unusable flag stays undeclared.
bool? _flag(dynamic value) => value is bool ? value : null;

final _invalidInstanceIdCharacters = RegExp(r'[\x00-\x1f\x7f]');

/// Maps LM Studio's model `type` to whether it declares an embedding model. An
/// unrecognized or absent type leaves the kind unknown, which keeps the model
/// routable: only a stated non-generative kind removes it.
bool? _declaredEmbedding(String? type) => switch (type) {
      'embedding' || 'embeddings' => true,
      'llm' || 'vlm' => false,
      _ => null,
    };
