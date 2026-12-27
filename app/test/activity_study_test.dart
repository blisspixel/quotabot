import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quotabot/activity_study.dart';

void main() {
  test('study options accept either order and reject ambiguous variants', () {
    expect(studyOptions([]), (routeOnly: false, scale: null));
    for (final args in [
      ['--route-only', '--text-scale=1.5'],
      ['--text-scale=1.5', '--route-only'],
    ]) {
      expect(studyOptions(args), (routeOnly: true, scale: 1.5));
    }
    for (final args in [
      ['--route-only', '--route-only'],
      ['--text-scale=1.5', '--text-scale=2'],
      ['--unknown'],
    ]) {
      expect(() => studyOptions(args), throwsArgumentError);
    }
  });

  for (final baseline in [true, false]) {
    testWidgets(
      'first question records disclosure without answers, baseline=$baseline',
      (tester) async {
        var reads = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: ActivityStudy(
              routeOnly: baseline,
              read: () {
                reads++;
                return studyReport();
              },
            ),
          ),
        );
        await tester.tap(find.text('Start study'));
        await tester.pumpAndSettle();
        expect(reads, 0);
        if (baseline) {
          expect(find.text('Show activity'), findsNothing);
          expect(
            tester
                .widget<TextField>(find.byType(TextField))
                .focusNode!
                .hasFocus,
            isTrue,
          );
        } else {
          await tester.tap(find.text('Show activity'));
          await tester.pumpAndSettle();
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
        }
        await tester.enterText(find.byType(TextField), 'private guess');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(reads, baseline ? 0 : 1);
        await tester.tap(find.text('Show activity'));
        await tester.pumpAndSettle();
        expect(reads, 1);
        await tester.ensureVisible(find.byType(TextField));
        await tester.enterText(find.byType(TextField), 'unknown');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(
          find.textContaining(baseline ? 'route only' : 'optional activity'),
          findsOneWidget,
        );
        expect(
          find.textContaining(
            'opened during first question: ${baseline ? "no" : "yes"}',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('Route: incorrect'), findsOneWidget);
        expect(find.textContaining('Activity: correct'), findsOneWidget);
        expect(find.textContaining('private guess'), findsNothing);
      },
    );
  }

  test('study fixtures retain the CLI dates, coverage and separate scopes', () {
    final report = studyReport();
    final machine = report.rows.singleWhere((row) => row.scope == 'machine');
    final account = report.rows.singleWhere((row) => row.scope == 'account');
    expect(machine.days.keys, studyDates);
    expect(machine.days['2026-11-28'], 12345678);
    expect(machine.days['2026-11-27'], 0);
    expect(account.days.containsKey('2026-12-01'), isFalse);
    expect(account.week, isNull);
    expect(report.excluded['grok'], 'previous_day');
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('route, disclosure and keyboard return at scale $scale', (
      tester,
    ) async {
      var reads = 0;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: ActivityStudy(
            read: () {
              reads++;
              return studyReport();
            },
          ),
        ),
      );
      Future<void> submit(String answer) async {
        await tester.ensureVisible(find.byType(TextField));
        await tester.enterText(find.byType(TextField), answer);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('Start study'));
      await tester.pumpAndSettle();
      expect(find.textContaining('63% free'), findsOneWidget);
      expect(reads, 0);
      await submit('Codex');
      expect(reads, 0);
      await tester.ensureVisible(find.text('Show activity'));
      await tester.tap(find.text('Show activity'));
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(find.textContaining('12,345,678'), findsOneWidget);
      expect(find.textContaining('2026-12-01'), findsOneWidget);
      expect(
        find.text(scale == 1 ? 'Unknown' : 'cursor (account): Unknown'),
        findsOneWidget,
      );
      expect(find.textContaining('Grok omitted'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final button = tester.widget<OutlinedButton>(find.byType(OutlinedButton));
      expect(button.focusNode!.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(find.text('Hide activity'), findsOneWidget);
      await submit('unknown');
      expect(find.textContaining('Route: correct'), findsOneWidget);
      expect(find.textContaining('Activity: correct'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
