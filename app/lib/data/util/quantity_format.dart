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

// [quantity] at the precision shown.
int _hundredths(double quantity) => (quantity * 100).round();

/// Whether [formatQuantity] writes [quantity] as 0.
bool readsAsZero(double quantity) => _hundredths(quantity) == 0;

/// [quantity] as text, without [unit]: at most 2 decimals, and a quarter, half or three quarters written as ¼ ½ ¾
/// for spoons, cups and counts.
String formatQuantity(double quantity, String unit) {
  final int hundredths = _hundredths(quantity);
  final int whole = hundredths ~/ 100;
  final int rest = hundredths.remainder(100);
  if (rest == 0) return '$whole';

  final String spelling = normalizeUnit(
    quantity: quantity,
    unit: unit,
    canonicalUnit: null,
    canonicalName: '',
  )!.unit;
  final String? fraction = _measuredUnits.contains(spelling)
      ? null
      : _kitchenFractions[rest];
  if (fraction != null) return whole == 0 ? fraction : '$whole$fraction';

  return (hundredths / 100).toString();
}
