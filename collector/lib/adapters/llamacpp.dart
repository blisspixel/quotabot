import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../http_client.dart';
import '../local_runtime_config.dart';
import '../models.dart';
import '../provider_ids.dart';
import '../util.dart';
import 'local_runtime_inventory.dart';
import 'ollama.dart' show LocalModel, localRuntimeQuota;

typedef LlamacppPropsObservation = ({
  String? modelAlias,
  int? runningContext,
  bool? vision,
});

typedef _LlamacppModelRow = ({
  LocalModel model,
  bool? explicitLoaded,
});

/// Detects a local llama.cpp server (`llama-server`) and reports installed
/// and loaded models without loading or invoking any model.
///
/// Reads `GET /v1/models` first and enriches active single-model context and
/// modality evidence from `GET /props` when available. Defaults to
/// `127.0.0.1:8080` and honors `LLAMACPP_HOST` and `LLAMACPP_PORT`.
class LlamacppAdapter {
  static const id = llamacppProviderId;
  static const name = llamacppProviderName;

  final http.Client? _injectedClient;
  final Map<String, String> _environment;

  LlamacppAdapter({http.Client? client, Map<String, String>? environment})
      : _injectedClient = client,
        _environment = environment ?? Platform.environment;

  static String baseUrl({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    return localBaseUrl(
      env['LLAMACPP_HOST'],
      llamacppDefaultPort,
      rawPort: env['LLAMACPP_PORT'],
    );
  }

  Future<ProviderQuota> collect() async {
    final asOf = nowEpoch();
    if (!isLoopbackRuntimeHost(_environment['LLAMACPP_HOST'])) {
      return _nonLoopback(asOf);
    }
    final diagnostics = LocalRuntimeInventoryDiagnostics();
    try {
      final rows = await _models(diagnostics);
      if (rows == null) return _unavailable(asOf, diagnostics);
      final props = rows.isEmpty ? null : await _props();
      final installed = <LocalModel>[];
      final loaded = <LocalModel>[];
      final unknownLoad = <String>{};
      var hasExplicitLoadState = false;
      for (final row in rows) {
        final merged = _mergePropsIntoModel(
          row.model,
          props,
          singleModel: rows.length == 1,
        );
        installed.add(merged);
        if (row.explicitLoaded == true) {
          hasExplicitLoadState = true;
          loaded.add(
            _mergePropsIntoModel(
              row.model,
              props,
              singleModel: rows.length == 1,
              includeTrainContext: false,
            ),
          );
        } else if (row.explicitLoaded == false) {
          hasExplicitLoadState = true;
        } else if (props != null &&
            (rows.length == 1 ||
                (props.modelAlias != null &&
                    props.modelAlias!.toLowerCase() ==
                        merged.name.toLowerCase()))) {
          hasExplicitLoadState = true;
          loaded.add(
            _mergePropsIntoModel(
              row.model,
              props,
              singleModel: rows.length == 1,
              includeTrainContext: false,
            ),
          );
        } else if (rows.length > 1) {
          unknownLoad.add(merged.name);
        }
      }
      return localRuntimeQuota(
        id: id,
        name: name,
        asOf: asOf,
        installed: installed,
        loaded: loaded,
        loadedInventoryComplete: hasExplicitLoadState || rows.isEmpty,
        unknownLoadModelNames: unknownLoad,
      );
    } catch (_) {
      return _unavailable(asOf, diagnostics);
    }
  }

  Future<http.Response> _get(String path) => sendMetadataRequest(
        _injectedClient ?? sharedLoopbackHttpClient,
        Uri.parse('${baseUrl(environment: _environment)}$path'),
        followRedirects: false,
        maxResponseBytes: localRuntimeMetadataMaxResponseBytes,
        timeout: const Duration(seconds: 2),
      ).timeout(const Duration(seconds: 2));

  Future<List<_LlamacppModelRow>?> _models(
    LocalRuntimeInventoryDiagnostics diagnostics,
  ) =>
      diagnostics.read(() => _get('/v1/models'), _llamacppRowsFromJson);

  Future<LlamacppPropsObservation?> _props() async {
    try {
      final resp = await _get('/props');
      if (resp.statusCode != 200) return null;
      return llamacppPropsFromJson(jsonDecode(resp.body));
    } catch (_) {
      return null;
    }
  }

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

LocalModel _mergePropsIntoModel(
  LocalModel model,
  LlamacppPropsObservation? props, {
  required bool singleModel,
  bool includeTrainContext = true,
}) {
  final matchesAlias = props != null &&
      (singleModel ||
          (props.modelAlias != null &&
              props.modelAlias!.toLowerCase() == model.name.toLowerCase()));
  if (!matchesAlias) {
    if (includeTrainContext) return model;
    return (
      name: model.name,
      bytes: model.bytes,
      param: model.param,
      quant: model.quant,
      vramBytes: model.vramBytes,
      expiresAt: model.expiresAt,
      context: null,
      cloud: model.cloud,
      upstreamRouting: model.upstreamRouting,
      tools: model.tools,
      vision: model.vision,
      reasoning: model.reasoning,
      embedding: model.embedding,
      textGeneration: model.textGeneration,
      digest: model.digest,
      kvBytesPerToken: model.kvBytesPerToken,
    );
  }
  return (
    name: model.name,
    bytes: model.bytes,
    param: model.param,
    quant: model.quant,
    vramBytes: model.vramBytes,
    expiresAt: model.expiresAt,
    context:
        props.runningContext ?? (includeTrainContext ? model.context : null),
    cloud: model.cloud,
    upstreamRouting: model.upstreamRouting,
    tools: model.tools,
    vision: props.vision ?? model.vision,
    reasoning: model.reasoning,
    embedding: model.embedding,
    textGeneration: model.textGeneration,
    digest: model.digest,
    kvBytesPerToken: model.kvBytesPerToken,
  );
}

/// Parses llama.cpp `GET /v1/models` JSON into normalized [LocalModel] rows.
List<LocalModel>? llamacppModelsFromJson(dynamic data) {
  final rows = _llamacppRowsFromJson(data);
  if (rows == null) return null;
  return [for (final row in rows) row.model];
}

List<_LlamacppModelRow>? _llamacppRowsFromJson(dynamic data) {
  final list = data is Map ? data['data'] : null;
  if (list is! List) return null;
  final rows = <_LlamacppModelRow>[];
  for (final raw in list) {
    if (raw is! Map || raw['id'] is! String) continue;
    final id = (raw['id'] as String).trim();
    if (id.isEmpty) continue;
    final meta = raw['meta'] is Map ? raw['meta'] as Map : null;
    final size = meta == null
        ? null
        : boundedIntFromWire(meta['size'], min: 1, max: 10000000000000);
    final nParams = meta == null
        ? null
        : boundedIntFromWire(meta['n_params'], min: 1, max: 100000000000000);
    final nCtxTrain = meta == null
        ? null
        : boundedIntFromWire(meta['n_ctx_train'], min: 1, max: 100000000);
    bool? explicitLoaded;
    final status = raw['status'];
    if (status is Map && status['value'] is String) {
      final value = (status['value'] as String).trim().toLowerCase();
      if (value == 'loaded') {
        explicitLoaded = true;
      } else if (value == 'unloaded') {
        explicitLoaded = false;
      }
    }
    rows.add((
      model: (
        name: id,
        bytes: size,
        param: nParams == null ? null : _formatParamSize(nParams),
        quant: null,
        vramBytes: null,
        expiresAt: null,
        context: nCtxTrain,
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
      explicitLoaded: explicitLoaded,
    ));
  }
  return rows;
}

/// Parses llama.cpp `GET /props` metadata without retaining host paths.
LlamacppPropsObservation? llamacppPropsFromJson(dynamic data) {
  if (data is! Map) return null;
  String? alias;
  final rawAlias = data['model_alias'];
  if (rawAlias is String && rawAlias.trim().isNotEmpty) {
    alias = _basenameOnly(rawAlias.trim());
  } else if (data['model_path'] is String &&
      (data['model_path'] as String).trim().isNotEmpty) {
    alias = _basenameOnly((data['model_path'] as String).trim());
  }
  final gen = data['default_generation_settings'];
  final runningContext = gen is Map
      ? boundedIntFromWire(gen['n_ctx'], min: 1, max: 100000000)
      : null;
  final modalities = data['modalities'];
  final vision = modalities is Map && modalities['vision'] is bool
      ? modalities['vision'] as bool
      : null;
  if (alias == null && runningContext == null && vision == null) {
    return null;
  }
  return (
    modelAlias: alias,
    runningContext: runningContext,
    vision: vision,
  );
}

String? _basenameOnly(String rawPath) {
  final parts = rawPath.split(RegExp(r'[\\/]'));
  final leaf = parts.isEmpty ? '' : parts.last.trim();
  return leaf.isEmpty ? null : leaf;
}

String _formatParamSize(int count) {
  if (count >= 1000000000) {
    final b = count / 1000000000;
    return '${b >= 10 ? b.round() : b.toStringAsFixed(1)}B';
  }
  if (count >= 1000000) {
    return '${(count / 1000000).round()}M';
  }
  return '$count';
}
