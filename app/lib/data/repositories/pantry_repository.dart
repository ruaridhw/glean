// Pantry persistence. Every query is scoped by `userId`, and `addItem` infers an expiry date from the
// ingredient's shelf life.
import 'package:drift/drift.dart';

import '../database.dart';
import '../models/pantry_item_view.dart';
import '../models/unit_sizes.dart';
import '../util/shelf_life.dart';
import '../util/unit_normalization.dart';
import '../util/week.dart';
import 'catalogue_repository.dart';
import 'ingredients_repository.dart';

/// One accepted row from the review screen, ready to commit via `addItems`.
class PantryItemInput {
  const PantryItemInput({
    required this.name,
    required this.quantity,
    required this.unit,
    required this.groupId,
    this.unitPrice,
    this.fromReceipt = false,
  });

  final String name;
  final double quantity;
  final String unit;

  /// Null stores the Pantry item unclassified (food group "other") with no inferred expiry.
  final String? groupId;
  final double? unitPrice;

  /// Read off a scanned receipt, where "1 units" may be one piece or a pack.
  final bool fromReceipt;
}

/// The heaviest piece a receipt's count is asked about: above this, "1" is taken to be one of them.
const double _smallPieceGrams = 100;

/// Something that has to be known before stock goes into the Pantry: what one [unit] of [name] comes to.
class SizeQuestion {
  const SizeQuestion({
    required this.name,
    required this.groupId,
    required this.unit,
    required this.answerUnit,
    this.known = const <double>[],
    this.piece,
    this.pieceUnit,
    this.heldUnit,
  });

  final String name;
  final String? groupId;

  /// The unit one of which is asked about.
  final String unit;

  /// `g`, `ml` or `units`.
  final String answerUnit;

  /// Amounts already known for other units of this ingredient, to pick from.
  final List<double> known;

  /// Set when a receipt's count may be pieces or a pack: what one piece weighs. The answer is then either "one
  /// piece", or the size of a pack.
  final double? piece;

  /// The unit [piece] is weighed in.
  final String? pieceUnit;

  /// Set when the Pantry holds this ingredient in a unit the new amount cannot meet.
  final String? heldUnit;
}

/// The household's answer to [question].
class SizeAnswer {
  const SizeAnswer(this.question, this.amount);

  final SizeQuestion question;

  /// How much one comes to, in the question's `answerUnit`. Null means "one piece", for a question with a `piece`.
  final double? amount;
}

/// What one checkout did to the Pantry item of one ingredient: the row as it stood before (null when the
/// checkout created it) and the amount the checkout added, so Undo can take back exactly that.
class PantryAddition {
  const PantryAddition({
    required this.ingredientId,
    required this.previous,
    required this.quantityAdded,
    required this.unit,
  });

  final int ingredientId;
  final PantryItem? previous;
  final double quantityAdded;

  /// The unit [quantityAdded] is counted in.
  final String unit;
}

/// Short-lived Undo receipt for [PantryRepository.addItemsWithReceipt].
class PantryAdditionReceipt {
  PantryAdditionReceipt(List<PantryAddition> additions)
    : additions = List.unmodifiable(additions);

  final List<PantryAddition> additions;
}

/// What was actually removed from a pantry row for one ingredient during "Cooked", and the row as it stood
/// before, so `PlanRepository` can record it in `cooked_adjustments` and undo can restore it precisely.
class PantryCookDelta {
  const PantryCookDelta({
    required this.unit,
    required this.amountApplied,
    required this.previousLastUsedAt,
    required this.previousExpiryDate,
    required this.previousUnitPrice,
    required this.isUnconverted,
  });

  /// The row's unit, which [amountApplied] and [previousUnitPrice] are counted in.
  final String unit;
  final double amountApplied;
  final String? previousLastUsedAt;
  final String? previousExpiryDate;
  final double? previousUnitPrice;

  /// Nothing was taken because the amount cannot be converted into the row's unit.
  final bool isUnconverted;
}

/// Conversions leave float residue that must not count as stock.
const double _residue = 1e-9;

/// Thrown by [PantryRepository.addItem] (via `_upsert`) when an add would merge into an existing row under a
/// unit no conversion path connects to that row's unit (e.g. 'g' stock added to in 'units'). Summing would
/// silently corrupt the quantity, so it fails loudly.
///
/// Callers must show [userMessage], not a generic "try again": retrying the same unit fails identically. The
/// only way out is entering the quantity in [existingUnit] (or editing the existing row's unit).
class PantryUnitMismatchException implements Exception {
  const PantryUnitMismatchException({
    required this.ingredientId,
    required this.canonicalName,
    required this.existingUnit,
    required this.incomingUnit,
  });

