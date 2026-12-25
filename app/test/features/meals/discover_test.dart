// Widget coverage for the Discover segment: one endless feed per category, over a fake
// `POST /recipes/discover` that serves numbered pages.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/models/user_config_view.dart';
import 'package:glean/data/providers/clock_provider.dart';
import 'package:glean/data/providers/repository_providers.dart';
import 'package:glean/data/repositories/recipes_repository.dart';
import 'package:glean/features/meals/meals_screen.dart';
import 'package:glean/features/meals/providers/discover_controller.dart';
import 'package:glean/router/app_routes.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../support/harness.dart';

const Map<String, String> _titles = <String, String>{
  'for_you': 'For you',
  'use_up': 'Use up what you have',
  'quick': 'Ready in 25 minutes',
};

Map<String, dynamic> _recipe(String id, {String reason = ''}) =>
    <String, dynamic>{
      'external_id': id,
      'title': 'Dish $id',
      'cuisine': 'Thai',
      'difficulty': 'Easy',
      'total_time_mins': 25,
      'dietary_flags': <String>[],
      'reason': reason,
    };

/// `count` recipes for one page, named `<category>-<number>`.
List<Map<String, dynamic>> _page(String category, int from, int count) =>
    <Map<String, dynamic>>[
      for (int i = from; i < from + count; i++) _recipe('$category-$i'),
    ];

class _Backend {
  _Backend({
    this.categories = const <String>['for_you', 'use_up', 'quick'],
    Map<String, List<List<Map<String, dynamic>>>>? pages,
  }) : pages =
           pages ??
           <String, List<List<Map<String, dynamic>>>>{
             for (final String category in categories)
               category: <List<Map<String, dynamic>>>[
                 _page(category, 0, 20),
                 _page(category, 20, 20),
                 _page(category, 40, 5),
               ],
           };

  final List<String> categories;
  final Map<String, List<List<Map<String, dynamic>>>> pages;

  /// Every discover body received, in order.
  final List<Map<String, dynamic>> bodies = <Map<String, dynamic>>[];

  /// The status to answer the next request for this `category:page` with.
  final Map<String, int> failures = <String, int>{};

  /// Holds the answer for `category:page` until completed.
  final Map<String, Completer<void>> gates = <String, Completer<void>>{};

  List<String> get requested => <String>[
    for (final Map<String, dynamic> body in bodies)
      '${body['category']}:${body['cursor'] ?? 0}',
  ];

  http.Client get client => MockClient((http.Request request) async {
    if (request.url.path != '/recipes/discover') {
      return http.Response(
        jsonEncode(<String, dynamic>{
          'external_id': request.url.pathSegments.last,
          'title': 'Preview of ${request.url.pathSegments.last}',
          'instructions': <Object>[],
          'ingredients': <Object>[],
        }),
        200,
      );
    }
    final Map<String, dynamic> body =
        jsonDecode(request.body) as Map<String, dynamic>;
    bodies.add(body);
    final String category = body['category'] as String;
    final int page = int.parse((body['cursor'] as String?) ?? '0');
    // Read before waiting, so a held answer is the one that was current when it was asked for.
    final List<Map<String, dynamic>> items =
        pages[category]?[page] ?? <Map<String, dynamic>>[];
    final int? failure = failures.remove('$category:$page');
    await gates.remove('$category:$page')?.future;
    if (failure != null) return http.Response('{}', failure);
    return http.Response(
      jsonEncode(<String, dynamic>{
        'items': items,
        'next_cursor': page + 1 < (pages[category]?.length ?? 0)
            ? '${page + 1}'
            : null,
        'categories': <Map<String, String>>[
          for (final String id in categories)
            <String, String>{'id': id, 'title': _titles[id]!},
        ],
      }),
      200,
    );
  });
}

