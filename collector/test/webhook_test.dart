import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:quotabot_collector/webhook.dart';
import 'package:test/test.dart';

void main() {
  group('isLoopbackUrl', () {
    test('accepts loopback hosts', () {
      expect(isLoopbackUrl('http://127.0.0.1:9000/quota'), isTrue);
      expect(isLoopbackUrl('http://localhost:8080'), isTrue);
      expect(isLoopbackUrl('http://127.5.6.7/x'), isTrue); // all of 127/8
      expect(isLoopbackUrl('http://[::1]:9000'), isTrue);
    });

    test('rejects external, userInfo, empty-host, and malformed hosts', () {
      expect(isLoopbackUrl('https://hooks.slack.com/services/x'), isFalse);
      expect(isLoopbackUrl('http://192.168.1.5:9000'), isFalse);
      expect(isLoopbackUrl('http://example.com'), isFalse);
      expect(isLoopbackUrl('not a url'), isFalse);
      expect(isLoopbackUrl('ftp://127.0.0.1'), isFalse); // wrong scheme
      expect(isLoopbackUrl('http://user@127.0.0.1:9000/quota'), isFalse);
      expect(isLoopbackUrl('http://user:pass@localhost:8080'), isFalse);
      expect(isLoopbackUrl('http://127.0.0.1@evil.com/hook'), isFalse);
      expect(isLoopbackUrl('http:///quota'), isFalse);
    });
  });

  group('postAlert', () {
    final payload = {'schema': 'quotabot.alert.v1', 'provider': 'codex'};

    test('refuses a non-loopback host unless external is allowed', () async {
      final r = await postAlert('https://example.com/hook', payload);
      expect(r.ok, isFalse);
      expect(r.error, contains('loopback'));
    });

    test('rejects an invalid url', () async {
      final r = await postAlert('not a url', payload);
      expect(r.ok, isFalse);
    });

    test('posts JSON to a loopback host and reports success', () async {
      Map<String, String>? sentHeaders;
      String? sentBody;
      final client = MockClient((req) {
        sentHeaders = req.headers;
        sentBody = req.body;
        return http.Response('ok', 200);
      });
      final r = await postAlert('http://127.0.0.1:9000/quota', payload,
          client: client);
      expect(r.ok, isTrue);
      expect(r.statusCode, 200);
      expect(sentHeaders?['content-type'], contains('application/json'));
      expect(sentBody, contains('quotabot.alert.v1'));
    });

    test('rejects urls with userInfo or empty host even when external allowed',
        () async {
      var called = false;
      final client = MockClient((_) {
        called = true;
        return http.Response('ok', 200);
      });
      for (final badUrl in [
        'http://user@127.0.0.1:9000/quota',
        'http://127.0.0.1@evil.com/hook',
        'https://user:pass@example.com/hook',
        'http:///quota',
        'https:///hook',
      ]) {
        for (final allowExternal in [false, true]) {
          final r = await postAlert(
            badUrl,
            payload,
            allowExternal: allowExternal,
            client: client,
          );
          expect(r.ok, isFalse, reason: '$badUrl external=$allowExternal');
          expect(
            r.error,
            'invalid webhook url',
            reason: '$badUrl external=$allowExternal',
          );
        }
      }
      expect(called, isFalse);
    });

    test(
        'posts to an external host only when allowed and never follows redirects',
        () async {
      bool? followsRedirects;
      final client = MockClient((request) {
        followsRedirects = request.followRedirects;
        return http.Response('', 204);
      });
      final r = await postAlert('https://example.com/hook', payload,
          allowExternal: true, client: client);
      expect(r.ok, isTrue);
      expect(r.statusCode, 204);
      expect(followsRedirects, isFalse);
    });

    test('reports a non-2xx response as failure', () async {
      final client = MockClient((_) => http.Response('nope', 500));
      final r =
          await postAlert('http://127.0.0.1:9000', payload, client: client);
      expect(r.ok, isFalse);
      expect(r.statusCode, 500);
    });

    test('does not buffer or wait for the webhook response body', () async {
      final cancelled = Completer<void>();
      final controller = StreamController<List<int>>(
        onCancel: () {
          if (!cancelled.isCompleted) cancelled.complete();
        },
      );
      final client = _StreamClient(
        (request) => http.StreamedResponse(
          controller.stream,
          HttpStatus.noContent,
          request: request,
        ),
      );

      final r = await postAlert(
        'http://127.0.0.1:9000',
        payload,
        client: client,
      ).timeout(const Duration(seconds: 1));

      expect(r.ok, isTrue);
      expect(r.statusCode, HttpStatus.noContent);
      await cancelled.future.timeout(const Duration(seconds: 1));
      await controller.close();
    });

    test('uses one deadline for headers and response cancellation', () async {
      final client = _DeadlineClient();
      addTearDown(client.dispose);
      final stopwatch = Stopwatch()..start();
      final resultFuture = postAlert(
        'http://127.0.0.1:9000',
        payload,
        timeout: const Duration(milliseconds: 600),
        client: client,
      );

      await Future<void>.delayed(const Duration(milliseconds: 250));
      client.releaseResponse();
      await client.cancellationStarted.future.timeout(
        const Duration(milliseconds: 150),
      );
      final result = await resultFuture.timeout(const Duration(seconds: 1));
      stopwatch.stop();

      expect(result.ok, isFalse);
      expect(result.error, 'transport failure');
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(500));
      expect(stopwatch.elapsedMilliseconds, lessThan(750));
    });

    test('refuses to follow a loopback redirect to another destination',
        () async {
      bool? followsRedirects;
      final client = MockClient((request) {
        followsRedirects = request.followRedirects;
        return http.Response(
          '',
          307,
          headers: {'location': 'https://example.com/collect'},
        );
      });

      final r = await postAlert(
        'http://127.0.0.1:9000/quota',
        payload,
        client: client,
      );

      expect(followsRedirects, isFalse);
      expect(r.ok, isFalse);
      expect(r.statusCode, 307);
    });

    test('a loopback redirect never reaches its destination', () async {
      var destinationRequests = 0;
      final destination =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final redirector = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await redirector.close(force: true);
        await destination.close(force: true);
      });
      destination.listen((request) async {
        destinationRequests++;
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });
      redirector.listen((request) async {
        request.response
          ..statusCode = HttpStatus.seeOther
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${destination.port}/collect',
          );
        await request.response.close();
      });

      final r = await postAlert(
        'http://127.0.0.1:${redirector.port}/quota',
        payload,
      );

      expect(r.ok, isFalse);
      expect(r.statusCode, HttpStatus.seeOther);
      expect(destinationRequests, 0);
    });

    test('external webhook refuses 3xx redirect to another destination',
        () async {
      var destinationRequests = 0;
      final destination =
          await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final redirector = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await redirector.close(force: true);
        await destination.close(force: true);
      });
      destination.listen((request) async {
        destinationRequests++;
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });
      redirector.listen((request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${destination.port}/metadata',
          );
        await request.response.close();
      });

      final r = await postAlert(
        'http://127.0.0.1:${redirector.port}/hook',
        payload,
        allowExternal: true,
      );

      expect(r.ok, isFalse);
      expect(r.statusCode, HttpStatus.found);
      expect(destinationRequests, 0);
    });

    test('triggers AbortableRequest cancellation when timeout elapses',
        () async {
      final aborted = Completer<void>();
      final client = _AbortObservingClient((request) async {
        expect(request, isA<http.AbortableRequest>());
        final abortTrigger = (request as http.AbortableRequest).abortTrigger;
        expect(abortTrigger, isNotNull);
        await abortTrigger;
        if (!aborted.isCompleted) aborted.complete();
        throw http.RequestAbortedException(request.url);
      });

      final r = await postAlert(
        'http://127.0.0.1:9000/quota',
        payload,
        timeout: const Duration(milliseconds: 50),
        client: client,
      );

      await aborted.future.timeout(const Duration(seconds: 1));
      expect(r.ok, isFalse);
      expect(r.error, 'transport failure');
    });

    test('loopback webhook bypasses ambient HTTP proxy with DIRECT routing',
        () async {
      var targetRequests = 0;
      var proxyRequests = 0;
      final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await target.close(force: true);
        await proxy.close(force: true);
      });
      target.listen((request) async {
        targetRequests++;
        await request.drain<void>();
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });
      proxy.listen((request) async {
        proxyRequests++;
        await request.drain<void>();
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
      });

      final result = await HttpOverrides.runZoned(
        () => postAlert('http://127.0.0.1:${target.port}/quota', payload),
        findProxyFromEnvironment: (_, __) => 'PROXY 127.0.0.1:${proxy.port}',
      );

      expect(result.ok, isTrue);
      expect(result.statusCode, HttpStatus.noContent);
      expect(targetRequests, 1);
      expect(proxyRequests, 0);
    });

    test('never exposes transport exception details', () async {
      final client = MockClient(
        (_) => throw Exception('QB_WEBHOOK_SECRET_SENTINEL'),
      );
      final r =
          await postAlert('http://127.0.0.1:9000', payload, client: client);
      expect(r.ok, isFalse);
      expect(r.error, 'transport failure');
      expect(r.error, isNot(contains('QB_WEBHOOK_SECRET_SENTINEL')));
    });
  });
}

