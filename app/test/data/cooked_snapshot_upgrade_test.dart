// The upgrade that lets Undo recreate a used-up pantry row: a row already cooked to nothing hands its expiry
// and price to the cooks that can bring it back, then goes.
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:glean/data/repositories/plan_repository.dart';
import 'package:glean/data/util/week.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a version 8 file loses its empty pantry row, keeps the rest, and can '
      'still undo the cook that emptied it', () async {
    final directory = await Directory.systemTemp.createTemp('glean-cooked-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/glean.sqlite');
    final raw = sqlite3.open(file.path);
    raw.execute(File('test/data/fixtures/schema_v8.sql').readAsStringSync());
    raw.close();

    final db = GleanDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final pantry = PantryRepository(db, IngredientsRepository(db));

    final kept = (await pantry.getAll('reopen-user')).single;
    expect(kept.canonicalName, 'rice');
    expect(kept.quantity, 1000);
    expect(kept.unitPrice, 0.002);

    await PlanRepository(
      db,
      pantry,
    ).undoCooked(entryId: 1, userId: 'reopen-user');

    final restored = (await pantry.getAll(
      'reopen-user',
    )).singleWhere((p) => p.canonicalName == 'chicken breast');
    expect(restored.quantity, 500);
    expect(restored.unit, 'g');
    expect(restored.unitPrice, 0.01);
    expect(restored.expiryDate, parseDate('2026-10-03'));
    expect(restored.lastUsedAt, isNull);

    final schema = await db
        .customSelect(
          'SELECT sql FROM sqlite_master WHERE sql IS NOT NULL '
          "AND name NOT LIKE 'sqlite_%' ORDER BY type, name",
        )
        .get();
    expect(
      '${schema.map((r) => '${r.read<String>('sql')};').join('\n')}\n',
      File('test/data/fixtures/schema_v10_snapshot.sql').readAsStringSync(),
      reason: 'the upgrade lands on the schema a fresh install gets',
    );
  });
}
