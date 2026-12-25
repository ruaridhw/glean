// Recipe persistence, scoped by `userId`: the local `recipes` table is a user's saved/imported library, not
// the server-side search corpus.
//
// `getByExternalId` attaches dietary flags like `getById`, so an already-saved recipe reached by external id
// keeps its tags. `deleteRecipe` needs no special-casing for referencing plan entries:
// `meal_plan_entries.recipe_id` is `onDelete: setNull` and `recipeTitle` is snapshotted.
import 'dart:convert';

import 'package:drift/drift.dart';

import '../database.dart';
import '../deletion_snapshots.dart';
import '../models/recipe_view.dart';
import 'ingredients_repository.dart';

class SaveRecipeIngredient {
  const SaveRecipeIngredient({
    required this.canonicalName,
    required this.quantity,
    required this.unit,
    this.preparation,
    this.isOptional = false,
    this.substitutions = const [],
  });

  final String canonicalName;
  final double quantity;
  final String unit;
  final String? preparation;
  final bool isOptional;
  final List<String> substitutions;
}

class RecipesRepository {
  RecipesRepository(this._db, this._ingredients);

  final GleanDatabase _db;
  final IngredientsRepository _ingredients;

  Stream<List<RecipeView>> watchSaved(String userId) => _savedQuery(userId)
      .watch()
      .asyncMap((rows) => _attachDietaryFlags(rows.map(_mapRecipe).toList()));

  /// One-shot twin of [watchSaved]: same query, a plain `.get()` rather than
  /// a subscription opened and immediately cancelled.
  Future<List<RecipeView>> getSaved(String userId) async => _attachDietaryFlags(
    (await _savedQuery(userId).get()).map(_mapRecipe).toList(),
  );

  SimpleSelectStatement<$RecipesTable, Recipe> _savedQuery(String userId) =>
      _db.select(_db.recipes)
        ..where((t) => t.userId.equals(userId))
        ..orderBy([(t) => OrderingTerm.desc(t.id)]);

  Future<RecipeView?> getById({required int id, required String userId}) async {
    final row =
        await (_db.select(_db.recipes)
              ..where((t) => t.id.equals(id) & t.userId.equals(userId)))
            .getSingleOrNull();
    if (row == null) return null;
    final withFlags = await _attachDietaryFlags([_mapRecipe(row)]);
    return withFlags.first;
  }

  Future<RecipeView?> getByExternalId({
    required String externalId,
    required String userId,
  }) async {
    final row =
        await (_db.select(_db.recipes)..where(
              (t) => t.externalId.equals(externalId) & t.userId.equals(userId),
            ))
            .getSingleOrNull();
    if (row == null) return null;
    final withFlags = await _attachDietaryFlags([_mapRecipe(row)]);
    return withFlags.first;
  }

  Future<int> save({
    required String userId,
    String? externalId,
    required String title,
    String? sourceUrl,
    String? cuisine,
    String? difficulty,
    int? activeTimeMins,
    int? totalTimeMins,
    List<String> dietaryFlags = const [],
    List<String> notSuitableFor = const [],
    int? yieldCount,
    String? nutrition,
    List<RecipeInstructionStep> instructions = const [],
    required List<SaveRecipeIngredient> ingredients,
  }) {
    return _db.transaction(() async {
      final recipeId = await _db
          .into(_db.recipes)
          .insert(
            RecipesCompanion.insert(
              userId: userId,
              externalId: Value(externalId),
              title: title,
              sourceUrl: Value(sourceUrl),
              cuisine: Value(cuisine),
              difficulty: Value(difficulty),
              activeTimeMins: Value(activeTimeMins),
              totalTimeMins: Value(totalTimeMins),
              notSuitableFor: Value(jsonEncode(notSuitableFor)),
              yieldCount: Value(yieldCount),
              nutrition: Value(nutrition),
              instructions: Value(
                jsonEncode(instructions.map((s) => s.toJson()).toList()),
              ),
            ),
          );

      for (final flag in dietaryFlags) {
        await _db
            .into(_db.recipeDietaryFlags)
            .insert(
              RecipeDietaryFlagsCompanion.insert(
                recipeId: recipeId,
                flag: flag,
              ),
              mode: InsertMode.insertOrIgnore,
            );
      }

      for (final ing in ingredients) {
        // Recipe endpoints return no group, so this ingredient may stay unclassified until a pantry/shopping
        // resolution upgrades it. Deliberately no `unit:`: a recipe's unit reflects that recipe's phrasing, not how
        // the ingredient is stocked.
        final said = await _ingredients.meaning(ing.canonicalName, ing.unit);
        final ingredient = await _ingredients.resolveOrCreate(
          canonicalName: said.name,
        );
        await _db
            .into(_db.recipeIngredients)
            .insert(
              RecipeIngredientsCompanion.insert(
                recipeId: recipeId,
                ingredientId: ingredient.id,
                quantity: ing.quantity,
                // "To taste" has no amount for a unit to count.
                unit: ing.quantity > 0 ? said.unit : ing.unit,
                preparation: Value(ing.preparation ?? said.preparation),
                isOptional: Value(ing.isOptional),
                substitutions: Value(jsonEncode(ing.substitutions)),
              ),
            );
      }

      return recipeId;
    });
  }

