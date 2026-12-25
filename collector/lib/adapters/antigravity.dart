import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:sqlite3/sqlite3.dart';

import '../auth/cli_oauth.dart';
import '../auth/google_auth.dart';
import '../auth/oauth_http.dart';
import '../auth/os_secret_store.dart';
import '../auth/provider_disconnect.dart';
import '../auth/tokens.dart';
import '../cache.dart';
import '../http_client.dart';
import '../models.dart';
import '../parsing.dart';
import '../provider_ids.dart';
import '../provider_read_gate.dart';
import '../util.dart';

typedef AntigravityAccountCandidate = ({
  String account,
  String? plan,
  String? ideAccessToken,
  String? localModel,
  String? localNote,
  List<ModelQuota> modelQuotas,
  bool useCliToken,
});

typedef AntigravityLocalState = ({
  String? email,
  String? plan,
  String? ideAccessToken,
  String? ideRefreshToken,
  String? localModel,
  String? localNote,
  List<ModelQuota> modelQuotas,
});

typedef AntigravityAccountSource = List<AntigravityAccountCandidate> Function();
typedef AntigravityTokenResolver = Future<String?> Function(
  String account,
  bool allowDefaultGrant,
);
typedef AntigravityEmailResolver = Future<String?> Function(
  String access,
  bool usingCli,
  bool usingQuotabot,
);
typedef AntigravityLoadCodeAssist = Future<Map<String, dynamic>?> Function(
  String access,
);
typedef AntigravityOnboardUser = Future<String?> Function(
  String access,
  String? tier,
);
typedef AntigravityFetchModels = Future<Map<String, dynamic>?> Function(
  String access,
  String? project,
);
typedef AntigravityFetchQuotaSummary = Future<Map<String, dynamic>?> Function(
  String access,
  String? project,
);
typedef AntigravityFetchAgyUsage = Future<Map<String, dynamic>?> Function();

class _AntigravityRequestFailure implements Exception {
  final String method;
  final int? httpStatus;
  final int? retryAfterSeconds;
  final bool timedOut;

  const _AntigravityRequestFailure({
    required this.method,
    this.httpStatus,
    this.retryAfterSeconds,
    this.timedOut = false,
  });

  String get message {
    if (timedOut) return 'Antigravity $method request timed out';
    if (httpStatus != null) {
      return 'Antigravity $method request returned HTTP $httpStatus';
    }
    return 'Antigravity $method request failed';
  }
}

/// Antigravity (Google) adapter.
///
/// Antigravity is a VS Code fork that stores its account and Google OAuth token
/// in a globalStorage SQLite database. We read the email and plan from the
/// `antigravityAuthStatus` protobuf and query live quota from the daily Cloud
/// Code API that `agy` itself uses. After `quotabot login antigravity` the
/// adapter uses its own grant (see [GoogleAuth]); otherwise it falls back to the
/// access token the IDE currently holds, then the `agy` OS-keyring grant
/// (Windows Credential Manager, macOS Keychain, Linux secret-service under
/// `gemini` / `antigravity`), then `~/.gemini/oauth_creds.json` and the agy
/// CLI file `~/.gemini/antigravity-cli/antigravity-oauth-token`. These quota
/// calls are metadata lookups and cost no tokens. Primary account from disk;
/// additional accounts come from the cross-platform profile scan and
/// per-account caches.
class AntigravityAdapter {
  static const id = antigravityProviderId;
  static const name = antigravityProviderName;
  final AntigravityAccountSource? _accountSource;
  final AntigravityTokenResolver? _tokenResolver;
  final AntigravityEmailResolver? _emailResolver;
  final AntigravityLoadCodeAssist? _loadCodeAssistFn;
  final AntigravityOnboardUser? _onboardUserFn;
  final AntigravityFetchModels? _fetchModelsFn;
  final AntigravityFetchQuotaSummary? _fetchQuotaSummaryFn;
  final AntigravityFetchAgyUsage? _fetchAgyUsageFn;
  final http.Client? _http;
  final Duration _requestTimeout;
  final List<String> Function()? _dbPathSource;
  final String? Function()? _activeAccountSource;
  final bool Function()? _hasGeminiCredsSource;
  final bool Function()? _looksInstalledSource;
  final List<String> Function()? _storedGrantAccountsSource;
  final bool Function()? _disconnectReader;
  final ProviderReadGate _readGate;
  final bool _hasExplicitReadGate;

  AntigravityAdapter({
    AntigravityAccountSource? accountSource,
    AntigravityTokenResolver? tokenResolver,
    AntigravityEmailResolver? emailResolver,
    AntigravityLoadCodeAssist? loadCodeAssist,
    AntigravityOnboardUser? onboardUser,
    AntigravityFetchModels? fetchModels,
    AntigravityFetchQuotaSummary? fetchQuotaSummary,
    AntigravityFetchAgyUsage? fetchAgyUsage,
    http.Client? client,
    Duration requestTimeout = const Duration(seconds: 15),
    List<String> Function()? dbPathSource,
    String? Function()? activeAccountSource,
    bool Function()? hasGeminiCreds,
    bool Function()? looksInstalled,
    List<String> Function()? storedGrantAccounts,
    bool Function()? disconnectReader,
    ProviderReadGate? readGate,
  })  : _accountSource = accountSource,
        _tokenResolver = tokenResolver,
        _emailResolver = emailResolver,
        _loadCodeAssistFn = loadCodeAssist,
        _onboardUserFn = onboardUser,
        _fetchModelsFn = fetchModels,
        _fetchQuotaSummaryFn = fetchQuotaSummary,
        _fetchAgyUsageFn = fetchAgyUsage,
        _http = client,
        _requestTimeout = requestTimeout,
        _dbPathSource = dbPathSource,
        _activeAccountSource = activeAccountSource,
        _hasGeminiCredsSource = hasGeminiCreds,
        _looksInstalledSource = looksInstalled,
        _storedGrantAccountsSource = storedGrantAccounts,
        _disconnectReader = disconnectReader,
        _hasExplicitReadGate = readGate != null,
        _readGate = readGate ??
            ProviderReadGate(
              minimumLiveInterval:
                  ProviderReadGate.configuredMinimumLiveInterval,
            );

  /// Returns the set of emails for currently active Antigravity profiles.
  /// Scans IDE DBs plus the active ~/.gemini account. The "old" account list is
  /// deliberately ignored so explicitly signed-out accounts stay hidden.
  static Set<String> get currentAccounts {
    try {
      if (ProviderDisconnectStore.isDisconnected(id)) return const {};
      return AntigravityAdapter()
          ._discoverAccounts()
          .map((a) => a.account)
          .toSet();
    } catch (_) {
      return const {};
    }
  }

  // The host `agy` uses for quota. The non-prefixed cloudcode-pa host reports
  // remainingFraction=1 for every Gemini bucket, which is the Cloud Code Assist
  // allowance, not the shared pool Antigravity spends.
  static const _api = 'https://daily-cloudcode-pa.googleapis.com/v1internal';

  // The Gemini CLI's public installed-app OAuth client (shipped in the
  // open-source google-gemini/gemini-cli). quotabot uses it only to refresh the
  // user's own Gemini/Antigravity token from the refresh token the CLI already
  // stored, exactly as the CLI itself does. No new grant is created.
  static const _geminiClientId =
      '681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com';
  static const _geminiClientSecret = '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';

