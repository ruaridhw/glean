// The upgrade that lets whole produce be counted: the household's rows stay as they are, and the next catalogue
// sync is a full one so the amount units and part names arrive at once.
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/repositories/catalogue_repository.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a version 11 file keeps every row and asks for the whole catalogue '
      'again', () async {
    final directory = await Directory.systemTemp.createTemp('glean-counted-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/glean.sqlite');
    final raw = sqlite3.open(file.path);
    raw.execute(File('test/data/fixtures/schema_v11.sql').readAsStringSync());
    raw.close();

    final db = GleanDatabase(NativeDatabase(file));
    addTearDown(db.close);

    final pantry = await db.select(db.pantryItems).getSingle();
    expect((pantry.quantity, pantry.unit), (600, 'g'));
    expect((await db.select(db.shoppingListItems).getSingle()).unit, 'pcs');
    expect((await CatalogueRepository(db).syncState())!.fullSyncedAt, '');
    final onion = await CatalogueRepository(db).effectiveIngredient('onion');
    expect((onion!.stockUnit, onion.amountUnit), ('g', 'g'));

    final schema = await db
        .customSelect(
          'SELECT sql FROM sqlite_master WHERE sql IS NOT NULL '
          "AND name NOT LIKE 'sqlite_%' ORDER BY type, name",
        )
        .get();
    expect(
      '${schema.map((r) => '${r.read<String>('sql')};').join('\n')}\n',
      File('test/data/fixtures/schema_v12_snapshot.sql').readAsStringSync(),
    );
  });
}
