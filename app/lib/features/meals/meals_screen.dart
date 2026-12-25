/// The Meals tab: a curated recipe library (Saved), an endless browse (Discover) and an inline search (Search).
library;

import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glean/data/models/recipe_view.dart';
import 'package:glean/data/providers/recipes_providers.dart';
import 'package:glean/design_system/design_system.dart';
import 'package:glean/router/app_routes.dart';
import 'package:go_router/go_router.dart';

import 'actions.dart';
import 'widgets/meals_discover_panel.dart';
import 'widgets/meals_search_panel.dart';
import 'widgets/meals_states.dart';
import 'widgets/recipe_card.dart';

enum MealsTab { saved, discover, search }

class MealsScreen extends ConsumerStatefulWidget {
  const MealsScreen({super.key});

  @override
  ConsumerState<MealsScreen> createState() => _MealsScreenState();
}

class _MealsScreenState extends ConsumerState<MealsScreen> {
  MealsTab _tab = MealsTab.saved;

  @override
  Widget build(BuildContext context) {
    final AppTokens tokens = context.tokens;
    final AsyncValue<List<RecipeView>> savedAsync = ref.watch(
      savedRecipesProvider,
    );

    return Scaffold(
      appBar: AppBar(title: const Text('Meals')),
      body: Padding(
        padding: EdgeInsets.all(tokens.spacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SegmentedButton<MealsTab>(
              // No tick: each segment's own icon and name need the whole width of a phone.
              showSelectedIcon: false,
              segments: <ButtonSegment<MealsTab>>[
                ButtonSegment<MealsTab>(
                  value: MealsTab.saved,
                  label: _SegmentLabel(
                    Icons.bookmark_rounded,
                    'Saved (${savedAsync.value?.length ?? 0})',
                  ),
                ),
                const ButtonSegment<MealsTab>(
                  value: MealsTab.discover,
                  label: _SegmentLabel(Icons.explore_rounded, 'Discover'),
                ),
                const ButtonSegment<MealsTab>(
                  value: MealsTab.search,
                  label: _SegmentLabel(Icons.search_rounded, 'Search'),
                ),
              ],
              selected: <MealsTab>{_tab},
              onSelectionChanged: (Set<MealsTab> selection) {
                ref.read(hapticsProvider).selectionClick();
                setState(() => _tab = selection.first);
              },
            ),
            SizedBox(height: tokens.spacing.lg),
            Expanded(
              child: switch (_tab) {
                MealsTab.saved => _SavedRecipesList(savedAsync: savedAsync),
                MealsTab.discover => const MealsDiscoverPanel(),
                MealsTab.search => const MealsSearchPanel(),
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// A segment's icon and name on one line, shrunk together rather than wrapped when text is large.
class _SegmentLabel extends StatelessWidget {
  const _SegmentLabel(this.icon, this.text);

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 18),
        SizedBox(width: context.tokens.spacing.xs),
        Text(text, maxLines: 1, softWrap: false),
      ],
    ),
  );
}

class _SavedRecipesList extends ConsumerWidget {
  const _SavedRecipesList({required this.savedAsync});

  final AsyncValue<List<RecipeView>> savedAsync;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      child: KeyedSubtree(
        key: ValueKey<bool>(!savedAsync.hasValue),
        child: !savedAsync.hasValue
            ? const ListSkeleton(rows: 4, rowHeight: 96)
            : savedAsync.maybeWhen(
                data: (List<RecipeView> recipes) {
                  if (recipes.isEmpty) {
                    return const MealsMessagePanel(
                      icon: Icons.restaurant_rounded,
                      title: 'No saved recipes',
                      message: 'Search for recipes or import one from a URL.',
                    );
                  }
                  // No AnimatedList: a SwipeToDeleteRow's Dismissible already
                  // animates its own removal gap closed. The entrance
                  // [Animate] is the keyed list child, so only a recipe id
                  // the list has not shown before fades in.
                  return ListView(
                    children: <Widget>[
                      for (int i = 0; i < recipes.length; i++) ...<Widget>[
                        if (i > 0) const SizedBox(height: 12),
                        SwipeToDeleteRow(
                              dismissibleKey: ValueKey<int>(recipes[i].id),
                              onDelete: () => deleteRecipeWithUndo(
                                context,
                                ref,
                                recipes[i],
                              ),
                              child: RecipeCard(
                                recipe: recipes[i],
                                onTap: () {
                                  ref.read(hapticsProvider).lightImpact();
                                  context.pushNamed(
                                    AppRoutes.mealsDetail.name,
                                    pathParameters: <String, String>{
                                      'id': '${recipes[i].id}',
                                    },
                                  );
                                },
                              ),
                            )
                            .animate(key: ValueKey<int>(recipes[i].id))
                            .fadeIn(duration: 220.ms, curve: Curves.easeOut)
                            .slideY(begin: 0.08, end: 0),
                      ],
                    ],
                  );
                },
                orElse: () => const MealsMessagePanel(
                  icon: Icons.error_outline_rounded,
                  title: 'Could not load your recipes',
                  message: 'Check your connection and try again.',
                ),
              ),
      ),
    );
  }
}
