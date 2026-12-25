import 'dart:io';

import 'package:quotabot_collector/connect.dart';
import 'package:quotabot_collector/util.dart';
import 'package:test/test.dart';

void main() {
  group('quotabot connect', () {
    test('detectInstalledHarnesses inspects directories read-only', () {
      final tmp = Directory.systemTemp.createTempSync('quotabot_connect_det_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final home = '${tmp.path}/home';
      final config = '${tmp.path}/config';
      Directory('$home/.claude').createSync(recursive: true);
      Directory('$home/.codex').createSync(recursive: true);
      Directory('$config/opencode').createSync(recursive: true);
      Directory('$home/.openclaw').createSync(recursive: true);
      Directory('$home/.hermes').createSync(recursive: true);
      Directory('$home/.gemini/antigravity').createSync(recursive: true);

      final found = detectInstalledHarnesses(
        homePath: home,
        appDataPath: '${tmp.path}/appdata',
        xdgConfigPath: config,
        xdgDataPath: '${tmp.path}/xdgdata',
        localAppDataPath: '${tmp.path}/localappdata',
        environment: const <String, String>{},
      );
      expect(
        found,
        equals([
          'claude',
          'codex',
          'opencode-2',
          'openclaw',
          'hermes',
          'antigravity',
        ]),
      );
    });

    test('renders every supported harness cleanly for stdio and http', () {
      for (final target in connectTargets) {
        final guide = renderHarnessConnection(
          target,
          transport: target == 'litellm' ? 'http' : 'stdio',
        );
        expect(guide.harness, target);
        expect(guide.configPathHint, isNotEmpty);
        expect(guide.lines, isNotEmpty);
        final json = guide.toJson();
        expect(json['harness'], target);
        if (target == 'opencode-1') {
          final tools = guide.mcpConfigJson!['tools'] as Map<String, dynamic>;
          expect(tools['quotabot_reserve_provider'], isFalse);
          expect(tools['quotabot_release_provider'], isFalse);
          expect(tools['quotabot_renew_lease'], isFalse);
          expect(tools['quotabot_report_outcome'], isFalse);
        }
        if (target == 'opencode-2') {
          final perms = guide.mcpConfigJson!['permissions'] as List;
          expect(
            perms.map((p) => (p as Map)['action']).toSet(),
            containsAll([
              'quotabot_reserve_provider',
              'quotabot_release_provider',
              'quotabot_renew_lease',
              'quotabot_report_outcome',
            ]),
          );
        }
        if (target != 'litellm') {
          final httpGuide = renderHarnessConnection(target, transport: 'http');
          expect(httpGuide.transport, 'http');
        }
      }
    });

    test('rejects unknown harness, transport, and unsafe executable paths', () {
      expect(
        () => renderHarnessConnection('unknown-tool'),
        throwsFormatException,
      );
      expect(
        () => renderHarnessConnection('claude', transport: 'ws'),
        throwsFormatException,
      );
      expect(
        () => renderHarnessConnection('claude', executable: 'quotabot.bat'),
        throwsFormatException,
      );
      expect(
        () => renderHarnessConnection(
          'claude',
          executable: r'${env:SECRET}/quotabot',
        ),
        throwsFormatException,
      );
      for (final bad in [
        'quotabot;rm -rf /',
        'quotabot|cat',
        'quotabot&calc',
        'quotabot`id`',
        r'quotabot$HOME',
        'quotabot<in',
        'quotabot>out',
        "quotabot'x",
        'quotabot"x',
        'quotabot\nid',
        'quotabot\rid',
      ]) {
        expect(
          () => renderHarnessConnection('claude', executable: bad),
          throwsFormatException,
        );
      }
      final claudeGuide = renderHarnessConnection('claude');
      expect(claudeGuide.outcomeHookSnippet, contains('--harness=claude_code'));
      final spacedGuide = renderHarnessConnection(
        'claude',
        executable: r'C:\Program Files (x86)\quotabot\quotabot.exe',
      );
      expect(
        spacedGuide.outcomeHookSnippet,
        startsWith('"C:\\Program Files (x86)\\quotabot\\quotabot.exe" '),
      );
      expect(normalizeConnectTarget('claude-code'), 'claude');
      expect(normalizeConnectTarget('agy'), 'antigravity');
      expect(normalizeConnectTarget('unknown'), isNull);
    });

    test('verifyMcpSelfCheck returns categorical error without raw message',
        () async {
      final result = await verifyMcpSelfCheck(
        now: () => 1765000000,
        beforeListToolsForTesting: () async {
          throw StateError('secret-token \x1b[31mleaked');
        },
      );
      expect(result.ok, isFalse);
      expect(result.error, 'MCP self-check failed (StateError)');
    });

    test('verifyMcpSelfCheck completes in-process without live collection',
        () async {
      final tmp =
          Directory.systemTemp.createTempSync('quotabot_connect_verify_');
      addTearDown(() {
        setQuotabotDirOverrideForTesting(null);
        tmp.deleteSync(recursive: true);
      });
      setQuotabotDirOverrideForTesting(tmp);

      final result = await verifyMcpSelfCheck(now: () => 1765000000);
      expect(result.ok, isTrue, reason: result.error);
      expect(result.toolCount, greaterThanOrEqualTo(9));
      expect(
        result.toolNames,
        containsAll([
          'decide_now',
          'list_quotas',
          'suggest_provider',
          'reserve_provider',
          'renew_lease',
          'release_provider',
          'report_outcome',
        ]),
      );
      expect(result.toJson()['ok'], isTrue);
    });
  });
}
