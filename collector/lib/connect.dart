/// Read-only agent harness connection snippet renderer and in-process MCP
/// self-verification helper for `quotabot connect`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';

import 'mcp.dart';
import 'models.dart';
import 'provider_ids.dart';
import 'util.dart';

const String connectReportSchema = 'quotabot.connect.v1';

const List<String> connectTargets = <String>[
  'claude',
  'codex',
  'opencode-1',
  'opencode-2',
  'openclaw',
  'hermes',
  'antigravity',
  'litellm',
];

const List<String> _advisoryTools = <String>[
  'decide_now',
  'list_quotas',
  'suggest_provider',
  'check_provider_availability',
  'list_models',
  'suggest_model',
];

const List<String> _openCodeDeniedTools = <String>[
  'quotabot_reserve_provider',
  'quotabot_release_provider',
  'quotabot_renew_lease',
  'quotabot_report_outcome',
];

const String _loopbackMcpUrl = 'http://127.0.0.1:8722/mcp';

/// Normalizes a user-supplied harness identifier, returning null if unsupported.
String? normalizeConnectTarget(String raw) {
  final value = raw.trim().toLowerCase();
  if (connectTargets.contains(value)) return value;
  if (value == 'claude-code') return 'claude';
  if (value == 'agy' || value == 'antigravity-cli') return 'antigravity';
  return null;
}

/// Detects harness configuration directories present on disk without reading
/// any files or credentials or mutating host state.
List<String> detectInstalledHarnesses({
  String? homePath,
  String? appDataPath,
  String? xdgConfigPath,
  String? xdgDataPath,
  String? localAppDataPath,
  Map<String, String>? environment,
  bool Function(String path)? exists,
}) {
  final env = environment ?? Platform.environment;
  final h = homePath ?? home();
  final appData = appDataPath ?? env['APPDATA'] ?? '$h/AppData/Roaming';
  final xdgConfig = xdgConfigPath ?? env['XDG_CONFIG_HOME'] ?? '$h/.config';
  final xdgData = xdgDataPath ?? env['XDG_DATA_HOME'] ?? '$h/.local/share';
  final localAppData =
      localAppDataPath ?? env['LOCALAPPDATA'] ?? '$h/AppData/Local';
  final pathExists =
      exists ?? (p) => File(p).existsSync() || Directory(p).existsSync();

  final detected = <String>[];
  if (pathExists('$h/.claude') || pathExists('$h/.claude.json')) {
    detected.add('claude');
  }
  final codexEnv = env['CODEX_HOME']?.trim();
  final codexHome =
      codexEnv != null && codexEnv.isNotEmpty ? codexEnv : '$h/.codex';
  if (pathExists(codexHome)) {
    detected.add('codex');
  }
  if (pathExists('$xdgConfig/opencode') || pathExists('$appData/opencode')) {
    detected.add('opencode-2');
  }
  if (pathExists('$h/.openclaw') || pathExists('$xdgConfig/openclaw')) {
    detected.add('openclaw');
  }
  if (pathExists('$h/.hermes') || pathExists('$xdgConfig/hermes')) {
    detected.add('hermes');
  }
  final passive = detectInstalledAgenticTools(
    homePath: h,
    appDataPath: appData,
    xdgDataPath: xdgData,
    localAppDataPath: localAppData,
    exists: pathExists,
  );
  if (passive.contains(antigravityProviderId)) {
    detected.add('antigravity');
  }
  return List<String>.unmodifiable(detected);
}

class HarnessConnectionGuide {
  final String harness;
  final String displayName;
  final String transport;
  final String configPathHint;
  final Map<String, dynamic>? mcpConfigJson;
  final String? configSnippet;
  final String? outcomeHookTitle;
  final String? outcomeHookSnippet;
  final List<String> notes;

