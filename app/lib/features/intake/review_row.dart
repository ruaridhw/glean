import 'package:flutter/widgets.dart';
import 'package:glean/data/util/unit_normalization.dart';
import 'package:glean/router/intake_params.dart';

import '../pantry/pantry_presentation.dart';

/// Per-row editable state for [ReviewScreen]. Quantity/name/unit are
/// free-typed text (no `String(quantity)` round-trip); [groupId] is the one
/// field with no text controller, since it's chosen from a fixed taxonomy,
/// not typed.
class ReviewRow {
  ReviewRow(ReviewItemDraft draft)
    : _proposal = draft,
      originalName = draft.name.trim().toLowerCase(),
      reviewId = draft.reviewId,
      nameController = TextEditingController(text: draft.name),
      quantityController = TextEditingController(
        text: formatQuantitySeed(draft.quantity),
      ),
      unitController = TextEditingController(text: draft.unit),
      confidence = draft.confidence,
      groupId = draft.groupId,
      sourceRowIds = draft.sourceRowIds;

  final String originalName;
  bool selected = true;
  final String reviewId;

  /// The Shopping rows this row came from, when it was pre-filled from the list.
  final List<int> sourceRowIds;
  final TextEditingController nameController;
  final TextEditingController quantityController;
  final TextEditingController unitController;
  ReviewItemDraft _proposal;
  double confidence;
  String? groupId;

  /// True while the fields still hold a guessed size.
  bool get showsEstimatedSize =>
      _proposal.sizeEstimated &&
      parsedQuantity ==
          parsePositiveQuantity(formatQuantitySeed(_proposal.quantity)) &&
      unitController.text.trim() == _proposal.unit.trim();

  /// Whether this row will be persisted at all: clearing the name is an alternate way to drop a row.
  bool get isActive => selected && nameController.text.trim().isNotEmpty;

  /// Null for anything unparseable, non-finite, zero or negative; there is deliberately no fallback (see
  /// `parsePositiveQuantity`).
  double? get parsedQuantity => parsePositiveQuantity(quantityController.text);

  /// The proposed price per one of the unit now in the field: null when the proposed unit does not convert into
  /// it. Derived from the proposal every time, so typing the unit back restores it.
  double? get unitPrice {
    final double? price = _proposal.unitPrice;
    if (price == null) return null;
    String orUnits(String unit) => unit.trim().isEmpty ? 'units' : unit;
    final NormalizeResult? one = normalizeUnit(
      quantity: 1,
      unit: orUnits(_proposal.unit),
      canonicalUnit: orUnits(unitController.text),
      // The scanned name, so that retyping the name leaves the price alone.
      canonicalName: _proposal.name,
    );
    return one == null ? null : price / one.quantity;
  }

  /// Adopt refined values only in fields the user has not edited.
  void refine(ReviewItemDraft proposal) {
    if (nameController.text == _proposal.name) {
      nameController.text = proposal.name;
    }
    if (quantityController.text == formatQuantitySeed(_proposal.quantity)) {
      quantityController.text = formatQuantitySeed(proposal.quantity);
    }
    if (unitController.text == _proposal.unit) {
      unitController.text = proposal.unit;
    }
    if (groupId == _proposal.groupId) groupId = proposal.groupId;
    confidence = proposal.confidence;
    _proposal = proposal;
  }

  void dispose() {
    nameController.dispose();
    quantityController.dispose();
    unitController.dispose();
  }
}
