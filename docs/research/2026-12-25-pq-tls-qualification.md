# Post-quantum TLS capability qualification for provider requests

Date: 2026-12-25
Baseline commit: `52ccf45d767d31ae80097d90b2b752fba8d08d5f`
Related issue: [#307](https://github.com/blisspixel/quotabot/issues/307)

## Scope and trust boundary separation

This qualification distinguishes three separate layers in quotabot:

1. **Outbound remote HTTPS provider requests:** Credential-bearing quota
   metadata and OAuth token requests made by `sendMetadataRequest`
   (`collector/lib/http_client.dart`) and `postOAuthTokenRequest`
   (`collector/lib/auth/oauth_http.dart`).
2. **Local loopback requests:** Plaintext HTTP requests to local model runtimes
   and quotabot's own loopback HTTP/MCP endpoints (`localhost`, `127.0.0.1`,
   `::1`). These remain unchanged regardless of remote TLS profile.
3. **Platform-native release signing and installers:** Authenticode / Apple
   notarization / GitHub build provenance and SHA-256 verification. These are
   artifact-integrity controls and remain separate from runtime provider TLS.

## Runtime inventory (Flutter 3.50.0 / Dart 3.14.0)

- **HTTP / TLS implementation:** `package:http` (`IOClient`) backed by
  `dart:io` `HttpClient` and `SecureSocket` using the Dart SDK's vendored
  BoringSSL library. Windows and Linux use Mozilla-derived root certificates
  bundled by `SecurityContext.defaultContext`; macOS uses the platform trust
  store.
- **Certificate authentication vs. key agreement:** Standard X.509 certificate
  chain and hostname verification are active and enforced by default in both
  `compatible` and `strict_pq` profiles. Certificate signatures and hybrid
  key encapsulation are tracked separately.
- **RFC 10024 standardized hybrid KEM groups:**
  - `X25519MLKEM768` (`0x11EC`, IETF recommended)
  - `SecP256r1MLKEM768` (`0x11EB`)
  - `SecP384r1MLKEM1024` (`0x11ED`)
- **Measured Dart 3.14.0 support and observability (`currentDartTlsCapabilityInventory`):**
  - `supportsTls13`: `true`
  - `certificateAuthenticationVerified`: `true`
  - `hybridKemEnabledByDefault`: `false` (`dart:io` default client contexts
    negotiate classical ECDHE groups such as `X25519` / P-256 / P-384 and expose
    no public `SecurityContext` API to force or list hybrid KEM groups)
  - `negotiatedGroupObservable`: `false` (`SecureSocket` exposes only
    `peerCertificate` and `selectedProtocol`; tracked upstream at Dart SDK
    issue `#63670`)

## Endpoint inventory (`collector/lib`)

All remote HTTPS metadata and OAuth token endpoints governed by `tls_policy.dart`:

| Provider / role | Endpoint | Entry point |
|---|---|---|
| Antigravity quota | `https://daily-cloudcode-pa.googleapis.com/v1internal` | `sendMetadataRequest` |
| Google OAuth / profile | `https://oauth2.googleapis.com/token`, `https://www.googleapis.com/oauth2/v2/userinfo` | `postOAuthTokenRequest`, `sendMetadataRequest` |
| Claude quota / OAuth | `https://api.anthropic.com/api/oauth/usage`, `https://platform.claude.com/v1/oauth/token` | `sendMetadataRequest`, `postOAuthTokenRequest` |
| Codex quota / OAuth | `https://chatgpt.com/backend-api/wham/usage`, `https://auth.openai.com/oauth/token` | `sendMetadataRequest`, `postOAuthTokenRequest` |
| Grok quota / OAuth | `https://cli-chat-proxy.grok.com/v1/billing`, `https://cli-chat-proxy.grok.com/v1/user`, `https://auth.x.ai/oauth2/...` | `sendMetadataRequest`, `postOAuthTokenRequest` |
| Optional catalog checks | `https://integrate.api.nvidia.com/v1`, `https://api.openai.com/v1/models`, `https://api.x.ai/v1/models` | `sendMetadataRequest` |

## Optional strict profile and fail-closed verification

`collector/lib/tls_policy.dart` introduces `TlsKeyExchangeProfile`:

- **`compatible` (default):** Existing compatibility mode. Full X.509
  certificate and hostname verification remain active without requiring hybrid
  KEM verification that the current Dart 3.14.0 runtime cannot prove.
- **`strict_pq` (`QUOTABOT_TLS_PROFILE=strict_pq`):** Fails closed before any
  bearer token or OAuth credential leaves the process unless an inspector
  positively verifies both `certificateAuthenticated == true` and an RFC 10024
  hybrid KEM group (`X25519MLKEM768`, `SecP256r1MLKEM768`, or
  `SecP384r1MLKEM1024`). When `defaultDartTlsKeyExchangeInspector` runs on
  Dart 3.14.0, it validates the peer certificate and reports
  `unverifiable_by_runtime`, causing `strict_pq` to refuse fallback with
  `TlsTransportPolicyException` instead of silently downgrading to classical TLS.

Synthetic offline TLS tests in `collector/test/tls_policy_test.dart` verify
against ephemeral local `HttpServer.bindSecure` listeners and fictional tokens
that:

1. Verified `X25519MLKEM768` (`0x11EC`) succeeds in `compatible` and
   `strict_pq`.
2. Classical-only (`X25519`) succeeds in `compatible` and fails closed before
   token transmission in `strict_pq`.
3. `unverifiable_by_runtime` (real `dart:io` `SecureSocket` against live TLS
   without group introspection) succeeds in `compatible` and fails closed
   before token transmission in `strict_pq`.
4. Untrusted certificates and wrong-hostname certificates fail in both
   `compatible` and `strict_pq` with zero credential transmission.
5. Plaintext loopback requests (`http://127.0.0.1`) behave identically under both
   `compatible` and `strict_pq`.

No third-party TLS/FFI dependencies were added, and no live provider tokens
were probed.
