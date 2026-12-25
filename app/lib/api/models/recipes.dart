import 'package:json_annotation/json_annotation.dart';

import 'meal_plan.dart';

part 'recipes.g.dart';

/// Recipe ingredient as returned inside a [RecipeOut].
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class RecipeIngredientOut {
  const RecipeIngredientOut({
    required this.canonicalName,
    required this.quantity,
    required this.unit,
    this.preparation,
    this.isOptional = false,
    this.substitutions = const [],
  });

  factory RecipeIngredientOut.fromJson(Map<String, dynamic> json) =>
      _$RecipeIngredientOutFromJson(json);

  final String canonicalName;
  final double quantity;
  final String unit;
  final String? preparation;
  @JsonKey(defaultValue: false)
  final bool isOptional;
  @JsonKey(defaultValue: <String>[])
  final List<String> substitutions;
}

/// The 7 canonical nutrition fields, mirroring the backend's `NutritionFields` (`backend/src/glean/nutrition.py`).
/// Stored but not shown in the UI yet; modelled so it round-trips without data loss.
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class NutritionOut {
  const NutritionOut({
    this.calories = 0,
    this.proteinG = 0,
    this.carbohydratesG = 0,
    this.fatG = 0,
    this.fibreG = 0,
    this.sugarG = 0,
    this.sodiumMg = 0,
  });

  factory NutritionOut.fromJson(Map<String, dynamic> json) =>
      _$NutritionOutFromJson(json);

  @JsonKey(defaultValue: 0.0)
  final double calories;
  @JsonKey(defaultValue: 0.0)
  final double proteinG;
  @JsonKey(defaultValue: 0.0)
  final double carbohydratesG;
  @JsonKey(defaultValue: 0.0)
  final double fatG;
  @JsonKey(defaultValue: 0.0)
  final double fibreG;
  @JsonKey(defaultValue: 0.0)
  final double sugarG;
  @JsonKey(defaultValue: 0.0)
  final double sodiumMg;
}

/// An ordered recipe instruction step.
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class InstructionOut {
  const InstructionOut({
    required this.stepNumber,
    required this.phase,
    required this.text,
  });

  factory InstructionOut.fromJson(Map<String, dynamic> json) =>
      _$InstructionOutFromJson(json);

  final int stepNumber;
  final String phase;
  final String text;
}

/// Recipe detail — the response of `GET /recipes/{id}` and
/// `POST /recipes/import-url`.
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class RecipeOut {
  const RecipeOut({
    required this.externalId,
    required this.title,
    this.sourceUrl,
    this.cuisine,
    this.difficulty,
    this.activeTimeMins,
    this.totalTimeMins,
    this.dietaryFlags = const [],
    this.notSuitableFor = const [],
    this.yieldCount,
    this.nutrition,
    this.instructions = const [],
    this.ingredients = const [],
  });

  factory RecipeOut.fromJson(Map<String, dynamic> json) =>
      _$RecipeOutFromJson(json);

  final String externalId;
  final String title;

  /// Shown as tappable attribution for imported recipes.
  final String? sourceUrl;
  final String? cuisine;
  final String? difficulty;
  final int? activeTimeMins;
  final int? totalTimeMins;
  @JsonKey(defaultValue: <String>[])
  final List<String> dietaryFlags;
  @JsonKey(defaultValue: <String>[])
  final List<String> notSuitableFor;
  final int? yieldCount;
  final NutritionOut? nutrition;
  @JsonKey(defaultValue: <InstructionOut>[])
  final List<InstructionOut> instructions;
  @JsonKey(defaultValue: <RecipeIngredientOut>[])
  final List<RecipeIngredientOut> ingredients;
}

/// Compact recipe result inside a [RecipeSearchResponse].
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class RecipeSearchResult {
  const RecipeSearchResult({
    required this.externalId,
    required this.title,
    this.cuisine,
    this.difficulty,
    this.totalTimeMins,
    this.dietaryFlags = const [],
  });

  factory RecipeSearchResult.fromJson(Map<String, dynamic> json) =>
      _$RecipeSearchResultFromJson(json);

  final String externalId;
  final String title;
  final String? cuisine;
  final String? difficulty;
  final int? totalTimeMins;
  @JsonKey(defaultValue: <String>[])
  final List<String> dietaryFlags;
}

