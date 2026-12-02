import 'dart:async';
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';
import 'collector.dart';
import 'expiring_single_flight.dart';
import 'http_client.dart';
import 'mcp.dart';
import 'mcp_http.dart';
import 'mcp_server_options.dart';
import 'provider_id_migration.dart';
import 'refresh_timer.dart';
import 'src/io/windows_pipe_input.dart';
import 'util.dart';

/// Upper bound for waiting on an already-started MCP snapshot, adapters, grant
/// refreshes, and metadata gates. Retirement of the shared HTTP client still
/// happens if this deadline fires, so a late continuation cannot open a new
/// pool.
const defaultMcpShutdownDrainTimeout = Duration(seconds: 5);

/// Quota tool requests contain bounded metadata, never prompts or code. Count
/// UTF-8 bytes before the newline, including an incomplete message.
const maxMcpStdioMessageBytes = 256 * 1024;

/// MCP server exposing AI subscription quota as a primitive other agents can
/// query before routing work. Communicates over stdio. Legacy clients still
/// initialize through MCP 2025-11-25. A 2026-07-28 client can discover and call
/// tools without that handshake. Every tool runs the same metadata reads as
/// the collector and costs no usage tokens.
///
/// All tool shapes, schemas, and behavior live in `lib/mcp.dart`; this is a thin
/// wiring shell that supplies the live snapshot and burn sources.
/// The default collector uses audited registration cooldown capabilities.
/// An injected [snapshotSource] has no such coverage unless the caller supplies
/// [providersWithUsageCooldowns] explicitly.
Future<void> runQuotabotMcpServer(
  List<String> args, {
  SnapshotProvider? snapshotSource,
  Set<String>? providersWithUsageCooldowns,
  RefreshTimerFactory? subscriptionTimerFactory,
  Stream<ProcessSignal>? shutdownSignals,
  Duration shutdownDrainTimeout = defaultMcpShutdownDrainTimeout,
}) async {
  if (shutdownDrainTimeout.inMicroseconds <= 0) {
    throw ArgumentError.value(
      shutdownDrainTimeout,
      'shutdownDrainTimeout',
      'must be positive',
    );
  }
  ExpiringSingleFlight<List<ProviderQuota>>? liveSnapshots;
  try {
    await _runMain(
      args,
      snapshotSource ?? collectAll,
      shutdownSignals,
      Set<String>.unmodifiable(providersWithUsageCooldowns ??
          (snapshotSource == null
              ? providersWithMetadataUsageCooldowns()
              : const <String>{})),
      subscriptionTimerFactory,
      (snapshots) => liveSnapshots = snapshots,
    );
  } finally {
    await shutDownMcpCollection(
      liveSnapshots,
      drainTimeout: shutdownDrainTimeout,
    );
  }
}

/// Stops new MCP snapshot admissions, waits a bounded time for owned work,
/// then retires the shared HTTP client. A null [snapshots] means the server
/// never started, so the pool is only closed and may be recreated.
Future<void> shutDownMcpCollection(
  ExpiringSingleFlight<List<ProviderQuota>>? snapshots, {
  Duration drainTimeout = defaultMcpShutdownDrainTimeout,
}) async {
  if (drainTimeout.inMicroseconds <= 0) {
    throw ArgumentError.value(
      drainTimeout,
      'drainTimeout',
      'must be positive',
    );
  }
  if (snapshots == null) {
    closeSharedHttpClient();
    return;
  }
  snapshots.stopAdmitting();
  final deadline = DateTime.now().add(drainTimeout);
  await _awaitUntil(snapshots.settle, deadline);
  await _awaitUntil(settleOwnedCollectionWork, deadline);
  retireSharedHttpClient();
}

Future<void> _awaitUntil(
  Future<void> Function() work,
  DateTime deadline,
) async {
  final remaining = deadline.difference(DateTime.now());
  if (remaining <= Duration.zero) return;
  try {
    await work().timeout(remaining);
  } catch (_) {
    // Bounded shutdown still retires the HTTP client. Settlement errors must
    // not skip that retirement. One drain budget is shared across snapshot
    // settle and owned collection work so stacked waits cannot consume the
    // caller's whole process-exit timeout.
  }
}

