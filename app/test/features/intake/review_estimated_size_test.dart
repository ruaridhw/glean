// A size the receipt did not print is a guess, and the review screen says so until the user changes it.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/api/api.dart';
import 'package:glean/design_system/design_system.dart';
import 'package:glean/router/app_routes.dart';
import 'package:glean/router/intake_params.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

import '../../support/harness.dart';

class MockHttpClient extends Mock implements http.Client {}

const _label = 'Estimated size';

ReviewItemDraft _milk({bool estimated = true}) => ReviewItemDraft(
  reviewId: 'milk',
  name: 'milk',
  quantity: 500,
  unit: 'ml',
  confidence: 0.9,
  groupId: 'dairy',
  sizeEstimated: estimated,
);

void main() {
  setUpAll(() => registerFallbackValue(Uri.parse('http://localhost:9999/')));

  Future<AppTestHarness> pumpReview(
    WidgetTester tester,
    ReviewArgs args, {
    http.Client? httpClient,
  }) async {
    final harness = AppTestHarness(httpClient: httpClient);
    addTearDown(harness.dispose);
    harness.router.goNamed(AppRoutes.intakeReview.name, extra: args);
    await tester.pumpWidget(harness.app());
    await tester.pumpAndSettle();
    return harness;
  }

  Future<AppTestHarness> pumpPantry(
    WidgetTester tester, [
    List<ReviewItemDraft>? items,
  ]) => pumpReview(
    tester,
    ReviewArgs(
      destination: ReviewDestination.pantry,
      items: items ?? [_milk()],
      fromReceipt: true,
    ),
  );

  Future<void> type(WidgetTester tester, String field, String text) async {
    await tester.enterText(labeledTextField(field), text);
    await tester.pump();
  }

  test('a response says which sizes were estimated, and may say nothing', () {
    final items = ScanResponse.fromJson({
      'items': [
        for (final Object? estimated in [true, false, null, #absent])
          {
            'name': 'milk',
            'quantity': 500,
            'unit': 'ml',
            'confidence': 0.9,
            'food_group': 'dairy',
            if (estimated != #absent) 'size_estimated': estimated,
          },
      ],
    }).items;
    expect(
      [for (final item in items) item.sizeEstimated],
      [true, false, false, false],
    );
  });

  gleanWidgetTest('only an estimated row says so, under its quantity', (
    tester,
  ) async {
    await pumpPantry(tester, [
      _milk(),
      const ReviewItemDraft(
        reviewId: 'flour',
        name: 'flour',
        quantity: 1000,
        unit: 'g',
        confidence: 0.9,
        groupId: 'grains',
      ),
    ]);
    expect(find.text(_label), findsOneWidget);
    expect(
      tester.getTopLeft(find.text(_label)).dy,
      greaterThan(tester.getBottomLeft(labeledTextField('Qty').first).dy),
    );
  });

  for (final (field, changed, original) in [
    ('Qty', '1000', '500'),
    ('Unit', 'l', 'ml'),
  ]) {
    gleanWidgetTest('changing $field drops it, and typing the original back '
        'restores it', (tester) async {
      await pumpPantry(tester);
      await type(tester, field, changed);
      expect(find.text(_label), findsNothing);
      await type(tester, field, original);
      expect(find.text(_label), findsOneWidget);
    });
  }

  gleanWidgetTest('changing the name keeps it', (tester) async {
    await pumpPantry(tester);
    await tester.enterText(find.byType(TextField).first, 'oat milk');
    await tester.pump();
    expect(find.text(_label), findsOneWidget);
  });

  gleanWidgetTest('it is information: no badge, no error colour, Add stays '
      'enabled and it is read with the row', (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpPantry(tester);
    final context = tester.element(find.text(_label));
    final text = tester.widget<Text>(find.text(_label));
    expect(text.style?.color, isNot(Theme.of(context).colorScheme.error));
    expect(find.byType(GleanBadge), findsNothing);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNotNull,
    );
    expect(tester.getSemantics(find.text(_label)).label, contains(_label));
    semantics.dispose();
  });

  gleanWidgetTest('it fits a phone at twice the text size', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpPantry(tester);
    expect(find.text(_label), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  gleanWidgetTest('a shopping review does not show it', (tester) async {
    await pumpReview(
      tester,
      ReviewArgs(destination: ReviewDestination.shop, items: [_milk()]),
    );
    expect(find.text(_label), findsNothing);
  });

  gleanWidgetTest('a described purchase carries it to the review', (
    tester,
  ) async {
    final client = MockHttpClient();
    when(
      () => client.post(
        any(),
        headers: any(named: 'headers'),
        body: any(named: 'body'),
      ),
    ).thenAnswer(
      (_) async => http.Response(
        jsonEncode({
          'items': [
            {
              'name': 'milk',
              'quantity': 500,
              'unit': 'ml',
              'confidence': 0.9,
              'food_group': 'dairy',
              'size_estimated': true,
            },
          ],
        }),
        200,
        headers: const {'content-type': 'application/json'},
      ),
    );
    final harness = AppTestHarness(httpClient: client);
    addTearDown(harness.dispose);
    unawaited(harness.router.pushNamed(AppRoutes.intakeDescribePantry.name));
    await tester.pumpWidget(harness.app());
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'milk');
    await tester.pump();
    await tester.tap(find.text('Parse'));
    await tester.pumpAndSettle();
    expect(find.text(_label), findsOneWidget);
  });
}
