// A perishable held as a count or a pack is the pack it was bought in: cooking records that it was used, and the
// shopping list treats it as enough for a recipe that asks for a count or part of it.
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/repositories/plan_repository.dart';
import 'package:glean/data/repositories/recipes_repository.dart';
import 'package:glean/data/repositories/shopping_repository.dart';

import 'fixture.dart';

void main() {
  late GleanDatabase db;
  late PantryRepository pantry;
  late RecipesRepository recipes;
  late PlanRepository plan;
  late ShoppingRepository shopping;
  const userId = 'user-a';

  setUp(() {
    db = createTestDatabase();
    final ingredients = IngredientsRepository(db);
    pantry = PantryRepository(db, ingredients);
    recipes = RecipesRepository(db, ingredients);
    plan = PlanRepository(db, pantry);
    shopping = ShoppingRepository(db, ingredients);
  });

  tearDown(() => db.close());

  Future<void> stock(String name, double quantity, String unit, String group) =>
      pantry.addItem(
        userId: userId,
        name: name,
        quantity: quantity,
        unit: unit,
        groupId: group,
      );

  Future<List<(double, String)>> held() async => [
    for (final row in await pantry.getAll(userId)) (row.quantity, row.unit),
  ];

  // Plans a dinner needing [quantity] of [unit] and returns its entry.
  Future<int> planned(String name, double quantity, String unit) async {
    final recipeId = await recipes.save(
      userId: userId,
      title: 'Supper',
      ingredients: [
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
      recipeTitle: 'Supper',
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

  Future<List<(double?, String?)>> listed() async => [
    for (final item in await shopping.watchAll(userId).first)
      (item.quantity, item.unit),
  ];

  const counts = [
    'units',
    'pieces',
    'leaves',
    'sprigs',
    'slices',
    'bunch',
    'handful',
  ];

  for (final held_ in ['units', 'pack', 'bag', 'box', 'bunch']) {
    for (final needed in counts) {
      test('cooking $needed of a perishable held as $held_ only records its '
          'use, and it is not listed to buy', () async {
        await stock('bay leaves', 1, held_, 'fresh_herbs');
        final entryId = await planned('bay leaves', 2, needed);
        expect(await listed(), isEmpty);

        final untouched = await plan.markCooked(
          entryId: entryId,
          userId: userId,
        );

        expect(untouched, isEmpty);
        expect(await held(), [(1, held_)]);
        expect((await pantry.getAll(userId)).single.lastUsedAt, isNotNull);
        await plan.undoCooked(entryId: entryId, userId: userId);
        expect(await held(), [(1, held_)]);
      });
    }
  }

  test('a perishable held in millilitres still has a measured amount taken '
      'from it', () async {
    await stock('milk', 1, 'l', 'dairy');
    final entryId = await planned('milk', 200, 'ml');
    await plan.markCooked(entryId: entryId, userId: userId);
    expect(await held(), [(800, 'ml')]);
  });

  test('a whole pack of a perishable is still used up', () async {
    await stock('spinach', 2, 'bag', 'leafy_greens');
    final entryId = await planned('spinach', 1, 'bag');
    await plan.markCooked(entryId: entryId, userId: userId);
    expect(await held(), [(1, 'bag')]);
  });

  test('a counted ingredient is still deducted and listed', () async {
    await stock('egg', 2, 'units', 'eggs');
    final entryId = await planned('egg', 3, 'units');
    expect(await listed(), [(1, 'units')]);
    await plan.markCooked(entryId: entryId, userId: userId);
    expect(await held(), isEmpty);
  });

  test('a perishable that is not in stock is listed', () async {
    await planned('bay leaves', 2, 'leaves');
    expect(await listed(), [(2, 'leaf')]);
  });
}
