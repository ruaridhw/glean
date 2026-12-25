// Unit conversion. The backend's recipe-import parser (backend/src/glean/recipes/ingredient_parser.py) is the
// reference for factors and densities; `backend/tests/recipes/test_unit_vocabulary.py` reads the tables below and
// fails when the two drift, so keep them as literal maps.
import '../models/effective_ingredient.dart';

/// The practical units an AI-proposed shopping item may carry. The backend's `ShoppingUnit` enum
/// (backend/src/glean/shopping/schemas.py) mirrors this list by hand until a shared schema package exists;
/// `backend/tests/shopping/test_unit_vocabulary.py` fails when the two differ, so change both together.
const List<String> shoppingUnits = <String>[
  'g',
  'kg',
  'ml',
  'l',
  'units',
  'pack',
  'bottle',
  'bag',
  'box',
];

/// [unit] in its one spelling if that is in [shoppingUnits], otherwise `'units'`.
String acceptedShoppingUnit(String unit) {
  final normalized = _spellingOf(unit);
  return shoppingUnits.contains(normalized) ? normalized : 'units';
}

/// Other spellings of a unit in [_units].
const Map<String, String> _unitAliases = {
  'gram': 'g',
  'grams': 'g',
  'kilo': 'kg',
  'kilos': 'kg',
  'kilogram': 'kg',
  'kilograms': 'kg',
  'ounce': 'oz',
  'ounces': 'oz',
  'lbs': 'lb',
  'pound': 'lb',
  'pounds': 'lb',
  'millilitre': 'ml',
  'millilitres': 'ml',
  'milliliter': 'ml',
  'milliliters': 'ml',
  'litre': 'l',
  'litres': 'l',
  'liter': 'l',
  'liters': 'l',
  'teaspoon': 'tsp',
  'teaspoons': 'tsp',
  'tablespoon': 'tbsp',
  'tablespoons': 'tbsp',
  'floz': 'fl oz',
  'cups': 'cup',
  'pints': 'pint',
  'unit': 'units',
  'unit(s)': 'units',
  'pcs': 'units',
  'pc': 'units',
  'piece': 'units',
  'pieces': 'units',
  'piece(s)': 'units',
  'count': 'units',
  'each': 'units',
  'ea': 'units',
  'centimetre': 'cm',
  'centimetres': 'cm',
  'centimeter': 'cm',
  'centimeters': 'cm',
  'cloves': 'clove',
  'pinches': 'pinch',
  'dashes': 'dash',
  'knobs': 'knob',
  'handfuls': 'handful',
  'sprigs': 'sprig',
  'splashes': 'splash',
  'bunches': 'bunch',
  'slices': 'slice',
  'leaves': 'leaf',
  'packs': 'pack',
  'packet': 'pack',
  'packets': 'pack',
  'packet(s)': 'pack',
  'pack(s)': 'pack',
  'bottles': 'bottle',
  'bottle(s)': 'bottle',
  'bags': 'bag',
  'bag(s)': 'bag',
  'boxes': 'box',
  'box(es)': 'box',
};

/// Every known unit: how many of its base unit one of it is. Units convert when they share a base (or, between
/// `g` and `ml`, when the ingredient has a density); a named unit or container is its own base.
const Map<String, ({double factor, String base})> _units = {
  'g': (factor: 1, base: 'g'),
  'kg': (factor: 1000, base: 'g'),
  'oz': (factor: 28.35, base: 'g'),
  'lb': (factor: 453.6, base: 'g'),
  'ml': (factor: 1, base: 'ml'),
  'l': (factor: 1000, base: 'ml'),
  'tsp': (factor: 4.92892, base: 'ml'),
  'tbsp': (factor: 14.7868, base: 'ml'),
  'fl oz': (factor: 29.57, base: 'ml'),
  'cup': (factor: 236.59, base: 'ml'),
  'pint': (factor: 568, base: 'ml'),
  'units': (factor: 1, base: 'units'),
  'cm': (factor: 1, base: 'cm'),
  'clove': (factor: 1, base: 'clove'),
  'pinch': (factor: 1, base: 'pinch'),
  'dash': (factor: 1, base: 'dash'),
  'knob': (factor: 1, base: 'knob'),
  'handful': (factor: 1, base: 'handful'),
  'sprig': (factor: 1, base: 'sprig'),
  'splash': (factor: 1, base: 'splash'),
  'bunch': (factor: 1, base: 'bunch'),
  'slice': (factor: 1, base: 'slice'),
  'leaf': (factor: 1, base: 'leaf'),
  'pack': (factor: 1, base: 'pack'),
  'bottle': (factor: 1, base: 'bottle'),
  'bag': (factor: 1, base: 'bag'),
  'box': (factor: 1, base: 'box'),
};

