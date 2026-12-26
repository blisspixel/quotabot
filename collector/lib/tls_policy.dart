/// TLS capability inventory and optional post-quantum hybrid KEM enforcement
/// for credential-bearing provider requests against RFC 10024.
///
/// Boundaries:
/// - Remote credential-bearing HTTPS metadata and OAuth requests are inspected
///   only when [TlsKeyExchangeProfile.strictHybridPq] is selected.
/// - Local loopback endpoints (`localhost`, `127.0.0.1`, `::1`) remain
///   unchanged in both [TlsKeyExchangeProfile.compatible] and
///   [TlsKeyExchangeProfile.strictHybridPq] modes.
/// - Certificate authentication (X.509 chain + hostname validation) and
///   key-agreement group observability remain distinct properties.
library;

import 'dart:async';
import 'dart:io';

import 'mcp_http.dart';
import 'models.dart';

/// Environment variable selecting the outbound TLS key-exchange policy.
const kTlsProfileEnvVar = 'QUOTABOT_TLS_PROFILE';

/// Upstream Dart SDK tracking issue for default X25519MLKEM768 support and
/// negotiated key-exchange introspection in `dart:io`.
const kDartSdkPqTlsTrackingIssue =
    'https://github.com/dart-lang/sdk/issues/63670';

/// Standardized hybrid key-agreement group registered by RFC 10024.
class Rfc10024HybridKemGroup {
  final String name;
  final int codePoint;
  final String codePointHex;
  final bool recommended;

  const Rfc10024HybridKemGroup({
    required this.name,
    required this.codePoint,
    required this.codePointHex,
    required this.recommended,
  });
}

/// RFC 10024 post-quantum traditional hybrid groups for TLS 1.3.
const kRfc10024HybridKemGroups = <Rfc10024HybridKemGroup>[
  Rfc10024HybridKemGroup(
    name: 'X25519MLKEM768',
    codePoint: 0x11EC,
    codePointHex: '0x11EC',
    recommended: true,
  ),
  Rfc10024HybridKemGroup(
    name: 'SecP256r1MLKEM768',
    codePoint: 0x11EB,
    codePointHex: '0x11EB',
    recommended: false,
  ),
  Rfc10024HybridKemGroup(
    name: 'SecP384r1MLKEM1024',
    codePoint: 0x11ED,
    codePointHex: '0x11ED',
    recommended: false,
  ),
];

/// Returns the matching RFC 10024 group definition, or null when classical or
/// unrecognized.
Rfc10024HybridKemGroup? findRfc10024HybridKemGroup(String? groupName) {
  if (groupName == null) return null;
  final normalized = groupName.trim().toLowerCase();
  if (normalized.isEmpty) return null;
  for (final group in kRfc10024HybridKemGroups) {
    if (group.name.toLowerCase() == normalized) return group;
  }
  return null;
}

/// Outbound key-exchange profile for non-loopback HTTPS provider requests.
enum TlsKeyExchangeProfile {
  /// Standard TLS compatibility with full X.509 certificate authentication.
  compatible('compatible'),

  /// Requires positive runtime verification of an RFC 10024 hybrid KEM group
  /// plus verified certificate authentication before sending credentials.
  strictHybridPq('strict_pq');

  final String wireName;

  const TlsKeyExchangeProfile(this.wireName);
}

/// Observed outcome of inspecting a remote TLS handshake.
enum TlsKeyExchangeOutcome {
  verifiedHybridPq('verified_hybrid_pq'),
  classicalOnly('classical_only'),
  unverifiableByRuntime('unverifiable_by_runtime'),
  handshakeFailed('handshake_failed');

  final String wireName;

  const TlsKeyExchangeOutcome(this.wireName);
}

/// Structured handshake verification result before any credential transmission.
class TlsHandshakeAssessment {
  final TlsKeyExchangeOutcome outcome;
  final String? negotiatedGroup;
  final String? protocolVersion;
  final bool certificateAuthenticated;
  final String runtimeBackend;
  final String reason;

  const TlsHandshakeAssessment({
    required this.outcome,
    required this.negotiatedGroup,
    required this.protocolVersion,
    required this.certificateAuthenticated,
    required this.runtimeBackend,
    required this.reason,
  });

  bool get isRfc10024Hybrid =>
      findRfc10024HybridKemGroup(negotiatedGroup) != null;

  bool get satisfiesStrictHybridPq =>
      outcome == TlsKeyExchangeOutcome.verifiedHybridPq &&
      certificateAuthenticated &&
      isRfc10024Hybrid;

  Map<String, dynamic> toJson() => {
        'outcome': outcome.wireName,
        'negotiated_group': negotiatedGroup,
        'protocol_version': protocolVersion,
        'certificate_authenticated': certificateAuthenticated,
        'is_rfc10024_hybrid': isRfc10024Hybrid,
        'runtime_backend': runtimeBackend,
        'reason': reason,
      };
}

/// Raised when strict PQ-TLS verification rejects a non-loopback connection
/// before sending any request headers or token material.
class TlsTransportPolicyException implements Exception {
  final Uri uri;
  final TlsKeyExchangeProfile profile;
  final TlsHandshakeAssessment? assessment;
  final String message;

