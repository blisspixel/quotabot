import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/adapters/ollama.dart';
import 'package:quotabot_collector/fitr_evidence.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/registry.dart';
import 'package:quotabot_collector/routing_context.dart';
import 'package:test/test.dart';

void main() {
  const now = 1782000000;
  const digest =
      '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
  const hardware = LocalHardwareInfo(
    asOf: now,
    gpuCount: 1,
    gpuName: 'Test GPU',
    gpuMemoryTotalBytes: 24 * 1024 * 1024 * 1024,
  );

  Map<String, dynamic> validDoc({
    String schema = fitrEvidenceSchema,
    String model = 'qwen2.5-coder:7b',
    String runtime = 'ollama',
    String verdict = 'pass',
    int measuredAt = now - 600,
    int validUntil = now + 3600,
    String digest =
        'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
    String deviceClass = 'test-gpu-24576mib',
    List<String> tasks = const ['simple', 'standard'],
    double tps = 48.4,
  }) =>
      <String, dynamic>{
        'schema': schema,
        'model': model,
        'runtime': runtime,
        'verdict': verdict,
        'measured_at': measuredAt,
        'valid_until': validUntil,
        'digest': digest,
        'device_class': deviceClass,
        'tasks': tasks,
        'context_tokens': 32768,
        'measured_tokens_per_second': tps,
      };

  test('parseFitrEvidence accepts valid pass/marginal/fail and enforces bounds',
      () {
    for (final v in ['pass', 'marginal', 'fail']) {
      final eval = parseFitrEvidence(
        validDoc(verdict: v),
        now: now,
        expectedModel: 'qwen2.5-coder:7b',
        expectedRuntime: 'ollama',
        expectedDigest: digest,
        expectedDeviceClass: 'test-gpu-24576mib',
        requestedTask: 'standard',
      );
      expect(eval.status, FitrEvidenceStatus.valid);
      expect(eval.isUsablePass, v == 'pass');
    }

    final unknownSchema = parseFitrEvidence(
      validDoc(schema: 'fitr.quotabot.evidence.v99'),
      now: now,
    );
    expect(unknownSchema.status, FitrEvidenceStatus.unknownSchema);
    expect(unknownSchema.isUsablePass, isFalse);

    final expired = parseFitrEvidence(
      validDoc(validUntil: now - 1),
      now: now,
    );
    expect(expired.status, FitrEvidenceStatus.stale);

    final future = parseFitrEvidence(
      validDoc(measuredAt: now + 900, validUntil: now + 5000),
      now: now,
    );
    expect(future.status, FitrEvidenceStatus.stale);

    final runtimeMismatch = parseFitrEvidence(
      validDoc(runtime: 'llamacpp'),
      now: now,
      expectedRuntime: 'ollama',
    );
    expect(runtimeMismatch.status, FitrEvidenceStatus.runtimeMismatch);

    final digestMismatch = parseFitrEvidence(
      validDoc(digest: 'sha256:old'),
      now: now,
      expectedDigest: 'sha256:new',
    );
    expect(digestMismatch.status, FitrEvidenceStatus.digestMismatch);

    final deviceMismatch = parseFitrEvidence(
      validDoc(deviceClass: 'm2-16gb'),
      now: now,
      expectedDeviceClass: 'test-gpu-24576mib',
    );
    expect(deviceMismatch.status, FitrEvidenceStatus.deviceMismatch);

    final unmappedTask = parseFitrEvidence(
      validDoc(tasks: const ['simple']),
      now: now,
      requestedTask: 'hard',
    );
    expect(unmappedTask.status, FitrEvidenceStatus.taskUnmapped);
  });

  test('live tags, device and task must independently support the pass', () {
    const model = 'qwen2.5-coder:7b';
    final loaded = loadFitrEvidenceMapForDoc(validDoc(tasks: ['simple']), now);
    final row = {'name': model, 'digest': digest, 'context_length': 32768};
    ProviderQuota runtime({
      String? runningDigest = digest,
      bool duplicate = false,
      bool complete = true,
    }) =>
        sanitizeProviderQuota(localRuntimeQuota(
          id: 'ollama',
          name: 'Ollama',
          asOf: now,
          installed: ollamaModelsFromJson({
            'models': [row, if (duplicate) row]
          }),
          loaded: ollamaModelsFromJson({
            'models': [
              {...row, 'digest': runningDigest}
            ]
          }),
          loadedInventoryComplete: complete,
        ).withLocalHardware(hardware));
    final live = runtime();
    expect(live.models.single.artifactDigest, digest);
    expect(jsonEncode(live.toJson()), isNot(contains(digest)));
    expect(fitrDeviceClass(hardware, now), 'test-gpu-24576mib');
    expect(fitrDeviceClass(hardware, now + 61), isNull);
    expect(fitrDeviceClass(hardware, now - 1), isNull);
    expect(fitrDeviceClass(null, now), isNull);
    expect(
        fitrDeviceClass(
            const LocalHardwareInfo(
              asOf: now,
              gpuName: 'Test GPU',
              gpuCount: 2,
              gpuMemoryTotalBytes: 24 * 1024 * 1024 * 1024,
            ),
            now),
        isNull);

    for (final q in [
      runtime(runningDigest: 'f' * 64),
      runtime(runningDigest: null),
      runtime(duplicate: true),
      runtime(complete: false),
      ProviderQuota.fromJson(live.toJson()),
    ]) {
      final entries = buildModelRegistry([q], now, fitrEvidence: loaded);
      expect(entries, isNotEmpty);
      expect(entries.every((e) => e.measuredEvidence == null), isTrue);
    }
    final simple = taskProfile('simple').merge(const ModelRequirements());
    expect(
        suggestModel([live], now, requirements: simple, fitrEvidence: loaded)
            .recommended!
            .measuredEvidence,
        isNotNull);
    expect(taskProfile('complex').task, 'hard');
    final otherTask =
        loadFitrEvidenceMapForDoc(validDoc(tasks: ['reasoning']), now);
    final advice = providerRouteDecisionContext([live], now,
            routeRequirements: simple, fitrEvidence: otherTask)
        .localModelAdviceByQuotaKey
        .values
        .single;
    expect(advice.modelId, model);
    expect(advice.reason, isNot(contains('measured')));
    expect(
        suggestModel([live], now, requirements: simple, fitrEvidence: otherTask)
            .recommended!
            .measuredEvidence,
        isNull);

    for (final doc in [
      validDoc()..remove('digest'),
      validDoc()..remove('device_class'),
      validDoc(tasks: []),
      validDoc(deviceClass: 'test-gpu-12288mib'),
      validDoc(digest: 'f' * 64),
      validDoc()..['unresolved_gaps'] = ['unknown'],
      validDoc(measuredAt: now + 1),
      validDoc(tasks: ['path/to/file']),
      validDoc(tasks: ['hard', 'complex']),
    ]) {
      final evidence = parseFitrEvidence(doc, now: now).evidence;
      final advice = suggestModel([live], now,
          fitrEvidence: {
            if (evidence != null) fitrEvidenceKey('ollama', model): evidence,
          });
      expect(advice.recommended!.model.id, model);
      expect(advice.recommended!.measuredEvidence, isNull);
    }
  });

  test('an ambiguous latest measurement or incomplete scan cannot prove a pass',
      () {
    final temp = Directory.systemTemp.createTempSync('quotabot-fitr-conflict-');
    addTearDown(() => temp.deleteSync(recursive: true));
    void write(int index, Map<String, dynamic> doc) =>
        File('${temp.path}/$index.quotabot.json')
            .writeAsStringSync(jsonEncode(doc));
    write(0, validDoc(verdict: 'fail'));
    write(1, validDoc());
    expect(loadFitrEvidenceMap(now: now, dir: temp), isEmpty);
    write(2, validDoc(measuredAt: now - 1));
    expect(
        loadFitrEvidenceMap(now: now, dir: temp).values.single.isPass, isTrue);
    for (var i = 3; i <= 64; i++) {
      write(i, validDoc(model: 'other-$i'));
    }
    expect(loadFitrEvidenceMap(now: now, dir: temp), isEmpty);
  });

  test(
      'loadFitrEvidenceMap fails closed on missing, oversized, bad JSON, or symlinks',
      () {
    final missing = Directory(
        '${Directory.systemTemp.path}/quotabot-nonexistent-fitr-$now');
    setFitrDirOverrideForTesting(missing);
    addTearDown(() => setFitrDirOverrideForTesting(null));
    expect(loadFitrEvidenceMap(now: now), isEmpty);

    final temp = Directory.systemTemp.createTempSync('quotabot-fitr-test-');
    addTearDown(() {
      setFitrDirOverrideForTesting(null);
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });
    setFitrDirOverrideForTesting(temp);

    File('${temp.path}/good-old.quotabot.json').writeAsStringSync(
      jsonEncode(validDoc(measuredAt: now - 1200, tps: 31.0)),
    );
    File('${temp.path}/good-new.quotabot.json').writeAsStringSync(
      jsonEncode(validDoc(measuredAt: now - 60, tps: 52.0)),
    );
    File('${temp.path}/corrupt.quotabot.json').writeAsStringSync('{not-json');
    File('${temp.path}/stale.quotabot.json').writeAsStringSync(
      jsonEncode(validDoc(model: 'expired-model', validUntil: now - 5)),
    );
    File('${temp.path}/oversize.quotabot.json').writeAsStringSync(
      jsonEncode({
        ...validDoc(model: 'huge-model'),
        'padding': 'x' * (65 * 1024),
      }),
    );
    // Non-.quotabot.json files must be ignored cleanly.
    File('${temp.path}/ignored.json').writeAsStringSync(
      jsonEncode(validDoc(model: 'ignored-model')),
    );

    if (!Platform.isWindows) {
      final linkTarget = File('${temp.path}/target.json')
        ..writeAsStringSync(jsonEncode(validDoc(model: 'symlink-model')));
      Link('${temp.path}/linked.quotabot.json').createSync(linkTarget.path);
    }

    final loaded = loadFitrEvidenceMap(now: now);
    expect(loaded.keys, [fitrEvidenceKey('ollama', 'qwen2.5-coder:7b')]);
    expect(loaded.values.single.measuredTokensPerSecond, 52.0);

    // matchFitrEvidenceForModel must succeed against in-memory map entries
    // even though toJson() omits the redundant `model` key.
    final matched = matchFitrEvidenceForModel(
      loaded,
      runtime: 'ollama',
      model: 'qwen2.5-coder:7b',
      modelDigest: digest,
      expectedDeviceClass: 'test-gpu-24576mib',
      requestedTask: 'standard',
      now: now,
    );
    expect(matched.status, FitrEvidenceStatus.valid);
    expect(matched.isUsablePass, isTrue);
    expect(matched.evidence!.measuredTokensPerSecond, 52.0);
    final atExpiry = matchFitrEvidenceForModel(
      loaded,
      runtime: 'ollama',
      model: 'qwen2.5-coder:7b',
      modelDigest: digest,
      expectedDeviceClass: 'test-gpu-24576mib',
      now: now + 3600,
    );
    expect(atExpiry.status, FitrEvidenceStatus.stale);
  });

  test(
      'buildModelRegistry and localRouteModelAdvice surface valid fitr passes only',
      () {
    final loaded = loadFitrEvidenceMapForDoc(validDoc(verdict: 'pass'), now);
    final marginal =
        loadFitrEvidenceMapForDoc(validDoc(verdict: 'marginal'), now);

    final snapshot = [
      ProviderQuota(
        provider: 'ollama',
        displayName: 'Ollama',
        account: 'local',
        plan: 'local',
        kind: ProviderQuotaKind.local,
        asOf: now,
        ok: true,
        sourceClass: ProviderSourceClass.localRuntime,
        localHardware: hardware,
        models: const [
          ModelInfo(
            id: 'qwen2.5-coder:7b',
            artifactDigest: digest,
            loaded: true,
            loadedStateKnown: true,
            contextTokens: 32768,
            tools: true,
          ),
        ],
      ),
    ];

    final passEntries = buildModelRegistry(
      snapshot,
      now,
      fitrEvidence: loaded,
      modelDigestsByKey: {
        fitrEvidenceKey('ollama', 'qwen2.5-coder:7b'): digest,
      },
      expectedDeviceClass: 'test-gpu-24576mib',
      requestedTask: 'standard',
    );
    expect(passEntries.single.measuredEvidence, isNotNull);
    expect(
      passEntries.single.toJson()['measured_evidence'],
      isA<Map<String, dynamic>>(),
    );

    final advice = localRouteModelAdvice(
      snapshot,
      now,
      fitrEvidence: loaded,
      expectedDeviceClass: 'test-gpu-24576mib',
      requestedTask: 'standard',
    );
    expect(
      advice.values.single.reason,
      contains('measured pass via fitr (48 tok/s)'),
    );

    final marginalEntries = buildModelRegistry(
      snapshot,
      now,
      fitrEvidence: marginal,
      modelDigestsByKey: {
        fitrEvidenceKey('ollama', 'qwen2.5-coder:7b'): digest,
      },
      expectedDeviceClass: 'test-gpu-24576mib',
      requestedTask: 'standard',
    );
    expect(marginalEntries.single.measuredEvidence, isNull);

    final wrongDigestEntries = buildModelRegistry(
      snapshot,
      now,
      fitrEvidence: loadFitrEvidenceMapForDoc(
        validDoc(verdict: 'pass', digest: 'sha256:different'),
        now,
      ),
      modelDigestsByKey: {
        fitrEvidenceKey('ollama', 'qwen2.5-coder:7b'): digest,
      },
      expectedDeviceClass: 'test-gpu-24576mib',
      requestedTask: 'standard',
    );
    expect(wrongDigestEntries.single.measuredEvidence, isNull);
  });

  test(
      'modelRegistryJson, suggestModel, and providerRouteDecisionContext surface loaded fitr evidence',
      () {
    final tmp = Directory.systemTemp.createTempSync('quotabot_fitr_wiring_');
    addTearDown(() {
      setFitrDirOverrideForTesting(null);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final doc = validDoc();
    File('${tmp.path}/qwen.quotabot.json').writeAsStringSync(jsonEncode(doc));
    setFitrDirOverrideForTesting(tmp);
    final loaded = loadFitrEvidenceMap(now: now);
    final snapshot = [
      ProviderQuota(
        provider: 'ollama',
        displayName: 'Ollama',
        account: 'local',
        kind: ProviderQuotaKind.local,
        asOf: now,
        localHardware: hardware,
        models: const [
          ModelInfo(
            id: 'qwen2.5-coder:7b',
            artifactDigest: digest,
            local: true,
            loaded: true,
            loadedStateKnown: true,
            contextTokens: 32768,
            tools: true,
          ),
        ],
      ),
    ];

    final registryJson = modelRegistryJson(
      snapshot,
      now,
      fitrEvidence: loaded,
    );
    final modelJson =
        (registryJson['models'] as List).single as Map<String, dynamic>;
    expect(modelJson['measured_evidence'], isA<Map<String, dynamic>>());

    final suggestion = suggestModel(
      snapshot,
      now,
      fitrEvidence: loaded,
    );
    expect(suggestion.recommended?.measuredEvidence, isNotNull);

    final ctx = providerRouteDecisionContext(
      snapshot,
      now,
      fitrEvidence: loaded,
    );
    expect(
      ctx.localModelAdviceByQuotaKey.values.single.reason,
      contains('measured pass via fitr (48 tok/s)'),
    );
  });
}

Map<String, FitrModelEvidence> loadFitrEvidenceMapForDoc(
  Map<String, dynamic> doc,
  int now,
) {
  final eval = parseFitrEvidence(doc, now: now);
  final ev = eval.evidence!;
  return {fitrEvidenceKey(ev.runtime, ev.model): ev};
}
