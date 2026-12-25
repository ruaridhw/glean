/// The Discover segment's content: the category names, and one endless feed per category to swipe between.
/// Paging belongs to [discoverControllerProvider]; these widgets only say which category is being read and when
/// its end is near.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glean/api/models/recipes.dart';
import 'package:glean/auth/auth_controller.dart'
    show aiFeaturesAvailableProvider;
import 'package:glean/data/models/recipe_view.dart';
import 'package:glean/data/providers/recipes_providers.dart';
import 'package:glean/data/providers/user_config_providers.dart';
import 'package:glean/design_system/design_system.dart';

import '../actions.dart';
import '../presentation.dart';
import '../providers/discover_controller.dart';
import 'discover_card.dart';
import 'meals_states.dart';

/// How many cards from the end the next page is asked for.
const int _loadAhead = 5;

/// The diets the backend holds no decisions for, so a browse cannot enforce them.
const List<String> _uncheckedDiets = <String>['Keto', 'Paleo'];

const Duration _slide = Duration(milliseconds: 220);

class MealsDiscoverPanel extends ConsumerStatefulWidget {
  const MealsDiscoverPanel({super.key});

  @override
  ConsumerState<MealsDiscoverPanel> createState() => _MealsDiscoverPanelState();
}

class _MealsDiscoverPanelState extends ConsumerState<MealsDiscoverPanel> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // A new day is noticed on the way in: opening the segment, or coming back to the app.
    _lifecycle = AppLifecycleListener(onResume: _open);
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _open() {
    if (!mounted || !ref.read(aiFeaturesAvailableProvider)) return;
    unawaited(ref.read(discoverControllerProvider.notifier).open());
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(aiFeaturesAvailableProvider)) {
      return const SingleChildScrollView(
        child: MealsSignedOutPanel(title: 'Sign in to browse recipes'),
      );
    }
    final DiscoverState state = ref.watch(discoverControllerProvider);
    final List<DiscoverCategory>? categories = state.categories;
    void refresh() =>
        unawaited(ref.read(discoverControllerProvider.notifier).refresh());

    if (categories == null) {
      final Object? error = state.error;
      if (error == null) return const ListSkeleton(rows: 4, rowHeight: 96);
      return _Failed(error: error, onRetry: refresh);
    }
    if (categories.isEmpty) {
      return SingleChildScrollView(
        child: MealsMessagePanel(
          icon: Icons.search_off_rounded,
          title: 'No recipes to show yet',
          action: OutlinedButton(
            onPressed: refresh,
            child: const Text('Try again'),
          ),
        ),
      );
    }
    return _Browse(categories: categories, selected: state.selected);
  }
}

class _Browse extends ConsumerStatefulWidget {
  const _Browse({required this.categories, required this.selected});

  final List<DiscoverCategory> categories;
  final String selected;

  @override
  ConsumerState<_Browse> createState() => _BrowseState();
}

class _BrowseState extends ConsumerState<_Browse> {
  late final PageController _pages = PageController(initialPage: _index);

  int get _index {
    final int index = widget.categories.indexWhere(
      (DiscoverCategory category) => category.id == widget.selected,
    );
    return index < 0 ? 0 : index;
  }

  @override
  void didUpdateWidget(_Browse oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A new browse can add or drop categories, moving the one being read.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_pages.hasClients) return;
      final bool moved =
          oldWidget.categories.length != widget.categories.length;
      if (moved && _pages.page?.round() != _index) _pages.jumpToPage(_index);
    });
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _show(int index) {
    ref.read(hapticsProvider).selectionClick();
    // Sliding across several feeds would load each of them on the way.
    if ((index - _index).abs() > 1) {
      _pages.jumpToPage(index);
    } else {
      unawaited(
        _pages.animateToPage(index, duration: _slide, curve: Curves.easeOut),
      );
    }
  }

  void _onPageChanged(int index) {
    final DiscoverCategory category = widget.categories[index];
    ref.read(discoverControllerProvider.notifier).select(category.id);
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        category.title,
        Directionality.of(context),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppTokens tokens = context.tokens;
    final List<String> flags =
        ref.watch(userConfigProvider).value?.dietaryFlags ?? const <String>[];
    final String unchecked = <String>[
      for (final String diet in _uncheckedDiets)
        if (flags.contains(diet)) diet.toLowerCase(),
    ].join(' or ');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (unchecked.isNotEmpty) ...<Widget>[
          Text(
            "Discover can't check for $unchecked yet.",
            style: Theme.of(context).textTheme.bodySmall,
          ),
          SizedBox(height: tokens.spacing.sm),
        ],
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: <Widget>[
              for (int i = 0; i < widget.categories.length; i++) ...<Widget>[
                if (i > 0) SizedBox(width: tokens.spacing.sm),
                _CategoryName(
                  title: widget.categories[i].title,
                  selected: i == _index,
                  onTap: () => _show(i),
                ),
              ],
            ],
          ),
        ),
        SizedBox(height: tokens.spacing.sm),
        Expanded(
          child: PageView.builder(
            controller: _pages,
            itemCount: widget.categories.length,
            onPageChanged: _onPageChanged,
            itemBuilder: (BuildContext context, int index) =>
                _Feed(category: widget.categories[index].id),
          ),
        ),
      ],
    );
  }
}