  // In-process cache of a freshly refreshed CLI access token, keyed by the
  // refresh token it was minted from so a switched ~/.gemini account (a
  // different refresh token) never receives the previous account's token.
  static String? _cliTokenCache;
  static String? _cliTokenCacheKey;
  static int _cliTokenExpMs = 0;

  // Default path discovery uses real per-user application directories; tests
  // exercise the same account-discovery logic through injected paths.
  // coverage:ignore-start
  /// Platform-aware paths to Antigravity globalStorage SQLite databases. Recent
  /// builds use "Antigravity IDE"; older installs used "Antigravity".
  static List<String> _antigravityDbPaths() {
    if (Platform.isWindows) {
      final appData =
          Platform.environment['APPDATA'] ?? '${home()}/AppData/Roaming';
      return [
        '$appData/Antigravity IDE/User/globalStorage/state.vscdb',
        '$appData/Antigravity/User/globalStorage/state.vscdb',
      ];
    } else if (Platform.isMacOS) {
      final base = '${home()}/Library/Application Support';
      return [
        '$base/Antigravity IDE/User/globalStorage/state.vscdb',
        '$base/Antigravity/User/globalStorage/state.vscdb',
      ];
    } else {
      final dataHome =
          Platform.environment['XDG_DATA_HOME'] ?? '${home()}/.local/share';
      return [
        '$dataHome/Antigravity IDE/User/globalStorage/state.vscdb',
        '$dataHome/Antigravity/User/globalStorage/state.vscdb',
      ];
    }
  }

  static List<String> _profileBases() {
    if (Platform.isWindows) {
      final appData =
          Platform.environment['APPDATA'] ?? '${home()}/AppData/Roaming';
      return [
        '$appData/Antigravity IDE/Profiles',
        '$appData/Antigravity/Profiles',
      ];
    } else if (Platform.isMacOS) {
      final base = '${home()}/Library/Application Support';
      return [
        '$base/Antigravity IDE/Profiles',
        '$base/Antigravity/Profiles',
      ];
    } else {
      final dataHome =
          Platform.environment['XDG_DATA_HOME'] ?? '${home()}/.local/share';
      return [
        '$dataHome/Antigravity IDE/Profiles',
        '$dataHome/Antigravity/Profiles',
      ];
    }
  }

  static List<String> _findAllDbPaths() {
    final rootPaths = _antigravityDbPaths();
    final hasModernRoot = rootPaths.any(
      (p) => p.contains('Antigravity IDE') && File(p).existsSync(),
    );
    final paths = <String>[
      for (final p in rootPaths)
        if (!hasModernRoot || p.contains('Antigravity IDE')) p,
    ];
    final profileBases = _profileBases();
    final hasModernProfiles = profileBases.any(
      (p) => p.contains('Antigravity IDE') && Directory(p).existsSync(),
    );
    for (final profilesBase in profileBases) {
      if (hasModernProfiles && !profilesBase.contains('Antigravity IDE')) {
        continue;
      }
      final profilesDir = Directory(profilesBase);
      if (profilesDir.existsSync()) {
        for (final e in profilesDir.listSync()) {
          if (e is Directory) {
            final p = '${e.path}/globalStorage/state.vscdb';
            if (File(p).existsSync()) paths.add(p);
            final p2 = '${e.path}/User/globalStorage/state.vscdb';
            if (File(p2).existsSync()) paths.add(p2);
          }
        }
      }
    }
    final seen = <String>{};
    paths.retainWhere(seen.add);
    // Sort by last modified time descending so the most recently used profile
    // (e.g. after signing in with a different account) is tried first as primary.
    paths.sort((a, b) {
      try {
        final ta = File(a).statSync().modified;
        final tb = File(b).statSync().modified;
        return tb.compareTo(ta);
      } catch (_) {
        return 0;
      }
    });
    return paths;
  }
  // coverage:ignore-end

  List<AntigravityAccountCandidate> _discoverAccounts() {
    final byAccount = <String, AntigravityAccountCandidate>{};
    final order = <String>[];
    AntigravityAccountCandidate? defaultDb;

    void add(AntigravityAccountCandidate candidate) {
      final account = candidate.account.trim();
      if (account.isEmpty) return;
      final normalized = (
        account: account,
        plan: candidate.plan,
        ideAccessToken: candidate.ideAccessToken,
        localModel: candidate.localModel,
        localNote: candidate.localNote,
        modelQuotas: candidate.modelQuotas,
        useCliToken: candidate.useCliToken,
      );
      final existing = byAccount[account];
      if (existing == null) {
        order.add(account);
        byAccount[account] = normalized;
        return;
      }
      byAccount[account] = (
        account: account,
        plan: existing.plan ?? normalized.plan,
        ideAccessToken: existing.ideAccessToken ?? normalized.ideAccessToken,
        localModel: existing.localModel ?? normalized.localModel,
        localNote: existing.localNote ?? normalized.localNote,
        modelQuotas: existing.modelQuotas.isNotEmpty
            ? existing.modelQuotas
            : normalized.modelQuotas,
        useCliToken: existing.useCliToken || normalized.useCliToken,
      );
    }

    AntigravityLocalState? activeLocalState;
    final active = _activeAccountSource != null
        ? _activeAccountSource()
        : () {
            activeLocalState = _readActiveAntigravityState();
            return activeLocalState?.email ?? _readActiveGeminiAccount();
          }();
    if (active != null) {
      add((
        account: active,
        plan: activeLocalState?.plan,
        ideAccessToken: activeLocalState?.ideAccessToken,
        localModel: activeLocalState?.localModel,
        localNote: activeLocalState?.localNote,
        modelQuotas: activeLocalState?.modelQuotas ?? const [],
        useCliToken: activeLocalState == null,
      ));
      if (activeLocalState?.ideRefreshToken != null) {
        // coverage:ignore-line
        _ideRefreshByAccount[active] = activeLocalState!.ideRefreshToken!;
      }
    }

    for (final dbPath in (_dbPathSource ?? _findAllDbPaths)()) {
      final f = File(dbPath);
      if (!f.existsSync()) continue;
      try {
        final state = _readLocalState(dbPath);
        final email = state.email;
        if (state.ideRefreshToken != null) {
          // coverage:ignore-line
          _ideRefreshByAccount[email ?? 'default'] = state.ideRefreshToken!;
        }
        if (email != null && email.isNotEmpty) {
          add((
            account: email,
            plan: state.plan,
            ideAccessToken: state.ideAccessToken,
            localModel: state.localModel,
            localNote: state.localNote,
            modelQuotas: state.modelQuotas,
            useCliToken: false,
          ));
        } else {
          defaultDb ??= (
            account: 'default',
            plan: state.plan,
            ideAccessToken: state.ideAccessToken,
            localModel: state.localModel,
            localNote: state.localNote,
            modelQuotas: state.modelQuotas,
            useCliToken: false,
          );
        }
      } catch (_) {}
    }

    if (byAccount.isEmpty && defaultDb != null) add(defaultDb);
    if (byAccount.isEmpty && (_hasGeminiCredsSource ?? _hasGeminiCreds)()) {
      add((
        account: 'default',
        plan: null,
        ideAccessToken: null,
        localModel: null,
        localNote: null,
        modelQuotas: const [],
        useCliToken: true,
      ));
    }
    if (byAccount.isEmpty) {
      for (final account in _storedGrantAccounts()) {
        add((
          account: account,
          plan: null,
          ideAccessToken: null,
          localModel: null,
          localNote: null,
          modelQuotas: const [],
          useCliToken: false,
        ));
      }
    }
    return order.map((account) => byAccount[account]!).toList();
  }

