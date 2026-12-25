import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quotabot_collector/adapters/llamacpp.dart';
import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/http_client.dart';
import 'package:quotabot_collector/local_runtime_config.dart';
import 'package:test/test.dart';

void main() {
  tearDown(resetSharedHttpClientForTesting);

  test('LlamacppAdapter resolves default and overridden host/port', () {
    expect(
      LlamacppAdapter.baseUrl(environment: const {}),
      'http://127.0.0.1:8080',
    );
    expect(
      LlamacppAdapter.baseUrl(environment: const {
        'LLAMACPP_HOST': 'localhost',
        'LLAMACPP_PORT': '9123',
      }),
      'http://localhost:9123',
    );
  });

  test(
      'LlamacppAdapter reads single-model /v1/models + /props and strips paths',
      () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      paths.add(request.url.path);
      expect(request.method, 'GET');
      expect(request.followRedirects, isFalse);
      return switch (request.url.path) {
        '/v1/models' => http.Response(
            jsonEncode({
              'object': 'list',
              'data': [
                {
                  'id': 'qwen2.5-coder-14b-q4_k_m',
                  'meta': {
                    'n_params': 14770033664,
                    'size': 8988123136,
                    'n_ctx_train': 32768,
                  },
                },
              ],
            }),
            200,
          ),
        '/props' => http.Response(
            jsonEncode({
              'model_alias': 'qwen2.5-coder-14b-q4_k_m',
              'model_path':
                  r'C:\Users\secret-user\models\secret-folder\qwen.gguf',
              'default_generation_settings': {'n_ctx': 16384},
              'modalities': {'vision': true},
            }),
            200,
          ),
        _ => http.Response('{}', 404),
      };
    });
    try {
      final quota = await LlamacppAdapter(
        client: client,
        environment: const {'LLAMACPP_HOST': 'http://127.0.0.1:8080'},
      ).collect();
      expect(paths, ['/v1/models', '/props']);
      expect(quota.ok, isTrue);
      expect(quota.provider, 'llamacpp');
      expect(quota.displayName, 'llama.cpp');
      expect(quota.isLocal, isTrue);
      expect(quota.models, hasLength(1));
      final model = quota.models.single;
      expect(model.id, 'qwen2.5-coder-14b-q4_k_m');
      expect(model.loaded, isTrue);
      expect(model.loadedStateKnown, isTrue);
      expect(model.contextTokens, 16384);
      expect(model.vision, isTrue);
      expect(quota.status, contains('15B'));
      expect(model.sizeBytes, 8988123136);
      expect(jsonEncode(quota.toJson()), isNot(contains('secret-user')));
      expect(jsonEncode(quota.toJson()), isNot(contains('secret-folder')));
    } finally {
      client.close();
    }
  });

  test('llamacppPropsFromJson strips host directory prefix from model_path',
      () {
    final posix = llamacppPropsFromJson({
      'model_path': '/home/alice/weights/coder.gguf',
      'default_generation_settings': {'n_ctx': 8192},
      'modalities': {'vision': false},
    });
    expect(posix, isNotNull);
    expect(posix!.modelAlias, 'coder.gguf');
    expect(posix.runningContext, 8192);
    expect(posix.vision, isFalse);

    final win = llamacppPropsFromJson({
      'model_path': r'D:\private\models\tiny.gguf',
    });
    expect(win, isNotNull);
    expect(win!.modelAlias, 'tiny.gguf');
  });

  test('router mode distinguishes loaded, unloaded, and unknown status values',
      () async {
    final payload = <String, dynamic>{
      'object': 'list',
      'data': [
        {
          'id': 'model-loaded',
          'status': {'value': 'loaded'},
          'meta': {'n_params': 3212749824, 'n_ctx_train': 8192},
        },
        {
          'id': 'model-unloaded',
          'status': {'value': 'unloaded'},
          'meta': {'n_params': 3212749824, 'n_ctx_train': 8192},
        },
        {
          'id': 'model-unknown',
          'meta': {'n_params': 3212749824, 'n_ctx_train': 8192},
        },
      ],
    };
    final parsedModels = llamacppModelsFromJson(payload)!;
    expect(parsedModels.first.param, '3.2B');
    final client = MockClient((request) async {
      if (request.url.path == '/v1/models') {
        return http.Response(jsonEncode(payload), 200);
      }
      return http.Response('not found', 404);
    });
    try {
      final quota = await LlamacppAdapter(
        client: client,
        environment: const {},
      ).collect();
      expect(quota.ok, isTrue);
      expect(quota.models, hasLength(3));
      final loaded = quota.models.firstWhere((m) => m.id == 'model-loaded');
      final unloaded = quota.models.firstWhere((m) => m.id == 'model-unloaded');
      final unknown = quota.models.firstWhere((m) => m.id == 'model-unknown');
      expect(loaded.loaded, isTrue);
      expect(loaded.loadedStateKnown, isTrue);
      expect(unloaded.loaded, isFalse);
      expect(unloaded.loadedStateKnown, isTrue);
      expect(unknown.loaded, isFalse);
      expect(unknown.loadedStateKnown, isFalse);
      expect(quota.status, contains('3.2B'));
    } finally {
      client.close();
    }
  });

  test('LlamacppAdapter refuses non-loopback runtime hosts without I/O',
      () async {
    var called = false;
    final client = MockClient((_) async {
      called = true;
      return http.Response('{}', 200);
    });
    try {
      final quota = await LlamacppAdapter(
        client: client,
        environment: const {'LLAMACPP_HOST': 'https://gpu.example.com:8080'},
      ).collect();
      expect(called, isFalse);
      expect(quota.ok, isTrue);
      expect(quota.status, 'configured host is not loopback');
      expect(quota.error, contains('non-loopback'));
      expect(quota.models, isEmpty);
      expect(isLocalRuntimeAvailableAt(quota, quota.asOf), isFalse);
    } finally {
      client.close();
    }
  });

  test('LlamacppAdapter refuses redirects and oversized responses fail-soft',
      () async {
    final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var targetReads = 0;
    final targetSub = target.listen((req) async {
      targetReads++;
      req.response.write('{}');
      await req.response.close();
    });
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final originSub = origin.listen((req) async {
      req.response.statusCode = HttpStatus.found;
      req.response.headers.set(
        HttpHeaders.locationHeader,
        'http://127.0.0.1:${target.port}/v1/models',
      );
      await req.response.close();
    });
    final client = http.Client();
    try {
      final redirected = await LlamacppAdapter(
        client: client,
        environment: {'LLAMACPP_HOST': 'http://127.0.0.1:${origin.port}'},
      ).collect();
      expect(redirected.ok, isFalse);
      expect(redirected.models, isEmpty);
      expect(targetReads, 0);

      final oversizeClient = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'data': [
              {'id': 'tiny'}
            ],
            'pad': 'a' * (localRuntimeMetadataMaxResponseBytes + 128),
          }),
          200,
        ),
      );
      addTearDown(oversizeClient.close);
      final oversized = await LlamacppAdapter(
        client: oversizeClient,
        environment: const {},
      ).collect();
      expect(oversized.ok, isFalse);
      expect(oversized.models, isEmpty);
    } finally {
      client.close();
      await origin.close(force: true);
      await target.close(force: true);
      await originSub.cancel();
      await targetSub.cancel();
    }
  });

  test(
      'LlamacppAdapter does not reuse n_ctx_train as running context for loaded models',
      () async {
    final client = MockClient((req) async {
      if (req.url.path == '/v1/models') {
        return http.Response(
          jsonEncode({
            'data': [
              {
                'id': 'loaded-model',
                'status': {'value': 'loaded'},
                'meta': {'n_params': 3212749824, 'n_ctx_train': 131072},
              },
              {
                'id': 'unloaded-model',
                'status': {'value': 'unloaded'},
                'meta': {'n_params': 3212749824, 'n_ctx_train': 131072},
              },
            ],
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });
    try {
      final quota = await LlamacppAdapter(client: client, environment: const {})
          .collect();
      final byId = {for (final m in quota.models) m.id: m};
      expect(byId['loaded-model']!.loaded, isTrue);
      expect(byId['loaded-model']!.loadedStateKnown, isTrue);
      expect(byId['loaded-model']!.contextTokens, isNull);
      expect(byId['unloaded-model']!.loaded, isFalse);
      expect(byId['unloaded-model']!.loadedStateKnown, isTrue);
      expect(byId['unloaded-model']!.contextTokens, 131072);
    } finally {
      client.close();
    }
  });

  test('LlamacppAdapter applies props running context only to matched alias',
      () async {
    final client = MockClient((req) async {
      if (req.url.path == '/v1/models') {
        return http.Response(
          jsonEncode({
            'data': [
              {
                'id': 'loaded-a',
                'status': {'value': 'loaded'},
                'meta': {'n_ctx_train': 131072},
              },
              {
                'id': 'loaded-b',
                'status': {'value': 'loaded'},
                'meta': {'n_ctx_train': 65536},
              },
            ],
          }),
          200,
        );
      }
      if (req.url.path == '/props') {
        return http.Response(
          jsonEncode({
            'model_alias': 'loaded-a',
            'default_generation_settings': {'n_ctx': 8192},
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });
    try {
      final quota = await LlamacppAdapter(client: client, environment: const {})
          .collect();
      final byId = {for (final m in quota.models) m.id: m};
      expect(byId['loaded-a']!.contextTokens, 8192);
      expect(byId['loaded-b']!.loaded, isTrue);
      expect(byId['loaded-b']!.contextTokens, isNull);
    } finally {
      client.close();
    }
  });
}