  final int ingredientId;
  final String canonicalName;
  final String existingUnit;
  final String incomingUnit;

  /// What to show the user: names the ingredient, both units, and the one
  /// thing that actually fixes it — never "try again".
  String get userMessage =>
      '$canonicalName is stocked in $existingUnit — enter this amount in '
      '$existingUnit instead of $incomingUnit.';

  @override
  String toString() =>
      'PantryUnitMismatchException: cannot merge $incomingUnit into the '
      'existing pantry row for ingredient $ingredientId ($canonicalName), '
      'stocked in $existingUnit — no conversion path exists between them.';
}

/// A quantity of one ingredient, with its price per one [unit].
typedef _Amount = ({double quantity, String unit, double? unitPrice});

/// What [PantryRepository.sizeQuestions] knows about one ingredient part-way through a batch.
class _Draft {
  _Draft({required this.sizes, this.receiptUnit, this.held});

  final UnitSizes sizes;
  String? receiptUnit;
  String? held;

  /// The units still being asked for, whose entry in [sizes] is only a stand-in.
  final asked = <String>{};
}

class PantryRepository {
  PantryRepository(this._db, this._ingredients)
    : _catalogue = CatalogueRepository(_db);

  final GleanDatabase _db;
  final IngredientsRepository _ingredients;
  final CatalogueRepository _catalogue;

  /// All of [userId]'s pantry items, soonest expiry first, then longest-unused first within the same expiry.
  ///
  /// `ingredients` is inner-joined (the FK is NOT NULL), but `ingredient_groups` is left-joined because
  /// `ingredients.group_id` is nullable: an unclassified ingredient must still surface its pantry row. `_mapRow`
  /// coalesces the missing food group to `"other"`, matching the backend.
  Stream<List<PantryItemView>> watchAll(String userId) =>
      _itemsQuery(userId).watch().asyncMap(_mapRows);

  /// One-shot twin of [watchAll]: same query, a plain `.get()` rather than a
  /// subscription opened and immediately cancelled.
  Future<List<PantryItemView>> getAll(String userId) async =>
      _mapRows(await _itemsQuery(userId).get());

  JoinedSelectStatement<HasResultSet, dynamic> _itemsQuery(String userId) =>
      _db.select(_db.pantryItems).join([
          innerJoin(
            _db.ingredients,
            _db.ingredients.id.equalsExp(_db.pantryItems.ingredientId),
          ),
          leftOuterJoin(
            _db.ingredientGroups,
            _db.ingredientGroups.id.equalsExp(_db.ingredients.groupId),
          ),
        ])
        ..where(_db.pantryItems.userId.equals(userId))
        ..orderBy([
          OrderingTerm(
            expression: coalesce([
              _db.pantryItems.expiryDate,
              const Constant('9999-12-31'),
            ]),
          ),
          OrderingTerm(
            expression: coalesce([
              _db.pantryItems.lastUsedAt,
              const Constant('0000-01-01'),
            ]),
          ),
        ]);

  Future<List<PantryItemView>> _mapRows(List<TypedResult> rows) async => [
    for (final row in rows) await _mapRow(row),
  ];

  // Fallback for a pantry item whose ingredient has no group; matches the backend's "other" bucket.
  static const String _unclassifiedFoodGroup = 'other';

  Future<PantryItemView> _mapRow(TypedResult row) async {
    final item = row.readTable(_db.pantryItems);
    final ingredient = row.readTable(_db.ingredients);
    final group = row.readTableOrNull(_db.ingredientGroups);
    return PantryItemView(
      id: item.id,
      userId: item.userId,
      ingredientId: item.ingredientId,
      quantity: item.quantity,
      unit: item.unit,
      unitPrice: item.unitPrice,
      expiryDate: item.expiryDate == null ? null : parseDate(item.expiryDate!),
      lastUsedAt: item.lastUsedAt == null
          ? null
          : DateTime.parse(item.lastUsedAt!),
      updatedAt: DateTime.parse(item.updatedAt),
      canonicalName: ingredient.canonicalName,
      isStaple: ingredient.isStaple,
      groupId: ingredient.groupId,
      foodGroup: group?.foodGroup ?? _unclassifiedFoodGroup,
      shelfLifeDays: await _shelfLifeDays(ingredient, group),
    );
  }

