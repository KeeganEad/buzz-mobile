import 'dart:async';

import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/android_expanding_menu_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _app({required bool reducedMotion}) => MaterialApp(
  theme: AppTheme.light(),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: reducedMotion),
    child: child!,
  ),
  home: MenuSnapshotBoundary(
    child: Scaffold(
      body: Center(
        child: AndroidExpandingMenuButton(
          blurBackground: true,
          actions: [(label: 'New channel', symbol: 'plus', onPressed: () {})],
        ),
      ),
    ),
  ),
);

RawImage? _snapshot(WidgetTester tester) => tester
    .widgetList<RawImage>(find.byType(RawImage))
    .where((image) => image.image != null)
    .firstOrNull;

void main() {
  for (final reduced in [true, false]) {
    for (final exit in ['outside', 'close', 'action']) {
      testWidgets(
        'FAB remains painted through $exit dismissal (reduced: $reduced)',
        (tester) async {
          var calls = 0;
          const key = ValueKey('compose-trigger');
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.light(),
              home: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(disableAnimations: reduced),
                  child: Scaffold(
                    body: Center(
                      child: AndroidExpandingMenuButton(
                        key: key,
                        floating: true,
                        fabMenu: true,
                        width: 56,
                        height: 56,
                        trigger: const Icon(Icons.add),
                        actions: [
                          (
                            label: 'New chat',
                            symbol: 'message.circle',
                            onPressed: () {
                              calls++;
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.byKey(key));
          await tester.pumpAndSettle();
          final close = find.byKey(const ValueKey('fab-menu-close'));
          expect(close, findsOneWidget);
          if (exit == 'outside') {
            await tester.tapAt(const Offset(5, 5));
          } else {
            await tester.tap(exit == 'close' ? close : find.text('New chat'));
          }
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            final opacity = tester.widget<Opacity>(
              find
                  .descendant(
                    of: find.byKey(key),
                    matching: find.byType(Opacity),
                  )
                  .first,
            );
            expect(
              close.evaluate().isNotEmpty || opacity.opacity == 1,
              isTrue,
              reason: 'FAB missing at frame $i',
            );
          }
          await tester.pumpAndSettle();
          expect(close, findsNothing);
          expect(calls, exit == 'action' ? 1 : 0);
        },
      );
    }
  }

  for (final reducedMotion in [false, true]) {
    testWidgets('New hands off to its blurred menu without a blank frame '
        '(reduced motion: $reducedMotion)', (tester) async {
      await tester.pumpWidget(_app(reducedMotion: reducedMotion));
      await tester.tap(find.text('New'));
      await tester.pump();

      // The frame that hides New must already contain the menu.
      expect(find.text('New channel'), findsOneWidget);

      await tester.pumpAndSettle();
      expect(_snapshot(tester), isNotNull);

      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.text('New channel'), findsNothing);
      expect(_snapshot(tester), isNull);
    });
  }

  testWidgets('the menu opens over the whole app from a nested navigator', (
    tester,
  ) async {
    final inner = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Navigator(
          key: inner,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: Center(
                child: AndroidExpandingMenuButton(
                  actions: [
                    (label: 'New channel', symbol: 'plus', onPressed: () {}),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    expect(find.text('New channel'), findsOneWidget);
    expect(inner.currentState!.canPop(), isFalse);
  });

  testWidgets('the menu closes when the button that opened it goes away', (
    tester,
  ) async {
    final showButton = ValueNotifier(true);
    addTearDown(showButton.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Center(
            child: ValueListenableBuilder<bool>(
              valueListenable: showButton,
              builder: (_, show, _) => show
                  ? AndroidExpandingMenuButton(
                      actions: [
                        (label: 'Old item', symbol: 'plus', onPressed: () {}),
                      ],
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    expect(find.text('Old item'), findsOneWidget);

    // As when a community switch rebuilds the page under an open menu.
    showButton.value = false;
    await tester.pumpAndSettle();
    expect(find.text('Old item'), findsNothing);
  });

  testWidgets('a dialog opened over the menu stays when the button goes away', (
    tester,
  ) async {
    final showButton = ValueNotifier(true);
    addTearDown(showButton.dispose);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: AppTheme.light(),
        home: Scaffold(
          body: Center(
            child: ValueListenableBuilder<bool>(
              valueListenable: showButton,
              builder: (_, show, _) => show
                  ? AndroidExpandingMenuButton(
                      actions: [
                        (label: 'Old item', symbol: 'plus', onPressed: () {}),
                      ],
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    unawaited(
      showDialog<void>(
        context: navigator.currentContext!,
        builder: (_) => const AlertDialog(content: Text('Newer dialog')),
      ),
    );
    await tester.pumpAndSettle();

    showButton.value = false;
    await tester.pumpAndSettle();
    expect(find.text('Old item'), findsNothing);
    expect(find.text('Newer dialog'), findsOneWidget);
  });
}
