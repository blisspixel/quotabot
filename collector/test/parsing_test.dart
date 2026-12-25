import 'dart:convert';
import 'dart:typed_data';

import 'package:quotabot_collector/drift.dart';
import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/parsing.dart';
import 'package:test/test.dart';

/// Builds a protobuf field-1 32-bit float, then a field-4 varint timestamp.
Uint8List _grokMessage(double percent, int timestamp) => Uint8List.fromList([
      ..._float32Field(1, percent),
      ..._varintField(4, timestamp),
    ]);

List<int> _varint(int value) {
  final out = <int>[];
  var v = value;
  while (true) {
    final b = v & 0x7f;
    v >>= 7;
    if (v == 0) {
      out.add(b);
      return out;
    }
    out.add(b | 0x80);
  }
}

List<int> _varintField(int field, int value) =>
    [(field << 3) | 0, ..._varint(value)];

List<int> _float32Field(int field, double value) {
  final f = ByteData(4)..setFloat32(0, value, Endian.little);
  return [(field << 3) | 5, ...f.buffer.asUint8List()];
}

List<int> _messageField(int field, List<int> body) =>
    [(field << 3) | 2, ..._varint(body.length), ...body];

List<int> _grpcFrame(int flag, List<int> body) => [
      flag,
      (body.length >> 24) & 0xff,
      (body.length >> 16) & 0xff,
      (body.length >> 8) & 0xff,
      body.length & 0xff,
      ...body,
    ];

List<int> _fieldString(String value) {
  final bytes = utf8.encode(value);
  final out = <int>[0x0a];
  var len = bytes.length;
  while (true) {
    final b = len & 0x7f;
    len >>= 7;
    if (len == 0) {
      out.add(b);
      break;
    }
    out.add(b | 0x80);
  }
  out.addAll(bytes);
  return out;
}

const Object _absentCodexField = Object();

Map<String, dynamic> _codexLiveWindow({
  Object? usedPercent = 10,
  Object? durationSeconds = 604800,
  Object? resetAt = 1785011368,
}) =>
    {
      'used_percent': usedPercent,
      'limit_window_seconds': durationSeconds,
      'reset_at': resetAt,
    };

Map<String, dynamic> _validCodexLiveResponse({
  num usedPercent = 10,
  Object? additionalRateLimits = _absentCodexField,
}) {
  final spent = usedPercent == 100;
  return {
    'rate_limit': {
      'allowed': !spent,
      'limit_reached': spent,
      'primary_window': _codexLiveWindow(usedPercent: usedPercent),
      'secondary_window': null,
    },
    if (!identical(additionalRateLimits, _absentCodexField))
      'additional_rate_limits': additionalRateLimits,
  };
}