  Future<List<RecipeIngredientView>> getIngredients(int recipeId) async {
    final query = _db.select(_db.recipeIngredients).join([
      innerJoin(
        _db.ingredients,
        _db.ingredients.id.equalsExp(_db.recipeIngredients.ingredientId),
      ),
    ])..where(_db.recipeIngredients.recipeId.equals(recipeId));
    final rows = await query.get();
    return rows.map((row) {
      final ri = row.readTable(_db.recipeIngredients);
      final ing = row.readTable(_db.ingredients);
      return RecipeIngredientView(
        id: ri.id,
        recipeId: ri.recipeId,
        ingredientId: ri.ingredientId,
        quantity: ri.quantity,
        unit: ri.unit,
        preparation: ri.preparation,
        isOptional: ri.isOptional,
        substitutions: (jsonDecode(ri.substitutions) as List).cast<String>(),
        ingredient: IngredientView(
          id: ing.id,
          canonicalName: ing.canonicalName,
          apiName: ing.apiName,
          groupId: ing.groupId,
          canonicalUnit: ing.canonicalUnit,
          isStaple: ing.isStaple,
        ),
      );
    }).toList();
  }

  Future<DeletedRecipe> deleteWithSnapshot({
    required int id,
    required String userId,
  }) => _db.transaction(() async {
    final recipe = await (_db.select(
      _db.recipes,
    )..where((t) => t.id.equals(id) & t.userId.equals(userId))).getSingle();
    final ingredients = await (_db.select(
      _db.recipeIngredients,
    )..where((t) => t.recipeId.equals(id))).get();
    final flags = await (_db.select(
      _db.recipeDietaryFlags,
    )..where((t) => t.recipeId.equals(id))).get();
    final entries = await (_db.select(
      _db.mealPlanEntries,
    )..where((t) => t.recipeId.equals(id) & t.userId.equals(userId))).get();
    await deleteRecipe(id: id, userId: userId);
    return DeletedRecipe(
      recipe,
      ingredients,
      flags,
      entries.map((e) => e.id).toList(),
    );
  });

  Future<void> restoreDeleted({
    required DeletedRecipe snapshot,
    required String userId,
  }) => _db.transaction(() async {
    if (snapshot.recipe.userId != userId) {
      throw ArgumentError('Undo belongs to another user');
    }
    await _db.into(_db.recipes).insert(snapshot.recipe.toCompanion(false));
    for (final ingredient in snapshot.ingredients) {
      await _db
          .into(_db.recipeIngredients)
          .insert(ingredient.toCompanion(false));
    }
    for (final flag in snapshot.flags) {
      await _db.into(_db.recipeDietaryFlags).insert(flag.toCompanion(false));
    }
    for (final id in snapshot.linkedEntries) {
      await (_db.update(_db.mealPlanEntries)..where(
            (t) =>
                t.id.equals(id) & t.userId.equals(userId) & t.recipeId.isNull(),
          ))
          .write(MealPlanEntriesCompanion(recipeId: Value(snapshot.recipe.id)));
    }
  });

  Future<void> deleteRecipe({required int id, required String userId}) {
    return (_db.delete(
      _db.recipes,
    )..where((t) => t.id.equals(id) & t.userId.equals(userId))).go();
  }

  RecipeView _mapRecipe(Recipe row) {
    return RecipeView(
      id: row.id,
      userId: row.userId,
      externalId: row.externalId,
      title: row.title,
      sourceUrl: row.sourceUrl,
      cuisine: row.cuisine,
      difficulty: row.difficulty,
      activeTimeMins: row.activeTimeMins,
      totalTimeMins: row.totalTimeMins,
      notSuitableFor: (jsonDecode(row.notSuitableFor) as List).cast<String>(),
      yieldCount: row.yieldCount,
      nutrition: row.nutrition,
      instructions: (jsonDecode(row.instructions) as List)
          .map((e) => RecipeInstructionStep.fromJson(e as Map<String, dynamic>))
          .toList(),
      lastCookedAt: row.lastCookedAt == null
          ? null
          : DateTime.parse(row.lastCookedAt!),
      dietaryFlags: const [],
    );
  }

  Future<List<RecipeView>> _attachDietaryFlags(List<RecipeView> rows) async {
    if (rows.isEmpty) return rows;
    final ids = rows.map((r) => r.id).toList();
    final flagRows = await (_db.select(
      _db.recipeDietaryFlags,
    )..where((t) => t.recipeId.isIn(ids))).get();
    final byRecipe = <int, List<String>>{};
    for (final f in flagRows) {
      byRecipe.putIfAbsent(f.recipeId, () => []).add(f.flag);
    }
    return [
      for (final r in rows) r.withDietaryFlags(byRecipe[r.id] ?? const []),
    ];
  }
}