Future<void> _runMain(
    List<String> args,
    SnapshotProvider snapshotSource,
    Stream<ProcessSignal>? shutdownSignals,
    Set<String> providersWithUsageCooldowns,
    RefreshTimerFactory? subscriptionTimerFactory,
    void Function(ExpiringSingleFlight<List<ProviderQuota>>)
        onLiveSnapshots) async {
  late final McpServerCliOptions options;
  try {
    options = McpServerCliOptions.parse(args);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    stderr.writeln(mcpServerUsage);
    exitCode = 64;
    return;
  }
  if (options.help) {
    stdout.write(mcpServerUsage);
    return;
  }

  // SDK parser diagnostics can contain the rejected frame or exception source.
  // This entrypoint owns the MCP process. Keep runtime diagnostics categorical
  // so malformed client input cannot be copied into persistent client logs.
  setMcpLogHandler((_, level, __) {
    if (level == LogLevel.warn || level == LogLevel.error) {
      stderr.writeln('quotabot MCP: metadata or transport ${level.name}');
    }
  });

  final liveSnapshots = ExpiringSingleFlight<List<ProviderQuota>>(
    load: snapshotSource,
    now: nowEpoch,
  );
  onLiveSnapshots(liveSnapshots);
  Future<List<ProviderQuota>> snapshot() => liveSnapshots.read();

  int? newestSnapshotAsOf(List<ProviderQuota> providers) {
    int? newest;
    for (final provider in providers) {
      newest =
          newest == null || provider.asOf > newest ? provider.asOf : newest;
    }
    return newest;
  }

  Future<CachedQuotaSnapshot> cachedDecisionSnapshot() async {
    final current = liveSnapshots.value;
    if (current != null) {
      return CachedQuotaSnapshot(
        providers: current,
        asOf: liveSnapshots.cachedAt,
        source: 'memory',
      );
    }
    await coordinateProviderIdCacheMigration();
    final disk = loadCachedSnapshots();
    return CachedQuotaSnapshot(
      providers: disk,
      asOf: newestSnapshotAsOf(disk),
      source: disk.isEmpty ? 'empty' : 'disk',
    );
  }

  const leaseStore = FileRouteLeaseStore();

  if (options.http) {
    late final String? token;
    late final QuotabotStreamableHttpServer server;
    try {
      token = await loadMcpBearerToken(options);
      server = buildQuotabotStreamableHttpServer(
        compactDiscovery: !options.fullSchemas,
        config: QuotabotMcpHttpConfig(
          host: options.host,
          port: options.port,
          path: options.path,
          bearerToken: token,
        ),
        snapshot: snapshot,
        burnByProvider: recentBurnStatsByQuota,
        cachedSnapshot: cachedDecisionSnapshot,
        leaseStore: leaseStore,
        providersWithUsageCooldowns: providersWithUsageCooldowns,
        subscriptionTimerFactory: subscriptionTimerFactory,
      );
    } on FormatException catch (error) {
      stderr.writeln(error.message);
      exitCode = 64;
      return;
    } on ArgumentError catch (error) {
      stderr.writeln(error.message);
      exitCode = 64;
      return;
    }
    await server.start();
    stderr.writeln(
      'quotabot MCP Streamable HTTP listening on '
      'http://${options.host}:${options.port}${normalizeMcpHttpPath(options.path)}',
    );
    stderr.writeln('bearer token auth: required and enabled');
    final done = Completer<void>();
    StreamSubscription<ProcessSignal>? signals;
    try {
      signals = (shutdownSignals ?? ProcessSignal.sigint.watch()).listen((_) {
        if (!done.isCompleted) done.complete();
      });
      await done.future;
    } finally {
      // One shutdown owns cleanup, even if several signals arrive together.
      // Cancel the signal socket so it cannot keep the process alive afterward.
      try {
        await signals?.cancel();
      } finally {
        await server.stop();
      }
    }
    return;
  }

  final server = buildQuotabotMcpServer(
    compactDiscovery: !options.fullSchemas,
    snapshot: snapshot,
    burnByProvider: recentBurnStatsByQuota,
    cachedSnapshot: cachedDecisionSnapshot,
    leaseStore: leaseStore,
    providersWithUsageCooldowns: providersWithUsageCooldowns,
    subscriptionTimerFactory: subscriptionTimerFactory,
  );
  final done = Completer<void>();
  // The high-level server does not expose its transport-close callback. Keep
  // main alive until stdio closes so the shared provider client can be released
  // by the entrypoint's finally block after the last request, not immediately
  // after the transport starts.
  // ignore: deprecated_member_use
  final onClose = server.server.onclose;
  // Preserve the resource subscription hub's timer cleanup on EOF.
  // ignore: deprecated_member_use
  server.server.onclose = () {
    try {
      onClose?.call();
    } finally {
      if (!done.isCompleted) done.complete();
    }
  };
  final pipeInput = openWindowsPipeStdin();
  try {
    await server.connect(StdioServerTransport(
      stdin: pipeInput?.stdin,
      maxIncomingMessageBytes: maxMcpStdioMessageBytes,
    ));
    await done.future;
  } finally {
    // Cancellation owns native completion, even if connect fails. Never use a
    // caller timeout or a forced exit as permission to release pending I/O.
    await pipeInput?.close();
  }
}
