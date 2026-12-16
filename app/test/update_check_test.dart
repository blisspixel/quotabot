import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quotabot/update_check.dart';

Map<String, Object?> release(
  String tag, {
  bool prerelease = false,
  bool draft = false,
  String? url,
}) => {
  'tag_name': tag,
  'html_url': url ?? 'https://github.com/blisspixel/quotabot/releases/tag/$tag',
  'prerelease': prerelease,
  'draft': draft,
};

void main() {
  test('install line names the packaged archives for this machine', () {
    expect(
      quotabotOsInstallLine(operatingSystem: 'windows', architecture: 'x64'),
      'This Windows x64 machine installs quotabot-windows-x64.zip. '
      'A managed tray app also installs quotabot-windows-x64-desktop.zip.',
    );
    expect(
      quotabotOsInstallLine(operatingSystem: 'macos', architecture: 'arm64'),
      'This macOS arm64 machine installs quotabot-darwin-arm64.tar.gz. '
      'A managed tray app also installs quotabot-darwin-arm64-desktop.zip.',
    );
    expect(
      quotabotOsInstallLine(operatingSystem: 'linux', architecture: 'x64'),
      'This Linux x64 machine installs quotabot-linux-x64.tar.gz. '
      'A managed tray app also installs quotabot-linux-x64-desktop.tar.gz.',
    );
    expect(
      quotabotOsInstallLine(operatingSystem: 'linux', architecture: 'arm64'),
      'This Linux arm64 machine installs quotabot-linux-arm64.tar.gz.',
    );
    expect(
      quotabotOsInstallLine(operatingSystem: 'macos', architecture: 'x64'),
      'This macOS machine has no packaged quotabot release.',
    );
  });

  test('SemVer comparison orders stable and release candidates', () {
    expect(compareQuotabotVersions('0.10.0', '0.10.0-rc.6'), greaterThan(0));
    expect(
      compareQuotabotVersions('0.10.0-rc.10', '0.10.0-rc.6'),
      greaterThan(0),
    );
    expect(compareQuotabotVersions('v0.9.9', '0.9.9+37'), 0);
    expect(compareQuotabotVersions('0.10.0-rc.6', '0.9.9'), greaterThan(0));
  });

  test('release parser keeps latest candidate and latest stable distinct', () {
    final status = parseQuotabotReleases([
      release('v0.9.9'),
      release('v0.10.0-rc.5', prerelease: true),
      release('v0.10.0-rc.6', prerelease: true),
    ], currentVersion: '0.9.8');

    expect(status.latest.version, '0.10.0-rc.6');
    expect(status.latest.prerelease, isTrue);
    expect(status.stable?.version, '0.9.9');
    expect(status.updateAvailable, isTrue);
  });

  test('stable installs do not treat a preview as a recommended update', () {
    final status = parseQuotabotReleases([
      release('v0.9.9'),
      release('v0.10.0-rc.6', prerelease: true),
    ], currentVersion: '0.9.9');

    expect(status.currentIsPrerelease, isFalse);
    expect(status.recommended?.version, '0.9.9');
    expect(status.updateAvailable, isFalse);
    expect(status.previewAvailable, isTrue);
  });

  test('preview installs follow the newest release channel', () {
    final status = parseQuotabotReleases([
      release('v0.9.9'),
      release('v0.10.0-rc.7', prerelease: true),
    ], currentVersion: '0.10.0-rc.6');

    expect(status.currentIsPrerelease, isTrue);
    expect(status.recommended?.version, '0.10.0-rc.7');
    expect(status.updateAvailable, isTrue);
  });

  test('preview installs recommend the matching final stable release', () {
    final status = parseQuotabotReleases([
      release('v0.9.9'),
      release('v0.10.0-rc.17', prerelease: true),
      release('v0.10.0'),
    ], currentVersion: '0.10.0-rc.17');

    expect(status.currentIsPrerelease, isTrue);
    expect(status.recommended?.version, '0.10.0');
    expect(status.updateAvailable, isTrue);
  });

  test('stable installs do not fall back to an unpaired preview', () {
    final status = parseQuotabotReleases([
      release('v0.10.0-rc.7', prerelease: true),
    ], currentVersion: '0.9.9');

    expect(status.recommended, isNull);
    expect(status.updateAvailable, isFalse);
    expect(status.previewAvailable, isTrue);
  });

  test('SemVer comparison handles unbounded numeric identifiers', () {
    expect(
      compareQuotabotVersions(
        '184467440737095516160.0.0',
        '184467440737095516159.999.999',
      ),
      greaterThan(0),
    );
    expect(
      compareQuotabotVersions(
        '1.0.0-rc.184467440737095516160',
        '1.0.0-rc.184467440737095516159',
      ),
      greaterThan(0),
    );
  });

  test('release parser reports a matching current preview as current', () {
    final status = parseQuotabotReleases([
      release('v0.10.0-rc.6', prerelease: true),
      release('v0.9.9'),
    ], currentVersion: '0.10.0-rc.6');

    expect(status.updateAvailable, isFalse);
  });

  test('CLI path uses the owner-only install location', () {
    if (Platform.isWindows) {
      const root = r'C:\Users\nicks\AppData\Local';
      final expected = '$root\\quotabot\\bin\\quotabot.exe';
      expect(
        defaultQuotabotCliPath(
          environment: const {'LOCALAPPDATA': root},
          exists: (path) => path == expected,
        ),
        expected,
      );
    } else {
      const home = '/home/nicks';
      final expected = '$home/.local/share/quotabot/bin/quotabot';
      expect(
        defaultQuotabotCliPath(
          environment: const {'HOME': home},
          exists: (path) => path == expected,
        ),
        expected,
      );
    }
    expect(
      defaultQuotabotCliPath(
        environment: Platform.isWindows
            ? const {'LOCALAPPDATA': r'C:\Users\nicks\AppData\Local'}
            : const {'HOME': '/home/nicks'},
        exists: (_) => false,
      ),
      isNull,
    );
  });

  test('CLI installer reports the selected version from update JSON', () async {
    final result = await installQuotabotCliUpdate(
      executable: 'quotabot',
      runner: (exe, args) async {
        expect(exe, 'quotabot');
        expect(args, ['update', '--json']);
        return ProcessResult(
          1,
          0,
          jsonEncode({
            'schema': 'quotabot.update.v1',
            'installed': true,
            'target_version': '0.12.0',
          }),
          '',
        );
      },
    );
    expect(result.ok, isTrue);
    expect(result.installed, isTrue);
    expect(result.message, 'Installed CLI 0.12.0.');
    expect(result.cliVersion, '0.12.0');
  });

  test(
    'CLI version uses current identity on a no-op and rejects malformed data',
    () async {
      for (final row in <(String, String?, bool)>[
        (
          '{"schema":"quotabot.update.v1","installed":false,"current_version":"0.12.0","target_version":"0.13.0"}',
          '0.12.0',
          false,
        ),
        (
          '{"schema":"quotabot.update.v1","installed":true,"target_version":"invalid"}',
          null,
          true,
        ),
        (
          '{"schema":"other","installed":true,"target_version":"0.12.0"}',
          null,
          false,
        ),
        ('not JSON', null, false),
      ]) {
        final result = await installQuotabotCliUpdate(
          executable: 'quotabot',
          runner: (_, _) async => ProcessResult(1, 0, row.$1, ''),
        );
        expect(result.cliVersion, row.$2);
        expect(result.installed, row.$3);
      }
    },
  );

  test(
    'installed CLI identity read requires successful exact version output',
    () async {
      for (final row in <(int, String, String?)>[
        (0, 'quotabot 0.12.0\n', '0.12.0'),
        (0, 'quotabot 0.12.0-rc.1', '0.12.0-rc.1'),
        (1, 'quotabot 0.12.0', null),
        (0, 'another app 0.12.0', null),
        (0, 'quotabot invalid', null),
      ]) {
        final version = await readInstalledQuotabotCliVersion(
          executable: 'quotabot',
          runner: (exe, args) async {
            expect(args, ['--version']);
            return ProcessResult(1, row.$1, row.$2, '');
          },
        );
        expect(version, row.$3);
      }
      expect(await readInstalledQuotabotCliVersion(executable: ''), isNull);
      expect(
        await readInstalledQuotabotCliVersion(
          executable: 'quotabot',
          runner: (_, _) async => throw TimeoutException('test deadline'),
        ),
        isNull,
      );
      expect(
        await readInstalledQuotabotCliVersion(
          executable: 'quotabot',
          runner: (_, _) async => throw const ProcessException('quotabot', []),
        ),
        isNull,
      );
    },
  );

  test('CLI identity drains a fast real subprocess', () async {
    final root = Directory.systemTemp.createTempSync('quotabot_cli_identity_');
    try {
      final executable = File('${root.path}/quotabot')
        ..writeAsStringSync(
          '#!/bin/sh\nprintf "quotabot 0.12.0\\n"\nprintf "fixture diagnostic\\n" >&2\n',
        );
      expect(
        (await Process.run('chmod', ['700', executable.path])).exitCode,
        0,
      );
      for (var attempt = 0; attempt < 3; attempt++) {
        expect(
          await readInstalledQuotabotCliVersion(
            executable: executable.path,
            timeout: const Duration(seconds: 1),
          ).timeout(const Duration(seconds: 3)),
          '0.12.0',
        );
      }
    } finally {
      root.deleteSync(recursive: true);
    }
  }, skip: Platform.isWindows ? 'Uses a real POSIX shell fixture' : false);

  test(
    'CLI deadline includes output handles retained after process exit',
    () async {
      final root = Directory.systemTemp.createTempSync(
        'quotabot_cli_stream_deadline_',
      );
      final pidFile = File('${root.path}/quotabot.child');
      try {
        final executable = File('${root.path}/quotabot')
          ..writeAsStringSync(
            '#!/bin/sh\nsleep 30 &\necho \$! > "\$0.child"\nprintf "quotabot 0.12.0\\n"\n',
          );
        expect(
          (await Process.run('chmod', ['700', executable.path])).exitCode,
          0,
        );
        final timer = Stopwatch()..start();
        expect(
          await readInstalledQuotabotCliVersion(
            executable: executable.path,
            timeout: const Duration(milliseconds: 100),
          ).timeout(const Duration(seconds: 3)),
          isNull,
        );
        expect(timer.elapsed, lessThan(const Duration(seconds: 2)));
        expect(pidFile.existsSync(), isTrue);
      } finally {
        // This fixture owns the child that deliberately retained both pipes.
        if (pidFile.existsSync()) {
          Process.killPid(
            int.parse(pidFile.readAsStringSync().trim()),
            ProcessSignal.sigkill,
          );
        }
        root.deleteSync(recursive: true);
      }
    },
    skip: Platform.isWindows ? 'Uses a real POSIX shell fixture' : false,
  );

  test('CLI installer fails closed when the updater is missing', () async {
    final result = await installQuotabotCliUpdate(executable: '');
    expect(result.ok, isFalse);
    expect(result.message, contains('CLI updater was not found'));
  });

  test('release parser ignores drafts, malformed rows, and external URLs', () {
    final status = parseQuotabotReleases([
      release('v9.0.0', draft: true),
      {
        'tag_name': 'v8.0.0',
        'html_url':
            'https://github.com/blisspixel/quotabot/releases/tag/v8.0.0',
        'prerelease': false,
      },
      {...release('v7.0.0'), 'draft': 'false'},
      release('not-a-version'),
      release(
        'v8.0.0',
        url: 'https://example.com/blisspixel/quotabot/releases/tag/v8.0.0',
      ),
      release('v0.9.9'),
    ], currentVersion: '0.9.9');

    expect(status.latest.version, '0.9.9');
    expect(status.stable?.version, '0.9.9');
  });

  test('release parser rejects malformed and contradictory SemVer rows', () {
    final status = parseQuotabotReleases([
      release('v01.2.3'),
      release('v1.2.3-rc.01', prerelease: true),
      release(
        'v1.2.3-rc.00000000000000000000000000000000000000001',
        prerelease: true,
      ),
      release('v1.2.3-rc.1'),
      release('v1.2.3', prerelease: true),
      release('1.2.3'),
      release(
        'v2.0.0',
        url: 'https://github.com/blisspixel/quotabot/releases/tag/v0.9.9',
      ),
      release('v0.9.9'),
    ]);

    expect(status.latest.version, '0.9.9');
  });

  test('release parser fails closed when no valid release remains', () {
    expect(
      () => parseQuotabotReleases([
        release('v9.0.0', draft: true),
        release('not-a-version'),
      ]),
      throwsA(isA<UpdateCheckException>()),
    );
  });

  test('live checker reads a bounded valid GitHub-shaped response', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(
          request.uri.path.endsWith('/latest')
              ? release('v0.9.9')
              : [release('v0.10.0-rc.6', prerelease: true), release('v0.9.9')],
        ),
      );
      await request.response.close();
    });

    final status = await checkQuotabotUpdates(
      releasesApi: Uri.parse('http://127.0.0.1:${server.port}/releases'),
      timeout: const Duration(seconds: 2),
    );

    expect(status.latest.version, '0.10.0-rc.6');
    expect(status.stable?.version, '0.9.9');
    expect(status.currentBuild, quotabotAppBuild);
  });

  test(
    'custom comparison version does not inherit this app build number',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(
            request.uri.path.endsWith('/latest')
                ? release('v0.9.9')
                : [release('v0.9.9')],
          ),
        );
        await request.response.close();
      });

      final status = await checkQuotabotUpdates(
        currentVersion: '0.9.8',
        releasesApi: Uri.parse('http://127.0.0.1:${server.port}/releases'),
        timeout: const Duration(seconds: 2),
      );

      expect(status.currentBuild, '0.9.8');
    },
  );

  test('release endpoint uses small bounded pages', () {
    final uri = Uri.parse(quotabotReleasesApi);

    expect(uri.queryParameters['per_page'], '5');
    expect(uri.queryParameters['page'], '1');
    expect(
      Uri.parse(quotabotLatestReleaseApi).path,
      '/repos/blisspixel/quotabot/releases/latest',
    );
  });

  test(
    'live checker gets stable directly beyond the preview page cap',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var latestRequests = 0;
      var listRequests = 0;
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path.endsWith('/latest')) {
          latestRequests++;
          request.response.write(jsonEncode(release('v0.9.9')));
        } else {
          listRequests++;
          final page = int.parse(request.uri.queryParameters['page']!);
          final newest = 100 - ((page - 1) * 5);
          request.response.write(
            jsonEncode([
              for (var offset = 0; offset < 5; offset++)
                release('v0.10.0-rc.${newest - offset}', prerelease: true),
            ]),
          );
        }
        await request.response.close();
      });

      final status = await checkQuotabotUpdates(
        releasesApi: Uri.parse('http://127.0.0.1:${server.port}/releases'),
        timeout: const Duration(seconds: 2),
      );

      expect(status.latest.version, '0.10.0-rc.100');
      expect(status.stable?.version, '0.9.9');
      expect(latestRequests, 1);
      expect(listRequests, 4);
    },
  );

  test('live checker never replaces invalid Latest with a list row', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(
          request.uri.path.endsWith('/latest')
              ? release('v0.10.0-rc.1', prerelease: true)
              : [release('v0.9.9')],
        ),
      );
      await request.response.close();
    });

    await expectLater(
      checkQuotabotUpdates(
        releasesApi: Uri.parse('http://127.0.0.1:${server.port}/releases'),
        timeout: const Duration(seconds: 2),
      ),
      throwsA(
        isA<UpdateCheckException>().having(
          (error) => error.message,
          'message',
          'GitHub returned an invalid latest release',
        ),
      ),
    );
  });

  test(
    'live checker keeps GitHub Latest authoritative over list stable',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(
            request.uri.path.endsWith('/latest')
                ? release('v0.10.1')
                : [
                    release('v0.11.0'),
                    release('v0.10.2-rc.1', prerelease: true),
                  ],
          ),
        );
        await request.response.close();
      });

      final status = await checkQuotabotUpdates(
        releasesApi: Uri.parse('http://127.0.0.1:${server.port}/releases'),
        timeout: const Duration(seconds: 2),
      );

      expect(status.stable?.version, '0.10.1');
      expect(status.latest.version, '0.10.2-rc.1');
    },
  );

  test('live checker does not follow release endpoint redirects', () async {
    final redirectTarget = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() => redirectTarget.close(force: true));
    var targetWasRead = false;
    redirectTarget.listen((request) async {
      targetWasRead = true;
      request.response.write(jsonEncode([release('v9.9.9')]));
      await request.response.close();
    });

    final source = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => source.close(force: true));
    source.listen((request) async {
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set(
        HttpHeaders.locationHeader,
        'http://127.0.0.1:${redirectTarget.port}/releases',
      );
      await request.response.close();
    });

    await expectLater(
      checkQuotabotUpdates(
        releasesApi: Uri.parse('http://127.0.0.1:${source.port}/redirect'),
        timeout: const Duration(seconds: 2),
      ),
      throwsA(
        isA<UpdateCheckException>().having(
          (error) => error.message,
          'message',
          'GitHub release check returned HTTP 302',
        ),
      ),
    );
    expect(targetWasRead, isFalse);
  });

  test('live checker reports a GitHub HTTP failure clearly', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.statusCode = HttpStatus.tooManyRequests;
      request.response.write('rate limited');
      await request.response.close();
    });

    await expectLater(
      checkQuotabotUpdates(
        releasesApi: Uri.parse('http://127.0.0.1:${server.port}/rate-limited'),
        timeout: const Duration(seconds: 2),
      ),
      throwsA(
        isA<UpdateCheckException>().having(
          (error) => error.message,
          'message',
          'GitHub release check returned HTTP 429',
        ),
      ),
    );
  });

  test('live checker enforces one whole-response deadline', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.write('[');
      await request.response.flush();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      try {
        request.response.write(']');
        await request.response.close();
      } catch (_) {
        // The checker deliberately cancels the response at its deadline.
      }
    });

    await expectLater(
      checkQuotabotUpdates(
        releasesApi: Uri.parse('http://127.0.0.1:${server.port}/slow'),
        timeout: const Duration(milliseconds: 60),
      ),
      throwsA(
        isA<UpdateCheckException>().having(
          (error) => error.message,
          'message',
          'GitHub release check timed out',
        ),
      ),
    );
  });

  test('live checker rejects an oversized response before decoding', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.add(List<int>.filled(513 * 1024, 0));
      await request.response.close();
    });

    await expectLater(
      checkQuotabotUpdates(
        releasesApi: Uri.parse('http://127.0.0.1:${server.port}/large'),
        timeout: const Duration(seconds: 2),
      ),
      throwsA(
        isA<UpdateCheckException>().having(
          (error) => error.message,
          'message',
          'GitHub release response was too large',
        ),
      ),
    );
  });
}
