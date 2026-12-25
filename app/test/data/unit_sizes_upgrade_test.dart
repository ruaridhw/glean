// The upgrade that adds the household's unit sizes: every row it already has stays, and the sizes start empty.
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a version 10 file keeps its data and takes a household size', () async {
    final directory = await Directory.systemTemp.createTemp('glean-sizes-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/glean.sqlite');
    final raw = sqlite3.open(file.path);
    raw.execute(File('test/data/fixtures/schema_v10.sql').readAsStringSync());
    raw.close();

    final db = GleanDatabase(NativeDatabase(file));
    addTearDown(db.close);

    final pantry = PantryRepository(db, IngredientsRepository(db));
    final onion = (await pantry.getAll('reopen-user')).single;
    expect((onion.quantity, onion.unit), (2, 'units'));
    final override = await db.select(db.ingredientOverrides).getSingle();
    expect((override.section, override.unitSizes), ('Pantry', null));

    const items = [
      PantryItemInput(
        name: 'onion',
        quantity: 1,
        unit: 'bag',
        groupId: 'onions_and_garlic',
      ),
    ];
    final question = (await pantry.sizeQuestions(
      userId: 'reopen-user',
      items: items,
    )).single;
    await pantry.addItems(
      userId: 'reopen-user',
      items: items,
      sizes: [SizeAnswer(question, 450)],
    );
    // Held as pieces, so the bag joins them as three of 150 g.
    final after = (await pantry.getAll('reopen-user')).single;
    expect((after.quantity, after.unit), (5, 'units'));

    final schema = await db
        .customSelect(
          'SELECT sql FROM sqlite_master WHERE sql IS NOT NULL '
          "AND name NOT LIKE 'sqlite_%' ORDER BY type, name",
        )
        .get();
    expect(
      '${schema.map((r) => '${r.read<String>('sql')};').join('\n')}\n',
      File('test/data/fixtures/schema_v11_snapshot.sql').readAsStringSync(),
      reason: 'the upgrade lands on the schema a fresh install gets',
    );
  });
}