  List<String> _storedGrantAccounts() {
    final injected = _storedGrantAccountsSource;
    if (injected != null) return injected();
    final discoveryInjected = _accountSource != null ||
        _dbPathSource != null ||
        _hasGeminiCredsSource != null ||
        _activeAccountSource != null;
    if (discoveryInjected) return const [];
    return _readStoredGrantAccounts();
  }

  // coverage:ignore-start
  static List<String> _readStoredGrantAccounts() {
    try {
      final named = TokenStore.accounts(GoogleAuth.provider);
      if (named.isNotEmpty) return named;
      if (TokenStore.exists(GoogleAuth.provider)) return const ['default'];
    } catch (_) {}
    return const [];
  }
  // coverage:ignore-end

  static List<AntigravityAccountCandidate> _dedupeAccounts(
    List<AntigravityAccountCandidate> accounts,
  ) {
    final byAccount = <String, AntigravityAccountCandidate>{};
    final order = <String>[];
    for (final account in accounts) {
      final key = account.account.trim();
      if (key.isEmpty) continue;
      if (!byAccount.containsKey(key)) order.add(key);
      final existing = byAccount[key];
      byAccount[key] = existing == null
          ? (
              account: key,
              plan: account.plan,
              ideAccessToken: account.ideAccessToken,
              localModel: account.localModel,
              localNote: account.localNote,
              modelQuotas: account.modelQuotas,
              useCliToken: account.useCliToken,
            )
          : (
              account: key,
              plan: existing.plan ?? account.plan,
              ideAccessToken: existing.ideAccessToken ?? account.ideAccessToken,
              localModel: existing.localModel ?? account.localModel,
              localNote: existing.localNote ?? account.localNote,
              modelQuotas: existing.modelQuotas.isNotEmpty
                  ? existing.modelQuotas
                  : account.modelQuotas,
              useCliToken: existing.useCliToken || account.useCliToken,
            );
    }
    return order.map((account) => byAccount[account]!).toList();
  }

  // Default credential probing reads real per-user files; tests exercise this
  // branch through an injected credential-presence source.
  // coverage:ignore-start
  static bool _hasGeminiCreds() {
    for (final path in _geminiOauthPaths()) {
      if (File(path).existsSync()) return true;
    }
    for (final path in _geminiAccountsPaths()) {
      if (File(path).existsSync()) return true;
    }
    return hasAgyOsKeyringSecret();
  }

  static bool _antigravityLooksInstalled() {
    if (_hasGeminiCreds()) return true;
    for (final path in _findAllDbPaths()) {
      if (File(path).existsSync()) return true;
    }
    final h = home();
    final appData = Platform.environment['APPDATA'] ?? '$h/AppData/Roaming';
    final local = Platform.environment['LOCALAPPDATA'] ?? '$h/AppData/Local';
    final xdg = Platform.environment['XDG_DATA_HOME'] ?? '$h/.local/share';
    for (final dir in [
      '$h/.gemini/antigravity-cli',
      '$h/.gemini/antigravity',
      '$h/.antigravity',
      '$appData/Antigravity',
      '$appData/Antigravity IDE',
      '$h/Library/Application Support/Antigravity',
      '$h/Library/Application Support/Antigravity IDE',
      '$xdg/antigravity',
      '$local/agy',
    ]) {
      if (Directory(dir).existsSync()) return true;
    }
    return _agyOnPath();
  }

  static bool _agyOnPath() {
    final path = Platform.environment['PATH'] ?? '';
    final sep = Platform.isWindows ? ';' : ':';
    final names = Platform.isWindows
        ? const ['agy.exe', 'agy', 'antigravity.exe']
        : const ['agy', 'antigravity'];
    for (final dir in path.split(sep)) {
      if (dir.isEmpty) continue;
      for (final name in names) {
        if (File('$dir${Platform.pathSeparator}$name').existsSync()) {
          return true;
        }
      }
    }
    return false;
  }
  // coverage:ignore-end

  static const installedUnsignedInError =
      'Antigravity is installed - sign in with agy or the Antigravity app, or run: quotabot login antigravity';

  String _emptyDiscoveryError() {
    final looksInstalled = _looksInstalledSource;
    if (looksInstalled != null) {
      return looksInstalled()
          ? installedUnsignedInError
          : 'Antigravity not installed';
    }
    final injected = _accountSource != null ||
        _dbPathSource != null ||
        _hasGeminiCredsSource != null ||
        _activeAccountSource != null;
    if (injected) return 'Antigravity not installed';
    return _antigravityLooksInstalled()
        ? installedUnsignedInError
        : 'Antigravity not installed';
  }

  bool get _usesInjectedTestInputs =>
      _accountSource != null ||
      _tokenResolver != null ||
      _emailResolver != null ||
      _loadCodeAssistFn != null ||
      _onboardUserFn != null ||
      _fetchModelsFn != null ||
      _fetchQuotaSummaryFn != null ||
      _fetchAgyUsageFn != null ||
      _dbPathSource != null ||
      _activeAccountSource != null ||
      _hasGeminiCredsSource != null ||
      _looksInstalledSource != null ||
      _storedGrantAccountsSource != null ||
      _disconnectReader != null;

  Future<ProviderQuota> _collectAccountWithGate(
    AntigravityAccountCandidate source,
    int asOf, {
    required bool allowDefaultGrant,
  }) {
    if ((!_hasExplicitReadGate && _usesInjectedTestInputs) ||
        source.account.isEmpty ||
        source.account == 'none' ||
        source.account == 'unknown') {
      return _collectAccount(
        source,
        asOf,
        allowDefaultGrant: allowDefaultGrant,
      );
    }
    final gateIdentity = isOpaqueCredentialIdentity(source.account)
        ? source.account
        : opaqueCredentialIdentity(
            id,
            'antigravity-account-v1:${source.account}',
          );
    final observedAtMicros = DateTime.now().microsecondsSinceEpoch;
    return _readGate.run<ProviderQuota>(
      provider: id,
      credentialIdentity: gateIdentity,
      purpose: ProviderReadPurpose.usage,
      loadShared: (capture) =>
          loadSharedQuotaSnapshot(id, source.account, capture),
      saveShared: (quota) =>
          quota.ok && quota.sourceClass == ProviderSourceClass.authoritativeLive
              ? saveSharedQuotaCapture(
                  quota,
                  observedAtMicros: observedAtMicros,
                )
              : null,
      attempt: (operation) => operation.track(
        _collectAccount(
          source,
          asOf,
          allowDefaultGrant: allowDefaultGrant,
        ),
      ),
      classify: (quota) {
        if (quota.ok) return const ProviderReadDisposition.completed();
        final status = quota.httpStatus;
        if (status != null && (status == 429 || status >= 500)) {
          return ProviderReadDisposition.httpFailure(
            status,
            retryAfterSeconds: quota.retryAfterSeconds,
          );
        }
        if (quota.pipeHealth == providerPipeHealthThrottled) {
          return const ProviderReadDisposition.failed(
            ProviderReadFailure.timedOut,
          );
        }
        return const ProviderReadDisposition.completed();
      },
      deferred: (deferral) => ProviderQuota.error(
        id,
        name,
        switch (deferral.reason) {
          ProviderReadDeferralReason.cooldown =>
            'Antigravity usage read deferred',
          ProviderReadDeferralReason.busy =>
            'Antigravity usage read already in progress',
          ProviderReadDeferralReason.storageUnavailable =>
            'Antigravity usage read coordination unavailable',
          ProviderReadDeferralReason.failed =>
            'unable to read Antigravity usage',
        },
        asOf,
        account: source.account,
        httpStatus: deferral.httpStatus,
        retryAfterSeconds: deferral.retryAfterSeconds,
        pipeHealth: switch (deferral.failure) {
          ProviderReadFailure.rateLimited ||
          ProviderReadFailure.timedOut =>
            providerPipeHealthThrottled,
          ProviderReadFailure.serviceUnavailable => providerPipeHealthDegraded,
          _ => null,
        },
      ),
    );
  }