  /// The ingredient's unopened shelf life in days, null when it has none to infer. A linked ingredient asks the
  /// catalogue's resolver, so the household's own shelf lives count; an unlinked one takes its group's.
  Future<int?> _shelfLifeDays(
    Ingredient ingredient,
    IngredientGroup? group,
  ) async {
    final itemId = ingredient.catalogueItemId;
    if (itemId != null) {
      final effective = await _catalogue.effectiveIngredient(itemId);
      if (effective != null) return effective.unopenedShelfLifeDays;
    }
    return unlinkedShelfLifeDays(group, ingredient.form);
  }

  /// Resolves (or creates) the ingredient for [name], infers an expiry from its shelf life, and upserts the pantry
  /// row. A top-up adds to the existing quantity and refreshes the expiry, since the new stock is what's now on the
  /// shelf. [unitPrice] is per one [unit].
  Future<int> addItem({
    required String userId,
    required String name,
    required double quantity,
    required String unit,
    required String? groupId,
    double? unitPrice,
    bool fromReceipt = false,
    List<SizeAnswer> sizes = const [],
    DateTime? now,
  }) => _db.transaction(() async {
    await _remember(sizes);
    final effectiveNow = now ?? DateTime.now();
    final said = await _ingredients.meaning(name, unit);
    final ingredient = await _ingredients.resolveOrCreate(
      canonicalName: said.name,
      groupId: groupId,
    );
    final String counted = fromReceipt
        ? await _receiptUnit(ingredient, said.unit)
        : said.unit;
    // An ingredient with no shelf life to infer (unclassified, or one that never expires) gets no expiry.
    final int? shelfLifeDays = await _shelfLifeDays(
      ingredient,
      await _groupOf(ingredient),
    );
    final DateTime? expiry = shelfLifeDays == null
        ? null
        : addDays(effectiveNow, shelfLifeDays);

    await _upsert(
      userId: userId,
      ingredient: ingredient,
      amount: (quantity: quantity, unit: counted, unitPrice: unitPrice),
      isPurchase: true,
      expiryDate: expiry,
      now: effectiveNow,
    );
    return ingredient.id;
  });

  /// Commits every accepted row from a review screen as a single transaction: a failure partway persists
  /// nothing, so retrying cannot double anything. [sizes] answers [sizeQuestions], and is remembered in the same
  /// transaction.
  Future<List<int>> addItems({
    required String userId,
    required List<PantryItemInput> items,
    List<SizeAnswer> sizes = const [],
    DateTime? now,
  }) {
    return _db.transaction(() async {
      await _remember(sizes);
      final ids = <int>[];
      for (final item in items) {
        ids.add(
          await addItem(
            userId: userId,
            name: item.name,
            quantity: item.quantity,
            unit: item.unit,
            groupId: item.groupId,
            unitPrice: item.unitPrice,
            fromReceipt: item.fromReceipt,
            now: now,
          ),
        );
      }
      return ids;
    });
  }

  /// [addItems], plus a receipt of what each touched Pantry item looked like before and how much was added to
  /// it, for [undoAdditions].
  Future<PantryAdditionReceipt> addItemsWithReceipt({
    required String userId,
    required List<PantryItemInput> items,
    List<SizeAnswer> sizes = const [],
    DateTime? now,
  }) {
    return _db.transaction(() async {
      final before = {
        for (final row in await (_db.select(
          _db.pantryItems,
        )..where((t) => t.userId.equals(userId))).get())
          row.ingredientId: row,
      };
      final ids = await addItems(
        userId: userId,
        items: items,
        sizes: sizes,
        now: now,
      );
      final additions = <PantryAddition>[];
      for (final id in ids.toSet()) {
        final after =
            await (_db.select(_db.pantryItems)..where(
                  (t) => t.userId.equals(userId) & t.ingredientId.equals(id),
                ))
                .getSingle();
        final previous = before[id];
        final held = previous == null || previous.quantity <= 0
            ? null
            : await _convert(
                _amountOf(previous),
                after.unit,
                await _ingredientById(id),
              );
        additions.add(
          PantryAddition(
            ingredientId: id,
            previous: previous,
            quantityAdded: after.quantity - (held?.quantity ?? 0),
            unit: after.unit,
          ),
        );
      }
      return PantryAdditionReceipt(additions);
    });
  }