/// A minimal stand-in for `http.Client` that answers each request with the
/// caller-supplied handler, so webhook delivery is tested without a socket.
class MockClient extends http.BaseClient {
  final http.Response Function(http.Request) handler;
  MockClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final req = request as http.Request;
    final resp = handler(req);
    return http.StreamedResponse(
      Stream.value(resp.bodyBytes),
      resp.statusCode,
      headers: resp.headers,
      request: request,
    );
  }
}

class _StreamClient extends http.BaseClient {
  final http.StreamedResponse Function(http.BaseRequest) handler;
  _StreamClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      handler(request);
}

class _AbortObservingClient extends http.BaseClient {
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;
  _AbortObservingClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      handler(request);
}

class _DeadlineClient extends http.BaseClient {
  final cancellationStarted = Completer<void>();
  final _cancellationFinished = Completer<void>();
  final _response = Completer<http.StreamedResponse>();
  late final StreamController<List<int>> _controller;
  http.BaseRequest? _request;

  _DeadlineClient() {
    _controller = StreamController<List<int>>(
      onCancel: () {
        if (!cancellationStarted.isCompleted) {
          cancellationStarted.complete();
        }
        return _cancellationFinished.future;
      },
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    _request = request;
    return _response.future;
  }

  void releaseResponse() {
    _response.complete(
      http.StreamedResponse(
        _controller.stream,
        HttpStatus.noContent,
        request: _request,
      ),
    );
  }

  Future<void> dispose() async {
    if (!_cancellationFinished.isCompleted) {
      _cancellationFinished.complete();
    }
    await _controller.close();
  }
}
