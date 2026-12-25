// Whole fruit and veg are counted, their weights still convert, and a name that means part of one of them (a
// garlic clove) becomes that many of the part.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:glean/api/api.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/models/unit_sizes.dart';
import 'package:glean/data/repositories/catalogue_repository.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/repositories/plan_repository.dart';
import 'package:glean/data/repositories/recipes_repository.dart';
import 'package:glean/data/repositories/shopping_repository.dart';
import 'package:glean/data/util/quantity_format.dart';
import 'package:glean/features/shop/presentation.dart';

import 'fixture.dart';

typedef Line = (String, double, String);

const _userId = 'user-a';

/// The catalogue as it was before whole produce was counted: weights in the group's grams, no amount unit, no
/// alias that stands for a unit.
CatalogueSyncResponse _oldCatalogue() => _catalogue(
  items: [
    _item('onion', {'units': 150}),
    _item('garlic', {'units': 50, 'clove': 5}),
  ],
  aliases: {'onion': 'onion', 'brown onion': 'onion', 'garlic': 'garlic'},
);

CatalogueSyncResponse _newCatalogue() => _catalogue(
  items: [
    _item('onion', {'units': 150}, counted: true),
    _item('garlic', {'units': 50, 'clove': 5}, counted: true),
  ],
  aliases: {
    'onion': 'onion',
    'brown onion': 'onion',
    'white onion': 'onion',
    'garlic': 'garlic',
    'garlic clove': 'garlic',
    'garlic cloves': 'garlic',
    'garlic cloves peeled and minced': 'garlic',
  },
  aliasUnits: {
    'garlic clove': 'clove',
    'garlic cloves': 'clove',
    'garlic cloves peeled and minced': 'clove',
  },
);

Map<String, Object?> _item(
  String name,
  Map<String, num> amounts, {
  bool counted = false,
}) => {
  'id': name,
  'name': name,
  'group': 'onions_and_garlic',
  'form': 'fresh',
  'overrides': <String, Object?>{if (counted) 'stock_unit': 'count'},
  'density_g_per_ml': null,
  'source': 'seed',
  'stock_amount_per_unit': amounts,
  if (counted) 'amount_unit': 'g',
};

CatalogueSyncResponse _catalogue({
  required List<Map<String, Object?>> items,
  required Map<String, String> aliases,
  Map<String, String> aliasUnits = const {},
}) => CatalogueSyncResponse.fromJson({
  'version': 1,
  'groups': jsonDecode(
    File('test/data/fixtures/catalogue_groups.json').readAsStringSync(),
  ),
  'items': items,
  'aliases': [
    for (final MapEntry(:key, :value) in aliases.entries)
      {
        'key': key,
        'name': key,
        'item_id': value,
        if (aliasUnits[key] != null) 'unit': aliasUnits[key],
      },
  ],
});