  /// Reverses [addItemsWithReceipt]: takes the added amount, converted into the row's current unit, back off each
  /// Pantry item and restores the expiry and price the merge overwrote. A row with nothing left is deleted. A row
  /// whose unit the amount cannot be converted into is
  /// left alone.
  Future<void> undoAdditions({
    required String userId,
    required PantryAdditionReceipt receipt,
    DateTime? now,
  }) {
    return _db.transaction(() async {
      for (final addition in receipt.additions) {
        final row = await _rowFor(userId, addition.ingredientId);
        if (row == null) continue;
        final ingredient = await _ingredientById(addition.ingredientId);
        final added = await _convert(
          (
            quantity: addition.quantityAdded,
            unit: addition.unit,
            unitPrice: null,
          ),
          row.unit,
          ingredient,
        );
        if (added == null) continue;
        final double left = row.quantity - added.quantity;
        if (left < _residue) {
          await (_db.delete(
            _db.pantryItems,
          )..where((t) => t.id.equals(row.id))).go();
          continue;
        }
        final previous = addition.previous;
        var restored = PantryItemsCompanion(
          quantity: Value(left),
          updatedAt: Value((now ?? DateTime.now()).toIso8601String()),
        );
        if (previous != null) {
          restored = restored.copyWith(
            unitPrice: Value(
              (await _convert(
                _amountOf(previous),
                row.unit,
                ingredient,
              ))?.unitPrice,
            ),
            expiryDate: Value(previous.expiryDate),
          );
        }
        await (_db.update(
          _db.pantryItems,
        )..where((t) => t.id.equals(row.id))).write(restored);
      }
    });
  }

  /// Everything that has to be known before [items] can go into the Pantry, in their order; empty when nothing does.
  /// Writes nothing. A question is asked for an ingredient counted in a weight or volume that arrives as a count or
  /// a pack of no known size; for a receipt's count of something whose piece is small, which may mean a pack; and
  /// where the amount cannot be added to what is held. An ingredient with no stock unit is never asked about.
  Future<List<SizeQuestion>> sizeQuestions({
    required String userId,
    required List<PantryItemInput> items,
  }) async {
    final questions = <SizeQuestion>[];
    // What earlier rows of this batch will have left known, and in what unit each ingredient will be held.
    final drafts = <String, _Draft>{};
    for (final given in items) {
      final said = await _ingredients.meaning(given.name, given.unit);
      final item = PantryItemInput(
        name: said.name,
        quantity: given.quantity,
        unit: said.unit,
        groupId: given.groupId,
        unitPrice: given.unitPrice,
        fromReceipt: given.fromReceipt,
      );
      final ingredient = await _ingredients.preview(
        canonicalName: item.name,
        groupId: item.groupId,
      );
      final stockUnit = await _stockUnit(ingredient);
      if (stockUnit == null) continue;
      // Names the catalogue knows as one item are saved as one ingredient.
      final String key = ingredient.catalogueItemId ?? ingredient.canonicalName;
      var draft = drafts[key];
      if (draft == null) {
        final row = await _rowFor(userId, ingredient.id);
        final household = await _catalogue.householdSizes(ingredient);
        draft = _Draft(
          sizes: {...await _catalogue.unitSizes(ingredient)},
          receiptUnit: household.receiptUnit,
          held: row == null || row.quantity <= 0 ? null : row.unit,
        );
        drafts[key] = draft;
      }
      _ask(questions, draft, item, ingredient, canonicalUnitFor(stockUnit));
    }
    return questions;
  }

  /// [sizeQuestions] for saving the row [id] as [quantity] of [unit], which replaces what it holds.
  Future<List<SizeQuestion>> sizeQuestionsForEdit({
    required String userId,
    required int id,
    required double quantity,
    required String unit,
  }) async {
    final row =
        await (_db.select(_db.pantryItems)
              ..where((t) => t.id.equals(id) & t.userId.equals(userId)))
            .getSingleOrNull();
    if (row == null) return const [];
    final ingredient = await _ingredientById(row.ingredientId);
    final stockUnit = await _stockUnit(ingredient);
    if (stockUnit == null) return const [];
    final questions = <SizeQuestion>[];
    _ask(
      questions,
      _Draft(sizes: {...await _catalogue.unitSizes(ingredient)}),
      PantryItemInput(
        name: ingredient.canonicalName,
        quantity: quantity,
        unit: unit,
        groupId: ingredient.groupId,
      ),
      ingredient,
      canonicalUnitFor(stockUnit),
    );
    return questions;
  }

