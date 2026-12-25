import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/util/quantity_format.dart';

void main() {
  test('whole numbers are plain and others have at most 2 decimals', () {
    expect(formatQuantity(2, 'g'), '2');
    expect(formatQuantity(4.92892, 'ml'), '4.93');
    expect(formatQuantity(1.5, 'kg'), '1.5');
    expect(formatQuantity(0.999999, 'g'), '1');
    expect(formatQuantity(1 / 3, 'tsp'), '0.33');
  });

  test('spoons, cups and counts use kitchen fractions', () {
    expect(formatQuantity(0.25, 'tsp'), '¼');
    expect(formatQuantity(1.5, 'tablespoons'), '1½');
    expect(formatQuantity(2.75, 'cup'), '2¾');
    expect(formatQuantity(0.5, 'units'), '½');
    expect(formatQuantity(0.5, 'clove'), '½');
    expect(formatQuantity(0.5, ''), '½');
  });

  test('measured units never use fractions', () {
    for (final unit in ['g', 'kg', 'ml', 'l', 'oz', 'lb', 'fl oz', 'cm']) {
      expect(formatQuantity(0.5, unit), '0.5', reason: unit);
    }
  });

  test('reads as zero exactly when it is written as 0', () {
    for (final quantity in [0.0, 0.0001, 0.00499, 0.005, 0.01, 1.0]) {
      expect(
        readsAsZero(quantity),
        formatQuantity(quantity, 'g') == '0',
        reason: '$quantity',
      );
    }
  });

  test('counts read as words that agree with the number', () {
    expect(formatAmount(1, 'units'), '1 unit');
    expect(formatAmount(2, 'units'), '2 units');
    expect(formatAmount(1, 'pcs'), '1 unit');
    expect(formatAmount(0.5, 'clove'), '½ clove');
    expect(formatAmount(1.5, 'units'), '1½ units');
    expect(formatAmount(2, 'clove'), '2 cloves');
    expect(formatAmount(1, 'pack'), '1 pack');
    expect(formatAmount(2, 'bunch'), '2 bunches');
    expect(formatAmount(2, 'leaf'), '2 leaves');
    expect(formatAmount(1, 'slice'), '1 slice');
    expect(formatAmount(0, 'units'), '0 units');
  });

  test('measures and unknown units read as stored', () {
    expect(formatAmount(2, 'g'), '2 g');
    expect(formatAmount(2, 'grams'), '2 grams');
    expect(formatAmount(2, 'scoop'), '2 scoop');
    expect(formatAmount(2, ''), '2');
  });
}
