// Brings a device's ingredients into step with what the catalogue has learnt: names of counted produce that turn
// out to be one item become one ingredient, amounts said under a name for part of an item are counted in that part,
// and stock held by weight of something counted whole becomes a count.
import 'package:drift/drift.dart';

import 'database.dart';
import 'repositories/catalogue_repository.dart';
import 'repositories/ingredients_repository.dart';
import 'repositories/pantry_repository.dart';
import 'seed/taxonomy.dart' show otherGroupId;
import 'util/unit_normalization.dart';

class IngredientMerge {
  IngredientMerge(this._db)
    : _catalogue = CatalogueRepository(_db),
      _pantry = PantryRepository(_db, IngredientsRepository(_db));

  final GleanDatabase _db;
  final CatalogueRepository _catalogue;
  final PantryRepository _pantry;

  /// Safe to run again: what it has joined or relabelled no longer matches. Runs in the caller's transaction.
  Future<void> run() async {
    final byItem = <String, List<Ingredient>>{};
    for (final ingredient
        in await (_db.select(_db.ingredients)
              ..where((t) => t.catalogueItemId.isNotNull())
              ..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get()) {
      final itemId = await _db.survivingCatalogueItemId(
        ingredient.catalogueItemId!,
      );
      byItem.putIfAbsent(itemId, () => []).add(ingredient);
    }
    for (final MapEntry(key: itemId, value: members) in byItem.entries) {
      await _join(itemId, members);
    }
    for (final row in await _db.select(_db.pantryItems).get()) {
      await _pantry.countPieces(row, await _ingredient(row.ingredientId));
    }
  }

  Future<void> _join(String itemId, List<Ingredient> members) async {
    final item = await _catalogue.effectiveIngredient(itemId);
    if (item == null) return;
    final name = item.name.toLowerCase();
    final parts = <int, ({String unit, String? preparation})>{};
    for (final member in members) {
      final said = await _db.partNamed(member.canonicalName);
      if (said != null && said.item.id == item.id) {
        parts[member.id] = (unit: said.unit, preparation: said.preparation);
      }
    }
    // Only what is counted whole, or said by its part, has to be one ingredient for its amounts to add up.
    if (!item.countsPieces && parts.isEmpty) return;
    final survivor =
        members.where((m) => m.canonicalName == name).firstOrNull ??
        members.where((m) => !parts.containsKey(m.id)).firstOrNull ??
        members.first;

    for (final member in members) {
      final part = parts[member.id];
      if (part != null) await _countInParts(member, name, part);
    }
    for (final other in members) {
      if (other.id != survivor.id) await _move(other, survivor, item.name);
    }

    if (parts.containsKey(survivor.id)) {
      final taken = await (_db.select(
        _db.ingredients,
      )..where((t) => t.canonicalName.equals(name))).getSingleOrNull();
      if (taken == null) {
        await (_db.update(_db.ingredients)
              ..where((t) => t.id.equals(survivor.id)))
            .write(IngredientsCompanion(canonicalName: Value(name)));
      }
    }
  }

  // Every countable amount held under [member], whose name stands for a part, is that many of the part.
  Future<void> _countInParts(
    Ingredient member,
    String itemName,
    ({String unit, String? preparation}) part,
  ) async {
    for (final line in await (_db.select(
      _db.recipeIngredients,
    )..where((t) => t.ingredientId.equals(member.id))).get()) {
      await _db
          .update(_db.recipeIngredients)
          .replace(
            line.copyWith(
              unit: line.quantity > 0 && isCountable(line.unit)
                  ? part.unit
                  : line.unit,
              preparation: Value(line.preparation ?? part.preparation),
            ),
          );
    }
    for (final row in await (_db.select(
      _db.pantryItems,
    )..where((t) => t.ingredientId.equals(member.id))).get()) {
      if (isCountable(row.unit)) {
        await _db
            .update(_db.pantryItems)
            .replace(row.copyWith(unit: part.unit));
      }
    }
    for (final row in await (_db.select(
      _db.shoppingListItems,
    )..where((t) => t.ingredientId.equals(member.id))).get()) {
      final bool counted = row.quantity != null && isCountable(row.unit ?? '');
      await _db
          .update(_db.shoppingListItems)
          .replace(
            row.copyWith(
              name:
                  catalogueNameKey(row.name) ==
                      catalogueNameKey(member.canonicalName)
                  ? itemName
                  : row.name,
              unit: counted ? Value(part.unit) : Value(row.unit),
            ),
          );
    }
    for (final taken in await (_db.select(
      _db.cookedAdjustments,
    )..where((t) => t.ingredientId.equals(member.id))).get()) {
      if (isCountable(taken.unit)) {
        await _db
            .update(_db.cookedAdjustments)
            .replace(taken.copyWith(unit: part.unit));
      }
    }
  }

  // Everything held under [from] becomes [into]'s. Left as two where some household's stock of one cannot be added
  // to its stock of the other; a later sync tries again, by when a size may have been given.
  Future<void> _move(Ingredient from, Ingredient into, String itemName) async {
    final sizes = await _catalogue.unitSizes(into);
    final counted = await _catalogue.trackingModeOf(into) == 'counted';
    final stock = <({PantryItem moving, PantryItem? held, PantryItem? sum})>[];
    for (final moving in await (_db.select(
      _db.pantryItems,
    )..where((t) => t.ingredientId.equals(from.id))).get()) {
      final held =
          await (_db.select(_db.pantryItems)..where(
                (t) =>
                    t.userId.equals(moving.userId) &
                    t.ingredientId.equals(into.id),
              ))
              .getSingleOrNull();
      PantryItem? sum;
      if (held != null) {
        final one = normalizeUnit(
          quantity: 1,
          unit: moving.unit,
          canonicalUnit: held.unit,
          canonicalName: into.canonicalName,
          sizes: sizes,
        )?.quantity;
        if (one != null) {
          sum = _added(held, moving, one);
        } else if (!counted || moving.quantity <= 0) {
          // Stock that is only there or not says nothing more for being held twice.
          sum = held;
        } else if (held.quantity <= 0) {
          sum = moving.copyWith(id: held.id, ingredientId: into.id);
        } else {
          return;
        }
      }
      stock.add((moving: moving, held: held, sum: sum));
    }

    for (final (:moving, held: _, :sum) in stock) {
      if (sum == null) {
        await _db
            .update(_db.pantryItems)
            .replace(moving.copyWith(ingredientId: into.id));
      } else {
        await (_db.delete(
          _db.pantryItems,
        )..where((t) => t.id.equals(moving.id))).go();
        await _db.update(_db.pantryItems).replace(sum);
      }
    }
    await (_db.update(_db.recipeIngredients)
          ..where((t) => t.ingredientId.equals(from.id)))
        .write(RecipeIngredientsCompanion(ingredientId: Value(into.id)));
    await (_db.update(_db.cookedAdjustments)
          ..where((t) => t.ingredientId.equals(from.id)))
        .write(CookedAdjustmentsCompanion(ingredientId: Value(into.id)));
    for (final row in await (_db.select(
      _db.shoppingListItems,
    )..where((t) => t.ingredientId.equals(from.id))).get()) {
      await _db
          .update(_db.shoppingListItems)
          .replace(
            row.copyWith(
              ingredientId: into.id,
              // A meal's row is named for its ingredient; a typed row keeps what was typed.
              name: row.isRequirement ? itemName.toLowerCase() : row.name,
            ),
          );
    }

    final kept = await _ingredient(into.id);
    final bool groupUnset =
        kept.groupId == null || kept.groupId == otherGroupId;
    await _db
        .update(_db.ingredients)
        .replace(
          kept.copyWith(
            isStaple: kept.isStaple || from.isStaple,
            groupId: Value(
              groupUnset ? from.groupId ?? kept.groupId : kept.groupId,
            ),
            form: Value(kept.form ?? from.form),
            apiName: Value(kept.apiName ?? from.apiName),
            storeSection: Value(kept.storeSection ?? from.storeSection),
            unitSizes: Value(kept.unitSizes ?? from.unitSizes),
          ),
        );
    await (_db.delete(
      _db.ingredients,
    )..where((t) => t.id.equals(from.id))).go();
  }

  // [held] with [moving] added, where one of [moving]'s unit is [one] of [held]'s. The price is the two stocks'
  // average, and the sooner expiry stands for both.
  PantryItem _added(PantryItem held, PantryItem moving, double one) {
    final added = moving.quantity * one;
    final price = moving.unitPrice == null ? null : moving.unitPrice! / one;
    final total = held.quantity + added;
    final both = held.unitPrice != null && price != null && total > 0;
    return held.copyWith(
      quantity: total,
      unitPrice: Value(
        both
            ? (held.quantity * held.unitPrice! + added * price) / total
            : held.unitPrice ?? price,
      ),
      expiryDate: Value(_first(held.expiryDate, moving.expiryDate)),
      lastUsedAt: Value(_last(held.lastUsedAt, moving.lastUsedAt)),
      updatedAt: _last(held.updatedAt, moving.updatedAt)!,
    );
  }

  String? _first(String? a, String? b) =>
      a == null || (b != null && b.compareTo(a) < 0) ? b : a;

  String? _last(String? a, String? b) =>
      a == null || (b != null && b.compareTo(a) > 0) ? b : a;

  Future<Ingredient> _ingredient(int id) =>
      (_db.select(_db.ingredients)..where((t) => t.id.equals(id))).getSingle();
}
