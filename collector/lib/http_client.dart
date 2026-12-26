import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'tls_policy.dart';

/// Cancels one metadata request, including its response body, at its deadline.
///
/// The caller retains ownership of [client]. Track this original future when a
/// guard must remain held until settlement; a caller timeout alone cannot cancel
/// a custom client that ignores the abort trigger.
/// [maxResponseBytes] bounds body accumulation before decoding. Local runtimes
/// also disable [followRedirects] so a metadata path cannot change its scope.
Future<http.Response> sendMetadataRequest(
  http.Client client,
  Uri uri, {
  String method = 'GET',
  Map<String, String> headers = const {},
  String? body,
  bool followRedirects = false,
  int? maxResponseBytes = 2 * 1024 * 1024,
  required Duration timeout,
  TlsKeyExchangeProfile? tlsProfile,
  TlsKeyExchangeInspector? tlsInspector,
  SecurityContext? tlsSecurityContext,
}) async {
  if (timeout.inMicroseconds <= 0) {
    throw ArgumentError.value(timeout, 'timeout', 'must be positive');
  }
  if (maxResponseBytes != null && maxResponseBytes <= 0) {
    throw ArgumentError.value(
        maxResponseBytes, 'maxResponseBytes', 'must be positive');
  }
  final abort = Completer<void>();
  var expired = false;
  final timer = Timer(timeout, () {
    expired = true;
    if (!abort.isCompleted) abort.complete();
  });
  try {
    await enforceRemoteTlsPolicy(
      uri,
      profile: tlsProfile,
      inspector: tlsInspector,
      securityContext: tlsSecurityContext,
      timeout: timeout,
    );
    final request =
        http.AbortableRequest(method, uri, abortTrigger: abort.future)
          ..followRedirects = followRedirects
          ..headers.addAll(headers);
    if (body != null) request.body = body;
    final streamed = await client.send(request);
    final http.Response response;
    if (maxResponseBytes == null) {
      response = await http.Response.fromStream(streamed);
    } else {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in streamed.stream) {
        if (chunk.length > maxResponseBytes - bytes.length) {
          if (!abort.isCompleted) abort.complete();
          throw http.ClientException(
              'provider metadata response too large', uri);
        }
        bytes.add(chunk);
      }
      response = http.Response.bytes(
        bytes.takeBytes(),
        streamed.statusCode,
        request: streamed.request,
        headers: streamed.headers,
        isRedirect: streamed.isRedirect,
        persistentConnection: streamed.persistentConnection,
        reasonPhrase: streamed.reasonPhrase,
      );
    }
    if (expired) throw TimeoutException('provider metadata deadline');
    return response;
  } on http.RequestAbortedException {
    if (expired) throw TimeoutException('provider metadata deadline');
    rethrow;
  } finally {
    timer.cancel();
  }
}

/// A single process-wide HTTP client for provider-metadata reads.
///
/// The top-level `http.get` / `http.post` helpers create and discard a client
/// on every call, so each read opens a fresh DNS, TCP, and TLS connection with
/// no reuse. A concurrent fleet poll then opens many cold connections at once,
/// and the heavier endpoints (behind Cloudflare or Google front ends) can miss
/// their timeout during that burst even though the same call is fast in
/// isolation. Reusing one pooled, keep-alive client lets connections stay warm
/// and lets a multi-call adapter (a load-then-fetch sequence) reuse a single
/// connection. Long-lived surfaces keep it for their process lifetime, while
/// one-shot entrypoints close it after their final read so keep-alive sockets do
/// not delay process exit. Adapters still accept an injected client for tests.
http.Client? _sharedHttpClient;
http.Client? _sharedLoopbackHttpClient;
bool _sharedHttpClientRetired = false;

http.Client get sharedHttpClient {
  if (_sharedHttpClientRetired) {
    throw StateError('shared HTTP client has been retired');
  }
  return _sharedHttpClient ??= http.Client();
}

/// Process-wide HTTP client for loopback local-runtime probes only.
///
/// Forces direct connections so `HTTP_PROXY` / `HTTPS_PROXY` and OS proxy
/// settings cannot hijack loopback Ollama, LM Studio, Lemonade, or llama.cpp
/// metadata reads.
http.Client get sharedLoopbackHttpClient {
  if (_sharedHttpClientRetired) {
    throw StateError('shared HTTP client has been retired');
  }
  if (!identical(Zone.current, Zone.root)) {
    final zoned = http.Client();
    if (zoned is! IOClient) {
      // Preserve `http.runWithClient` test overrides (for example MockClient)
      // without caching zone-scoped clients across separate test zones.
      return zoned;
    }
    zoned.close();
  }
  return _sharedLoopbackHttpClient ??= IOClient(
    HttpClient()..findProxy = (_) => 'DIRECT',
  );
}

/// Whether [retireSharedHttpClient] has closed the pool for this isolate.
bool get isSharedHttpClientRetired => _sharedHttpClientRetired;

/// Releases pooled keep-alive connections held by a completed entrypoint.
///
/// The next read creates a fresh client. That keeps repeated in-process CLI
/// calls and tests safe while still letting the desktop and servers reuse one
/// client for as long as they run. MCP shutdown uses [retireSharedHttpClient]
/// instead so a late snapshot cannot open a new pool after the entrypoint
/// returns.
void closeSharedHttpClient() {
  final client = _sharedHttpClient;
  _sharedHttpClient = null;
  final loopback = _sharedLoopbackHttpClient;
  _sharedLoopbackHttpClient = null;
  client?.close();
  loopback?.close();
}

/// Closes the pooled client and refuses recreation in this isolate.
///
/// A bounded MCP drain can return while an already-started snapshot is still
/// finishing. Retirement makes that continuation fail closed rather than
/// restarting keep-alive sockets the process is trying to leave.
void retireSharedHttpClient() {
  _sharedHttpClientRetired = true;
  closeSharedHttpClient();
}

/// Restores [sharedHttpClient] after a test that retired the pool.
void resetSharedHttpClientForTesting() {
  var assertsEnabled = false;
  assert(() {
    assertsEnabled = true;
    return true;
  }());
  if (!assertsEnabled) {
    throw UnsupportedError('test HTTP client reset is unavailable in release');
  }
  _sharedHttpClientRetired = false;
  closeSharedHttpClient();
}