  const HarnessConnectionGuide({
    required this.harness,
    required this.displayName,
    required this.transport,
    required this.configPathHint,
    this.mcpConfigJson,
    this.configSnippet,
    this.outcomeHookTitle,
    this.outcomeHookSnippet,
    this.notes = const <String>[],
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'harness': harness,
        'display_name': displayName,
        'transport': transport,
        'config_path_hint': configPathHint,
        if (mcpConfigJson != null) 'mcp_config': mcpConfigJson,
        if (configSnippet != null) 'config_snippet': configSnippet,
        if (outcomeHookTitle != null) 'outcome_hook_title': outcomeHookTitle,
        if (outcomeHookSnippet != null)
          'outcome_hook_snippet': outcomeHookSnippet,
        'notes': notes,
      };

  List<String> get lines {
    final out = <String>[
      '$displayName ($harness, transport: $transport)',
      '  config path: $configPathHint',
    ];
    if (mcpConfigJson != null) {
      out.add(
          '  MCP config snippet (copy only; quotabot never edits host files):');
      final encoded = const JsonEncoder.withIndent('  ').convert(mcpConfigJson);
      for (final line in encoded.split('\n')) {
        out.add('    $line');
      }
    } else if (configSnippet != null) {
      out.add(
          '  Configuration snippet (copy only; quotabot never edits host files):');
      for (final line in configSnippet!.split('\n')) {
        out.add('    $line');
      }
    }
    if (outcomeHookTitle != null && outcomeHookSnippet != null) {
      out.add('  Content-free outcome hook ($outcomeHookTitle):');
      for (final line in outcomeHookSnippet!.split('\n')) {
        out.add('    $line');
      }
    }
    for (final note in notes) {
      out.add('  note: $note');
    }
    return out;
  }
}

class McpSelfCheckResult {
  final bool ok;
  final int toolCount;
  final List<String> toolNames;
  final int elapsedMs;
  final String? error;

