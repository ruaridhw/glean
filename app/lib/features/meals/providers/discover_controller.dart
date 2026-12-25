/// The Discover segment's state: one browse of the corpus, an endless feed per category.
///
/// A browse is steady. The household snapshot and the seed are taken once and sent with every page of every
/// category, so a pantry change never reorders a feed under the reader; a refresh or a new day starts another.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glean/api/models/planning_profile.dart';
import 'package:glean/api/models/recipes.dart';
import 'package:glean/api/providers/api_providers.dart';
import 'package:glean/data/providers/clock_provider.dart';
import 'package:glean/data/providers/database_providers.dart';
import 'package:glean/data/providers/repository_providers.dart';
import 'package:glean/data/util/week.dart';

import '../../plan/compression.dart';
import '../../plan/household_request.dart';

/// The pages of one category loaded so far.
class DiscoverFeed {
  const DiscoverFeed({
    this.items = const <DiscoverItem>[],
    this.nextCursor,
    this.loaded = false,
    this.loading = false,
    this.error,
  });

  final List<DiscoverItem> items;
  final String? nextCursor;

  /// Whether the first page has arrived.
  final bool loaded;
  final bool loading;

  /// Why the last page asked for did not arrive. Nothing more loads until [DiscoverController.retry].
  final Object? error;

  bool get hasMore => !loaded || nextCursor != null;

  DiscoverFeed _with({required bool loading, Object? error}) => DiscoverFeed(
    items: items,
    nextCursor: nextCursor,
    loaded: loaded,
    loading: loading,
    error: error,
  );

  DiscoverFeed _add(DiscoverResponse response) {
    final Set<String> seen = <String>{
      for (final DiscoverItem item in items) item.externalId,
    };
    return DiscoverFeed(
      items: <DiscoverItem>[
        ...items,
        for (final DiscoverItem item in response.items)
          if (seen.add(item.externalId)) item,
      ],
      nextCursor: response.nextCursor,
      loaded: true,
    );
  }
}

class DiscoverState {
  const DiscoverState({
    this.browse = 0,
    this.categories,
    this.selected = DiscoverRequest.forYou,
    this.feeds = const <String, DiscoverFeed>{},
    this.refreshing = false,
    this.error,
  });

  /// Changes with every new browse.
  final int browse;

  /// Null until a browse has answered; empty when the corpus holds nothing for this household.
  final List<DiscoverCategory>? categories;

  /// The category being read.
  final String selected;
  final Map<String, DiscoverFeed> feeds;
  final bool refreshing;

  /// Why there is no browse at all.
  final Object? error;

  DiscoverState _with({
    String? selected,
    Map<String, DiscoverFeed>? feeds,
    bool? refreshing,
    Object? error,
  }) => DiscoverState(
    browse: browse,
    categories: categories,
    selected: selected ?? this.selected,
    feeds: feeds ?? this.feeds,
    refreshing: refreshing ?? this.refreshing,
    error: error,
  );
}

class DiscoverController extends Notifier<DiscoverState> {
  /// The body every page of the browse on screen is asked for with.
  DiscoverRequest? _request;
  DateTime? _browseDay;
  DateTime? _seedDay;
  int _refreshes = 0;

  /// Answers to requests made under an earlier generation are dropped.
  int _generation = 0;
  Future<bool>? _refreshing;

  @override
  DiscoverState build() {
    ref.watch(currentUserIdProvider);
    _request = null;
    _browseDay = null;
    _refreshing = null;
    _generation++;
    return const DiscoverState();
  }

  /// Starts a browse if there is none, or the one there is was started on an earlier day.
  Future<void> open() async {
    if (state.categories != null &&
        _browseDay == dateOnly(ref.read(clockProvider)())) {
      return;
    }
    await refresh();
  }

  /// Starts a new browse, keeping the one on screen until it answers. False when it could not.
  Future<bool> refresh() {
    final Future<bool>? running = _refreshing;
    if (running != null) return running;
    late final Future<bool> started;
    started = _browse().whenComplete(() {
      if (identical(_refreshing, started)) _refreshing = null;
    });
    return _refreshing = started;
  }

  void select(String category) => state = state._with(selected: category);

