/// Optional, fail-closed reader for sealed local model benchmark evidence
/// (`fitr.quotabot.evidence.v1`).
///
/// Evidence is purely additive and optional: missing directories or files leave
/// existing metadata-only fit and routing untouched, while stale, malformed,
/// unknown-schema, symlinked, or mismatched evidence fails closed. Never
/// invokes `fitr` or writes to `~/.fitr`.
library;

import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'util.dart';

const fitrEvidenceSchema = 'fitr.quotabot.evidence.v1';
const int _fitrMaxFileBytes = 64 * 1024;
const int _fitrMaxFilesScanned = 64;
const _fitrTasks = {'simple', 'standard', 'hard', 'reasoning'};
final _artifactId = RegExp(r'^[0-9a-f]{64}$');
final _deviceClass = RegExp(r'^[a-z0-9][a-z0-9._-]{0,79}$');

/// A coarse class, never a machine identifier. Multiple GPUs leave the
/// measured device ambiguous. Use only the existing passive hardware sample.
String? fitrDeviceClass(LocalHardwareInfo? hardware, int now) {
  if (hardware == null ||
      hardware.gpuCount != 1 ||
      hardware.asOf <= 0 ||
      hardware.asOf > now ||
      now - hardware.asOf > 60) {
    return null;
  }
  final name = hardware.gpuName?.trim().toLowerCase();
  final bytes = hardware.gpuMemoryTotalBytes;
  if (name == null || bytes == null || bytes < 1024 * 1024) return null;
  final slug = name.replaceAll(RegExp(r'\s+'), '-');
  final value = '$slug-${bytes ~/ (1024 * 1024)}mib';
  return _deviceClass.hasMatch(value) ? value : null;
}

Directory? _fitrDirOverride;

/// Overrides the `~/.fitr/results` lookup directory for isolated unit tests.
void setFitrDirOverrideForTesting(Directory? dir) {
  _fitrDirOverride = dir;
}

Directory defaultFitrResultsDir() {
  if (_fitrDirOverride != null) return _fitrDirOverride!;
  final raw = home().replaceAll('\\', '/');
  final clean = raw.endsWith('/') && raw.length > 1
      ? raw.substring(0, raw.length - 1)
      : raw;
  return Directory('$clean/.fitr/results');
}

enum FitrEvidenceVerdict {
  pass('pass'),
  marginal('marginal'),
  fail('fail');

  const FitrEvidenceVerdict(this.wireName);

  final String wireName;

  static FitrEvidenceVerdict? tryParse(Object? raw) {
    if (raw is! String) return null;
    return switch (raw.trim().toLowerCase()) {
      'pass' => pass,
      'marginal' => marginal,
      'fail' => fail,
      _ => null,
    };
  }
}

enum FitrEvidenceStatus {
  valid('valid'),
  unknownSchema('unknown_schema'),
  malformed('malformed'),
  stale('stale'),
  runtimeMismatch('runtime_mismatch'),
  digestMismatch('digest_mismatch'),
  deviceMismatch('device_mismatch'),
  taskUnmapped('task_unmapped');

  const FitrEvidenceStatus(this.wireName);

  final String wireName;
}

class FitrModelEvidence {
  final String schema;
  final String model;
  final String runtime;
  final FitrEvidenceVerdict verdict;
  final int measuredAt;
  final int validUntil;
  final String? digest;
  final String? deviceClass;
  final List<String> tasks;
  final int? contextTokens;
  final double? measuredTokensPerSecond;
  final List<String> unresolvedGaps;

  const FitrModelEvidence({
    required this.schema,
    required this.model,
    required this.runtime,
    required this.verdict,
    required this.measuredAt,
    required this.validUntil,
    this.digest,
    this.deviceClass,
    this.tasks = const <String>[],
    this.contextTokens,
    this.measuredTokensPerSecond,
    this.unresolvedGaps = const <String>[],
  });

