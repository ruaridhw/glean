/// Pure presentation helpers for the Shop tab. [cartCountLabel] and [inCartSectionTitle] are the only two
/// phrasings used for the checked-item count, so every call site says the same thing.
library;

import '../../data/models/shopping_list_item_view.dart';
import '../../data/util/quantity_format.dart';

/// Bold row label: "name · 200 g", just the name when there's no quantity recorded, or "name, for 1 tsp + 2 tsp"
/// for something that is only in stock or not, where the amounts say why it is wanted rather than how much to buy.
String formatShoppingItemLabel(ShoppingListItemView item) {
  if (item.neededFor.isNotEmpty) {
    final String amounts = item.neededFor
        .map((amount) => _amount(amount.quantity, amount.unit))
        .join(' + ');
    return '${item.name}, for $amounts';
  }
  if (item.quantity == null) return item.name;
  return '${item.name} · ${_amount(item.quantity!, item.unit ?? '')}';
}

String _amount(double quantity, String unit) => <String>[
  formatQuantity(quantity, unit),
  if (unit.isNotEmpty) unit,
].join(' ');

/// Every render of a plan-derived row carries a visible tag, so its origin is never a mystery after the
/// insertion itself (done by the Plan feature via `ShoppingRepository.addGapsForRecipe`).
bool isPlanDerived(ShoppingListItemView item) =>
    item.source == ShoppingSource.mealPlan;

/// Muted subtitle naming the planned recipes a row is for: "for A", "for A and B", or, past two, "for A, B +N
/// more" so a many-recipe merge stays on one line. Null when the row names no recipe.
String? forRecipeSubtitle(List<String> recipeTitles) {
  switch (recipeTitles.length) {
    case 0:
      return null;
    case 1:
      return 'for ${recipeTitles[0]}';
    case 2:
      return 'for ${recipeTitles[0]} and ${recipeTitles[1]}';
    default:
      final int more = recipeTitles.length - 2;
      return 'for ${recipeTitles[0]}, ${recipeTitles[1]} +$more more';
  }
}

/// The one phrase for "N items are checked off, ready to buy", used by the count chip and the checkout bar.
String cartCountLabel(int checkedCount) =>
    '$checkedCount ${checkedCount == 1 ? 'item' : 'items'} in cart';

String toBuyCountLabel(int uncheckedCount) =>
    '$uncheckedCount ${uncheckedCount == 1 ? 'item' : 'items'} to buy';

/// Section header over the checked rows: the same "in cart" vocabulary as [cartCountLabel], without a count
/// (there's already one in the chip row).
const String inCartSectionTitle = 'In cart';
const String toBuySectionTitle = 'To buy';
