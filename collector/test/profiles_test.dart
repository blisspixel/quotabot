import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/profiles.dart';
import 'package:quotabot_collector/util.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('quotabot_profiles_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  ProviderQuota q(
    String provider, {
    String account = 'default',
    ProviderQuotaKind kind = ProviderQuotaKind.subscription,
  }) =>
      ProviderQuota(
        provider: provider,
        displayName: provider,
        account: account,
        kind: kind,
        asOf: 123,
      );

  test('default profile is zero-config and allows every provider', () {
    final profile = QuotaProfile.defaultProfile();
    final fleet = [
      q('codex'),
      q('grok', account: 'work'),
      q('ollama', kind: ProviderQuotaKind.local)
    ];

    expect(profile.name, defaultProfileName);
    expect(applyProfile(fleet, profile), fleet);
    expect(profile.toJson()['schema'], profileSchema);
  });

  test('profile filters providers, accounts, hidden providers, and local-only',
      () {
    final fleet = [
      q('codex'),
      q('grok', account: 'work@example.com'),
      q('grok', account: 'personal@example.com'),
      q('ollama', kind: ProviderQuotaKind.local),
    ];

    final work = QuotaProfile(
      name: 'work',
      providers: {'GROK', 'ollama'},
      accounts: {
        'GROK': {'work@example.com'},
      },
    );
    expect(applyProfile(fleet, work).map((q) => q.account), [
      'work@example.com',
      'default',
    ]);

    final hidden = QuotaProfile(name: 'quiet', hiddenProviders: {'grok'});
    expect(applyProfile(fleet, hidden).map((q) => q.provider), [
      'codex',
      'ollama',
    ]);
    expect(hidden.allowsProviderAdapter('grok', isLocal: false), isFalse);
    expect(hidden.allowsProviderAdapter('codex', isLocal: false), isTrue);

    final hiddenAccount = QuotaProfile(
      name: 'quiet-work',
      hiddenProviders: {'grok|work@example.com'},
    );
    expect(applyProfile(fleet, hiddenAccount).map((q) => q.account), [
      'default',
      'personal@example.com',
      'default',
    ]);
    expect(hiddenAccount.toJson()['hidden'], ['grok|work@example.com']);
    expect(hiddenTargetsQuota({'grok| work@example.com '}, fleet[1]), isTrue);
    expect(hiddenTargetsQuota({'grok| work@example.com '}, fleet[2]), isFalse);
    expect(normalizeHiddenTarget('grok|bad${String.fromCharCode(7)}'), isNull);
    final longestAccount = 'a' * 512;
    expect(
      normalizeHiddenTarget('grok|$longestAccount'),
      'grok|$longestAccount',
    );
    expect(normalizeHiddenTarget('grok|${'a' * 513}'), isNull);
    expect(
      hiddenAccount.allowsProviderAdapter('grok', isLocal: false),
      isTrue,
      reason: 'an account-specific filter cannot skip the whole adapter',
    );

    final local = QuotaProfile(
      name: 'offline',
      routingPolicy: ProfileRoutingPolicy.localOnly,
    );
    expect(applyProfile(fleet, local).map((q) => q.provider), ['ollama']);
    expect(local.allowsProviderAdapter('ollama', isLocal: true), isTrue);
    expect(local.allowsProviderAdapter('codex', isLocal: false), isFalse);
    expect(work.allowsProviderAdapter('grok', isLocal: false), isTrue);
    expect(work.allowsProviderAdapter('codex', isLocal: false), isFalse);
  });

  test('round-trips profile JSON with normalized provider ids', () {
    final profile = QuotaProfile.fromJson({
      'schema': profileSchema,
      'name': ' Work ',
      'providers': ['Grok', 'codex', '../bad'],
      'accounts': {
        'GROK': ['work@example.com'],
        '../bad': ['ignored@example.com'],
      },
      'hidden': ['Cursor'],
      'routing_policy': 'subscriptionsFirst',
      'theme': 'forest',
      'sort': 'mostAvailable',
    });

    expect(profile.name, 'work');
    expect(profile.providers, {'codex', 'grok'});
    expect(profile.accounts, {
      'grok': {'work@example.com'},
    });
    expect(profile.hiddenProviders, {'cursor'});
    expect(profile.routingPolicy, ProfileRoutingPolicy.balanced);
    expect(profile.theme, 'forest');
    expect(profile.sort, 'mostAvailable');

    final back = QuotaProfile.fromJson(profile.toJson());
    expect(back.providers, profile.providers);
    expect(back.accounts, profile.accounts);
  });

  test('quota-stretch profile round-trips without filtering cloud providers',
      () {
    final fleet = [
      q('claude'),
      q('ollama', kind: ProviderQuotaKind.local),
    ];
    const profile = QuotaProfile(
      name: 'reserve',
      providers: {'claude', 'ollama'},
      routingPolicy: ProfileRoutingPolicy.quotaStretch,
    );

    final json = profile.toJson();
    final loaded = QuotaProfile.fromJson(json);
    expect(json['routing_policy'], 'quotaStretch');
    expect(loaded.routingPolicy, ProfileRoutingPolicy.quotaStretch);
    expect(
      applyProfile(fleet, loaded).map((quota) => quota.provider),
      containsAll(<String>['claude', 'ollama']),
    );
  });

  test('legacy Claude account filters are detected but remain fail-closed', () {
    final opaque = 'credential:${List.filled(64, 'a').join()}';
    expect(isLegacyClaudeProfileAccountFilter('claude', 'max'), isTrue);
    expect(isLegacyClaudeProfileAccountFilter(' CLAUDE ', 'Pro'), isTrue);
    expect(isLegacyClaudeProfileAccountFilter('claude', opaque), isFalse);
    expect(isLegacyClaudeProfileAccountFilter('codex', 'max'), isFalse);
    expect(isLegacyClaudeProfileAccountFilter('claude', '  '), isFalse);

    final legacy = QuotaProfile.fromJson({
      'schema': profileSchema,
      'name': 'old-claude',
      'accounts': {
        'claude': ['max'],
      },
    });
    final current = q('claude', account: opaque);

    expect(legacy.accounts['claude'], {'max'});
    expect(legacy.allows(current), isFalse);
    expect(legacy.toJson()['accounts'], {
      'claude': ['max'],
    });
  });

  test('legacy Codex account filters are detected but remain fail-closed', () {
    final opaque = 'credential:${List.filled(64, 'b').join()}';
    expect(isLegacyCodexProfileAccountFilter('codex', 'pro'), isTrue);
    expect(
      isLegacyCodexProfileAccountFilter(' CODEX ', 'user@example.com'),
      isTrue,
    );
    expect(isLegacyCodexProfileAccountFilter('codex', opaque), isFalse);
    expect(isLegacyCodexProfileAccountFilter('claude', 'pro'), isFalse);
    expect(isLegacyCodexProfileAccountFilter('codex', '  '), isFalse);
    expect(
      isLegacyCredentialProfileAccountFilter('codex', 'pro'),
      isTrue,
    );

    final legacy = QuotaProfile.fromJson({
      'schema': profileSchema,
      'name': 'old-codex',
      'accounts': {
        'codex': ['pro'],
      },
    });
    final current = q('codex', account: opaque);

    expect(legacy.accounts['codex'], {'pro'});
    expect(legacy.allows(current), isFalse);
  });

  test('preference order persists, keeps order, and normalizes', () {
    final profile = QuotaProfile.fromJson({
      'schema': profileSchema,
      'name': 'work',
      // Mixed case, a blank, and a duplicate: normalized to canonical ids,
      // order preserved, first occurrence wins.
      'preference_order': ['Codex', '', 'claude', 'codex'],
    });
    expect(profile.preferenceOrder, ['codex', 'claude']);

    // Round-trips through JSON as an ordered list (not a sorted set).
    expect(profile.toJson()['preference_order'], ['codex', 'claude']);
    final back = QuotaProfile.fromJson(profile.toJson());
    expect(back.preferenceOrder, ['codex', 'claude']);
  });

  test('saveProfile preserves the preference order (not dropped on rewrite)',
      () {
    final profile = QuotaProfile(
      name: 'work',
      preferenceOrder: const ['claude', 'codex'],
    );
    saveProfile(profile, dir: temp);
    expect(
        loadProfile('work', dir: temp)!.preferenceOrder, ['claude', 'codex']);
  });

  test('a profile without a preference has an empty order and omits the key',
      () {
    final profile = QuotaProfile.fromJson({'name': 'work'});
    expect(profile.preferenceOrder, isEmpty);
    expect(profile.toJson().containsKey('preference_order'), isFalse);
  });

  test('safe profile names reject traversal and invalid filenames', () {
    expect(normalizeProfileName('Work-1'), 'work-1');
    expect(normalizeProfileName('../work'), isNull);
    expect(normalizeProfileName(''), isNull);
    expect(normalizeProfileName('.'), isNull);
    expect(normalizeProfileName('_hidden'), isNull);
    expect(() => profileFile('../work', dir: temp), throwsArgumentError);
  });

  test('profile names reject Windows reserved device names', () {
    // `nul`/`con`/`com1` (with or without an extension) resolve to a device on
    // Windows, not a file, silently discarding writes.
    for (final reserved in ['nul', 'con', 'aux', 'prn', 'com1', 'lpt9']) {
      expect(normalizeProfileName(reserved), isNull, reason: reserved);
      expect(normalizeProfileName('$reserved.json'), isNull, reason: reserved);
    }
    // A name that merely contains a reserved word is fine.
    expect(normalizeProfileName('console'), 'console');
    expect(normalizeProfileName('nul-work'), 'nul-work');
  });

  test('saves, loads, lists, and fails soft on corrupt profiles', () {
    final work = QuotaProfile(
      name: 'Work',
      providers: {'grok'},
      accounts: {
        'grok': {'work@example.com'},
      },
      hiddenProviders: {'cursor'},
      routingPolicy: ProfileRoutingPolicy.subscriptionsFirst,
    );

    saveProfile(work, dir: temp);
    File('${temp.path}/broken.json').writeAsStringSync('{not-json');

    final loaded = loadProfile('work', dir: temp);
    expect(loaded, isNotNull);
    expect(loaded!.name, 'work');
    expect(loaded.providers, {'grok'});
    expect(loaded.accounts, {
      'grok': {'work@example.com'},
    });
    expect(loaded.hiddenProviders, {'cursor'});
    expect(loaded.routingPolicy, ProfileRoutingPolicy.balanced);

    expect(loadProfile('missing', dir: temp), isNull);
    expect(loadProfile('default', dir: temp)!.name, defaultProfileName);
    expect(listProfiles(dir: temp).map((p) => p.name), [
      'default',
      'work',
    ]);

    deleteProfile('default', dir: temp);
    expect(loadProfile('default', dir: temp)!.name, defaultProfileName);

    deleteProfile('work', dir: temp);
    expect(loadProfile('work', dir: temp), isNull);
    expect(listProfiles(dir: temp).map((p) => p.name), ['default']);
  });

  test('reading hidden targets does not create an empty config tree', () {
    final root = Directory('${temp.path}/absent-home');
    setQuotabotDirOverrideForTesting(root);
    try {
      expect(loadDurableHiddenTargets(), isEmpty);
      expect(loadProfile(defaultProfileName), isNotNull);
      expect(root.existsSync(), isFalse);
    } finally {
      setQuotabotDirOverrideForTesting(null);
    }
  });

  test('a corrupt default.json still yields the zero-config default', () {
    // A torn or hand-edited default file must not make the always-available
    // default profile unusable; a non-default corrupt file still returns null.
    File('${temp.path}/default.json').writeAsStringSync('{not json');
    final loaded = loadProfile('default', dir: temp);
    expect(loaded, isNotNull);
    expect(loaded!.name, defaultProfileName);

    File('${temp.path}/broken.json').writeAsStringSync('{not json');
    expect(loadProfile('broken', dir: temp), isNull);
  });

  test('saved profile file and directory are owner-only on POSIX', () {
    // Profile JSON carries account emails; on POSIX it must not be group- or
    // world-readable. Windows uses ACLs, verified by the util layer's tests.
    if (Platform.isWindows) return;
    saveProfile(
      QuotaProfile(
        name: 'work',
        providers: {'grok'},
        accounts: {
          'grok': {'work@example.com'},
        },
      ),
      dir: temp,
    );
    final file = profileFile('work', dir: temp);
    expect(file.statSync().mode & 0x3f, 0, reason: 'no group/other bits');
    expect(temp.statSync().mode & 0x3f, 0, reason: 'directory owner-only');
  });

  test('listProfiles loads hidden providers from default.json', () {
    saveProfile(
      const QuotaProfile(
        name: defaultProfileName,
        hiddenProviders: {'kiro'},
        preferenceOrder: ['claude', 'codex'],
      ),
      dir: temp,
    );

    final listed = listProfiles(dir: temp)
        .firstWhere((profile) => profile.name == defaultProfileName);
    expect(listed.hiddenProviders, {'kiro'});
    expect(listed.preferenceOrder, ['claude', 'codex']);
  });

  test('durable hide target matches desktop for one vs many accounts', () {
    final one = q('ollama', account: '14 models');
    final work = q('antigravity', account: 'work@example.com');
    final home = q('antigravity', account: 'home@example.com');
    expect(durableHideTargetIn(one, [one]), 'ollama');
    expect(durableHideTargetIn(work, [work, home]),
        'antigravity|work@example.com');
    expect(
      applyDurableHide(
        hidden: {
          'antigravity|work@example.com',
          'antigravity|home@example.com'
        },
        target: 'antigravity',
        hide: true,
      ),
      {'antigravity'},
    );
  });

  test('durable hide unions default profile and leftover desktop prefs', () {
    final root = Directory.systemTemp.createTempSync('quotabot_hide_union_');
    addTearDown(() {
      setQuotabotDirOverrideForTesting(null);
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    setQuotabotDirOverrideForTesting(root);

    saveProfile(
      const QuotaProfile(
        name: defaultProfileName,
        hiddenProviders: {'kiro'},
      ),
    );
    final prefsDir = Directory('${root.path}/quotabot/app')
      ..createSync(recursive: true);
    File('${prefsDir.path}/prefs.json').writeAsStringSync(
      jsonEncode({
        'hidden': ['lemonade', 'windsurf'],
        'compact': false,
      }),
    );

    expect(loadDurableHiddenTargets(), {'kiro', 'lemonade', 'windsurf'});

    persistHiddenTarget('nvidia', hide: true);
    expect(
      loadProfile(defaultProfileName)!.hiddenProviders,
      {'kiro', 'lemonade', 'windsurf', 'nvidia'},
    );
    final prefs = jsonDecode(
      File('${prefsDir.path}/prefs.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(
      prefs['hidden'],
      containsAll(['kiro', 'lemonade', 'windsurf', 'nvidia']),
    );
    expect(prefs['compact'], isFalse);

    persistHiddenTarget('lemonade', hide: false);
    expect(loadDurableHiddenTargets(), isNot(contains('lemonade')));
  });

  test(
    'saveDesktopPrefsHiddenTargets enforces UTF-8 byte cap and owner-only hardening',
    () {
      final root = Directory.systemTemp.createTempSync('quotabot_prefs_sec_');
      addTearDown(() {
        setQuotabotDirOverrideForTesting(null);
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      setQuotabotDirOverrideForTesting(root);

      final prefsDir = Directory('${root.path}/quotabot/app')
        ..createSync(recursive: true);
      final prefsFile = File('${prefsDir.path}/prefs.json');

      // 21836 euro signs (3 UTF-8 bytes each = 65508 bytes) plus JSON wrapper
      // fits inside 64 KiB on disk, but adding "antigravity" crosses 65536
      // UTF-8 bytes even though Dart String.length stays around 21872 chars.
      final initialMultibyte = jsonEncode({
        'note': '\u20AC' * 21836,
        'hidden': <String>[],
      });
      expect(
          utf8.encode(initialMultibyte).length, lessThanOrEqualTo(64 * 1024));
      prefsFile.writeAsStringSync(initialMultibyte, flush: true);

      saveDesktopPrefsHiddenTargets({'antigravity'});
      expect(prefsFile.readAsStringSync(), initialMultibyte);

      // Failed hardening must not overwrite prefs.json or leave temp files.
      final smallInitial = jsonEncode({'hidden': <String>[], 'compact': true});
      prefsFile.writeAsStringSync(smallInitial, flush: true);
      saveDesktopPrefsHiddenTargets(
        {'kiro'},
        hardenFile: (_) =>
            throw const FileSystemException('simulated hardening failure'),
      );
      expect(prefsFile.readAsStringSync(), smallInitial);
      expect(
        prefsDir.listSync().where((entry) => entry.path.endsWith('.tmp')),
        isEmpty,
      );

      // Default hardening enforces owner-only permissions on directory & file.
      if (Platform.isWindows) {
        final seeded = Process.runSync(
          'icacls',
          [prefsDir.path, '/grant', '*S-1-1-0:(R)'],
        );
        expect(seeded.exitCode, 0);
      } else {
        final seeded = Process.runSync('chmod', ['0644', prefsFile.path]);
        expect(seeded.exitCode, 0);
      }
      saveDesktopPrefsHiddenTargets({'kiro'});
      final updated =
          jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
      expect(updated['hidden'], ['kiro']);
      if (Platform.isWindows) {
        final dirAcl = Process.runSync('icacls', [prefsDir.path]);
        final fileAcl = Process.runSync('icacls', [prefsFile.path]);
        expect(dirAcl.exitCode, 0);
        expect(fileAcl.exitCode, 0);
        expect(dirAcl.stdout.toString(), isNot(contains('(R)')));
        expect(fileAcl.stdout.toString(), isNot(contains('(R)')));
      } else {
        expect(prefsDir.statSync().mode & 0x3f, 0);
        expect(prefsFile.statSync().mode & 0x3f, 0);
      }
    },
  );
}
