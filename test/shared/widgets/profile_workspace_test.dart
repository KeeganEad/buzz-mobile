import 'package:buzz/shared/widgets/profile_workspace.dart';
import 'dart:async';
import 'package:buzz/shared/widgets/profile_sheet_bottom_inset.dart';
import 'package:buzz/features/profile/profile_sheet_layout.dart';
import 'package:buzz/shared/shortcuts/keyboard_shortcuts.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/widgets/native_profile_sheet.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/widgets/modal_presentation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('leaving a minimized Huddle restores bottom profile taps', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method != 'dismiss',
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    final inset = ValueNotifier(80.0);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.reset();
      inset.dispose();
    });
    var taps = 0;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => ValueListenableBuilder<double>(
            valueListenable: inset,
            child: ProfileWorkspace(child: child!),
            builder: (_, height, app) => Padding(
              padding: EdgeInsets.only(bottom: height),
              child: ProfileSheetBottomInset(height: height, child: app!),
            ),
          ),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showNativeProfileSheet<void>(
                context: context,
                centered: true,
                initiallyExpanded: true,
                fallback: () async {},
                builder: (profile) => Align(
                  alignment: Alignment.bottomCenter,
                  child: TextButton(
                    onPressed: () {
                      taps++;
                      Navigator.of(profile).pop();
                    },
                    child: const Text('Copy key'),
                  ),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(540, 621);
    await tester.pumpAndSettle();
    inset.value = 0;
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('Copy key')).dy, greaterThan(589));
    await tester.tap(find.text('Copy key'));
    await tester.pumpAndSettle();
    expect(taps, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'centered profile menus use live bounds and return the profile result',
    (tester) async {
      const channel = MethodChannel('buzz/profile_sheet');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method != 'dismiss',
      );
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(669, 951);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        tester.view.reset();
      });
      var builds = 0;
      String? result;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            builder: (_, child) => ProfileWorkspace(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Builder(
                    builder: (context) {
                      ProfileWorkspace.windowSizeOf(context);
                      builds++;
                      return const SizedBox();
                    },
                  ),
                  child!,
                ],
              ),
            ),
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showNativeProfileSheet<String>(
                    context: context,
                    centered: true,
                    initiallyExpanded: true,
                    fallback: () async => null,
                    builder: (profile) => Column(
                      children: [
                        TextButton(
                          onPressed: () => showBuzzModalBottomSheet<void>(
                            context: profile,
                            title: 'Link',
                            isScrollControlled: true,
                            builder: (_) => const Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [Text('Copy'), Text('Share')],
                            ),
                          ),
                          child: const Text('Actions'),
                        ),
                        TextButton(
                          onPressed: () => Navigator.of(profile).pop('done'),
                          child: const Text('Finish'),
                        ),
                      ],
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      final initial = builds;
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(540, 621);
      tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
        right: 76,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Actions'));
      await tester.pumpAndSettle();
      final close = find.byKey(const ValueKey('buzz-sheet-ios-glass-close'));
      for (final control in [find.text('Copy'), find.text('Share'), close]) {
        expect(control.hitTestable(), findsOneWidget);
        expect(tester.getRect(control).bottom, lessThanOrEqualTo(621));
        expect(tester.getRect(control).right, lessThanOrEqualTo(540));
      }
      expect(tester.getRect(close).right, lessThanOrEqualTo(540 - 76));
      tester.widget<IosGlassNavigationButton>(close).onPressed!();
      await tester.pumpAndSettle();
      expect(find.text('Share'), findsNothing);
      expect(builds, initial);
      tester.view.physicalSize = const Size(669, 951);
      tester.view.padding = tester.view.viewPadding = const FakeViewPadding();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();
      expect(result, 'done');
      expect(builds, initial);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final swipe in [true, false]) {
    testWidgets(
      'centered profile holds workspace geometry through dismissal (swipe: $swipe)',
      (tester) async {
        const window = Size(951, 669);
        const sheet = Size(540, 621);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = window;
        tester.view.viewPadding = const FakeViewPadding(left: 76);
        const channel = MethodChannel('buzz/profile_sheet');
        final messenger = tester.binding.defaultBinaryMessenger;
        final photo = ValueNotifier(false);
        addTearDown(photo.dispose);
        final restored = Completer<bool>();
        final sizes = <Size>[];
        const cover = Size(466, 678);
        Size? revealed;
        late int id;
        messenger.setMockMethodCallHandler(channel, (call) async {
          id = (call.arguments as Map)['id'] as int;
          if (call.method == 'dismiss') return restored.future;
          if (call.method == 'reveal') revealed = sizes.last;
          return true;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(channel, null);
          tester.view.reset();
        });
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              builder: (_, child) => ProfileWorkspace(child: child!),
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => LayoutBuilder(
                        builder: (context, box) {
                          sizes.addAll([
                            box.biggest,
                            MediaQuery.sizeOf(context),
                          ]);
                          if (box.biggest == window) {
                            expect(
                              ProfileWorkspace.windowSizeOf(context),
                              window,
                            );
                            expect(MediaQuery.viewPaddingOf(context).left, 76);
                          }
                          return AppKeyboardShortcuts(
                            enabled: usesConversationPanes(context),
                            actionFor: (_) => null,
                            onBackWhenCovered: () {
                              unawaited(Navigator.of(context).maybePop());
                              return true;
                            },
                            child: TextButton(
                              onPressed: () => showNativeProfileSheet<void>(
                                context: context,
                                centered: true,
                                builder: (_) => ValueListenableBuilder<bool>(
                                  valueListenable: photo,
                                  builder: (_, open, _) => ProfileSheetLayout(
                                    hero: const Text('Sheet'),
                                    body: const SizedBox(height: 200),
                                    photoOpen: open,
                                    enlargedPhoto: const Text('Photo'),
                                    onPhotoBack: () => photo.value = false,
                                  ),
                                ),
                                fallback: () async {},
                              ),
                              child: const Text('Open'),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  child: const Text('Search'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Search'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        tester.view.physicalSize = sheet;
        tester.view.viewPadding = const FakeViewPadding();
        await tester.pumpAndSettle();
        expect(MediaQuery.sizeOf(tester.element(find.text('Sheet'))), sheet);
        if (swipe) {
          await messenger.handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('dismissed', {'id': id}),
            ),
            (_) {},
          );
        } else {
          Future<void> back() async {
            await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
            await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
            await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
            await tester.pumpAndSettle();
          }

          photo.value = true;
          await tester.pumpAndSettle();
          expect(find.text('Photo'), findsOneWidget);
          await back();
          expect(photo.value, isFalse);
          expect(find.text('Photo'), findsNothing);
          expect(find.text('Sheet'), findsOneWidget);
          await back();
        }
        await tester.pumpAndSettle();
        expect(find.text('Sheet'), findsNothing);
        expect(tester.getSize(find.byType(TextButton)), window);
        expect(sizes, everyElement(window));
        tester.view.physicalSize = swipe ? window : cover;
        tester.view.viewPadding = const FakeViewPadding(left: 76);
        restored.complete(true);
        for (var frame = 0; frame < 5 && revealed == null; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(revealed, swipe ? window : cover);
        tester.view.physicalSize = const Size(960, 700);
        await tester.pumpAndSettle();
        expect(sizes.last, const Size(960, 700));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }
}