  // Adds what [item] needs asking to [questions], then updates [draft] as though it had been answered and added.
  void _ask(
    List<SizeQuestion> questions,
    _Draft draft,
    PantryItemInput item,
    Ingredient ingredient,
    String stockUnit,
  ) {
    var unit = canonicalUnitFor(item.unit.trim().isEmpty ? 'units' : item.unit);
    if (item.fromReceipt && unit == 'units' && draft.receiptUnit == 'pack') {
      unit = 'pack';
    }
    bool meets(String from, String to) =>
        normalizeUnit(
          quantity: 1,
          unit: from,
          canonicalUnit: to,
          canonicalName: ingredient.canonicalName,
          sizes: draft.sizes,
        ) !=
        null;
    void question(
      String asked,
      String answerUnit, {
      double? piece,
      String? pieceUnit,
      String? heldUnit,
    }) {
      questions.add(
        SizeQuestion(
          name: item.name,
          groupId: item.groupId,
          unit: asked,
          answerUnit: answerUnit,
          piece: piece,
          pieceUnit: pieceUnit,
          heldUnit: heldUnit,
          known: {
            // Only what a container comes to: one piece's weight is not the size of a pack of them.
            for (final MapEntry(:key, :value) in draft.sizes.entries)
              if (piece == null &&
                  key != asked &&
                  isContainer(key) &&
                  !draft.asked.contains(key) &&
                  value.unit == answerUnit)
                value.amount,
          }.toList()..sort(),
        ),
      );
      // Stands in for the answer, so the same thing is not asked twice.
      if (piece == null) {
        draft.sizes[asked] = (amount: 1, unit: answerUnit);
        draft.asked.add(asked);
      }
    }

    final size = draft.sizes[unit];
    if (item.fromReceipt &&
        unit == 'units' &&
        draft.receiptUnit == null &&
        (stockUnit == 'g' || stockUnit == 'units') &&
        size != null &&
        size.unit == 'g' &&
        size.amount <= _smallPieceGrams) {
      question(unit, stockUnit, piece: size.amount, pieceUnit: size.unit);
      draft.receiptUnit = 'units';
    } else if (isMeasure(stockUnit) &&
        !isMeasure(unit) &&
        !meets(unit, stockUnit)) {
      question(unit, stockUnit);
    }

    final held = draft.held;
    if (held == null) {
      draft.held = isPiece(unit) || !meets(unit, stockUnit) ? unit : stockUnit;
      return;
    }
    final into = canonicalUnitFor(held);
    // Size whichever of the two is a count nothing is known about, the new one first.
    for (final (asked, other) in [(unit, into), (into, unit)]) {
      if (meets(unit, into)) return;
      if (isMeasure(asked) || draft.sizes.containsKey(asked)) continue;
      // A count is sized in the stock unit, so that it can be stored in it.
      question(asked, isMeasure(stockUnit) ? stockUnit : other, heldUnit: held);
    }
    // What is left is a weight against a volume of something with no density.
    if (!meets(unit, into)) question('ml', 'g', heldUnit: held);
  }

  // Keeps the household's answers, so that the same thing is not asked again.
  Future<void> _remember(List<SizeAnswer> answers) async {
    for (final SizeAnswer(:question, :amount) in answers) {
      final ingredient = await _ingredients.resolveOrCreate(
        canonicalName: question.name,
        groupId: question.groupId,
      );
      final bool mayBePack = question.piece != null;
      final bool piece = mayBePack && amount == null;
      final String unit = mayBePack && !piece ? 'pack' : question.unit;
      await _catalogue.saveHouseholdSizes(
        ingredient,
        HouseholdSizes(
          sizes: {
            if (!piece) unit: (amount: amount!, unit: question.answerUnit),
          },
          receiptUnit: mayBePack
              ? (piece ? 'units' : 'pack')
              : (unit == 'units' ? 'units' : null),
        ),
      );
    }
  }

  Future<String> _receiptUnit(Ingredient ingredient, String unit) async {
    if (canonicalUnitFor(unit.trim().isEmpty ? 'units' : unit) != 'units') {
      return unit;
    }
    final household = await _catalogue.householdSizes(ingredient);
    return household.receiptUnit == 'pack' ? 'pack' : unit;
  }

  Future<IngredientGroup?> _groupOf(Ingredient ingredient) {
    final groupId = ingredient.groupId;
    if (groupId == null) return Future.value();
    return (_db.select(
      _db.ingredientGroups,
    )..where((t) => t.id.equals(groupId))).getSingleOrNull();
  }

  Future<PantryItem?> _rowFor(String userId, int ingredientId) =>
      (_db.select(_db.pantryItems)..where(
            (t) =>
                t.userId.equals(userId) & t.ingredientId.equals(ingredientId),
          ))
          .getSingleOrNull();

  Future<Ingredient> _ingredientById(int id) =>
      (_db.select(_db.ingredients)..where((t) => t.id.equals(id))).getSingle();

  _Amount _amountOf(PantryItem row) =>
      (quantity: row.quantity, unit: row.unit, unitPrice: row.unitPrice);

