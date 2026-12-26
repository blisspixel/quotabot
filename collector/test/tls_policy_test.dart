import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:quotabot_collector/auth/oauth_http.dart';
import 'package:quotabot_collector/http_client.dart';
import 'package:quotabot_collector/tls_policy.dart';
import 'package:test/test.dart';

String? _findOpenSslExecutable() {
  if (!Platform.isWindows) return 'openssl';
  const candidates = [
    r'C:\Program Files\Git\usr\bin\openssl.exe',
    r'C:\Program Files\Git\mingw64\bin\openssl.exe',
    r'C:\Program Files (x86)\Git\usr\bin\openssl.exe',
  ];
  for (final candidate in candidates) {
    if (File(candidate).existsSync()) return candidate;
  }
  return 'openssl';
}

({List<int> certBytes, List<int> keyBytes}) _createEphemeralTestCertificate(
  Directory tempDir,
) {
  final openssl = _findOpenSslExecutable();
  if (openssl == null) {
    throw StateError('openssl executable not found for TLS test certificate');
  }
  final config = File('${tempDir.path}${Platform.pathSeparator}openssl.cnf');
  final certFile = File('${tempDir.path}${Platform.pathSeparator}cert.pem');
  final keyFile = File('${tempDir.path}${Platform.pathSeparator}key.pem');
  config.writeAsStringSync(
    '''
[req]
prompt = no
distinguished_name = dn
x509_extensions = v3_ext
[dn]
CN = provider.quotabot.test
[v3_ext]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:provider.quotabot.test,IP:127.0.0.1
''',
    flush: true,
  );
  final result = Process.runSync(
    openssl,
    [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      keyFile.path,
      '-out',
      certFile.path,
      '-days',
      '2',
      '-config',
      config.path,
      '-extensions',
      'v3_ext',
    ],
  );
  if (result.exitCode != 0) {
    throw ProcessException(
      openssl,
      ['req', '-x509'],
      'stdout: ${result.stdout}\nstderr: ${result.stderr}',
      result.exitCode,
    );
  }
  return (
    certBytes: certFile.readAsBytesSync(),
    keyBytes: keyFile.readAsBytesSync(),
  );
}

http.Client _pinHostClient(SecurityContext context, int port) {
  final io = HttpClient(context: context);
  io.findProxy = (_) => 'DIRECT';
  io.connectionFactory = (uri, proxyHost, proxyPort) async {
    final tcp = await Socket.connect(InternetAddress.loopbackIPv4, port);
    final tlsFuture = SecureSocket.secure(
      tcp,
      host: uri.host,
      context: context,
    );
    return ConnectionTask.fromSocket<Socket>(
      tlsFuture,
      () => tcp.destroy(),
    );
  };
  return IOClient(io);
}