void main() {
  group('codex', () {
    test('builds 5h and weekly windows', () {
      final w = codexWindows({
        'primary': {
          'used_percent': 12.0,
          'window_minutes': 300,
          'resets_at': 10,
        },
        'secondary': {
          'used_percent': 80.0,
          'window_minutes': 10080,
          'resets_at': 20,
        },
      });
      expect(w.length, 2);
      expect(w[0].label, '5h');
      expect(w[0].usedPercent, 12.0);
      expect(w[1].label, 'weekly');
      expect(w[1].resetsAt, 20);
    });

    test('binding windows keep the most-used bucket per slot', () {
      // A fresh model bucket (0% on both) plus a standard bucket at 26% weekly.
      // The weekly slot must reflect the 26%, not the fresh bucket's 0%.
      final now = 1782000000;
      final w = codexBindingWindows([
        {
          'limit_name': 'Spark',
          'primary': {
            'used_percent': 0.0,
            'window_minutes': 300,
            'resets_at': now + 3600,
          },
          'secondary': {
            'used_percent': 0.0,
            'window_minutes': 10080,
            'resets_at': now + 86400,
          },
        },
        {
          'primary': {
            'used_percent': 0.0,
            'window_minutes': 300,
            'resets_at': now + 1800,
          },
          'secondary': {
            'used_percent': 26.0,
            'window_minutes': 10080,
            'resets_at': now + 90000,
          },
        },
      ], now);
      expect(w.length, 2);
      expect(w[1].label, 'weekly');
      expect(w[1].usedPercent, 26.0);
      expect(w[1].resetsAt, now + 90000);
    });

    test('equal-use buckets choose the later reset independent of order', () {
      const now = 1782000000;
      Map<String, dynamic> weekly(int reset) => {
            'secondary': {
              'used_percent': 40,
              'window_minutes': 10080,
              'resets_at': reset,
            },
          };
      final earlier = weekly(now + 1000);
      final later = weekly(now + 2000);

      for (final snapshots in [
        [earlier, later],
        [later, earlier],
      ]) {
        final window = codexBindingWindows(snapshots, now).single;
        expect(window.usedPercent, 40);
        expect(window.resetsAt, now + 2000);
      }
    });

    test('binding windows preserve a tighter bucket after its reset', () {
      // A reset timestamp does not prove a fresh balance. The expired 40% row
      // remains the tightest last observation so admission can mark the
      // provider stale instead of hiding it behind the 5% bucket.
      final now = 1782000000;
      final w = codexBindingWindows([
        {
          'secondary': {
            'used_percent': 40.0,
            'window_minutes': 10080,
            'resets_at': now - 10,
          },
        },
        {
          'secondary': {
            'used_percent': 5.0,
            'window_minutes': 10080,
            'resets_at': now + 1000,
          },
        },
      ], now);
      expect(w.single.usedPercent, 40.0);
      expect(w.single.resetsAt, now - 10);
      final quota = ProviderQuota(
        provider: 'codex',
        displayName: 'Codex',
        account: 'local session',
        asOf: now,
        windows: w,
        perMachine: true,
      );
      expect(isTrustedQuotaEvidenceAt(quota, now), isFalse);
    });

    test('rejects impossible percentages while accepting exact boundaries', () {
      final w = codexWindows({
        'primary': {
          'used_percent': 0,
          'window_minutes': 300,
          'resets_at': 10,
        },
        'secondary': {
          'used_percent': 100,
          'window_minutes': 10080,
          'resets_at': 20,
        },
      });
      expect(w.map((window) => window.usedPercent), [0, 100]);

      for (final invalid in <Object?>[
        -1,
        101,
        double.nan,
        double.infinity,
        true,
        '10',
        <String, Object?>{},
      ]) {
        expect(
          codexUsageWindows({
            'rate_limit': {
              'primary_window': _codexLiveWindow(usedPercent: invalid),
            },
          }),
          isEmpty,
          reason: 'invalid percentage $invalid must not become quota',
        );
      }

      expect(
        codexUsageWindows({
          'rate_limit': {
            'primary_window': _codexLiveWindow(usedPercent: -1),
            'secondary_window': _codexLiveWindow(usedPercent: 20),
          },
        }),
        isEmpty,
        reason: 'one invalid binding pool invalidates the shared observation',
      );
    });

    test('label falls back and derives from minutes', () {
      expect(codexLabel(300, 'x'), '5h');
      expect(codexLabel(10080, 'x'), 'weekly');
      expect(codexLabel(2880, 'x'), '2d');
      expect(codexLabel(120, 'x'), '2h');
      expect(codexLabel(45, 'x'), '45m');
      expect(codexLabel(null, 'fallback'), 'fallback');
      expect(codexLabel(-5, 'fallback'), 'fallback');
      expect(codexLabel(12.5, 'fallback'), 'fallback');
      expect(codexLabel(999999999, 'fallback'), 'fallback');
    });

    test('live window label uses integer minutes, not "90.0m"', () {
      final w = codexUsageWindows({
        'rate_limit': {
          'primary_window': _codexLiveWindow(durationSeconds: 5400),
        },
      });
      expect(w.single.label, '90m');
    });

    test('live explicit null window is absent, not a malformed response', () {
      final windows = codexUsageWindows({
        'rate_limit': {
          'primary_window': {
            'used_percent': 63,
            'limit_window_seconds': 604800,
            'reset_at': 1785011368,
          },
          'secondary_window': null,
        },
      });

      expect(windows, hasLength(1));
      expect(windows.single.label, 'weekly');
      expect(windows.single.usedPercent, 63);
    });

    test('unknown quota-shaped live windows reject the whole response', () {
      final complete = _validCodexLiveResponse();
      (complete['rate_limit'] as Map<String, dynamic>)['tertiary_window'] =
          _codexLiveWindow(
        usedPercent: 100,
        durationSeconds: 2592000,
      );

      expect(codexLiveUsage(complete), isNull);
      expect(codexUsageWindows(complete), isEmpty);

      for (final marker in const [
        'used_percent',
        'reset_at',
        'limit_window_seconds',
      ]) {
        final malformed = _validCodexLiveResponse();
        (malformed['rate_limit'] as Map<String, dynamic>)['future_pool'] = {
          marker: 1,
        };
        expect(
          codexLiveUsage(malformed),
          isNull,
          reason: 'unknown pool marker $marker must reject the observation',
        );
      }

      final namedButIncomplete = _validCodexLiveResponse();
      (namedButIncomplete['rate_limit']
          as Map<String, dynamic>)['monthly_window'] = null;
      expect(codexLiveUsage(namedButIncomplete), isNull);
    });

    test('benign additive live rate-limit metadata remains compatible', () {
      final response = _validCodexLiveResponse();
      (response['rate_limit'] as Map<String, dynamic>)
        ..['future_scalar'] = 2
        ..['future_metadata'] = {'version': 2, 'opaque': true};

      final usage = codexLiveUsage(response);
      expect(usage, isNotNull);
      expect(usage!.windows, hasLength(1));
    });

    test('duplicate scoped limits reduce conservatively in either order', () {
      Map<String, dynamic> scoped({
        required String model,
        required int resetAt,
        required int durationSeconds,
      }) =>
          {
            'limit_name': model,
            'rate_limit': {
              'allowed': true,
              'limit_reached': false,
              'primary_window': _codexLiveWindow(
                usedPercent: 35,
                durationSeconds: durationSeconds,
                resetAt: resetAt,
              ),
            },
          };

      final earlier = scoped(
        model: 'GPT-5.3-Codex-Spark',
        resetAt: 1785011368,
        durationSeconds: 18000,
      );
      final later = scoped(
        model: 'gpt-5.3-codex-spark',
        resetAt: 1785012368,
        durationSeconds: 604800,
      );

      for (final rows in [
        [earlier, later],
        [later, earlier],
      ]) {
        final usage = codexLiveUsage(_validCodexLiveResponse(
          additionalRateLimits: rows,
        ));

        expect(usage, isNotNull);
        expect(usage!.modelQuotas, hasLength(1));
        expect(usage.modelQuotas.single.model, 'gpt-5.3-codex-spark');
        expect(usage.modelQuotas.single.usedPercent, 35);
        expect(usage.modelQuotas.single.resetsAt, 1785012368);
        expect(usage.modelQuotas.single.windowLabel, 'weekly');
      }
    });

    test('live windows require bounded minute-aligned durations', () {
      for (final duration in <Object?>[
        null,
        -60,
        0,
        61,
        90.5,
        999999999,
        '18000',
      ]) {
        final response = _validCodexLiveResponse();
        (response['rate_limit'] as Map<String, dynamic>)['primary_window'] =
            _codexLiveWindow(durationSeconds: duration);
        expect(
          codexLiveUsage(response),
          isNull,
          reason: 'invalid duration $duration must reject the observation',
        );
      }
    });

    test('live windows require a positive parseable reset', () {
      for (final reset in <Object?>[
        null,
        0,
        -1,
        1785011368.5,
        'not-a-reset',
      ]) {
        final response = _validCodexLiveResponse();
        (response['rate_limit'] as Map<String, dynamic>)['primary_window'] =
            _codexLiveWindow(resetAt: reset);
        expect(
          codexLiveUsage(response),
          isNull,
          reason: 'invalid reset $reset must reject the observation',
        );
      }
    });

    test('live reset forms normalize before time-aware admission', () {
      const observedAt = 1782000000;
      const normalizedReset = 1782088200;
      final accepted = <Object>[
        '1782088200',
        '2026-06-22T00:30:00Z',
        1782088200000,
        1782088200000000,
        1782088200000000000,
      ];

      ProviderQuota quotaFor(CodexLiveUsage usage) => ProviderQuota(
            provider: 'codex',
            displayName: 'Codex',
            account: 'test',
            asOf: observedAt,
            windows: usage.windows,
            modelQuotas: usage.modelQuotas,
          );

      for (final rawReset in accepted) {
        final response = _validCodexLiveResponse();
        (response['rate_limit'] as Map<String, dynamic>)['primary_window'] =
            _codexLiveWindow(resetAt: rawReset);
        final usage = codexLiveUsage(response);

        expect(usage, isNotNull, reason: '$rawReset should parse');
        expect(usage!.windows.single.resetsAt, normalizedReset);
        expect(
          isTrustedQuotaEvidenceAt(quotaFor(usage), observedAt),
          isTrue,
          reason: '$rawReset should normalize to a current quota epoch',
        );
      }

      final durationLike = _validCodexLiveResponse();
      (durationLike['rate_limit'] as Map<String, dynamic>)['primary_window'] =
          _codexLiveWindow(resetAt: 604800);
      final parsedDurationLike = codexLiveUsage(durationLike);
      expect(parsedDurationLike, isNotNull);
      expect(parsedDurationLike!.windows.single.resetsAt, 604800);
      final durationQuota = quotaFor(parsedDurationLike);
      expect(isTrustedQuotaEvidenceAt(durationQuota, observedAt), isFalse);
      expect(
        unusableQuotaEvidenceDriftReason(
          durationQuota,
          observedAt: observedAt,
        ),
        contains('reset passed'),
      );
    });

    test('live allowed flags require booleans and must not agree', () {
      final malformed = <Map<String, Object?>>[
        {'allowed': 'true', 'limit_reached': false},
        {'allowed': true, 'limit_reached': 0},
        {'allowed': null, 'limit_reached': false},
        {'allowed': true, 'limit_reached': true},
        {'allowed': false, 'limit_reached': false},
      ];
      for (final flags in malformed) {
        final response = _validCodexLiveResponse();
        (response['rate_limit'] as Map<String, dynamic>)
          ..remove('allowed')
          ..remove('limit_reached')
          ..addAll(flags);
        expect(codexLiveUsage(response), isNull, reason: flags.toString());
      }

      final weeklyFullStillAdmitted = _validCodexLiveResponse(usedPercent: 100);
      (weeklyFullStillAdmitted['rate_limit'] as Map<String, dynamic>)
        ..['allowed'] = true
        ..['limit_reached'] = false;
      final full = codexLiveUsage(weeklyFullStillAdmitted);
      expect(full, isNotNull);
      expect(full!.windows.single.usedPercent, 100);

      final closedAdmission = _validCodexLiveResponse(usedPercent: 50);
      (closedAdmission['rate_limit'] as Map<String, dynamic>)
        ..['allowed'] = false
        ..['limit_reached'] = true;
      expect(codexLiveUsage(closedAdmission), isNotNull);

      final nearLimitAllowed = _validCodexLiveResponse(usedPercent: 99);
      expect(codexLiveUsage(nearLimitAllowed), isNotNull);
    });

    test('a reached spend control denies admission without adding credits', () {
      final blocked = _validCodexLiveResponse(usedPercent: 10);
      blocked['spend_control'] = {
        'reached': true,
        'individual_limit': {
          'source': 'workspace_spend_controls',
          'limit': '1000',
          'used': '36.8',
          'used_percent': 4,
        },
      };

      final usage = codexLiveUsage(blocked);
      expect(usage, isNotNull);
      expect(usage!.requestAdmission, RequestAdmission.denied);
      expect(usage.windows.single.usedPercent, 10);

      final scoped = _validCodexLiveResponse(
        usedPercent: 10,
        additionalRateLimits: [
          {
            'limit_name': 'GPT-5.3-Codex-Spark',
            'rate_limit': {
              'allowed': true,
              'limit_reached': false,
              'primary_window': _codexLiveWindow(usedPercent: 0),
            },
          },
        ],
      );
      scoped['spend_control'] = {'reached': true};
      final scopedUsage = codexLiveUsage(scoped);
      expect(scopedUsage, isNotNull);
      expect(scopedUsage!.modelQuotas.single.usedPercent, 0);
      expect(
        scopedUsage.modelQuotas.single.requestAdmission,
        RequestAdmission.denied,
      );

      final open = _validCodexLiveResponse(usedPercent: 10);
      open['spend_control'] = {
        'reached': false,
        'individual_limit': {'used_percent': 99, 'limit': '1000'},
      };
      final allowed = codexLiveUsage(open);
      expect(allowed, isNotNull);
      expect(allowed!.requestAdmission, RequestAdmission.allowed);
      expect(allowed.windows.single.usedPercent, 10);

      final absent = _validCodexLiveResponse(usedPercent: 10);
      absent['spend_control'] = null;
      expect(
        codexLiveUsage(absent)!.requestAdmission,
        RequestAdmission.allowed,
      );

      final malformed = _validCodexLiveResponse(usedPercent: 10);
      malformed['spend_control'] = {'reached': 'yes'};
      expect(codexLiveUsage(malformed), isNull);
    });

    test('a named rate-limit denial blocks admission without changing percent',
        () {
      const denialTypes = [
        'rate_limit_reached',
        'workspace_owner_credits_depleted',
        'workspace_member_credits_depleted',
        'workspace_owner_usage_limit_reached',
        'workspace_member_usage_limit_reached',
      ];
      for (final type in denialTypes) {
        final blocked = _validCodexLiveResponse(usedPercent: 10);
        blocked['rate_limit_reached_type'] = {'type': type};
        final usage = codexLiveUsage(blocked);
        expect(usage, isNotNull, reason: type);
        expect(usage!.requestAdmission, RequestAdmission.denied, reason: type);
        expect(usage.windows.single.usedPercent, 10, reason: type);
      }

      final scoped = _validCodexLiveResponse(
        usedPercent: 10,
        additionalRateLimits: [
          {
            'limit_name': 'GPT-5.3-Codex-Spark',
            'rate_limit': {
              'allowed': true,
              'limit_reached': false,
              'primary_window': _codexLiveWindow(usedPercent: 0),
            },
          },
        ],
      );
      scoped['rate_limit_reached_type'] = {
        'type': 'workspace_member_usage_limit_reached',
      };
      final scopedUsage = codexLiveUsage(scoped);
      expect(scopedUsage, isNotNull);
      expect(scopedUsage!.windows.single.usedPercent, 10);
      expect(scopedUsage.modelQuotas.single.usedPercent, 0);
      expect(
        scopedUsage.modelQuotas.single.requestAdmission,
        RequestAdmission.denied,
      );

      final unknown = _validCodexLiveResponse(usedPercent: 10);
      unknown['rate_limit_reached_type'] = {'type': 'unknown'};
      expect(
        codexLiveUsage(unknown)!.requestAdmission,
        RequestAdmission.allowed,
      );

      final absent = _validCodexLiveResponse(usedPercent: 10);
      absent['rate_limit_reached_type'] = null;
      expect(
        codexLiveUsage(absent)!.requestAdmission,
        RequestAdmission.allowed,
      );

      for (final raw in <Object?>[
        'rate_limit_reached',
        {'type': 'new_denial'},
        {'type': 1},
        <String, Object?>{},
        {'type': ' rate_limit_reached'},
      ]) {
        final malformed = _validCodexLiveResponse(usedPercent: 10);
        malformed['rate_limit_reached_type'] = raw;
        expect(codexLiveUsage(malformed), isNull, reason: '$raw');
      }
    });

    test('a Plus weekly-full live payload with open admission parses', () {
      final usage = codexLiveUsage({
        'plan_type': 'plus',
        'rate_limit': {
          'allowed': true,
          'limit_reached': false,
          'primary_window': {
            'used_percent': 100,
            'limit_window_seconds': 604800,
            'reset_after_seconds': 189091,
            'reset_at': 1787228892,
          },
          'secondary_window': null,
        },
        'code_review_rate_limit': null,
        'additional_rate_limits': null,
        'rate_limit_reset_credits': {'available_count': 0},
      });

      expect(usage, isNotNull);
      expect(usage!.windows, hasLength(1));
      expect(usage.windows.single.label, 'weekly');
      expect(usage.windows.single.usedPercent, 100);
      expect(usage.windows.single.resetsAt, 1787228892);
    });

    test('a scoped boolean contradiction rejects valid shared quota', () {
      final response = _validCodexLiveResponse(
        additionalRateLimits: [
          {
            'limit_name': 'GPT-5.3-Codex-Spark',
            'rate_limit': {
              'allowed': true,
              'limit_reached': true,
              'primary_window': _codexLiveWindow(usedPercent: 100),
            },
          },
        ],
      );

      expect(codexLiveUsage(response), isNull);
      expect(codexUsageWindows(response), isEmpty);
    });

    test('additional rate limits may be absent, null, or empty', () {
      expect(codexLiveUsage(_validCodexLiveResponse()), isNotNull);
      expect(
        codexLiveUsage(
          _validCodexLiveResponse(additionalRateLimits: null),
        ),
        isNotNull,
      );
      expect(
        codexLiveUsage(
          _validCodexLiveResponse(additionalRateLimits: const []),
        ),
        isNotNull,
      );
    });

    test('one malformed additional limit rejects the whole live response', () {
      final invalidRows = <Object?>[
        'not-a-list-container',
        [null],
        [42],
        [<String, Object?>{}],
        [
          {
            'limit_name': '',
            'rate_limit': _validCodexLiveResponse()['rate_limit'],
          },
        ],
        [
          {
            'limit_name': '   ',
            'rate_limit': _validCodexLiveResponse()['rate_limit'],
          },
        ],
        [
          {
            'limit_name': 53,
            'rate_limit': _validCodexLiveResponse()['rate_limit'],
          },
        ],
        [
          {
            'limit_name': 'bad\u0000name',
            'rate_limit': _validCodexLiveResponse()['rate_limit'],
          },
        ],
        [
          {
            'limit_name': List.filled(161, 'x').join(),
            'rate_limit': _validCodexLiveResponse()['rate_limit'],
          },
        ],
        [
          {
            'limit_name': 'GPT-5.3-Codex-Spark',
            'rate_limit': 'not-a-rate-limit',
          },
        ],
        [
          {
            'limit_name': 'GPT-5.3-Codex-Spark',
            'rate_limit': {
              'primary_window': _codexLiveWindow(durationSeconds: 61),
            },
          },
        ],
        [
          {
            'limit_name': 'GPT-5.3-Codex-Spark',
            'rate_limit': {
              'allowed': 'true',
              'primary_window': _codexLiveWindow(),
            },
          },
        ],
      ];
      for (final additional in invalidRows) {
        final response = _validCodexLiveResponse(
          additionalRateLimits: additional,
        );
        expect(
          codexLiveUsage(response),
          isNull,
          reason: 'malformed additional limit must be atomic: $additional',
        );
        expect(codexUsageWindows(response), isEmpty);
      }
    });

    test('reads the available redeemable reset-credit count', () {
      expect(
        codexResetCredits({
          'rate_limit_reset_credits': {'available_count': 2},
        }),
        2,
      );
      expect(
        codexResetCredits({
          'rate_limit_reset_credits': {'available_count': 0},
        }),
        0,
      );
    });

    test('reset credits are null when absent or malformed, not silently zero',
        () {
      expect(codexResetCredits(null), isNull);
      expect(codexResetCredits({}), isNull);
      expect(codexResetCredits({'rate_limit_reset_credits': null}), isNull);
      expect(
        codexResetCredits({'rate_limit_reset_credits': 'two'}),
        isNull,
      );
      expect(
        codexResetCredits({
          'rate_limit_reset_credits': {'available_count': -1},
        }),
        isNull,
      );
      expect(
        codexResetCredits({
          'rate_limit_reset_credits': {'available_count': 'lots'},
        }),
        isNull,
      );
      // A fractional count is rejected, not truncated, and an absurd count is
      // rejected rather than rendered as "1000000000 resets available".
      expect(
        codexResetCredits({
          'rate_limit_reset_credits': {'available_count': 2.9},
        }),
        isNull,
      );
      expect(
        codexResetCredits({
          'rate_limit_reset_credits': {'available_count': 1000000000},
        }),
        isNull,
      );
    });
  });

  group('claude', () {
    test('additive root blocks alongside a limits array do not reject the read',
        () {
      // The live /usage response ships many non-account root blocks next to the
      // authoritative `limits` array: usage-credit `spend`, `extra_usage`, and
      // per-model or rotating codenamed weekly windows. These carry quota-shaped
      // markers but are not account windows, so they must not fail the whole
      // read and drop the real 5h and weekly windows. Shape captured live.
      final data = <String, dynamic>{
        'five_hour': {'utilization': 4.0},
        'seven_day': {'utilization': 56.0},
        'seven_day_opus': null,
        'seven_day_sonnet': {'utilization': 12.0},
        'tangelo': {'is_active': true},
        'nimbus_quill': {'group': 'weekly'},
        'extra_usage': {'utilization': null, 'is_enabled': false},
        'spend': {'percent': 0, 'severity': 'normal', 'enabled': false},
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'percent': 4,
            'resets_at': '2026-07-21T18:20:00Z',
            'scope': null,
            'is_active': false,
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': 56,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': null,
            'is_active': false,
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 83,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': {
              'model': {'id': null, 'display_name': 'Fable'},
              'surface': null,
            },
            'is_active': true,
          },
        ],
      };

      final w = claudeWindows(data);
      final models = claudeModelQuotas(data);
      expect(w.map((e) => e.label), ['5h', 'weekly']);
      expect(w.firstWhere((e) => e.label == '5h').usedPercent, 4);
      expect(w.firstWhere((e) => e.label == 'weekly').usedPercent, 56);
      expect(models.map((m) => m.model), containsAll(['Fable', 'Sonnet']));
      expect(models.firstWhere((m) => m.model == 'Fable').usedPercent, 83);
      expect(models.firstWhere((m) => m.model == 'Sonnet').usedPercent, 12);
      expect(claudeUsageDetails(data), isEmpty);
    });

    test('claudeUsageDetails reports extra-usage credits without routing them',
        () {
      expect(
        claudeUsageDetails({
          'extra_usage': {'utilization': 12.4, 'is_enabled': true},
          'spend': {'percent': 3, 'severity': 'normal', 'enabled': true},
        }),
        [
          'Extra usage 12.4% of credits',
          'Usage credits 3%',
        ],
      );
      expect(
        claudeUsageDetails({
          'extra_usage': {'utilization': null, 'is_enabled': false},
          'spend': {'percent': 0, 'enabled': false},
        }),
        isEmpty,
      );
    });

    test('prefers canonical limits and normalizes scoped families', () {
      final data = <String, dynamic>{
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'percent': 45,
            'resets_at': '2026-07-18T17:00:00Z',
            'scope': null,
            'is_active': true,
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': 17,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': null,
            // Live responses mark weekly rows inactive even though `/usage`
            // displays and enforces them.
            'is_active': false,
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 26,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': {
              'model': {'id': null, 'display_name': 'Claude Fable 5'},
              'surface': null,
            },
            'is_active': false,
          },
          {
            'kind': 'session',
            'group': 'session',
            'percent': 99,
            'resets_at': '2026-07-18T18:00:00Z',
            'scope': null,
            'is_active': true,
          },
        ],
        // Canonical rows win over duplicate legacy buckets.
        'five_hour': {'utilization': 1},
        'seven_day': {'utilization': 2},
      };
      final w = claudeWindows(data);
      final models = claudeModelQuotas(data);

      expect(w.map((e) => e.label), ['5h', 'weekly']);
      expect(w.map((e) => e.usedPercent), [99, 17]);
      expect(w.every((e) => e.resetsAt != null), isTrue);
      expect(models.map((e) => e.model), ['Fable']);
      expect(models.single.usedPercent, 26);
      expect(models.single.resetsAt, isNotNull);
      expect(models.single.windowLabel, 'weekly');
    });

    test('duplicate canonical rows choose the tightest independent of order',
        () {
      Map<String, dynamic> response(List<Map<String, dynamic>> rows) => {
            'limits': rows,
          };
      Map<String, dynamic> shared(num percent, String reset) => {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': percent,
            'resets_at': reset,
          };
      Map<String, dynamic> scoped(num percent, String reset) => {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'scope': {
              'model': {'display_name': 'Claude Fable 5'},
            },
            'percent': percent,
            'resets_at': reset,
          };
      final weekly = <String, dynamic>{
        'kind': 'weekly_all',
        'group': 'weekly',
        'scope': null,
        'percent': 10,
        'resets_at': '2026-07-24T09:00:00Z',
      };

      final lowShared = shared(20, '2026-07-18T17:00:00Z');
      final highShared = shared(80, '2026-07-18T18:00:00Z');
      final earlyScoped = scoped(40, '2026-07-24T08:00:00Z');
      final lateScoped = scoped(40, '2026-07-24T09:00:00Z');
      for (final rows in [
        [lowShared, highShared, weekly, earlyScoped, lateScoped],
        [lateScoped, earlyScoped, weekly, highShared, lowShared],
      ]) {
        final data = response(rows);
        final window =
            claudeWindows(data).singleWhere((item) => item.label == '5h');
        final model = claudeModelQuotas(data).single;
        expect(window.usedPercent, 80);
        expect(window.resetsAt, parseIsoToEpoch('2026-07-18T18:00:00Z'));
        expect(model.usedPercent, 40);
        expect(model.resetsAt, parseIsoToEpoch('2026-07-24T09:00:00Z'));
      }
    });

    test('current Claude generations supersede expired duplicates in any order',
        () {
      const now = 1782000000;
      final expiredReset = DateTime.fromMillisecondsSinceEpoch(
        (now - 1) * 1000,
        isUtc: true,
      ).toIso8601String();
      final currentReset = DateTime.fromMillisecondsSinceEpoch(
        (now + 604800) * 1000,
        isUtc: true,
      ).toIso8601String();
      Map<String, dynamic> shared(num percent, String reset) => {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': percent,
            'resets_at': reset,
          };
      Map<String, dynamic> scoped(num percent, String reset) => {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'scope': {
              'model': {'display_name': 'Claude Fable 5'},
            },
            'percent': percent,
            'resets_at': reset,
          };
      final expiredShared = shared(95, expiredReset);
      final currentShared = shared(25, currentReset);
      final expiredScoped = scoped(90, expiredReset);
      final currentScoped = scoped(30, currentReset);
      final session = <String, dynamic>{
        'kind': 'session',
        'group': 'session',
        'scope': null,
        'percent': 10,
        'resets_at': currentReset,
      };

      for (final rows in [
        [session, expiredShared, currentShared, expiredScoped, currentScoped],
        [currentScoped, expiredScoped, currentShared, expiredShared, session],
      ]) {
        final data = <String, dynamic>{'limits': rows};
        final window = claudeWindows(data, observedAt: now)
            .singleWhere((item) => item.label == 'weekly');
        final model = claudeModelQuotas(data, observedAt: now).single;
        expect(window.usedPercent, 25);
        expect(window.resetsAt, now + 604800);
        expect(model.usedPercent, 30);
        expect(model.resetsAt, now + 604800);
      }
    });

    test('an expired Claude generation remains fail-closed without a successor',
        () {
      const now = 1782000000;
      final expiredReset = DateTime.fromMillisecondsSinceEpoch(
        (now - 1) * 1000,
        isUtc: true,
      ).toIso8601String();
      final windows = claudeWindows({
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': 10,
            'resets_at': DateTime.fromMillisecondsSinceEpoch(
              (now + 3600) * 1000,
              isUtc: true,
            ).toIso8601String(),
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': 70,
            'resets_at': expiredReset,
          },
        ],
      }, observedAt: now);
      final quota = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'test',
        asOf: now,
        windows: windows,
      );

      final weekly = windows.singleWhere((window) => window.label == 'weekly');
      expect(weekly.usedPercent, 70);
      expect(weekly.resetsAt, now - 1);
      expect(isTrustedQuotaEvidenceAt(quota, now), isFalse);
    });

    test('one malformed canonical row rejects every sibling and legacy field',
        () {
      final data = <String, dynamic>{
        'limits': [
          'not a row',
          {
            'kind': 'session',
            'group': 'session',
            'percent': '88',
            'scope': null,
            'is_active': false,
          },
          {
            'kind': 'session',
            'group': 'weekly',
            'percent': 44,
            'scope': null,
            'is_active': true,
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': 101,
            'scope': null,
            'is_active': true,
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 20,
            'scope': null,
            'is_active': true,
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': 31,
            'resets_at': null,
            'scope': null,
            'is_active': true,
          },
        ],
        'five_hour': {'utilization': 5},
      };
      expect(claudeLiveUsage(data), isNull);
      expect(claudeWindows(data), isEmpty);
      expect(claudeModelQuotas(data), isEmpty);
    });

    test('merges scoped-only canonical data with legacy primary windows', () {
      final data = <String, dynamic>{
        'limits': [
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 26,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': {
              'model': {'id': null, 'display_name': 'Fable'},
              'surface': null,
            },
            'is_active': false,
          },
        ],
        'five_hour': {'utilization': 45},
        'seven_day': {'utilization': 17},
      };
      final w = claudeWindows(data);
      final models = claudeModelQuotas(data);

      expect(w.map((e) => e.label), ['5h', 'weekly']);
      expect(w.map((e) => e.usedPercent), [45, 17]);
      expect(models.map((e) => e.model), ['Fable']);
      expect(models.single.usedPercent, 26);
    });

    test('unusable legacy blocks next to a complete limits array are ignored',
        () {
      final data = <String, dynamic>{
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'percent': 9,
            'resets_at': '2030-01-01T00:00:00Z',
            'scope': null,
            'is_active': true,
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': 100,
            'resets_at': '2030-01-02T00:00:00Z',
            'scope': null,
            'is_active': true,
          },
        ],
        'five_hour': {'utilization': null, 'is_active': true},
        'seven_day': {'resets_at': 'not-a-date'},
        'seven_day_opus': {'utilization': 'bad'},
      };
      final usage = claudeLiveUsage(data);
      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['5h', 'weekly']);
      expect(usage.windows.map((window) => window.usedPercent), [9, 100]);
    });

    test('a session row may omit resets_at without dropping live weekly', () {
      final data = <String, dynamic>{
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'percent': 0,
            'resets_at': null,
            'scope': null,
            'is_active': false,
            'severity': 'none',
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': 100,
            'resets_at': '2026-09-11T08:59:59.753997+00:00',
            'scope': null,
            'is_active': true,
            'severity': 'exhausted',
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 100,
            'resets_at': '2026-09-11T08:59:59.754223+00:00',
            'scope': {
              'model': {'id': null, 'display_name': 'Fable'},
              'surface': null,
            },
            'is_active': false,
            'severity': 'exhausted',
          },
        ],
        'five_hour': {
          'utilization': 0.0,
          'resets_at': null,
        },
        'seven_day': {
          'utilization': 100.0,
          'resets_at': '2026-09-11T08:59:59.753997+00:00',
        },
        'seven_day_opus': null,
      };
      final usage = claudeLiveUsage(data);
      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['5h', 'weekly']);
      expect(usage.windows.map((window) => window.usedPercent), [0, 100]);
      expect(usage.windows.first.resetsAt, isNull);
      expect(usage.windows.last.resetsAt, isNotNull);
      expect(usage.modelQuotas.single.model, 'Fable');
      expect(usage.modelQuotas.single.usedPercent, 100);
    });

    test('an explicit null five_hour keeps weekly and Fable and omits 5h', () {
      // Live usage can set five_hour to JSON null while limits still carry the
      // shared weekly pool and a scoped Fable row. That is absence. Do not
      // invent a 5h bar. Sanitized from a 2026-12-17 metadata read.
      final data = <String, dynamic>{
        'five_hour': null,
        'seven_day': {
          'utilization': 100.0,
          'resets_at': '2026-12-18T09:00:00+00:00',
        },
        'seven_day_opus': null,
        'seven_day_sonnet': null,
        'seven_day_cowork': null,
        'extra_usage': {'is_enabled': false, 'utilization': null},
        'weekly_scoped_shares': [
          {
            'limit_index': 1,
            'used_percent_of_weekly': 32,
            'allowance_percent_of_weekly': 50,
          },
        ],
        'limits': [
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': 100,
            'resets_at': '2026-12-18T09:00:00+00:00',
            'scope': null,
            'is_active': true,
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 64,
            'resets_at': '2026-12-18T09:00:00+00:00',
            'scope': {
              'model': {'id': null, 'display_name': 'Fable'},
              'surface': null,
            },
            'is_active': false,
          },
        ],
      };
      final usage = claudeLiveUsage(data);
      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['weekly']);
      expect(usage.windows.single.usedPercent, 100);
      expect(usage.windows.single.resetsAt, isNotNull);
      expect(usage.modelQuotas.single.model, 'Fable');
      expect(usage.modelQuotas.single.usedPercent, 64);
      expect(usage.modelQuotas.single.windowLabel, 'weekly');
    });

    test('legacy seven_day with an explicit null five_hour is weekly only', () {
      final usage = claudeLiveUsage({
        'five_hour': null,
        'seven_day': {
          'utilization': 40,
          'resets_at': '2026-12-18T09:00:00Z',
        },
      });
      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['weekly']);
      expect(usage.windows.single.usedPercent, 40);
      expect(usage.modelQuotas, isEmpty);
    });

    test('a missing five_hour key still rejects a weekly-only body', () {
      expect(
        claudeLiveUsage({
          'limits': [
            {
              'kind': 'weekly_all',
              'group': 'weekly',
              'percent': 100,
              'resets_at': '2026-12-18T09:00:00Z',
              'scope': null,
              'is_active': true,
            },
          ],
          'seven_day': {
            'utilization': 100,
            'resets_at': '2026-12-18T09:00:00Z',
          },
        }),
        isNull,
      );
    });

    test('a null five_hour without a weekly pool is still rejected', () {
      expect(
        claudeLiveUsage({
          'five_hour': null,
          'limits': [
            {
              'kind': 'weekly_scoped',
              'group': 'weekly',
              'percent': 64,
              'resets_at': '2026-12-18T09:00:00Z',
              'scope': {
                'model': {'display_name': 'Fable'},
              },
              'is_active': false,
            },
          ],
        }),
        isNull,
      );
    });

    test('a non-null unusable five_hour does not count as an absent session',
        () {
      expect(
        claudeLiveUsage({
          'five_hour': {'utilization': null},
          'limits': [
            {
              'kind': 'weekly_all',
              'group': 'weekly',
              'percent': 10,
              'resets_at': '2026-12-18T09:00:00Z',
              'scope': null,
            },
          ],
        }),
        isNull,
      );
    });

    test('malformed known legacy blocks still fail without a limits array', () {
      expect(
        claudeLiveUsage({
          'five_hour': {'utilization': 18},
          'seven_day': {'utilization': 23, 'resets_at': 'not-a-date'},
        }),
        isNull,
      );
    });

    test('malformed canonical rows cannot be backfilled from legacy fields',
        () {
      final data = <String, dynamic>{
        'limits': [
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'percent': '17',
            'scope': null,
            'is_active': true,
          },
          {
            'kind': 'session',
            'group': 'session',
            'percent': 45,
            'resets_at': 'not-a-date',
            'scope': null,
            'is_active': true,
          },
        ],
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
      };

      expect(claudeLiveUsage(data), isNull);
      expect(claudeWindows(data), isEmpty);
      expect(claudeModelQuotas(data), isEmpty);
    });

    test('parses utilization blocks and iso reset', () {
      final w = claudeWindows({
        'five_hour': {'utilization': 18.0, 'resets_at': '2026-06-21T17:00:00Z'},
        'seven_day': {'utilization': 23.0, 'resets_at': null},
        'seven_day_opus': {'utilization': 0.0},
      });
      expect(w.map((e) => e.label), ['5h', 'weekly']);
      expect(w[0].usedPercent, 18.0);
      expect(w[0].resetsAt, isNotNull);
      expect(w[1].resetsAt, isNull);
    });

    test('keeps a legacy Opus cap as model quota', () {
      final models = claudeModelQuotas({
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
        'seven_day_opus': {
          'utilization': 12,
          'resets_at': '2026-06-21T17:00:00Z',
        },
      });

      expect(models.map((e) => e.model), ['Opus']);
      expect(models.single.usedPercent, 12);
      expect(models.single.resetsAt, isNotNull);
      expect(models.single.windowLabel, 'weekly');
    });

    test('legacy Sonnet and Routines blocks stay model quotas', () {
      final usage = claudeLiveUsage({
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
        'seven_day_sonnet': {'utilization': 40},
        'seven_day_cowork': {'utilization': 5},
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['5h', 'weekly']);
      expect(usage.windows.map((window) => window.usedPercent), [18, 23]);
      expect(usage.modelQuotas.map((quota) => quota.model),
          ['Sonnet', 'Routines']);
      expect(
        usage.modelQuotas
            .firstWhere((quota) => quota.model == 'Sonnet')
            .usedPercent,
        40,
      );
      expect(
        usage.modelQuotas
            .firstWhere((quota) => quota.model == 'Routines')
            .usedPercent,
        5,
      );
    });

    test('routines aliases share one model quota and keep the weekly bar', () {
      final usage = claudeLiveUsage({
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
        'seven_day_routines': {'utilization': 40},
        'seven_day_cowork': {'utilization': 90},
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.usedPercent), [18, 23]);
      expect(usage.modelQuotas.map((quota) => quota.model), ['Routines']);
      expect(usage.modelQuotas.single.usedPercent, 90);
      expect(usage.modelQuotas.single.windowLabel, 'weekly');
    });

    test('a routines alias beside canonical limits stays a model quota', () {
      final usage = claudeLiveUsage({
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': 10,
            'resets_at': '2026-07-18T17:00:00Z',
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': 20,
            'resets_at': '2026-07-24T09:00:00Z',
          },
        ],
        'seven_day_claude_routines': {'utilization': 100},
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.usedPercent), [10, 20]);
      expect(usage.modelQuotas.single.model, 'Routines');
      expect(usage.modelQuotas.single.usedPercent, 100);
    });

    test('a generic routines utilization is the same lane', () {
      final usage = claudeLiveUsage({
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
        'routine': {'utilization': 15},
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.usedPercent), [18, 23]);
      expect(usage.modelQuotas.single.model, 'Routines');
      expect(usage.modelQuotas.single.usedPercent, 15);
    });

    test('an unrelated routines object does not reject shared windows', () {
      final usage = claudeLiveUsage({
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
        'routine': {'title': 'morning'},
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.usedPercent), [18, 23]);
      expect(usage.modelQuotas, isEmpty);
    });

    test('oauth apps usage does not replace or reject shared windows', () {
      final usage = claudeLiveUsage({
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
        'seven_day_oauth_apps': {'utilization': 100},
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.usedPercent), [18, 23]);
      expect(usage.modelQuotas, isEmpty);
    });

    test('a malformed routines alias rejects the legacy read', () {
      expect(
        claudeLiveUsage({
          'five_hour': {'utilization': 18},
          'seven_day': {'utilization': 23},
          'seven_day_routines': {'utilization': 'nope'},
        }),
        isNull,
      );
    });

    test('a malformed legacy Sonnet block rejects the legacy read', () {
      expect(
        claudeLiveUsage({
          'five_hour': {'utilization': 18},
          'seven_day': {'utilization': 23},
          'seven_day_sonnet': {'utilization': 'nope'},
        }),
        isNull,
      );
    });

    test('a surface name scopes a weekly row when model is absent', () {
      final usage = claudeLiveUsage({
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': 10,
            'resets_at': '2026-07-18T17:00:00Z',
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': 20,
            'resets_at': '2026-07-24T09:00:00Z',
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 30,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': {
              'surface': {'display_name': 'Claude Sonnet 4.6'},
            },
          },
        ],
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['5h', 'weekly']);
      expect(usage.modelQuotas.single.model, 'Sonnet');
      expect(usage.modelQuotas.single.usedPercent, 30);
    });

    test('an unusable model scope does not fall through to surface', () {
      final usage = claudeLiveUsage({
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': 10,
            'resets_at': '2026-07-18T17:00:00Z',
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': 20,
            'resets_at': '2026-07-24T09:00:00Z',
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 30,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': {
              'model': {'display_name': 'Fable\u0000hidden'},
              'surface': {'display_name': 'Opus'},
            },
          },
        ],
      });

      expect(usage, isNull);
    });

    test('an explicit null legacy Opus block means no optional scoped pool',
        () {
      final usage = claudeLiveUsage({
        'five_hour': {'utilization': 18},
        'seven_day': {'utilization': 23},
        'seven_day_opus': null,
      });

      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['5h', 'weekly']);
      expect(usage.modelQuotas, isEmpty);
    });

    test('a short-window row cannot survive a missing binding weekly row', () {
      final data = <String, dynamic>{
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': 45,
            'resets_at': '2026-07-18T17:00:00Z',
          },
        ],
      };

      expect(claudeLiveUsage(data), isNull);
      expect(claudeWindows(data), isEmpty);
      expect(claudeModelQuotas(data), isEmpty);
    });

    test('a short-window row cannot survive a malformed binding weekly row',
        () {
      final session = <String, dynamic>{
        'kind': 'session',
        'group': 'session',
        'scope': null,
        'percent': 45,
        'resets_at': '2026-07-18T17:00:00Z',
      };
      final malformedWeeklyRows = <Map<String, dynamic>>[
        {
          'kind': 'weekly_all',
          'group': 'weekly',
          'scope': null,
          'percent': '17',
          'resets_at': '2026-07-24T09:00:00Z',
        },
        {
          'kind': 'weekly_all',
          'group': 'weekly',
          'scope': null,
          'percent': 101,
          'resets_at': '2026-07-24T09:00:00Z',
        },
        {
          'kind': 'weekly_all',
          'group': 'weekly',
          'scope': null,
          'percent': 17,
          'resets_at': null,
        },
        {
          'kind': 'weekly_all',
          'group': 'weekly',
          'scope': null,
          'percent': 17,
          'resets_at': '2026-07-24T09:00:00',
        },
        {
          'kind': 'weekly_all',
          'group': 'session',
          'scope': null,
          'percent': 17,
          'resets_at': '2026-07-24T09:00:00Z',
        },
        {
          'kind': 'weekly_all',
          'group': 'weekly',
          'scope': {'model': null},
          'percent': 17,
          'resets_at': '2026-07-24T09:00:00Z',
        },
      ];

      for (final malformed in malformedWeeklyRows) {
        final data = <String, dynamic>{
          'limits': [session, malformed],
        };
        expect(claudeLiveUsage(data), isNull, reason: malformed.toString());
        expect(claudeWindows(data), isEmpty);
      }
    });

    test('a scoped row cannot survive a missing shared session row', () {
      final data = <String, dynamic>{
        'limits': [
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': 17,
            'resets_at': '2026-07-24T09:00:00Z',
          },
          {
            'kind': 'weekly_scoped',
            'group': 'weekly',
            'percent': 26,
            'resets_at': '2026-07-24T09:00:00Z',
            'scope': {
              'model': {'display_name': 'Fable'},
            },
          },
        ],
      };

      expect(claudeLiveUsage(data), isNull);
      expect(claudeModelQuotas(data), isEmpty);
    });

    test('one malformed recognized scoped row rejects valid Fable siblings',
        () {
      Map<String, dynamic> response(Object malformed) => {
            'limits': [
              {
                'kind': 'session',
                'group': 'session',
                'scope': null,
                'percent': 45,
                'resets_at': '2026-07-18T17:00:00Z',
              },
              {
                'kind': 'weekly_all',
                'group': 'weekly',
                'scope': null,
                'percent': 17,
                'resets_at': '2026-07-24T09:00:00Z',
              },
              {
                'kind': 'weekly_scoped',
                'group': 'weekly',
                'percent': 26,
                'resets_at': '2026-07-24T09:00:00Z',
                'scope': {
                  'model': {'display_name': 'Fable'},
                },
              },
              malformed,
            ],
          };

      final malformedRows = <Object>[
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': '27',
          'resets_at': '2026-07-24T09:00:00Z',
          'scope': {
            'model': {'display_name': 'Fable'},
          },
        },
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': 27,
          'resets_at': 'not-a-date',
          'scope': {
            'model': {'display_name': 'Fable'},
          },
        },
        {
          'kind': 'weekly_scoped',
          'group': 'session',
          'percent': 27,
          'resets_at': '2026-07-24T09:00:00Z',
          'scope': {
            'model': {'display_name': 'Fable'},
          },
        },
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': 27,
          'resets_at': '2026-07-24T09:00:00Z',
          'scope': null,
        },
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': 27,
          'resets_at': '2026-07-24T09:00:00Z',
          'scope': {
            'model': {'display_name': 'Fable'},
          },
          'is_active': 'false',
        },
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': 27,
          'resets_at': '2026-07-24T09:00:00Z',
          'scope': {
            'model': {'display_name': 'Fable\u0000hidden'},
          },
        },
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': 27,
          'resets_at': '2026-07-24T09:00:00Z',
          'scope': {
            'model': {'display_name': List.filled(161, 'x').join()},
          },
        },
        {
          'kind': 'weekly_scoped',
          'group': 'weekly',
          'percent': '60',
          'resets_at': '2026-07-24T09:00:00Z',
          'scope': {
            'model': {'display_name': 'Opus'},
          },
        },
      ];
      for (final malformed in malformedRows) {
        final data = response(malformed);
        expect(claudeLiveUsage(data), isNull, reason: malformed.toString());
        expect(claudeWindows(data), isEmpty);
        expect(claudeModelQuotas(data), isEmpty);
      }
    });

    test('present malformed legacy blocks do not drop a complete limits body',
        () {
      final canonical = <String, dynamic>{
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': 45,
            'resets_at': '2026-07-18T17:00:00Z',
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': 17,
            'resets_at': '2026-07-24T09:00:00Z',
          },
        ],
      };
      final malformed = <String, Object?>{
        'five_hour': {'utilization': '45'},
        'seven_day': {'utilization': 17, 'resets_at': 'not-a-date'},
        'seven_day_opus': {'utilization': 26, 'resets_at': false},
      };
      for (final entry in malformed.entries) {
        final data = <String, dynamic>{...canonical, entry.key: entry.value};
        final usage = claudeLiveUsage(data);
        expect(usage, isNotNull, reason: entry.key);
        expect(
          usage!.windows.map((window) => window.label),
          ['5h', 'weekly'],
        );
      }
    });

    test('unknown additive fields do not invalidate complete known evidence',
        () {
      final data = <String, dynamic>{
        'future_root_metadata': {'version': 2},
        'limits': [
          {
            'kind': 'session',
            'group': 'session',
            'scope': null,
            'percent': 45,
            'resets_at': '2026-07-18T17:00:00Z',
          },
          {
            'kind': 'weekly_all',
            'group': 'weekly',
            'scope': null,
            'percent': 17,
            'resets_at': '2026-07-24T09:00:00Z',
          },
          {
            'kind': 'future_advisory',
            'opaque': true,
          },
        ],
      };

      final usage = claudeLiveUsage(data);
      expect(usage, isNotNull);
      expect(usage!.windows.map((window) => window.label), ['5h', 'weekly']);
      expect(usage.modelQuotas, isEmpty);
    });

    test('unknown canonical quota rows reject the whole observation', () {
      Map<String, dynamic> responseWith(Map<String, Object?> unknown) => {
            'limits': [
              {
                'kind': 'session',
                'group': 'session',
                'scope': null,
                'percent': 45,
                'resets_at': '2026-07-18T17:00:00Z',
              },
              {
                'kind': 'weekly_all',
                'group': 'weekly',
                'scope': null,
                'percent': 17,
                'resets_at': '2026-07-24T09:00:00Z',
              },
              unknown,
            ],
          };

      final complete = responseWith({
        'kind': 'monthly_all',
        'group': 'monthly',
        'scope': null,
        'percent': 100,
        'resets_at': '2026-08-01T00:00:00Z',
      });
      expect(claudeLiveUsage(complete), isNull);
      expect(claudeWindows(complete), isEmpty);
      expect(claudeModelQuotas(complete), isEmpty);

      for (final partial in <Map<String, Object?>>[
        {'kind': 'future_pool', 'percent': 25},
        {'kind': 'future_pool', 'resets_at': '2026-08-01T00:00:00Z'},
      ]) {
        expect(
          claudeLiveUsage(responseWith(partial)),
          isNull,
          reason: 'partial unknown quota row must fail closed: $partial',
        );
      }
    });

    test('unknown root quota blocks reject the whole observation', () {
      final data = <String, dynamic>{
        'five_hour': {
          'utilization': 45,
          'resets_at': '2026-07-18T17:00:00Z',
        },
        'seven_day': {
          'utilization': 17,
          'resets_at': '2026-07-24T09:00:00Z',
        },
        'monthly_all': {
          'utilization': 100,
          'resets_at': '2026-08-01T00:00:00Z',
        },
      };

      expect(claudeLiveUsage(data), isNull);
      expect(claudeWindows(data), isEmpty);
      expect(claudeModelQuotas(data), isEmpty);
    });

    test('rejects out-of-range legacy utilization instead of clamping it', () {
      final windows = claudeWindows({
        'five_hour': {'utilization': -1},
        'seven_day': {'utilization': 101},
      });
      final models = claudeModelQuotas({
        'seven_day_opus': {'utilization': 250},
      });

      expect(windows, isEmpty);
      expect(models, isEmpty);
    });

    test('skips blocks without utilization', () {
      expect(claudeWindows({'five_hour': <String, Object?>{}}), isEmpty);
      expect(claudeWindows({'seven_day': 'nope'}), isEmpty);
    });

    test('reads a Claude desktop history sample as the seven-day pool', () {
      const now = 1_700_000_000;
      final usage = claudeDesktopPlanUsageHistory(
        {
          'version': 2,
          'samples': [
            {
              't': (now - 3600) * 1000,
              'org': 'org-old',
              'u': {'sd': 40, 'fh': 5},
            },
            {
              't': (now - 60) * 1000,
              'org': 'Org-A',
              'u': {
                'sd': 100,
                'so': 0,
                'sn': 12,
                'cw': 3,
                'oa': 80,
                'xu': 12.5,
              },
            },
          ],
        },
        observedAt: now,
        organizationId: 'org-a',
      );

      expect(usage, isNotNull);
      expect(usage!.observedAt, now - 60);
      expect(usage.windows.map((window) => window.label), ['weekly']);
      expect(usage.windows.single.usedPercent, 100);
      expect(usage.windows.single.resetsAt, isNull);
      expect(
        usage.modelQuotas.map((quota) => quota.model),
        ['Opus', 'Sonnet', 'Routines'],
      );
      expect(usage.modelQuotas[1].usedPercent, 12);
      expect(usage.details, [
        'Claude desktop usage history',
        'Extra usage 12.5% of credits',
      ]);
    });

    test('keeps a desktop history session percent ahead of the week', () {
      const now = 1_700_000_000;
      final usage = claudeDesktopPlanUsageHistory(
        {
          'version': 1,
          'samples': [
            {'t': (now - 30) * 1000, 'fh': 15, 'sd': 40},
          ],
        },
        observedAt: now,
      );

      expect(usage!.windows.map((window) => window.label), ['5h', 'weekly']);
      expect(usage.windows.first.usedPercent, 15);
      expect(usage.windows.last.usedPercent, 40);
    });

    test('rejects desktop history that is not this account or too old', () {
      const now = 1_700_000_000;
      expect(
        claudeDesktopPlanUsageHistory(
          {
            'version': 2,
            'samples': [
              {
                't': (now - 60) * 1000,
                'org': 'other-org',
                'u': {'sd': 100},
              },
            ],
          },
          observedAt: now,
          organizationId: 'org-a',
        ),
        isNull,
      );
      expect(
        claudeDesktopPlanUsageHistory(
          {
            'version': 2,
            'samples': [
              {
                't': (now - 60) * 1000,
                'org': 'one',
                'u': {'sd': 10},
              },
              {
                't': (now - 30) * 1000,
                'org': 'two',
                'u': {'sd': 20},
              },
            ],
          },
          observedAt: now,
        ),
        isNull,
      );
      expect(
        claudeDesktopPlanUsageHistory(
          {
            'version': 2,
            'samples': [
              {
                't': (now - 60) * 1000,
                'org': 'org-a',
                'u': {'sd': 100, 'om': 50},
              },
            ],
          },
          observedAt: now,
          organizationId: 'org-a',
        ),
        isNull,
      );
      expect(
        claudeDesktopPlanUsageHistory(
          {
            'version': 2,
            'samples': [
              {
                't': (now - claudeDesktopPlanUsageMaxAgeSeconds - 10) * 1000,
                'u': {'sd': 100},
              },
            ],
          },
          observedAt: now,
        ),
        isNull,
      );
    });

    test('steps a Claude weekly reset forward on its seven-day grid', () {
      const anchor = 1793350799;
      const observed = 1797421016;
      expect(
        claudeProjectedWeeklyReset(
          anchorResetsAt: anchor,
          observedAt: observed,
        ),
        anchor + 7 * claudeWeeklyResetPeriodSeconds,
      );
      expect(
        claudeProjectedWeeklyReset(
          anchorResetsAt: anchor,
          observedAt: anchor - 10,
        ),
        anchor,
      );
      expect(
        claudeProjectedWeeklyReset(
          anchorResetsAt: anchor,
          observedAt: anchor,
        ),
        anchor + claudeWeeklyResetPeriodSeconds,
      );
      expect(
        claudeProjectedWeeklyReset(anchorResetsAt: null, observedAt: observed),
        isNull,
      );
      expect(
        claudeProjectedWeeklyReset(anchorResetsAt: anchor, observedAt: 0),
        isNull,
      );
    });

    test('parseIsoToEpoch handles bad input', () {
      expect(parseIsoToEpoch(null), isNull);
      expect(parseIsoToEpoch(123), isNull);
      expect(parseIsoToEpoch('not-a-date'), isNull);
      expect(parseIsoToEpoch('2026-01-01T00:00:00Z'), isPositive);
    });
  });

  group('antigravity', () {
    const now = 1782000000;

    Map<String, dynamic> quotaSummary({
      double geminiWeekly = 1,
      double geminiFiveHour = 1,
      double otherWeekly = 1,
      double otherFiveHour = 1,
      int? geminiWeeklyReset,
      int? geminiFiveHourReset,
      int? otherWeeklyReset,
      int? otherFiveHourReset,
    }) =>
        {
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'bucketId': 'gemini-weekly',
                  'displayName': 'Weekly Limit Remaining',
                  'window': 'weekly',
                  'remainingFraction': geminiWeekly,
                  'resetTime': geminiWeeklyReset ?? now + 5 * 86400,
                },
                {
                  'bucketId': 'gemini-5h',
                  'displayName': 'Five Hour Limit Remaining',
                  'window': '5h',
                  'remainingFraction': geminiFiveHour,
                  'resetTime': geminiFiveHourReset ?? now + 3600,
                },
              ],
            },
            {
              'displayName': 'Claude and GPT models',
              'buckets': [
                {
                  'bucketId': '3p-weekly',
                  'displayName': 'Weekly Limit Remaining',
                  'window': 'weekly',
                  'remainingFraction': otherWeekly,
                  'resetTime': otherWeeklyReset ?? now + 6 * 86400,
                },
                {
                  'bucketId': '3p-5h',
                  'displayName': 'Five Hour Limit Remaining',
                  'window': '5h',
                  'remainingFraction': otherFiveHour,
                  'resetTime': otherFiveHourReset ?? now + 7200,
                },
              ],
            },
          ],
        };

    test('quota summary surfaces the tightest 5h and weekly buckets', () {
      final windows = antigravityQuotaSummaryWindows(
        quotaSummary(geminiWeekly: 0.72, geminiFiveHour: 0.44),
      );
      expect(windows, isNotNull);
      expect(windows!.map((w) => w.label), ['5h', 'weekly']);
      expect(windows.first.usedPercent, closeTo(56, 0.01));
      expect(windows.first.resetsAt, now + 3600);
      expect(windows.last.usedPercent, closeTo(28, 0.01));
      expect(windows.last.resetsAt, now + 5 * 86400);
    });

    test('quota summary prefers the more-used sibling pool', () {
      final windows = antigravityQuotaSummaryWindows(
        quotaSummary(
          geminiWeekly: 0.9,
          geminiFiveHour: 0.8,
          otherWeekly: 0.2,
          otherFiveHour: 0.1,
        ),
      );
      expect(windows, isNotNull);
      expect(windows!.first.usedPercent, closeTo(90, 0.01));
      expect(windows.last.usedPercent, closeTo(80, 0.01));
    });

    test('gemini-5h without a window field is still the five-hour bar', () {
      final windows = antigravityQuotaSummaryWindows({
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini-5h',
                'displayName': 'Five hour',
                'remainingFraction': 0.5,
                'resetTime': now + 3600,
              },
            ],
          },
        ],
      }, now: now);
      expect(windows, isNotNull);
      expect(windows!.single.label, '5h');
      expect(windows.single.usedPercent, closeTo(50, 0.01));
    });

    test('a model id that contains 5h is not the five-hour bar', () {
      final windows = antigravityQuotaSummaryWindows({
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini-2.5h',
                'displayName': 'Gemini 2.5h',
                'remainingFraction': 0.25,
                'resetTime': now + 5 * 86400,
              },
              {
                'bucketId': 'allowance-15h',
                'displayName': 'Allowance 15h',
                'remainingFraction': 0.5,
                'resetTime': now + 4 * 86400,
              },
            ],
          },
        ],
      }, now: now);
      expect(windows, isNotNull);
      expect(windows!.map((window) => window.label), ['weekly']);
      expect(
        antigravityQuotaSummaryModelQuotas({
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'bucketId': 'gemini-2.5h',
                  'displayName': 'Gemini 2.5h',
                  'remainingFraction': 0.25,
                  'resetTime': now + 5 * 86400,
                },
              ],
            },
          ],
        }).map((quota) => quota.model),
        ['Gemini 2.5h'],
      );
    });

    test('quota summary rejects a consumed bucket with no window identity', () {
      expect(
        antigravityQuotaSummaryWindows({
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'remainingFraction': 0.4,
                  'resetTime': now + 3600,
                },
              ],
            },
          ],
        }),
        isNull,
      );
    });

    test('quota summary skips an unused unlabeled helper bucket', () {
      final windows = antigravityQuotaSummaryWindows({
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'window': 'weekly',
                'remainingFraction': 0.5,
                'resetTime': now + 86400,
              },
              {
                'remainingFraction': 1,
                'resetTime': now + 3600,
              },
            ],
          },
        ],
      });
      expect(windows, isNotNull);
      expect(windows!.single.label, 'weekly');
      expect(windows.single.usedPercent, closeTo(50, 0.01));
    });

    test('a spent weekly with every 5h bucket disabled is not drift', () {
      // Live agy shape when Gemini weekly is exhausted: the five-hour bucket
      // is disabled and the other group's short bucket has no reset. The
      // account card is the spent weekly pool, and that must replace the
      // previous 5h-plus-weekly snapshot instead of being quarantined.
      final weeklyReset = now + 5 * 86400;
      final body = {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'window': 'weekly',
                'remainingFraction': 0,
                'resetTime': weeklyReset,
              },
              {
                'window': '5h',
                'disabled': true,
                'remainingFraction': 1,
              },
            ],
          },
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'window': 'weekly',
                'remainingFraction': 1,
              },
              {
                'window': '5h',
                'remainingFraction': 1,
              },
            ],
          },
        ],
      };

      final windows = antigravityQuotaSummaryWindows(body, now: now);
      expect(windows, isNotNull);
      expect(windows!.map((window) => window.label), ['weekly']);
      expect(windows.single.usedPercent, closeTo(100, 0.01));
      expect(windows.single.resetsAt, weeklyReset);

      final previous = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'a',
        asOf: now - 3600,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 26, resetsAt: now - 1800),
          QuotaWindow(label: 'weekly', usedPercent: 99, resetsAt: weeklyReset),
        ],
      );
      final fresh = ProviderQuota(
        provider: 'antigravity',
        displayName: 'Antigravity',
        account: 'a',
        asOf: now,
        windows: windows,
      );
      expect(detectQuotaDrift(fresh, previous, observedAt: now), isNull);

      final models = antigravityQuotaSummaryModelQuotas(body);
      final gemini =
          models.firstWhere((quota) => quota.model == 'Gemini Models');
      final other = models.firstWhere(
        (quota) => quota.model == 'Claude and GPT models',
      );
      expect(gemini.usedPercent, closeTo(100, 0.01));
      expect(other.usedPercent, closeTo(0, 0.01));
    });

    test('a disabled 5h bucket is not the account 5h window', () {
      final body = {
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'window': 'weekly',
                'remainingFraction': 1,
                'resetTime': now + 5 * 86400,
              },
              {
                'window': '5h',
                'remainingFraction': 1,
                'resetTime': now + 3600,
              },
            ],
          },
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'window': 'weekly',
                'remainingFraction': 0,
                'resetTime': now + 3 * 86400,
              },
              {
                'window': '5h',
                'disabled': true,
                'remainingFraction': 0.1085196,
                'resetTime': now + 1800,
              },
            ],
          },
        ],
      };

      final windows = antigravityQuotaSummaryWindows(body, now: now);
      expect(windows, isNotNull);
      expect(windows!.map((window) => window.label), ['5h', 'weekly']);
      expect(windows.first.usedPercent, 0);
      expect(windows.last.usedPercent, 100);
      final claude = antigravityQuotaSummaryModelQuotas(body)
          .firstWhere((quota) => quota.model == 'Claude and GPT models');
      expect(claude.usedPercent, 100);
      expect(claude.windowLabel, 'weekly');
    });

    test('a non-boolean disabled flag rejects the summary', () {
      expect(
        antigravityQuotaSummaryWindows({
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'window': 'weekly',
                  'disabled': 'yes',
                  'remainingFraction': 0.5,
                  'resetTime': now + 86400,
                },
              ],
            },
          ],
        }),
        isNull,
      );
    });

    test('an unlabeled per-model summary keeps each model', () {
      final reset = now + 6 * 86400;
      final body = {
        'groups': [
          {
            'displayName': 'All Models',
            'buckets': [
              {
                'displayName': 'Claude Sonnet 4.6 (Thinking)',
                'remainingFraction': 0.25,
                'resetTime': reset,
              },
              {
                'displayName': 'Gemini 3.1 Pro (High)',
                'remainingFraction': 1,
                'resetTime': reset,
              },
            ],
          },
        ],
      };

      final windows = antigravityQuotaSummaryWindows(body, now: now);
      expect(windows, isNotNull);
      expect(windows!.single.label, 'weekly');
      expect(windows.single.usedPercent, closeTo(75, 0.01));
      expect(windows.single.resetsAt, reset);
      final models = antigravityQuotaSummaryModelQuotas(body);
      expect(models.map((quota) => quota.model), [
        'Claude Sonnet 4.6 (Thinking)',
        'Gemini 3.1 Pro (High)',
      ]);
      expect(models.first.windowLabel, isNull);
      expect(models.first.usedPercent, closeTo(75, 0.01));
    });

    test('a per-model cap past the weekly horizon is not an account window',
        () {
      final body = {
        'groups': [
          {
            'displayName': 'All Models',
            'buckets': [
              {
                'displayName': 'Claude Sonnet 4.6 (Thinking)',
                'remainingFraction': 0.25,
                'resetTime': now + 30 * 86400,
              },
            ],
          },
        ],
      };

      expect(antigravityQuotaSummaryWindows(body, now: now), isEmpty);
      expect(
        antigravityQuotaSummaryModelQuotas(body).single.usedPercent,
        closeTo(75, 0.01),
      );
    });

    test('quota summary group rows name the shared pools', () {
      final models = antigravityQuotaSummaryModelQuotas(
        quotaSummary(geminiWeekly: 0.9, geminiFiveHour: 0.4),
      );
      expect(models.map((m) => m.model), [
        'Gemini Models',
        'Claude and GPT models',
      ]);
      expect(models.first.usedPercent, closeTo(60, 0.01));
      expect(models.first.windowLabel, '5h');
      expect(models.first.note, 'weekly 90% left');
      expect(models.last.note, '5h 100% left');
    });

    test(
        'quota summary group rows keep secondary weekly note on open pool and omit note on spent pool',
        () {
      final summary = antigravityQuotaSummaryFromAgyUsageJson({
        'status': 'SUCCESS',
        'num_turns': 0,
        'usage': {'total_tokens': 0},
        'command': {
          'name': 'usage',
          'data': {
            'groups': [
              {
                'name': 'Gemini Models',
                'buckets': [
                  {
                    'window': 'weekly',
                    'remaining_fraction': 0.789174,
                    'reset_time': '2026-12-28T17:34:05Z',
                  },
                  {
                    'window': '5h',
                    'remaining_fraction': 0.691039,
                    'reset_time': '2026-12-25T14:09:32Z',
                  },
                ],
              },
              {
                'name': 'Claude and GPT models',
                'buckets': [
                  {
                    'window': 'weekly',
                    'remaining_fraction': 0,
                    'reset_time': '2026-12-26T18:12:14Z',
                  },
                  {
                    'window': '5h',
                    'disabled': true,
                    'remaining_fraction': 1,
                  },
                ],
              },
            ],
          },
        },
      });
      final pools = antigravityQuotaSummaryModelQuotas(summary);
      final gemini =
          pools.firstWhere((quota) => quota.model == 'Gemini Models');
      final claude =
          pools.firstWhere((quota) => quota.model == 'Claude and GPT models');
      expect(gemini.windowLabel, '5h');
      expect(gemini.remainingPercent, closeTo(69.1039, 0.01));
      expect(gemini.note, 'weekly 79% left');
      expect(claude.windowLabel, 'weekly');
      expect(claude.remainingPercent, closeTo(0, 0.01));
      expect(claude.note, isNull);
    });

    test('parses zero-token agy usage --json and preserves untouched pools',
        () {
      final summary = antigravityQuotaSummaryFromAgyUsageJson({
        'status': 'SUCCESS',
        'num_turns': 0,
        'usage': {
          'input_tokens': 0,
          'output_tokens': 0,
          'thinking_tokens': 0,
          'total_tokens': 0,
        },
        'command': {
          'name': 'usage',
          'data': {
            'groups': [
              {
                'name': 'Gemini Models',
                'buckets': [
                  {
                    'id': 'gemini-weekly',
                    'name': 'Weekly Limit Remaining',
                    'window': 'weekly',
                    'remaining_fraction': 0.78,
                    'reset_time': '2026-12-14T17:34:05Z',
                  },
                  {
                    'id': 'gemini-5h',
                    'name': 'Five Hour Limit Remaining',
                    'window': '5h',
                    'remaining_fraction': 0.79,
                    'reset_time': '2026-12-08T03:34:05Z',
                  },
                ],
              },
              {
                'name': 'Claude and GPT models',
                'buckets': [
                  {
                    'id': '3p-weekly',
                    'name': 'Weekly Limit Remaining',
                    'window': 'weekly',
                    'remaining_fraction': 1,
                    'reset_time': '1970-01-01T00:00:00Z',
                  },
                  {
                    'id': '3p-5h',
                    'name': 'Five Hour Limit Remaining',
                    'window': '5h',
                    'remaining_fraction': 1,
                    'reset_time': '1970-01-01T00:00:00Z',
                  },
                ],
              },
            ],
          },
        },
      });
      expect(summary, isNotNull);
      final windows = antigravityQuotaSummaryWindows(summary, now: now);
      expect(windows, isNotNull);
      expect(windows!.map((w) => w.label), ['5h', 'weekly']);
      expect(windows.first.usedPercent, closeTo(21, 0.01));
      expect(windows.last.usedPercent, closeTo(22, 0.01));
      final pools = antigravityQuotaSummaryModelQuotas(summary);
      expect(pools.map((p) => p.model), [
        'Gemini Models',
        'Claude and GPT models',
      ]);
      expect(pools.last.usedPercent, 0);
      expect(pools.last.resetsAt, isNull);
    });

    test('rejects agy usage --json when turns or tokens are nonzero or invalid',
        () {
      Map<String, dynamic> validBase() => {
            'status': 'SUCCESS',
            'num_turns': 0,
            'usage': {'total_tokens': 0},
            'command': {
              'name': 'usage',
              'data': {
                'groups': [
                  {
                    'name': 'Gemini Models',
                    'buckets': [
                      {
                        'id': 'gemini-weekly',
                        'window': 'weekly',
                        'remaining_fraction': 0.8,
                        'reset_time': '2026-12-14T17:34:05Z',
                      },
                    ],
                  },
                ],
              },
            },
          };

      expect(
        antigravityQuotaSummaryFromAgyUsageJson(
            {...validBase(), 'num_turns': 1}),
        isNull,
      );
      expect(
        antigravityQuotaSummaryFromAgyUsageJson({
          ...validBase(),
          'usage': {'total_tokens': 5},
        }),
        isNull,
      );
      expect(
        antigravityQuotaSummaryFromAgyUsageJson({
          ...validBase(),
          'command': {
            'name': 'other',
            'data': {'groups': <Object?>[]},
          },
        }),
        isNull,
      );
      // Consumed bucket with epoch-0 reset fails closed.
      expect(
        antigravityQuotaSummaryFromAgyUsageJson({
          'status': 'SUCCESS',
          'num_turns': 0,
          'usage': {'total_tokens': 0},
          'command': {
            'name': 'usage',
            'data': {
              'groups': [
                {
                  'name': 'Gemini Models',
                  'buckets': [
                    {
                      'id': 'gemini-weekly',
                      'window': 'weekly',
                      'remaining_fraction': 0.5,
                      'reset_time': '1970-01-01T00:00:00Z',
                    },
                  ],
                },
              ],
            },
          },
        }),
        isNull,
      );
    });

    test('clamps minor refill overshoot in summary and agy usage json', () {
      final agySummary = antigravityQuotaSummaryFromAgyUsageJson({
        'status': 'SUCCESS',
        'num_turns': 0,
        'usage': {'total_tokens': 0},
        'command': {
          'name': 'usage',
          'data': {
            'groups': [
              {
                'name': 'Gemini Models',
                'buckets': [
                  {
                    'id': 'gemini-weekly',
                    'window': 'weekly',
                    'remaining_fraction': 1.0053825378417969,
                    'reset_time': '2026-12-28T17:34:05Z',
                  },
                  {
                    'id': 'gemini-5h',
                    'window': '5h',
                    'remaining_fraction': 0.9755,
                    'reset_time': '2026-12-25T04:09:32Z',
                  },
                ],
              },
            ],
          },
        },
      });
      expect(agySummary, isNotNull);
      final agyWindows = antigravityQuotaSummaryWindows(agySummary, now: now);
      expect(agyWindows, isNotNull);
      expect(agyWindows!.map((w) => w.label), ['5h', 'weekly']);
      expect(agyWindows.last.usedPercent, 0.0);

      // Clearly malformed (> 1.05) still fails closed.
      expect(
        antigravityQuotaSummaryWindows({
          'groups': [
            {
              'displayName': 'Gemini Models',
              'buckets': [
                {
                  'window': 'weekly',
                  'remainingFraction': 1.1,
                  'resetTime': now + 86400,
                },
              ],
            },
          ],
        }, now: now),
        isNull,
      );
    });

    test('model-quota summary tie-breaks equal spent or open buckets safely',
        () {
      final shortReset = now + 3600;
      final longReset = now + 5 * 86400;
      final pools = antigravityQuotaSummaryModelQuotas({
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 0.0,
                'resetTime': shortReset,
              },
              {
                'window': 'weekly',
                'remainingFraction': 0.0,
                'resetTime': longReset,
              },
            ],
          },
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'window': '5h',
                'remainingFraction': 1.0,
                'resetTime': shortReset,
              },
              {
                'window': 'weekly',
                'remainingFraction': 1.0,
                'resetTime': longReset,
              },
            ],
          },
        ],
      });
      final gemini = pools.firstWhere((p) => p.model == 'Gemini Models');
      final claude =
          pools.firstWhere((p) => p.model == 'Claude and GPT models');
      expect(gemini.windowLabel, 'weekly');
      expect(gemini.resetsAt, longReset);
      expect(claude.windowLabel, 'weekly');
      expect(claude.resetsAt, longReset);
    });

    test('untouched-only named pools emit 0% windows only when requested', () {
      final untouched = antigravityQuotaSummaryFromAgyUsageJson({
        'status': 'SUCCESS',
        'num_turns': 0,
        'usage': {'total_tokens': 0},
        'command': {
          'name': 'usage',
          'data': {
            'groups': [
              {
                'name': 'Gemini Models',
                'buckets': [
                  {
                    'id': 'gemini-weekly',
                    'window': 'weekly',
                    'remaining_fraction': 1.0,
                    'reset_time': '1970-01-01T00:00:00Z',
                  },
                  {
                    'id': 'gemini-5h',
                    'window': '5h',
                    'remaining_fraction': 1.0,
                    'reset_time': '1970-01-01T00:00:00Z',
                  },
                ],
              },
            ],
          },
        },
      });
      expect(antigravityQuotaSummaryWindows(untouched, now: now), isEmpty);
      final windows = antigravityQuotaSummaryWindows(
        untouched,
        now: now,
        includeUntouchedNamedPools: true,
      );
      expect(windows, isNotNull);
      expect(windows!.map((w) => w.label), ['5h', 'weekly']);
      expect(windows.every((w) => w.usedPercent == 0), isTrue);
    });

    test('surfaces the most-constrained binding limit as one weekly window',
        () {
      // The endpoint reports each model's single binding limit with no window
      // type. quotabot shows the account's tightest one as its weekly allowance,
      // with that model's reset - not a reset-delta guess that would mislabel a
      // near-term weekly reset as a "5h" window.
      final w = antigravityWindows({
        'models': {
          'a': {
            'quotaInfo': {'remainingFraction': 0.9, 'resetTime': now + 3600},
          },
          'b': {
            'quotaInfo': {'remainingFraction': 0.5, 'resetTime': now + 7200},
          },
          'c': {
            'quotaInfo': {
              'remainingFraction': 0.8,
              'resetTime': now + 5 * 86400,
            },
          },
        },
      }, now);
      expect(w, hasLength(1));
      expect(w.single.label, 'weekly');
      // b is the most-constrained (50% used); its reset is surfaced.
      expect(w.single.usedPercent, closeTo(50, 0.01));
      expect(w.single.resetsAt, now + 7200);
    });

    test('returns no live quota for absent or wrong-shaped model tables', () {
      expect(antigravityWindows({'models': <String, Object?>{}}, now), isEmpty);
      expect(antigravityWindows({'models': 'x'}, now), isEmpty);
      expect(antigravityWindows(null, now), isEmpty);
    });

    test('a broken metered row still rejects the whole live table', () {
      final reset = now + 3600;
      // A structurally broken row, or a metered row (one that carries a real
      // reset window) whose remaining fraction is unparseable, means the table
      // cannot be trusted: dropping a possibly-binding variant could overstate
      // headroom, so the whole live read is rejected.
      final fatalSiblings = <Object?>[
        'wrong-shaped model row',
        {
          'quotaInfo': {'remainingFraction': 1.01, 'resetTime': reset},
        },
      ];

      for (final fatalSibling in fatalSiblings) {
        final response = {
          'models': {
            'Gemini 3.5 Flash (Medium)': {
              'quotaInfo': {'remainingFraction': 0.9, 'resetTime': reset},
            },
            'Gemini 3.5 Flash (High)': fatalSibling,
          },
        };

        expect(
          antigravityWindows(response, now),
          isEmpty,
          reason: 'a broken metered sibling could be the binding pool',
        );
        expect(antigravityModelQuotasFromLive(response), isEmpty);
      }
    });

    test('a malformed fraction is fatal with or without a reset', () {
      // The same unparseable value was fatal when a reset accompanied it but
      // silently skipped when one did not, because the fraction parser returns
      // null for absent and out-of-range alike. Skipping it dropped a
      // possibly-binding pool and reported the survivors as the whole account.
      for (final broken in <Map<String, dynamic>>[
        {'remainingFraction': 1.02},
        {'remainingFraction': -0.5},
        {'remainingFraction': 'not-a-number'},
      ]) {
        final response = {
          'models': {
            'Gemini 3.5 Flash (Medium)': {
              'quotaInfo': {'remainingFraction': 0.9, 'resetTime': now + 3600},
            },
            'Gemini 3.5 Flash (High)': {'quotaInfo': broken},
          },
        };
        expect(
          antigravityWindows(response, now),
          isEmpty,
          reason: 'a malformed no-reset row could be the binding pool: $broken',
        );
        expect(antigravityModelQuotasFromLive(response), isEmpty);
      }
    });

    test('an absent fraction with no reset is still a non-metered helper', () {
      // The guard above must not swallow the rows it exists to allow: a
      // tab-completion or chat helper carries no reset and no consumption.
      final response = {
        'models': {
          'Gemini 3.5 Flash (Medium)': {
            'quotaInfo': {'remainingFraction': 0.75, 'resetTime': now + 3600},
          },
          'Tab Completion': {'quotaInfo': <String, dynamic>{}},
          'Chat': {
            'quotaInfo': {'remainingFraction': 1},
          },
        },
      };
      final windows = antigravityWindows(response, now);
      expect(windows, hasLength(1));
      expect(windows.single.usedPercent, closeTo(25, 0.01));
    });

    test('isExhausted true with a reset is spent, not full remaining', () {
      final reset = now + 3600;
      final w = antigravityWindows({
        'models': {
          'gemini': {
            'quotaInfo': {
              'remainingFraction': 1,
              'resetTime': reset,
              'isExhausted': true,
            },
          },
        },
      }, now);
      expect(w, hasLength(1));
      expect(w.single.usedPercent, closeTo(100, 0.01));
      expect(w.single.resetsAt, reset);
    });

    test('a reset with an omitted fraction is a spent proto3 zero', () {
      // Live fetchAvailableModels drops `remainingFraction: 0`. A spent Gemini
      // pool then lists only its reset; it must not reject the whole table.
      final spentReset = now + 2 * 86400;
      final response = {
        'models': {
          'gemini-3-flash': {
            'quotaInfo': {'resetTime': spentReset},
          },
          'claude-opus-5-5-medium': {
            'quotaInfo': {'remainingFraction': 1, 'resetTime': now + 3600},
          },
          'tab_flash_lite_preview': {
            'quotaInfo': {'remainingFraction': 1},
          },
        },
      };
      final rows = antigravityModelQuotasFromLive(response);
      expect(rows.map((row) => row.model),
          ['gemini-3-flash', 'claude-opus-5-5-medium']);
      expect(rows.first.usedPercent, 100);
      expect(rows.first.resetsAt, spentReset);
    });

    test('a spent pool omitted from the summary is restored from the table',
        () {
      // Real shape: the summary keeps only the open Claude and GPT group once
      // the Gemini weekly bucket is spent.
      final geminiReset = now + 2 * 86400;
      final summary = {
        'groups': [
          {
            'displayName': 'Claude and GPT models',
            'buckets': [
              {
                'bucketId': '3p-weekly',
                'window': 'weekly',
                'remainingFraction': 0.77,
                'resetTime': now + 6 * 86400,
              },
              {
                'bucketId': '3p-5h',
                'window': '5h',
                'remainingFraction': 0.53,
                'resetTime': now + 4 * 3600,
              },
            ],
          },
        ],
      };
      final models = {
        'models': {
          'gemini-3-flash': {
            'quotaInfo': {'resetTime': geminiReset},
          },
          'gemini-3.1-flash-lite': {
            'quotaInfo': {'resetTime': geminiReset},
          },
          'claude-opus-5-5-medium': {
            'quotaInfo': {'remainingFraction': 1, 'resetTime': now + 3600},
          },
        },
      };
      final restored = antigravitySummaryWithOmittedPool(summary, models, now);
      expect(restored, isNotNull);
      final windows = antigravityQuotaSummaryWindows(restored, now: now)!;
      expect(windows.map((w) => w.label), ['5h', 'weekly']);
      expect(windows.last.usedPercent, closeTo(100, 0.01));
      expect(windows.last.resetsAt, geminiReset);
      final pools = antigravityQuotaSummaryModelQuotas(restored);
      expect(pools.map((p) => '${p.model} ${p.windowLabel}'), [
        'Claude and GPT models 5h',
        'Gemini Models weekly',
      ]);
      expect(pools.last.usedPercent, closeTo(100, 0.01));

      // Nothing to restore when the summary already reports a spent bucket,
      // when no model row is spent, or when the spent row is past the horizon.
      final spentSummary = {
        'groups': [
          ...summary['groups']!,
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini-weekly',
                'window': 'weekly',
                'remainingFraction': 0,
                'resetTime': geminiReset,
              },
            ],
          },
        ],
      };
      expect(
        antigravitySummaryWithOmittedPool(spentSummary, models, now),
        isNull,
      );
      expect(
        antigravitySummaryWithOmittedPool(
          summary,
          {
            'models': {
              'claude-opus-5-5-medium': {
                'quotaInfo': {'remainingFraction': 1, 'resetTime': now + 3600},
              },
            },
          },
          now,
        ),
        isNull,
      );
      expect(
        antigravitySummaryWithOmittedPool(
          summary,
          {
            'models': {
              'gemini-3-flash': {
                'quotaInfo': {'resetTime': now + 30 * 86400},
              },
            },
          },
          now,
        ),
        isNull,
      );
      expect(antigravitySummaryWithOmittedPool(const {}, models, now), isNull);

      // A spent non-Gemini row is named generically, and a near reset is 5h.
      final other = antigravitySummaryWithOmittedPool(
        summary,
        {
          'models': {
            'mystery-model': {
              'quotaInfo': {'resetTime': now + 3600},
            },
          },
        },
        now,
      )!;
      final added = (other['groups'] as List).last as Map;
      expect(added['displayName'], 'Other models');
      expect(((added['buckets'] as List).single as Map)['window'], '5h');

      // An actively drawn omitted open pool (Gemini Models < 100%) is restored
      // using its tightest fraction, while an open non-named helper stays ignored.
      final gemini5hReset = now + 4000;
      final openRestored = antigravitySummaryWithOmittedPool(
        {
          'groups': [
            {
              'displayName': 'Claude and GPT models',
              'buckets': [
                {
                  'bucketId': '3p-weekly',
                  'window': 'weekly',
                  'remainingFraction': 0,
                  'resetTime': now + 3 * 86400,
                },
              ],
            },
          ],
        },
        {
          'models': {
            'gemini-3.8-flash-tiered': {
              'quotaInfo': {
                'remainingFraction': 0.519658,
                'resetTime': gemini5hReset,
              },
            },
            'claude-opus-5-5-low': {
              'quotaInfo': {'remainingFraction': 1, 'resetTime': now + 14400},
            },
          },
        },
        now,
      )!;
      final openWindows =
          antigravityQuotaSummaryWindows(openRestored, now: now)!;
      expect(openWindows.map((w) => w.label), ['5h', 'weekly']);
      expect(openWindows.first.usedPercent, closeTo(48.0342, 0.01));
      expect(openWindows.last.usedPercent, closeTo(100, 0.01));
      final openPools = antigravityQuotaSummaryModelQuotas(openRestored);
      expect(
        openPools.map((p) => '${p.model} ${p.windowLabel}'),
        ['Claude and GPT models weekly', 'Gemini Models 5h'],
      );
      expect(
        antigravitySummaryWithOmittedPool(
          summary,
          {
            'models': {
              'mystery-model': {
                'quotaInfo': {
                  'remainingFraction': 0.5,
                  'resetTime': now + 3600
                },
              },
            },
          },
          now,
        ),
        isNull,
      );
    });

    test('a summary bucket with a reset and omitted fraction is spent', () {
      final reset = now + 2 * 86400;
      final windows = antigravityQuotaSummaryWindows({
        'groups': [
          {
            'displayName': 'Gemini Models',
            'buckets': [
              {
                'bucketId': 'gemini-weekly',
                'window': 'weekly',
                'resetTime': reset
              },
            ],
          },
        ],
      }, now: now)!;
      expect(windows.single.usedPercent, closeTo(100, 0.01));
      expect(windows.single.resetsAt, reset);
    });

    test('a non-boolean isExhausted flag rejects the live table', () {
      final reset = now + 3600;
      expect(
        antigravityWindows({
          'models': {
            'gemini': {
              'quotaInfo': {
                'remainingFraction': 0.4,
                'resetTime': reset,
                'isExhausted': 'yes',
              },
            },
          },
        }, now),
        isEmpty,
      );
    });

    test('non-metered helper rows are skipped, not fatal', () {
      final reset = now + 3600;
      // The endpoint lists tab-completion and chat helpers alongside metered
      // models. They carry no rolling window (no valid reset time), so they must
      // be ignored, never reject the real windows sitting next to them.
      // Real helpers carry a quota block with a full remaining fraction and no
      // usable reset. A fully absent or non-map quota block is missing data, not
      // a helper, and fails closed instead (see the incomplete-row test below).
      final helperSiblings = <Object?>[
        {
          'quotaInfo': {'remainingFraction': 1}, // no reset -> unmetered
        },
        {
          'quotaInfo': {'remainingFraction': 1, 'resetTime': 'not-a-reset'},
        },
        {
          'quotaInfo': {'remainingFraction': 1, 'resetTime': 0},
        },
      ];

      for (final helper in helperSiblings) {
        final response = {
          'models': {
            'tab_helper': helper,
            'gemini-real': {
              'quotaInfo': {'remainingFraction': 0.5, 'resetTime': reset},
            },
          },
        };

        final windows = antigravityWindows(response, now);
        expect(
          windows,
          hasLength(1),
          reason: 'the metered model still yields its window',
        );
        expect(windows.single.usedPercent, closeTo(50, 0.01));
        expect(
          antigravityModelQuotasFromLive(response).map((m) => m.model),
          ['gemini-real'],
          reason: 'only the metered model contributes a quota row',
        );
      }
    });

    test('an incomplete or consumed row without a reset fails closed', () {
      final reset = now + 3600;
      // A fully absent or non-map quota block is missing data, and a row that
      // shows real consumption (fraction below full) but carries no rolling
      // window is an incomplete metered pool. Neither is a helper; skipping
      // either would drop a possibly-binding window and overstate headroom, so
      // the whole table must fail closed.
      final failClosed = <Object?>[
        <String, Object?>{}, // no quotaInfo block at all
        {'quotaInfo': 'wrong-shaped quota info'}, // quotaInfo not a map
        {
          'quotaInfo': {'remainingFraction': 0.0}, // fully spent, no reset
        },
        {
          'quotaInfo': {'remainingFraction': 0.1}, // nearly spent, no reset
        },
        {
          'quotaInfo': {'remainingFraction': 0.5, 'resetTime': 'not-a-reset'},
        },
        {
          'quotaInfo': {'remainingFraction': 0.5, 'resetTime': 0},
        },
      ];

      for (final row in failClosed) {
        final response = {
          'models': {
            'spent-no-reset': row,
            'gemini-real': {
              'quotaInfo': {'remainingFraction': 0.9, 'resetTime': reset},
            },
          },
        };
        expect(
          antigravityWindows(response, now),
          isEmpty,
          reason: 'a consumed pool with no reset must not be silently dropped',
        );
        expect(antigravityModelQuotasFromLive(response), isEmpty);
      }
    });

    test('fraction parsing accepts exact 0 and 1', () {
      final response = {
        'models': {
          'empty': {
            'quotaInfo': {
              'remainingFraction': 0,
              'resetTime': now + 3600,
            },
          },
          'full': {
            'quotaInfo': {
              'remainingFraction': 1,
              'resetTime': now + 3600,
            },
          },
        },
      };

      final models = antigravityModelQuotasFromLive(response);
      expect(models.map((model) => model.model), ['empty', 'full']);
      expect(models.map((model) => model.usedPercent), [100, 0]);
      expect(antigravityWindows(response, now).single.usedPercent, 100);
    });

    test('does not infer a weekly window from a far-future baseline reset', () {
      final resp = {
        'models': {
          'weekly-real': {
            'quotaInfo': {
              'remainingFraction': 0.4, // 60% used
              'resetTime': now + 5 * 86400, // a genuine ~weekly cadence
            },
          },
          'baseline': {
            'quotaInfo': {
              'remainingFraction': 0.2, // 80% used - would win the bucket
              'resetTime': now + 30 * 86400, // a month out: not weekly
            },
          },
        },
      };
      final w = antigravityWindows(resp, now);
      // The far-future, higher-usage balance must not hijack the weekly bucket;
      // only the genuine ~weekly reset is asserted as a window.
      expect(w.map((e) => e.label), ['weekly']);
      expect(w.single.resetsAt, now + 5 * 86400);
      expect(w.single.usedPercent, closeTo(60, 0.01));
      // The baseline balance stays visible per-model, without a claimed cadence.
      expect(
        antigravityModelQuotasFromLive(resp).map((q) => q.model),
        containsAll(<String>['weekly-real', 'baseline']),
      );
    });

    test('resetLabel and parseReset', () {
      expect(resetLabel(now + 3600, now), '5h');
      expect(resetLabel(now + 30 * 3600, now), 'daily');
      expect(resetLabel(now + 5 * 86400, now), 'weekly');
      expect(parseReset(1234), 1234);
      expect(parseReset('5678'), 5678);
      expect(parseReset('2026-01-01T00:00:00Z'), isPositive);
      expect(parseReset(null), isNull);
      // A millisecond timestamp (numeric or string) is rescaled to seconds; a
      // real seconds value is never large enough to be mistaken for millis.
      expect(parseReset(1782088200000), 1782088200);
      expect(parseReset('1782088200000'), 1782088200);
      expect(parseReset(1782088200000000), 1782088200);
      expect(parseReset('1782088200000000'), 1782088200);
      expect(parseReset(1782088200000000000), 1782088200);
      expect(parseReset('1782088200000000000'), 1782088200);
      expect(parseReset(1782088200), 1782088200); // plain seconds untouched
      expect(parseReset(1782088200.5), isNull);
    });

    test('findEmbeddedToken recovers a base64-wrapped token', () {
      final token = 'ya'
          '29.AbCdEfGhIjKlMnOpQrStUvWxYz0123456789';
      final wrapped = base64.encode(utf8.encode('noise $token noise'));
      final found = findEmbeddedToken(wrapped, r'ya29\.[A-Za-z0-9._\-]{20,}');
      expect(found, token);
    });

    test('planFromProto finds the tier string', () {
      // protobuf: field 1, wire type 2 (len-delimited), value "Pro"
      final bytes = [0x0a, 3, ...utf8.encode('Pro')];
      expect(planFromProto(bytes), 'Pro');
      expect(planFromProto([0x0a, 2, ...utf8.encode('xx')]), isNull);
    });

    test('userStatus parser extracts account, plan, model, and local note', () {
      final nested = _fieldString(
        'Nick Seal blisspixel@gmail.com Gemini 3.1 Pro (High) '
        'Google AI Pro subscribers get higher rate limits',
      );
      final outer = _fieldString(base64Url.encode(nested));

      final parsed = antigravityUserStatusFromProto(outer);

      expect(parsed, isNotNull);
      expect(parsed!.email, 'blisspixel@gmail.com');
      expect(parsed.plan, 'Google AI Pro');
      expect(parsed.model, 'Gemini 3.1 Pro (High)');
      expect(
        parsed.note,
        'Local Antigravity status reports higher rate limits',
      );
    });

    test('userStatus parser recovers prefixed nested status payloads', () {
      final nested = _fieldString(
        'blisspixel@gmail.com Gemini 3.5 Flash (Medium) '
        'Gemini 3.1 Pro (Low) Gemini 3.1 Pro (High) '
        'Google AI Pro subscribers get higher rate limits Google AI Ultra',
      );
      final outer = _fieldString('0${base64Encode(nested)}');

      final parsed = antigravityUserStatusFromProto(outer);

      expect(parsed, isNotNull);
      expect(parsed!.email, 'blisspixel@gmail.com');
      expect(parsed.plan, 'Google AI Pro');
      expect(parsed.model, 'Gemini 3.1 Pro (High)');
    });
  });

  group('grok', () {
    test('grpcMessage extracts the data frame payload', () {
      final payload = [1, 2, 3, 4];
      final framed = Uint8List.fromList(_grpcFrame(0, payload));
      expect(grpcMessage(framed), payload);
    });

    test('grpcMessage rejects trailer-first and short input', () {
      expect(grpcMessage(Uint8List.fromList([0x80, 0, 0, 0, 0])), isEmpty);
      expect(grpcMessage(Uint8List.fromList([0, 0])), isEmpty);
    });

    test('grpcMessage enforces body trailer status and frame integrity', () {
      final data = _grpcFrame(0, [1, 2, 3]);
      final okTrailer = _grpcFrame(0x80, ascii.encode('grpc-status: 0\r\n'));
      final denied = _grpcFrame(0x80, ascii.encode('grpc-status: 16\r\n'));
      final malformed =
          _grpcFrame(0x80, ascii.encode('grpc-message: nope\r\n'));

      expect(
          grpcMessage(Uint8List.fromList([...data, ...okTrailer])), [1, 2, 3]);
      expect(grpcMessage(Uint8List.fromList([...data, ...denied])), isEmpty);
      expect(grpcMessage(Uint8List.fromList([...data, ...malformed])), isEmpty);
      expect(grpcMessage(Uint8List.fromList([...data, ...data])), isEmpty);
    });

    test('grpcWebTrailerStatus reads a unary trailer without using the payload',
        () {
      final data = _grpcFrame(0, [1, 2, 3]);
      final okTrailer = _grpcFrame(0x80, ascii.encode('grpc-status: 0\r\n'));
      final denied = _grpcFrame(0x80, ascii.encode('grpc-status: 16\r\n'));
      final exhausted = _grpcFrame(0x80, ascii.encode('grpc-status: 8\r\n'));
      final malformed =
          _grpcFrame(0x80, ascii.encode('grpc-message: nope\r\n'));

      expect(
        grpcWebTrailerStatus(Uint8List.fromList([...data, ...okTrailer])),
        0,
      );
      expect(
        grpcWebTrailerStatus(Uint8List.fromList([...data, ...denied])),
        16,
      );
      expect(
        grpcWebTrailerStatus(Uint8List.fromList([...data, ...exhausted])),
        8,
      );
      expect(
        grpcWebTrailerStatus(Uint8List.fromList([...data, ...malformed])),
        isNull,
      );
      expect(grpcWebTrailerStatus(Uint8List.fromList(data)), isNull);
      // Standard gRPC-web Trailers-Only error response (no preceding DATA frame).
      expect(grpcWebTrailerStatus(Uint8List.fromList(denied)), 16);
      expect(grpcWebTrailerStatus(Uint8List.fromList(exhausted)), 8);
    });

    test('grokWindow parses percent and nearest future reset', () {
      const now = 1782000000;
      final msg = _grokMessage(6.0, now + 86400);
      final w = grokWindow(msg, now);
      expect(w, isNotNull);
      expect(w!.label, 'weekly');
      expect(w.usedPercent, 6.0);
      expect(w.resetsAt, now + 86400);
    });

    test('grokWindow returns null without a percent', () {
      expect(grokWindow(const [], 0), isNull);
    });

    test('grokWindow reads the pool percent by field, never the first float',
        () {
      const now = 1782000000;
      // A per-product breakdown float precedes the pool total in the bytes;
      // the schema-anchored read must still report the total.
      final config = <int>[
        ..._messageField(7, [..._varintField(1, 5), ..._float32Field(2, 66)]),
        ..._float32Field(1, 73),
        ..._messageField(4, _varintField(1, now - 3 * 86400)),
        ..._messageField(5, _varintField(1, now + 4 * 86400)),
      ];
      final w = grokWindow(_messageField(1, config), now);
      expect(w, isNotNull);
      expect(w!.usedPercent, 73);
      expect(w.resetsAt, now + 4 * 86400);
    });

    test('grokCategoryDetails reports the usage-tab split, not extra caps', () {
      const now = 1782000000;
      final config = <int>[
        ..._float32Field(1, 73),
        ..._messageField(7, [..._varintField(1, 5), ..._float32Field(2, 66)]),
        ..._messageField(7, [..._varintField(1, 4), ..._float32Field(2, 5)]),
        ..._messageField(7, [..._varintField(1, 2), ..._float32Field(2, 2)]),
        ..._messageField(5, _varintField(1, now + 4 * 86400)),
      ];
      final message = _messageField(1, config);
      expect(grokWindow(message, now)!.usedPercent, 73);
      expect(
        grokCategoryDetails(message),
        ['Category split of this weekly pool: 66%, 5%, 2%'],
      );
      expect(grokCategoryDetails(const []), isEmpty);
    });

    test('grokWindow takes the reset from the window end, not the start', () {
      const now = 1782000000;
      final config = <int>[
        ..._float32Field(1, 100),
        ..._messageField(4, _varintField(1, now + 3600)),
        ..._messageField(5, _varintField(1, now + 7200)),
      ];
      final w = grokWindow(_messageField(1, config), now);
      expect(w, isNotNull);
      expect(w!.usedPercent, 100);
      expect(w.resetsAt, now + 7200);
    });

    test(
        'grokWindow rejects an out-of-bounds pool total without falling '
        'back to a breakdown percent', () {
      const now = 1782000000;
      final config = <int>[
        ..._messageField(7, [..._varintField(1, 5), ..._float32Field(2, 66)]),
        ..._float32Field(1, 100.5),
        ..._messageField(5, _varintField(1, now + 7200)),
      ];
      final w = grokWindow(_messageField(1, config), now);
      expect(w, isNull);
    });

    test('grokWindow accepts exact 0 and 100 percent boundaries', () {
      const now = 1782000000;
      for (final percent in [0.0, 100.0]) {
        final config = <int>[
          ..._float32Field(1, percent),
          ..._messageField(5, _varintField(1, now + 7200)),
        ];
        expect(
          grokWindow(_messageField(1, config), now)!.usedPercent,
          percent,
        );
      }
    });

    test('grokWindow keeps the anchored read despite trailing garbage', () {
      const now = 1782000000;
      final config = <int>[
        ..._messageField(7, [..._varintField(1, 5), ..._float32Field(2, 66)]),
        ..._float32Field(1, 73),
        ..._messageField(5, _varintField(1, now + 7200)),
      ];
      final w = grokWindow([..._messageField(1, config), 0xff], now);
      expect(w, isNotNull);
      expect(w!.usedPercent, 73);
      expect(w.resetsAt, now + 7200);
    });

    test('hostile length varints are rejected, not thrown', () {
      // A 9-byte length varint decodes near 2^62; an addition-form bounds
      // check would wrap negative and throw in sublist.
      final hostile = [0x0a, 255, 255, 255, 255, 255, 255, 255, 255, 0x7f];
      expect(grokWindow(hostile, 1782000000), isNull);
      expect((ProtoScan()..walk(hostile)).floats, isEmpty);
    });

    test('grokWindow falls back to the scan on malformed config bytes', () {
      // Field 1 wraps a truncated tag, so the anchored read fails; the
      // schema-less scan still finds the bare percent that follows.
      final msg = <int>[
        ..._messageField(1, [0x0d]),
        ..._float32Field(2, 41)
      ];
      final w = grokWindow(msg, 1782000000);
      expect(w, isNotNull);
      expect(w!.usedPercent, 41);
    });

    test('grokWindow treats omitted proto3 field 1 with windowEnd as 0% used',
        () {
      const now = 1782000000;
      final config = <int>[
        ..._messageField(4, _varintField(1, now - 3600)),
        ..._messageField(5, _varintField(1, now + 7200)),
        ..._messageField(7, [..._varintField(1, 5), ..._float32Field(2, 0.0)]),
      ];
      final w = grokWindow(_messageField(1, config), now);
      expect(w, isNotNull);
      expect(w!.label, 'weekly');
      expect(w.usedPercent, 0.0);
      expect(w.resetsAt, now + 7200);
    });

    test(
        'grokWindow fails closed when field 1 is omitted but field 7 has '
        'nonzero breakdown', () {
      const now = 1782000000;
      final config = <int>[
        ..._messageField(5, _varintField(1, now + 7200)),
        ..._messageField(7, [..._varintField(1, 5), ..._float32Field(2, 42)]),
      ];
      expect(grokWindow(_messageField(1, config), now), isNull);
    });

    test('ProtoScan walks nested messages', () {
      // field 1 (len-delimited) wrapping a float field
      final inner = _grokMessage(7.5, 1782000001);
      final outer = <int>[0x0a, inner.length, ...inner];
      final scan = ProtoScan()..walk(outer);
      expect(scan.firstPercent, 7.5);
      expect(scan.nearestFutureTimestamp(1782000000), 1782000001);
    });

    test('kiroWindows parses usageState with 100% credit exhaustion', () {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final state = {
        'usageBreakdowns': [
          {
            'currentUsage': 10000,
            'usageLimit': 10000,
            'percentageUsed': 100,
            'resetDate': '2026-07-01T00:00:00.000Z',
            'displayName': 'Credit',
          },
        ],
      };
      final ws = kiroWindows(state, now);
      expect(ws.length, 1);
      expect(ws.first.label, 'credit');
      expect(ws.first.percent, closeTo(100, 0.1));
      expect(ws.first.resetsAt, isNotNull);
    });

    test('kiroWindows keeps the window when resetDate is a numeric epoch', () {
      // A numeric resetDate previously hit an `as String?` cast that threw and
      // discarded every parseable window; parseReset now tolerates it.
      final ws = kiroWindows({
        'usageBreakdowns': [
          {
            'currentUsage': 5000,
            'usageLimit': 10000,
            'percentageUsed': 50,
            'resetDate': 1782088200,
            'displayName': 'Credit',
          },
        ],
      }, 1782000000);
      expect(ws.length, 1);
      expect(ws.first.percent, closeTo(50, 0.1));
      expect(ws.first.resetsAt, 1782088200);
    });

    test('kiroWindows ignores a reset-only breakdown sibling', () {
      const now = 1782000000;
      final ws = kiroWindows({
        'usageBreakdowns': [
          {
            'displayName': 'Credits',
            'percentageUsed': 82,
            'resetDate': now + 3600,
          },
          {
            'displayName': 'Bonus',
            'resetDate': now + 7200,
          },
        ],
      }, now);
      expect(ws, hasLength(1));
      expect(ws.single.label, 'credits');
      expect(ws.single.usedPercent, 82);
    });

    test('kiroWindows rejects invalid percent and negative count evidence', () {
      expect(
        kiroWindows({
          'usageBreakdowns': [
            {'percentageUsed': -1},
          ],
        }, 1782000000),
        isEmpty,
      );
      expect(
        kiroWindows({
          'usageBreakdowns': [
            {'currentUsage': -1, 'usageLimit': 100},
          ],
        }, 1782000000),
        isEmpty,
      );
      expect(
        kiroWindows({
          'usageBreakdowns': [
            {'percentageUsed': 0},
            {'percentageUsed': 100},
          ],
        }, 1782000000)
            .map((window) => window.usedPercent),
        [0, 100],
      );
    });
  });

  group('windsurf', () {
    const now = 1782000000;
    test('windsurfWindows handles daily/weekly remaining percent', () {
      final w = windsurfWindows({
        'daily_quota_remaining_percent': 35,
        'weekly_quota_remaining_percent': 80,
      }, now);
      expect(w.length, 2);
      expect(w[0].label, 'daily');
      expect(w[0].usedPercent, closeTo(65, 0.1));
      expect(w[1].label, 'weekly');
    });

    test('windsurfWindows falls back to messages/flow counters', () {
      final w = windsurfWindows({
        'usedMessages': 450,
        'messages': 500,
        'usedFlowActions': 10,
        'flowActions': 100,
      }, now);
      expect(
        w.any((e) => e.label == 'messages' && (e.usedPercent ?? 0) > 80),
        isTrue,
      );
      expect(
        w.any((e) => e.label == 'flow' && (e.usedPercent ?? 0) > 0),
        isTrue,
      );
    });

    test('windsurfWindows reads nested quotaUsage and is empty otherwise', () {
      final w = windsurfWindows({
        'quotaUsage': {
          'daily': {'used': 5, 'limit': 20},
        },
      }, now);
      expect(w.single.label, 'daily');
      expect(w.single.usedPercent, closeTo(25, 0.1));
      expect(windsurfWindows('not a map', now), isEmpty);
      expect(windsurfWindows(<String, Object?>{}, now), isEmpty);
    });

    test('windsurf rejects invalid percentages and negative counters', () {
      for (final invalid in <Object?>[
        -1,
        101,
        double.nan,
        double.infinity,
        true,
        <String, Object?>{},
      ]) {
        expect(
          windsurfWindows({
            'daily_quota_remaining_percent': invalid,
          }, now),
          isEmpty,
        );
      }
      expect(
        windsurfWindows({'usedMessages': -1, 'messages': 100}, now),
        isEmpty,
      );
      expect(
        windsurfWindows({'usedMessages': 101, 'messages': 100}, now)
            .single
            .usedPercent,
        100,
        reason: 'real overage is exhausted rather than invalid headroom',
      );
    });

    test('windsurf duplicate quota shapes keep the tightest pool', () {
      final windows = windsurfWindows({
        'dailyQuotaUsedPercent': 20,
        'quotaUsage': {
          'daily': {'usedPercent': 85},
        },
      }, now);
      expect(windows.single.label, 'daily');
      expect(windows.single.usedPercent, 85);
    });

    test('windsurf prefers pool-specific reset keys over generic root resets',
        () {
      final windows = windsurfWindows({
        'resetAt': '2026-06-21T01:00:00.000Z',
        'dailyUsedPercent': 20,
        'dailyResetAt': '2026-06-21T06:00:00.000Z',
        'weeklyUsedPercent': 40,
        'weeklyResetAt': '2026-06-28T00:00:00.000Z',
      }, now);
      final byLabel = {for (final w in windows) w.label: w};
      expect(
        byLabel['daily']!.resetsAt,
        DateTime.parse('2026-06-21T06:00:00.000Z').millisecondsSinceEpoch ~/
            1000,
      );
      expect(
        byLabel['weekly']!.resetsAt,
        DateTime.parse('2026-06-28T00:00:00.000Z').millisecondsSinceEpoch ~/
            1000,
      );
    });

    test('windsurf nested pool reset beats root pool and generic keys', () {
      final windows = windsurfWindows({
        'resetAt': '2026-06-21T01:00:00.000Z',
        'weeklyResetAt': '2026-06-27T00:00:00.000Z',
        'quotaUsage': {
          'weekly': {
            'usedPercent': 30,
            'resetsAt': '2026-06-29T12:00:00.000Z',
          },
        },
      }, now);
      expect(
        windows.single.resetsAt,
        DateTime.parse('2026-06-29T12:00:00.000Z').millisecondsSinceEpoch ~/
            1000,
      );
    });

    test('windsurf breakdown fallback preserves resetDate', () {
      final windows = windsurfWindows({
        'usageBreakdowns': [
          {
            'displayName': 'Credits',
            'currentUsage': 12,
            'usageLimit': 50,
            'resetDate': '2026-07-01T00:00:00.000Z',
          },
        ],
      }, now);
      expect(windows.single.label, 'credits');
      expect(windows.single.usedPercent, closeTo(24, 0.1));
      expect(
        windows.single.resetsAt,
        DateTime.parse('2026-07-01T00:00:00.000Z').millisecondsSinceEpoch ~/
            1000,
      );
    });
  });

  group('cursor', () {
    const now = 1782000000;
    test('cursorWindows reads a legacy persisted monthly usage pool', () {
      final w = cursorWindows({
        'monthlyUsage': {
          'usedCents': 1250,
          'includedCents': 2000,
          'currentPeriodEnd': '2026-07-01T00:00:00.000Z',
        },
      }, now);
      expect(w.single.label, 'monthly');
      expect(w.single.usedPercent, closeTo(62.5, 0.1));
      expect(w.single.resetsAt, isNotNull);
    });

    test('Cursor 3 plan metadata does not invent current quota pools', () {
      final windows = cursorWindows({
        'membershipType': 'ultra',
        'subscriptionStatus': 'active',
        'cursorModels': {'remaining': 80},
        'otherModels': {'remaining': 40},
      }, now);

      expect(windows, isEmpty);
    });

    test('cursorWindows reads usageBreakdowns', () {
      final w = cursorWindows({
        'usageBreakdowns': [
          {
            'currentUsage': 30,
            'usageLimit': 100,
            'displayName': 'Premium',
            'resetDate': '2026-07-01T00:00:00.000Z',
          },
        ],
      }, now);
      expect(w.single.label, 'premium');
      expect(w.single.usedPercent, closeTo(30, 0.1));
      expect(w.single.resetsAt, isNotNull);
    });

    test('cursorWindows falls back to planUsage and handles non-maps', () {
      final w = cursorWindows({
        'planUsage': {'used': 40, 'limit': 50},
      }, now);
      expect(w.single.label, 'monthly');
      expect(w.single.usedPercent, closeTo(80, 0.1));
      expect(cursorWindows('nope', now), isEmpty);
    });

    test('cursor rejects negative counters and keeps legitimate overage spent',
        () {
      expect(
        cursorWindows({
          'planUsage': {'used': -1, 'limit': 100},
        }, now),
        isEmpty,
      );
      expect(
        cursorWindows({
          'planUsage': {'used': 120, 'limit': 100},
        }, now)
            .single
            .usedPercent,
        100,
      );
      expect(
        cursorWindows({
          'usageBreakdowns': [
            {'percentageUsed': -5},
          ],
        }, now),
        isEmpty,
      );
    });

    test('cursor duplicate monthly shapes keep the tightest pool', () {
      final windows = cursorWindows({
        'used': 10,
        'limit': 100,
        'monthlyUsage': {'used': 90, 'limit': 100},
      }, now);
      expect(windows.single.usedPercent, 90);
    });
  });
}