  const TlsTransportPolicyException({
    required this.uri,
    required this.profile,
    this.assessment,
    required this.message,
  });

  @override
  String toString() => 'TlsTransportPolicyException(${uri.host}): $message';
}

/// Explicit runtime capability record distinguishing TLS stack, certificate
/// validation, hybrid KEM support/observability, loopback scope, and native
/// release signing.
class TlsCapabilityInventory {
  final String runtimeBackend;
  final String runtimeVersion;
  final bool supportsTls13;
  final bool certificateAuthenticationVerified;
  final bool hybridKemEnabledByDefault;
  final bool negotiatedGroupObservable;
  final bool loopbackUnchanged;
  final bool releaseSigningSeparateFromProviderTls;
  final List<String> standardizedGroups;
  final String trackingIssueUrl;

  const TlsCapabilityInventory({
    required this.runtimeBackend,
    required this.runtimeVersion,
    required this.supportsTls13,
    required this.certificateAuthenticationVerified,
    required this.hybridKemEnabledByDefault,
    required this.negotiatedGroupObservable,
    required this.loopbackUnchanged,
    required this.releaseSigningSeparateFromProviderTls,
    required this.standardizedGroups,
    required this.trackingIssueUrl,
  });

  Map<String, dynamic> toJson() => {
        'runtime_backend': runtimeBackend,
        'runtime_version': runtimeVersion,
        'supports_tls13': supportsTls13,
        'certificate_authentication_verified':
            certificateAuthenticationVerified,
        'hybrid_kem_enabled_by_default': hybridKemEnabledByDefault,
        'negotiated_group_observable': negotiatedGroupObservable,
        'loopback_unchanged': loopbackUnchanged,
        'release_signing_separate_from_provider_tls':
            releaseSigningSeparateFromProviderTls,
        'standardized_groups': standardizedGroups,
        'tracking_issue_url': trackingIssueUrl,
      };
}

/// Returns the accurate runtime TLS capability inventory for this Dart process.
TlsCapabilityInventory currentDartTlsCapabilityInventory() =>
    TlsCapabilityInventory(
      runtimeBackend: 'dart:io SecureSocket / vendored BoringSSL',
      runtimeVersion: Platform.version.split(' ').first,
      supportsTls13: true,
      certificateAuthenticationVerified: true,
      hybridKemEnabledByDefault: false,
      negotiatedGroupObservable: false,
      loopbackUnchanged: true,
      releaseSigningSeparateFromProviderTls: true,
      standardizedGroups: [
        for (final group in kRfc10024HybridKemGroups) group.name,
      ],
      trackingIssueUrl: kDartSdkPqTlsTrackingIssue,
    );

typedef TlsKeyExchangeInspector = Future<TlsHandshakeAssessment> Function(
  Uri uri, {
  SecurityContext? securityContext,
  Duration? timeout,
});

typedef TlsEndpointResolver = ({String host, int port}) Function(Uri uri);

TlsKeyExchangeProfile? _testTlsProfileOverride;
TlsKeyExchangeInspector? _testTlsInspectorOverride;

/// Overrides the default TLS profile or handshake inspector in debug/test mode.
void setTlsTransportPolicyForTesting({
  TlsKeyExchangeProfile? profile,
  TlsKeyExchangeInspector? inspector,
}) {
  var assertsEnabled = false;
  assert(() {
    assertsEnabled = true;
    return true;
  }());
  if (!assertsEnabled) {
    throw UnsupportedError('test TLS policy override requires assertions');
  }
  _testTlsProfileOverride = profile;
  _testTlsInspectorOverride = inspector;
}

/// Returns true for local loopback URIs so local runtime/daemon metadata calls
/// remain completely unchanged under both TLS profiles.
bool isLoopbackTlsTargetUri(Uri uri) {
  var host = uri.host.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  if (host.isEmpty) return false;
  if (isLoopbackMcpHost(host)) return true;
  return InternetAddress.tryParse(host)?.isLoopback == true;
}

/// Resolves [TlsKeyExchangeProfile] from [override], test hooks, or
/// `QUOTABOT_TLS_PROFILE`. Invalid configured values fail closed.
TlsKeyExchangeProfile resolveTlsKeyExchangeProfile({
  TlsKeyExchangeProfile? override,
  Map<String, String>? environment,
}) {
  if (override != null) return override;
  if (_testTlsProfileOverride != null) return _testTlsProfileOverride!;
  final raw = (environment ?? Platform.environment)[kTlsProfileEnvVar];
  if (raw == null || raw.trim().isEmpty) {
    return TlsKeyExchangeProfile.compatible;
  }
  switch (raw.trim().toLowerCase()) {
    case 'compatible':
    case 'default':
      return TlsKeyExchangeProfile.compatible;
    case 'strict_pq':
    case 'strict-pq':
    case 'strict_hybrid_pq':
      return TlsKeyExchangeProfile.strictHybridPq;
    default:
      throw TlsTransportPolicyException(
        uri: Uri(scheme: 'https', host: 'policy'),
        profile: TlsKeyExchangeProfile.strictHybridPq,
        message: 'unrecognized $kTlsProfileEnvVar value',
      );
  }
}

