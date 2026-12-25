// The sheet that asks what one pack or unit comes to, from every screen that puts stock into the Pantry.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/repositories/shopping_repository.dart';
import 'package:glean/data/providers/repository_providers.dart';
import 'package:glean/router/app_routes.dart';
import 'package:glean/router/intake_params.dart';

import '../../support/harness.dart';

ReviewItemDraft _draft(
  String name,
  double quantity,
  String unit,
  String group, {
  List<int> sourceRowIds = const [],
}) => ReviewItemDraft(
  reviewId: name,
  name: name,
  quantity: quantity,
  unit: unit,
  confidence: 1,
  groupId: group,
  sourceRowIds: sourceRowIds,
);

void main() {
  late AppTestHarness harness;
  PantryRepository pantry() => harness.container.read(pantryRepositoryProvider);
  ShoppingRepository shopping() =>
      harness.container.read(shoppingRepositoryProvider);

  setUp(() => harness = AppTestHarness());
  tearDown(() => harness.dispose());

  Future<List<(String, double, String)>> held(WidgetTester tester) async => [
    for (final row in (await tester.runAsync(
      () => pantry().getAll('test-user'),
    ))!)
      (row.canonicalName, row.quantity, row.unit),
  ];

  Future<void> review(
    WidgetTester tester,
    List<ReviewItemDraft> items, {
    bool fromReceipt = false,
    bool fromCheckedItems = false,
  }) async {
    // Lets the last add's snack bar leave, so it does not cover the button.
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    unawaited(
      harness.router.pushNamed(
        AppRoutes.intakeReview.name,
        extra: ReviewArgs(
          destination: ReviewDestination.pantry,
          items: items,
          fromReceipt: fromReceipt,
          fromCheckedItems: fromCheckedItems,
        ),
      ),
    );
    await tester.pumpWidget(harness.app());
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Finder sheet() => find.byKey(const Key('sizes.sheet'));
  Finder confirm() => find.byKey(const Key('sizes.confirm'));
  Finder field(int i) => find.byKey(Key('sizes.field.$i'));
  bool enabled(WidgetTester tester) =>
      tester.widget<FilledButton>(confirm()).onPressed != null;

  final halloumi = _draft('halloumi', 2, 'pack', 'grains');

  gleanWidgetTest('nothing unknown saves at once', (tester) async {
    await review(tester, [_draft('rice', 500, 'g', 'pasta_and_rice')]);
    await tap(tester, find.text('Add 1 item'));
    expect(sheet(), findsNothing);
    expect(await held(tester), [('rice', 500, 'g')]);
  });

  gleanWidgetTest('lists only the rows that need a size and waits for every '
      'one', (tester) async {
    await review(tester, [
      _draft('rice', 500, 'g', 'pasta_and_rice'),
      halloumi,
      _draft('falafel mix', 1, 'box', 'grains'),
    ]);
    await tap(tester, find.text('Add 3 items'));
    expect(find.text('2 items need a size'), findsOneWidget);
    expect(find.text('1 pack is'), findsOneWidget);
    expect(
      find.descendant(of: sheet(), matching: find.text('rice')),
      findsNothing,
    );
    expect(enabled(tester), isFalse);
    await tester.enterText(field(0), '225');
    await tester.pump();
    expect(enabled(tester), isFalse);
    await tester.enterText(field(1), '0');
    await tester.pump();
    expect(enabled(tester), isFalse);
    await tester.enterText(field(1), '180');
    await tester.pump();
    await tap(tester, confirm());
    expect(
      await held(tester),
      unorderedEquals([
        ('halloumi', 450, 'g'),
        ('falafel mix', 180, 'g'),
        ('rice', 500, 'g'),
      ]),
    );
  });

  gleanWidgetTest('a size given once is not asked for again', (tester) async {
    await review(tester, [halloumi]);
    await tap(tester, find.text('Add 1 item'));
    expect(find.text('1 item needs a size'), findsOneWidget);
    await tester.enterText(field(0), '225');
    await tester.pump();
    await tap(tester, confirm());
    await review(tester, [halloumi]);
    await tap(tester, find.text('Add 1 item'));
    expect(sheet(), findsNothing);
    expect(await held(tester), [('halloumi', 900, 'g')]);
  });

  gleanWidgetTest('closing the sheet saves nothing and keeps the screen', (
    tester,
  ) async {
    await review(tester, [halloumi]);
    await tap(tester, find.text('Add 1 item'));
    await tester.enterText(field(0), '225');
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expect(sheet(), findsNothing);
    expect(find.text('Review items'), findsOneWidget);
    expect(await held(tester), isEmpty);
    await tap(tester, find.text('Add 1 item'));
    expect(sheet(), findsOneWidget, reason: 'the size was not kept either');
  });

  gleanWidgetTest("a receipt's count of a small piece offers the piece first", (
    tester,
  ) async {
    await tester.runAsync(() async {
      await harness.db.customStatement(
        'INSERT INTO catalogue_items (id, name, group_id, form, source, '
        "stock_amount_per_unit) VALUES ('sausages', 'sausages', 'red_meat', "
        "'fresh', 'seed', '{\"units\":57}')",
      );
      await harness.db.customStatement(
        "INSERT INTO catalogue_aliases (key, name, item_id) VALUES ('sausages', 'sausages', "
        "'sausages')",
      );
    });
    final sausages = [_draft('sausages', 1, 'units', 'red_meat')];
    await review(tester, sausages, fromReceipt: true);
    await tap(tester, find.text('Add 1 item'));
    expect(find.text('1 sausage, 57 g'), findsOneWidget);
    expect(find.text('A pack of'), findsOneWidget);
    expect(enabled(tester), isFalse);
    await tap(tester, find.text('1 sausage, 57 g'));
    await tap(tester, confirm());
    expect(await held(tester), [('sausages', 1, 'units')]);
    await review(tester, sausages, fromReceipt: true);
    await tap(tester, find.text('Add 1 item'));
    expect(sheet(), findsNothing);
  });

  gleanWidgetTest('Done shopping asks, and its Undo keeps the size', (
    tester,
  ) async {
    final row = (await tester.runAsync(
      () => shopping().addManualItem(
        userId: 'test-user',
        name: 'halloumi',
        quantity: 2,
        unit: 'pack',
      ),
    ))!;
    final items = [
      _draft('halloumi', 2, 'pack', 'grains', sourceRowIds: [row]),
    ];
    await review(tester, items, fromCheckedItems: true);
    await tap(tester, find.text('Add 1 item'));
    await tester.enterText(field(0), '225');
    await tester.pump();
    await tap(tester, confirm());
    expect(await held(tester), [('halloumi', 450, 'g')]);
    await tap(tester, find.text('Undo'));
    expect(await held(tester), isEmpty);
    await review(tester, items, fromCheckedItems: true);
    await tap(tester, find.text('Add 1 item'));
    expect(sheet(), findsNothing);
  });

  gleanWidgetTest('manual entry asks before adding', (tester) async {
    unawaited(harness.router.pushNamed(AppRoutes.intakeManualEntry.name));
    await tester.pumpWidget(harness.app());
    await tester.pumpAndSettle();
    await tester.enterText(labeledTextField('Ingredient name'), 'celeriac');
    await tester.enterText(labeledTextField('Quantity'), '2');
    await tap(tester, find.widgetWithText(ChoiceChip, 'units'));
    await tap(tester, find.byType(DropdownButtonFormField<String>));
    await tap(tester, find.text('Root veg').last);
    await tap(tester, find.text('Add to pantry').last);
    expect(find.text('1 unit is'), findsOneWidget);
    expect(await held(tester), isEmpty);
    await tester.enterText(field(0), '5');
    await tester.pump();
    await tap(tester, confirm());
    expect(await held(tester), [('celeriac', 2, 'units')]);
  });

  gleanWidgetTest('the edit sheet asks before saving a pack', (tester) async {
    await tester.runAsync(
      () => pantry().addItem(
        userId: 'test-user',
        name: 'halloumi',
        quantity: 200,
        unit: 'g',
        groupId: 'grains',
      ),
    );
    await harness.pumpAt(tester, AppRoutes.pantry.path);
    await tester.pumpAndSettle();
    await tap(tester, find.text('halloumi'));
    await tester.enterText(labeledTextField('Quantity'), '3');
    await tester.enterText(labeledTextField('Unit'), 'pack');
    await tap(tester, find.text('Save'));
    await tester.enterText(field(0), '225');
    await tester.pump();
    await tap(tester, confirm());
    expect(find.byType(BottomSheet), findsNothing);
    expect(await held(tester), [('halloumi', 675, 'g')]);
  });

  gleanWidgetTest('fits a phone at double text size with the keyboard open', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await review(tester, [
      halloumi,
      _draft('falafel mix', 1, 'box', 'grains'),
      _draft('buckwheat groats', 1, 'bag', 'grains'),
    ]);
    await tap(tester, find.textContaining('Add 3 items'));
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      tester.getBottomLeft(confirm()).dy,
      lessThanOrEqualTo(844 - 336),
      reason: 'the button stays above the keyboard',
    );
    for (var i = 0; i < 3; i++) {
      await tester.ensureVisible(field(i));
      await tester.enterText(field(i), '200');
    }
    await tester.pumpAndSettle();
    await tap(tester, confirm());
    expect(tester.takeException(), isNull);
    expect(await held(tester), hasLength(3));
  });
}
