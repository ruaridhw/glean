// The upgrade that adds piece weights: the household's rows stay as they are, and the next catalogue sync is a
// full one so the weights arrive at once.
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/api/api.dart';
import 'package:glean/data/catalogue_sync.dart';
import 'package:glean/data/database.dart';
import 'package:glean/data/repositories/catalogue_repository.dart';
import 'package:glean/data/repositories/ingredients_repository.dart';
import 'package:glean/data/repositories/pantry_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a version 9 file keeps its data and asks for the whole catalogue '
      'again', () async {
    final directory = await Directory.systemTemp.createTemp('glean-weights-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/glean.sqlite');
    final raw = sqlite3.open(file.path);
    raw.execute(File('test/data/fixtures/schema_v9.sql').readAsStringSync());
    raw.close();

    final db = GleanDatabase(NativeDatabase(file));
    addTearDown(db.close);

    final pantry = PantryRepository(db, IngredientsRepository(db));
    final onion = (await pantry.getAll('reopen-user')).single;
    expect((onion.quantity, onion.unit), (2, 'units'));

    final requests = <Uri>[];
    final catalogue = CatalogueRepository(db);
    final client = MockClient((request) async {
      requests.add(request.url);
      return http.Response(
        jsonEncode({
          'version': 8,
          'groups': jsonDecode(
            File('test/data/fixtures/catalogue_groups.json').readAsStringSync(),
          ),
          'items': [
            {
              'id': 'onion',
              'name': 'onion',
              'group': 'onions_and_garlic',
              'form': 'fresh',
              'overrides': <String, Object?>{},
              'density_g_per_ml': null,
              'source': 'seed',
              'stock_amount_per_unit': {'units': 150},
            },
          ],
          'aliases': <Object?>[],
        }),
        200,
      );
    });
    // An hour after the last full sync, so only the upgrade makes this one full.
    await CatalogueSync(
      api: GleanApiClient(baseUrl: 'http://api.test', httpClient: client),
      repository: catalogue,
      now: () => DateTime.utc(2026, 10, 20, 10),
    ).sync();

    expect(requests.single.queryParameters['since'], '0');
    expect((await catalogue.effectiveIngredient('onion'))!.stockAmountPerUnit, {
      'units': 150,
    });

    final schema = await db
        .customSelect(
          'SELECT sql FROM sqlite_master WHERE sql IS NOT NULL '
          "AND name NOT LIKE 'sqlite_%' ORDER BY type, name",
        )
        .get();
    expect(
      '${schema.map((r) => '${r.read<String>('sql')};').join('\n')}\n',
      File('test/data/fixtures/schema_v12_snapshot.sql').readAsStringSync(),
      reason: 'the upgrade lands on the schema a fresh install gets',
    );
  });

  test('an item from a backend that sends no piece weights has none', () async {
    final db = GleanDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final catalogue = CatalogueRepository(db);
    await catalogue.applyChanges(
      CatalogueSyncResponse.fromJson({
        'version': 1,
        'groups': jsonDecode(
          File('test/data/fixtures/catalogue_groups.json').readAsStringSync(),
        ),
        'items': [
          {
            'id': 'onion',
            'name': 'onion',
            'group': 'onions_and_garlic',
            'form': 'fresh',
            'overrides': <String, Object?>{},
            'source': 'seed',
          },
        ],
        'aliases': <Object?>[],
      }),
      now: DateTime.utc(2026, 10, 20),
      fullSync: true,
    );

    expect(
      (await catalogue.effectiveIngredient('onion'))!.stockAmountPerUnit,
      isEmpty,
    );
  });
}
