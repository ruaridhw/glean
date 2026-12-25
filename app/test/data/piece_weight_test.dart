// What a household sees when the catalogue knows what one piece of an ingredient weighs.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:glean/api/api.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/repositories/catalogue_repository.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/repositories/plan_repository.dart';
import 'package:glean/data/repositories/recipes_repository.dart';
import 'package:glean/data/repositories/shopping_repository.dart';
import 'package:glean/features/shop/presentation.dart';

import 'fixture.dart';

typedef Line = (String, double, String);

Map<String, Object?> _item(
  String name,
  Map<String, num>? amounts, {
  String group = 'onions_and_garlic',
}) => {
  'id': name,
  'name': name,
  'group': group,
  'form': 'fresh',
  'overrides': <String, Object?>{},
  'density_g_per_ml': null,
  'source': 'seed',
  'stock_amount_per_unit': ?amounts,
};

CatalogueSyncResponse _catalogue(List<Map<String, Object?>> items) =>
    CatalogueSyncResponse.fromJson({
      'version': 1,
      'groups': jsonDecode(
        File('test/data/fixtures/catalogue_groups.json').readAsStringSync(),
      ),
      'items': items,
      'aliases': [
        for (final item in items)
          {'key': item['name'], 'name': item['name'], 'item_id': item['id']},
      ],
    });

