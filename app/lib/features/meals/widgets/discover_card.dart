import 'package:flutter/material.dart';
import 'package:glean/api/models/recipes.dart';
import 'package:glean/design_system/design_system.dart';

/// One recipe in a Discover feed: title, cuisine and time, and why it is offered.
class DiscoverCard extends StatelessWidget {
  const DiscoverCard({
    required this.item,
    required this.saved,
    required this.onTap,
    super.key,
  });

  final DiscoverItem item;
  final bool saved;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final AppTokens tokens = context.tokens;
    final ThemeData theme = Theme.of(context);
    final String facts = <String>[
      if (item.cuisine != null) item.cuisine!,
      if (item.totalTimeMins != null) '${item.totalTimeMins} min',
    ].join(' · ');

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(tokens.radius.lg),
      child: Card(
        child: Padding(
          padding: EdgeInsets.all(tokens.spacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(item.title, style: theme.textTheme.titleMedium),
              if (facts.isNotEmpty) ...<Widget>[
                SizedBox(height: tokens.spacing.xs),
                Text(facts, style: theme.textTheme.bodySmall),
              ],
              if (item.reason.isNotEmpty) ...<Widget>[
                SizedBox(height: tokens.spacing.sm),
                Text(
                  item.reason,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ],
              if (saved) ...<Widget>[
                SizedBox(height: tokens.spacing.sm),
                const Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: GleanBadge(label: 'Saved'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
