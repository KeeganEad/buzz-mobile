import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/frosted_scaffold.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  testWidgets(
    'reduced motion keeps both pages still and announces the destination',
    (tester) async {
      final dispatcher = tester.platformDispatcher;
      addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
      final navigator = GlobalKey<NavigatorState>();
      const home = ValueKey('home');
      const detail = ValueKey('detail');
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            navigatorKey: navigator,
            theme: AppTheme.light(),
            home: const Scaffold(key: home),
          ),
        ),
      );
      final apple =
          Theme.of(tester.element(find.byKey(home))).platform ==
          TargetPlatform.iOS;
      dispatcher.accessibilityFeaturesTestValue = apple
          ? const FakeAccessibilityFeatures(reduceMotion: true)
          : const FakeAccessibilityFeatures(disableAnimations: true);
      await tester.pump();
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => FrostedScaffold(
            appBar: FrostedAppBar(
              useNativeNavigation: false,
              title: apple ? const Text('Settings') : null,
              nativeTitle: 'Settings',
            ),
            body: const SizedBox.expand(key: detail),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 8));
      expect(tester.getTopLeft(find.byKey(detail)).dx, 0);
      expect(tester.getTopLeft(find.byKey(home)).dx, 0);
      await tester.pumpAndSettle();
      final title = tester.getSemantics(find.bySemanticsLabel('Settings'));
      expect(title.headingLevel, 1);
      expect(title.flagsCollection.namesRoute, isTrue);
      if (apple) {
        await tester.flingFrom(
          const Offset(1, 300),
          const Offset(700, 0),
          1500,
        );
      } else {
        await tester.binding.handlePopRoute();
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 8));
      expect(tester.getTopLeft(find.byKey(home)).dx, 0);
      await tester.pumpAndSettle();
      expect(find.byKey(home), findsOneWidget);
      expect(find.byKey(detail), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  for (final action in [
    'normal cancel',
    'cancel',
    'cancel at edge',
    'commit',
  ]) {
    testWidgets(
      action == 'normal cancel'
          ? 'cancelling predictive Back leaves a fully covered page alone'
          : 'taps work and the next swipe stays still after predictive Back ($action)',
      (tester) async {
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        var rootBuilds = 0;
        String? tapped;
        Widget page(String name) => Scaffold(
          body: TextButton(onPressed: () => tapped = name, child: Text(name)),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(),
            home: StatefulBuilder(
              builder: (_, setState) {
                rootBuilds++;
                return page('Root');
              },
            ),
          ),
        );
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        navigator.push(MaterialPageRoute<void>(builder: (_) => page('Home')));
        await tester.pumpAndSettle();
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => page('Settings')),
        );
        await tester.pumpAndSettle();

        Future<void> back(String method, [double? progress]) async {
          final call = MethodCall(
            method,
            progress == null
                ? null
                : {
                    'touchOffset': [100.0, 300.0],
                    'progress': progress,
                    'swipeEdge': 0,
                  },
          );
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            'flutter/backgesture',
            const StandardMethodCodec().encodeMethodCall(call),
            (_) {},
          );
          await tester.pump();
        }

        await back('startBackGesture', 0);
        await back('updateBackGestureProgress', 0.35);
        expect(navigator.userGestureInProgress, isTrue);
        if (action == 'normal cancel') {
          final beforeCancel = rootBuilds;
          await back('cancelBackGesture');
          await tester.pumpAndSettle();
          expect(rootBuilds, beforeCancel);
          return;
        }
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        await tester.pump();
        if (action == 'cancel at edge') {
          await back('updateBackGestureProgress', 0);
        }
        final commit = action == 'commit';
        await back(commit ? 'commitBackGesture' : 'cancelBackGesture');
        await tester.pumpAndSettle();
        expect(navigator.userGestureInProgress, isFalse);
        final visible = commit ? 'Home' : 'Settings';
        await tester.tap(find.text(visible));
        expect(tapped, visible);
        await tester.pumpAndSettle();

        final before = tester.getRect(find.text(visible));
        await back('startBackGesture', 0);
        await back('updateBackGestureProgress', 0.5);
        expect(tester.getRect(find.text(visible)), before);
        await back('cancelBackGesture');
        await tester.pumpAndSettle();
        tapped = null;
        await tester.tap(find.text(visible));
        expect(tapped, visible);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}
