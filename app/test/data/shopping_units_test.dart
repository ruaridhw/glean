// Plan -> shopping outcomes when recipe, pantry and catalogue disagree about units.
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/models/shopping_list_item_view.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/repositories/plan_repository.dart';
import 'package:glean/data/repositories/recipes_repository.dart';
import 'package:glean/data/repositories/shopping_repository.dart';
import 'package:glean/features/shop/presentation.dart';

import 'fixture.dart';

typedef Line = (String, double, String);

void main() {
  late GleanDatabase db;
  late IngredientsRepository ingredients;
  late PantryRepository pantry;
  late RecipesRepository recipes;
  late PlanRepository plan;
  late ShoppingRepository shopping;
  const userId = 'user-a';

  setUp(() {
    db = createTestDatabase();
    ingredients = IngredientsRepository(db);
    pantry = PantryRepository(db, ingredients);
    recipes = RecipesRepository(db, ingredients);
    plan = PlanRepository(db, pantry);
    shopping = ShoppingRepository(db, ingredients);
  });

  tearDown(() => db.close());

  Future<void> addGaps(int recipeId, int entryId) async {
    await shopping.addGapsForRecipe(
      userId: userId,
      recipeId: recipeId,
      servings: 1,
      sourceMealPlanEntryId: entryId,
    );
  }

  Future<(int, int)> planned(List<Line> lines) async {
    final recipeId = await recipes.save(
      userId: userId,
      title: 'Chilli',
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
      recipeTitle: 'Chilli',
      servings: 1,
    );
    await addGaps(recipeId, entryId);
    return (recipeId, entryId);
  }

  Future<void> stock(
    String name,
    double quantity,
    String unit, {
    String? group,
  }) => pantry.addItem(
    userId: userId,
    name: name,
    quantity: quantity,
    unit: unit,
    groupId: group,
  );

  Future<void> spice(String name) =>
      ingredients.resolveOrCreate(canonicalName: name, groupId: 'spices');

  Future<List<ShoppingListItemView>> list() => shopping.watchAll(userId).first;

  Future<List<String>> labels() async =>
      [for (final item in await list()) formatShoppingItemLabel(item)]..sort();

  group('counted ingredients', () {
    test('lines that do not convert stay separate rows, and re-adding the '
        'same entry changes nothing', () async {
      final (recipeId, entryId) = await planned([
        ('garlic', 1, 'pcs'),
        ('garlic', 10, 'g'),
      ]);
      await addGaps(recipeId, entryId);

      expect(await labels(), ['garlic · 1 units', 'garlic · 10 g']);
    });

    test('a spoon requirement is stored and listed in spoons', () async {
      await planned([('soy sauce', 1, 'teaspoons')]);

      final row = await db.select(db.shoppingListItems).getSingle();
      expect((row.quantity, row.unit), (1, 'tsp'));
      expect(await labels(), ['soy sauce · 1 tsp']);
    });

    test('rows sharing a unit keep it, rows in convertible units merge in '
        'the base unit', () async {
      await planned([('soy sauce', 1, 'tbsp')]);
      await planned([('soy sauce', 1, 'tbsp')]);
      expect(await labels(), ['soy sauce · 2 tbsp']);

      await planned([('soy sauce', 1, 'tsp')]);
      expect(await labels(), ['soy sauce · 34.5 ml']);
    });

    test('one pantry row is never spent twice across units', () async {
      // Flour converts between volume and mass, semolina does not: each
      // still has only the one bag.
      await stock('flour', 100, 'g');
      await planned([('flour', 100, 'g')]);
      await planned([('flour', 1, 'pinch')]);
      await planned([('flour', 100, 'ml')]);

      final rows = await list();
      expect(rows.map((r) => r.unit).toSet(), {'pinch', 'ml'});
      expect(rows.firstWhere((r) => r.unit == 'ml').quantity, 100);
    });

    test('a part-covered requirement lists the rest in its own unit', () async {
      await stock('milk', 100, 'ml');
      await planned([('milk', 1, 'cup')]);

      final item = (await list()).single;
      expect(item.unit, 'cup');
      expect(item.quantity, closeTo((236.59 - 100) / 236.59, 1e-9));
    });

    test('a shortfall too small to show counts as in stock', () async {
      await stock('beef', 453, 'g');

      await planned([('beef', 1, 'lb')]);

      expect(await list(), isEmpty);
    });

    test('shortfalls too small to show alone are listed once together they '
        'show', () async {
      await stock('beef', 453, 'g');
      await planned([('beef', 1, 'lb')]);
      await planned([('beef', 0.004, 'lb')]);
      await planned([('beef', 0.004, 'lb')]);

      expect(await labels(), ['beef · 0.01 lb']);
    });

    test('an empty recipe amount adds no visible row', () async {
      await planned([('sea salt', 0, '')]);

      expect(await list(), isEmpty);
    });
  });

  group('presence-tracked ingredients', () {
    test('any stock means no row, whatever the units', () async {
      await stock('smoked paprika', 40, 'g', group: 'spices');

      await planned([('smoked paprika', 1, 'tsp')]);

      expect(await list(), isEmpty);
    });

    test('out of stock lists one row with each meal amount, never summed '
        'across meals', () async {
      await spice('ground cumin');
      await planned([('ground cumin', 1, 'tsp')]);
      expect(await labels(), ['ground cumin, for 1 tsp']);

      await planned([('ground cumin', 2, 'tsp')]);

      expect(await labels(), ['ground cumin, for 1 tsp + 2 tsp']);
      expect((await list()).single.ids, hasLength(2));
    });

    test(
      'a checked row stays checked when another meal needs it too',
      () async {
        await spice('ground cumin');
        await planned([('ground cumin', 1, 'tsp')]);
        await shopping.toggleRows(
          ids: (await list()).single.ids,
          userId: userId,
          checked: true,
        );

        await planned([('ground cumin', 2, 'tsp')]);

        final item = (await list()).single;
        expect(item.isChecked, isTrue);
        expect(item.ids, hasLength(2));
      },
    );

    test('rows saved by older builds obey the rule when read', () async {
      await stock('smoked paprika', 40, 'g', group: 'spices');
      await spice('ground cumin');
      final entryId = await plan.addEntry(
        userId: userId,
        recipeId: await recipes.save(
          userId: userId,
          title: 'Chilli',
          ingredients: const [],
        ),
        recipeTitle: 'Chilli',
        servings: 1,
      );
      for (final (name, isRequirement) in [
        ('smoked paprika', true),
        ('smoked paprika', false),
        ('ground cumin', false),
      ]) {
        final ingredient = await ingredients.resolveOrCreate(
          canonicalName: name,
        );
        await db
            .into(db.shoppingListItems)
            .insert(
              ShoppingListItemsCompanion.insert(
                userId: userId,
                ingredientId: ingredient.id,
                name: name,
                quantity: const Value(4.92892),
                unit: const Value('ml'),
                source: const Value('meal_plan'),
                isRequirement: Value(isRequirement),
                sourceMealPlanEntryId: Value(entryId),
              ),
            );
      }

      expect(await labels(), ['ground cumin, for 4.93 ml']);
    });

    test('a manual row is left as the user wrote it', () async {
      await stock('smoked paprika', 40, 'g', group: 'spices');

      await shopping.addManualItem(userId: userId, name: 'smoked paprika');

      expect(await labels(), ['smoked paprika']);
    });

    test('the list follows the pantry live', () async {
      await spice('ground cumin');
      await planned([('ground cumin', 1, 'tsp')]);
      final emissions = shopping.watchAll(userId).map((rows) => rows.length);
      final expectation = expectLater(
        emissions,
        emitsInOrder([1, emitsThrough(0)]),
      );

      await stock('ground cumin', 1, 'units');

      await expectation;
    });
  });
}
