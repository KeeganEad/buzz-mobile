import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  testWidgets(
    'Messages keeps its profile control mounted as the scroll fade turns on and off',
    (tester) async {
      Future<void> showHeader(bool active) => tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: NavigationBackdrop(
            fade: true,
            active: active,
            child: const Icon(Icons.person),
          ),
        ),
      );
      await showHeader(false);
      final profile = tester.element(find.byIcon(Icons.person));
      for (final active in [true, false]) {
        await showHeader(active);
        expect(tester.element(find.byIcon(Icons.person)), same(profile));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('Android headers use a solid surface without blur or divider', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: const Stack(
          children: [
            FrostedAppBar(title: Text('Settings'), alwaysFrosted: true),
          ],
        ),
      ),
    );
    final backdrop = find.byType(NavigationBackdrop);
    expect(find.byType(BackdropFilter), findsNothing);
    final tint = tester.widget<ColoredBox>(
      find.descendant(of: backdrop, matching: find.byType(ColoredBox)),
    );
    expect(tint.color, AppTheme.light().colorScheme.surface);
    expect(find.byType(UiKitView), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'custom iOS header keeps controls over a decorative native edge',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var taps = 0;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Stack(
              children: [
                FrostedAppBar(
                  useNativeNavigation: false,
                  automaticallyImplyLeading: false,
                  alwaysFrosted: true,
                  title: const Text('Messages'),
                  actions: [
                    TextButton(
                      onPressed: () => taps++,
                      child: const Text('Search'),
                    ),
                  ],
                  bottomHeight: 40,
                  bottom: const Text('Filters'),
                ),
              ],
            ),
          ),
        ),
      );
      final native = find.byType(UiKitView);
      final view = tester.widget<UiKitView>(native);
      expect(view.creationParams, containsPair('backdropOnly', true));
      expect(view.creationParams, containsPair('alwaysFrosted', true));
      expect(
        find.ancestor(of: native, matching: find.byType(ExcludeSemantics)),
        findsWidgets,
      );
      expect(
        find.ancestor(of: native, matching: find.byType(IgnorePointer)),
        findsWidgets,
      );
      expect(find.text('Messages'), findsOneWidget);
      expect(find.text('Filters'), findsOneWidget);
      await tester.tap(find.text('Search'));
      expect(taps, 1);
      expect(find.byType(BackdropFilter), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
