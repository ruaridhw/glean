// Shopping-list persistence.
//
// - `resolveCheckout` deletes only rows that are both checked and whose ingredient the receipt resolved, in
//   one statement scoped to the current user, so no unmatched, unchecked or other-user row is swept up.
// - `addManualItem` resolves an ingredient identity through `IngredientsRepository` so manual items can
//   match a receipt.
// - `addGapsForRecipe` records `sourceMealPlanEntryId`, so deleting that plan entry cascades its shopping
//   rows away.
import 'package:drift/drift.dart';

import '../database.dart';
import '../models/unit_sizes.dart';
import '../models/shopping_list_item_view.dart';
import '../models/store_section.dart';
import 'catalogue_repository.dart';
import 'ingredients_repository.dart';
import '../util/recipe_servings.dart';
import '../util/quantity_format.dart';
import '../util/unit_normalization.dart';

class ShoppingRepository {
  ShoppingRepository(this._db, this._ingredients)
    : _catalogue = CatalogueRepository(_db);

  final GleanDatabase _db;
  final IngredientsRepository _ingredients;
  final CatalogueRepository _catalogue;

  // Joining stock and cooking state makes demand react to either table, not
  // only to cart mutations. Physical rows retain per-meal cascade ownership.
  JoinedSelectStatement<HasResultSet, dynamic> _query(String userId) =>
      _db.select(_db.shoppingListItems).join([
          innerJoin(
            _db.ingredients,
            _db.ingredients.id.equalsExp(_db.shoppingListItems.ingredientId),
          ),
          // Not read: it makes the stream re-emit when a household override changes. The override itself is resolved
          // through the catalogue (see `_householdSections`), which also follows merged ids.
          leftOuterJoin(
            _db.ingredientOverrides,
            _db.ingredientOverrides.itemId.equalsExp(
              _db.ingredients.catalogueItemId,
            ),
          ),
          // Also not read: they make the stream re-emit when a sync changes how an ingredient is tracked.
          leftOuterJoin(
            _db.catalogueItems,
            _db.catalogueItems.id.equalsExp(_db.ingredients.catalogueItemId),
          ),
          leftOuterJoin(
            _db.ingredientGroups,
            _db.ingredientGroups.id.equalsExp(_db.ingredients.groupId),
          ),
          // Also not read, and at most one row per ingredient (former_id is its key): a sync that only adds a redirect
          // changes which override applies, so the stream must re-emit.
          leftOuterJoin(
            _db.catalogueItemRedirects,
            _db.catalogueItemRedirects.formerId.equalsExp(
              _db.ingredients.catalogueItemId,
            ),
          ),
          leftOuterJoin(
            _db.pantryItems,
            _db.pantryItems.userId.equalsExp(_db.shoppingListItems.userId) &
                _db.pantryItems.ingredientId.equalsExp(
                  _db.shoppingListItems.ingredientId,
                ),
          ),
          leftOuterJoin(
            _db.mealPlanEntries,
            _db.mealPlanEntries.id.equalsExp(
              _db.shoppingListItems.sourceMealPlanEntryId,
            ),
          ),
        ])
        ..where(_db.shoppingListItems.userId.equals(userId))
        ..orderBy([OrderingTerm.asc(_db.shoppingListItems.id)]);

  Stream<List<ShoppingListItemView>> watchAll(String userId) =>
      _query(userId).watch().asyncMap(_resolveVisible);

  Future<List<ShoppingListItemView>> _resolveVisible(
    List<TypedResult> rows,
  ) async => _visible(
    rows,
    await _householdSections(rows),
    await _trackingModes(rows),
    await _unitSizes(rows),
    await _countedPieces(rows),
  );

  // The ingredients among [rows] that are counted whole and have a weight per piece.
  Future<Set<int>> _countedPieces(List<TypedResult> rows) async {
    final counted = <int>{};
    for (final joined in rows) {
      final ingredient = joined.readTable(_db.ingredients);
      if ((await _catalogue.effectiveFor(ingredient))?.countsPieces ?? false) {
        counted.add(ingredient.id);
      }
    }
    return counted;
  }

