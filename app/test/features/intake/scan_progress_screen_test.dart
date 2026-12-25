// Widget coverage for the "honest progress" screen: a real
// indeterminate indicator (no fake staged steps), a scan timeout surfaces
// and is recoverable (the RN app hung on "Almost done…"
// forever), success lands on the shared review screen with the parsed items
// and their categories carried through, and both success and
// failure fire a `mediumImpact` haptic.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart' show TextField;
import 'package:flutter_test/flutter_test.dart';
import 'package:glean/data/providers/repository_providers.dart';
import 'package:glean/design_system/design_system.dart';
import 'package:glean/features/intake/review_screen.dart';
import 'package:glean/features/intake/scan_progress_screen.dart';
import 'package:glean/router/app_routes.dart';
import 'package:glean/router/intake_params.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

import '../../support/harness.dart';

class MockHttpClient extends Mock implements http.Client {}

void main() {
  setUpAll(() {
    registerFallbackValue(
      http.Request('POST', Uri.parse('http://localhost:9999/')),
    );
  });

  group('ScanProgressScreen', () {
    late MockHttpClient httpClient;
    late AppTestHarness harness;

    setUp(() {
      httpClient = MockHttpClient();
      harness = AppTestHarness(httpClient: httpClient);
    });

    tearDown(() => harness.dispose());

    Future<void> pumpProgress(
      WidgetTester tester, {
      bool returnToShop = false,
    }) async {
      // Renders `/pantry` first (a real prior frame, establishing it in
      // history) before pushing on top. This checks stacked navigation;
      // replacement navigation is covered separately below.
      await harness.pumpAt(tester, AppRoutes.pantry.path);
      unawaited(
        harness.router.pushNamed(
          AppRoutes.intakeScanProgress.name,
          extra: ScanProgressArgs(
            photoBytes: Uint8List.fromList(<int>[1, 2, 3]),
            returnToShop: returnToShop,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
    }

    for (final returnToShop in [false, true]) {
      for (final failed in [false, true]) {
        testWidgets(
          'replacement-route ${failed ? 'error Back' : 'pending Cancel'} '
          'returns to ${returnToShop ? 'Shop' : 'Pantry'}',
          (tester) async {
            final response = Completer<http.StreamedResponse>();
            when(
              () => httpClient.send(any()),
            ).thenAnswer((_) => response.future);
            if (failed) {
              response.complete(
                http.StreamedResponse(const Stream<List<int>>.empty(), 500),
              );
            }
            await harness.pumpAt(tester, AppRoutes.pantry.path);
            harness.router.goNamed(
              AppRoutes.intakeScanProgress.name,
              extra: ScanProgressArgs(
                photoBytes: Uint8List.fromList([1, 2, 3]),
                returnToShop: returnToShop,
              ),
            );
            await tester.pump();
            await tester.pump();
            // Let the outgoing shell transition finish before re-entering it.
            await tester.pump(const Duration(milliseconds: 400));
            expect(harness.router.canPop(), isFalse);
            await tester.tap(find.text(failed ? 'Back' : 'Cancel'));
            await tester.pumpAndSettle();
            expect(
              harness.router.routeInformationProvider.value.uri.path,
              returnToShop ? AppRoutes.shop.path : AppRoutes.pantry.path,
            );
            if (!failed) {
              response.complete(
                http.StreamedResponse(
                  Stream.value(utf8.encode(jsonEncode({'items': []}))),
                  200,
                  headers: {'content-type': 'application/json'},
                ),
              );
              await tester.pumpAndSettle();
              expect(find.byType(ReviewScreen), findsNothing);
            }
          },
        );
      }
    }

    testWidgets('shows a real indeterminate spinner, not fake staged steps', (
      WidgetTester tester,
    ) async {
      final completer = Completer<http.StreamedResponse>();
      when(() => httpClient.send(any())).thenAnswer((_) => completer.future);

      await pumpProgress(tester);

      expect(find.text('Reading your receipt…'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      // No RN-style "Uploading image" / "Extracting items" fake steps.
      expect(find.textContaining('Uploading'), findsNothing);
      expect(find.textContaining('Extracting'), findsNothing);

      // Avoid an unresolved future outliving the test.
      completer.complete(
        http.StreamedResponse(const Stream<List<int>>.empty(), 500),
      );
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a rate-limited scan says the hourly limit was reached', (
      WidgetTester tester,
    ) async {
      when(() => httpClient.send(any())).thenAnswer(
        (_) async => http.StreamedResponse(
          Stream.value(
            utf8.encode(jsonEncode({'detail': 'AI request limit reached'})),
          ),
          429,
          headers: {'content-type': 'application/json'},
        ),
      );

      await pumpProgress(tester);
      await tester.pumpAndSettle();

      expect(find.textContaining('hourly limit'), findsOneWidget);
      expect(
        find.textContaining('Could not process the receipt'),
        findsNothing,
      );
    });

    testWidgets('a timeout surfaces a distinct, recoverable message', (
      WidgetTester tester,
    ) async {
      // A never-completing Completer, not `Future.delayed` — the latter
      // owns a real `Timer` that would still be "pending" (and fail the
      // test's own timer-leak check) once the client's own 30s
      // `.timeout()` fires first and this test moves on without it.
      final neverResolves = Completer<http.StreamedResponse>();
      addTearDown(
        () => neverResolves.complete(
          http.StreamedResponse(const Stream.empty(), 500),
        ),
      );
      when(
        () => httpClient.send(any()),
      ).thenAnswer((_) => neverResolves.future);

      await pumpProgress(tester);
      // Advance past the client's request timeout (30s) without a real
      // 30-second wait.
      await tester.pump(const Duration(seconds: 31));
      await tester.pump();

      expect(
        find.textContaining('taking longer than expected'),
        findsOneWidget,
      );
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Back'), findsOneWidget);
      // Failure fires the ladder's data-commit weight — Flutter has
      // no notification-style haptic, so this plus the message above stand
      // in for one.
      expect(harness.hapticCalls, contains(HapticWeight.medium));

      // Recoverable: "Back" pops out of the flow rather than being stuck.
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.byType(ScanProgressScreen), findsNothing);
    });

    testWidgets('success lands on the review screen carrying category '
        'through', (WidgetTester tester) async {
      when(() => httpClient.send(any())).thenAnswer((_) async {
        final body = jsonEncode(<String, dynamic>{
          'items': <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'Milk',
              'quantity': 2,
              'unit': 'l',
              'confidence': 0.95,
              'category': 'dairy',
              'food_group': 'dairy',
              'size_estimated': true,
            },
          ],
        });
        return http.StreamedResponse(
          Stream<List<int>>.value(utf8.encode(body)),
          200,
          headers: const {'content-type': 'application/json'},
        );
      });

      await pumpProgress(tester);
      await tester.pumpAndSettle();

      expect(find.text('Estimated size'), findsOneWidget);
      expect(find.byType(ReviewScreen), findsOneWidget);
      final widget = tester.widget<ReviewScreen>(find.byType(ReviewScreen));
      expect(widget.args.fromReceipt, isTrue);
      expect(widget.args.destination, ReviewDestination.pantry);
      expect(widget.args.items.single.name, 'Milk');
      expect(widget.args.items.single.groupId, 'dairy');
      // Success also fires the ladder's data-commit weight, routed
      // through `hapticsProvider` rather than `HapticFeedback`
      // directly.
      expect(harness.hapticCalls, contains(HapticWeight.medium));
    });

    testWidgets('popping during an in-flight scan neither throws nor '
        'navigates', (WidgetTester tester) async {
      final completer = Completer<http.StreamedResponse>();
      when(() => httpClient.send(any())).thenAnswer((_) => completer.future);

      await pumpProgress(tester);
      // The scan really is in flight, so the pop below races a live request.
      verify(() => httpClient.send(any())).called(1);
      harness.router.pop();
      await tester.pumpAndSettle();
      expect(find.byType(ScanProgressScreen), findsNothing);

      completer.complete(
        http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'items': []}))),
          200,
          headers: const {'content-type': 'application/json'},
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(ReviewScreen), findsNothing);
    });

    testWidgets('a failed scan from Shop offers one tap to the review '
        'pre-filled with the checked Shopping items', (
      WidgetTester tester,
    ) async {
      when(() => httpClient.send(any())).thenAnswer(
        (_) async =>
            http.StreamedResponse(const Stream<List<int>>.empty(), 500),
      );
      final shopping = harness.container.read(shoppingRepositoryProvider);
      final int milkId = await shopping.addManualItem(
        userId: 'test-user',
        name: 'Milk',
        quantity: 2,
        unit: 'l',
      );
      await shopping.addManualItem(userId: 'test-user', name: 'Bananas');
      await shopping.toggleRows(
        ids: [milkId],
        userId: 'test-user',
        checked: true,
      );
      await harness.pumpAt(tester, AppRoutes.shop.path);
      await tester.pumpAndSettle();
      unawaited(
        harness.router.pushNamed(
          AppRoutes.intakeScanProgress.name,
          extra: ScanProgressArgs(
            photoBytes: Uint8List.fromList(<int>[1, 2, 3]),
            returnToShop: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Add checked items instead'));
      await tester.pumpAndSettle();

      expect(find.text('Review items'), findsOneWidget);
      expect(find.widgetWithText(TextField, 'Milk'), findsOneWidget);
      expect(find.widgetWithText(TextField, '2'), findsOneWidget);
      expect(find.widgetWithText(TextField, 'Bananas'), findsNothing);
    });

    testWidgets('a failed scan with nothing checked offers no checked-items '
        'action', (WidgetTester tester) async {
      when(() => httpClient.send(any())).thenAnswer(
        (_) async =>
            http.StreamedResponse(const Stream<List<int>>.empty(), 500),
      );

      await pumpProgress(tester, returnToShop: true);
      await tester.pumpAndSettle();

      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Add checked items instead'), findsNothing);
    });
  });
}
