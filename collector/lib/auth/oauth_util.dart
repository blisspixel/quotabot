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

/// Signature for launching a detached OS browser command. Tests pass a fake.
typedef BrowserProcessStarter = Future<void> Function(
  String executable,
  List<String> arguments,
);

/// Signature for binding a loopback HTTP server. Tests pass a fake.
typedef LoopbackServerBinder = Future<HttpServer> Function(
  InternetAddress address,
  int port,
);

/// Whether [url] is an HTTPS URL safe to pass to an OS browser launcher.
bool isSafeBrowserUrl(String url) {
  final uri = Uri.tryParse(url);
  return uri != null &&
      uri.isScheme('https') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      stripTerminalControl(url) == url &&
      !RegExp(r'[\s"<>]').hasMatch(url);
}

/// Opens [url] in the user's default browser (best effort).
Future<void> openInBrowser(
  String url, {
  BrowserProcessStarter? startProcess,
}) async {
  if (!isSafeBrowserUrl(url)) {
    return;
  }
  final launch = startProcess ??
      (executable, arguments) => Process.start(
            executable,
            arguments,
            mode: ProcessStartMode.detached,
          );
  try {
    if (Platform.isWindows) {
      // Use System32 rundll32 to avoid cmd.exe parsing issues with & and other
      // chars in OAuth URLs, and avoid Windows CWD executable hijacking.
      await launch(
        resolveWindowsSystemExecutable(r'System32\rundll32.exe'),
        ['url.dll,FileProtocolHandler', url],
      );
    } else if (Platform.isMacOS) {
      await launch('/usr/bin/open', [url]);
    } else {
      final xdgOpen = resolvePathExecutable('xdg-open');
      if (xdgOpen == null) return;
      await launch(xdgOpen, [url]);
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
  LoopbackServerBinder? bindServer,
}) async {
  final bind = bindServer ?? HttpServer.bind;
  final ipv4 = await bind(InternetAddress.loopbackIPv4, port);
  HttpServer? ipv6;
  try {
    ipv6 = await bind(InternetAddress.loopbackIPv6, ipv4.port);
  } on SocketException catch (e) {
    // A fixed-port flow redirects to a hostname (localhost), which a browser
    // may resolve to ::1 first. Only proceed IPv4-only when the host clearly
    // lacks IPv6 loopback support (EAFNOSUPPORT / EADDRNOTAVAIL /
    // EPROTONOSUPPORT). Any bind conflict or access error (including Windows
    // WSAEACCES 10013 when another process holds SO_EXCLUSIVEADDRUSE on ::1,
    // POSIX EACCES 13, EADDRINUSE, or Dart VM's -1) fails closed so a competing
    // process cannot intercept the OAuth redirect.
    const ipv6Unsupported = {
      43, 47, 49, // macOS/BSD EPROTONOSUPPORT, EAFNOSUPPORT, EADDRNOTAVAIL
      93, 97, 99, // Linux EPROTONOSUPPORT, EAFNOSUPPORT, EADDRNOTAVAIL
      10043, 10047,
      10049, // Windows WSAEPROTONOSUPPORT/AFNOSUPPORT/ADDRNOTAVAIL
    };
    if (port != 0 && !ipv6Unsupported.contains(e.osError?.errorCode)) {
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
    if (req.method != 'GET') {
      req.response
        ..statusCode = HttpStatus.methodNotAllowed
        ..headers.set(HttpHeaders.allowHeader, 'GET');
      await req.response.close();
      return;
    }
    if (!_isLoopbackHostHeader(req.headers.value(HttpHeaders.hostHeader))) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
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
    if (error != null && _constantTimeEquals(state, expectedState)) {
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
    final ok = code != null && _constantTimeEquals(state, expectedState);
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

bool _constantTimeEquals(String? provided, String expected) {
  if (provided == null) return false;
  final a = utf8.encode(provided);
  final b = utf8.encode(expected);
  var diff = a.length ^ b.length;
  final limit = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < limit; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

bool _isLoopbackHostHeader(String? rawHost) {
  if (rawHost == null || rawHost.trim().isEmpty) return true;
  final trimmed = rawHost.trim().toLowerCase();
  if (trimmed.startsWith('[')) {
    final end = trimmed.indexOf(']');
    if (end < 0) return false;
    final host = trimmed.substring(1, end);
    final rest = trimmed.substring(end + 1);
    if (rest.isNotEmpty && !RegExp(r'^:[0-9]+$').hasMatch(rest)) return false;
    return host == '::1';
  }
  final firstColon = trimmed.indexOf(':');
  final lastColon = trimmed.lastIndexOf(':');
  if (firstColon != lastColon) {
    return trimmed == '::1';
  }
  final host = firstColon >= 0 ? trimmed.substring(0, firstColon) : trimmed;
  if (firstColon >= 0 &&
      !RegExp(r'^[0-9]+$').hasMatch(trimmed.substring(firstColon + 1))) {
    return false;
  }
  return host == 'localhost' || host == '127.0.0.1';
}