  bool get isPass => verdict == FitrEvidenceVerdict.pass;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'schema': schema,
        'runtime': runtime,
        'verdict': verdict.wireName,
        'measured_at': measuredAt,
        'valid_until': validUntil,
        if (digest != null) 'digest': digest,
        if (deviceClass != null) 'device_class': deviceClass,
        if (tasks.isNotEmpty) 'tasks': tasks,
        if (contextTokens != null) 'context_tokens': contextTokens,
        if (measuredTokensPerSecond != null)
          'measured_tokens_per_second': double.parse(
            measuredTokensPerSecond!.toStringAsFixed(2),
          ),
        if (unresolvedGaps.isNotEmpty) 'unresolved_gaps': unresolvedGaps,
      };
}

class FitrEvidenceEvaluation {
  final FitrEvidenceStatus status;
  final FitrModelEvidence? evidence;
  final String? reason;

  const FitrEvidenceEvaluation._({
    required this.status,
    this.evidence,
    this.reason,
  });

  bool get isUsablePass =>
      status == FitrEvidenceStatus.valid && (evidence?.isPass ?? false);
}

bool _hasControlChars(String value) =>
    value.runes.any((r) => r < 32 || r == 127);

String? _boundedSafeString(Object? raw, {int maxLength = 160}) {
  if (raw is! String) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.length > maxLength ||
      _hasControlChars(trimmed)) {
    return null;
  }
  return trimmed;
}

String _normalizeDigest(String raw) {
  final lower = raw.trim().toLowerCase();
  return lower.startsWith('sha256:') ? lower.substring(7) : lower;
}

String _normalizeTaskToken(String raw) => switch (raw.trim().toLowerCase()) {
      'complex' => 'hard',
      final other => other,
    };