  // What one of each sized unit comes to, for each of the rows' ingredients, by ingredient id.
  Future<Map<int, UnitSizes>> _unitSizes(List<TypedResult> rows) async {
    final ingredients = {
      for (final joined in rows)
        joined.readTable(_db.ingredients).id: joined.readTable(_db.ingredients),
    };
    return {
      for (final ingredient in ingredients.values)
        ingredient.id: await _catalogue.unitSizes(ingredient),
    };
  }

  // How each of the rows' ingredients is tracked, by ingredient id.
  Future<Map<int, String>> _trackingModes(List<TypedResult> rows) async {
    final ingredients = {
      for (final joined in rows)
        joined.readTable(_db.ingredients).id: joined.readTable(_db.ingredients),
    };
    return {
      for (final ingredient in ingredients.values)
        ingredient.id: await _catalogue.trackingModeOf(ingredient),
    };
  }

  // The household's chosen section label for each catalogue item the rows' ingredients are linked to, through the
  // same resolver `effectiveIngredient` uses, so the two can never disagree.
  Future<Map<String, String>> _householdSections(List<TypedResult> rows) async {
    final itemIds = <String>{
      for (final joined in rows)
        ?joined.readTable(_db.ingredients).catalogueItemId,
    };
    final sections = <String, String>{};
    for (final id in itemIds) {
      final label = await _catalogue.householdSection(id);
      if (label != null) sections[id] = label;
    }
    return sections;
  }

  // What the list shows for [rows]. Manual and AI rows show as written. Plan rows depend on how the ingredient is
  // tracked: in stock or not, or counted against the pantry.
  List<ShoppingListItemView> _visible(
    List<TypedResult> rows,
    Map<String, String> householdSections,
    Map<int, String> trackingModes,
    Map<int, UnitSizes> sizes,
    Set<int> countedPieces,
  ) {
    // What is left of each pantry row, in its own unit, so it is spent once whatever units the meals ask in.
    final remainingStock = <int, double>{};
    final counted = <ShoppingListItemView>[];
    final presence = <int, ShoppingListItemView>{};
    final result = <ShoppingListItemView>[];
    for (final joined in rows) {
      final row = joined.readTable(_db.shoppingListItems);
      final ingredient = joined.readTable(_db.ingredients);
      final meal = joined.readTableOrNull(_db.mealPlanEntries);
      // Plan-gap rows written before requirement rows existed keep their own quantity, but still name the planned
      // recipe from the entry's title snapshot.
      final bool planned =
          row.isRequirement || row.source == ShoppingSource.mealPlan.dbValue;
      final List<String> titles = [if (meal != null) meal.recipeTitle];
      if (row.isRequirement && (meal == null || meal.cookedAt != null)) {
        continue;
      }
      final stock = joined.readTableOrNull(_db.pantryItems);

      if (planned && trackingModes[row.ingredientId] == 'presence') {
        if (stock != null && stock.quantity > 0) continue;
        final double quantity = row.quantity ?? 0;
        if (row.isRequirement && quantity <= 0) continue;
        final prior = presence[row.ingredientId];
        presence[row.ingredientId] = _mapRow(
          row,
          ingredient,
          householdSections,
          presence: true,
          // One jar covers every meal, so a row already in the cart stays there when another meal needs it.
          isChecked: row.isChecked || (prior?.isChecked ?? false),
          neededFor: [
            ...?prior?.neededFor,
            if (quantity > 0) (quantity: quantity, unit: row.unit ?? ''),
          ],
          memberIds: [...?prior?.ids, row.id],
          recipeTitles: {...?prior?.recipeTitles, ...titles}.toList(),
        );
        continue;
      }

      if (!row.isRequirement) {
        result.add(
          _mapRow(row, ingredient, householdSections, recipeTitles: titles),
        );
        continue;
      }

      var needed = row.quantity ?? 0;
      var unit = row.unit ?? 'units';
      // What is bought by the piece is listed by the piece, however a recipe weighs it.
      if (countedPieces.contains(row.ingredientId) && isMeasure(unit)) {
        final count = _convert(
          needed,
          unit,
          'units',
          row.name,
          sizes[row.ingredientId] ?? const {},
        );
        if (count != null) {
          needed = count;
          unit = 'units';
        }
      }
      // Cooking would take nothing from this stock, so it is enough whatever the meals ask of it.
      if (stock != null &&
          stock.quantity > 0 &&
          recordsUseOnly(
            trackingMode: trackingModes[row.ingredientId]!,
            heldUnit: stock.unit,
            neededUnit: unit,
          )) {
        continue;
      }
      double missing = needed;
      if (stock != null && needed > 0) {
        final double? wanted = _convert(
          needed,
          unit,
          stock.unit,
          row.name,
          sizes[row.ingredientId] ?? const {},
        );
        if (wanted != null) {
          final double available = remainingStock.putIfAbsent(
            stock.id,
            () => stock.quantity,
          );
          final double used = available.clamp(0.0, wanted);
          remainingStock[stock.id] = available - used;
          // Scaled back into the requirement's unit; exact when the two units are the same.
          missing = (wanted - used) * (needed / wanted);
        }
      }
      // Conversion leaves float residue, which is not something to buy.
      if (missing <= needed * 1e-9) continue;
      _addCounted(
        counted,
        _mapRow(
          row,
          ingredient,
          householdSections,
          quantity: missing,
          unit: unit,
          memberIds: [row.id],
          recipeTitles: titles,
        ),
        sizes[row.ingredientId] ?? const {},
      );
    }
    // Judged once merged, since shortfalls too small to show can add up to one that does.
    counted.removeWhere((item) => readsAsZero(item.quantity!));
    result
      ..addAll(counted)
      ..addAll(presence.values);
    result.sort(
      (a, b) => a.isChecked != b.isChecked
          ? (a.isChecked ? 1 : -1)
          : b.id.compareTo(a.id),
    );
    return result;
  }