/// Density (g per ml) for volume <-> mass conversions, by ingredient name.
const Map<String, double> _ingredientDensity = {
  'butter': 0.959,
  'unsalted butter': 0.959,
  'salted butter': 0.959,
  'flour': 0.593,
  'plain flour': 0.593,
  'all-purpose flour': 0.593,
  'self-raising flour': 0.593,
  'bread flour': 0.593,
  'sugar': 0.845,
  'caster sugar': 0.845,
  'granulated sugar': 0.845,
  'white sugar': 0.845,
  'brown sugar': 0.845,
  'icing sugar': 0.561,
  'cocoa powder': 0.469,
  'baking soda': 1.08,
  'baking powder': 0.9,
  'rice': 0.888,
  'basmati rice': 0.888,
  'long grain rice': 0.888,
  'white rice': 0.888,
  'oats': 0.41,
  'rolled oats': 0.41,
  'honey': 1.42,
  'maple syrup': 1.32,
  'milk': 1.03,
  'cream': 1.01,
  'water': 1.0,
};

/// The one spelling of [unit]: trimmed, lowercased and with synonyms folded. An unknown unit passes through.
String _spellingOf(String unit) {
  final normalized = unit.toLowerCase().trim();
  return _unitAliases[normalized] ?? normalized;
}

/// The canonical unit a newly-resolved ingredient should normalise into, derived from the first unit it was
/// added under (see `IngredientsRepository.resolveOrCreate`). A mass or volume unit resolves to `'g'`/`'ml'`, a
/// count to `'units'` and a named unit to itself; an unknown unit becomes canonical verbatim, so a later
/// unconvertible add fails loudly (see `PantryRepository._upsert`).
String canonicalUnitFor(String unit) {
  final spelling = _spellingOf(unit);
  return _units[spelling]?.base ?? spelling;
}

enum NormalizeSource { identity, lookup, density, pieceWeight }

class NormalizeResult {
  const NormalizeResult({
    required this.quantity,
    required this.unit,
    required this.source,
  });

  final double quantity;
  final String unit;
  final NormalizeSource source;
}

/// Converts `quantity`/`unit` into `canonicalUnit`, which may be any unit. Volume and mass meet through the density
/// table, keyed by `canonicalName`; counts meet weights and each other through what one piece of [ingredient] comes
/// to, when its catalogue item says. The result's unit is `canonicalUnit` in its one spelling. Returns null when no
/// conversion path exists (caller falls back to the raw quantity/unit).
NormalizeResult? normalizeUnit({
  required double quantity,
  required String unit,
  required String? canonicalUnit,
  required String canonicalName,
  EffectiveIngredient? ingredient,
}) {
  final from = _spellingOf(unit);
  final to = canonicalUnit == null ? from : _spellingOf(canonicalUnit);
  if (from == to) {
    return NormalizeResult(
      quantity: quantity,
      unit: to,
      source: NormalizeSource.identity,
    );
  }

  var source = _units[from];
  var target = _units[to];
  if (source == null || target == null) return null;

  var method = NormalizeSource.lookup;
  if (source.base != target.base) {
    // A count with a known piece weight stands for that much of the unit the weight is in.
    ({double factor, String base}) weighed(({double factor, String base}) u) {
      final amount = ingredient?.stockAmountPerUnit[u.base];
      final amountUnit = _units[ingredient?.amountUnit];
      if (amount == null || amountUnit == null) return u;
      method = NormalizeSource.pieceWeight;
      return (
        factor: u.factor * amount * amountUnit.factor,
        base: amountUnit.base,
      );
    }

    source = weighed(source);
    target = weighed(target);
  }

  var baseQuantity = quantity * source.factor;
  if (source.base != target.base) {
    final density =
        _ingredientDensity[canonicalName.split(',').first.trim().toLowerCase()];
    if (density == null) return null;
    if (source.base == 'ml' && target.base == 'g') {
      baseQuantity *= density;
    } else if (source.base == 'g' && target.base == 'ml') {
      baseQuantity /= density;
    } else {
      return null;
    }
    method = NormalizeSource.density;
  }
  return NormalizeResult(
    quantity: baseQuantity / target.factor,
    unit: to,
    source: method,
  );
}