void main() {
  late _Backend backend;
  late AppTestHarness harness;
  DateTime now = DateTime(2026, 3, 10, 12);

  AppTestHarness build(_Backend served) {
    backend = served;
    final AppTestHarness built = AppTestHarness(
      httpClient: served.client,
      overrides: [clockProvider.overrideWithValue(() => now)],
    );
    addTearDown(built.dispose);
    return harness = built;
  }

  setUp(() => now = DateTime(2026, 3, 10, 12));

  void phone(WidgetTester tester, {double textScale = 1}) {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  Future<void> openDiscover(WidgetTester tester) async {
    await harness.pumpAt(tester, AppRoutes.meals.path);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discover'));
    await tester.pump();
    await pumpPastSkeleton(tester);
    await tester.pumpAndSettle();
  }

  Future<void> setDiets(List<String> flags) async {
    await harness.markOnboardingCompleted();
    await harness.container
        .read(userConfigRepositoryProvider)
        .save(
          UserConfigView(
            id: 'test-user',
            purchaseTolerance: UserConfigView.defaultPurchaseTolerance,
            preferredServings: UserConfigView.defaultPreferredServings,
            mealsPerWeek: UserConfigView.defaultMealsPerWeek,
            dietaryFlags: flags,
            maxActiveTimeMins: null,
          ),
        );
  }

  Finder feed() => find.byWidgetPredicate(
    (Widget w) => w is ListView && w.scrollDirection == Axis.vertical,
  );

  Future<void> scrollTo(WidgetTester tester, String text) async {
    await tester.scrollUntilVisible(
      find.text(text),
      300,
      scrollable: find.descendant(
        of: feed(),
        matching: find.byType(Scrollable),
      ),
      maxScrolls: 100,
    );
    await tester.pumpAndSettle();
  }

  bool selected(WidgetTester tester, String name) =>
      tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, name)).selected;

  Future<void> swipeLeft(WidgetTester tester) async {
    await tester.fling(find.byType(PageView), const Offset(-300, 0), 1000);
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
  }

  gleanWidgetTest('the three segments fit at 390 px and text scale 1.5', (
    WidgetTester tester,
  ) async {
    phone(tester, textScale: 1.5);
    build(_Backend());
    await harness.pumpAt(tester, AppRoutes.meals.path);
    await tester.pumpAndSettle();

    final List<Rect> labels = <Rect>[
      for (final String label in <String>['Saved (0)', 'Discover', 'Search'])
        tester.getRect(find.text(label)),
    ];
    expect(labels[0].right, lessThan(labels[1].left));
    expect(labels[1].right, lessThan(labels[2].left));
    for (final Rect label in labels) {
      expect(label.height, lessThan(36), reason: 'a label wrapped');
    }
    expect(tester.takeException(), isNull);
  });

  gleanWidgetTest('every segment has an icon that shrinks with its label', (
    WidgetTester tester,
  ) async {
    phone(tester, textScale: 2);
    build(_Backend());
    await harness.pumpAt(tester, AppRoutes.meals.path);
    await tester.pumpAndSettle();

    final Map<String, IconData> icons = <String, IconData>{
      'Saved (0)': Icons.bookmark_rounded,
      'Discover': Icons.explore_rounded,
      'Search': Icons.search_rounded,
    };
    double right = 0;
    for (final MapEntry<String, IconData> segment in icons.entries) {
      final Finder icon = find.descendant(
        of: find.byType(SegmentedButton<MealsTab>),
        matching: find.byIcon(segment.value),
      );
      final Rect iconRect = tester.getRect(icon);
      final Rect label = tester.getRect(find.text(segment.key));
      expect(iconRect.left, greaterThan(right));
      expect(label.left, greaterThan(iconRect.right));
      expect(label.center.dy, moreOrLessEquals(iconRect.center.dy, epsilon: 1));
      expect(
        iconRect.width,
        lessThan(tester.getSize(icon).width),
        reason: '${segment.key}: the icon did not shrink with its label',
      );
      right = label.right;
    }
    expect(find.byIcon(Icons.check), findsNothing);
    expect(tester.takeException(), isNull);
  });

  gleanWidgetTest('shows the categories and cards, without an empty reason', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(
      _Backend(
        pages: <String, List<List<Map<String, dynamic>>>>{
          'for_you': <List<Map<String, dynamic>>>[
            <Map<String, dynamic>>[
              _recipe('a', reason: 'Uses your chicken, 2 days left'),
              _recipe('b'),
            ],
          ],
        },
      ),
    );
    await openDiscover(tester);

    expect(selected(tester, 'For you'), isTrue);
    expect(selected(tester, 'Use up what you have'), isFalse);
    expect(find.text('Dish a'), findsOneWidget);
    expect(find.text('Thai · 25 min'), findsNWidgets(2));
    expect(find.text('Uses your chicken, 2 days left'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('discover-card-b')),
        matching: find.byType(Text),
      ),
      findsNWidgets(2),
    );
    expect(find.text("That's everything for now."), findsOneWidget);
  });

  gleanWidgetTest('sends the whole in-stock pantry and the household rules', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    final pantry = harness.container.read(pantryRepositoryProvider);
    for (int i = 0; i < 20; i++) {
      await pantry.addItem(
        userId: 'test-user',
        name: 'item $i',
        quantity: 500,
        unit: 'g',
        groupId: null,
      );
    }
    await openDiscover(tester);

    final Map<String, dynamic> body = backend.bodies.single;
    expect(body['category'], 'for_you');
    expect(body['cursor'], isNull);
    expect(body['seed'], isA<int>());
    expect(body['pantry'], hasLength(20));
    expect(body['dietary_flags'], isEmpty);
    expect(body['cooked_history'], isEmpty);
    expect(body['local_date'], '2026-03-10');
  });

  gleanWidgetTest('loads each page once before the end and drops repeats', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(
      _Backend(
        categories: const <String>['for_you'],
        pages: <String, List<List<Map<String, dynamic>>>>{
          'for_you': <List<Map<String, dynamic>>>[
            _page('for_you', 0, 20),
            <Map<String, dynamic>>[
              _recipe('for_you-19'),
              ..._page('for_you', 20, 19),
            ],
            _page('for_you', 39, 2),
          ],
        },
      ),
    );
    await openDiscover(tester);
    expect(backend.requested, <String>['for_you:0']);

    await scrollTo(tester, 'Dish for_you-17');
    expect(backend.requested, <String>['for_you:0', 'for_you:1']);

    await scrollTo(tester, "That's everything for now.");
    expect(backend.requested, <String>['for_you:0', 'for_you:1', 'for_you:2']);
    expect(find.text('Dish for_you-40'), findsOneWidget);
    expect(
      harness.container
          .read(discoverControllerProvider)
          .feeds['for_you']!
          .items
          .map((item) => item.externalId),
      <String>[for (int i = 0; i < 41; i++) 'for_you-$i'],
    );
    for (final Map<String, dynamic> body in backend.bodies) {
      expect(
        <String, dynamic>{...body}..remove('cursor'),
        <String, dynamic>{...backend.bodies.first}..remove('cursor'),
      );
    }
  });

  gleanWidgetTest('a failed page keeps what is loaded and offers a retry', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    backend.failures['for_you:1'] = 500;
    await openDiscover(tester);

    await scrollTo(tester, 'Try again');
    expect(find.text('Dish for_you-19'), findsOneWidget);
    expect(backend.requested, <String>['for_you:0', 'for_you:1']);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    await scrollTo(tester, 'Dish for_you-25');
    expect(backend.requested.where((r) => r == 'for_you:1'), hasLength(2));
  });

  gleanWidgetTest('a swipe or a tap on a name changes the category', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    await openDiscover(tester);
    tester.takeAnnouncements();

    await swipeLeft(tester);
    expect(selected(tester, 'Use up what you have'), isTrue);
    expect(find.text('Dish use_up-0'), findsOneWidget);
    expect(
      tester.takeAnnouncements().map((a) => a.message),
      contains('Use up what you have'),
    );

    await tester.ensureVisible(find.text('Ready in 25 minutes'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ready in 25 minutes'));
    await tester.pumpAndSettle();
    expect(selected(tester, 'Ready in 25 minutes'), isTrue);
    expect(find.text('Dish quick-0'), findsOneWidget);
    expect(backend.requested, <String>['for_you:0', 'use_up:0', 'quick:0']);
  });

  gleanWidgetTest(
    'a feed keeps its place and pages when swiped away and back',
    (WidgetTester tester) async {
      phone(tester);
      build(_Backend());
      await openDiscover(tester);
      await scrollTo(tester, 'Dish for_you-30');
      final double top = tester.getTopLeft(find.text('Dish for_you-30')).dy;
      final int requests = backend.bodies.length;

      await swipeLeft(tester);
      await tester.fling(find.byType(PageView), const Offset(300, 0), 1000);
      await tester.pumpAndSettle();
      expect(selected(tester, 'For you'), isTrue);

      expect(tester.getTopLeft(find.text('Dish for_you-30')).dy, top);
      expect(backend.bodies, hasLength(requests + 1));
    },
  );

  gleanWidgetTest('a card previews the recipe and Back returns to the place', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    await openDiscover(tester);
    await scrollTo(tester, 'Dish for_you-12');
    final double top = tester.getTopLeft(find.text('Dish for_you-12')).dy;

    await tester.tap(find.text('Dish for_you-12'));
    await tester.pumpAndSettle();
    expect(find.text('Preview of for_you-12'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('Dish for_you-12')).dy, top);
  });

  gleanWidgetTest('a recipe already in Saved says so', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    await harness.container
        .read(recipesRepositoryProvider)
        .save(
          userId: 'test-user',
          externalId: 'for_you-1',
          title: 'Dish for_you-1',
          ingredients: const <SaveRecipeIngredient>[],
        );
    await openDiscover(tester);

    Finder savedOn(String id) => find.descendant(
      of: find.byKey(ValueKey<String>('discover-card-$id')),
      matching: find.text('Saved'),
    );
    expect(savedOn('for_you-1'), findsOneWidget);
    expect(savedOn('for_you-0'), findsNothing);
  });

  gleanWidgetTest('an answer that arrives after a refresh is ignored', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend(categories: const <String>['for_you']));
    final Completer<void> slow = Completer<void>();
    backend.gates['for_you:1'] = slow;
    await openDiscover(tester);
    await scrollTo(tester, 'Dish for_you-17');
    expect(backend.requested, <String>['for_you:0', 'for_you:1']);

    backend.pages['for_you'] = <List<Map<String, dynamic>>>[
      _page('fresh', 0, 3),
    ];
    final Future<bool> refreshed = harness.container
        .read(discoverControllerProvider.notifier)
        .refresh();
    await tester.pumpAndSettle();
    expect(await refreshed, isTrue);
    slow.complete();
    await tester.pumpAndSettle();

    expect(find.text('Dish fresh-0'), findsOneWidget);
    expect(
      harness.container
          .read(discoverControllerProvider)
          .feeds['for_you']!
          .items,
      hasLength(3),
    );
    expect(backend.bodies.last['seed'], isNot(backend.bodies.first['seed']));
  });

  gleanWidgetTest('pull to refresh starts a new browse', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    await openDiscover(tester);
    await tester.fling(feed(), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();

    expect(backend.requested, <String>['for_you:0', 'for_you:0']);
    expect(backend.bodies.last['seed'], isNot(backend.bodies.first['seed']));
  });

  gleanWidgetTest('a refresh that fails keeps the browse on screen', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    await openDiscover(tester);
    backend.failures['for_you:0'] = 500;
    await tester.fling(feed(), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();

    expect(find.text('Dish for_you-0'), findsOneWidget);
    expect(find.text("Couldn't refresh. Try again."), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  gleanWidgetTest('the pantry changes the feed only on the next day', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    await openDiscover(tester);
    await harness.container
        .read(pantryRepositoryProvider)
        .addItem(
          userId: 'test-user',
          name: 'leek',
          quantity: 2,
          unit: 'count',
          groupId: null,
        );
    Future<void> leaveAndReturn() async {
      await tester.tap(find.text('Search'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discover'));
      await tester.pumpAndSettle();
    }

    await leaveAndReturn();
    expect(backend.bodies, hasLength(1));

    now = DateTime(2026, 3, 11, 8);
    await leaveAndReturn();
    expect(backend.bodies, hasLength(2));
    expect(backend.bodies.last['pantry'], hasLength(1));
    expect(backend.bodies.last['seed'], isNot(backend.bodies.first['seed']));
  });

  gleanWidgetTest('one category still browses', (WidgetTester tester) async {
    phone(tester);
    build(_Backend(categories: const <String>['for_you']));
    await openDiscover(tester);
    await swipeLeft(tester);

    expect(find.byType(ChoiceChip), findsOneWidget);
    expect(find.text('Dish for_you-0'), findsOneWidget);
  });

  gleanWidgetTest('names the diets Discover cannot check', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    await setDiets(const <String>['Keto', 'Vegan', 'Paleo']);
    await openDiscover(tester);

    expect(
      find.text("Discover can't check for keto or paleo yet."),
      findsOneWidget,
    );
  });

  gleanWidgetTest('a first load that fails can be tried again', (
    WidgetTester tester,
  ) async {
    phone(tester);
    build(_Backend());
    backend.failures['for_you:0'] = 500;
    await openDiscover(tester);

    expect(find.text('Could not load recipes'), findsOneWidget);
    expect(
      find.text('The server returned an error. Try again in a moment.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Dish for_you-0'), findsOneWidget);
  });

  gleanWidgetTest('nothing overflows at 390 px and text scale 2.0', (
    WidgetTester tester,
  ) async {
    phone(tester, textScale: 2);
    build(_Backend());
    backend.failures['for_you:1'] = 500;
    await setDiets(const <String>['Keto']);
    await openDiscover(tester);
    expect(tester.takeException(), isNull);

    await scrollTo(tester, 'Try again');
    await swipeLeft(tester);
    expect(tester.takeException(), isNull);
  });
}
