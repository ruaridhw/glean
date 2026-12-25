import 'dart:convert';

import 'package:drift/drift.dart';

import '../../api/models/catalogue.dart';
import '../database.dart';
import '../ingredient_merge.dart';
import '../models/effective_ingredient.dart';
import '../models/unit_sizes.dart';

/// The synced copy of the backend catalogue. Everything here is shared reference data, not household data, so
/// nothing is user-scoped.
class CatalogueRepository {
  CatalogueRepository(this._db);

  final GleanDatabase _db;

  /// How far sync has got, or null before the first successful sync.
  Future<CatalogueSyncStateData?> syncState() =>
      _db.select(_db.catalogueSyncState).getSingleOrNull();

  /// What the catalogue item [id] is for this household: field by field, the household's override, else the item's
  /// own, else its ingredient group's default. [id] may be a former id of a merged item, which resolves to the
  /// surviving item; an override keyed on any of its former ids applies to it, after one keyed on its own id.
  /// Null when the item, or the group it names, is not held.
  Future<EffectiveIngredient?> effectiveIngredient(String id) async {
    final survivingId = await _survivingId(id);
    final item = await (_db.select(
      _db.catalogueItems,
    )..where((t) => t.id.equals(survivingId))).getSingleOrNull();
    if (item == null) return null;
    final group = await (_db.select(
      _db.ingredientGroups,
    )..where((t) => t.id.equals(item.groupId))).getSingleOrNull();
    if (group == null) return null;
    final overrides = await _overridesFor(item.id);
    T? overridden<T>(T? Function(IngredientOverride o) field) =>
        _firstOverride(overrides, field);

    final unopened =
        jsonDecode(group.unopenedShelfLifeDays) as Map<String, dynamic>;
    final onceOpened =
        jsonDecode(group.onceOpenedShelfLifeDays) as Map<String, dynamic>;
    final trackingMode =
        overridden((o) => o.trackingMode) ??
        item.overrideTrackingMode ??
        group.trackingMode;
    return EffectiveIngredient(
      id: item.id,
      name: item.name,
      groupId: item.groupId,
      form: item.form,
      trackingMode: trackingMode,
      stockUnit: trackingMode == 'counted'
          ? overridden((o) => o.stockUnit) ??
                item.overrideStockUnit ??
                group.stockUnit
          : null,
      unopenedShelfLifeDays:
          overridden((o) => o.unopenedShelfLifeDays) ??
          item.overrideUnopenedShelfLifeDays ??
          unopened[item.form] as int?,
      onceOpenedShelfLifeDays:
          overridden((o) => o.onceOpenedShelfLifeDays) ??
          item.overrideOnceOpenedShelfLifeDays ??
          onceOpened[item.form] as int?,
      section: overridden((o) => o.section) ?? item.section ?? 'Other',
      stockAmountPerUnit: {
        for (final MapEntry(:key, :value)
            in (jsonDecode(item.stockAmountPerUnit ?? '{}') as Map).entries)
          key as String: (value as num).toDouble(),
      },
      // Weights with no unit of their own are in the catalogue's stock unit; a household override changes neither.
      amountUnit: item.amountUnit ?? item.overrideStockUnit ?? group.stockUnit,
    );
  }

  /// [effectiveIngredient] for the item [ingredient] is linked to; null when it is linked to none.
  Future<EffectiveIngredient?> effectiveFor(Ingredient ingredient) async {
    final String? itemId = ingredient.catalogueItemId;
    return itemId == null ? null : effectiveIngredient(itemId);
  }

  /// What one of each sized unit of [ingredient] comes to for this household: what it said, else what its catalogue
  /// item says one piece weighs.
  Future<UnitSizes> unitSizes(Ingredient ingredient) async {
    final item = await effectiveFor(ingredient);
    final amountUnit = item?.amountUnit;
    return {
      if (item != null && amountUnit != null)
        for (final MapEntry(:key, :value) in item.stockAmountPerUnit.entries)
          key: (amount: value, unit: amountUnit),
      ...(await householdSizes(ingredient)).sizes,
    };
  }

