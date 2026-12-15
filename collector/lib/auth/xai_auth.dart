import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../file_guard.dart';
import '../models.dart';
import 'oauth_http.dart';
import 'provider_disconnect.dart';
import 'tokens.dart';

/// xAI (Grok) OAuth via the OIDC device-authorization flow, creating a token
/// grant independent of the Grok CLI so refreshing here never invalidates the
/// CLI's own credentials.
class XaiAuth {
  static const provider = 'grok';
  static const issuer = 'https://auth.x.ai';
  static const publicClientId = 'b1a00492-073a-47ea-816f-4c329264a828';
  static const hostScope = '$issuer::$publicClientId';
  static const _device = 'https://auth.x.ai/oauth2/device/code';
  static const _token = 'https://auth.x.ai/oauth2/token';
  static const _scope = 'openid profile email offline_access grok-cli:access';

  /// The public grok-cli OAuth client id (overridable for tests).
  final String clientId;
  // Injected clients remain caller-owned. Default requests are one-shot so the
  // short-lived auth objects created during collection do not leak pools.
  final http.Client? _client;
  final Duration requestTimeout;
  final Duration refreshAcquisitionTimeout;
  XaiAuth({
    this.clientId = publicClientId,
    http.Client? client,
    this.requestTimeout = const Duration(seconds: 15),
    this.refreshAcquisitionTimeout = defaultFileGuardAcquisitionTimeout,
  })  : assert(requestTimeout.inMicroseconds > 0),
        assert(refreshAcquisitionTimeout.inMicroseconds > 0),
        _client = client;

  /// Runs the device flow: prints the verification URL and code via [prompt],
  /// then polls until the user authorizes. Saves and returns the tokens.
  Future<Tokens> deviceLogin({
    required void Function(String url, String code) prompt,
    String? account,
  }) async {
    final init = await _post(_device, {'client_id': clientId, 'scope': _scope});
    if (init == null) throw StateError('device authorization failed');
    final deviceCode = init['device_code'] as String?;
    if (deviceCode == null) throw StateError('device authorization failed');
    // Clamp so a hostile or zero interval cannot drive a tight poll loop.
    var interval = ((init['interval'] as num?)?.toInt() ?? 5).clamp(1, 60);
    final rawUrl =
        (init['verification_uri_complete'] ?? init['verification_uri'])
            ?.toString();
    final parsedUrl = rawUrl == null ? null : Uri.tryParse(rawUrl);
    final host = parsedUrl?.host.toLowerCase() ?? '';
    final trustedHost =
        host == 'x.ai' || (host.endsWith('.x.ai') && !host.startsWith('.'));
    if (rawUrl == null ||
        parsedUrl == null ||
        !parsedUrl.isScheme('https') ||
        !trustedHost ||
        parsedUrl.userInfo.isNotEmpty ||
        RegExp(r'[\s"<>]').hasMatch(rawUrl) ||
        stripTerminalControl(rawUrl) != rawUrl) {
      throw StateError('device authorization failed: invalid verification URL');
    }
    final safeCode = stripTerminalControl((init['user_code'] ?? '').toString());
    prompt(
      rawUrl,
      safeCode.length <= 64 ? safeCode : safeCode.substring(0, 64),
    );

    final deadline = DateTime.now().add(const Duration(minutes: 15));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(Duration(seconds: interval));
      final resp = await _postRaw(_token, {
        'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
        'device_code': deviceCode,
        'client_id': clientId,
      });
      // Guard the decode: a malformed body is token material, and a raw
      // FormatException would carry a slice of it. Keep polling on bad JSON.
      Map<String, dynamic> body;
      try {
        body = jsonDecode(resp.body) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      if (resp.statusCode == 200) {
        final tokens = Tokens.fromOAuth(body);
        final email =
            account ?? _emailFromIdToken(body['id_token']?.toString());
        if (email == null) {
          throw StateError('device login failed: no account identity');
        }
        return ProviderDisconnectStore.publishSuccessfulLogin(provider, () {
          _saveGrant(tokens, account: email);
          return tokens;
        });
      }
      final err = body['error'];
      // Per RFC 8628, slow_down means we are polling too fast: back off by 5s
      // and keep waiting. authorization_pending just means not approved yet.
      if (err == 'slow_down') {
        interval += 5;
        continue;
      }
      if (err == 'authorization_pending') continue;
      final safeErr = stripTerminalControl(err?.toString() ?? 'unknown').trim();
      final boundedErr =
          safeErr.length <= 120 ? safeErr : '${safeErr.substring(0, 120)}...';
      throw StateError('device login failed: $boundedErr');
    }
    throw TimeoutException('device login timed out');
  }