  /// [amount] of [ingredient] counted in [target], its price with it, or null when no conversion connects the two
  /// units. [sizes] is what counts may meet weights through: the ingredient's own unless given.
  Future<_Amount?> _convert(
    _Amount amount,
    String target,
    Ingredient ingredient, {
    UnitSizes? sizes,
  }) async {
    final known = sizes ?? await _catalogue.unitSizes(ingredient);
    NormalizeResult? inTarget(double quantity) => normalizeUnit(
      quantity: quantity,
      unit: amount.unit,
      canonicalUnit: target,
      canonicalName: ingredient.canonicalName,
      sizes: known,
    );
    final converted = inTarget(amount.quantity);
    if (converted == null) return null;
    final price = amount.unitPrice;
    return (
      quantity: converted.quantity,
      unit: converted.unit,
      unitPrice: price == null ? null : price / inTarget(1)!.quantity,
    );
  }

  /// The one rule for how an amount of [ingredient] is stored, always in a canonical unit. While [held] has stock it
  /// is counted as that row is, except that a held pack of a known size is counted in the stock unit. Otherwise a
  /// purchase, or a pack typed into an edit, is counted in the ingredient's stock unit if it converts into it, and
  /// anything else in its own unit. A new count of pieces stays a count whatever one weighs, since "1" of something
  /// bought may be a whole pack; a pack of a known size does not.
  ///
  /// An amount that cannot meet [held] throws [PantryUnitMismatchException], or is null for an ingredient with no
  /// stock unit, whose row only has to say there is some.
  Future<_Amount?> _stored(
    Ingredient ingredient,
    _Amount amount, {
    PantryItem? held,
    bool isPurchase = false,
    bool isEdit = false,
  }) async {
    final _Amount given = amount.unit.trim().isEmpty
        ? (
            quantity: amount.quantity,
            unit: 'units',
            unitPrice: amount.unitPrice,
          )
        : amount;
    final sizes = await _catalogue.unitSizes(ingredient);
    final stockUnit = await _stockUnit(ingredient);
    final target = stockUnit == null ? null : canonicalUnitFor(stockUnit);
    if (held != null && held.quantity > 0) {
      var into = canonicalUnitFor(held.unit);
      // A held pack of a known size is counted in the stock unit, and so is weighed stock of something counted
      // whole.
      if (target != null &&
          !isPiece(into) &&
          (!isMeasure(into) || target == 'units') &&
          await _convert(_amountOf(held), target, ingredient, sizes: sizes) !=
              null) {
        into = target;
      }
      final merged = await _convert(given, into, ingredient, sizes: sizes);
      if (merged != null) return merged;
      if (target == null) return null;
      throw PantryUnitMismatchException(
        ingredientId: ingredient.id,
        canonicalName: ingredient.canonicalName,
        existingUnit: held.unit,
        incomingUnit: given.unit,
      );
    }
    // An edit keeps the unit it was typed in unless that is a pack, or a weight of something counted whole.
    final bool toStockUnit =
        isPurchase ||
        (isEdit &&
            !isPiece(given.unit) &&
            (!isMeasure(given.unit) || target == 'units'));
    final inStockUnit = !toStockUnit || target == null
        ? null
        : await _convert(
            given,
            target,
            ingredient,
            sizes: isPiece(given.unit) ? const {} : sizes,
          );
    return inStockUnit ??
        (await _convert(given, canonicalUnitFor(given.unit), ingredient))!;
  }

  /// The unit the catalogue counts [ingredient] in: its item's for this household, else its group's. Null when it
  /// is not counted.
  Future<String?> _stockUnit(Ingredient ingredient) async {
    final itemId = ingredient.catalogueItemId;
    if (itemId != null) {
      final effective = await _catalogue.effectiveIngredient(itemId);
      if (effective != null) return effective.stockUnit;
    }
    return (await _groupOf(ingredient))?.stockUnit;
  }

