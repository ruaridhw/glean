import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glean/data/providers/user_config_providers.dart';
import 'package:glean/design_system/design_system.dart';

/// The diets the backend holds no decisions for, so neither a browse nor a search can enforce them.
const List<String> _uncheckedDiets = <String>['Keto', 'Paleo'];

/// Says which of the household's diets [feature] cannot check recipes for; nothing when it checks them all.
class UncheckedDietsNote extends ConsumerWidget {
  const UncheckedDietsNote({required this.feature, super.key});

  final String feature;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final List<String> flags =
        ref.watch(userConfigProvider).value?.dietaryFlags ?? const <String>[];
    final String unchecked = <String>[
      for (final String diet in _uncheckedDiets)
        if (flags.contains(diet)) diet.toLowerCase(),
    ].join(' or ');
    if (unchecked.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.only(bottom: context.tokens.spacing.sm),
      child: Text(
        "$feature can't check for $unchecked yet.",
        style: Theme.of(context).textTheme.bodySmall,
      ),
    );
  }
}
