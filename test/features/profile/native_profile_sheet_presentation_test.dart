import 'dart:async';
import 'package:buzz/features/profile/profile_sheet_layout.dart';
import 'package:buzz/shared/widgets/native_profile_sheet.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  for (final lateStatus in [true, false]) {
    testWidgets(
      'a late ${lateStatus ? "status" : "photo"} disables stale avatar return',
      (tester) async {
        const channel = MethodChannel('buzz/profile_sheet');
        final messenger = tester.binding.defaultBinaryMessenger;
        final invalidated = <int>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'invalidateAvatarReturn') {
            invalidated.add(call.arguments['id'] as int);
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final flight = ProfileAvatarFlight(42, null);
        final offset = ValueNotifier(0.0);
        addTearDown(flight.dispose);
        addTearDown(offset.dispose);
        Widget sheet(bool loaded) => ProviderScope(
          child: MaterialApp(
            home: NativeProfileSheet(
              id: 42,
              expanded: true,
              offset: offset,
              avatarFlight: flight,
              child: ProfileSheetLayout(
                hero: SizedBox.square(key: flight.portraitKey, dimension: 80),
                body: const SizedBox(height: 1000),
                status: loaded && lateStatus
                    ? const Text('Out for lunch')
                    : null,
                avatarUrl: loaded && !lateStatus
                    ? 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII='
                    : null,
              ),
            ),
          ),
        );
        await tester.pumpWidget(sheet(false));
        await tester.pumpAndSettle();
        expect(flight.begin(), isNotNull);
        await tester.pumpWidget(sheet(false));
        expect(invalidated, isEmpty);
        await tester.pumpWidget(sheet(true));
        await tester.pumpAndSettle();
        expect(invalidated, [42]);
      },
    );
  }

  testWidgets(
    'queued chat cannot present the profile or reveal a rejected sheet',
    (tester) async {
      const channel = MethodChannel('buzz/profile_sheet');
      final calls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      late int id;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      Future<void> display(int session, {bool restoring = false}) async {
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('frame', {'id': session, 'restoring': restoring}),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      messenger.setMockMethodCallHandler(channel, (call) async {
        id = call.arguments['id'] as int;
        calls.add(call.method);
        if (call.method == 'prepare') return 'buzz/profile_frame';
        return call.method != 'present';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showNativeProfileSheet<void>(
                context: context,
                fallback: () async {
                  calls.add('fallback');
                },
                builder: (_) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    calls.add('profile frame');
                  });
                  return const Text('Native profile');
                },
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      // Submitting the profile and displaying an earlier frame are insufficient.
      await display(id - 1);
      expect(calls, ['prepare', 'profile frame']);
      expect(tester.widget<UiKitView>(find.byType(UiKitView)).creationParams, {
        'id': id,
        'restoring': false,
      });
      await display(id);
      expect(calls, ['prepare', 'profile frame', 'present', 'dismiss']);
      expect(tester.widget<UiKitView>(find.byType(UiKitView)).creationParams, {
        'id': id,
        'restoring': true,
      });
      await display(id, restoring: true);
      expect(calls, [
        'prepare',
        'profile frame',
        'present',
        'dismiss',
        'reveal',
        'fallback',
      ]);
      expect(find.text('Native profile'), findsNothing);
      expect(find.text('Open').hitTestable(), findsOneWidget);

      // A missing display callback falls back without presenting stale pixels.
      calls.clear();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await display(id, restoring: true);
      expect(calls, [
        'prepare',
        'profile frame',
        'dismiss',
        'reveal',
        'fallback',
      ]);

      // Navigation during the wait must neither present nor open the fallback.
      calls.clear();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final restored = dismissNativeProfilesForNavigation();
      await tester.pumpAndSettle();
      await display(id);
      expect(calls, ['prepare', 'profile frame', 'dismiss']);
      await display(id, restoring: true);
      await restored;
      expect(calls, ['prepare', 'profile frame', 'dismiss', 'reveal']);
    },
  );

  testWidgets('the marker is built in the same frame as the profile', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'prepare') return 'buzz/profile_frame';
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showNativeProfileSheet<void>(
              context: context,
              fallback: () async {},
              builder: (_) => const Text('Native profile'),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    int? markerFrame;
    int? profileFrame;
    for (var frame = 0; frame < 10; frame++) {
      await tester.pump();
      if (markerFrame == null && find.byType(UiKitView).evaluate().isNotEmpty) {
        markerFrame = frame;
      }
      if (profileFrame == null &&
          find.text('Native profile').evaluate().isNotEmpty) {
        profileFrame = frame;
      }
    }
    // Without native frame callbacks, both the open and restore waits time out.
    for (var i = 0; i < 2; i++) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
    }
    expect(profileFrame, isNotNull);
    expect(markerFrame, profileFrame);
  });

  for (final frameBeforePause in [false, true]) {
    testWidgets('a pause before the first profile frame keeps the native sheet '
        '(frame requested before the pause: $frameBeforePause)', (
      tester,
    ) async {
      const channel = MethodChannel('buzz/profile_sheet');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <String>[];
      late int id;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'prepare') {
          id = call.arguments['id'] as int;
          // A frame requested before the pause still draws while paused.
          if (frameBeforePause) tester.binding.scheduleFrame();
          // The app backgrounds after native preparation, before Flutter
          // produces the pushed frame.
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          return 'buzz/profile_frame';
        }
        return true;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      });
      Future<void> display({required bool restoring}) async {
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('frame', {'id': id, 'restoring': restoring}),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showNativeProfileSheet<void>(
                context: context,
                fallback: () async {
                  calls.add('fallback');
                },
                builder: (_) => const Text('Native profile'),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      // The requested frame draws while the app is still paused.
      if (frameBeforePause) await tester.pump();
      await tester.pump(const Duration(milliseconds: 2200));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      await display(restoring: false);
      final opened = [...calls];

      // Close before asserting, so a failure can't leave a live session behind.
      // The timed pump lets a fallen-back session's restore wait time out.
      final restored = dismissNativeProfilesForNavigation();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await restored;
      expect(opened, ['prepare', 'present']);
      expect(calls, ['prepare', 'present', 'dismiss', 'reveal']);
    });
  }

  testWidgets('native scroll range includes the minimized huddle inset', (
    tester,
  ) async {
    const bridge = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(bridge, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
    final offset = ValueNotifier(0.0);
    addTearDown(offset.dispose);
    final native = NativeProfileSheet(
      id: 1,
      expanded: true,
      offset: offset,
      bottomInset: 114,
      child: const SizedBox(),
    );
    await native.setDimensions(320, 1500, true, showGrabber: true);
    expect(calls.single.arguments['height'], 434);
    expect(calls.single.arguments['document'], 1614);
  });

  for (final linked in [false, true]) {
    testWidgets(
      'chat receives taps at native reveal with a profile menu (new conversation: $linked)',
      (tester) async {
        const bridge = MethodChannel('buzz/profile_sheet');
        final messenger = tester.binding.defaultBinaryMessenger;
        final restored = Completer<bool>();
        final calls = <String>[];
        final nav = GlobalKey<NavigatorState>();
        final destination = linked ? 'Linked conversation' : 'Chat';
        var taps = 0;
        int? id;
        messenger.setMockMethodCallHandler(bridge, (call) async {
          calls.add(call.method);
          id = call.arguments['id'] as int;
          if (call.method == 'dismiss') return restored.future;
          if (call.method == 'reveal') {
            expect(find.text('Copy link'), findsNothing);
            expect(find.text(destination).hitTestable(), findsOneWidget);
            expect(find.text('Profile', skipOffstage: false), findsNothing);
            return null;
          }
          return true;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: nav,
            home: Builder(
              builder: (ctx) => TextButton(
                onPressed: () {
                  if (id != null) {
                    taps++;
                    return;
                  }
                  showNativeProfileSheet<void>(
                    context: ctx,
                    builder: (profileContext) => TextButton(
                      onPressed: () => showModalBottomSheet<void>(
                        context: profileContext,
                        builder: (_) => const Text('Copy link'),
                      ),
                      child: const Text('Profile'),
                    ),
                    fallback: () async {},
                  );
                },
                child: const Text('Chat'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Chat'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Profile'));
        await tester.pumpAndSettle();
        expect(find.text('Copy link'), findsOneWidget);
        if (linked) {
          unawaited(
            nav.currentState!.push(
              MaterialPageRoute<void>(
                builder: (_) => TextButton(
                  onPressed: () => taps++,
                  child: Text(destination),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }
        await messenger.handlePlatformMessage(
          bridge.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('dismissed', {'id': id}),
          ),
          (_) {},
        );
        await tester.pump();
        expect(calls, ['prepare', 'present', 'dismiss']);
        restored.complete(true);
        for (var i = 0; i < 5 && calls.last != 'reveal'; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(calls.last, 'reveal');
        await tester.tap(find.text(destination));
        expect(taps, 1);
        expect(find.text('Copy link', skipOffstage: false), findsNothing);
      },
    );
  }
  testWidgets('external navigation waits for a preparing profile to restore', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/profile_sheet');
    final prepared = Completer<bool>();
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      return call.method == 'prepare' ? prepared.future : null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            child: const Text('Open'),
            onPressed: () => showNativeProfileSheet<void>(
              context: context,
              builder: (_) => const Text('Profile'),
              fallback: () async => calls.add('fallback'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    final restored = dismissNativeProfilesForNavigation();
    expect(restored, isNotNull);
    prepared.complete(true);
    await tester.pumpAndSettle();
    await restored;
    expect(calls, ['prepare', 'dismiss']);
    expect(find.text('Profile'), findsNothing);
    expect(dismissNativeProfilesForNavigation(), isNull);
  });

  testWidgets('native profile follows appearance changes while open', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final platform = tester.binding.platformDispatcher;
    platform.platformBrightnessTestValue = Brightness.light;
    addTearDown(platform.clearPlatformBrightnessTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        darkTheme: AppTheme.dark(),
        home: Theme(
          data: AppTheme.light(),
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => showNativeProfileSheet<void>(
                context: context,
                fallback: () async {},
                builder: (context) => Text(Theme.of(context).brightness.name),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('light'), findsOneWidget);
    platform.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(find.text('dark'), findsOneWidget);
    platform.platformBrightnessTestValue = Brightness.light;
    await tester.pumpAndSettle();
    expect(find.text('light'), findsOneWidget);
    Navigator.of(tester.element(find.text('light'))).pop();
    await tester.pumpAndSettle();
  });

  testWidgets('the enlarged portrait opens in the full native sheet', (
    tester,
  ) async {
    const bridge = MethodChannel('buzz/profile_sheet');
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final photoModes = <bool>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(bridge, (
      call,
    ) async {
      if (call.method == 'photo') {
        photoModes.add(call.arguments['open'] as bool);
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        bridge,
        null,
      ),
    );
    final offset = ValueNotifier(0.0);
    final open = ValueNotifier(false);
    addTearDown(offset.dispose);
    addTearDown(open.dispose);
    final source = GlobalKey();
    const target = ValueKey('expanded-image');
    await tester.pumpWidget(
      MaterialApp(
        home: NativeProfileSheet(
          id: 1,
          expanded: false,
          offset: offset,
          child: ValueListenableBuilder<bool>(
            valueListenable: open,
            builder: (context, value, _) => ProfileSheetLayout(
              hero: SizedBox.square(key: source, dimension: 80),
              body: const SizedBox(height: 1000),
              portraitKey: source,
              photoOpen: value,
              enlargedPhoto: const ColoredBox(key: target, color: Colors.blue),
              onPhotoBack: () => open.value = false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final closeCenter = tester.getCenter(find.byTooltip('Close sheet'));
    final panelWidth = tester.getSize(find.byType(ProfileSheetLayout)).width;
    open.value = true;
    await tester.pump();
    expect(
      tester
          .widget<TweenAnimationBuilder<double>>(
            find
                .ancestor(
                  of: find.byKey(target),
                  matching: find.byType(TweenAnimationBuilder<double>),
                )
                .first,
          )
          .duration,
      Duration.zero,
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomRight(find.byKey(target)).dy, greaterThan(340));
    final backCenter = tester.getCenter(find.byType(BackButton));
    expect(backCenter.dy, closeCenter.dy);
    expect(backCenter.dx, panelWidth - closeCenter.dx);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(open.value, isFalse);
    expect(photoModes, [true, false]);
  });

  testWidgets('profile follows native bounce past both scroll limits', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final offset = ValueNotifier(0.0);
    addTearDown(offset.dispose);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light().copyWith(platform: TargetPlatform.iOS),
          home: Scaffold(
            body: NativeProfileSheet(
              id: 1,
              expanded: true,
              offset: offset,
              child: const ProfileSheetLayout(
                hero: Text('Portrait'),
                body: SizedBox(height: 1400),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final scroll = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .controller!;
    final portraitTop = tester.getTopLeft(find.text('Portrait')).dy;
    final backdrop = find.byKey(const ValueKey('profile-artwork-backdrop'));
    final top = tester.getTopLeft(backdrop).dy;
    final bottomAtRest = tester.getBottomLeft(backdrop).dy;
    offset.value = -30;
    await tester.pump();
    expect(tester.getTopLeft(find.text('Portrait')).dy, portraitTop + 30);
    expect(tester.getTopLeft(backdrop).dy, closeTo(top, .001));
    expect(tester.getBottomLeft(backdrop).dy, closeTo(bottomAtRest + 30, .001));
    final bottom = scroll.position.maxScrollExtent;
    offset.value = bottom + 24;
    await tester.pump();
    expect(scroll.offset, bottom + 24);
    offset.value = bottom;
    await tester.pumpAndSettle();
    expect(scroll.offset, bottom);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