  Future<void> _upsert({
    required String userId,
    required Ingredient ingredient,
    required _Amount amount,
    bool isPurchase = false,
    required DateTime? expiryDate,
    required DateTime now,
  }) async {
    final existing = await _rowFor(userId, ingredient.id);
    final added = await _stored(
      ingredient,
      amount,
      held: existing,
      isPurchase: isPurchase,
    );
    if (added == null) {
      await (_db.update(
        _db.pantryItems,
      )..where((t) => t.id.equals(existing!.id))).write(
        PantryItemsCompanion(
          expiryDate: Value(expiryDate == null ? null : formatDate(expiryDate)),
          updatedAt: Value(now.toIso8601String()),
        ),
      );
      return;
    }

    if (existing != null) {
      // A row with stock converts by construction; an emptied one may not, and then only its price is at stake.
      final before = await _convert(
        _amountOf(existing),
        added.unit,
        ingredient,
      );
      final double kept = existing.quantity > 0 ? before!.quantity : 0;
      await (_db.update(
        _db.pantryItems,
      )..where((t) => t.id.equals(existing.id))).write(
        PantryItemsCompanion(
          quantity: Value(kept + added.quantity),
          unit: Value(added.unit),
          unitPrice: Value(added.unitPrice ?? before?.unitPrice),
          expiryDate: Value(expiryDate == null ? null : formatDate(expiryDate)),
          updatedAt: Value(now.toIso8601String()),
        ),
      );
    } else {
      await _db
          .into(_db.pantryItems)
          .insert(
            PantryItemsCompanion.insert(
              userId: userId,
              ingredientId: ingredient.id,
              quantity: added.quantity,
              unit: added.unit,
              unitPrice: Value(added.unitPrice),
              expiryDate: Value(
                expiryDate == null ? null : formatDate(expiryDate),
              ),
              updatedAt: now.toIso8601String(),
            ),
          );
    }
  }

  /// Every field is optional so the edit sheet can save just what changed. The price follows a change of unit, and
  /// is cleared when the old unit does not convert into the new one.
  Future<void> updateItem({
    required int id,
    required String userId,
    double? quantity,
    String? unit,
    DateTime? expiryDate,
    List<SizeAnswer> sizes = const [],
    DateTime? now,
  }) {
    return _db.transaction(() async {
      await _remember(sizes);
      final row =
          await (_db.select(_db.pantryItems)
                ..where((t) => t.id.equals(id) & t.userId.equals(userId)))
              .getSingleOrNull();
      if (row == null) return;
      final ingredient = await _ingredientById(row.ingredientId);
      final edited = (await _stored(ingredient, (
        quantity: quantity ?? row.quantity,
        unit: unit ?? row.unit,
        unitPrice: null,
      ), isEdit: true))!;
      final repriced = await _convert(_amountOf(row), edited.unit, ingredient);
      await (_db.update(
        _db.pantryItems,
      )..where((t) => t.id.equals(row.id))).write(
        PantryItemsCompanion(
          quantity: Value(edited.quantity),
          unit: Value(edited.unit),
          unitPrice: Value(repriced?.unitPrice),
          expiryDate: expiryDate != null
              ? Value(formatDate(expiryDate))
              : const Value.absent(),
          updatedAt: Value((now ?? DateTime.now()).toIso8601String()),
        ),
      );
    });
  }

  Future<void> deleteItem({required int id, required String userId}) {
    return (_db.delete(
      _db.pantryItems,
    )..where((t) => t.id.equals(id) & t.userId.equals(userId))).go();
  }

  /// Restores deleted stock without treating it as a fresh purchase. If new
  /// stock was added meanwhile, merge quantity but retain that row's metadata.
  Future<void> restoreDeletedItem({
    required String userId,
    required PantryItemView item,
  }) {
    if (item.userId != userId) {
      throw StateError('Cannot restore another user\'s stock');
    }
    return _db.transaction(() async {
      final existing = await _rowFor(userId, item.ingredientId);
      final ingredient = await _ingredientById(item.ingredientId);
      final now = DateTime.now();
      if (existing != null) {
        await _upsert(
          userId: userId,
          ingredient: ingredient,
          amount: (quantity: item.quantity, unit: item.unit, unitPrice: null),
          expiryDate: existing.expiryDate == null
              ? null
              : DateTime.parse(existing.expiryDate!),
          now: now,
        );
        return;
      }
      final restored = (await _stored(ingredient, (
        quantity: item.quantity,
        unit: item.unit,
        unitPrice: item.unitPrice,
      )))!;
      await _db
          .into(_db.pantryItems)
          .insert(
            PantryItemsCompanion.insert(
              id: Value(item.id),
              userId: userId,
              ingredientId: item.ingredientId,
              quantity: restored.quantity,
              unit: restored.unit,
              unitPrice: Value(restored.unitPrice),
              expiryDate: Value(
                item.expiryDate == null ? null : formatDate(item.expiryDate!),
              ),
              lastUsedAt: Value(item.lastUsedAt?.toIso8601String()),
              updatedAt: now.toIso8601String(),
            ),
          );
    });
  }

  /// [row], rewritten as a count when it holds by weight something counted whole; otherwise [row] unchanged.
  Future<PantryItem> countPieces(PantryItem row, Ingredient ingredient) async {
    final item = await _catalogue.effectiveFor(ingredient);
    if (item == null || !item.countsPieces || !isMeasure(row.unit)) return row;
    final count = await _convert(_amountOf(row), 'units', ingredient);
    if (count == null) return row;
    final counted = row.copyWith(
      quantity: count.quantity,
      unit: count.unit,
      unitPrice: Value(count.unitPrice),
    );
    await _db.update(_db.pantryItems).replace(counted);
    return counted;
  }