void main() {
  late GleanDatabase db;
  late IngredientsRepository ingredients;
  late PantryRepository pantry;
  late RecipesRepository recipes;
  late PlanRepository plan;
  late ShoppingRepository shopping;

  setUp(() {
    db = createTestDatabase();
    ingredients = IngredientsRepository(db);
    pantry = PantryRepository(db, ingredients);
    recipes = RecipesRepository(db, ingredients);
    plan = PlanRepository(db, pantry);
    shopping = ShoppingRepository(db, ingredients);
  });

  tearDown(() => db.close());

  Future<void> sync(CatalogueSyncResponse catalogue) => CatalogueRepository(
    db,
  ).applyChanges(catalogue, now: DateTime.utc(2026, 12, 25), fullSync: true);

  Future<void> buy(
    String name,
    double quantity,
    String unit, {
    double? unitPrice,
  }) => pantry.addItem(
    userId: _userId,
    name: name,
    quantity: quantity,
    unit: unit,
    groupId: 'onions_and_garlic',
    unitPrice: unitPrice,
  );

  Future<int> saved(List<Line> lines, {int servings = 2}) => recipes.save(
    userId: _userId,
    title: 'Soup',
    yieldCount: servings,
    ingredients: [
      for (final (name, quantity, unit) in lines)
        SaveRecipeIngredient(
          canonicalName: name,
          quantity: quantity,
          unit: unit,
        ),
    ],
  );

  Future<int> planned(List<Line> lines) async {
    final recipeId = await saved(lines);
    final entryId = await plan.addEntry(
      userId: _userId,
      recipeId: recipeId,
      recipeTitle: 'Soup',
      servings: 2,
    );
    await shopping.addGapsForRecipe(
      userId: _userId,
      recipeId: recipeId,
      servings: 2,
      sourceMealPlanEntryId: entryId,
    );
    return entryId;
  }

  Future<List<String>> list() async => [
    for (final item in await shopping.watchAll(_userId).first)
      formatShoppingItemLabel(item),
  ];

  Future<List<String>> held() async => [
    for (final row in await pantry.getAll(_userId))
      '${row.canonicalName} ${formatAmount(row.quantity, row.unit)}',
  ];

  Future<List<Line>> lines(int recipeId) async => [
    for (final line in await recipes.getIngredients(recipeId))
      (line.ingredient.canonicalName, line.quantity, line.unit),
  ];

  group('a counted onion', () {
    setUp(() => sync(_newCatalogue()));

    test('a kilo bought is held as a count and cooked as one', () async {
      await buy('onion', 1, 'kg', unitPrice: 1.5);
      final row = (await pantry.getAll(_userId)).single;
      expect(row.unit, 'units');
      expect(row.quantity, closeTo(1000 / 150, 1e-9));
      expect(row.unitPrice, closeTo(0.225, 1e-9));
      expect(await held(), ['onion 6¾ units']);

      final entryId = await planned([('onion', 2, 'pcs')]);
      expect(await list(), isEmpty);
      await plan.markCooked(entryId: entryId, userId: _userId);
      expect(await held(), ['onion 4¾ units']);
      expect(
        (await pantry.getAll(_userId)).single.quantity,
        closeTo(1000 / 150 - 2, 1e-9),
      );
    });

    test('a recipe that weighs still takes from the count', () async {
      await buy('onion', 4, 'units');
      final entryId = await planned([('onion', 300, 'g')]);
      expect(await list(), isEmpty);
      await plan.markCooked(entryId: entryId, userId: _userId);
      expect(await held(), ['onion 2 units']);
    });

    test('what a weighed recipe is short of is listed as a count', () async {
      await planned([('onion', 300, 'g'), ('onion', 1, 'pcs')]);
      expect(await list(), ['onion · 3 units']);
    });

    test('an edit typed in grams is kept as a count', () async {
      await buy('onion', 4, 'units');
      final row = (await pantry.getAll(_userId)).single;
      await pantry.updateItem(
        id: row.id,
        userId: _userId,
        quantity: 300,
        unit: 'g',
      );
      expect(await held(), ['onion 2 units']);
    });
  });

  group('garlic', () {
    setUp(() => sync(_newCatalogue()));

    test('cloves come off a bulb and undo puts them back', () async {
      await buy('garlic', 1, 'units');
      final entryId = await planned([('garlic clove', 3, 'pcs')]);
      expect(await list(), isEmpty);

      await plan.markCooked(entryId: entryId, userId: _userId);
      final left = (await pantry.getAll(_userId)).single;
      expect(left.unit, 'units');
      expect(left.quantity, closeTo(0.7, 1e-9));
      expect(await held(), ['garlic ¾ unit']);

      await plan.undoCooked(entryId: entryId, userId: _userId);
      expect(await held(), ['garlic 1 unit']);
    });

    test('with none in, the list has one garlic row in cloves', () async {
      await planned([('garlic cloves', 2, 'pcs')]);
      expect(await list(), ['garlic · 2 cloves']);
    });

    test('a countable amount under a clove name is that many cloves; a '
        'weight keeps its unit', () async {
      final id = await saved([
        ('Garlic clove', 2, 'pcs'),
        ('garlic cloves', 3, ''),
        ('garlic cloves', 1, 'units'),
        ('garlic cloves', 10, 'g'),
      ]);
      expect(await lines(id), [
        ('garlic', 2, 'clove'),
        ('garlic', 3, 'clove'),
        ('garlic', 1, 'clove'),
        ('garlic', 10, 'g'),
      ]);
    });

    test('words after a clove name are kept as the preparation', () async {
      final id = await saved([('garlic cloves peeled and minced', 2, 'pcs')]);
      expect(
        (await recipes.getIngredients(id)).single.preparation,
        'peeled and minced',
      );
    });

    test('pantry and shopping intake read the name the same way', () async {
      await buy('garlic cloves', 3, 'pcs');
      await shopping.addManualItem(
        userId: _userId,
        name: 'Garlic clove',
        quantity: 2,
      );
      await shopping.addAiItems(
        userId: _userId,
        items: const [
          AiShoppingItem(name: 'garlic cloves', quantity: 4, unit: 'units'),
        ],
      );
      expect(await held(), ['garlic 3 cloves']);
      expect(
        await list(),
        unorderedEquals(['garlic · 2 cloves', 'garlic · 4 cloves']),
      );
    });
  });

  group('a device that already holds rows', () {
    Future<List<Map<String, Object?>>> table(String name) async => [
      for (final row
          in await db.customSelect('SELECT * FROM $name ORDER BY id').get())
        row.data,
    ];

    test('moves both names of garlic onto one ingredient, once, and undo of '
        'an earlier cook still puts back what it took', () async {
      await sync(_oldCatalogue());
      await buy('garlic', 1, 'units', unitPrice: 0.5);
      await buy('garlic clove', 4, 'pcs', unitPrice: 0.05);
      final entryId = await planned([
        ('garlic clove', 2, 'pcs'),
        ('garlic', 1, 'clove'),
      ]);
      await plan.markCooked(entryId: entryId, userId: _userId);
      await shopping.addManualItem(
        userId: _userId,
        name: 'garlic cloves',
        quantity: 6,
        unit: 'pcs',
      );

      await sync(_newCatalogue());

      final garlic = [
        for (final i in await db.select(db.ingredients).get())
          if (i.canonicalName.contains('garlic')) i,
      ];
      expect(garlic.map((i) => i.canonicalName), ['garlic']);
      expect(garlic.single.isStaple, isTrue);
      // A bulb less one clove, and 4 cloves less two.
      final row = (await pantry.getAll(_userId)).single;
      expect(row.unit, 'units');
      expect(row.quantity, closeTo(1.1, 1e-9));
      final recipeId = (await db.select(db.recipes).get()).single.id;
      expect(await lines(recipeId), [
        ('garlic', 2, 'clove'),
        ('garlic', 1, 'clove'),
      ]);
      expect(await list(), ['garlic · 6 cloves']);

      final after = [
        await table('ingredients'),
        await table('pantry_items'),
        await table('recipe_ingredients'),
        await table('shopping_list_items'),
        await table('cooked_adjustments'),
      ];
      await sync(_newCatalogue());
      expect([
        await table('ingredients'),
        await table('pantry_items'),
        await table('recipe_ingredients'),
        await table('shopping_list_items'),
        await table('cooked_adjustments'),
      ], after);

      await plan.undoCooked(entryId: entryId, userId: _userId);
      expect(
        (await pantry.getAll(_userId)).single.quantity,
        closeTo(1.4, 1e-9),
      );
    });

    test('keeps two ingredients whose stock cannot be added up, and joins them '
        'once it can', () async {
      await sync(_oldCatalogue());
      await buy('onion', 2, 'units');
      await buy('white onion', 1, 'pack');
      await sync(_newCatalogue());
      expect(
        await held(),
        unorderedEquals(['onion 2 units', 'white onion 1 pack']),
      );

      final white = await (db.select(
        db.ingredients,
      )..where((t) => t.canonicalName.equals('white onion'))).getSingle();
      await CatalogueRepository(db).saveHouseholdSizes(
        white,
        const HouseholdSizes(sizes: {'pack': (amount: 3, unit: 'units')}),
      );
      await sync(_newCatalogue());
      expect(await held(), ['onion 5 units']);
    });

    test('renames a lone clove name to its item', () async {
      await sync(_oldCatalogue());
      await db.delete(db.ingredients).go();
      final id = await saved([('garlic cloves', 2, 'pcs')]);
      await sync(_newCatalogue());
      expect(await lines(id), [('garlic', 2, 'clove')]);
    });

    test(
      'merges another name of an onion and leaves its count alone',
      () async {
        await sync(_oldCatalogue());
        final id = await saved([
          ('white onion', 1, 'pcs'),
          ('brown onion', 2, 'pcs'),
        ]);
        await sync(_newCatalogue());
        expect(await lines(id), [('onion', 1, 'pcs'), ('onion', 2, 'pcs')]);
      },
    );

    test('turns onion stock held in grams into a count at sync', () async {
      await sync(_oldCatalogue());
      await buy('onion', 700, 'g', unitPrice: 0.002);
      expect(await held(), ['onion 700 g']);
      await sync(_newCatalogue());
      final row = (await pantry.getAll(_userId)).single;
      expect(row.unit, 'units');
      expect(row.quantity, closeTo(700 / 150, 1e-9));
      expect(row.unitPrice, closeTo(0.3, 1e-9));
    });
  });

  test('a payload with no amount unit reads its weights in the stock unit; '
      'one with it keeps that unit under a count', () async {
    await sync(_oldCatalogue());
    final old = await CatalogueRepository(db).effectiveIngredient('onion');
    expect((old!.stockUnit, old.amountUnit), ('g', 'g'));
    await sync(_newCatalogue());
    final counted = await CatalogueRepository(db).effectiveIngredient('onion');
    expect((counted!.stockUnit, counted.amountUnit), ('count', 'g'));
  });

  test('a count reads to the nearest quarter and never as nothing while some '
      'is left', () {
    expect(formatAmount(6.6667, 'units'), '6¾ units');
    expect(formatAmount(0.7, 'units'), '¾ unit');
    expect(formatAmount(1.1, 'units'), '1 unit');
    expect(formatAmount(0.03, 'units'), '¼ unit');
    expect(formatQuantity(0.333, 'pcs'), '¼');
    expect(formatAmount(1.1, 'cup'), '1.1 cups');
    expect(formatAmount(666.67, 'g'), '666.67 g');
  });
}