/// Connects via `dart:io` [SecureSocket] to validate X.509 certificates and
/// hostname identity, then honestly reports that Dart 3.14.0 does not expose
/// the negotiated key-exchange group.
Future<TlsHandshakeAssessment> defaultDartTlsKeyExchangeInspector(
  Uri uri, {
  SecurityContext? securityContext,
  Duration? timeout,
  TlsEndpointResolver? endpointResolver,
}) async {
  if (uri.scheme.toLowerCase() != 'https') {
    return const TlsHandshakeAssessment(
      outcome: TlsKeyExchangeOutcome.handshakeFailed,
      negotiatedGroup: null,
      protocolVersion: null,
      certificateAuthenticated: false,
      runtimeBackend: 'dart:io SecureSocket / vendored BoringSSL',
      reason: 'non-HTTPS URI cannot negotiate TLS',
    );
  }
  final effectiveTimeout = timeout ?? const Duration(seconds: 10);
  final endpoint = endpointResolver != null
      ? endpointResolver(uri)
      : (host: uri.host, port: uri.hasPort ? uri.port : 443);
  Socket? rawSocket;
  SecureSocket? secureSocket;
  try {
    if (endpointResolver != null) {
      rawSocket = await Socket.connect(
        endpoint.host,
        endpoint.port,
        timeout: effectiveTimeout,
      );
      secureSocket = await SecureSocket.secure(
        rawSocket,
        host: uri.host,
        context: securityContext,
      ).timeout(effectiveTimeout);
    } else {
      secureSocket = await SecureSocket.connect(
        endpoint.host,
        endpoint.port,
        context: securityContext,
        timeout: effectiveTimeout,
      );
    }
    final certPresent = secureSocket.peerCertificate != null;
    final alpn = secureSocket.selectedProtocol;
    return TlsHandshakeAssessment(
      outcome: TlsKeyExchangeOutcome.unverifiableByRuntime,
      negotiatedGroup: null,
      protocolVersion: alpn == null || alpn.isEmpty ? 'TLS' : 'TLS ($alpn)',
      certificateAuthenticated: certPresent,
      runtimeBackend: 'dart:io SecureSocket / vendored BoringSSL',
      reason:
          'X.509 certificate and hostname verified, but dart:io SecureSocket '
          'cannot report whether an RFC 10024 hybrid KEM group was negotiated '
          '(tracked in $kDartSdkPqTlsTrackingIssue)',
    );
  } on Object catch (error) {
    final safeDetail = stripTerminalControl(error.runtimeType.toString());
    return TlsHandshakeAssessment(
      outcome: TlsKeyExchangeOutcome.handshakeFailed,
      negotiatedGroup: null,
      protocolVersion: null,
      certificateAuthenticated: false,
      runtimeBackend: 'dart:io SecureSocket / vendored BoringSSL',
      reason: 'TLS handshake or certificate verification failed ($safeDetail)',
    );
  } finally {
    try {
      await secureSocket?.close();
    } catch (_) {}
    try {
      await rawSocket?.close();
    } catch (_) {}
  }
}

/// Evaluates outbound TLS policy before transmitting credential-bearing requests.
///
/// Loopback URIs always return `null` unchanged. [TlsKeyExchangeProfile.compatible]
/// returns `null` so standard TLS certificate validation proceeds directly.
/// [TlsKeyExchangeProfile.strictHybridPq] verifies an RFC 10024 hybrid group and
/// authenticated peer certificate first, failing closed without fallback if
/// verification fails or the runtime cannot confirm the negotiated group.
Future<TlsHandshakeAssessment?> enforceRemoteTlsPolicy(
  Uri uri, {
  TlsKeyExchangeProfile? profile,
  TlsKeyExchangeInspector? inspector,
  SecurityContext? securityContext,
  Duration? timeout,
  Map<String, String>? environment,
}) async {
  if (isLoopbackTlsTargetUri(uri)) {
    return null;
  }
  final resolved = resolveTlsKeyExchangeProfile(
    override: profile,
    environment: environment,
  );
  if (resolved == TlsKeyExchangeProfile.compatible) {
    return null;
  }
  if (uri.scheme.toLowerCase() != 'https') {
    throw TlsTransportPolicyException(
      uri: uri,
      profile: resolved,
      message: 'strict PQ-TLS profile requires HTTPS for non-loopback requests',
    );
  }
  final inspect = inspector ??
      _testTlsInspectorOverride ??
      ((u, {securityContext, timeout}) => defaultDartTlsKeyExchangeInspector(
            u,
            securityContext: securityContext,
            timeout: timeout,
          ));
  final assessment = await inspect(
    uri,
    securityContext: securityContext,
    timeout: timeout,
  );
  if (!assessment.satisfiesStrictHybridPq) {
    throw TlsTransportPolicyException(
      uri: uri,
      profile: resolved,
      assessment: assessment,
      message:
          'strict PQ-TLS profile refused fallback (${assessment.outcome.wireName}): '
          '${assessment.reason}',
    );
  }
  return assessment;
}