  /// Exchanges a refresh token for a fresh token set (xAI rotates the refresh
  /// token, so the new one is carried back).
  Future<Tokens?> refresh(String refreshToken) async {
    try {
      final json = await _post(_token, {
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
        'client_id': clientId,
      });
      if (json == null) return null;
      return Tokens.fromOAuth(json, priorRefresh: refreshToken);
    } catch (_) {
      return null;
    }
  }

  /// Returns a fresh access token from quotabot's own grant, refreshing and
  /// persisting as needed. Null when there is no stored grant.
  Future<String?> freshAccessToken({
    String? account,
    String? requiredDefaultOwner,
  }) async {
    if (account != null && requiredDefaultOwner != null) {
      throw ArgumentError(
        'requiredDefaultOwner applies only to the default grant',
      );
    }
    bool isOwner(TokenRecord record) =>
        (account == null || record.owner == account) &&
        (requiredDefaultOwner == null || record.owner == requiredDefaultOwner);
    // Reading an already-fresh immutable record performs no refresh side
    // effect. It must not wait behind an unrelated token rotation guard.
    final initial = TokenStore.loadRecord(provider, account: account);
    if (initial != null && isOwner(initial) && initial.tokens.isFresh) {
      return initial.tokens.accessToken;
    }
    return TokenStore.refreshTransaction(
      provider,
      (record) async {
        if (record == null) return null;
        // Validate ownership only after entering the same transaction that
        // governs the refresh. A concurrent login cannot swap the default slot
        // between this guard and the token-endpoint request.
        if (!isOwner(record)) return null;
        final stored = record.tokens;
        if (stored.isFresh) return stored.accessToken;
        if (stored.refreshToken == null) return null;
        final refreshed = await refresh(stored.refreshToken!);
        final accessToken = refreshed?.accessToken;
        if (accessToken == null || accessToken.isEmpty) return null;
        // Persist only to the slot loaded above. Cross-account fallback must
        // never lend a background-refreshed grant to another account.
        try {
          if (!TokenStore.replaceIfCurrent(record, refreshed!)) return null;
        } catch (_) {}
        return accessToken;
      },
      account: account,
      acquisitionTimeout: refreshAcquisitionTimeout,
    );
  }

  /// Establishes the grant at login: the account-scoped slot when the email is
  /// known, and the provider-default slot so the primary-account fallback has a
  /// deterministic grant. The default slot is stamped with its owner when known,
  /// so a later fallback never lends it to a different account.
  static void _saveGrant(Tokens tokens, {String? account}) {
    if (account != null) {
      TokenStore.saveDefaultOwnedBy(provider, tokens, account);
      TokenStore.save(provider, tokens, account: account);
    } else {
      TokenStore.save(provider, tokens);
    }
  }

  static String? _emailFromIdToken(String? idToken) {
    if (idToken == null) return null;
    final parts = idToken.split('.');
    if (parts.length < 2) return null;
    try {
      final payload =
          utf8.decode(base64Url.decode(base64Url.normalize(parts[1])));
      final decoded = jsonDecode(payload) as Map<String, dynamic>;
      final email = decoded['email'];
      if (email is! String) return null;
      final trimmed = email.trim();
      if (trimmed.isEmpty || trimmed.length > 512) return null;
      return trimmed;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _post(
    String url,
    Map<String, String> form,
  ) async {
    final resp = await _postRaw(url, form);
    if (resp.statusCode != 200) return null;
    try {
      return jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<http.Response> _postRaw(
    String url,
    Map<String, String> form,
  ) =>
      postOAuthTokenRequest(
        uri: Uri.parse(url),
        headers: const {
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        bodyFields: form,
        timeout: requestTimeout,
        client: _client,
      );
}