  Future<ProviderQuota> collect() async {
    final results = await collectAccounts();
    return results.first;
  }

  Future<List<ProviderQuota>> collectAccounts() async {
    final asOf = nowEpoch();
    try {
      if ((_disconnectReader ??
          () => ProviderDisconnectStore.isDisconnected(id))()) {
        return [
          ProviderQuota.error(
            id,
            name,
            providerDisconnectedMessage(id),
            asOf,
          ),
        ];
      }
      final accounts =
          _dedupeAccounts(_accountSource?.call() ?? _discoverAccounts());
      if (accounts.isEmpty) {
        final err = _emptyDiscoveryError();
        final notInstalled = err == 'Antigravity not installed';
        return [
          ProviderQuota(
            provider: id,
            displayName: name,
            account: notInstalled ? 'none' : 'unknown',
            asOf: asOf,
            ok: false,
            status: notInstalled ? 'undetected' : null,
            error: err,
          ),
        ];
      }
      // Overlap live account reads. Default-grant lending stays on the first
      // discovered identity, and Future.wait keeps that discovered order.
      // Await so a failure after the reads start stays inside this catch.
      return await Future.wait([
        for (var i = 0; i < accounts.length; i++)
          _collectAccountWithGate(
            accounts[i],
            asOf,
            allowDefaultGrant: i == 0,
          ),
      ]);
    } catch (_) {
      return [
        ProviderQuota.error(
          id,
          name,
          'unable to read Antigravity state',
          asOf,
        )
      ];
    }
  }

