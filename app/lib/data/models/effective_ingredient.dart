// The rules a catalogue item really has for this household, after overrides: what every reader of tracking mode,
// stock unit, shelf life or store section uses. Built only by `CatalogueRepository.effectiveIngredient`.
class EffectiveIngredient {
  const EffectiveIngredient({
    required this.id,
    required this.name,
    required this.groupId,
    required this.form,
    required this.trackingMode,
    required this.stockUnit,
    required this.unopenedShelfLifeDays,
    required this.onceOpenedShelfLifeDays,
    required this.section,
    this.stockAmountPerUnit = const <String, double>{},
    this.amountUnit,
  });

  /// The surviving item's id, which differs from the id asked for when that one was merged into another.
  final String id;
  final String name;
  final String groupId;
  final String form;

  /// `counted`, `presence` or `perishable`.
  final String trackingMode;

  /// `g`, `ml` or `count` for a counted ingredient; null otherwise.
  final String? stockUnit;

  /// Null means no shelf life: the ingredient never expires. Not the same as unset, which inherits the group's.
  final int? unopenedShelfLifeDays;

  /// Null where opening makes no difference, or the ingredient never expires.
  final int? onceOpenedShelfLifeDays;
  final String section;

  /// What one of each count unit (`units`, `clove`) of this ingredient comes to in [amountUnit]; empty where unknown.
  final Map<String, double> stockAmountPerUnit;

  /// The unit [stockAmountPerUnit] is measured in: `g` or `ml`.
  final String? amountUnit;

  /// Whether this is something counted whole whose pieces have a weight, such as an onion: stock of it given by
  /// weight is held as a count.
  bool get countsPieces =>
      stockUnit == 'count' && stockAmountPerUnit.isNotEmpty;
}