void main() {
  late Directory temp;
  late ({List<int> certBytes, List<int> keyBytes}) certPair;
  late SecurityContext serverContext;
  late SecurityContext trustedClientContext;
  late SecurityContext untrustedClientContext;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('quotabot_tls_policy_');
    certPair = _createEphemeralTestCertificate(temp);
    serverContext = SecurityContext()
      ..useCertificateChainBytes(certPair.certBytes)
      ..usePrivateKeyBytes(certPair.keyBytes);
    trustedClientContext = SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificatesBytes(certPair.certBytes);
    untrustedClientContext = SecurityContext(withTrustedRoots: false);
    setTlsTransportPolicyForTesting();
    resetSharedHttpClientForTesting();
  });

  tearDown(() {
    setTlsTransportPolicyForTesting();
    resetSharedHttpClientForTesting();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test(
      'RFC 10024 registry and Dart capability inventory separate runtime facts',
      () {
    expect(kRfc10024HybridKemGroups.map((g) => g.codePoint), [
      0x11EC,
      0x11EB,
      0x11ED,
    ]);
    expect(findRfc10024HybridKemGroup('x25519mlkem768')?.recommended, isTrue);
    expect(findRfc10024HybridKemGroup('X25519'), isNull);

    final inv = currentDartTlsCapabilityInventory();
    expect(inv.supportsTls13, isTrue);
    expect(inv.certificateAuthenticationVerified, isTrue);
    expect(inv.hybridKemEnabledByDefault, isFalse);
    expect(inv.negotiatedGroupObservable, isFalse);
    expect(inv.loopbackUnchanged, isTrue);
    expect(inv.releaseSigningSeparateFromProviderTls, isTrue);
    expect(inv.trackingIssueUrl, contains('63670'));
    expect(inv.toJson()['hybrid_kem_enabled_by_default'], isFalse);
  });

  test(
      'resolveTlsKeyExchangeProfile resolves compatible/strict and fails closed on invalid input',
      () {
    expect(
      resolveTlsKeyExchangeProfile(environment: const {}),
      TlsKeyExchangeProfile.compatible,
    );
    expect(
      resolveTlsKeyExchangeProfile(
        environment: const {kTlsProfileEnvVar: 'strict_pq'},
      ),
      TlsKeyExchangeProfile.strictHybridPq,
    );
    expect(
      () => resolveTlsKeyExchangeProfile(
        environment: const {kTlsProfileEnvVar: 'strict-only-typo'},
      ),
      throwsA(isA<TlsTransportPolicyException>()),
    );
  });

  test(
      'synthetic TLS endpoint: strict PQ rejects unverifiable/classical/bad-cert before credentials leave process',
      () async {
    final receivedTokens = <String>[];
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      serverContext,
    );
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      if (auth != null) receivedTokens.add(auth);
      final body = await utf8.decoder.bind(request).join();
      if (body.isNotEmpty) receivedTokens.add(body);
      request.response.statusCode = HttpStatus.ok;
      request.response.write('{"ok":true}');
      await request.response.close();
    });

    final remoteUri =
        Uri.parse('https://provider.quotabot.test:${server.port}/v1/usage');
    final mismatchedUri =
        Uri.parse('https://wrong-host.quotabot.test:${server.port}/v1/usage');

    // 1. Compatible profile with valid trusted test cert succeeds.
    final trustedClient = _pinHostClient(trustedClientContext, server.port);
    addTearDown(trustedClient.close);
    final compatResp = await sendMetadataRequest(
      trustedClient,
      remoteUri,
      headers: const {'Authorization': 'Bearer fictional-test-token'},
      timeout: const Duration(seconds: 5),
      tlsProfile: TlsKeyExchangeProfile.compatible,
    );
    expect(compatResp.statusCode, HttpStatus.ok);
    expect(receivedTokens, ['Bearer fictional-test-token']);
    receivedTokens.clear();

    // 2. Hybrid PQ verified outcome succeeds in strict_pq for both metadata and OAuth.
    Future<TlsHandshakeAssessment> verifiedHybridInspector(
      Uri uri, {
      SecurityContext? securityContext,
      Duration? timeout,
    }) async =>
        const TlsHandshakeAssessment(
          outcome: TlsKeyExchangeOutcome.verifiedHybridPq,
          negotiatedGroup: 'X25519MLKEM768',
          protocolVersion: 'TLS 1.3',
          certificateAuthenticated: true,
          runtimeBackend: 'synthetic-pq-verifier',
          reason: 'negotiated RFC 10024 X25519MLKEM768',
        );

    final strictHybridMetadata = await sendMetadataRequest(
      trustedClient,
      remoteUri,
      headers: const {'Authorization': 'Bearer fictional-pq-token'},
      timeout: const Duration(seconds: 5),
      tlsProfile: TlsKeyExchangeProfile.strictHybridPq,
      tlsInspector: verifiedHybridInspector,
    );
    expect(strictHybridMetadata.statusCode, HttpStatus.ok);
    final strictHybridOAuth = await postOAuthTokenRequest(
      uri: remoteUri,
      headers: const {'Content-Type': 'application/json'},
      body: '{"grant_type":"refresh_token","refresh_token":"fictional-rt"}',
      timeout: const Duration(seconds: 5),
      client: trustedClient,
      tlsProfile: TlsKeyExchangeProfile.strictHybridPq,
      tlsInspector: verifiedHybridInspector,
    );
    expect(strictHybridOAuth.statusCode, HttpStatus.ok);
    expect(receivedTokens, hasLength(2));
    receivedTokens.clear();

    // 3. Classical-only fallback (no-hybrid) is refused in strict_pq without transmitting token.
    Future<TlsHandshakeAssessment> classicalInspector(
      Uri uri, {
      SecurityContext? securityContext,
      Duration? timeout,
    }) async =>
        const TlsHandshakeAssessment(
          outcome: TlsKeyExchangeOutcome.classicalOnly,
          negotiatedGroup: 'X25519',
          protocolVersion: 'TLS 1.3',
          certificateAuthenticated: true,
          runtimeBackend: 'synthetic-classical-verifier',
          reason: 'negotiated classical X25519 without PQ hybrid KEM',
        );

    await expectLater(
      sendMetadataRequest(
        trustedClient,
        remoteUri,
        headers: const {'Authorization': 'Bearer fictional-never-sent'},
        timeout: const Duration(seconds: 5),
        tlsProfile: TlsKeyExchangeProfile.strictHybridPq,
        tlsInspector: classicalInspector,
      ),
      throwsA(
        isA<TlsTransportPolicyException>().having(
          (e) => e.assessment?.outcome,
          'outcome',
          TlsKeyExchangeOutcome.classicalOnly,
        ),
      ),
    );
    await expectLater(
      postOAuthTokenRequest(
        uri: remoteUri,
        headers: const {'Content-Type': 'application/json'},
        body: '{"refresh_token":"fictional-oauth-never-sent"}',
        timeout: const Duration(seconds: 5),
        client: trustedClient,
        tlsProfile: TlsKeyExchangeProfile.strictHybridPq,
        tlsInspector: classicalInspector,
      ),
      throwsA(isA<TlsTransportPolicyException>()),
    );
    expect(receivedTokens, isEmpty);

    // 4. Unsupported/unknown implementation (real Dart 3.14 SecureSocket against live local TLS)
    // verifies certificate + hostname first and fails closed as unverifiableByRuntime in strict_pq.
    Future<TlsHandshakeAssessment> realSocketInspector(
      Uri uri, {
      SecurityContext? securityContext,
      Duration? timeout,
    }) =>
        defaultDartTlsKeyExchangeInspector(
          uri,
          securityContext: securityContext,
          timeout: timeout,
          endpointResolver: (_) => (host: '127.0.0.1', port: server.port),
        );

    final directUnverifiable = await realSocketInspector(
      remoteUri,
      securityContext: trustedClientContext,
      timeout: const Duration(seconds: 5),
    );
    expect(
      directUnverifiable.outcome,
      TlsKeyExchangeOutcome.unverifiableByRuntime,
    );
    expect(directUnverifiable.certificateAuthenticated, isTrue);

    await expectLater(
      sendMetadataRequest(
        trustedClient,
        remoteUri,
        headers: const {'Authorization': 'Bearer fictional-unverifiable'},
        timeout: const Duration(seconds: 5),
        tlsProfile: TlsKeyExchangeProfile.strictHybridPq,
        tlsInspector: realSocketInspector,
        tlsSecurityContext: trustedClientContext,
      ),
      throwsA(
        isA<TlsTransportPolicyException>().having(
          (e) => e.assessment?.outcome,
          'outcome',
          TlsKeyExchangeOutcome.unverifiableByRuntime,
        ),
      ),
    );
    expect(receivedTokens, isEmpty);

    // 5. Certificate / hostname failures fail closed in both compatible and strict_pq.
    final untrustedClient = _pinHostClient(untrustedClientContext, server.port);
    addTearDown(untrustedClient.close);
    await expectLater(
      sendMetadataRequest(
        untrustedClient,
        remoteUri,
        headers: const {'Authorization': 'Bearer fictional-bad-cert'},
        timeout: const Duration(seconds: 5),
        tlsProfile: TlsKeyExchangeProfile.compatible,
      ),
      throwsA(anything),
    );
    await expectLater(
      sendMetadataRequest(
        trustedClient,
        mismatchedUri,
        headers: const {'Authorization': 'Bearer fictional-bad-host'},
        timeout: const Duration(seconds: 5),
        tlsProfile: TlsKeyExchangeProfile.compatible,
      ),
      throwsA(anything),
    );
    final strictCertFail = await realSocketInspector(
      mismatchedUri,
      securityContext: trustedClientContext,
      timeout: const Duration(seconds: 5),
    );
    expect(strictCertFail.outcome, TlsKeyExchangeOutcome.handshakeFailed);
    expect(strictCertFail.certificateAuthenticated, isFalse);
    await expectLater(
      sendMetadataRequest(
        trustedClient,
        mismatchedUri,
        headers: const {'Authorization': 'Bearer fictional-strict-bad-host'},
        timeout: const Duration(seconds: 5),
        tlsProfile: TlsKeyExchangeProfile.strictHybridPq,
        tlsInspector: realSocketInspector,
        tlsSecurityContext: trustedClientContext,
      ),
      throwsA(isA<TlsTransportPolicyException>()),
    );
    expect(receivedTokens, isEmpty);
  });

  test('local loopback remains completely unchanged under strict_pq', () async {
    final loopback = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => loopback.close(force: true));
    var hits = 0;
    loopback.listen((request) async {
      hits++;
      request.response.statusCode = HttpStatus.ok;
      request.response.write('{"models":[]}');
      await request.response.close();
    });

    setTlsTransportPolicyForTesting(
      profile: TlsKeyExchangeProfile.strictHybridPq,
      inspector: (uri, {securityContext, timeout}) async =>
          throw StateError('inspector must not run for loopback'),
    );

    final uri = Uri.parse('http://127.0.0.1:${loopback.port}/api/tags');
    expect(isLoopbackTlsTargetUri(uri), isTrue);
    expect(isLoopbackTlsTargetUri(Uri.parse('http://[::1]:${loopback.port}/')),
        isTrue);
    expect(
      isLoopbackTlsTargetUri(Uri.parse('https://api.openai.com/v1/models')),
      isFalse,
    );

    final resp = await sendMetadataRequest(
      sharedLoopbackHttpClient,
      uri,
      timeout: const Duration(seconds: 5),
    );
    expect(resp.statusCode, HttpStatus.ok);
    expect(hits, 1);
  });
}