  Future<ProviderQuota> _collectAccount(
    AntigravityAccountCandidate source,
    int asOf, {
    required bool allowDefaultGrant,
  }) async {
    var account = source.account;
    final plan = source.plan;

    ProviderQuota offline(
      String note, {
      int? httpStatus,
      int? retryAfterSeconds,
    }) =>
        ProviderQuota(
          provider: id,
          displayName: name,
          account: account,
          plan: plan,
          asOf: asOf,
          ok: true,
          error: note,
          status: source.localModel,
          details: [
            if (source.localNote != null) source.localNote!,
          ],
          windows: const [],
          modelQuotas: source.modelQuotas,
          perMachine: true,
          httpStatus: httpStatus,
          retryAfterSeconds: retryAfterSeconds,
        );

    try {
      String? access;
      var usingQuotabot = false;
      var usingCli = false;
      // True only when the token is the provider-default grant, not one stored
      // for this specific account. The default slot is not owner-stamped, so it
      // can belong to a different account; the email cross-check below must
      // verify a default-grant token and fail closed if it cannot. An
      // account-specific grant is trusted for its account without that check.
      var usedDefaultGrant = false;

      // Account-specific grant first; only fall back to the default grant when
      // it is allowed (the first discovered account) and this account has none,
      // and remember that the fallback was used. Matches the prior behavior of
      // `_resolveGrant(account, useCliToken ? false : allowDefaultGrant)` while
      // exposing whether the default was used.
      access = await _resolveGrant(account, false);
      if (access != null) {
        usingQuotabot = true;
      } else if (!source.useCliToken && allowDefaultGrant) {
        access = await _resolveGrant(account, true);
        if (access != null) {
          usingQuotabot = true;
          usedDefaultGrant = true;
        }
      }

      // Mint a fresh token from the IDE's own stored refresh token (Antigravity's
      // client, which the quota endpoint accepts) before falling back to the
      // possibly-expired IDE access token, so a live read works without login.
      if (access == null) {
        final ideRefresh = _ideRefreshByAccount[account];
        if (ideRefresh != null) {
          // coverage:ignore-start
          access = (await GoogleAuth().refresh(ideRefresh))?.accessToken;
          if (access != null) usingQuotabot = true;
          // coverage:ignore-end
        }
      }

      if (access == null && source.useCliToken) {
        access = source.ideAccessToken ?? await _getCliAccess();
        usingCli = access != null;
      }
      if (access == null && source.useCliToken && account == 'default') {
        access = await _resolveGrant(account, allowDefaultGrant);
        usingQuotabot = access != null;
      }
      if (!source.useCliToken) {
        access ??= source.ideAccessToken;
      }

      final load = access == null
          ? null
          : await (_loadCodeAssistFn ?? _loadCodeAssist)(access);
      if (access == null || load == null) {
        if (allowDefaultGrant || source.useCliToken) {
          final agySummary = await _agyUsageSummary();
          var agyWindows =
              antigravityQuotaSummaryWindows(agySummary, now: asOf);
          if (agySummary != null && agyWindows != null && agyWindows.isEmpty) {
            agyWindows = antigravityQuotaSummaryWindows(
              agySummary,
              now: asOf,
              includeUntouchedNamedPools: true,
            );
          }
          if (agySummary != null &&
              agyWindows != null &&
              agyWindows.isNotEmpty) {
            final agyModelQuotas =
                antigravityQuotaSummaryModelQuotas(agySummary);
            return ProviderQuota(
              provider: id,
              displayName: name,
              account: account,
              plan: plan,
              asOf: asOf,
              source: 'agy_usage_cli',
              status: source.localModel,
              details: [
                if (source.localNote != null) source.localNote!,
              ],
              windows: agyWindows,
              modelQuotas: agyModelQuotas,
            );
          }
        }
        return offline(
          'no live quota (this machine only) - run: quotabot login antigravity (then sign in with this account)',
        );
      }

      final tokenEmail = await _resolveTokenEmail(
        access,
        usingCli: usingCli,
        usingQuotabot: usingQuotabot,
      );
      if (tokenEmail != null) {
        if (account != 'default' &&
            tokenEmail.toLowerCase() != account.toLowerCase()) {
          return offline(
            'local Antigravity status found (this machine only); live quota token is signed in to another account',
          );
        }
        account = tokenEmail;
      } else if (usedDefaultGrant && account != 'default') {
        // The token is the provider-default grant, which may belong to a
        // different account, and we could not resolve its email to confirm it is
        // this account's. Fail closed rather than risk labeling another account's
        // quota as this one. An account-specific grant is not affected (it is
        // this account's by construction), so a transient userinfo failure only
        // hides a default-grant-backed first account, and self-heals next read.
        return offline(
          'local Antigravity status found (this machine only); could not verify '
          'the live quota token belongs to this account',
        );
      }

      // Also try to extract email from the load response. Only accept a
      // string-valued key: `user` is often an object, and stringifying it would
      // assign a "{email: ...}" blob as the account.
      if (account == 'default' || account == source.account) {
        final loadEmail = findKey(load, 'email') ?? findKey(load, 'userEmail');
        if (loadEmail is String && loadEmail.isNotEmpty) {
          account = loadEmail;
        }
      }

      var project = _extractProjectId(findKey(load, 'cloudaicompanionProject'));
      // A project returned by loadCodeAssist means this account is already
      // onboarded. Repeating onboardUser on every short-lived CLI process adds
      // a needless mutation and another timeout/rate-limit boundary. This
      // matches the official Gemini CLI setup flow: onboard only when the load
      // response has no usable project.
      if (project == null) {
        final onboarded = _projectCache[account];
        if (onboarded != null) {
          project = onboarded;
        } else {
          final tier = _pickOnboardTier(
            load['allowedTiers'],
            (load['currentTier'] is Map)
                ? (load['currentTier'] as Map)['id']?.toString()
                : null,
          );
          final p = await (_onboardUserFn ?? _onboardUser)(access, tier);
          if (p != null) {
            project = p;
            _projectCache[account] = p;
          }
        }
      }

      // An empty retrieveUserQuotaSummary body is the stale all-available
      // shape. Injected catalog tests skip the summary on purpose; a live
      // read with no project must not send that body or trust the model table.
      final injectedSummarySkip = _fetchQuotaSummaryFn == null &&
          _http == null &&
          (_loadCodeAssistFn != null ||
              _fetchModelsFn != null ||
              _onboardUserFn != null);
      if (project == null && !injectedSummarySkip) {
        return offline(
          source.localModel != null
              ? 'connected (this machine only); Antigravity local status is available, but live quota needs an onboarded project'
              : 'connected (this machine only); Antigravity live quota needs an onboarded project',
        );
      }

      final summary = await _quotaSummary(access, project);
      final models = await (_fetchModelsFn ?? _fetchAvailableModels)(
        access,
        project,
      );
      var effectiveSummary = summary;
      var effectiveSummaryWindows =
          antigravityQuotaSummaryWindows(summary, now: asOf);
      if (summary != null && effectiveSummaryWindows == null) {
        return offline(
          source.localModel != null
              ? 'connected (this machine only); Antigravity local status is available, but live quota windows are unreadable'
              : 'connected (this machine only); Antigravity live quota summary is unreadable',
        );
      }
      var quotaSource = null as String?;
      var omittedPoolNote = null as String?;
      // The live summary drops or omits a named pool; the model table still
      // lists active drawn or spent models. Prefer first-party `agy usage
      // --json`, which keeps both groups (including spent and untouched pools),
      // and otherwise restore the omitted pool from the model table.
      final withOmittedPool =
          antigravitySummaryWithOmittedPool(summary, models, asOf);
      final missingNamedPool =
          withOmittedPool == null && antigravitySummaryMissingPool(summary);
      if (withOmittedPool != null || missingNamedPool) {
        Map<String, dynamic>? agySummary;
        List<QuotaWindow>? agyWindows;
        if (allowDefaultGrant || source.useCliToken) {
          agySummary = await _agyUsageSummary();
          agyWindows = antigravityQuotaSummaryWindows(agySummary, now: asOf);
        }
        // A partial CLI response must not displace either live pool.
        final baselineSummary = withOmittedPool ?? summary!;
        final expected = antigravityQuotaSummaryModelQuotas(baselineSummary);
        final reported = antigravityQuotaSummaryModelQuotas(agySummary);
        bool sameReset(int? a, int? b) =>
            a == b || (a != null && b != null && (a - b).abs() <= 60);
        if (agySummary != null &&
            agyWindows != null &&
            agyWindows.isNotEmpty &&
            expected.every((pool) => reported.any((row) =>
                row.model.toLowerCase() == pool.model.toLowerCase() &&
                (pool.usedPercent != 100 ||
                    (row.usedPercent == 100 &&
                        sameReset(row.resetsAt, pool.resetsAt)))))) {
          effectiveSummary = agySummary;
          effectiveSummaryWindows = agyWindows;
          quotaSource = 'agy_usage_cli';
        } else if (withOmittedPool != null) {
          effectiveSummary = withOmittedPool;
          effectiveSummaryWindows =
              antigravityQuotaSummaryWindows(withOmittedPool, now: asOf);
          final restoredPool = expected.last;
          omittedPoolNote = restoredPool.usedPercent == 100
              ? '${restoredPool.model} is spent per the model '
                  'table; the quota summary omitted it'
              : '${restoredPool.model} was restored from the model '
                  'table; the quota summary omitted it';
        }
      }
      // When the Cloud Code summary returned no active metered windows (for
      // example, untouched buckets that omit resetTime or a free-tier grant
      // that omits the Gemini pool), consult the first-party zero-token
      // `agy usage --json` CLI command for this host's active login before
      // falling back to per-model quota windows.
      Map<String, dynamic>? untouchedAgySummary;
      if ((effectiveSummary == null || effectiveSummaryWindows!.isEmpty) &&
          (allowDefaultGrant || source.useCliToken)) {
        final agySummary = await _agyUsageSummary();
        final agyWindows =
            antigravityQuotaSummaryWindows(agySummary, now: asOf);
        if (agySummary != null && agyWindows != null && agyWindows.isNotEmpty) {
          effectiveSummary = agySummary;
          effectiveSummaryWindows = agyWindows;
          quotaSource = 'agy_usage_cli';
        } else if (agySummary != null &&
            agyWindows != null &&
            agyWindows.isEmpty) {
          untouchedAgySummary = agySummary;
        }
      }
      // Grouped weekly and five-hour buckets from retrieveUserQuotaSummary (or
      // first-party `agy usage --json`) are the pool agy spends. Fall back to
      // the live model table when the summary returned no metered windows, and
      // accept untouched 100%-free `agy usage --json` pools when neither path
      // reports an active reset.
      var windows =
          (effectiveSummary == null || effectiveSummaryWindows!.isEmpty)
              ? antigravityWindows(models, asOf)
              : effectiveSummaryWindows;
      if (windows.isEmpty && untouchedAgySummary != null) {
        final untouchedWindows = antigravityQuotaSummaryWindows(
          untouchedAgySummary,
          now: asOf,
          includeUntouchedNamedPools: true,
        );
        if (untouchedWindows != null && untouchedWindows.isNotEmpty) {
          effectiveSummary = untouchedAgySummary;
          effectiveSummaryWindows = untouchedWindows;
          windows = untouchedWindows;
          quotaSource = 'agy_usage_cli';
        }
      }
      // Authoritative live quota from the Cloud Code endpoint. The local
      // userStatus cache is this-machine state, so it is only used by the
      // offline path and must not override a successful live read.
      final tableModelQuotas = antigravityModelQuotasFromLive(
        models,
        windows: windows,
      );
      var liveModelQuotas = quotaSource == 'agy_usage_cli' ||
              withOmittedPool != null ||
              antigravitySummaryPrefersNamedPools(
                effectiveSummary,
                tableModelQuotas,
                asOf,
              )
          ? antigravityQuotaSummaryModelQuotas(effectiveSummary)
          : tableModelQuotas;
      if (liveModelQuotas.isEmpty) {
        liveModelQuotas = antigravityQuotaSummaryModelQuotas(effectiveSummary);
      }

      if (windows.isEmpty) {
        return offline(source.localModel != null
            ? 'connected (this machine only); Antigravity local status is available, but live quota windows are not exposed here yet'
            : 'connected (this machine only); Antigravity is not returning live quota here yet');
      }
      final cardWindows = antigravityWindowsWithModelCluster(
        windows,
        liveModelQuotas,
        asOf,
      );

      return ProviderQuota(
        provider: id,
        displayName: name,
        account: account,
        plan: plan ?? _planFromLoad(load),
        asOf: asOf,
        source: quotaSource,
        status: source.localModel,
        details: [
          if (source.localNote != null) source.localNote!,
          if (omittedPoolNote != null) omittedPoolNote,
        ],
        windows: cardWindows,
        modelQuotas: liveModelQuotas,
      );
    } on _AntigravityRequestFailure catch (failure) {
      final status = failure.httpStatus;
      if (status == 401 || status == 403) {
        return offline(
          '${failure.message} - run: quotabot login antigravity '
          '(then sign in with this account)',
          httpStatus: status,
          retryAfterSeconds: failure.retryAfterSeconds,
        );
      }
      final health = failure.timedOut
          ? providerPipeHealthThrottled
          : status == null
              ? null
              : providerPipeHealthForHttpStatus(status);
      return ProviderQuota(
        provider: id,
        displayName: name,
        account: account,
        plan: plan,
        asOf: asOf,
        ok: false,
        error: failure.message,
        pipeHealth: health,
        httpStatus: status,
        retryAfterSeconds: failure.retryAfterSeconds,
      );
    } catch (e) {
      final health = providerPipeHealthForReadError(e);
      return ProviderQuota(
        provider: id,
        displayName: name,
        account: account,
        plan: plan,
        asOf: asOf,
        ok: false,
        error: health == providerPipeHealthThrottled
            ? 'Antigravity read timed out'
            : 'unable to read Antigravity state',
        pipeHealth: health,
      );
    }
  }