  // Merges [next] into the row of the same ingredient and cart state whose unit it converts to, or adds it on its
  // own. Rows sharing a unit keep it; convertible units meet in the unit `_sum` chooses.
  void _addCounted(
    List<ShoppingListItemView> counted,
    ShoppingListItemView next,
    UnitSizes sizes,
  ) {
    for (var i = 0; i < counted.length; i++) {
      final prior = counted[i];
      if (prior.ingredientId != next.ingredientId ||
          prior.isChecked != next.isChecked) {
        continue;
      }
      final total = _sum(
        (quantity: prior.quantity!, unit: prior.unit!),
        (quantity: next.quantity!, unit: next.unit!),
        next.name,
        sizes,
      );
      if (total == null) continue;
      counted[i] = ShoppingListItemView(
        id: next.id,
        userId: next.userId,
        ingredientId: next.ingredientId,
        name: next.name,
        quantity: total.quantity,
        unit: total.unit,
        source: next.source,
        isChecked: next.isChecked,
        sourceMealPlanEntryId: null,
        section: next.section,
        memberIds: [...prior.ids, ...next.ids],
        recipeTitles: {...prior.recipeTitles, ...next.recipeTitles}.toList(),
      );
      return;
    }
    counted.add(next);
  }

  // [a] plus [b], in their shared unit, else a weight or volume if either is one, else the smaller of the two
  // counts (cloves rather than bulbs). Null when they do not convert.
  ({double quantity, String unit})? _sum(
    ({double quantity, String unit}) a,
    ({double quantity, String unit}) b,
    String name,
    UnitSizes sizes,
  ) {
    var unit = a.unit;
    if (a.unit != b.unit) {
      final first = canonicalUnitFor(a.unit);
      final second = canonicalUnitFor(b.unit);
      const measures = {'g', 'ml'};
      if (measures.contains(first)) {
        unit = first;
      } else if (measures.contains(second)) {
        unit = second;
      } else {
        final double? one = _convert(1, first, second, name, sizes);
        unit = one != null && one > 1 ? second : first;
      }
    }
    final double? first = _convert(a.quantity, a.unit, unit, name, sizes);
    final double? second = _convert(b.quantity, b.unit, unit, name, sizes);
    if (first == null || second == null) return null;
    return (quantity: first + second, unit: unit);
  }