/// A category's name, which brings itself into view when it becomes the one being read.
class _CategoryName extends StatefulWidget {
  const _CategoryName({
    required this.title,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_CategoryName> createState() => _CategoryNameState();
}

class _CategoryNameState extends State<_CategoryName> {
  @override
  void didUpdateWidget(_CategoryName oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.selected || oldWidget.selected) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        Scrollable.ensureVisible(context, alignment: 0.5, duration: _slide),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return ChoiceChip(
      label: Text(widget.title),
      selected: widget.selected,
      showCheckmark: false,
      onSelected: (_) => widget.onTap(),
    );
  }
}

class _Feed extends ConsumerWidget {
  const _Feed({required this.category});

  final String category;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final DiscoverController controller = ref.read(
      discoverControllerProvider.notifier,
    );
    final (int browse, DiscoverFeed feed, bool refreshing) = ref.watch(
      discoverControllerProvider.select(
        (DiscoverState s) =>
            (s.browse, s.feeds[category] ?? const DiscoverFeed(), s.refreshing),
      ),
    );
    void loadMore() {
      // Not during a build: loading changes the state being built from.
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(controller.loadMore(category)),
      );
    }

    final bool wanted =
        !refreshing && !feed.loading && feed.error == null && feed.hasMore;
    if (!feed.loaded) {
      if (wanted) loadMore();
      final Object? error = feed.error;
      if (error == null) return const ListSkeleton(rows: 4, rowHeight: 96);
      return _Failed(
        error: error,
        onRetry: () => unawaited(controller.retry(category)),
      );
    }

    final Set<String> saved = <String>{
      for (final RecipeView recipe
          in ref.watch(savedRecipesProvider).value ?? const <RecipeView>[])
        ?recipe.externalId,
    };

    return RefreshIndicator(
      onRefresh: () async {
        final bool refreshed = await controller.refresh();
        if (!refreshed && context.mounted) {
          GleanSnackBar.show(context, "Couldn't refresh. Try again.");
        }
      },
      child: ListView.builder(
        // Keeps the place when the feed is swiped away; a new browse starts at the top.
        key: PageStorageKey<String>('discover-$browse-$category'),
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: feed.items.length + 1,
        itemBuilder: (BuildContext context, int index) {
          if (wanted && index >= feed.items.length - _loadAhead) loadMore();
          if (index == feed.items.length) {
            return _FeedEnd(
              feed: feed,
              onRetry: () => unawaited(controller.retry(category)),
            );
          }
          final DiscoverItem item = feed.items[index];
          return Padding(
            padding: EdgeInsets.only(bottom: context.tokens.spacing.sm),
            child: DiscoverCard(
              key: ValueKey<String>('discover-card-${item.externalId}'),
              item: item,
              saved: saved.contains(item.externalId),
              onTap: () => unawaited(openRecipeResult(context, ref, item)),
            ),
          );
        },
      ),
    );
  }
}

/// Below the last card: more on its way, a page that failed, or the end.
class _FeedEnd extends StatelessWidget {
  const _FeedEnd({required this.feed, required this.onRetry});

  final DiscoverFeed feed;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final TextStyle? style = Theme.of(context).textTheme.bodySmall;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: context.tokens.spacing.lg),
      child: feed.error != null
          ? Center(
              child: OutlinedButton(
                onPressed: onRetry,
                child: const Text('Try again'),
              ),
            )
          : Text(
              feed.hasMore ? 'Loading more…' : "That's everything for now.",
              textAlign: TextAlign.center,
              style: style,
            ),
    );
  }
}

/// Nothing to show because the request failed.
class _Failed extends StatelessWidget {
  const _Failed({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      child: MealsMessagePanel(
        icon: Icons.error_outline_rounded,
        title: 'Could not load recipes',
        message: describeRecipeBrowseError(error),
        action: OutlinedButton(
          onPressed: onRetry,
          child: const Text('Try again'),
        ),
      ),
    );
  }
}