  Future<String?> _resolveGrant(String account, bool allowDefaultGrant) async {
    try {
      if (_tokenResolver != null) {
        return await _tokenResolver(account, allowDefaultGrant);
      }
      final auth = GoogleAuth();
      return await auth.freshAccessToken(account: account) ??
          (allowDefaultGrant ? await auth.freshAccessToken() : null);
    } catch (_) {
      return null;
    }
  }

  Future<String?> _resolveTokenEmail(
    String access, {
    required bool usingCli,
    required bool usingQuotabot,
  }) async {
    try {
      if (_emailResolver != null) {
        return await _emailResolver(access, usingCli, usingQuotabot);
      }
      if (usingCli && !usingQuotabot) {
        return await _getCliEmail(access);
      }
      return await GoogleAuth().emailForAccessToken(access);
    } catch (_) {
      return null;
    }
  }

  // --- Cloud Code API ---------------------------------------------------------

  // Cached onboarded project id per account, so onboarding runs at most once
  // per process instead of on every refresh.
  static final Map<String, String> _projectCache = {};

  // The IDE's own stored refresh token (Antigravity's OAuth client), captured
  // per account from state.vscdb during this instance's discovery. Refreshing
  // it mints a token the quota endpoint accepts, so a live read works without an
  // explicit `login antigravity` even after the IDE's short-lived access token
  // expired. Instance-scoped, so it never leaks between collects.
  final Map<String, String> _ideRefreshByAccount = {};

  static const _metadata = {
    'ideType': 'ANTIGRAVITY',
    'platform': 'PLATFORM_UNSPECIFIED',
    'pluginType': 'GEMINI',
  };

  Future<Map<String, dynamic>?> _loadCodeAssist(String access) =>
      _post(access, 'loadCodeAssist', {'metadata': _metadata});

  Future<Map<String, dynamic>?> _fetchAvailableModels(
    String access,
    String? project,
  ) =>
      _post(access, 'fetchAvailableModels', {
        if (project != null) 'project': project,
      });

  Future<Map<String, dynamic>?> _retrieveUserQuotaSummary(
    String access,
    String? project,
  ) =>
      _post(access, 'retrieveUserQuotaSummary', {
        if (project != null) 'project': project,
      });

  /// Grouped weekly and five-hour limits. Injected catalog-only tests skip this
  /// so they keep covering the fetchAvailableModels parser; production and
  /// MockClient paths always read the summary `agy` uses.
  Future<Map<String, dynamic>?> _quotaSummary(
    String access,
    String? project,
  ) {
    if (_fetchQuotaSummaryFn != null) {
      return _fetchQuotaSummaryFn(access, project);
    }
    if (_http == null &&
        (_loadCodeAssistFn != null ||
            _fetchModelsFn != null ||
            _onboardUserFn != null)) {
      return Future<Map<String, dynamic>?>.value(null);
    }
    if (project == null) return Future<Map<String, dynamic>?>.value(null);
    return _retrieveUserQuotaSummary(access, project);
  }

  /// Prefers the Google One `paidTier` name. `currentTier` is the Cloud Code
  /// Assist API tier and stays `free-tier` for consumer accounts, so it is not
  /// a plan signal.
  static String? _planFromLoad(Map<String, dynamic> load) {
    final paid = findKey(load, 'paidTier');
    if (paid is Map) {
      final name = paid['name']?.toString().trim();
      if (name != null && name.isNotEmpty) return name;
    }
    final current = findKey(load, 'currentTier');
    if (current is! Map) return null;
    final id = current['id']?.toString();
    if (id == 'free-tier') return null;
    final name = current['name']?.toString().trim();
    if (name != null && name.isNotEmpty) return name;
    return null;
  }

  /// Reads a Cloud Code project id from a `cloudaicompanionProject` value that
  /// may be a bare string or a `{id: ...}` object.
  static String? _extractProjectId(dynamic v) {
    if (v is String && v.isNotEmpty) return v;
    if (v is Map && v['id'] is String && (v['id'] as String).isNotEmpty) {
      return v['id'] as String;
    }
    return null;
  }

  /// Chooses the tier to onboard with: the default tier, else the first with an
  /// id, else LEGACY, else whatever the load response reported.
  static String? _pickOnboardTier(dynamic allowedTiers, String? fromLoad) {
    if (allowedTiers is! List || allowedTiers.isEmpty) return fromLoad;
    bool hasId(dynamic t) =>
        t is Map && t['id'] is String && (t['id'] as String).isNotEmpty;
    for (final t in allowedTiers) {
      if (hasId(t) && (t as Map)['isDefault'] == true) return t['id'] as String;
    }
    for (final t in allowedTiers) {
      if (hasId(t)) return (t as Map)['id'] as String;
    }
    return 'LEGACY';
  }