/// Parses and validates one decoded `fitr.quotabot.evidence.v1` document
/// against the inspection clock [now] and optional model/host constraints.
FitrEvidenceEvaluation parseFitrEvidence(
  Object? decoded, {
  required int now,
  String? expectedModel,
  String? expectedRuntime,
  String? expectedDigest,
  String? expectedDeviceClass,
  String? requestedTask,
}) {
  if (decoded is! Map) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.malformed,
      reason: 'fitr evidence must be a JSON object',
    );
  }
  final schema = _boundedSafeString(decoded['schema'], maxLength: 80);
  if (schema == null) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.malformed,
      reason: 'fitr evidence is missing a valid schema field',
    );
  }
  if (schema != fitrEvidenceSchema) {
    return FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.unknownSchema,
      reason: 'unsupported fitr evidence schema',
    );
  }

  final model = _boundedSafeString(decoded['model'], maxLength: 200);
  final runtimeRaw = _boundedSafeString(decoded['runtime'], maxLength: 64);
  final verdict = FitrEvidenceVerdict.tryParse(decoded['verdict']);
  final measuredAt = decoded['measured_at'] is int
      ? decoded['measured_at'] as int
      : (decoded['measured_at'] is num &&
              (decoded['measured_at'] as num).isFinite &&
              decoded['measured_at'] ==
                  (decoded['measured_at'] as num).roundToDouble()
          ? (decoded['measured_at'] as num).round()
          : null);
  final validUntil = decoded['valid_until'] is int
      ? decoded['valid_until'] as int
      : (decoded['valid_until'] is num &&
              (decoded['valid_until'] as num).isFinite &&
              decoded['valid_until'] ==
                  (decoded['valid_until'] as num).roundToDouble()
          ? (decoded['valid_until'] as num).round()
          : null);

  if (model == null ||
      runtimeRaw == null ||
      verdict == null ||
      measuredAt == null ||
      measuredAt <= 0 ||
      validUntil == null ||
      validUntil <= measuredAt) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.malformed,
      reason: 'fitr evidence is missing required fields or validity bounds',
    );
  }
  if (measuredAt > now) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.stale,
      reason: 'fitr evidence timestamp is in the future',
    );
  }
  if (validUntil <= now) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.stale,
      reason: 'fitr evidence validity interval has expired',
    );
  }

  final runtime = runtimeRaw.toLowerCase();
  if (expectedRuntime != null &&
      expectedRuntime.trim().toLowerCase() != runtime) {
    return FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.runtimeMismatch,
      reason: 'fitr evidence targets runtime "$runtime", not '
          '"${expectedRuntime.trim().toLowerCase()}"',
    );
  }
  if (expectedModel != null && expectedModel.trim() != model) {
    return FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.malformed,
      reason: 'fitr evidence model "$model" does not match "$expectedModel"',
    );
  }

  String? digest;
  if (decoded.containsKey('digest') && decoded['digest'] != null) {
    digest = _boundedSafeString(decoded['digest'], maxLength: 160);
    if (digest == null) {
      return const FitrEvidenceEvaluation._(
        status: FitrEvidenceStatus.malformed,
        reason: 'fitr evidence digest is malformed',
      );
    }
  }

  String? deviceClass;
  if (decoded.containsKey('device_class') && decoded['device_class'] != null) {
    deviceClass = _boundedSafeString(decoded['device_class'], maxLength: 80);
    if (deviceClass == null) {
      return const FitrEvidenceEvaluation._(
        status: FitrEvidenceStatus.malformed,
        reason: 'fitr evidence device_class is malformed',
      );
    }
  }

  final tasks = <String>[];
  if (decoded.containsKey('tasks') && decoded['tasks'] != null) {
    final rawTasks = decoded['tasks'];
    if (rawTasks is! List || rawTasks.length > 16) {
      return const FitrEvidenceEvaluation._(
        status: FitrEvidenceStatus.malformed,
        reason: 'fitr evidence tasks must be a bounded list',
      );
    }
    for (final item in rawTasks) {
      final token = _boundedSafeString(item, maxLength: 40);
      if (token == null) {
        return const FitrEvidenceEvaluation._(
          status: FitrEvidenceStatus.malformed,
          reason: 'fitr evidence contains invalid task name',
        );
      }
      final task = _normalizeTaskToken(token);
      if (!_fitrTasks.contains(task) || tasks.contains(task)) {
        return const FitrEvidenceEvaluation._(
          status: FitrEvidenceStatus.malformed,
          reason: 'fitr evidence contains an unknown or duplicate task',
        );
      }
      tasks.add(task);
    }
  }

  int? contextTokens;
  if (decoded.containsKey('context_tokens') &&
      decoded['context_tokens'] != null) {
    contextTokens =
        boundedIntFromWire(decoded['context_tokens'], min: 1, max: 100000000);
    if (contextTokens == null) {
      return const FitrEvidenceEvaluation._(
        status: FitrEvidenceStatus.malformed,
        reason: 'fitr evidence context_tokens is out of bounds',
      );
    }
  }

  double? measuredTps;
  if (decoded.containsKey('measured_tokens_per_second') &&
      decoded['measured_tokens_per_second'] != null) {
    final rawTps = decoded['measured_tokens_per_second'];
    if (rawTps is! num || !rawTps.isFinite || rawTps <= 0 || rawTps > 100000) {
      return const FitrEvidenceEvaluation._(
        status: FitrEvidenceStatus.malformed,
        reason: 'fitr evidence measured_tokens_per_second is out of bounds',
      );
    }
    measuredTps = rawTps.toDouble();
  }

  final gaps = <String>[];
  if (decoded.containsKey('unresolved_gaps') &&
      decoded['unresolved_gaps'] != null) {
    final rawGaps = decoded['unresolved_gaps'];
    if (rawGaps is! List || rawGaps.length > 16) {
      return const FitrEvidenceEvaluation._(
        status: FitrEvidenceStatus.malformed,
        reason: 'fitr evidence unresolved_gaps must be a bounded list',
      );
    }
    for (final g in rawGaps) {
      final clean = _boundedSafeString(g, maxLength: 120);
      if (clean == null) {
        return const FitrEvidenceEvaluation._(
          status: FitrEvidenceStatus.malformed,
          reason: 'fitr evidence contains invalid gap text',
        );
      }
      gaps.add(clean);
    }
  }

  final parsed = FitrModelEvidence(
    schema: schema,
    model: model,
    runtime: runtime,
    verdict: verdict,
    measuredAt: measuredAt,
    validUntil: validUntil,
    digest: digest,
    deviceClass: deviceClass,
    tasks: List<String>.unmodifiable(tasks),
    contextTokens: contextTokens,
    measuredTokensPerSecond: measuredTps,
    unresolvedGaps: List<String>.unmodifiable(gaps),
  );
  return _evaluateEvidenceConstraints(
    parsed,
    now: now,
    expectedModel: expectedModel,
    expectedRuntime: expectedRuntime,
    expectedDigest: expectedDigest,
    expectedDeviceClass: expectedDeviceClass,
    requestedTask: requestedTask,
  );
}

