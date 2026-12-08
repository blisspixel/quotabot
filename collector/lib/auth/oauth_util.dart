import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../models.dart';
import '../util.dart';

/// PKCE verifier/challenge pair (RFC 7636, S256).
typedef Pkce = ({String verifier, String challenge});

/// A bound one-shot loopback capture and the port it is listening on.
typedef LoopbackCodeCapture = ({
  int port,
  Future<String> code,
  Future<void> Function() close,
});

final _rng = Random.secure();

String _randomUrlSafe(int bytes) {
  final b = List<int>.generate(bytes, (_) => _rng.nextInt(256));
  return base64Url.encode(b).replaceAll('=', '');
}

/// A 256-bit random opaque string for the OAuth `state` parameter.
///
/// Keep this at 32 bytes: Anthropic's authorize POST rejects the shorter
/// 16-byte, 22-character state that quotabot used previously.
String randomState() => _randomUrlSafe(32);

/// Generates a PKCE verifier and its S256 challenge.
Pkce pkcePair() {
  final verifier = _randomUrlSafe(32);
  final challenge = base64Url
      .encode(sha256.convert(ascii.encode(verifier)).bytes)
      .replaceAll('=', '');
  return (verifier: verifier, challenge: challenge);
}

/// Binds an ephemeral port, returns it, and releases it for the OAuth server.
Future<int> freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

/// Opens [url] in the user's default browser (best effort).
Future<void> openInBrowser(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !uri.isScheme('https') ||
      uri.host.isEmpty ||
      stripTerminalControl(url) != url) {
    return;
  }
  try {
    if (Platform.isWindows) {
      // Use System32 rundll32 to avoid cmd.exe parsing issues with & and other
      // chars in OAuth URLs, and avoid Windows CWD executable hijacking.
      await Process.run(
        resolveWindowsSystemExecutable(r'System32\rundll32.exe'),
        ['url.dll,FileProtocolHandler', url],
      );
    } else if (Platform.isMacOS) {
      await Process.run('open', [url]);
    } else {
      await Process.run('xdg-open', [url]);
    }
  } catch (_) {
    // The caller prints the URL as fallback.
  }
}

/// Runs a one-shot loopback server on [port], waits for the OAuth redirect,
/// validates `state`, and returns the authorization `code`. Times out after
/// five minutes.
Future<String> captureLoopbackCode({
  required int port,
  required String path,
  required String expectedState,
}) async {
  final capture = await startLoopbackCodeCapture(
    port: port,
    path: path,
    expectedState: expectedState,
  );
  return capture.code;
}

/// Binds a one-shot loopback capture on an OS-selected port and keeps it bound.
/// Use this for OAuth login flows so another local process cannot win the port
/// between choosing it and opening the browser.
Future<LoopbackCodeCapture> startLoopbackCodeCapture({
  int port = 0,
  required String path,
  required String expectedState,
}) async {
  final ipv4 = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
  HttpServer? ipv6;
  try {
    ipv6 = await HttpServer.bind(InternetAddress.loopbackIPv6, ipv4.port);
  } on SocketException catch (e) {
    // A fixed-port flow redirects to a hostname (localhost), which a browser
    // may resolve to ::1 first. If another local process already holds the
    // IPv6 loopback port, continuing IPv4-only would silently hand that
    // process the authorization redirect, so a bind conflict fails the login
    // instead. A host without IPv6 loopback still proceeds IPv4-only, and an
    // OS-chosen port (port 0) keeps the lenient behavior because its flows
    // redirect to the literal 127.0.0.1. 48/98/10048 are EADDRINUSE on macOS,
    // Linux, and Windows; -1 is the Dart VM's in-process duplicate-bind
    // signal, the same conflict raised before reaching the OS.
    const addressInUse = {48, 98, 10048, -1};
    if (port != 0 && addressInUse.contains(e.osError?.errorCode)) {
      await ipv4.close(force: true);
      throw SocketException(
        'port $port is already in use on the IPv6 loopback interface; close '
        'the process holding it and retry the login',
        osError: e.osError,
        port: port,
      );
    }
    ipv6 = null;
  }
  final servers = [ipv4, if (ipv6 != null) ipv6];
  final capture = _captureFromServers(
    servers,
    path: path,
    expectedState: expectedState,
  );
  return (
    port: ipv4.port,
    code: capture.code,
    close: capture.close,
  );
}

({Future<String> code, Future<void> Function() close}) _captureFromServers(
  List<HttpServer> servers, {
  required String path,
  required String expectedState,
}) {
  final completer = Completer<String>();
  final subscriptions = <StreamSubscription<HttpRequest>>[];
  late final Future<String> code;
  var closed = false;

  Future<void> closeOnce() async {
    if (closed) return;
    closed = true;
    for (final sub in subscriptions) {
      await sub.cancel();
    }
    for (final server in servers) {
      await server.close(force: true);
    }
  }

  Future<void> cancel() async {
    if (!completer.isCompleted) {
      // Register an error listener before cancellation so callers that are
      // unwinding before they awaited [code] do not leave an unhandled future.
      unawaited(code.then<void>((_) {}, onError: (_, __) {}));
      completer.completeError(
        StateError('authorization callback capture cancelled'),
      );
    }
    await closeOnce();
  }

  Future<void> handle(HttpRequest req) async {
    if (req.uri.path != path) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    final code = req.uri.queryParameters['code'];
    final state = req.uri.queryParameters['state'];
    final error = req.uri.queryParameters['error'];
    // A provider error (for example the user denying consent) echoes state per
    // RFC 6749, so surface it at once instead of waiting out the full timeout.
    // The error code is not secret.
    if (error != null && state == expectedState) {
      req.response
        ..statusCode = 400
        ..headers.contentType = ContentType.html
        ..write('<html><body>Authorization failed. '
            'You can close this tab.</body></html>');
      await req.response.close();
      if (!completer.isCompleted) {
        final safeError = stripTerminalControl(error).trim();
        final boundedError = safeError.length <= 120
            ? safeError
            : '${safeError.substring(0, 120)}...';
        completer.completeError(
          StateError('authorization failed: $boundedError'),
        );
      }
      return;
    }
    final ok = code != null && state == expectedState;
    req.response
      ..statusCode = ok ? 200 : 400
      ..headers.contentType = ContentType.html
      ..write(
        ok
            ? '<html><body style="font-family:sans-serif;padding:40px">'
                '<h2>quotabot is connected.</h2>'
                'You can close this tab and return to the terminal.</body></html>'
            : '<html><body>Authorization failed. You can close this tab.</body></html>',
      );
    await req.response.close();
    if (ok && !completer.isCompleted) {
      completer.complete(code);
    }
  }

  for (final server in servers) {
    subscriptions.add(server.listen(handle));
  }

  code = completer.future
      .timeout(const Duration(minutes: 5))
      .whenComplete(closeOnce);
  return (code: code, close: cancel);
}