  /// What the household has said about [ingredient]'s units: its item's overrides, then what is still held on the
  /// ingredient itself.
  Future<HouseholdSizes> householdSizes(Ingredient ingredient) async {
    var sizes = const HouseholdSizes();
    final String? itemId = ingredient.catalogueItemId;
    if (itemId != null) {
      for (final o in await _overridesFor(await _survivingId(itemId))) {
        sizes = sizes.over(HouseholdSizes.decode(o.unitSizes));
      }
    }
    return sizes.over(HouseholdSizes.decode(ingredient.unitSizes));
  }

  /// Remembers [sizes] for [ingredient]: in its catalogue item's override, or on the ingredient until it has one.
  Future<void> saveHouseholdSizes(
    Ingredient ingredient,
    HouseholdSizes sizes,
  ) => _db.transaction(() async {
    final String? itemId = ingredient.catalogueItemId;
    if (itemId != null) {
      await _db.saveOverrideSizes(await _survivingId(itemId), sizes);
      return;
    }
    final row = await (_db.select(
      _db.ingredients,
    )..where((t) => t.id.equals(ingredient.id))).getSingle();
    await (_db.update(
      _db.ingredients,
    )..where((t) => t.id.equals(ingredient.id))).write(
      IngredientsCompanion(
        unitSizes: Value(
          sizes.over(HouseholdSizes.decode(row.unitSizes)).encode(),
        ),
      ),
    );
  });

  /// How [ingredient] is tracked in this household: `counted`, `presence` or `perishable`. Its catalogue item
  /// decides, household override included, else its ingredient group; an ingredient with neither is counted.
  Future<String> trackingModeOf(Ingredient ingredient) async {
    final String? itemId = ingredient.catalogueItemId;
    if (itemId != null) {
      final item = await effectiveIngredient(itemId);
      if (item != null) return item.trackingMode;
    }
    final String? groupId = ingredient.groupId;
    if (groupId == null) return 'counted';
    final group = await (_db.select(
      _db.ingredientGroups,
    )..where((t) => t.id.equals(groupId))).getSingleOrNull();
    return group?.trackingMode ?? 'counted';
  }

  /// The store section the household chose for the catalogue item [id], as a section label: the override on the
  /// surviving item's own id, else one on a former id, exactly as [effectiveIngredient] reads it. Null when the
  /// household has not chosen one. [id] may be a former id.
  Future<String?> householdSection(String id) async {
    final survivingId = await _survivingId(id);
    return _firstOverride(await _overridesFor(survivingId), (o) => o.section);
  }

  T? _firstOverride<T>(
    List<IngredientOverride> overrides,
    T? Function(IngredientOverride o) field,
  ) {
    for (final o in overrides) {
      final value = field(o);
      if (value != null) return value;
    }
    return null;
  }

  /// Follows redirects from a former id to the item that survives. A merge cycle, which no backend should send,
  /// stops at the first id seen twice instead of looping.
  Future<String> _survivingId(String id) async {
    final seen = <String>{id};
    var current = id;
    while (true) {
      final redirect = await (_db.select(
        _db.catalogueItemRedirects,
      )..where((t) => t.formerId.equals(current))).getSingleOrNull();
      if (redirect == null || !seen.add(redirect.itemId)) return current;
      current = redirect.itemId;
    }
  }

