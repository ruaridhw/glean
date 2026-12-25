// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'parsed_ingredient.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

ParsedIngredient _$ParsedIngredientFromJson(
  Map<String, dynamic> json,
) => $checkedCreate(
  'ParsedIngredient',
  json,
  ($checkedConvert) {
    final val = ParsedIngredient(
      name: $checkedConvert('name', (v) => v as String),
      quantity: $checkedConvert('quantity', (v) => (v as num).toDouble()),
      unit: $checkedConvert('unit', (v) => v as String),
      foodGroup: $checkedConvert('food_group', (v) => requireFoodGroup(v)),
      confidence: $checkedConvert('confidence', (v) => (v as num).toDouble()),
      ingredientGroup: $checkedConvert('ingredient_group', (v) => v as String?),
      category: $checkedConvert('category', (v) => v as String?),
      unitPrice: $checkedConvert('unit_price', (v) => (v as num?)?.toDouble()),
      sizeEstimated: $checkedConvert(
        'size_estimated',
        (v) => v as bool? ?? false,
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'foodGroup': 'food_group',
    'ingredientGroup': 'ingredient_group',
    'unitPrice': 'unit_price',
    'sizeEstimated': 'size_estimated',
  },
);

Map<String, dynamic> _$ParsedIngredientToJson(ParsedIngredient instance) =>
    <String, dynamic>{
      'name': instance.name,
      'quantity': instance.quantity,
      'unit': instance.unit,
      'food_group': instance.foodGroup,
      'confidence': instance.confidence,
      'ingredient_group': instance.ingredientGroup,
      'category': instance.category,
      'unit_price': instance.unitPrice,
      'size_estimated': instance.sizeEstimated,
    };
