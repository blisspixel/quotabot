import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/adapters/higgsfield.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/parsing.dart';
import 'package:test/test.dart';

void main() {
  group('Higgsfield parsing', () {
    test('rejects missing, negative, or non-finite credit balances', () {
      expect(parseHiggsfieldAccountStatus(null), isNull);
      expect(parseHiggsfieldAccountStatus(<String, dynamic>{}), isNull);
      expect(
        parseHiggsfieldAccountStatus({'credits': -0.01}),
        isNull,
      );
      expect(
        parseHiggsfieldAccountStatus({'credits': double.nan}),
        isNull,
      );
      expect(
        parseHiggsfieldAccountStatus({'credits': '3000'}),
        isNull,
      );
    });

    test('formats credits cleanly and picks newest positive subscription grant',
        () {
      expect(formatHiggsfieldCredits(0), '0');
      expect(formatHiggsfieldCredits(3000.0), '3,000');
      expect(formatHiggsfieldCredits(3008.25), '3,008.25');
      expect(formatHiggsfieldCredits(1234567.5), '1,234,567.5');

      final status = parseHiggsfieldAccountStatus({
        'credits': 3008.25,
        'email': 'creator@example.com\n',
        'subscription_plan_type': 'ultra',
      });
      expect(status, isNotNull);
      expect(status!.email, 'creator@example.com');
      expect(status.plan, 'ultra');
      expect(
          higgsfieldStatusLine(status), '3,008.25 credits remaining (ultra)');

      final grant = parseHiggsfieldLatestSubscriptionGrant({
        'items': [
          {
            'action': 'spend',
            'credits': -1.0,
            'display_name': 'Subscription Model Spend',
            'created_at': '2026-12-26T19:37:34Z',
          },
          {
            'action': 'grant',
            'credits': 10,
            'display_name': 'Registration Credits',
            'created_at': '2026-09-19T16:15:38Z',
          },
          {
            'action': 'grant',
            'credits': 3000,
            'display_name': 'Subscription Credits',
            'created_at': '2026-12-26T19:27:16Z',
          },
          {
            'action': 'grant',
            'credits': 500,
            'display_name': 'Subscription Credits',
            'created_at': '2026-11-26T19:27:16Z',
          },
        ],
      });
      expect(grant, isNotNull);
      expect(grant!.credits, 3000);
      expect(
        higgsfieldDetails(status, latestGrant: grant),
        [
          'Latest subscription grant: 3,000 credits (Dec 26)',
          'Media credits (excluded from coding route)',
        ],
      );
    });
  });

  group('resolveHiggsfieldExecutable', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('quotabot_higgsfield_exe_');
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test(
        'resolves Windows vendored hf.exe beside higgsfield.cmd without hf collision',
        () {
      if (!Platform.isWindows) return;
      final binDir = Directory('${temp.path}\\npm')..createSync();
      File('${binDir.path}\\higgsfield.cmd').writeAsStringSync('@echo off\r\n');
      final otherDir = Directory('${temp.path}\\other')..createSync();
      File('${otherDir.path}\\hf.exe').writeAsStringSync('not higgsfield');

      // Without node_modules/@higgsfield/cli/vendor/hf.exe, bare hf.exe on PATH
      // must NOT be matched as Higgsfield.
      expect(
        resolveHiggsfieldExecutable(
          pathEnv: '${binDir.path};${otherDir.path}',
          currentDirectory: 'C:\\irrelevant',
          isWindows: true,
        ),
        isNull,
      );

      final vendorDir =
          Directory('${binDir.path}\\node_modules\\@higgsfield\\cli\\vendor')
            ..createSync(recursive: true);
      final hfExe = File('${vendorDir.path}\\hf.exe')
        ..writeAsStringSync('stub');
      expect(
        resolveHiggsfieldExecutable(
          pathEnv: '${binDir.path};${otherDir.path}',
          currentDirectory: 'C:\\irrelevant',
          isWindows: true,
        ),
        hfExe.path,
      );

      final directExe = File('${binDir.path}\\higgsfield.exe')
        ..writeAsStringSync('stub');
      expect(
        resolveHiggsfieldExecutable(
          pathEnv: '${binDir.path};${otherDir.path}',
          currentDirectory: 'C:\\irrelevant',
          isWindows: true,
        ),
        directExe.path,
      );
    });

    test('resolves POSIX executable safely', () {
      if (Platform.isWindows) return;
      final otherDir = Directory('${temp.path}/other')..createSync();
      final unrelatedHf = File('${otherDir.path}/hf')
        ..writeAsStringSync('#!/bin/sh\n');
      Process.runSync('chmod', ['755', unrelatedHf.path]);
      expect(
        resolveHiggsfieldExecutable(
          pathEnv: otherDir.path,
          currentDirectory: '/irrelevant',
          isWindows: false,
        ),
        isNull,
      );

      final binDir = Directory('${temp.path}/bin')..createSync();
      final cli = File('${binDir.path}/higgsfield')
        ..writeAsStringSync('#!/bin/sh\n');
      Process.runSync('chmod', ['755', cli.path]);
      expect(
        resolveHiggsfieldExecutable(
          pathEnv: '${otherDir.path}:${binDir.path}',
          currentDirectory: '/irrelevant',
          isWindows: false,
        ),
        cli.path,
      );
    });
  });

  group('HiggsfieldAdapter', () {
    test('reports undetected status_only when CLI is absent', () async {
      final quota = await HiggsfieldAdapter(
        executableResolver: () => null,
      ).collect();

      expect(quota.provider, higgsfieldProviderId);
      expect(quota.displayName, higgsfieldProviderName);
      expect(quota.ok, isFalse);
      expect(quota.status, 'undetected');
      expect(quota.error, 'Higgsfield CLI not installed');
      expect(quota.sourceClass, ProviderSourceClass.statusOnly);
      expect(quota.windows, isEmpty);
      expect(retainCollectedProviderQuota(quota), isFalse);
    });

    test('maps signed-out, timeout, overflow, and invalid JSON errors safely',
        () async {
      final signedOut = await HiggsfieldAdapter(
        executableResolver: () => 'hf',
        commandRunner: (_, __, ___) async => const HiggsfieldCommandResult(
          exitCode: 1,
          stdout: '',
          stderr: 'Error: not logged in; run higgsfield auth login',
        ),
      ).collect();
      expect(signedOut.ok, isFalse);
      expect(
        signedOut.error,
        'Higgsfield CLI not signed in - run: higgsfield auth login',
      );
      expect(signedOut.sourceClass, ProviderSourceClass.statusOnly);

      final timedOut = await HiggsfieldAdapter(
        executableResolver: () => 'hf',
        commandRunner: (_, __, ___) async => const HiggsfieldCommandResult(
          exitCode: -1,
          stdout: '',
          stderr: '',
          timedOut: true,
        ),
      ).collect();
      expect(timedOut.ok, isFalse);
      expect(timedOut.pipeHealth, providerPipeHealthThrottled);

      final overflowed = await HiggsfieldAdapter(
        executableResolver: () => 'hf',
        commandRunner: (_, __, ___) async => const HiggsfieldCommandResult(
          exitCode: 0,
          stdout: '{"credits": 9999, "subscription_plan_type": "ultra"}',
          stderr: '',
          overflowed: true,
        ),
      ).collect();
      expect(overflowed.ok, isFalse);
      expect(overflowed.error, 'unable to read Higgsfield account status');

      final malformed = await HiggsfieldAdapter(
        executableResolver: () => 'hf',
        commandRunner: (_, __, ___) async => const HiggsfieldCommandResult(
          exitCode: 0,
          stdout: '{not-json',
          stderr: '',
        ),
      ).collect();
      expect(malformed.ok, isFalse);
      expect(malformed.error, 'unable to read Higgsfield account status');
    });

    test(
        'emits status_only Ultra balance with grant details and stays out of coding routes',
        () async {
      final quota = await HiggsfieldAdapter(
        executableResolver: () => 'hf',
        commandRunner: (_, args, __) async {
          if (args.length >= 2 && args[1] == 'status') {
            return HiggsfieldCommandResult(
              exitCode: 0,
              stdout: jsonEncode({
                'credits': 3008.25,
                'email': 'nick@pueo.io',
                'subscription_plan_type': 'ultra',
              }),
              stderr: '',
            );
          }
          return HiggsfieldCommandResult(
            exitCode: 0,
            stdout: jsonEncode({
              'items': [
                {
                  'action': 'grant',
                  'credits': 3000,
                  'display_name': 'Subscription Credits',
                  'created_at': '2026-12-26T19:27:16.100291Z',
                },
              ],
            }),
            stderr: '',
          );
        },
      ).collect();

      expect(quota.ok, isTrue);
      expect(quota.account, 'nick@pueo.io');
      expect(quota.plan, 'ultra');
      expect(quota.status, '3,008.25 credits remaining (ultra)');
      expect(quota.sourceClass, ProviderSourceClass.statusOnly);
      expect(quota.windows, isEmpty);
      expect(quota.creditBalance, isNotNull);
      expect(quota.creditBalance!.amount, 3008.25);
      expect(quota.creditBalance!.unit, 'credits');
      expect(quota.creditBalance!.scope, PoolScope.accountWide);
      expect(quota.creditBalance!.meterType, PoolMeterType.mediaCredits);
      expect(
          quota.creditBalance!.paidContinuation, PaidContinuationMode.unknown);
      expect(quota.creditBalance!.source, 'higgsfield_cli');
      expect(quota.creditBalance!.spendClass, 'status_only');
      expect(retainCollectedProviderQuota(quota), isTrue);
      expect(
        validateQuotabotV1Snapshot({
          'schema': quotabotV1SchemaId,
          'generated_at': quota.asOf,
          'providers': [quota.toJson()],
        }),
        isEmpty,
      );
      expect(
        quota.details,
        [
          'Latest subscription grant: 3,000 credits (Dec 26)',
          'Media credits (excluded from coding route)',
        ],
      );

      final decision = decide([quota], quota.asOf);
      expect(decision.recommended, isNull);
    });

    test('preserves live balance when transactions query fails', () async {
      final quota = await HiggsfieldAdapter(
        executableResolver: () => 'hf',
        commandRunner: (_, args, __) async {
          if (args.length >= 2 && args[1] == 'status') {
            return HiggsfieldCommandResult(
              exitCode: 0,
              stdout: jsonEncode({
                'credits': 150,
                'email': 'user@example.com',
              }),
              stderr: '',
            );
          }
          return const HiggsfieldCommandResult(
            exitCode: 1,
            stdout: '',
            stderr: 'transient error',
          );
        },
      ).collect();

      expect(quota.ok, isTrue);
      expect(quota.status, '150 credits remaining');
      expect(quota.details, ['Media credits (excluded from coding route)']);
    });

    test('runBoundedHiggsfieldCommand executes a direct local executable',
        () async {
      final versionResult = await runBoundedHiggsfieldCommand(
        Platform.resolvedExecutable,
        const ['--version'],
        const Duration(seconds: 5),
      );
      expect(versionResult.exitCode, 0);
      expect(versionResult.timedOut, isFalse);
      expect(versionResult.overflowed, isFalse);
      expect(versionResult.stdout + versionResult.stderr, contains('Dart'));

      final capped = await runBoundedHiggsfieldCommand(
        Platform.resolvedExecutable,
        const ['--version'],
        const Duration(seconds: 5),
        maxBytes: 4,
      );
      expect(capped.overflowed, isTrue);
    });
  });
}
