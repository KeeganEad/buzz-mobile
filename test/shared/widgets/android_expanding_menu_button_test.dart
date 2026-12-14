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
