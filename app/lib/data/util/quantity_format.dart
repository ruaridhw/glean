// The one way a quantity reads in recipe, pantry and shopping text. Editable field seeds do not use it: they stay
// plain decimals so they can be typed over and parsed back.
import 'unit_normalization.dart' show normalizeUnit;

const Set<String> _measuredUnits = <String>{
  'g',
  'kg',
  'oz',
  'lb',
  'ml',
  'l',
  'fl oz',
  'pint',
  'cm',
};

const Map<int, String> _kitchenFractions = <int, String>{
  25: '¼',
  50: '½',
  75: '¾',
};

// Unit names that are words, as (one, several), keyed by the stored spelling.
const Map<String, (String, String)> _words = <String, (String, String)>{
  'units': ('unit', 'units'),
  'clove': ('clove', 'cloves'),
  'slice': ('slice', 'slices'),
  'leaf': ('leaf', 'leaves'),
  'cup': ('cup', 'cups'),
  'pint': ('pint', 'pints'),
  'pinch': ('pinch', 'pinches'),
  'dash': ('dash', 'dashes'),
  'knob': ('knob', 'knobs'),
  'handful': ('handful', 'handfuls'),
  'sprig': ('sprig', 'sprigs'),
  'splash': ('splash', 'splashes'),
  'bunch': ('bunch', 'bunches'),
  'pack': ('pack', 'packs'),
  'bottle': ('bottle', 'bottles'),
  'bag': ('bag', 'bags'),
  'box': ('box', 'boxes'),
};

String _spellingOf(String unit) => normalizeUnit(
  quantity: 1,
  unit: unit,
  canonicalUnit: null,
  canonicalName: '',
)!.unit;

/// [quantity] and [unit] as they read together: "1 unit", "2 cloves", "200 g". A unit that is not a countable word
/// reads as stored.
String formatAmount(double quantity, String unit) {
  final String number = formatQuantity(quantity, unit);
  if (unit.isEmpty) return number;
  final (String, String)? word = _words[_spellingOf(unit)];
  if (word == null) return '$number $unit';
  final int hundredths = _hundredths(_shown(quantity, unit));
  return '$number ${hundredths > 0 && hundredths <= 100 ? word.$1 : word.$2}';
}

// [quantity] at the precision shown.
int _hundredths(double quantity) => (quantity * 100).round();

// A count of pieces is shown to the nearest quarter, and as a quarter while any is left.
double _shown(double quantity, String unit) {
  if (!const {'units', 'clove'}.contains(_spellingOf(unit))) return quantity;
  if (readsAsZero(quantity)) return quantity;
  final double quarters = (quantity * 4).roundToDouble();
  return (quarters == 0 ? 1 : quarters) / 4;
}

/// Whether [formatQuantity] writes [quantity] as 0.
bool readsAsZero(double quantity) => _hundredths(quantity) == 0;

/// [quantity] as text, without [unit]: at most 2 decimals, and a quarter, half or three quarters written as ¼ ½ ¾
/// for spoons, cups and counts. A count of units or cloves reads to the nearest quarter.
String formatQuantity(double quantity, String unit) {
  final int hundredths = _hundredths(_shown(quantity, unit));
  final int whole = hundredths ~/ 100;
  final int rest = hundredths.remainder(100);
  if (rest == 0) return '$whole';

  final String? fraction = _measuredUnits.contains(_spellingOf(unit))
      ? null
      : _kitchenFractions[rest];
  if (fraction != null) return whole == 0 ? fraction : '$whole$fraction';

  return (hundredths / 100).toString();
}
