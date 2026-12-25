// The bottom sheets' buttons stay clear of the system navigation bar.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/design_system/design_system.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/providers/repository_providers.dart';
import 'package:glean/features/pantry/widgets/quantity_edit_sheet.dart';
import 'package:glean/features/pantry/widgets/size_sheet.dart';
import 'package:glean/router/app_routes.dart';

import '../../support/harness.dart';

const double _height = 844;
const double _keyboard = 336;

void main() {
  // A phone with 3-button navigation (48) or a gesture handle (24) below the app.
  void phone(WidgetTester tester, double bar) {
    tester.view.physicalSize = const Size(390, _height);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(bottom: bar);
    tester.view.viewPadding = FakeViewPadding(bottom: bar);
    addTearDown(tester.view.reset);
  }

  // As the platform reports it: the keyboard covers the navigation bar, so no padding is left under it.
  Future<void> openKeyboard(WidgetTester tester) async {
    tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
    tester.view.padding = FakeViewPadding.zero;
    await tester.pumpAndSettle();
  }

  for (final (name, bar) in [('3-button', 48.0), ('gesture', 24.0)]) {
    testWidgets('the size sheet button clears $name navigation, with and '
        'without the keyboard', (tester) async {
      phone(tester, bar);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(
                SizeSheet.ask(context, const [
                  SizeQuestion(
                    name: 'halloumi',
                    groupId: 'grains',
                    unit: 'pack',
                    answerUnit: 'g',
                  ),
                ], actionLabel: 'Add 1 item'),
              ),
              child: const Text('open'),
            ),
          ),
          theme: gleanLightTheme,
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final confirm = find.byKey(const Key('sizes.confirm'));
      expect(
        tester.getBottomLeft(confirm).dy,
        lessThanOrEqualTo(_height - bar),
      );

      await openKeyboard(tester);
      final double bottom = tester.getBottomLeft(confirm).dy;
      expect(bottom, lessThanOrEqualTo(_height - _keyboard));
      expect(
        bottom,
        greaterThan(_height - _keyboard - bar),
        reason: 'no gap for a bar the keyboard covers',
      );
    });

    gleanWidgetTest('the pantry edit sheet buttons clear $name navigation', (
      tester,
    ) async {
      final harness = AppTestHarness();
      addTearDown(harness.dispose);
      phone(tester, bar);
      await tester.runAsync(
        () => harness.container
            .read(pantryRepositoryProvider)
            .addItem(
              userId: 'test-user',
              name: 'halloumi',
              quantity: 200,
              unit: 'g',
              groupId: 'grains',
            ),
      );
      await harness.pumpAt(tester, AppRoutes.pantry.path);
      await tester.pumpAndSettle();
      await tester.tap(find.text('halloumi'));
      await tester.pumpAndSettle();
      expect(find.byType(QuantityEditSheet), findsOneWidget);
      expect(
        tester.getBottomLeft(find.text('Cancel')).dy,
        lessThan(_height - bar),
      );
    });
  }
}