  /// Onboards the account for [tier] so the model-quota endpoint is permitted,
  /// returning the provisioned project id. Retries while provisioning settles.
  Future<String?> _onboardUser(String access, String? tier) async {
    final payload = {if (tier != null) 'tierId': tier, 'metadata': _metadata};
    for (var attempt = 0; attempt < 5; attempt++) {
      final resp = await _post(access, 'onboardUser', payload);
      // An injected no-data result stops provisioning. Production HTTP and
      // transport failures carry their bounded request evidence to the outer
      // account result instead of spinning here.
      if (resp == null) return null;
      if (resp['done'] == true) {
        final proj = _extractProjectId(
          (resp['response'] is Map)
              ? (resp['response'] as Map)['cloudaicompanionProject']
              : null,
        );
        if (proj != null) return proj;
        return null;
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    return null;
  }

  Future<Map<String, dynamic>?> _post(
    String access,
    String method,
    Map<String, dynamic> body,
  ) async {
    late final http.Response resp;
    try {
      resp = await sendMetadataRequest(
        _http ?? sharedHttpClient,
        Uri.parse('$_api:$method'),
        method: 'POST',
        headers: {
          'Authorization': 'Bearer $access',
          'Content-Type': 'application/json',
          'User-Agent': 'antigravity',
        },
        body: jsonEncode(body),
        followRedirects: false,
        maxResponseBytes: 512 * 1024,
        timeout: _requestTimeout,
      );
    } on TimeoutException {
      throw _AntigravityRequestFailure(method: method, timedOut: true);
    } on http.ClientException {
      throw _AntigravityRequestFailure(method: method);
    } on IOException {
      throw _AntigravityRequestFailure(method: method);
    }
    if (resp.statusCode != 200) {
      throw _AntigravityRequestFailure(
        method: method,
        httpStatus: resp.statusCode,
        retryAfterSeconds: retryAfterSeconds(resp.headers['retry-after']),
      );
    }
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  bool get _hasInjectedTestHooks =>
      _accountSource != null ||
      _tokenResolver != null ||
      _emailResolver != null ||
      _loadCodeAssistFn != null ||
      _onboardUserFn != null ||
      _fetchModelsFn != null ||
      _fetchQuotaSummaryFn != null ||
      _http != null;

  Future<Map<String, dynamic>?> _agyUsageSummary() async {
    if (_fetchAgyUsageFn != null) {
      return _fetchAgyUsageFn();
    }
    if (_hasInjectedTestHooks) return null;
    return _runAgyUsageCli();
  }

  // Subprocess execution of the user's installed `agy` CLI is tied to the host
  // machine; parser and adapter integration are tested via `fetchAgyUsage`.
  // coverage:ignore-start
  static const int _maxAgyUsageBytes = 256 * 1024;
  static const Duration _agyUsageTimeout = Duration(seconds: 8);

  static String? _findAgyExecutable() {
    final absoluteCandidates = <String>[
      if (Platform.isWindows) ...[
        if (Platform.environment['LOCALAPPDATA'] case final local?
            when local.isNotEmpty)
          '$local\\agy\\bin\\agy.exe',
        '${home()}\\AppData\\Local\\agy\\bin\\agy.exe',
      ] else ...[
        '${home()}/.local/bin/agy',
        '/usr/local/bin/agy',
      ],
    ];
    for (final candidate in absoluteCandidates) {
      if (File(candidate).existsSync()) return candidate;
    }
    return resolvePathExecutable(Platform.isWindows ? 'agy.exe' : 'agy');
  }

  static Future<Map<String, dynamic>?> _runAgyUsageCli() async {
    final exe = _findAgyExecutable();
    if (exe == null) return null;
    Process? process;
    try {
      process = await Process.start(
        exe,
        const ['usage', '--json'],
        runInShell: false,
      );
      final bytes = <int>[];
      var overflow = false;
      final stdoutDone = process.stdout.listen((chunk) {
        if (overflow) return;
        if (bytes.length + chunk.length > _maxAgyUsageBytes) {
          overflow = true;
          process?.kill();
          return;
        }
        bytes.addAll(chunk);
      }).asFuture<void>();
      final stderrDrain = process.stderr.drain<void>();
      final results = await Future.wait<Object?>([
        process.exitCode,
        stdoutDone,
        stderrDrain,
      ]).timeout(_agyUsageTimeout);
      final exitCode = results[0] as int;
      if (overflow || exitCode != 0 || bytes.isEmpty) return null;
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
      return antigravityQuotaSummaryFromAgyUsageJson(decoded);
    } catch (_) {
      try {
        process?.kill();
      } catch (_) {}
      return null;
    }
  }
  // coverage:ignore-end

  // --- Local state ------------------------------------------------------------

  /// Returns account metadata from the SQLite DB. The IDE access token is a
  /// fallback used only when quotabot has no grant of its own.
  static AntigravityLocalState _readLocalState(String dbPath) {
    if (FileSystemEntity.typeSync(dbPath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException(
        'Antigravity state database must be a regular file',
        dbPath,
      );
    }
    final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
      String? authRaw = _value(db, 'antigravityAuthStatus');
      String? tokenRaw = _value(db, 'antigravityUnifiedStateSync.oauthToken');
      String? userStatusRaw =
          _value(db, 'antigravityUnifiedStateSync.userStatus');

      String? email, plan, localModel, localNote;
      List<int>? authProtoBytes;
      if (authRaw != null) {
        final status = jsonDecode(authRaw) as Map<String, dynamic>;
        email = status['email']?.toString();
        final b64 = status['userStatusProtoBinaryBase64'];
        if (b64 is String) {
          final bytes = _decodeBase64Bytes(b64);
          if (bytes != null) {
            authProtoBytes = bytes;
            final parsed = antigravityUserStatusFromProto(bytes);
            plan = planFromProto(bytes) ?? parsed?.plan;
            localModel = parsed?.model;
            localNote = parsed?.note;
          }
        }
      }
      final localStatus = userStatusRaw == null
          ? null
          : _userStatusFromStoredValue(userStatusRaw);
      if (localStatus != null) {
        email ??= localStatus.email;
        plan ??= localStatus.plan;
        localModel ??= localStatus.model;
        localNote ??= localStatus.note;
      }
      // Per-model quota lives in the unified userStatus blob (the richer
      // source); fall back to the proto embedded in antigravityAuthStatus.
      var modelQuotas = const <ModelQuota>[];
      final userStatusBytes =
          userStatusRaw == null ? null : _decodeBase64Bytes(userStatusRaw);
      for (final src in [userStatusBytes, authProtoBytes]) {
        if (src == null) continue;
        final q = antigravityModelQuotas(src);
        if (q.isNotEmpty) {
          modelQuotas = q;
          break;
        }
      }

      final access = tokenRaw == null
          ? null
          : findEmbeddedToken(tokenRaw, r'ya29\.[A-Za-z0-9._\-]{30,}');
      // Capture the IDE's refresh token (Antigravity's client) so a live read
      // can mint a fresh, endpoint-accepted token without an explicit login.
      final ideRefresh = tokenRaw == null
          ? null
          : findEmbeddedToken(tokenRaw, r'1//[A-Za-z0-9._\-]{20,}');
      return (
        email: email,
        plan: plan,
        ideAccessToken: access,
        ideRefreshToken: ideRefresh,
        localModel: localModel,
        localNote: localNote,
        modelQuotas: modelQuotas,
      );
    } finally {
      db.close();
    }
  }

  static ({String? email, String? plan, String? model, String? note})?
      _userStatusFromStoredValue(String raw) {
    final bytes = _decodeBase64Bytes(raw);
    if (bytes == null) return null;
    return antigravityUserStatusFromProto(bytes);
  }

  static List<int>? _decodeBase64Bytes(String raw) {
    final compact = raw.trim().replaceAll(RegExp(r'\s+'), '');
    if (compact.isEmpty) return null;
    for (final candidate in [
      compact,
      compact.replaceAll('-', '+').replaceAll('_', '/'),
    ]) {
      try {
        final padded = candidate + '=' * ((4 - candidate.length % 4) % 4);
        return base64Decode(padded);
      } catch (_) {}
    }
    return null;
  }

  static String? _value(Database db, String key) {
    final rows = db.select('SELECT value FROM ItemTable WHERE key=?', [key]);
    if (rows.isEmpty) return null;
    return _asString(rows.first['value']);
  }

  static String? _asString(Object? v) {
    if (v is String) return v;
    if (v is List<int>) return utf8.decode(v, allowMalformed: true);
    return v?.toString();
  }

  // --- Gemini / Antigravity CLI auth ( ~/.gemini ) ---------------------------
  // The active login (after CLI `agy` or antigravity login, or account switch) lives here.
  // IDE state.vscdb may be stale after browser/CLI switches. Prefer by mtime.

  // Gemini CLI helpers are tied to the user's real home directory and Google's
  // token endpoint; adapter behavior is tested through injected account sources
  // and mocked Cloud Code calls.
  // coverage:ignore-start
  static String _geminiDir() => '${home()}/.gemini';
  static String _geminiOauthPath() => '${_geminiDir()}/oauth_creds.json';
  static String _geminiAccountsPath() => '${_geminiDir()}/google_accounts.json';

  static List<String> _geminiOauthPaths() => [
        _geminiOauthPath(),
        '${_geminiDir()}/antigravity-cli/oauth_creds.json',
        '${_geminiDir()}/antigravity-cli/antigravity-oauth-token',
        '${_geminiDir()}/antigravity/oauth_creds.json',
      ];

  static List<String> _geminiAccountsPaths() => [
        _geminiAccountsPath(),
        '${_geminiDir()}/antigravity-cli/google_accounts.json',
        '${_geminiDir()}/antigravity/google_accounts.json',
      ];

  static Future<String?> _getCliAccess() => _getGeminiAccessFresh();

  static Future<String?> _getCliEmail(String access) => _getGeminiEmail(access);

  /// Returns a usable Gemini/Antigravity access token, refreshing it when the
  /// one the CLI stored has expired. Access tokens live ~1 hour, so reading the
  /// file verbatim returns a dead token most of the time; we mint a fresh one
  /// from the stored refresh token (the CLI's own flow) when needed.
  static Future<String?> _getGeminiAccessFresh() async {
    try {
      for (final material in _cliOauthMaterials()) {
        final tok = await _accessFromCliOauth(material);
        if (tok != null && tok.isNotEmpty) return tok;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static Iterable<CliOauthMaterial> _cliOauthMaterials() sync* {
    final keyring = readAgyOsKeyringSecret();
    if (keyring != null) {
      final parsed = parseCliOauthSecret(keyring);
      if (parsed != null) yield parsed;
    }
    for (final path in _geminiOauthPaths()) {
      final raw = readBoundedLocalFile(File(path));
      if (raw == null) continue;
      try {
        final parsed = parseCliOauthSecret(raw);
        if (parsed != null) yield parsed;
      } catch (_) {}
    }
  }

  static Future<String?> _accessFromCliOauth(CliOauthMaterial material) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (cliOauthAccessIsFresh(material, nowMs: nowMs)) {
      return material.accessToken;
    }
    final refresh = material.refreshToken;
    if (refresh == null || refresh.isEmpty) return material.accessToken;
    if (_cliTokenCache != null &&
        _cliTokenCacheKey == refresh &&
        nowMs < _cliTokenExpMs - 60000) {
      return _cliTokenCache;
    }
    if (material.antigravityClient) {
      final refreshed = await GoogleAuth().refresh(refresh);
      final tok = refreshed?.accessToken;
      if (tok == null || tok.isEmpty) return material.accessToken;
      _cliTokenCache = tok;
      _cliTokenCacheKey = refresh;
      _cliTokenExpMs = refreshed!.expiresAt == null
          ? nowMs + 3600 * 1000
          : refreshed.expiresAt! * 1000;
      return tok;
    }

    final resp = await postOAuthTokenRequest(
      uri: Uri.parse('https://oauth2.googleapis.com/token'),
      headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
      bodyFields: {
        'grant_type': 'refresh_token',
        'refresh_token': refresh,
        'client_id': _geminiClientId,
        'client_secret': _geminiClientSecret,
      },
      timeout: const Duration(seconds: 10),
    );
    if (resp.statusCode != 200) return material.accessToken;
    final fresh = jsonDecode(resp.body) as Map<String, dynamic>;
    final tok = fresh['access_token']?.toString();
    if (tok == null || tok.isEmpty) return material.accessToken;
    final expiresIn = (fresh['expires_in'] as num?)?.toInt() ?? 3600;
    _cliTokenCache = tok;
    _cliTokenCacheKey = refresh;
    _cliTokenExpMs = nowMs + expiresIn * 1000;
    return tok;
  }

  static Future<String?> _getGeminiEmail(String access) async {
    // The current Antigravity CLI can update oauth_creds.json without updating
    // the legacy google_accounts.json active pointer. Prefer the signed id-token
    // claim when present, then fall back to the older account file.
    final fromIdToken = _emailFromGeminiOauthIdToken();
    if (fromIdToken != null) return fromIdToken;
    try {
      for (final path in _geminiAccountsPaths()) {
        final raw = readBoundedLocalFile(File(path));
        if (raw == null) continue;
        final aj = jsonDecode(raw) as Map<String, dynamic>;
        final act = aj['active']?.toString();
        if (act != null && act.isNotEmpty) return act;
      }
    } catch (_) {}
    // Fallback: ask Google with the token.
    return GoogleAuth().emailForAccessToken(access);
  }

  static String? _readActiveGeminiAccount() {
    final fromIdToken = _emailFromGeminiOauthIdToken();
    if (fromIdToken != null) return fromIdToken;
    try {
      for (final path in _geminiAccountsPaths()) {
        final raw = readBoundedLocalFile(File(path));
        if (raw == null) continue;
        final aj = jsonDecode(raw) as Map<String, dynamic>;
        final act = aj['active']?.toString();
        if (act != null && act.isNotEmpty) return act;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static AntigravityLocalState? _readActiveAntigravityState() {
    for (final dbPath in _findAllDbPaths()) {
      final f = File(dbPath);
      if (!f.existsSync()) continue;
      try {
        final state = _readLocalState(dbPath);
        if (state.email != null && state.email!.isNotEmpty) return state;
      } catch (_) {}
    }
    return null;
  }

  static String? _emailFromGeminiOauthIdToken() {
    try {
      for (final material in _cliOauthMaterials()) {
        final email = _emailFromJwt(material.idToken);
        if (email != null) return email;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static String? _emailFromJwt(String? token) {
    if (token == null || token.isEmpty || token.length > 16 * 1024) {
      return null;
    }
    final parts = token.split('.');
    if (parts.length < 2 || parts[1].length > 12 * 1024) return null;
    try {
      final payload =
          utf8.decode(base64Url.decode(base64Url.normalize(parts[1])));
      final decoded = jsonDecode(payload) as Map<String, dynamic>;
      final email = decoded['email'];
      return email is String && email.isNotEmpty ? email : null;
    } catch (_) {
      return null;
    }
  }

  // coverage:ignore-end
}