  /// The household's overrides that apply to the surviving item [id], in the order they win: the one keyed on [id],
  /// then those keyed on any id merged into it, directly or through earlier merges, by former id.
  Future<List<IngredientOverride>> _overridesFor(String id) async {
    final ids = <String>[id];
    for (var i = 0; i < ids.length; i++) {
      final formers =
          await (_db.select(_db.catalogueItemRedirects)
                ..where((t) => t.itemId.equals(ids[i]))
                ..orderBy([(t) => OrderingTerm.asc(t.formerId)]))
              .get();
      for (final r in formers) {
        if (!ids.contains(r.formerId)) ids.add(r.formerId);
      }
    }
    final rows = await (_db.select(
      _db.ingredientOverrides,
    )..where((t) => t.itemId.isIn(ids))).get();
    rows.sort((a, b) => ids.indexOf(a.itemId).compareTo(ids.indexOf(b.itemId)));
    return rows;
  }

  /// Upserts everything in [changes] by stable id, links the ingredients it names (see
  /// `GleanDatabase.linkIngredientsToCatalogue`), joins those it shows to be one (see [IngredientMerge]) and records
  /// its version, all or nothing: a failure part-way leaves the previous version in place so the same changes are
  /// fetched again. [fullSync] marks [changes] as the answer to a `since=0` request, which restarts the clock on the
  /// next full sync.
  Future<void> applyChanges(
    CatalogueSyncResponse changes, {
    required DateTime now,
    required bool fullSync,
  }) {
    return _db.transaction(() async {
      final String nowText = now.toUtc().toIso8601String();
      final String fullSyncedAt = fullSync
          ? nowText
          : (await syncState())?.fullSyncedAt ?? nowText;
      await _db.batch((b) {
        b.insertAllOnConflictUpdate(_db.ingredientGroups, [
          for (final g in changes.groups)
            IngredientGroupsCompanion.insert(
              id: g.id,
              name: g.name,
              kind: g.kind,
              foodGroup: g.foodGroup,
              trackingMode: g.trackingMode,
              stockUnit: Value(g.stockUnit),
              allowedForms: jsonEncode(g.allowedForms),
              unopenedShelfLifeDays: jsonEncode(g.unopenedShelfLifeDays),
              onceOpenedShelfLifeDays: jsonEncode(g.onceOpenedShelfLifeDays),
            ),
        ]);
        b.insertAllOnConflictUpdate(_db.catalogueItems, [
          for (final i in changes.items)
            CatalogueItemsCompanion.insert(
              id: i.id,
              name: i.name,
              groupId: i.group,
              form: i.form,
              source: i.source,
              densityGPerMl: Value(i.densityGPerMl),
              overrideTrackingMode: Value(i.overrides.trackingMode),
              overrideStockUnit: Value(i.overrides.stockUnit),
              overrideUnopenedShelfLifeDays: Value(
                i.overrides.unopenedShelfLifeDays,
              ),
              overrideOnceOpenedShelfLifeDays: Value(
                i.overrides.onceOpenedShelfLifeDays,
              ),
              section: Value(i.section),
              stockAmountPerUnit: Value(jsonEncode(i.stockAmountPerUnit)),
              amountUnit: Value(i.amountUnit),
            ),
        ]);
        b.insertAllOnConflictUpdate(_db.catalogueItemRedirects, [
          for (final i in changes.items)
            for (final former in i.formerIds)
              CatalogueItemRedirectsCompanion.insert(
                formerId: former,
                itemId: i.id,
              ),
        ]);
        b.insertAllOnConflictUpdate(_db.catalogueAliases, [
          for (final a in changes.aliases)
            CatalogueAliasesCompanion.insert(
              key: a.key,
              name: a.name,
              itemId: a.itemId,
              unit: Value(a.unit),
            ),
        ]);
        b.insert(
          _db.catalogueSyncState,
          CatalogueSyncStateCompanion.insert(
            id: const Value(1),
            version: changes.version,
            syncedAt: nowText,
            fullSyncedAt: fullSyncedAt,
          ),
          mode: InsertMode.insertOrReplace,
        );
      });
      // Names the catalogue now knows join the ingredients the household already has, in the same all-or-nothing step.
      await _db.linkIngredientsToCatalogue();
      await IngredientMerge(_db).run();
    });
  }
}