void main() {
  late GleanDatabase db;
  late PantryRepository pantry;
  late RecipesRepository recipes;
  late PlanRepository plan;
  late ShoppingRepository shopping;
  const userId = 'user-a';

  setUp(() async {
    db = createTestDatabase();
    final ingredients = IngredientsRepository(db);
    pantry = PantryRepository(db, ingredients);
    recipes = RecipesRepository(db, ingredients);
    plan = PlanRepository(db, pantry);
    shopping = ShoppingRepository(db, ingredients);
    await CatalogueRepository(db).applyChanges(
      _catalogue([
        _item('onion', {'units': 150}),
        _item('garlic', {'units': 50, 'clove': 5}),
        _item('leek', null),
      ]),
      now: DateTime.utc(2026, 10, 15),
      fullSync: true,
    );
  });

  tearDown(() => db.close());

  Future<void> stock(
    String name,
    double quantity,
    String unit, {
    double? unitPrice,
  }) => pantry.addItem(
    userId: userId,
    name: name,
    quantity: quantity,
    unit: unit,
    groupId: 'onions_and_garlic',
    unitPrice: unitPrice,
  );

  Future<int> planned(List<Line> lines) async {
    final recipeId = await recipes.save(
      userId: userId,
      title: 'Soup',
      ingredients: [
        for (final (name, quantity, unit) in lines)
          SaveRecipeIngredient(
            canonicalName: name,
            quantity: quantity,
            unit: unit,
          ),
      ],
    );
    final entryId = await plan.addEntry(
      userId: userId,
      recipeId: recipeId,
      recipeTitle: 'Soup',
      servings: 1,
    );
    await shopping.addGapsForRecipe(
      userId: userId,
      recipeId: recipeId,
      servings: 1,
      sourceMealPlanEntryId: entryId,
    );
    return entryId;
  }

  Future<List<String>> list() async => [
    for (final item in await shopping.watchAll(userId).first)
      formatShoppingItemLabel(item),
  ];

  Future<List<(String, double, String)>> held() async => [
    for (final row in await pantry.getAll(userId))
      (row.canonicalName, row.quantity, row.unit),
  ];

  test('stock by weight covers a recipe that counts pieces', () async {
    await stock('onion', 600, 'g');
    await planned([('onion', 2, 'pcs')]);
    expect(await list(), isEmpty);
  });

  test('stock by the piece covers a recipe that weighs', () async {
    await stock('onion', 2, 'units');
    await planned([('onion', 0.3, 'kg')]);
    expect(await list(), isEmpty);
  });

  test('a short count is listed as what is still missing', () async {
    await stock('onion', 150, 'g');
    await planned([('onion', 3, 'pcs')]);
    expect(await list(), ['onion · 2 units']);
  });

  test('cloves and bulbs of one meal are one row', () async {
    await planned([('garlic', 2, 'clove'), ('garlic', 1, 'pcs')]);
    expect(await list(), ['garlic · 12 cloves']);
  });

  test('cloves and bulbs of two meals are one row', () async {
    await planned([('garlic', 1, 'pcs')]);
    await planned([('garlic', 2, 'clove')]);
    expect(await list(), ['garlic · 12 cloves']);
  });

  test('a slice of something is not a whole one', () async {
    await stock('onion', 600, 'g');
    await planned([('onion', 2, 'slices')]);
    expect(await list(), ['onion · 2 slices']);
  });

  test('a weighed line and a counted line meet in the weight', () async {
    await planned([('onion', 1, 'pcs'), ('onion', 100, 'g')]);
    expect(await list(), ['onion · 250 g']);
  });

  test('cooking takes pieces off stock held by weight, and undo returns '
      'them', () async {
    await stock('onion', 600, 'g', unitPrice: 0.002);
    final entryId = await planned([('onion', 2, 'pcs')]);

    expect(await plan.markCooked(entryId: entryId, userId: userId), isEmpty);
    expect(await held(), [('onion', 300, 'g')]);

    await plan.undoCooked(entryId: entryId, userId: userId);
    expect(await held(), [('onion', 600, 'g')]);
  });

  test('cooking takes cloves off a bulb', () async {
    await stock('garlic', 1, 'units');
    final entryId = await planned([('garlic', 2, 'clove')]);
    await plan.markCooked(entryId: entryId, userId: userId);
    expect(await held(), [('garlic', 0.8, 'units')]);
  });

  test('a new row bought as a count stays a count', () async {
    await stock('onion', 2, 'pcs');
    await stock('garlic', 3, 'cloves');
    expect(
      await held(),
      unorderedEquals([('onion', 2, 'units'), ('garlic', 3, 'clove')]),
    );
  });

  test('a count bought onto weighed stock is added by weight', () async {
    await stock('onion', 300, 'g', unitPrice: 0.002);
    await stock('onion', 2, 'units', unitPrice: 0.45);
    expect(await held(), [('onion', 600, 'g')]);
    final row = (await pantry.getAll(userId)).single;
    expect(row.unitPrice, closeTo(0.003, 1e-12));
  });

  test('Done shopping with cloves and bulbs of garlic makes one row, and undo '
      'clears it', () async {
    final receipt = await pantry.addItemsWithReceipt(
      userId: userId,
      items: const [
        PantryItemInput(
          name: 'garlic',
          quantity: 2,
          unit: 'clove',
          groupId: 'onions_and_garlic',
        ),
        PantryItemInput(
          name: 'garlic',
          quantity: 1,
          unit: 'units',
          groupId: 'onions_and_garlic',
        ),
      ],
    );
    expect(await held(), [('garlic', 12, 'clove')]);

    await pantry.undoAdditions(userId: userId, receipt: receipt);
    expect(await held(), isEmpty);
  });

  test('an edit from a count to grams keeps the price of the stock', () async {
    await stock('onion', 2, 'units', unitPrice: 0.3);
    final row = (await pantry.getAll(userId)).single;
    await pantry.updateItem(
      id: row.id,
      userId: userId,
      quantity: 300,
      unit: 'g',
    );
    final edited = (await pantry.getAll(userId)).single;
    expect(edited.unitPrice, closeTo(0.002, 1e-12));
  });

  test('an item without a piece weight still cannot mix counts and '
      'weights', () async {
    await stock('leek', 300, 'g');
    await planned([('leek', 1, 'pcs')]);
    expect(await list(), ['leek · 1 unit']);
    await expectLater(
      stock('leek', 1, 'units'),
      throwsA(isA<PantryUnitMismatchException>()),
    );
  });
}