  /// Takes [amount] of [unit] from the pantry row for [ingredientId] as part of marking a meal "Cooked",
  /// converted into the row's unit, never more than the row holds. A row with nothing left is deleted. An amount
  /// that is not positive, has no unit or cannot be converted takes nothing. Neither does one that
  /// [recordsUseOnly] covers, whose row only records that it was used. Returns null if there is no pantry
  /// row for this ingredient (nothing to decrement, nothing to undo).
  Future<PantryCookDelta?> decrementForCook({
    required String userId,
    required int ingredientId,
    required double amount,
    required String unit,
    required DateTime now,
  }) async {
    final found = await _rowFor(userId, ingredientId);
    if (found == null) return null;

    final ingredient = await _ingredientById(ingredientId);
    final row = await countPieces(found, ingredient);
    final bool measured =
        amount > 0 &&
        unit.trim().isNotEmpty &&
        !recordsUseOnly(
          trackingMode: await _catalogue.trackingModeOf(ingredient),
          heldUnit: row.unit,
          neededUnit: unit,
        );
    final wanted = measured
        ? await _convert(
            (quantity: amount, unit: unit, unitPrice: null),
            row.unit,
            ingredient,
          )
        : null;
    var applied = wanted?.quantity ?? 0;
    final bool usedUp = applied > 0 && row.quantity - applied < _residue;
    if (usedUp) applied = row.quantity;

    final target = _db.pantryItems;
    if (usedUp) {
      await (_db.delete(target)..where((t) => t.id.equals(row.id))).go();
    } else {
      await (_db.update(target)..where((t) => t.id.equals(row.id))).write(
        PantryItemsCompanion(
          quantity: Value(row.quantity - applied),
          lastUsedAt: Value(now.toIso8601String()),
          updatedAt: Value(now.toIso8601String()),
        ),
      );
    }
    return PantryCookDelta(
      unit: row.unit,
      amountApplied: applied,
      previousLastUsedAt: row.lastUsedAt,
      previousExpiryDate: row.expiryDate,
      previousUnitPrice: row.unitPrice,
      isUnconverted: measured && wanted == null,
    );
  }

  /// Reverses [decrementForCook]. The amount is converted into the row's current unit and added to it, keeping
  /// the row's expiry and price; a row it cannot be converted into is left alone. A missing row is recreated as
  /// the cook found it.
  ///
  /// Quantity is additive and safe to always restore, but `lastUsedAt` is last-writer-wins:
  /// `PlanRepository.undoCooked` passes [restoreLastUsedAt] explicitly so undoing an earlier cook while a later
  /// one stands doesn't overwrite the later timestamp. Defaults to `true` for direct callers with nothing to clobber.
  Future<void> restoreFromCook({
    required String userId,
    required int ingredientId,
    required double amount,
    required String unit,
    required String? previousLastUsedAt,
    required String? previousExpiryDate,
    required double? previousUnitPrice,
    required DateTime now,
    bool restoreLastUsedAt = true,
  }) async {
    final row = await _rowFor(userId, ingredientId);

    if (row == null) {
      // A cook that took nothing has no stock to bring back.
      if (amount <= 0) return;
      // Nothing exists to "leave alone" — there is no current value, only
      // the snapshot this adjustment carries — so restore it regardless of
      // [restoreLastUsedAt].
      await _db
          .into(_db.pantryItems)
          .insert(
            PantryItemsCompanion.insert(
              userId: userId,
              ingredientId: ingredientId,
              quantity: amount,
              unit: unit,
              unitPrice: Value(previousUnitPrice),
              expiryDate: Value(previousExpiryDate),
              lastUsedAt: Value(previousLastUsedAt),
              updatedAt: now.toIso8601String(),
            ),
          );
      return;
    }

    final returned = await _convert(
      (quantity: amount, unit: unit, unitPrice: null),
      row.unit,
      await _ingredientById(ingredientId),
    );
    if (returned == null) return;

    await (_db.update(
      _db.pantryItems,
    )..where((t) => t.id.equals(row.id))).write(
      PantryItemsCompanion(
        quantity: Value(row.quantity + returned.quantity),
        lastUsedAt: restoreLastUsedAt
            ? Value(previousLastUsedAt)
            : const Value.absent(),
        updatedAt: Value(now.toIso8601String()),
      ),
    );
  }
}
