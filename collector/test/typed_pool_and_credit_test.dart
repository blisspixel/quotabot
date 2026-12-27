import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/collector.dart';
import 'package:test/test.dart';

void main() {
  group('Typed shared pool enums and CreditBalance', () {
    test('pool enums round-trip wire values and fail closed on unknown', () {
      for (final value in PoolScope.values) {
        expect(PoolScope.fromWire(value.wireName), value);
        expect(PoolScope.wireValues, contains(value.wireName));
      }
      expect(PoolScope.fromWire('invalid_scope'), PoolScope.unknown);
      expect(PoolScope.fromWire(null), PoolScope.unknown);

      for (final value in PoolMeterType.values) {
        expect(PoolMeterType.fromWire(value.wireName), value);
        expect(PoolMeterType.wireValues, contains(value.wireName));
      }
      expect(PoolMeterType.fromWire('tokens'), PoolMeterType.unknown);

      for (final value in ConsumptionPredictability.values) {
        expect(ConsumptionPredictability.fromWire(value.wireName), value);
        expect(ConsumptionPredictability.wireValues, contains(value.wireName));
      }
      expect(
        ConsumptionPredictability.fromWire('magic'),
        ConsumptionPredictability.unknown,
      );

      for (final value in PaidContinuationMode.values) {
        expect(PaidContinuationMode.fromWire(value.wireName), value);
        expect(PaidContinuationMode.wireValues, contains(value.wireName));
      }
      expect(
          PaidContinuationMode.fromWire('auto'), PaidContinuationMode.unknown);
    });

    test('CreditBalance.tryFromJson parses valid objects and fails closed', () {
      final valid = CreditBalance.tryFromJson({
        'amount': 0,
        'unit': ' USD ',
        'currency': 'USD',
        'scope': 'key_scoped',
        'meter_type': 'prepaid_currency',
        'paid_continuation': 'bounded_prepaid',
        'source': 'openrouter_key',
        'as_of': 1700000100,
        'expires_at': 1700100000,
        'spend_class': 'paid_api',
      });
      expect(valid, isNotNull);
      expect(valid!.amount, 0.0);
      expect(valid.unit, 'USD');
      expect(valid.currency, 'USD');
      expect(valid.scope, PoolScope.keyScoped);
      expect(valid.meterType, PoolMeterType.prepaidCurrency);
      expect(valid.paidContinuation, PaidContinuationMode.boundedPrepaid);
      expect(valid.expiresAt, 1700100000);
      expect(CreditBalance.tryFromJson(valid.toJson()), valid);

      final base = valid.toJson();
      expect(CreditBalance.tryFromJson(null), isNull);
      expect(CreditBalance.tryFromJson({...base, 'amount': -0.01}), isNull);
      expect(
        CreditBalance.tryFromJson({...base, 'amount': double.nan}),
        isNull,
      );
      expect(
        CreditBalance.tryFromJson({...base, 'amount': double.infinity}),
        isNull,
      );
      expect(CreditBalance.tryFromJson({...base, 'amount': '10'}), isNull);
      expect(CreditBalance.tryFromJson({...base, 'unit': '   '}), isNull);
      expect(CreditBalance.tryFromJson({...base, 'currency': 'usd'}), isNull);
      expect(CreditBalance.tryFromJson({...base, 'currency': 'US'}), isNull);
      expect(CreditBalance.tryFromJson({...base, 'as_of': 0}), isNull);
      expect(CreditBalance.tryFromJson({...base, 'expires_at': 0}), isNull);
      expect(CreditBalance.tryFromJson({...base, 'source': ''}), isNull);
      expect(CreditBalance.tryFromJson({...base, 'spend_class': ''}), isNull);

      final unknownEnum = CreditBalance.tryFromJson({
        ...base,
        'scope': 'future_scope',
        'meter_type': 'future_meter',
        'paid_continuation': 'future_mode',
      });
      expect(unknownEnum, isNotNull);
      expect(unknownEnum!.scope, PoolScope.unknown);
      expect(unknownEnum.meterType, PoolMeterType.unknown);
      expect(unknownEnum.paidContinuation, PaidContinuationMode.unknown);
    });

    test('ProviderQuota preserves creditBalance cleanly and validates schema',
        () {
      const now = 1798346800;
      final credit = const CreditBalance(
        amount: 2173.5,
        unit: 'credits\x1b[31m',
        scope: PoolScope.accountWide,
        meterType: PoolMeterType.mediaCredits,
        paidContinuation: PaidContinuationMode.unknown,
        source: 'higgsfield_cli',
        asOf: now,
        spendClass: 'status_only',
      );
      final quota = ProviderQuota(
        provider: 'higgsfield',
        displayName: 'Higgsfield',
        account: 'user@example.com',
        plan: 'ultra',
        asOf: now,
        ok: true,
        status: '2,173.5 credits remaining (ultra)',
        windows: const [],
        sourceClass: ProviderSourceClass.statusOnly,
        creditBalance: credit,
      );

      final sanitized = sanitizeProviderQuota(quota);
      expect(sanitized.creditBalance, isNotNull);
      expect(sanitized.creditBalance!.unit, 'credits[31m');
      expect(sanitized.creditBalance!.amount, 2173.5);

      final roundTripped = ProviderQuota.fromJson(sanitized.toJson());
      expect(roundTripped.creditBalance, sanitized.creditBalance);
      expect(roundTripped.asStale('cached').creditBalance,
          sanitized.creditBalance);
      expect(
        roundTripped.asProviderDriftQuarantine('drift', now + 10).creditBalance,
        isNull,
      );

      final snapshot = {
        'schema': quotabotV1SchemaId,
        'generated_at': now,
        'providers': [sanitized.toJson()],
      };
      expect(validateQuotabotV1Snapshot(snapshot), isEmpty);

      final badSnapshot = {
        'schema': quotabotV1SchemaId,
        'generated_at': now,
        'providers': [
          {
            ...sanitized.toJson(),
            'credit_balance': {
              ...sanitized.creditBalance!.toJson(),
              'amount': -5,
            },
          },
        ],
      };
      expect(validateQuotabotV1Snapshot(badSnapshot), isNotEmpty);

      final localWithCredit = ProviderQuota(
        provider: 'ollama',
        displayName: 'Ollama',
        account: '1 model',
        asOf: now,
        kind: ProviderQuotaKind.local,
        sourceClass: ProviderSourceClass.localRuntime,
        creditBalance: sanitized.creditBalance,
      );
      expect(localWithCredit.sourceClassViolation, isNotNull);
    });

    test('credit_balance never routes or counts as included quota headroom',
        () {
      const now = 1798346800;
      final paidOnly = ProviderQuota(
        provider: 'higgsfield',
        displayName: 'Higgsfield',
        account: 'user@example.com',
        asOf: now,
        ok: true,
        status: '3,000 credits remaining',
        windows: const [],
        sourceClass: ProviderSourceClass.statusOnly,
        creditBalance: const CreditBalance(
          amount: 3000,
          unit: 'credits',
          scope: PoolScope.accountWide,
          meterType: PoolMeterType.mediaCredits,
          paidContinuation: PaidContinuationMode.boundedPrepaid,
          source: 'higgsfield_cli',
          asOf: now,
          spendClass: 'status_only',
        ),
      );
      final local = ProviderQuota(
        provider: 'ollama',
        displayName: 'Ollama',
        account: '1 model',
        asOf: now,
        kind: ProviderQuotaKind.local,
        sourceClass: ProviderSourceClass.localRuntime,
        ok: true,
        active: true,
        models: const [ModelInfo(id: 'qwen3:8b', local: true, loaded: true)],
      );

      final decision = decide([paidOnly], now);
      expect(decision.recommended, isNull);
      expect(decision.alertsBelow(20), isEmpty);
      expect(suggestRoute([paidOnly], now).recommended, isNull);
      expect(
        decide(
          [paidOnly, local],
          now,
          context: const DecisionContext(quotaStretch: true),
        ).recommended?.provider,
        'ollama',
      );
    });
  });
}