FitrEvidenceEvaluation _evaluateEvidenceConstraints(
  FitrModelEvidence item, {
  required int now,
  String? expectedModel,
  String? expectedRuntime,
  String? expectedDigest,
  String? expectedDeviceClass,
  String? requestedTask,
}) {
  if (item.schema != fitrEvidenceSchema) {
    return FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.unknownSchema,
      reason: 'unsupported fitr evidence schema "${item.schema}"',
    );
  }
  if (item.measuredAt <= 0 || item.validUntil <= item.measuredAt) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.malformed,
      reason: 'fitr evidence is missing required fields or validity bounds',
    );
  }
  if (item.measuredAt > now) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.stale,
      reason: 'fitr evidence timestamp is in the future',
    );
  }
  if (item.validUntil <= now) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.stale,
      reason: 'fitr evidence validity interval has expired',
    );
  }
  final runtime = item.runtime.trim().toLowerCase();
  if (expectedRuntime != null &&
      expectedRuntime.trim().toLowerCase() != runtime) {
    return FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.runtimeMismatch,
      reason: 'fitr evidence targets runtime "$runtime", not '
          '"${expectedRuntime.trim().toLowerCase()}"',
    );
  }
  if (expectedModel != null && expectedModel.trim() != item.model.trim()) {
    return FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.malformed,
      reason:
          'fitr evidence model "${item.model}" does not match "$expectedModel"',
    );
  }
  if (expectedDigest != null &&
      expectedDigest.trim().isNotEmpty &&
      (item.digest == null ||
          _normalizeDigest(item.digest!) != _normalizeDigest(expectedDigest))) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.digestMismatch,
      reason: 'fitr evidence digest does not match installed artifact digest',
    );
  }
  if (expectedDeviceClass != null &&
      expectedDeviceClass.trim().isNotEmpty &&
      (item.deviceClass == null ||
          item.deviceClass!.trim().toLowerCase() !=
              expectedDeviceClass.trim().toLowerCase())) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.deviceMismatch,
      reason: 'fitr evidence device_class does not match this host class',
    );
  }
  if (requestedTask != null && requestedTask.trim().isNotEmpty) {
    final wanted = _normalizeTaskToken(requestedTask);
    if (item.tasks.isEmpty || !item.tasks.contains(wanted)) {
      return FitrEvidenceEvaluation._(
        status: FitrEvidenceStatus.taskUnmapped,
        reason: 'fitr evidence does not cover requested task "$wanted"',
      );
    }
  }
  return FitrEvidenceEvaluation._(
    status: FitrEvidenceStatus.valid,
    evidence: item,
  );
}

/// Key indexing a [FitrModelEvidence] document by normalized runtime and model.
String fitrEvidenceKey(String runtime, String model) =>
    '${runtime.trim().toLowerCase()}\u0000${model.trim()}';

