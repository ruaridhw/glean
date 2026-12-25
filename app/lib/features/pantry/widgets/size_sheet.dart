import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:glean/data/repositories/pantry_repository.dart'
    show SizeAnswer, SizeQuestion;
import 'package:glean/data/util/quantity_format.dart';
import 'package:glean/design_system/design_system.dart';

import '../pantry_presentation.dart';

/// Asks what one pack or unit comes to, for the items about to go into the Pantry that nobody can tell. Pops an
/// answer per question, or null when closed, in which case nothing is to be saved.
class SizeSheet extends StatefulWidget {
  const SizeSheet({
    required this.questions,
    required this.actionLabel,
    super.key,
  });

  final List<SizeQuestion> questions;

  /// What the button that opened the sheet said, so the same words finish the job.
  final String actionLabel;

  /// The answers, at once and empty when there is nothing to ask.
  static Future<List<SizeAnswer>?> ask(
    BuildContext context,
    List<SizeQuestion> questions, {
    required String actionLabel,
  }) async {
    if (questions.isEmpty) return const <SizeAnswer>[];
    return showModalBottomSheet<List<SizeAnswer>>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => SizeSheet(questions: questions, actionLabel: actionLabel),
    );
  }

  @override
  State<SizeSheet> createState() => _SizeSheetState();
}

class _SizeSheetState extends State<SizeSheet> {
  late final List<_Entry> _entries = [
    for (final question in widget.questions) _Entry(question),
  ];

  @override
  void dispose() {
    for (final entry in _entries) {
      entry.controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppTokens tokens = context.tokens;
    final TextTheme textTheme = Theme.of(context).textTheme;
    final int count = _entries.length;

    // The sheet is not inset from the system navigation bar for us.
    return SafeArea(
      top: false,
      child: Padding(
        key: const Key('sizes.sheet'),
        padding: EdgeInsets.fromLTRB(
          tokens.spacing.lg,
          0,
          tokens.spacing.lg,
          tokens.spacing.lg + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      count == 1
                          ? '1 item needs a size'
                          : '$count items need a size',
                      style: textTheme.titleLarge,
                    ),
                    SizedBox(height: tokens.spacing.sm),
                    Text(
                      'So recipes can use them up properly.',
                      style: textTheme.bodyMedium,
                    ),
                    SizedBox(height: tokens.spacing.md),
                    for (var i = 0; i < count; i++) _row(context, i),
                  ],
                ),
              ),
            ),
            SizedBox(height: tokens.spacing.sm),
            FilledButton(
              key: const Key('sizes.confirm'),
              onPressed: _entries.every((e) => e.answer != null)
                  ? () => Navigator.of(
                      context,
                    ).pop([for (final entry in _entries) entry.answer!])
                  : null,
              child: Text(widget.actionLabel),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, int index) {
    final _Entry entry = _entries[index];
    final SizeQuestion question = entry.question;
    final AppTokens tokens = context.tokens;
    final TextTheme textTheme = Theme.of(context).textTheme;
    final double? piece = question.piece;
    final String? held = question.heldUnit;
    final String unit = question.answerUnit;
    final bool showField =
        piece != null || question.known.isEmpty || entry.other;

    Widget chip(
      String label, {
      required bool selected,
      required VoidCallback onTap,
    }) => ChoiceChip(
      label: Text(label),
      selected: selected,
      onSelected: (_) => setState(onTap),
    );

    final Widget field = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          // Wide enough for four digits at whatever size text is set to.
          width: math.max(88, MediaQuery.textScalerOf(context).scale(72)),
          child: Semantics(
            label: '${question.name} size in $unit',
            child: TextField(
              key: Key('sizes.field.$index'),
              controller: entry.controller,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: const InputDecoration(isDense: true),
              onChanged: (_) => setState(() => entry.onePiece = false),
            ),
          ),
        ),
        SizedBox(width: tokens.spacing.sm),
        Text(unit, style: textTheme.bodyLarge),
      ],
    );

    return Card(
      margin: EdgeInsets.only(bottom: tokens.spacing.sm),
      // The sheet is the same colour as a card, so the edge is what parts one item from the next.
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(tokens.radius.lg),
        side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: EdgeInsets.all(tokens.spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(question.name, style: textTheme.titleMedium),
            if (held != null) ...<Widget>[
              SizedBox(height: tokens.spacing.xs),
              Text(
                'Some is already in your pantry, counted in $held.',
                style: textTheme.bodySmall,
              ),
            ],
            SizedBox(height: tokens.spacing.sm),
            Wrap(
              spacing: tokens.spacing.sm,
              runSpacing: tokens.spacing.sm,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                if (piece != null) ...<Widget>[
                  chip(
                    '1 ${_singular(question.name)}, ${formatAmount(piece, question.pieceUnit ?? unit)}',
                    selected: entry.onePiece,
                    onTap: () {
                      entry.onePiece = true;
                      entry.controller.clear();
                    },
                  ),
                  Text('A pack of', style: textTheme.bodyLarge),
                ] else
                  Text(
                    '${formatAmount(1, question.unit)} is',
                    style: textTheme.bodyLarge,
                  ),
                if (piece == null && question.known.isNotEmpty) ...<Widget>[
                  for (final double size in question.known)
                    chip(
                      formatAmount(size, unit),
                      selected: !entry.other && entry.picked == size,
                      onTap: () {
                        entry.other = false;
                        entry.picked = size;
                      },
                    ),
                  chip(
                    'Other',
                    selected: entry.other,
                    onTap: () {
                      entry.other = true;
                      entry.picked = null;
                    },
                  ),
                ],
                if (showField) field,
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// What one question's controls hold.
class _Entry {
  _Entry(this.question);

  final SizeQuestion question;
  final TextEditingController controller = TextEditingController();
  double? picked;
  bool other = false;
  bool onePiece = false;

  /// Null until there is something to save.
  SizeAnswer? get answer {
    if (onePiece) return SizeAnswer(question, null);
    final double? amount =
        question.known.isNotEmpty && !other && question.piece == null
        ? picked
        : parsePositiveQuantity(controller.text);
    return amount == null ? null : SizeAnswer(question, amount);
  }
}

// Enough English for a product name: "sausages" to "sausage", "tomatoes" to "tomato".
String _singular(String name) {
  if (name.endsWith('ies')) return '${name.substring(0, name.length - 3)}y';
  if (RegExp(r'(oes|ches|shes)$').hasMatch(name)) {
    return name.substring(0, name.length - 2);
  }
  if (name.endsWith('s') && !name.endsWith('ss')) {
    return name.substring(0, name.length - 1);
  }
  return name;
}