  /// The next page of [category], unless one is on its way, the last one failed or there is none.
  Future<void> loadMore(String category) async {
    final DiscoverRequest? request = _request;
    final DiscoverFeed feed = state.feeds[category] ?? const DiscoverFeed();
    if (request == null ||
        state.refreshing ||
        feed.loading ||
        feed.error != null ||
        !feed.hasMore) {
      return;
    }
    final int generation = _generation;
    _put(category, feed._with(loading: true));
    try {
      final DiscoverResponse response = await ref
          .read(apiClientProvider)
          .discoverRecipes(request.page(category, feed.nextCursor));
      if (!ref.mounted || generation != _generation) return;
      _put(category, feed._add(response));
    } catch (error) {
      if (!ref.mounted || generation != _generation) return;
      _put(category, feed._with(loading: false, error: error));
    }
  }

  /// Asks again for the page that failed.
  Future<void> retry(String category) async {
    final DiscoverFeed? feed = state.feeds[category];
    if (feed == null || feed.error == null) return;
    _put(category, feed._with(loading: false));
    await loadMore(category);
  }

  void _put(String category, DiscoverFeed feed) => state = state._with(
    feeds: <String, DiscoverFeed>{...state.feeds, category: feed},
  );

  Future<bool> _browse() async {
    final int generation = ++_generation;
    // Yield first: the panel asks from a frame callback, and `build` may still be running.
    await Future<void>.value();
    if (!ref.mounted) return false;
    state = state._with(
      refreshing: true,
      // Their answers will be dropped, so nothing is on its way any more.
      feeds: <String, DiscoverFeed>{
        for (final MapEntry<String, DiscoverFeed> entry in state.feeds.entries)
          entry.key: entry.value._with(
            loading: false,
            error: entry.value.error,
          ),
      },
    );
    try {
      final DateTime now = ref.read(clockProvider)();
      final DiscoverRequest request = await _snapshot(now);
      final String asked = state.selected;
      final DiscoverResponse response = await ref
          .read(apiClientProvider)
          .discoverRecipes(request.page(asked, null));
      if (!ref.mounted || generation != _generation) return false;
      _request = request;
      _browseDay = dateOnly(now);
      final List<String> ids = <String>[
        for (final DiscoverCategory category in response.categories)
          category.id,
      ];
      state = DiscoverState(
        browse: generation,
        categories: response.categories,
        selected: ids.contains(state.selected)
            ? state.selected
            : ids.firstOrNull ?? DiscoverRequest.forYou,
        feeds: <String, DiscoverFeed>{
          if (ids.contains(asked)) asked: const DiscoverFeed()._add(response),
        },
      );
      return true;
    } catch (error) {
      if (!ref.mounted || generation != _generation) return false;
      state = state._with(
        refreshing: false,
        error: state.categories == null ? error : null,
      );
      return false;
    }
  }

  /// The household as it is now, with a seed that holds for the day until the next refresh.
  Future<DiscoverRequest> _snapshot(DateTime now) async {
    final String userId = ref.read(currentUserIdProvider);
    final pantry = await ref.read(pantryRepositoryProvider).getAll(userId);
    final cooked = await ref
        .read(planRepositoryProvider)
        .plannerHistory(userId: userId);
    final config = await ref.read(userConfigRepositoryProvider).get(userId);
    final profile = await readHouseholdProfile(ref, userId);
    final DateTime day = dateOnly(now);
    _refreshes = day == _seedDay ? _refreshes + 1 : 0;
    _seedDay = day;
    return DiscoverRequest(
      seed: (day.year * 10000 + day.month * 100 + day.day) * 100 + _refreshes,
      // Uncut: no model reads it, and every item should be able to lift a recipe.
      pantry: compressPantry(pantry, topN: pantry.length, now: now),
      cookedHistory: cookedHistoryItems(cooked),
      dietaryFlags: config.dietaryFlags,
      maxActiveTimeMins: config.maxActiveTimeMins,
      profile: planningProfileJson(profile),
      localDate: formatDate(now),
    );
  }
}

final NotifierProvider<DiscoverController, DiscoverState>
discoverControllerProvider =
    NotifierProvider<DiscoverController, DiscoverState>(DiscoverController.new);
