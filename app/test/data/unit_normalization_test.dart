// Real-outcome tests for `normalizeUnit`/`canonicalUnitFor`.
//
// Ported from the Expo app's `src/normalization/units.ts` test suite
// (`git show 906c9bb^:mobile/src/__tests__/normalization/units.test.ts`) —
// this file previously had **no test at all**: nothing exercised
// `normalizeUnit` in isolation, so a `canonicalUnit` that was always null
// never tripped anything here.
import 'package:glean/data/util/unit_normalization.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('acceptedShoppingUnit', () {
    test('keeps every unit in the shopping vocabulary', () {
      for (final unit in shoppingUnits) {
        expect(acceptedShoppingUnit(unit), unit);
      }
    });

    test('tolerates case and surrounding space', () {
      expect(acceptedShoppingUnit(' Bottle '), 'bottle');
    });

    test('falls back to a plain count for anything else', () {
      expect(acceptedShoppingUnit('bunch'), 'units');
      expect(acceptedShoppingUnit('tbsp'), 'units');
      expect(acceptedShoppingUnit(''), 'units');
    });
  });

  group('normalizeUnit', () {
    test('returns identity when unit matches canonicalUnit', () {
      final result = normalizeUnit(
        quantity: 500,
        unit: 'g',
        canonicalUnit: 'g',
        canonicalName: 'chicken breast',
      );
      expect(result?.quantity, 500);
      expect(result?.unit, 'g');
      expect(result?.source, NormalizeSource.identity);
    });

    test('returns identity when canonicalUnit is null', () {
      final result = normalizeUnit(
        quantity: 2,
        unit: 'units',
        canonicalUnit: null,
        canonicalName: 'egg',
      );
      expect(result?.quantity, 2);
      expect(result?.unit, 'units');
      expect(result?.source, NormalizeSource.identity);
    });

    test('converts kg -> g', () {
      final result = normalizeUnit(
        quantity: 0.5,
        unit: 'kg',
        canonicalUnit: 'g',
        canonicalName: 'beef mince',
      );
      expect(result?.quantity, closeTo(500, 0.1));
      expect(result?.unit, 'g');
      expect(result?.source, NormalizeSource.lookup);
    });

    test('converts L -> ml', () {
      final result = normalizeUnit(
        quantity: 1.5,
        unit: 'l',
        canonicalUnit: 'ml',
        canonicalName: 'whole milk',
      );
      expect(result?.quantity, closeTo(1500, 0.1));
      expect(result?.unit, 'ml');
      expect(result?.source, NormalizeSource.lookup);
    });

    test('converts cup of flour -> g via density', () {
      final result = normalizeUnit(
        quantity: 1,
        unit: 'cup',
        canonicalUnit: 'g',
        canonicalName: 'plain flour',
      );
      // 1 cup = 236.588ml x 0.593 g/ml ~= 140.3g
      expect(result?.quantity, closeTo(140.3, 0.5));
      expect(result?.unit, 'g');
      expect(result?.source, NormalizeSource.density);
    });

    test('converts kg of milk -> ml via density (reverse direction)', () {
      // The reverse of the cup-of-flour case: a mass source unit converting
      // into a volume canonical unit. Not in the original suite, but the
      // reverse branch (`conv.to == 'g' && canonicalUnit == 'ml'`) has no
      // other coverage otherwise.
      final result = normalizeUnit(
        quantity: 103,
        unit: 'kg',
        canonicalUnit: 'ml',
        canonicalName: 'milk',
      );
      // 103kg -> 103000g / 1.03 g per ml = 100000ml.
      expect(result?.quantity, closeTo(100000, 1));
      expect(result?.unit, 'ml');
      expect(result?.source, NormalizeSource.density);
    });

    test('base ml converts to g using a known density', () {
      final result = normalizeUnit(
        quantity: 500,
        unit: 'ml',
        canonicalUnit: 'g',
        canonicalName: 'milk',
      );
      expect(result?.quantity, 515);
      expect(result?.unit, 'g');
    });

    test('base g converts to ml using a known density', () {
      final result = normalizeUnit(
        quantity: 515,
        unit: 'g',
        canonicalUnit: 'ml',
        canonicalName: 'milk',
      );
      expect(result?.quantity, closeTo(500, 1e-9));
      expect(result?.unit, 'ml');
    });

    test('returns null for unknown ambiguous conversion', () {
      final result = normalizeUnit(
        quantity: 1,
        unit: 'head',
        canonicalUnit: 'units',
        canonicalName: 'garlic',
      );
      expect(result, isNull);
    });

    test('returns null when a volume/mass unit has no density entry for the '
        'ingredient', () {
      // 'saffron' has no row in the density table, so a volume->mass
      // conversion has nothing to fall back on — must fail rather than
      // guess, since a wrong density would silently corrupt the quantity
      // (exactly the class of bug `canonicalUnit` exists to prevent).
      final result = normalizeUnit(
        quantity: 1,
        unit: 'tsp',
        canonicalUnit: 'g',
        canonicalName: 'saffron',
      );
      expect(result, isNull);
    });

    test('unit comparison is case- and whitespace-insensitive', () {
      final result = normalizeUnit(
        quantity: 2,
        unit: ' KG ',
        canonicalUnit: 'g',
        canonicalName: 'beef mince',
      );
      expect(result?.quantity, closeTo(2000, 0.1));
      expect(result?.unit, 'g');
      expect(result?.source, NormalizeSource.lookup);
    });
  });

  group('any compatible unit converts to any other', () {
    const cases = <(double, String, String, String, double, String)>[
      (500, 'g', 'kg', 'mince', 0.5, 'kg'),
      (2, 'kg', ' KG ', 'mince', 2, 'kg'),
      (500, 'g', 'grams', 'mince', 500, 'g'),
      (2, 'kilos', 'Gram', 'mince', 2000, 'g'),
      (250, 'ml', 'l', 'stock', 0.25, 'l'),
      (1.5, 'l', 'ml', 'stock', 1500, 'ml'),
      (3, 'tsp', 'tbsp', 'soy sauce', 1, 'tbsp'),
      (2, 'tablespoons', 'millilitres', 'soy sauce', 29.57356, 'ml'),
      (1, 'pint', 'ml', 'stout', 568, 'ml'),
      (1, 'cup', 'ml', 'stock', 236.59, 'ml'),
      (1, 'floz', 'fl oz', 'gin', 1, 'fl oz'),
      (1, 'fl oz', 'ml', 'gin', 29.57, 'ml'),
      (1, 'lb', 'g', 'mince', 453.6, 'g'),
      (1, 'oz', 'g', 'mince', 28.35, 'g'),
      (1, 'cup', 'kg', 'plain flour', 0.14029787, 'kg'),
      (1, 'kg', 'cups', 'water', 4.2267213, 'cup'),
      (1, 'cup', 'g', 'all-purpose flour', 140.29787, 'g'),
      (1, 'cup', 'g', 'White Sugar, sifted', 199.91855, 'g'),
      (1, 'cup', 'g', 'basmati rice', 210.09192, 'g'),
      (1, 'cup', 'g', 'unsalted butter', 226.88981, 'g'),
      (4, 'pinches', 'pinch', 'salt', 4, 'pinch'),
      (2, 'Cloves', 'clove', 'garlic', 2, 'clove'),
      (3, 'centimetres', 'cm', 'ginger', 3, 'cm'),
      (2, 'packets', 'pack', 'yeast', 2, 'pack'),
      (2, 'boxes', 'box', 'eggs', 2, 'box'),
    ];
    for (final (quantity, from, to, name, expected, unit) in cases) {
      test('$quantity $from of $name is $expected $unit', () {
        final result = normalizeUnit(
          quantity: quantity,
          unit: from,
          canonicalUnit: to,
          canonicalName: name,
        );
        expect(result?.quantity, closeTo(expected, 1e-4));
        expect(result?.unit, unit);
      });
    }
  });

  group('round trips return the starting amount', () {
    const cases = <(String, String, String)>[
      ('g', 'kg', 'mince'),
      ('oz', 'lb', 'mince'),
      ('ml', 'l', 'stock'),
      ('tsp', 'cup', 'soy sauce'),
      ('pint', 'fl oz', 'stout'),
      ('cup', 'kg', 'plain flour'),
      ('lb', 'l', 'milk'),
      ('pcs', 'units', 'egg'),
    ];
    for (final (from, to, name) in cases) {
      test('$from -> $to -> $from', () {
        final there = normalizeUnit(
          quantity: 7,
          unit: from,
          canonicalUnit: to,
          canonicalName: name,
        )!;
        final back = normalizeUnit(
          quantity: there.quantity,
          unit: there.unit,
          canonicalUnit: from,
          canonicalName: name,
        )!;
        expect(back.quantity, closeTo(7, 1e-9));
      });
    }
  });

  group('every count spelling is one unit', () {
    const spellings = <String>[
      'pcs',
      'pc',
      'piece',
      'pieces',
      'unit',
      'units',
      'unit(s)',
      'count',
      'each',
      'ea',
    ];
    for (final from in spellings) {
      test(from, () {
        expect(canonicalUnitFor(from), 'units');
        for (final to in spellings) {
          final result = normalizeUnit(
            quantity: 3,
            unit: from,
            canonicalUnit: to,
            canonicalName: 'onion',
          );
          expect(result?.quantity, 3, reason: to);
          expect(result?.unit, 'units', reason: to);
        }
      });
    }
  });

  group('units with no conversion path', () {
    const cases = <(String, String)>[
      ('clove', 'units'),
      ('pack', 'units'),
      ('bottle', 'ml'),
      ('bag', 'box'),
      ('pinch', 'dash'),
      ('cm', 'g'),
      ('g', 'units'),
      ('', 'g'),
      ('g', ''),
    ];
    for (final (from, to) in cases) {
      test('"$from" to "$to" is null', () {
        final result = normalizeUnit(
          quantity: 1,
          unit: from,
          canonicalUnit: to,
          canonicalName: 'milk',
        );
        expect(result, isNull);
      });
    }

    test('blank stays blank', () {
      final result = normalizeUnit(
        quantity: 1,
        unit: ' ',
        canonicalUnit: '',
        canonicalName: 'salt',
      );
      expect(result?.unit, '');
      expect(canonicalUnitFor(' '), '');
    });
  });

  group('canonicalUnitFor', () {
    test('folds the plurals of parts of an ingredient', () {
      expect(canonicalUnitFor('slices'), 'slice');
      expect(canonicalUnitFor('Leaves'), 'leaf');
    });

    const cases = <String, String>{
      'gram': 'g',
      'millilitre': 'ml',
      'Milliliters': 'ml',
      'kilo': 'g',
      'floz': 'ml',
      'Cloves': 'clove',
      'pinches': 'pinch',
      'dashes': 'dash',
      'knobs': 'knob',
      'handfuls': 'handful',
      'sprigs': 'sprig',
      'splashes': 'splash',
      'bunches': 'bunch',
      'centimeter': 'cm',
      'packs': 'pack',
      'packet': 'pack',
      'bottles': 'bottle',
      'bags': 'bag',
      'boxes': 'box',
      ' Head ': 'head',
    };
    cases.forEach((unit, canonical) {
      test('"$unit" is $canonical', () {
        expect(canonicalUnitFor(unit), canonical);
      });
    });

    test('resolves a recognised mass unit to its base (g)', () {
      expect(canonicalUnitFor('kg'), 'g');
      expect(canonicalUnitFor('lbs'), 'g');
    });

    test('resolves a recognised volume unit to its base (ml)', () {
      expect(canonicalUnitFor('l'), 'ml');
      expect(canonicalUnitFor('cup'), 'ml');
    });

    test('is case- and whitespace-insensitive', () {
      expect(canonicalUnitFor(' KG '), 'g');
    });

    test('falls back to the normalised raw unit for an unrecognised, typically '
        'count-based unit', () {
      expect(canonicalUnitFor('units'), 'units');
      expect(canonicalUnitFor('Clove'), 'clove');
    });
  });

  test('a shopping unit spelled another way keeps its unit', () {
    expect(acceptedShoppingUnit(' Grams'), 'g');
    expect(acceptedShoppingUnit('litres'), 'l');
  });
}
