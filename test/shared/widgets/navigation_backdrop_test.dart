import 'dart:ui' as ui;

import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  testWidgets('Android headers share Home blur and surface without a divider', (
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
    final blur = tester.widget<BackdropFilter>(
      find.descendant(of: backdrop, matching: find.byType(BackdropFilter)),
    );
    expect(blur.enabled, isTrue);
    expect(blur.filter, ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20));
    final tint = tester.widget<ColoredBox>(
      find.descendant(of: backdrop, matching: find.byType(ColoredBox)),
    );
    expect(
      tint.color,
      AppTheme.light().colorScheme.surface.withValues(alpha: 0.45),
    );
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

class _Counter extends StatefulWidget {
  const _Counter();

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  var _count = 0;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: () => setState(() => _count++),
    child: Text('$_count'),
  );
}