  const McpSelfCheckResult({
    required this.ok,
    required this.toolCount,
    required this.toolNames,
    required this.elapsedMs,
    this.error,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'ok': ok,
        'tool_count': toolCount,
        'tools': toolNames,
        'elapsed_ms': elapsedMs,
        if (error != null) 'error': error,
      };
}

String _sanitizeCommandPath(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return 'quotabot';
  final hasControl = trimmed.runes.any((r) => r < 32 || r == 127);
  if (hasControl) {
    throw const FormatException(
      'executable path must not contain control characters',
    );
  }
  if (trimmed.contains(r'${') ||
      trimmed.contains('{env:') ||
      trimmed.contains('{file:')) {
    throw const FormatException(
      'executable path must not contain harness substitution syntax',
    );
  }
  if (RegExp(r'''[;|&`$<>'"\r\n]''').hasMatch(trimmed)) {
    throw const FormatException(
      'executable path must not contain shell metacharacters',
    );
  }
  final lower = trimmed.toLowerCase();
  if (lower.endsWith('.bat') ||
      lower.endsWith('.cmd') ||
      lower.endsWith('.ps1')) {
    throw const FormatException(
      'executable path must name a native binary, not a shell wrapper',
    );
  }
  return trimmed;
}

String _shellQuoteExecutable(String exe) =>
    RegExp(r'[\s()]').hasMatch(exe) ? '"$exe"' : exe;

Map<String, dynamic> _serverBlock({
  required String transport,
  required String executable,
  required bool openCodeEnvSyntax,
  bool foldCommand = false,
}) {
  if (transport == 'http') {
    final token = openCodeEnvSyntax
        ? '{env:QUOTABOT_MCP_TOKEN}'
        : r'${QUOTABOT_MCP_TOKEN}';
    return <String, dynamic>{
      'url': _loopbackMcpUrl,
      'headers': <String, dynamic>{'Authorization': 'Bearer $token'},
    };
  }
  if (foldCommand) {
    return <String, dynamic>{
      'command': <String>[executable, 'mcp'],
    };
  }
  return <String, dynamic>{
    'command': executable,
    'args': <String>['mcp'],
  };
}

/// Renders an advisory, read-only connection recipe for [rawHarness].
HarnessConnectionGuide renderHarnessConnection(
  String rawHarness, {
  String transport = 'stdio',
  String executable = 'quotabot',
}) {
  final normalizedTarget = normalizeConnectTarget(rawHarness);
  if (normalizedTarget == null) {
    throw FormatException(
      'unknown harness "$rawHarness" (use ${connectTargets.join(', ')})',
    );
  }
  final normalizedTransport = transport.trim().toLowerCase();
  if (normalizedTransport != 'stdio' && normalizedTransport != 'http') {
    throw FormatException(
      'invalid --transport "$transport" (use stdio or http)',
    );
  }
  final exe = _sanitizeCommandPath(executable);
  final hookExe = _shellQuoteExecutable(exe);

  switch (normalizedTarget) {
    case 'claude':
      return HarnessConnectionGuide(
        harness: 'claude',
        displayName: 'Claude Code',
        transport: normalizedTransport,
        configPathHint: '~/.claude.json (user) or .mcp.json (project)',
        mcpConfigJson: <String, dynamic>{
          'mcpServers': <String, dynamic>{
            'quotabot': normalizedTransport == 'http'
                ? <String, dynamic>{
                    'type': 'http',
                    ..._serverBlock(
                      transport: 'http',
                      executable: exe,
                      openCodeEnvSyntax: false,
                    ),
                  }
                : _serverBlock(
                    transport: 'stdio',
                    executable: exe,
                    openCodeEnvSyntax: false,
                  ),
          },
        },
        outcomeHookTitle: 'StopFailure hook (content-free)',
        outcomeHookSnippet:
            '$hookExe report-outcome --provider=claude --outcome=rate_limit --harness=claude_code',
        notes: const <String>[
          'Use "quotabot claude-status" only for opt-in plan-window display; keep prompts out of outcome hooks.',
        ],
      );

    case 'codex':
      final toml = normalizedTransport == 'http'
          ? '[mcp_servers.quotabot]\nurl = "$_loopbackMcpUrl"\nbearer_token_env_var = "QUOTABOT_MCP_TOKEN"'
          : '[mcp_servers.quotabot]\ncommand = ${jsonEncode(exe)}\nargs = ["mcp"]';
      return HarnessConnectionGuide(
        harness: 'codex',
        displayName: 'Codex CLI',
        transport: normalizedTransport,
        configPathHint:
            r'$CODEX_HOME/config.toml (default ~/.codex/config.toml)',
        configSnippet: toml,
        outcomeHookTitle: 'PostModelRequest hook (content-free)',
        outcomeHookSnippet:
            '$hookExe report-outcome --provider=codex --outcome=rate_limit --harness=codex',
        notes: const <String>[
          'Codex uses TOML config rather than JSON.',
        ],
      );

    case 'opencode-1':
      final server = _serverBlock(
        transport: normalizedTransport,
        executable: exe,
        openCodeEnvSyntax: true,
        foldCommand: normalizedTransport == 'stdio',
      )
        ..['type'] = normalizedTransport == 'stdio' ? 'local' : 'remote'
        ..['enabled'] = true
        ..['timeout'] = 30000;
      if (normalizedTransport == 'http') server['oauth'] = false;
      return HarnessConnectionGuide(
        harness: 'opencode-1',
        displayName: 'OpenCode 1.x',
        transport: normalizedTransport,
        configPathHint: '~/.config/opencode/opencode.json',
        mcpConfigJson: <String, dynamic>{
          r'$schema': 'https://opencode.ai/config.json',
          'mcp': <String, dynamic>{'quotabot': server},
          'tools': <String, bool>{
            for (final denied in _openCodeDeniedTools) denied: false,
          },
        },
        outcomeHookTitle: 'Server retry hook (content-free)',
        outcomeHookSnippet:
            '$hookExe report-outcome --provider=<provider> --outcome=rate_limit --harness=opencode',
        notes: const <String>[
          'Advisory-only policy keeps reserve/release/renew/report_outcome denied for untrusted prompts.',
        ],
      );

    case 'opencode-2':
      final server = _serverBlock(
        transport: normalizedTransport,
        executable: exe,
        openCodeEnvSyntax: true,
        foldCommand: normalizedTransport == 'stdio',
      )
        ..['type'] = normalizedTransport == 'stdio' ? 'local' : 'remote'
        ..['protocol'] = 'legacy'
        ..['codemode'] = false;
      if (normalizedTransport == 'http') server['oauth'] = false;
      return HarnessConnectionGuide(
        harness: 'opencode-2',
        displayName: 'OpenCode 2.x',
        transport: normalizedTransport,
        configPathHint: '~/.config/opencode/opencode.json',
        mcpConfigJson: <String, dynamic>{
          r'$schema': 'https://opencode.ai/config.json',
          'mcp': <String, dynamic>{
            'servers': <String, dynamic>{'quotabot': server},
          },
          'permissions': <Map<String, String>>[
            for (final denied in _openCodeDeniedTools)
              <String, String>{
                'action': denied,
                'resource': '*',
                'effect': 'deny',
              },
          ],
        },
        outcomeHookTitle: 'Server retry hook (content-free)',
        outcomeHookSnippet:
            '$hookExe report-outcome --provider=<provider> --outcome=rate_limit --harness=opencode',
        notes: const <String>[
          'Pins legacy protocol and denies mutating MCP tools under OpenCode 2.x permissions.',
        ],
      );

    case 'openclaw':
      final server = _serverBlock(
        transport: normalizedTransport,
        executable: exe,
        openCodeEnvSyntax: false,
      )
        ..['toolFilter'] = <String, dynamic>{'include': _advisoryTools}
        ..['transport'] =
            normalizedTransport == 'stdio' ? 'stdio' : 'streamable-http'
        ..['connectionTimeoutMs'] = 30000
        ..['requestTimeoutMs'] = 30000;
      return HarnessConnectionGuide(
        harness: 'openclaw',
        displayName: 'OpenClaw',
        transport: normalizedTransport,
        configPathHint:
            '~/.openclaw/openclaw.json (see integrations/harnesses/)',
        mcpConfigJson: <String, dynamic>{
          'mcp': <String, dynamic>{
            'servers': <String, dynamic>{'quotabot': server},
          },
        },
        notes: const <String>[
          'Filters exposed tools to the 6 read/advice tools.',
        ],
      );

    case 'hermes':
      final server = _serverBlock(
        transport: normalizedTransport,
        executable: exe,
        openCodeEnvSyntax: false,
      )
        ..['tools'] = <String, dynamic>{
          'include': _advisoryTools,
          'resources': false,
          'prompts': false,
        }
        ..['protocol'] = 'legacy'
        ..['connect_timeout'] = 30
        ..['timeout'] = 30
        ..['sampling'] = <String, bool>{'enabled': false};
      return HarnessConnectionGuide(
        harness: 'hermes',
        displayName: 'Hermes',
        transport: normalizedTransport,
        configPathHint:
            '~/.hermes/config.yaml or integrations/harnesses/hermes.md',
        mcpConfigJson: <String, dynamic>{
          'mcp_servers': <String, dynamic>{'quotabot': server},
        },
        notes: const <String>[
          'Keeps sampling disabled and restricts tools to the 6 read/advice tools.',
        ],
      );

    case 'antigravity':
      return HarnessConnectionGuide(
        harness: 'antigravity',
        displayName: 'Antigravity',
        transport: normalizedTransport,
        configPathHint: '~/.gemini/antigravity/mcp_config.json',
        mcpConfigJson: <String, dynamic>{
          'mcpServers': <String, dynamic>{
            'quotabot': normalizedTransport == 'http'
                ? <String, dynamic>{
                    'serverUrl': _loopbackMcpUrl,
                    'headers': const <String, String>{
                      'Authorization': r'Bearer ${QUOTABOT_MCP_TOKEN}',
                    },
                  }
                : _serverBlock(
                    transport: 'stdio',
                    executable: exe,
                    openCodeEnvSyntax: false,
                  ),
          },
        },
        outcomeHookTitle: 'Stop hook (content-free)',
        outcomeHookSnippet:
            '$hookExe report-outcome --provider=antigravity --outcome=rate_limit --harness=antigravity',
        notes: const <String>[
          'Use "quotabot mcp --http" before starting HTTP transport and store the generated bearer token in QUOTABOT_MCP_TOKEN.',
        ],
      );

    case 'litellm':
    default:
      return const HarnessConnectionGuide(
        harness: 'litellm',
        displayName: 'LiteLLM Proxy Router',
        transport: 'http',
        configPathHint: 'integrations/litellm/config.example.yaml',
        configSnippet: 'litellm_settings:\n'
            '  callbacks: quotabot_router.proxy_handler_instance',
        notes: <String>[
          'Start quotabot local HTTP advisor ("quotabot mcp --http" or loopback API) with its owner-only bearer token.',
          'Install the hash-locked dependencies from integrations/litellm/requirements.txt.',
        ],
      );
  }
}

/// Runs an in-process MCP handshake and `tools/list` check without collecting
/// provider quota or mutating local state.
Future<McpSelfCheckResult> verifyMcpSelfCheck({
  int Function()? now,
  Future<void> Function()? beforeListToolsForTesting,
}) async {
  final watch = Stopwatch()..start();
  final currentNow = now ?? nowEpoch;
  final server = buildQuotabotMcpServer(
    snapshot: () async => const <ProviderQuota>[],
    cachedSnapshot: () async => const CachedQuotaSnapshot(
      providers: <ProviderQuota>[],
      asOf: null,
      source: 'self_check',
    ),
    burnByProvider: (_, __) => const {},
    enableSubscriptionTimers: false,
    now: currentNow,
  );
  final clientTransport = _InMemoryMcpTransport();
  final serverTransport = _InMemoryMcpTransport();
  clientTransport.peer = serverTransport;
  serverTransport.peer = clientTransport;
  final client = McpClient(
    const Implementation(name: 'quotabot-connect-verify', version: '1.0'),
  );
  try {
    await server.connect(serverTransport);
    await client.connect(clientTransport);
    if (beforeListToolsForTesting != null) {
      await beforeListToolsForTesting();
    }
    final result = await client.listTools().timeout(const Duration(seconds: 5));
    final names = result.tools.map((t) => t.name).toList()..sort();
    watch.stop();
    const required = <String>[
      'check_provider_availability',
      'decide_now',
      'list_models',
      'list_quotas',
      'release_provider',
      'renew_lease',
      'report_outcome',
      'reserve_provider',
      'suggest_model',
      'suggest_provider',
    ];
    final missing = required.where((r) => !names.contains(r)).toList();
    if (missing.isNotEmpty) {
      return McpSelfCheckResult(
        ok: false,
        toolCount: names.length,
        toolNames: names,
        elapsedMs: watch.elapsedMilliseconds,
        error: 'missing expected MCP tools: ${missing.join(', ')}',
      );
    }
    return McpSelfCheckResult(
      ok: true,
      toolCount: names.length,
      toolNames: names,
      elapsedMs: watch.elapsedMilliseconds,
    );
  } catch (e) {
    watch.stop();
    return McpSelfCheckResult(
      ok: false,
      toolCount: 0,
      toolNames: const <String>[],
      elapsedMs: watch.elapsedMilliseconds,
      error: 'MCP self-check failed (${e.runtimeType})',
    );
  } finally {
    await client.close();
    await server.close();
  }
}

class _InMemoryMcpTransport implements Transport {
  _InMemoryMcpTransport? peer;
  bool _closed = false;

  @override
  void Function()? onclose;

  @override
  void Function(Error error)? onerror;

  @override
  void Function(JsonRpcMessage message)? onmessage;

  @override
  String? get sessionId => null;

  @override
  Future<void> start() async {}

  @override
  Future<void> send(JsonRpcMessage message, {int? relatedRequestId}) async {
    final target = peer;
    if (target == null || target._closed) return;
    scheduleMicrotask(() => target.onmessage?.call(message));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    onclose?.call();
    await peer?.close();
  }
}