  double? _convert(
    double quantity,
    String from,
    String to,
    String name,
    UnitSizes sizes,
  ) => normalizeUnit(
    quantity: quantity,
    unit: from,
    canonicalUnit: to,
    canonicalName: name,
    sizes: sizes,
  )?.quantity;

  ShoppingListItemView _mapRow(
    ShoppingListItem row,
    Ingredient ingredient,
    Map<String, String> householdSections, {
    double? quantity,
    String? unit,
    bool? isChecked,
    bool presence = false,
    List<({double quantity, String unit})> neededFor = const [],
    List<int> memberIds = const [],
    List<String> recipeTitles = const [],
  }) => ShoppingListItemView(
    id: row.id,
    userId: row.userId,
    ingredientId: row.ingredientId,
    name: row.name,
    quantity: presence ? null : quantity ?? row.quantity,
    unit: presence ? null : unit ?? row.unit,
    neededFor: neededFor,
    source: ShoppingSource.fromDb(row.source),
    isChecked: isChecked ?? row.isChecked,
    sourceMealPlanEntryId: memberIds.length > 1
        ? null
        : row.sourceMealPlanEntryId,
    section: resolveStoreSection(
      name: ingredient.canonicalName,
      groupId: ingredient.groupId,
      override: _chosenSection(ingredient, householdSections),
    ),
    memberIds: memberIds,
    recipeTitles: recipeTitles,
  );

  // The household's own store section for an ingredient: the one in its catalogue item's override, else the choice
  // still held on the ingredient (an ingredient with no item yet, or one whose choice the override could not take).
  StoreSection? _chosenSection(
    Ingredient ingredient,
    Map<String, String> householdSections,
  ) {
    final String? itemId = ingredient.catalogueItemId;
    final String? label = itemId == null ? null : householdSections[itemId];
    if (label != null) {
      return StoreSection.values.firstWhere((s) => s.label == label);
    }
    final String? held = ingredient.storeSection;
    return held == null ? null : StoreSection.fromDb(held);
  }

