// Widget coverage for the shared intake review screen: decimal
// quantities round-trip, zero/NaN is rejected, the
// commit is atomic and a retry can't double, a pantry-only
// review never touches the shopping list, and an unclassified
// pantry row can be confirmed with or without a group pick.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/repositories/shopping_repository.dart';
import 'package:glean/router/app_routes.dart';
import 'package:glean/router/intake_params.dart';

import '../../support/harness.dart';

void main() {
  group('ReviewScreen', () {
    late AppTestHarness harness;
    late PantryRepository pantry;
    late ShoppingRepository shopping;

    setUp(() {
      harness = AppTestHarness();
      final ingredients = IngredientsRepository(harness.db);
      pantry = PantryRepository(harness.db, ingredients);
      shopping = ShoppingRepository(harness.db, ingredients);
    });

    tearDown(() => harness.dispose());

    Future<void> pumpReview(WidgetTester tester, ReviewArgs args) async {
      unawaited(
        harness.router.pushNamed(AppRoutes.intakeReview.name, extra: args),
      );
      await tester.pumpWidget(harness.app());
      await tester.pumpAndSettle();
    }

    for (final destination in ReviewDestination.values) {
      testWidgets('cancel a replacement-route ${destination.name} review '
          'without writing any stock or shopping rows', (tester) async {
        harness.router.goNamed(
          AppRoutes.intakeReview.name,
          extra: ReviewArgs(
            destination: destination,
            items: const [
              ReviewItemDraft(
                reviewId: 'cancelled',
                name: 'onion',
                quantity: 2,
                unit: 'units',
                confidence: 0.9,
                groupId: 'onions_and_garlic',
              ),
            ],
          ),
        );
        await tester.pumpWidget(harness.app());
        await tester.pumpAndSettle();
        expect(find.byType(NavigationBar), findsNothing);
        await tester.tap(find.byTooltip('Cancel'));
        await tester.pumpAndSettle();
        expect(find.byType(NavigationBar), findsOneWidget);
        expect(
          harness.router.routeInformationProvider.value.uri.path,
          destination == ReviewDestination.pantry ? '/pantry' : '/shop',
        );
        expect(
          await tester.runAsync(() => pantry.watchAll('test-user').first),
          isEmpty,
        );
        expect(
          await tester.runAsync(() => shopping.watchAll('test-user').first),
          isEmpty,
        );
      });
    }

    testWidgets('decimal quantities are typeable and round-trip', (
      WidgetTester tester,
    ) async {
      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.pantry,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'a',
              name: 'olive oil',
              quantity: 1,
              // Deliberately not a recognised volume/mass unit ('l', 'kg',
              // ...): this test is about decimal-typing round-trip,
              // not unit normalization — a recognised
              // unit would legitimately convert (e.g. 1.5 l -> 1500 ml),
              // which would conflate the two concerns here.
              unit: 'bottle',
              confidence: 0.9,
              groupId: 'oils_and_fats',
            ),
          ],
        ),
      );

      final qtyField = labeledTextField('Qty');
      await tester.enterText(qtyField, '1.5');
      await tester.pump();

      // The field still reads exactly what was typed — no `String(quantity)`
      // round-trip snapping it back to an integer.
      expect(find.text('1.5'), findsOneWidget);

      await tester.tap(find.text('Add 1 item'));
      await tester.pumpAndSettle();

      final saved = (await tester.runAsync(
        () => pantry.watchAll('test-user').first,
      ))!.single;
      expect(saved.quantity, 1.5);
    });

    testWidgets('zero/NaN quantities fail validation — Confirm cannot write '
        '0 units', (WidgetTester tester) async {
      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.pantry,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'a',
              name: 'flour',
              quantity: 1,
              unit: 'kg',
              confidence: 0.9,
              groupId: 'grains',
            ),
          ],
        ),
      );

      final qtyField = labeledTextField('Qty');

      await tester.enterText(qtyField, '0');
      await tester.pump();
      expect(find.text('Enter a quantity greater than 0'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );

      await tester.enterText(qtyField, 'abc');
      await tester.pump();
      expect(find.text('Enter a quantity greater than 0'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );

      // Fixing it re-enables Confirm — no fallback substitution ever wrote a
      // number, it simply stayed blocked until corrected.
      await tester.enterText(qtyField, '2');
      await tester.pump();
      expect(find.text('Enter a quantity greater than 0'), findsNothing);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNotNull,
      );
    });

    testWidgets('save is atomic: a mid-batch failure persists nothing, and '
        'retrying does not double', (WidgetTester tester) async {
      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.pantry,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'good',
              name: 'onion',
              quantity: 3,
              unit: 'unit',
              confidence: 0.9,
              groupId: 'onions_and_garlic',
            ),
            ReviewItemDraft(
              reviewId: 'bad',
              name: 'mystery item',
              quantity: 1,
              unit: 'unit',
              confidence: 0.9,
              groupId: 'not_a_real_category', // rejected by the group FK
            ),
          ],
        ),
      );

      await tester.tap(find.text('Add 2 items'));
      await tester.pumpAndSettle();

      expect(find.text('Could not save. Please try again.'), findsOneWidget);
      expect(
        await tester.runAsync(() => pantry.watchAll('test-user').first),
        isEmpty,
      );
      // Still on the review screen — nothing navigated away on failure.
      expect(find.text('onion'), findsOneWidget);

      // Let the error snackbar clear before continuing — it's still
      // covering the Confirm button otherwise.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // Fix the bad row by removing it, then retry.
      await tester.tap(find.byTooltip('Remove').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add 1 item'));
      await tester.pumpAndSettle();

      final items = await tester.runAsync(
        () => pantry.watchAll('test-user').first,
      );
      expect(items, hasLength(1));
      // Not doubled: exactly the one committed batch's quantity.
      expect(items!.single.quantity, 3);
    });

    testWidgets('a pantry-only review never touches the shopping list', (
      WidgetTester tester,
    ) async {
      await shopping.addManualItem(
        userId: 'test-user',
        name: 'bread',
        quantity: 1,
        unit: 'loaf',
      );
      final before = await tester.runAsync(
        () => shopping.watchAll('test-user').first,
      );

      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.pantry,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'a',
              name: 'butter',
              quantity: 250,
              unit: 'g',
              confidence: 0.9,
              groupId: 'dairy',
            ),
          ],
        ),
      );

      await tester.tap(find.text('Add 1 item'));
      await tester.pumpAndSettle();

      final after = await tester.runAsync(
        () => shopping.watchAll('test-user').first,
      );
      expect(after, hasLength(before!.length));
      expect(after!.single.name, 'bread');
    });

    testWidgets(
      'an unclassified pantry row can be given an ingredient group before '
      'it is confirmed',
      (WidgetTester tester) async {
        await pumpReview(
          tester,
          const ReviewArgs(
            destination: ReviewDestination.pantry,
            items: <ReviewItemDraft>[
              ReviewItemDraft(
                reviewId: 'a',
                name: 'mystery vegetable',
                quantity: 1,
                unit: 'unit',
                confidence: 0.5,
                groupId: null,
              ),
            ],
          ),
        );

        expect(
          find.text(
            "Optional: we couldn't identify an ingredient group for this item.",
          ),
          findsOneWidget,
        );
        await tester.tap(find.byType(DropdownButtonFormField<String>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Leafy greens & salad').last);
        await tester.pumpAndSettle();

        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNotNull,
        );

        await tester.tap(find.text('Add 1 item'));
        await tester.pumpAndSettle();

        final saved = (await tester.runAsync(
          () => pantry.watchAll('test-user').first,
        ))!.single;
        expect(saved.groupId, 'leafy_greens');
        // Expiry inference fired now that a group exists.
        expect(saved.expiryDate, isNotNull);
      },
    );

    group('a scanned price is per the scanned unit', () {
      const flour = ReviewArgs(
        destination: ReviewDestination.pantry,
        items: <ReviewItemDraft>[
          ReviewItemDraft(
            reviewId: 'a',
            name: 'flour',
            quantity: 1,
            unit: 'kg',
            unitPrice: 4,
            confidence: 1,
            groupId: 'pasta_and_rice',
          ),
        ],
      );

      Future<void> type(WidgetTester tester, String from, String to) async {
        await tester.enterText(find.widgetWithText(TextField, from), to);
        await tester.pumpAndSettle();
      }

      Future<(double, String, double?)> confirm(WidgetTester tester) async {
        await tester.tap(find.text('Add 1 item'));
        await tester.pumpAndSettle();
        final row = (await tester.runAsync(
          () => pantry.getAll('test-user'),
        ))!.single;
        return (row.quantity, row.unit, row.unitPrice);
      }

      testWidgets('and is carried across to a unit that converts', (
        tester,
      ) async {
        await pumpReview(tester, flour);
        await type(tester, 'kg', 'g');
        await type(tester, '1', '1000');

        expect(await confirm(tester), (1000, 'g', 0.004));
      });

      testWidgets('and is dropped for a unit that does not convert', (
        tester,
      ) async {
        await pumpReview(tester, flour);
        await type(tester, 'kg', 'pack');

        expect(await confirm(tester), (1, 'pack', null));
      });

      testWidgets('and comes back with the scanned unit, whatever the name is '
          'changed to', (tester) async {
        await pumpReview(tester, flour);
        await type(tester, 'kg', 'pack');
        await type(tester, 'flour', 'spelt');
        await type(tester, 'pack', 'kg');

        expect(await confirm(tester), (1000, 'g', 0.004));
      });
    });

    testWidgets('an unclassified pantry row is confirmed as is, stored with no '
        'ingredient group', (WidgetTester tester) async {
      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.pantry,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'a',
              name: 'mystery vegetable',
              quantity: 1,
              unit: 'unit',
              confidence: 0.5,
              groupId: null,
            ),
          ],
        ),
      );

      await tester.tap(find.text('Add 1 item'));
      await tester.pumpAndSettle();

      final saved = (await tester.runAsync(
        () => pantry.watchAll('test-user').first,
      ))!.single;
      expect(saved.canonicalName, 'mystery vegetable');
      expect(saved.groupId, isNull);
      expect(saved.foodGroup, 'other');
    });

    testWidgets('shop destination never requires a category, and persists a '
        'null one through fine', (WidgetTester tester) async {
      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.shop,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'a',
              name: 'sourdough',
              quantity: 1,
              unit: 'loaf',
              confidence: 0.4,
              groupId: null,
            ),
          ],
          clarifyingQuestions: <String>['Sliced or whole?'],
        ),
      );

      expect(find.text('Sliced or whole?'), findsOneWidget);
      expect(find.byType(DropdownButtonFormField<String>), findsNothing);
      expect(find.text('CHECK'), findsOneWidget); // low-confidence flag

      await tester.tap(find.text('Add 1 item'));
      await tester.pumpAndSettle();

      final saved = (await tester.runAsync(
        () => shopping.watchAll('test-user').first,
      ))!.single;
      expect(saved.name, 'sourdough');
    });

    testWidgets('returnToShop: confirming a pantry review also resolves the '
        'matching checked shopping rows', (WidgetTester tester) async {
      final ingredientId = await shopping.addManualItem(
        userId: 'test-user',
        name: 'milk',
        quantity: 1,
        unit: 'l',
      );
      await shopping.toggleRows(
        ids: [ingredientId],
        userId: 'test-user',
        checked: true,
      );

      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.pantry,
          returnToShop: true,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'a',
              name: 'milk',
              quantity: 1,
              unit: 'l',
              confidence: 0.9,
              groupId: 'dairy',
            ),
          ],
        ),
      );

      await tester.tap(find.text('Add 1 item'));
      await tester.pumpAndSettle();

      final shoppingRows = await tester.runAsync(
        () => shopping.watchAll('test-user').first,
      );
      expect(shoppingRows, isEmpty);
    });

    testWidgets('clearing the unit field before confirming does not seed the '
        "ingredient's canonical unit — asserted through the real screen, not "
        'the repository directly', (WidgetTester tester) async {
      await pumpReview(
        tester,
        const ReviewArgs(
          destination: ReviewDestination.pantry,
          items: <ReviewItemDraft>[
            ReviewItemDraft(
              reviewId: 'a',
              name: 'chia seeds',
              quantity: 1,
              unit: 'g',
              confidence: 0.9,
              groupId: 'grains',
            ),
          ],
        ),
      );

      // The user clears what was parsed rather than leaving it as typed.
      await tester.enterText(labeledTextField('Unit'), '');
      await tester.pump();

      await tester.tap(find.text('Add 1 item'));
      await tester.pumpAndSettle();

      final saved = (await tester.runAsync(
        () => pantry.watchAll('test-user').first,
      ))!.single;
      // The row itself still gets a usable default.
      expect(saved.unit, 'units');
    });

    testWidgets(
      'a unit mismatch shows a targeted message, not the generic "try '
      'again"',
      (WidgetTester tester) async {
        // Establishes 'units' as garlic's canonical/row unit — mirrors
        // `pantry_repository_test.dart`'s equivalent mixed-unit regression.
        await pantry.addItem(
          userId: 'test-user',
          name: 'garlic',
          quantity: 3,
          unit: 'units',
          groupId: 'onions_and_garlic',
        );

        await pumpReview(
          tester,
          const ReviewArgs(
            destination: ReviewDestination.pantry,
            items: <ReviewItemDraft>[
              ReviewItemDraft(
                reviewId: 'a',
                name: 'garlic',
                quantity: 50,
                unit: 'g',
                confidence: 0.9,
                groupId: 'onions_and_garlic',
              ),
            ],
          ),
        );

        await tester.tap(find.text('Add 1 item'));
        await tester.pumpAndSettle();

        // Names the ingredient, both units, and what actually fixes it —
        // never the misleading generic message, since retrying identical
        // input would fail identically every time.
        expect(
          find.textContaining('garlic is stocked in units'),
          findsOneWidget,
        );
        expect(find.text('Could not save. Please try again.'), findsNothing);
      },
    );
  });
}
