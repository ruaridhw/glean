// How much one of a unit of an ingredient comes to: the catalogue's piece weights, and the sizes the household
// gave when asked.
import 'dart:convert';

/// [amount] of [unit] (`g`, `ml` or `units`).
typedef UnitSize = ({double amount, String unit});

/// By the unit one of which is sized (`units`, `clove`, `pack`, ...).
typedef UnitSizes = Map<String, UnitSize>;

/// The household's own sizes for one ingredient, as `unit_sizes` holds them.
class HouseholdSizes {
  const HouseholdSizes({this.sizes = const {}, this.receiptUnit});

  final UnitSizes sizes;

  /// What "1 units" on a receipt stands for, once the household has said: `units` (a piece) or `pack`.
  final String? receiptUnit;

  static HouseholdSizes decode(String? json) {
    if (json == null) return const HouseholdSizes();
    final map = jsonDecode(json) as Map<String, dynamic>;
    return HouseholdSizes(
      sizes: {
        for (final MapEntry(:key, :value)
            in (map['sizes'] as Map<String, dynamic>).entries)
          key: (
            amount: (value['amount'] as num).toDouble(),
            unit: value['unit'] as String,
          ),
      },
      receiptUnit: map['receipt_unit'] as String?,
    );
  }

  String encode() => jsonEncode({
    'sizes': {
      for (final MapEntry(:key, :value) in sizes.entries)
        key: {'amount': value.amount, 'unit': value.unit},
    },
    'receipt_unit': receiptUnit,
  });

  /// These sizes, with [other]'s for whatever these do not say.
  HouseholdSizes over(HouseholdSizes other) => HouseholdSizes(
    sizes: {...other.sizes, ...sizes},
    receiptUnit: receiptUnit ?? other.receiptUnit,
  );
}