  /// Adds a manual entry, resolving [name] to a real ingredient identity so it can match a receipt at
  /// checkout. No LLM classification, so the group is left untouched (or unclassified if new).
  Future<int> addManualItem({
    required String userId,
    required String name,
    double? quantity,
    String? unit,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'cannot be empty');
    }
    final said = await _ingredients.meaning(trimmed, unit?.trim() ?? '');
    final ingredient = await _ingredients.resolveOrCreate(
      canonicalName: said.name,
    );
    return _db
        .into(_db.shoppingListItems)
        .insert(
          ShoppingListItemsCompanion.insert(
            userId: userId,
            ingredientId: ingredient.id,
            name: said.name,
            quantity: Value(quantity),
            // Without an amount there is nothing for a unit to count.
            unit: Value(quantity == null ? unit?.trim() : said.unit),
          ),
        );
  }

  /// Adds AI-parsed items, each resolved to a real ingredient identity with the backend's ingredient group. A blank
  /// unit is listed as `'units'`. Runs as a single transaction, so a failure persists nothing and retrying can't
  /// double-insert.
  Future<void> addAiItems({
    required String userId,
    required List<AiShoppingItem> items,
  }) {
    return _db.transaction(() async {
      for (final item in items) {
        final name = item.name.trim();
        if (name.isEmpty) continue;
        final String trimmedUnit = item.unit.trim();
        final said = await _ingredients.meaning(
          name,
          trimmedUnit.isEmpty ? 'units' : trimmedUnit,
        );
        final ingredient = await _ingredients.resolveOrCreate(
          canonicalName: said.name,
          groupId: item.groupId,
        );
        await _db
            .into(_db.shoppingListItems)
            .insert(
              ShoppingListItemsCompanion.insert(
                userId: userId,
                ingredientId: ingredient.id,
                name: said.name,
                quantity: Value(item.quantity),
                unit: Value(said.unit),
                source: Value(ShoppingSource.ai.dbValue),
              ),
            );
      }
    });
  }

  /// Stores each meal's full non-optional requirement in the recipe's own units, one row per ingredient, or more
  /// when its lines do not convert into each other. No unit fails the meal. The read model allocates pantry stock
  /// once and aggregates the visible deficits; stock-satisfied requirements are retained invisibly so another meal
  /// cannot reuse them.
  ///
  /// Returns the number of newly visible requirement rows so a caller can announce the outcome.
  ///
  /// Idempotency is scoped to the same meal's requirement. A different meal
  /// must retain its own row so deleting one cannot erase another's demand.
  Future<int> addGapsForRecipe({
    required String userId,
    required int recipeId,
    required int servings,
    required int sourceMealPlanEntryId,
  }) => _db.transaction(() async {
    final recipe =
        await (_db.select(_db.recipes)
              ..where((t) => t.id.equals(recipeId) & t.userId.equals(userId)))
            .getSingle();
    final before = (await _resolveVisible(
      await _query(userId).get(),
    )).expand((item) => item.ids).toSet();
    final rows =
        await (_db.select(_db.recipeIngredients).join([
                innerJoin(
                  _db.ingredients,
                  _db.ingredients.id.equalsExp(
                    _db.recipeIngredients.ingredientId,
                  ),
                ),
              ])
              ..where(
                _db.recipeIngredients.recipeId.equals(recipeId) &
                    _db.recipeIngredients.isOptional.equals(false),
              )
              ..orderBy([OrderingTerm.asc(_db.recipeIngredients.id)]))
            .get();

    final requirements =
        <int, List<({String name, double quantity, String unit})>>{};
    for (final row in rows) {
      final recipeIngredient = row.readTable(_db.recipeIngredients);
      final ingredient = row.readTable(_db.ingredients);
      // Only tidies the spelling: a recipe's spoons stay spoons.
      final line = normalizeUnit(
        quantity: recipeQuantityForServings(
          quantity: recipeIngredient.quantity,
          servings: servings,
          yieldCount: recipe.yieldCount,
        ),
        unit: recipeIngredient.unit,
        canonicalUnit: null,
        canonicalName: ingredient.canonicalName,
      )!;
      final lines = requirements.putIfAbsent(ingredient.id, () => []);
      final sizes = await _catalogue.unitSizes(ingredient);
      var merged = false;
      for (var i = 0; i < lines.length && !merged; i++) {
        final total = _sum(
          (quantity: lines[i].quantity, unit: lines[i].unit),
          (quantity: line.quantity, unit: line.unit),
          ingredient.canonicalName,
          sizes,
        );
        if (total == null) continue;
        lines[i] = (
          name: ingredient.canonicalName,
          quantity: total.quantity,
          unit: total.unit,
        );
        merged = true;
      }
      if (!merged) {
        lines.add((
          name: ingredient.canonicalName,
          quantity: line.quantity,
          unit: line.unit,
        ));
      }
    }

    for (final MapEntry(key: ingredientId, value: lines)
        in requirements.entries) {
      final existing =
          await (_db.select(_db.shoppingListItems)..where(
                (t) =>
                    t.userId.equals(userId) &
                    t.ingredientId.equals(ingredientId) &
                    t.sourceMealPlanEntryId.equals(sourceMealPlanEntryId),
              ))
              .get();
      if (existing.isNotEmpty) continue;

      for (final line in lines) {
        await _db
            .into(_db.shoppingListItems)
            .insert(
              ShoppingListItemsCompanion.insert(
                userId: userId,
                ingredientId: ingredientId,
                name: line.name,
                quantity: Value(line.quantity),
                unit: Value(line.unit),
                source: Value(ShoppingSource.mealPlan.dbValue),
                isRequirement: const Value(true),
                sourceMealPlanEntryId: Value(sourceMealPlanEntryId),
              ),
            );
      }
    }
    return (await _resolveVisible(
      await _query(userId).get(),
    )).expand((item) => item.ids).where((id) => !before.contains(id)).length;
  });

  /// Removes the requirement rows one plan entry derived, so a swapped entry does not keep the old recipe's
  /// shopping demand. Rows the user added or checked by hand carry no source entry and are untouched.
  Future<void> clearGapsForEntry({
    required String userId,
    required int mealPlanEntryId,
  }) =>
      (_db.delete(_db.shoppingListItems)..where(
            (t) =>
                t.userId.equals(userId) &
                t.sourceMealPlanEntryId.equals(mealPlanEntryId),
          ))
          .go();

  Future<List<ShoppingListItem>> deleteRowsWithSnapshot({
    required List<int> ids,
    required String userId,
  }) => _db.transaction(() async {
    final rows = await (_db.select(
      _db.shoppingListItems,
    )..where((t) => t.id.isIn(ids) & t.userId.equals(userId))).get();
    await (_db.delete(
      _db.shoppingListItems,
    )..where((t) => t.id.isIn(ids) & t.userId.equals(userId))).go();
    return rows;
  });

  Future<void> restoreRows({
    required List<ShoppingListItem> rows,
    required String userId,
  }) => _db.transaction(() async {
    for (final row in rows) {
      if (row.userId != userId) {
        throw ArgumentError('Undo belongs to another user');
      }
      if (row.sourceMealPlanEntryId != null &&
          await (_db.select(_db.mealPlanEntries)..where(
                    (t) =>
                        t.id.equals(row.sourceMealPlanEntryId!) &
                        t.userId.equals(userId),
                  ))
                  .getSingleOrNull() ==
              null) {
        continue;
      }
      await _db.into(_db.shoppingListItems).insert(row.toCompanion(false));
    }
  });

  /// Moves every row of [ingredientId] (now and later) to [section]. The choice belongs to the ingredient, so
  /// it also applies to rows added afterwards.
  ///
  /// An ingredient with a catalogue item keeps the choice in that item's override, beside the household's other changes
  /// to it, so it follows the item; one without keeps it on the ingredient until it is linked.
  Future<void> moveToSection({
    required int ingredientId,
    required StoreSection section,
  }) => _db.transaction(() async {
    final ingredient = await (_db.select(
      _db.ingredients,
    )..where((t) => t.id.equals(ingredientId))).getSingle();
    final String? linkedId = ingredient.catalogueItemId;
    if (linkedId == null) {
      await (_db.update(_db.ingredients)
            ..where((t) => t.id.equals(ingredientId)))
          .write(IngredientsCompanion(storeSection: Value(section.dbValue)));
      return;
    }
    // The choice belongs to the surviving item, which is where reads look first, so it takes effect even when the
    // ingredient is still linked to a former id.
    final String itemId = await _db.survivingCatalogueItemId(linkedId);
    await _db
        .into(_db.ingredientOverrides)
        .insert(
          IngredientOverridesCompanion.insert(
            itemId: itemId,
            section: Value(section.label),
          ),
          onConflict: DoUpdate(
            (_) => IngredientOverridesCompanion(section: Value(section.label)),
            target: [_db.ingredientOverrides.itemId],
          ),
        );
    await (_db.update(_db.ingredients)..where((t) => t.id.equals(ingredientId)))
        .write(const IngredientsCompanion(storeSection: Value(null)));
  });

  Future<void> toggleRows({
    required List<int> ids,
    required String userId,
    required bool checked,
  }) =>
      (_db.update(_db.shoppingListItems)
            ..where((t) => t.id.isIn(ids) & t.userId.equals(userId)))
          .write(ShoppingListItemsCompanion(isChecked: Value(checked)));

  /// Completes a checkout backed by a scanned receipt: removes only the checked rows whose ingredient the
  /// receipt resolved, leaving every other row as it was. `userId` + `isChecked` + a matched `ingredientId` in
  /// one statement means there is no separate tick step whose scoping could go wrong.
  Future<int> resolveCheckout({
    required String userId,
    required List<int> resolvedIngredientIds,
  }) {
    if (resolvedIngredientIds.isEmpty) return Future.value(0);
    return (_db.delete(_db.shoppingListItems)..where(
          (t) =>
              t.userId.equals(userId) &
              t.ingredientId.isIn(resolvedIngredientIds) &
              t.isChecked.equals(true),
        ))
        .go();
  }
}

class AiShoppingItem {
  const AiShoppingItem({
    required this.name,
    required this.quantity,
    required this.unit,
    this.groupId,
  });

  final String name;
  final double quantity;
  final String unit;
  final String? groupId;
}
