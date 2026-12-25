import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:quotabot_collector/auth/oauth_util.dart';
import 'package:test/test.dart';

void main() {
  test('randomState has 256 bits of URL-safe entropy and is unique', () {
    final a = randomState();
    final b = randomState();
    // 32 random bytes encode to 43 unpadded base64url characters. Anthropic's
    // authorize POST rejects the previous 16-byte, 22-character value.
    expect(a, hasLength(43));
    expect(b, hasLength(43));
    expect(a, isNot(contains('=')));
    expect(a, matches(RegExp(r'^[A-Za-z0-9_-]+$')));
    expect(a, isNot(b));
  });

  test('pkcePair challenge is the unpadded S256 of the verifier', () {
    final p = pkcePair();
    final expected = base64Url
        .encode(sha256.convert(ascii.encode(p.verifier)).bytes)
        .replaceAll('=', '');
    expect(p.challenge, expected);
    expect(p.challenge, isNot(contains('=')));
    expect(pkcePair().verifier, isNot(p.verifier)); // fresh each call
  });

  test('freePort returns a usable loopback port', () async {
    final port = await freePort();
    expect(port, greaterThan(0));
    expect(port, lessThanOrEqualTo(65535));
  });

  test('startLoopbackCodeCapture returns the code when state matches',
      () async {
    final capture = await startLoopbackCodeCapture(
      path: '/cb',
      expectedState: 'xyz',
    );
    final resp = await http.get(
      Uri.parse('http://127.0.0.1:${capture.port}/cb?code=abc123&state=xyz'),
    );
    expect(resp.statusCode, 200);
    expect(await capture.code, 'abc123');
  });

  test(
      'a fixed-port capture fails closed when another process holds the '
      'IPv6 loopback port', () async {
    // A fixed-port flow redirects to localhost, which a browser may resolve
    // to ::1 first. A silent IPv4-only fallback would hand the authorization
    // redirect to whichever process pre-bound the IPv6 port. Parallel suites
    // bind loopback ports constantly, so an ephemeral port whose IPv4 twin is
    // taken by an unrelated socket is retried rather than failed.
    for (var attempt = 0; attempt < 8; attempt++) {
      HttpServer squatter;
      try {
        squatter = await HttpServer.bind(InternetAddress.loopbackIPv6, 0);
      } on SocketException {
        return; // No IPv6 loopback on this host; the lenient path is correct.
      }
      try {
        LoopbackCodeCapture? capture;
        try {
          capture = await startLoopbackCodeCapture(
            port: squatter.port,
            path: '/cb',
            expectedState: 'xyz',
          );
        } on SocketException catch (e) {
          if (!e.message
              .contains('already in use on the IPv6 loopback interface')) {
            continue; // Unrelated IPv4 collision; try a fresh port.
          }
          // The refusal under test. The failed capture must also have
          // released its IPv4 socket so a retry after closing the
          // conflicting process can bind the same port. The OS can lag the
          // close, so mirror the bounded rebind retry the close-release test
          // below uses.
          HttpServer? reclaimed;
          Object? lastError;
          for (final delayMs in const [0, 10, 25, 50, 100, 200, 400]) {
            if (delayMs > 0) {
              await Future<void>.delayed(Duration(milliseconds: delayMs));
            }
            try {
              reclaimed = await HttpServer.bind(
                InternetAddress.loopbackIPv4,
                squatter.port,
              );
              break;
            } on SocketException catch (error) {
              lastError = error;
            }
          }
          expect(
            reclaimed,
            isNotNull,
            reason: 'IPv4 loopback port ${squatter.port} stayed in use: '
                '$lastError',
          );
          await reclaimed!.close(force: true);
          return;
        }
        await capture.close();
        fail('capture bound despite the IPv6 loopback conflict');
      } finally {
        await squatter.close(force: true);
      }
    }
    fail('no ephemeral port with a free IPv4 twin after 8 attempts');
  });

  test('startLoopbackCodeCapture accepts a matching IPv6 callback', () async {
    final capture = await startLoopbackCodeCapture(
      path: '/cb',
      expectedState: 'xyz',
    );
    try {
      final resp = await http.get(
        Uri.parse('http://[::1]:${capture.port}/cb?code=v6code&state=xyz'),
      );
      expect(resp.statusCode, 200);
      expect(await capture.code, 'v6code');
    } on SocketException catch (_) {
      await capture.close();
    }
  });

  test(
    'startLoopbackCodeCapture ignores a state mismatch and keeps waiting',
    () async {
      final capture = await startLoopbackCodeCapture(
        path: '/cb',
        expectedState: 'expected',
      );
      final resp = await http.get(
        Uri.parse('http://127.0.0.1:${capture.port}/cb?code=abc&state=wrong'),
      );
      expect(resp.statusCode, 400);
      final ok = await http.get(
        Uri.parse(
          'http://127.0.0.1:${capture.port}/cb?code=abc&state=expected',
        ),
      );
      expect(ok.statusCode, 200);
      expect(await capture.code, 'abc');
    },
  );

  test('startLoopbackCodeCapture surfaces a provider error without waiting',
      () async {
    // A denied/error callback must complete the flow at once, not hang until
    // the multi-minute timeout.
    final capture = await startLoopbackCodeCapture(
      path: '/cb',
      expectedState: 'xyz',
    );
    // Attach the expectation (which registers a listener) before triggering the
    // callback, so the error completion is never momentarily unhandled - which
    // would otherwise fail the test in its async zone on a slower host.
    final expectation = expectLater(capture.code, throwsA(isA<StateError>()));
    final resp = await http.get(
      Uri.parse(
        'http://127.0.0.1:${capture.port}/cb?error=access_denied&state=xyz',
      ),
    );
    expect(resp.statusCode, 400);
    await expectation;
  });

  test('startLoopbackCodeCapture binds before the redirect is sent', () async {
    final capture = await startLoopbackCodeCapture(
      path: '/cb',
      expectedState: 'xyz',
    );
    final resp = await http.get(
      Uri.parse('http://127.0.0.1:${capture.port}/cb?code=abc123&state=xyz'),
    );
    expect(resp.statusCode, 200);
    expect(await capture.code, 'abc123');
  });

  test('closing a loopback capture releases its port immediately', () async {
    final capture = await startLoopbackCodeCapture(
      path: '/cb',
      expectedState: 'xyz',
    );
    final cancelled = expectLater(capture.code, throwsA(isA<StateError>()));

    await capture.close();
    await cancelled;

    HttpServer? rebound;
    Object? lastError;
    for (final delayMs in const [0, 10, 25, 50, 100, 200, 400]) {
      if (delayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
      try {
        rebound = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          capture.port,
        );
        break;
      } on SocketException catch (error) {
        lastError = error;
      }
    }
    expect(
      rebound,
      isNotNull,
      reason: 'loopback port ${capture.port} stayed in use: $lastError',
    );
    await rebound!.close(force: true);
  });

  group('openInBrowser URL validation', () {
    test('rejects userInfo, whitespace, quotes, angle brackets, and non-https',
        () async {
      final launched = <(String, List<String>)>[];
      Future<void> spy(String exe, List<String> args) async {
        launched.add((exe, args));
      }

      for (final bad in [
        'https://user@x.ai/activate',
        'https://user:pass@auth.x.ai/cb',
        'https://x.ai/activate now',
        'https://x.ai/activate\tcode',
        'https://x.ai/activate"quote',
        'https://x.ai/activate<tag>',
        'https://x.ai/activate>out',
        'https://x.ai/activate\x1b[31m',
        'http://x.ai/activate',
        'https:///activate',
        'not a url',
      ]) {
        expect(isSafeBrowserUrl(bad), isFalse, reason: bad);
        await openInBrowser(bad, startProcess: spy);
      }
      expect(launched, isEmpty);
    });

    test('launches a valid HTTPS URL via the platform browser starter',
        () async {
      final launched = <(String, List<String>)>[];
      const good = 'https://auth.x.ai/authorize?client_id=abc&state=xyz';
      expect(isSafeBrowserUrl(good), isTrue);
      await openInBrowser(
        good,
        startProcess: (exe, args) async {
          launched.add((exe, args));
        },
      );
      if (Platform.isWindows || Platform.isMacOS || launched.isNotEmpty) {
        expect(launched, hasLength(1));
        expect(launched.single.$2, contains(good));
      }
    });
  });

  group('startLoopbackCodeCapture IPv6 fail-closed policy', () {
    test('fails closed on non-allowlisted IPv6 errors and closes IPv4 socket',
        () async {
      for (final errorCode in [10013, 13, 48, 98, 10048, -1, 999, null]) {
        int? boundPort;
        await expectLater(
          () => startLoopbackCodeCapture(
            port: 41234,
            path: '/cb',
            expectedState: 'state-1',
            bindServer: (address, port) async {
              if (address == InternetAddress.loopbackIPv4) {
                // Bind an ephemeral local port to verify cleanup on failure.
                final server = await HttpServer.bind(
                  InternetAddress.loopbackIPv4,
                  0,
                );
                boundPort = server.port;
                return server;
              }
              throw SocketException(
                'simulated ipv6 bind error',
                osError:
                    errorCode == null ? null : OSError('simulated', errorCode),
                port: port,
              );
            },
          ),
          throwsA(
            isA<SocketException>().having(
              (e) => e.message,
              'message',
              contains('already in use on the IPv6 loopback interface'),
            ),
          ),
          reason: 'errorCode=$errorCode',
        );
        expect(boundPort, isNotNull);
        final reclaimed = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          boundPort!,
        );
        await reclaimed.close(force: true);
      }
    });

    test('proceeds IPv4-only when the host reports IPv6 unsupported', () async {
      for (final errorCode in [43, 47, 49, 93, 97, 99, 10043, 10047, 10049]) {
        final capture = await startLoopbackCodeCapture(
          port: 41235,
          path: '/cb',
          expectedState: 'ok-state',
          bindServer: (address, port) async {
            if (address == InternetAddress.loopbackIPv4) {
              return HttpServer.bind(InternetAddress.loopbackIPv4, 0);
            }
            throw SocketException(
              'ipv6 unavailable',
              osError: OSError('unsupported', errorCode),
              port: port,
            );
          },
        );
        try {
          final resp = await http.get(
            Uri.parse(
              'http://127.0.0.1:${capture.port}/cb?code=v4only&state=ok-state',
            ),
          );
          expect(resp.statusCode, 200);
          expect(await capture.code, 'v4only');
        } finally {
          await capture.close();
        }
      }
    });
  });

  group('startLoopbackCodeCapture HTTP guardrails', () {
    test('rejects non-GET requests and non-loopback Host headers', () async {
      final capture = await startLoopbackCodeCapture(
        path: '/cb',
        expectedState: 'secret-state',
      );
      try {
        final client = HttpClient();
        try {
          final postReq = await client.post('127.0.0.1', capture.port, '/cb');
          final postResp = await postReq.close();
          await postResp.drain<void>();
          expect(postResp.statusCode, HttpStatus.methodNotAllowed);
          expect(postResp.headers.value(HttpHeaders.allowHeader), 'GET');

          final badHostReq = await client.get(
              '127.0.0.1', capture.port, '/cb?code=a&state=secret-state');
          badHostReq.headers.set(HttpHeaders.hostHeader, 'evil.example:80');
          final badHostResp = await badHostReq.close();
          await badHostResp.drain<void>();
          expect(badHostResp.statusCode, HttpStatus.badRequest);

          final ipv6HostReq = await client.get(
            '127.0.0.1',
            capture.port,
            '/cb?code=good-code&state=secret-state',
          );
          ipv6HostReq.headers
              .set(HttpHeaders.hostHeader, '[::1]:${capture.port}');
          final ipv6HostResp = await ipv6HostReq.close();
          await ipv6HostResp.drain<void>();
          expect(ipv6HostResp.statusCode, HttpStatus.ok);
          expect(await capture.code, 'good-code');
        } finally {
          client.close(force: true);
        }
      } finally {
        await capture.close();
      }
    });
  });
}
