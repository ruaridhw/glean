// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'recipes.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

RecipeIngredientOut _$RecipeIngredientOutFromJson(Map<String, dynamic> json) =>
    $checkedCreate(
      'RecipeIngredientOut',
      json,
      ($checkedConvert) {
        final val = RecipeIngredientOut(
          canonicalName: $checkedConvert('canonical_name', (v) => v as String),
          quantity: $checkedConvert('quantity', (v) => (v as num).toDouble()),
          unit: $checkedConvert('unit', (v) => v as String),
          preparation: $checkedConvert('preparation', (v) => v as String?),
          isOptional: $checkedConvert(
            'is_optional',
            (v) => v as bool? ?? false,
          ),
          substitutions: $checkedConvert(
            'substitutions',
            (v) =>
                (v as List<dynamic>?)?.map((e) => e as String).toList() ?? [],
          ),
        );
        return val;
      },
      fieldKeyMap: const {
        'canonicalName': 'canonical_name',
        'isOptional': 'is_optional',
      },
    );

NutritionOut _$NutritionOutFromJson(
  Map<String, dynamic> json,
) => $checkedCreate(
  'NutritionOut',
  json,
  ($checkedConvert) {
    final val = NutritionOut(
      calories: $checkedConvert(
        'calories',
        (v) => (v as num?)?.toDouble() ?? 0.0,
      ),
      proteinG: $checkedConvert(
        'protein_g',
        (v) => (v as num?)?.toDouble() ?? 0.0,
      ),
      carbohydratesG: $checkedConvert(
        'carbohydrates_g',
        (v) => (v as num?)?.toDouble() ?? 0.0,
      ),
      fatG: $checkedConvert('fat_g', (v) => (v as num?)?.toDouble() ?? 0.0),
      fibreG: $checkedConvert('fibre_g', (v) => (v as num?)?.toDouble() ?? 0.0),
      sugarG: $checkedConvert('sugar_g', (v) => (v as num?)?.toDouble() ?? 0.0),
      sodiumMg: $checkedConvert(
        'sodium_mg',
        (v) => (v as num?)?.toDouble() ?? 0.0,
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'proteinG': 'protein_g',
    'carbohydratesG': 'carbohydrates_g',
    'fatG': 'fat_g',
    'fibreG': 'fibre_g',
    'sugarG': 'sugar_g',
    'sodiumMg': 'sodium_mg',
  },
);

InstructionOut _$InstructionOutFromJson(Map<String, dynamic> json) =>
    $checkedCreate('InstructionOut', json, ($checkedConvert) {
      final val = InstructionOut(
        stepNumber: $checkedConvert('step_number', (v) => (v as num).toInt()),
        phase: $checkedConvert('phase', (v) => v as String),
        text: $checkedConvert('text', (v) => v as String),
      );
      return val;
    }, fieldKeyMap: const {'stepNumber': 'step_number'});

RecipeOut _$RecipeOutFromJson(Map<String, dynamic> json) => $checkedCreate(
  'RecipeOut',
  json,
  ($checkedConvert) {
    final val = RecipeOut(
      externalId: $checkedConvert('external_id', (v) => v as String),
      title: $checkedConvert('title', (v) => v as String),
      sourceUrl: $checkedConvert('source_url', (v) => v as String?),
      cuisine: $checkedConvert('cuisine', (v) => v as String?),
      difficulty: $checkedConvert('difficulty', (v) => v as String?),
      activeTimeMins: $checkedConvert(
        'active_time_mins',
        (v) => (v as num?)?.toInt(),
      ),
      totalTimeMins: $checkedConvert(
        'total_time_mins',
        (v) => (v as num?)?.toInt(),
      ),
      dietaryFlags: $checkedConvert(
        'dietary_flags',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList() ?? [],
      ),
      notSuitableFor: $checkedConvert(
        'not_suitable_for',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList() ?? [],
      ),
      yieldCount: $checkedConvert('yield_count', (v) => (v as num?)?.toInt()),
      nutrition: $checkedConvert(
        'nutrition',
        (v) =>
            v == null ? null : NutritionOut.fromJson(v as Map<String, dynamic>),
      ),
      instructions: $checkedConvert(
        'instructions',
        (v) =>
            (v as List<dynamic>?)
                ?.map((e) => InstructionOut.fromJson(e as Map<String, dynamic>))
                .toList() ??
            [],
      ),
      ingredients: $checkedConvert(
        'ingredients',
        (v) =>
            (v as List<dynamic>?)
                ?.map(
                  (e) =>
                      RecipeIngredientOut.fromJson(e as Map<String, dynamic>),
                )
                .toList() ??
            [],
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'externalId': 'external_id',
    'sourceUrl': 'source_url',
    'activeTimeMins': 'active_time_mins',
    'totalTimeMins': 'total_time_mins',
    'dietaryFlags': 'dietary_flags',
    'notSuitableFor': 'not_suitable_for',
    'yieldCount': 'yield_count',
  },
);

RecipeSearchResult _$RecipeSearchResultFromJson(Map<String, dynamic> json) =>
    $checkedCreate(
      'RecipeSearchResult',
      json,
      ($checkedConvert) {
        final val = RecipeSearchResult(
          externalId: $checkedConvert('external_id', (v) => v as String),
          title: $checkedConvert('title', (v) => v as String),
          cuisine: $checkedConvert('cuisine', (v) => v as String?),
          difficulty: $checkedConvert('difficulty', (v) => v as String?),
          totalTimeMins: $checkedConvert(
            'total_time_mins',
            (v) => (v as num?)?.toInt(),
          ),
          dietaryFlags: $checkedConvert(
            'dietary_flags',
            (v) =>
                (v as List<dynamic>?)?.map((e) => e as String).toList() ?? [],
          ),
        );
        return val;
      },
      fieldKeyMap: const {
        'externalId': 'external_id',
        'totalTimeMins': 'total_time_mins',
        'dietaryFlags': 'dietary_flags',
      },
    );

Map<String, dynamic> _$RecipeSearchRequestToJson(
  RecipeSearchRequest instance,
) => <String, dynamic>{
  'q': instance.q,
  'dietary_flags': instance.dietaryFlags,
  'profile': instance.profile,
};

RecipeSearchResponse _$RecipeSearchResponseFromJson(
  Map<String, dynamic> json,
) => $checkedCreate('RecipeSearchResponse', json, ($checkedConvert) {
  final val = RecipeSearchResponse(
    results: $checkedConvert(
      'results',
      (v) => (v as List<dynamic>)
          .map((e) => RecipeSearchResult.fromJson(e as Map<String, dynamic>))
          .toList(),
    ),
    total: $checkedConvert('total', (v) => (v as num).toInt()),
    hidden: $checkedConvert('hidden', (v) => (v as num?)?.toInt() ?? 0),
  );
  return val;
});

Map<String, dynamic> _$ImportUrlRequestToJson(ImportUrlRequest instance) =>
    <String, dynamic>{
      'url': instance.url,
      'rendered_html': instance.renderedHtml,
      'fetched_url': instance.fetchedUrl,
    };

Map<String, dynamic> _$DiscoverRequestToJson(DiscoverRequest instance) =>
    <String, dynamic>{
      'category': instance.category,
      'cursor': instance.cursor,
      'seed': instance.seed,
      'pantry': instance.pantry.map((e) => e.toJson()).toList(),
      'cooked_history': instance.cookedHistory.map((e) => e.toJson()).toList(),
      'dietary_flags': instance.dietaryFlags,
      'max_active_time_mins': instance.maxActiveTimeMins,
      'profile': instance.profile,
      'local_date': instance.localDate,
    };

DiscoverItem _$DiscoverItemFromJson(Map<String, dynamic> json) =>
    $checkedCreate(
      'DiscoverItem',
      json,
      ($checkedConvert) {
        final val = DiscoverItem(
          externalId: $checkedConvert('external_id', (v) => v as String),
          title: $checkedConvert('title', (v) => v as String),
          cuisine: $checkedConvert('cuisine', (v) => v as String?),
          difficulty: $checkedConvert('difficulty', (v) => v as String?),
          totalTimeMins: $checkedConvert(
            'total_time_mins',
            (v) => (v as num?)?.toInt(),
          ),
          dietaryFlags: $checkedConvert(
            'dietary_flags',
            (v) =>
                (v as List<dynamic>?)?.map((e) => e as String).toList() ?? [],
          ),
          reason: $checkedConvert('reason', (v) => v as String? ?? ''),
        );
        return val;
      },
      fieldKeyMap: const {
        'externalId': 'external_id',
        'totalTimeMins': 'total_time_mins',
        'dietaryFlags': 'dietary_flags',
      },
    );

DiscoverCategory _$DiscoverCategoryFromJson(Map<String, dynamic> json) =>
    $checkedCreate('DiscoverCategory', json, ($checkedConvert) {
      final val = DiscoverCategory(
        id: $checkedConvert('id', (v) => v as String),
        title: $checkedConvert('title', (v) => v as String),
      );
      return val;
    });

DiscoverResponse _$DiscoverResponseFromJson(Map<String, dynamic> json) =>
    $checkedCreate('DiscoverResponse', json, ($checkedConvert) {
      final val = DiscoverResponse(
        items: $checkedConvert(
          'items',
          (v) => (v as List<dynamic>)
              .map((e) => DiscoverItem.fromJson(e as Map<String, dynamic>))
              .toList(),
        ),
        categories: $checkedConvert(
          'categories',
          (v) => (v as List<dynamic>)
              .map((e) => DiscoverCategory.fromJson(e as Map<String, dynamic>))
              .toList(),
        ),
        nextCursor: $checkedConvert('next_cursor', (v) => v as String?),
      );
      return val;
    }, fieldKeyMap: const {'nextCursor': 'next_cursor'});
