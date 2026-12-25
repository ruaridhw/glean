// What the household is asked before stock goes into the Pantry, and what is done with the answer.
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

Map<String, Object?> _item(
  String name,
  String group, {
  Map<String, num>? amounts,
}) => {
  'id': name,
  'name': name,
  'group': group,
  'form': 'fresh',
  'overrides': <String, Object?>{},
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

PantryItemInput _input(
  String name,
  double quantity,
  String unit, {
  String? group = 'grains',
  double? unitPrice,
  bool fromReceipt = false,
}) => PantryItemInput(
  name: name,
  quantity: quantity,
  unit: unit,
  groupId: group,
  unitPrice: unitPrice,
  fromReceipt: fromReceipt,
);

void main() {
  late GleanDatabase db;
  late PantryRepository pantry;
  late RecipesRepository recipes;
  late PlanRepository plan;
  late ShoppingRepository shopping;
  const userId = 'user-a';
  const cheese = 'grains';

  setUp(() async {
    db = createTestDatabase();
    final ingredients = IngredientsRepository(db);
    pantry = PantryRepository(db, ingredients);
    recipes = RecipesRepository(db, ingredients);
    plan = PlanRepository(db, pantry);
    shopping = ShoppingRepository(db, ingredients);
    await CatalogueRepository(db).applyChanges(
      _catalogue([
        _item('halloumi', 'grains'),
        _item('sausages', 'red_meat', amounts: {'units': 57}),
        _item('onion', 'onions_and_garlic', amounts: {'units': 150}),
        _item('egg', 'eggs'),
      ]),
      now: DateTime.utc(2026, 10, 15),
      fullSync: true,
    );
  });

  tearDown(() => db.close());

  Future<List<SizeQuestion>> ask(List<PantryItemInput> items) =>
      pantry.sizeQuestions(userId: userId, items: items);

  Future<void> add(
    List<PantryItemInput> items, [
    List<double?> answers = const [],
  ]) async {
    final questions = await ask(items);
    expect(questions, hasLength(answers.length));
    await pantry.addItems(
      userId: userId,
      items: items,
      sizes: [
        for (var i = 0; i < answers.length; i++)
          SizeAnswer(questions[i], answers[i]),
      ],
    );
  }

  Future<List<(String, double, String)>> held() async => [
    for (final row in await pantry.getAll(userId))
      (row.canonicalName, row.quantity, row.unit),
  ];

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

  String brief(SizeQuestion q) => '${q.name}: 1 ${q.unit} in ${q.answerUnit}';

  group('what needs a size', () {
    test('a pack of something stocked by weight', () async {
      final questions = await ask([
        _input('halloumi', 2, 'pack', group: cheese),
        _input('falafel mix', 1, 'box', group: cheese),
        _input('oat drink', 1, 'bottle', group: 'drinks'),
      ]);
      expect(questions.map(brief), [
        'halloumi: 1 pack in g',
        'falafel mix: 1 box in g',
        'oat drink: 1 bottle in ml',
      ]);
    });

    test('nothing when the amount is already known', () async {
      expect(
        await ask([
          _input('halloumi', 200, 'g', group: cheese),
          _input('onion', 3, 'units', group: 'onions_and_garlic'),
          _input('egg', 1, 'box', group: 'eggs'),
          _input('olive oil', 1, 'bottle', group: 'oils_and_fats'),
          _input('basil', 1, 'bunch', group: 'fresh_herbs'),
          _input('mystery', 1, 'pack', group: null),
        ]),
        isEmpty,
      );
    });

    test('never for a receipt item in grams or millilitres, and nothing is '
        'remembered from it', () async {
      final items = [
        _input('halloumi', 225, 'g', group: cheese, fromReceipt: true),
        _input('sausages', 400, 'g', group: 'red_meat', fromReceipt: true),
        _input(
          'onion',
          1000,
          'g',
          group: 'onions_and_garlic',
          fromReceipt: true,
        ),
        _input('egg', 300, 'g', group: 'eggs', fromReceipt: true),
        _input(
          'olive oil',
          500,
          'ml',
          group: 'oils_and_fats',
          fromReceipt: true,
        ),
        _input('mystery', 330, 'ml', group: null, fromReceipt: true),
      ];
      // Into an empty pantry, then on top of the same things.
      await add(items);
      await add(items);
      expect(await db.select(db.ingredientOverrides).get(), isEmpty);
    });

    test('for a receipt item in grams when the pantry holds a count of '
        'unknown size', () async {
      await add([_input('halloumi', 500, 'g', group: cheese)]);
      await add([_input('egg', 6, 'units', group: 'eggs')]);
      final question = (await ask([
        _input('egg', 300, 'g', group: 'eggs', fromReceipt: true),
      ])).single;
      expect(question.heldUnit, 'units');
    });

    test('one question for an ingredient listed twice', () async {
      final items = [
        _input('halloumi', 1, 'pack', group: cheese),
        _input('halloumi', 2, 'pack', group: cheese),
      ];
      expect(await ask(items), hasLength(1));
      await add(items, [225]);
      expect(await held(), [('halloumi', 675, 'g')]);
    });

    test('a scanned count of something whose piece is small', () async {
      final question = (await ask([
        _input('sausages', 1, 'units', group: 'red_meat', fromReceipt: true),
      ])).single;
      expect(
        (question.unit, question.answerUnit, question.piece),
        ('units', 'g', 57),
      );
      expect(
        await ask([
          _input('sausages', 1, 'units', group: 'red_meat'),
          _input('onion', 1, 'units', group: 'red_meat', fromReceipt: true),
        ]),
        isEmpty,
        reason: 'typed counts are pieces, and an onion is over 100 g',
      );
    });

    test(
      'what one held unit weighs when the new amount cannot meet it',
      () async {
        await add([_input('loaf mix', 2, 'units', group: 'eggs')]);
        final question = (await ask([
          _input('loaf mix', 300, 'g', group: 'eggs'),
        ])).single;
        expect(brief(question), 'loaf mix: 1 units in g');
        expect(question.heldUnit, 'units');
      },
    );

    test('one piece is never offered as the size of a container', () async {
      for (final unit in ['pack', 'bag', 'box', 'bottle']) {
        final question = (await ask([
          _input('onion', 1, unit, group: 'onions_and_garlic'),
        ])).single;
        expect(question.known, isEmpty, reason: unit);
      }
    });

    test("another container's size is offered", () async {
      await add(
        [_input('onion', 1, 'bag', group: 'onions_and_garlic')],
        [1000],
      );
      final question = (await ask([
        _input('onion', 1, 'pack', group: 'onions_and_garlic'),
      ])).single;
      expect(question.known, [1000]);
    });

    test('a size still being asked for is not offered', () async {
      final questions = await ask([
        _input('halloumi', 1, 'pack', group: cheese),
        _input('halloumi', 1, 'box', group: cheese),
      ]);
      expect([for (final q in questions) q.known], [isEmpty, isEmpty]);
    });

    test('two names for one catalogue item are one ingredient', () async {
      await db.customStatement(
        "INSERT INTO catalogue_aliases (key, name, item_id) VALUES ('free range egg', "
        "'free range egg', 'egg')",
      );
      final items = [
        _input('egg', 2, 'units', group: 'eggs'),
        _input('free range egg', 100, 'g', group: 'eggs'),
      ];
      expect((await ask(items)).map(brief), ['free range egg: 1 units in g']);
      await add(items, [50]);
      expect(
        [for (final (_, quantity, unit) in await held()) (quantity, unit)],
        [(4, 'units')],
      );
    });

    test('each of a new pack and unsized held units, once', () async {
      await pantry.addItem(
        userId: userId,
        name: 'halloumi',
        quantity: 2,
        unit: 'units',
        groupId: cheese,
      );
      final items = [_input('halloumi', 1, 'pack', group: cheese)];
      expect((await ask(items)).map(brief), [
        'halloumi: 1 pack in g',
        'halloumi: 1 units in g',
      ]);
      await add(items, [225, 100]);
      expect(await held(), [('halloumi', 4.25, 'units')]);
    });

    test('a volume against held weight with no density', () async {
      await add([_input('tahini', 100, 'g', group: cheese)]);
      final items = [_input('tahini', 100, 'ml', group: cheese)];
      expect((await ask(items)).map(brief), ['tahini: 1 ml in g']);
      await add(items, [1.2]);
      expect(await held(), [('tahini', 220, 'g')]);
    });

    test('two units in one batch that cannot meet', () async {
      final items = [
        _input('crackers', 2, 'units', group: 'snacks_and_treats'),
        _input('crackers', 300, 'g', group: 'snacks_and_treats'),
      ];
      expect((await ask(items)).map(brief), ['crackers: 1 units in g']);
      await add(items, [150]);
      expect(await held(), [('crackers', 4, 'units')]);
    });
  });

  group('the answer', () {
    test('turns packs into the stock unit, price per gram', () async {
      await add(
        [_input('halloumi', 2, 'pack', group: cheese, unitPrice: 2.25)],
        [225],
      );
      final row = (await pantry.getAll(userId)).single;
      expect((row.quantity, row.unit), (450, 'g'));
      expect(row.unitPrice, closeTo(0.01, 1e-9));
    });

    test('is used silently next time', () async {
      await add([_input('halloumi', 1, 'pack', group: cheese)], [225]);
      await add([_input('halloumi', 1, 'pack', group: cheese)]);
      expect(await held(), [('halloumi', 450, 'g')]);
    });

    test('is kept for an ingredient the catalogue does not know yet, and '
        'follows it once linked', () async {
      await add([_input('falafel mix', 1, 'box', group: cheese)], [180]);
      await CatalogueRepository(db).applyChanges(
        _catalogue([_item('falafel mix', 'grains')]),
        now: DateTime.utc(2026, 10, 16),
        fullSync: false,
      );
      await add([_input('falafel mix', 1, 'box', group: cheese)]);
      expect(await held(), [('falafel mix', 360, 'g')]);
      final override = await db.select(db.ingredientOverrides).getSingle();
      expect(override.itemId, 'falafel mix');
      expect(override.unitSizes, contains('box'));
    });

    test('one piece stays a count and is not asked again', () async {
      await add(
        [_input('sausages', 6, 'units', group: 'red_meat', fromReceipt: true)],
        [null],
      );
      await add([
        _input('sausages', 2, 'units', group: 'red_meat', fromReceipt: true),
      ]);
      expect(await held(), [('sausages', 8, 'units')]);
    });

    test('a pack of pieces is weighed, and leaves a piece as it was', () async {
      await add(
        [_input('sausages', 1, 'units', group: 'red_meat', fromReceipt: true)],
        [456],
      );
      await add([
        _input('sausages', 1, 'units', group: 'red_meat', fromReceipt: true),
      ]);
      expect(await held(), [('sausages', 912, 'g')]);
      await planned('sausages', 4, 'pcs');
      await planned('sausages', 16, 'pcs');
      expect(
        [for (final i in await shopping.watchAll(userId).first) i.quantity],
        [4],
        reason: '20 sausages of 57 g against 912 g leaves 4',
      );
    });

    test('covers shopping gaps, cooking and undo', () async {
      await add([_input('halloumi', 2, 'pack', group: cheese)], [225]);
      await planned('halloumi', 1, 'pack');
      expect(await shopping.watchAll(userId).first, isEmpty);
      final entry = await planned('halloumi', 500, 'g');
      expect(
        [
          for (final i in await shopping.watchAll(userId).first)
            formatShoppingItemLabel(i),
        ],
        ['halloumi · 275 g'],
      );
      await plan.markCooked(userId: userId, entryId: entry);
      expect(await held(), isEmpty);
      await plan.undoCooked(userId: userId, entryId: entry);
      expect(await held(), [('halloumi', 450, 'g')]);
    });

    test('merges a held pack into grams', () async {
      await pantry.addItem(
        userId: userId,
        name: 'halloumi',
        quantity: 1,
        unit: 'pack',
        groupId: cheese,
      );
      final items = [_input('halloumi', 100, 'g', group: cheese)];
      await add(items, [225]);
      expect(await held(), [('halloumi', 325, 'g')]);
    });

    test('outlives the undo of the stock it came with', () async {
      final items = [_input('halloumi', 1, 'pack', group: cheese)];
      final receipt = await pantry.addItemsWithReceipt(
        userId: userId,
        items: items,
        sizes: [SizeAnswer((await ask(items)).single, 225)],
      );
      await pantry.undoAdditions(userId: userId, receipt: receipt);
      expect(await held(), isEmpty);
      expect(await ask(items), isEmpty);
    });

    test('is not kept when the add fails', () async {
      final items = [_input('halloumi', 1, 'pack', group: cheese)];
      final answer = SizeAnswer((await ask(items)).single, 225);
      await db.customStatement(
        'CREATE TRIGGER fail_add BEFORE INSERT ON pantry_items '
        "BEGIN SELECT RAISE(ABORT, 'no'); END",
      );
      await expectLater(
        pantry.addItems(userId: userId, items: items, sizes: [answer]),
        throwsA(anything),
      );
      expect(await ask(items), hasLength(1));
    });

    test('a presence jar keeps what it holds rather than failing', () async {
      await add([_input('honey', 1, 'bottle', group: 'sauces_and_condiments')]);
      await add([_input('honey', 200, 'g', group: 'sauces_and_condiments')]);
      expect(await held(), [('honey', 1, 'bottle')]);
    });
  });

  group('editing a row', () {
    test(
      'asks for a pack it cannot size, then stores the stock unit',
      () async {
        await add([_input('halloumi', 200, 'g', group: cheese)]);
        final id = (await pantry.getAll(userId)).single.id;
        final questions = await pantry.sizeQuestionsForEdit(
          userId: userId,
          id: id,
          quantity: 3,
          unit: 'pack',
        );
        expect(questions.map(brief), ['halloumi: 1 pack in g']);
        await pantry.updateItem(
          id: id,
          userId: userId,
          quantity: 3,
          unit: 'pack',
          sizes: [SizeAnswer(questions.single, 225)],
        );
        expect(await held(), [('halloumi', 675, 'g')]);
      },
    );
  });
}
