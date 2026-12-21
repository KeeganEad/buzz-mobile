import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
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

  testWidgets(
    'an iOS edge covered by a route stays alive, and so does its content',
    (tester) async {
      final created = <int>[];
      final disposed = <int>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['id'] as int;
          created.add(id);
          final channel = MethodChannel('buzz/ios_navigation_bar/$id');
          messenger.setMockMethodCallHandler(channel, (_) async => null);
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        } else if (call.method == 'dispose') {
          disposed.add(call.arguments as int);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      final suppressed = ValueNotifier(true);
      addTearDown(suppressed.dispose);
      Widget backdrop() => ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light(),
          home: ValueListenableBuilder(
            valueListenable: suppressed,
            builder: (_, value, _) => NavigationBackdrop(
              prefersSoftTopEdge: true,
              suppressNativeView: value,
              child: const SizedBox(height: 100, child: _Counter()),
            ),
          ),
        ),
      );
      await tester.pumpWidget(backdrop());
      // Suppressed from the start, it draws its edge in Flutter.
      expect(created, isEmpty);
      await tester.tap(find.byType(_Counter));
      await tester.pump();
      suppressed.value = false;
      await tester.pump();
      expect(created, hasLength(1));
      // A covering route suppresses the edge, then lifts.
      suppressed.value = true;
      await tester.pump();
      expect(find.byType(UiKitView), findsNothing);
      expect(find.byType(UiKitView, skipOffstage: false), findsOneWidget);
      suppressed.value = false;
      await tester.pump();
      expect(created, hasLength(1));
      expect(disposed, isEmpty);
      expect(find.text('1'), findsOneWidget, reason: 'the content kept state');
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}

class _Counter extends HookWidget {
  const _Counter();

  @override
  Widget build(BuildContext context) {
    final count = useState(0);
    return GestureDetector(
      onTap: () => count.value++,
      child: Text('${count.value}'),
    );
  }
}
