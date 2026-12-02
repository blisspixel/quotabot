import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/profiles.dart';
import 'package:test/test.dart';

import 'support/cli_process.dart';

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('quotabot_cli_profile_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  Future<ProcessResult> runCli(List<String> args) {
    return runCollectCli(
      args,
      environment: {
        'LOCALAPPDATA': temp.path,
        'QUOTABOT_DEMO': '1',
      },
    );
  }

  test('json snapshot applies a named local-only profile', () async {
    saveProfile(
      const QuotaProfile(
        name: 'local',
        routingPolicy: ProfileRoutingPolicy.localOnly,
      ),
      dir: Directory('${temp.path}/quotabot/profiles'),
    );

    final result = await runCli(['--json', '--profile=local']);

    expectExitCode(result, 0);
    final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
    expect(json['schema'], 'quotabot.v1');
    expect(json['profile'], 'local');
    final providers = json['providers'] as List;
    expect(providers, isNotEmpty);
    expect(providers.every((p) => p['kind'] == 'local'), isTrue);
    expect(providers.map((p) => p['provider']), isNot(contains('claude')));
  });

  test('saved preference applies to every human recommendation surface',
      () async {
    saveProfile(
      const QuotaProfile(
        name: 'prefer-codex',
        preferenceOrder: ['codex', 'antigravity'],
      ),
      dir: Directory('${temp.path}/quotabot/profiles'),
    );

    final [doctor, top, report] = await Future.wait([
      runCli([
        'doctor',
        '--no-color',
        '--profile=prefer-codex',
      ]),
      runCli([
        'top',
        '--no-color',
        '--profile=prefer-codex',
      ]),
      runCli([
        'report',
        '--json',
        '--profile=prefer-codex',
      ]),
    ]);

    expectExitCode(doctor, 0);
    expect(doctor.stdout as String, contains('next  Codex'));
    expect(doctor.stdout as String, contains('first by your preference'));

    expectExitCode(top, 0);
    expect(top.stdout as String, contains('next  Codex'));
    expect(top.stdout as String, contains('first by your preference'));

    expectExitCode(report, 0);
    final reportJson =
        jsonDecode(report.stdout as String) as Map<String, dynamic>;
    expect(reportJson['recommended_provider'], 'codex');
    expect(
      reportJson['recommendation_reason'],
      contains('first by your preference'),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('human output warns when a Codex profile uses a legacy account label',
      () async {
    saveProfile(
      const QuotaProfile(
        name: 'legacy-codex',
        accounts: {
          'codex': {'plus'},
        },
      ),
      dir: Directory('${temp.path}/quotabot/profiles'),
    );

    final [human, machine] = await Future.wait([
      runCli([
        'doctor',
        '--no-color',
        '--profile=legacy-codex',
      ]),
      runCli(['--json', '--profile=legacy-codex']),
    ]);

    expectExitCode(human, 0);
    expect(
      human.stderr as String,
      contains('uses an older Codex account filter'),
    );
    expect(human.stderr as String,
        contains('select the current Codex credential'));
    expectExitCode(machine, 0);
    expect(
      machine.stderr as String,
      isNot(contains('older Codex account filter')),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('missing profile is a usage error', () async {
    final result = await runCli(['--json', '--profile=missing']);

    expectExitCode(result, 64);
    expect(result.stderr as String, contains('no profile named "missing"'));
  });

  test('check describes a known provider outside profile scope as hidden',
      () async {
    saveProfile(
      const QuotaProfile(name: 'codex-only', providers: {'codex'}),
      dir: Directory('${temp.path}/quotabot/profiles'),
    );
    saveProfile(
      const QuotaProfile(name: 'quiet', hiddenProviders: {'claude'}),
      dir: Directory('${temp.path}/quotabot/profiles'),
    );

    for (final profile in const ['codex-only', 'quiet']) {
      final result = await runCli([
        'check',
        'claude',
        '--no-color',
        '--profile=$profile',
      ]);

      expectExitCode(result, 64);
      expect(result.stderr as String, contains('hidden by the current'));
      expect(result.stderr as String, isNot(contains('no provider named')));
    }
  });

  test('hide persists on the default profile and drops that provider',
      () async {
    final hide = await runCli(['hide', 'claude', '--no-color']);
    expectExitCode(hide, 0);
    expect(hide.stdout as String, contains('hiding claude'));

    final listed = await runCli(['hidden', '--no-color']);
    expectExitCode(listed, 0);
    expect(listed.stdout as String, contains('claude'));

    final json = jsonDecode(
      (await runCli(['--json'])).stdout as String,
    ) as Map<String, dynamic>;
    expect(
      (json['providers'] as List).map((p) => p['provider']),
      isNot(contains('claude')),
    );

    final show = await runCli(['unhide', 'claude', '--no-color']);
    expectExitCode(show, 0);
    expect(show.stdout as String, contains('showing claude'));
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('hidden mock explains the empty status, suggestion and check', () async {
    saveProfile(
        const QuotaProfile(
            name: defaultProfileName, hiddenProviders: {'claude'}),
        dir: Directory('${temp.path}/quotabot/profiles'));
    for (final command in [
      <String>[],
      ['suggest'],
      ['check', 'claude']
    ]) {
      final result =
          await runCli([...command, '--json', '--mock-provider=claude']);
      expectExitCode(result, command.contains('check') ? 64 : 0);
      final body = jsonDecode(result.stdout as String) as Map<String, dynamic>;
      expect(body['simulation_notice'], contains('quotabot unhide claude'));
    }
    final live = await runCli(['check', 'claude', '--no-color']);
    expectExitCode(live, 64);
    expect(live.stderr, contains('quotabot unhide claude'));
    final text = await runCli(['--mock-provider=claude', '--no-color']);
    expect(text.stdout, contains('quotabot unhide claude'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('hidden lists leftover desktop prefs until hide writes both stores',
      () async {
    final prefsDir = Directory('${temp.path}/quotabot/app')
      ..createSync(recursive: true);
    File('${prefsDir.path}/prefs.json').writeAsStringSync(
      jsonEncode({
        'hidden': ['lemonade'],
        'compact': true,
      }),
    );

    final listed = await runCli(['hidden', '--no-color']);
    expectExitCode(listed, 0);
    expect(listed.stdout as String, contains('lemonade'));

    final hide = await runCli(['hide', 'kiro', '--no-color']);
    expectExitCode(hide, 0);

    final after = await runCli(['hidden', '--no-color']);
    expect(after.stdout as String, contains('kiro'));
    expect(after.stdout as String, contains('lemonade'));
    final prefs = jsonDecode(
      File('${prefsDir.path}/prefs.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(prefs['hidden'], containsAll(['kiro', 'lemonade']));
    expect(prefs['compact'], isTrue);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
