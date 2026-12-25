/// The Search segment's content: one inline search input, live results, empty/no-results/error states, and the
/// import-from-URL affordance.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glean/api/models/recipes.dart';
import 'package:glean/api/providers/recipe_providers.dart';
import 'package:glean/auth/auth_controller.dart'
    show aiFeaturesAvailableProvider;
import 'package:glean/design_system/design_system.dart';
import 'package:glean/router/app_routes.dart';
import 'package:go_router/go_router.dart';

import '../actions.dart';
import '../presentation.dart';
import 'meals_states.dart';
import 'search_result_card.dart';
import 'unchecked_diets_note.dart';

class MealsSearchPanel extends ConsumerStatefulWidget {
  const MealsSearchPanel({super.key});

  @override
  ConsumerState<MealsSearchPanel> createState() => _MealsSearchPanelState();
}

class _MealsSearchPanelState extends ConsumerState<MealsSearchPanel> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
    _controller.addListener(_onQueryChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onQueryChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onQueryChanged() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final AppTokens tokens = context.tokens;
    final String query = _controller.text.trim();
    // Recipe search and URL import both call the AI backend, so both are disabled while a session is expired; the
    // [SignedOutBanner] above every tab explains why.
    final bool aiAvailable = ref.watch(aiFeaturesAvailableProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                controller: _controller,
                enabled: aiAvailable,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Search recipes…',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: query.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close_rounded),
                          onPressed: _controller.clear,
                        ),
                ),
              ),
            ),
            SizedBox(width: tokens.spacing.sm),
            IconButton(
              icon: const Icon(Icons.link_rounded),
              tooltip: 'Import recipe from a URL',
              onPressed: aiAvailable
                  ? () => context.pushNamed(AppRoutes.mealsImport.name)
                  : null,
            ),
          ],
        ),
        SizedBox(height: tokens.spacing.lg),
        if (query.isNotEmpty) const UncheckedDietsNote(feature: 'Search'),
        Expanded(
          child: !aiAvailable
              ? const MealsSignedOutPanel()
              : query.isEmpty
              ? const MealsMessagePanel(
                  icon: Icons.search_rounded,
                  title: 'Search recipes',
                  message:
                      'Find new meals to add to your library, or '
                      'import one from a link.',
                )
              : _SearchResults(query: query),
        ),
      ],
    );
  }
}

class _SearchResults extends ConsumerWidget {
  const _SearchResults({required this.query});

  final String query;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AsyncValue<RecipeSearchResponse> resultsAsync = ref.watch(
      recipeSearchProvider(query),
    );

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 220),
      child: KeyedSubtree(
        key: ValueKey<bool>(resultsAsync.isLoading),
        child: resultsAsync.isLoading
            ? const ListSkeleton(rows: 4, rowHeight: 96)
            : resultsAsync.when(
                loading: () => const SizedBox.shrink(),
                error: (Object error, StackTrace stackTrace) =>
                    MealsMessagePanel(
                      icon: Icons.error_outline_rounded,
                      title: 'Search failed',
                      message: describeRecipeSearchError(error),
                    ),
                data: (RecipeSearchResponse response) {
                  if (response.results.isEmpty) {
                    return MealsMessagePanel(
                      icon: Icons.search_off_rounded,
                      title: 'No recipes found',
                      message: response.hidden == 0
                          ? 'No results for "$query". Try a different search.'
                          : 'Nothing for "$query" fits your diet and food '
                                'preferences. You can change them in Settings.',
                    );
                  }
                  return ListView.separated(
                    itemCount: response.results.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (BuildContext context, int index) {
                      final RecipeSearchResult result = response.results[index];
                      return SearchResultCard(
                        result: result,
                        onTap: () => openRecipeResult(context, ref, result),
                      );
                    },
                  );
                },
              ),
      ),
    );
  }
}
