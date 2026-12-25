// Resolves ingredient identities. Resolving an existing ingredient upgrades an unclassified group to a newly
// supplied one, so a group-less ingredient (e.g. from recipe import) cannot permanently poison pantry/shopping rows
// that later resolve it with a real group.
import 'package:drift/drift.dart';

import '../database.dart';
import '../seed/taxonomy.dart' show otherGroupId;

class IngredientsRepository {
  IngredientsRepository(this._db);

  final GleanDatabase _db;

  /// Resolves an ingredient through the catalogue first: the item named by [catalogueItemId], else the item
  /// [canonicalName] or an alias of it resolves to (a merged item following its redirect), reusing the oldest
  /// ingredient already linked to that item. Failing that it uses the ingredient with exactly that name, linking it,
  /// or creates one linked to the item. With no matching item it is a plain name lookup. `groupId` must be null or a
  /// key in `ingredient_groups`; the foreign key makes an invalid group throw.
  ///
  /// Intake passes the group the backend classified, or null when it could not: such an ingredient reads back with
  /// food group "other" until a later resolve supplies a group. Recipe import passes null (recipe endpoints return no
  /// group). Form is never set here: nobody has stated it.
  Future<Ingredient> resolveOrCreate({
    required String canonicalName,
    String? catalogueItemId,
    String? apiName,
    String? groupId,
  }) async {
    final name = canonicalName.toLowerCase().trim();

    // Identity comes from the catalogue first: the item the caller names, else the one the name or an alias
    // resolves to. An ingredient already linked to that item is the household's one ingredient for it.
    final String? itemId = catalogueItemId != null
        ? await _db.survivingCatalogueItemId(catalogueItemId)
        : await _db.catalogueItemIdForName(name);
    if (itemId != null) {
      final byItem = await _findByCatalogueItem(itemId);
      if (byItem != null) {
        return _upgradeIfNeeded(byItem, groupId);
      }
    }

    final byName = await _findByName(name);
    if (byName != null) {
      return _upgradeIfNeeded(byName, groupId, catalogueItemId: itemId);
    }

    final id = await _db
        .into(_db.ingredients)
        .insert(
          IngredientsCompanion.insert(
            canonicalName: name,
            catalogueItemId: Value(itemId),
            apiName: Value(apiName),
            groupId: Value(groupId),
          ),
        );
    return (_db.select(
      _db.ingredients,
    )..where((t) => t.id.equals(id))).getSingle();
  }

  /// What [resolveOrCreate] would hand back for [canonicalName] in [groupId], without writing anything: the existing
  /// ingredient as that call would fill it in, else one not yet saved, with an id no row has.
  Future<Ingredient> preview({
    required String canonicalName,
    String? groupId,
  }) async {
    final name = canonicalName.toLowerCase().trim();
    final String? itemId = await _db.catalogueItemIdForName(name);
    final existing =
        (itemId == null ? null : await _findByCatalogueItem(itemId)) ??
        await _findByName(name);
    if (existing == null) {
      return Ingredient(
        id: -1,
        canonicalName: name,
        groupId: groupId,
        catalogueItemId: itemId,
        isStaple: false,
      );
    }
    final bool groupUnset =
        existing.groupId == null || existing.groupId == otherGroupId;
    return existing.copyWith(
      groupId: groupUnset && groupId != null
          ? Value(groupId)
          : const Value.absent(),
      catalogueItemId: Value(existing.catalogueItemId ?? itemId),
    );
  }

  /// The ingredient group of each of [ids] that has one; ingredients without a group are left out.
  Future<Map<int, String>> groupsById(Iterable<int> ids) async {
    final rows = await (_db.select(
      _db.ingredients,
    )..where((t) => t.id.isIn(ids.toList()))).get();
    return {
      for (final row in rows)
        if (row.groupId != null) row.id: row.groupId!,
    };
  }

  // Several rows may name one item, directly or by a former id it absorbed in a merge, so the oldest wins, always.
  Future<Ingredient?> _findByCatalogueItem(String itemId) async {
    final ids = (await _db.catalogueIdentity(itemId)).toList();
    return (_db.select(_db.ingredients)
          ..where((t) => t.catalogueItemId.isIn(ids))
          ..orderBy([(t) => OrderingTerm.asc(t.id)])
          ..limit(1))
        .getSingleOrNull();
  }

  Future<Ingredient?> _findByName(String name) {
    return (_db.select(
      _db.ingredients,
    )..where((t) => t.canonicalName.equals(name))).getSingleOrNull();
  }

  /// Fills in whichever of `groupId`/`catalogueItemId` is unset on [existing] and newly supplied; an
  /// already-set value is left alone (first real value wins). Other counts as unset for the group: it is where an
  /// unclassified ingredient lands, so a later real group still replaces it.
  Future<Ingredient> _upgradeIfNeeded(
    Ingredient existing,
    String? groupId, {
    String? catalogueItemId,
  }) async {
    final bool groupUnset =
        existing.groupId == null || existing.groupId == otherGroupId;
    final companion = IngredientsCompanion(
      groupId: groupUnset && groupId != null && groupId != existing.groupId
          ? Value(groupId)
          : const Value.absent(),
      catalogueItemId:
          existing.catalogueItemId == null && catalogueItemId != null
          ? Value(catalogueItemId)
          : const Value.absent(),
    );
    if (!companion.groupId.present && !companion.catalogueItemId.present) {
      return existing;
    }
    await (_db.update(
      _db.ingredients,
    )..where((t) => t.id.equals(existing.id))).write(companion);
    return existing.copyWithCompanion(companion);
  }
}