/// Reads optional `*.quotabot.json` evidence files from `~/.fitr/results`
/// (or the test override). Never creates directories, never follows symlinks,
/// never invokes `fitr`, and returns an empty map when unavailable.
Map<String, FitrModelEvidence> loadFitrEvidenceMap({
  required int now,
  Directory? dir,
}) {
  if (dir == null &&
      _fitrDirOverride == null &&
      quotabotTestRootIsOverridden()) {
    return const <String, FitrModelEvidence>{};
  }
  final target = dir ?? defaultFitrResultsDir();
  try {
    if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return const <String, FitrModelEvidence>{};
    }
    if (dir == null &&
        _fitrDirOverride == null &&
        FileSystemEntity.typeSync(target.parent.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      return const <String, FitrModelEvidence>{};
    }
    final files = target
        .listSync(followLinks: false)
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.quotabot.json'))
        .take(_fitrMaxFilesScanned + 1)
        .toList();
    // A partial scan could select an old pass while hiding a newer failure.
    if (files.isEmpty || files.length > _fitrMaxFilesScanned) {
      return const <String, FitrModelEvidence>{};
    }
    final out = <String, FitrModelEvidence>{};
    final ambiguous = <String>{};
    for (final file in files) {
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      final raw = readBoundedLocalFile(file, maxBytes: _fitrMaxFileBytes);
      if (raw == null) continue;
      Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        continue;
      }
      final eval = parseFitrEvidence(decoded, now: now);
      final evidence = eval.evidence;
      if (eval.status == FitrEvidenceStatus.valid && evidence != null) {
        final key = fitrEvidenceKey(evidence.runtime, evidence.model);
        final existing = out[key];
        if (existing == null || evidence.measuredAt > existing.measuredAt) {
          out[key] = evidence;
          ambiguous.remove(key);
        } else if (evidence.measuredAt == existing.measuredAt) {
          ambiguous.add(key);
        }
      }
    }
    out.removeWhere((key, _) => ambiguous.contains(key));
    return Map<String, FitrModelEvidence>.unmodifiable(out);
  } on OSError {
    return const <String, FitrModelEvidence>{};
  }
}

/// Evaluates whether a loaded [FitrModelEvidence] in [evidenceByKey] binds
/// cleanly to [model] on [runtime] right now ([now]).
FitrEvidenceEvaluation matchFitrEvidenceForModel(
  Map<String, FitrModelEvidence> evidenceByKey, {
  required String runtime,
  required String model,
  String? modelDigest,
  String? expectedDeviceClass,
  String? requestedTask,
  required int now,
}) {
  final item = evidenceByKey[fitrEvidenceKey(runtime, model)];
  if (item == null) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.malformed,
      reason: 'no fitr evidence present',
    );
  }
  // A matching tag alone says nothing about a re-pulled artifact or a
  // measurement copied from another device. Both sides must supply identity.
  if (modelDigest == null ||
      !_artifactId.hasMatch(_normalizeDigest(modelDigest))) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.digestMismatch,
      reason: 'no verified local artifact digest',
    );
  }
  if (expectedDeviceClass == null ||
      !_deviceClass.hasMatch(expectedDeviceClass.toLowerCase())) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.deviceMismatch,
      reason: 'no verified local device class',
    );
  }
  if (item.tasks.isEmpty || item.unresolvedGaps.isNotEmpty) {
    return const FitrEvidenceEvaluation._(
      status: FitrEvidenceStatus.taskUnmapped,
      reason: 'fitr evidence lacks task coverage or has unresolved gaps',
    );
  }
  return _evaluateEvidenceConstraints(
    item,
    now: now,
    expectedModel: model,
    expectedRuntime: runtime,
    expectedDigest: modelDigest,
    expectedDeviceClass: expectedDeviceClass,
    requestedTask: requestedTask,
  );
}