/// Request body for `POST /recipes/search`. The backend leaves out what the household cannot or would rather not eat.
@JsonSerializable(fieldRename: FieldRename.snake, createFactory: false)
class RecipeSearchRequest {
  const RecipeSearchRequest({
    required this.q,
    required this.dietaryFlags,
    this.profile,
  });

  final String q;
  final List<String> dietaryFlags;

  /// As `MealPlanRequest.profile`.
  final Map<String, dynamic>? profile;

  Map<String, dynamic> toJson() => _$RecipeSearchRequestToJson(this);
}

/// Response body for `POST /recipes/search`.
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class RecipeSearchResponse {
  const RecipeSearchResponse({
    required this.results,
    required this.total,
    this.hidden = 0,
  });

  factory RecipeSearchResponse.fromJson(Map<String, dynamic> json) =>
      _$RecipeSearchResponseFromJson(json);

  final List<RecipeSearchResult> results;
  final int total;

  /// Matches left out because they do not fit the household.
  final int hidden;
}

/// Request body for `POST /recipes/import-url`.
@JsonSerializable(fieldRename: FieldRename.snake, createFactory: false)
class ImportUrlRequest {
  const ImportUrlRequest({
    required this.url,
    this.renderedHtml,
    this.fetchedUrl,
  });

  final String url;
  final String? renderedHtml;
  final String? fetchedUrl;

  Map<String, dynamic> toJson() => _$ImportUrlRequestToJson(this);
}

/// Request body for `POST /recipes/discover`: one page of one category. Every page of a browse carries the same
/// household snapshot and [seed]; only [category] and [cursor] differ.
@JsonSerializable(
  fieldRename: FieldRename.snake,
  createFactory: false,
  explicitToJson: true,
)
class DiscoverRequest {
  const DiscoverRequest({
    required this.seed,
    required this.pantry,
    required this.dietaryFlags,
    this.cookedHistory = const [],
    this.profile,
    this.maxActiveTimeMins,
    this.localDate,
    this.category = forYou,
    this.cursor,
  });

  /// The category the backend opens a browse on.
  static const String forYou = 'for_you';

  final String category;

  /// [DiscoverResponse.nextCursor] of the page before, for the same category.
  final String? cursor;
  final int seed;
  final List<CompressedPantryItem> pantry;
  final List<CookedHistoryItem> cookedHistory;
  final List<String> dietaryFlags;
  final int? maxActiveTimeMins;

  /// As `MealPlanRequest.profile`.
  final Map<String, dynamic>? profile;

  /// As `MealPlanRequest.localDate`.
  final String? localDate;

  DiscoverRequest page(String category, String? cursor) => DiscoverRequest(
    seed: seed,
    pantry: pantry,
    cookedHistory: cookedHistory,
    dietaryFlags: dietaryFlags,
    maxActiveTimeMins: maxActiveTimeMins,
    profile: profile,
    localDate: localDate,
    category: category,
    cursor: cursor,
  );

  Map<String, dynamic> toJson() => _$DiscoverRequestToJson(this);
}

/// One card of a Discover feed. [reason] is empty when there is nothing to say.
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class DiscoverItem extends RecipeSearchResult {
  const DiscoverItem({
    required super.externalId,
    required super.title,
    super.cuisine,
    super.difficulty,
    super.totalTimeMins,
    super.dietaryFlags,
    this.reason = '',
  });

  factory DiscoverItem.fromJson(Map<String, dynamic> json) =>
      _$DiscoverItemFromJson(json);

  @JsonKey(defaultValue: '')
  final String reason;
}

/// A category that currently holds at least one recipe.
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class DiscoverCategory {
  const DiscoverCategory({required this.id, required this.title});

  factory DiscoverCategory.fromJson(Map<String, dynamic> json) =>
      _$DiscoverCategoryFromJson(json);

  final String id;
  final String title;
}

/// Response body for `POST /recipes/discover`.
@JsonSerializable(fieldRename: FieldRename.snake, createToJson: false)
class DiscoverResponse {
  const DiscoverResponse({
    required this.items,
    required this.categories,
    this.nextCursor,
  });

  factory DiscoverResponse.fromJson(Map<String, dynamic> json) =>
      _$DiscoverResponseFromJson(json);

  final List<DiscoverItem> items;

  /// Null on the last page.
  final String? nextCursor;
  final List<DiscoverCategory> categories;
}
