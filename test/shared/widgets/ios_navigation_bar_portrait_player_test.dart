import 'dart:io';

import 'package:buzz/shared/widgets/dm_header_portrait.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz/shared/widgets/preset_clip_cache.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _clips =
    'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z';

IosNavigationAction _agent(int n, {String initial = 'A'}) =>
    IosNavigationAction(
      label: 'Agent $n',
      avatarInitial: initial,
      avatarIsAgent: true,
      imageUrl: '$_clips/poster/gloopies/gloopies-$n.png',
    );

/// Counts clip lookups and always misses, so every player streams.
class _CountingClips implements PresetClipCache {
  final lookups = <String>[];

  @override
  Future<File?> file(Uri url) async {
    lookups.add(url.path);
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('an inline agent portrait starts its clip once, at its slot', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final messenger = tester.binding.defaultBinaryMessenger;
    const platformViews = MethodChannel('flutter/platform_views');
    final videoCreates = <String>[];
    messenger.setMockMethodCallHandler(platformViews, (call) async {
      final arguments = call.arguments;
      if (call.method == 'create' &&
          arguments is Map &&
          arguments['viewType'] == 'buzz/avatar-video') {
        final params =
            const StandardMessageCodec().decodeMessage(
                  ByteData.sublistView(arguments['params'] as Uint8List),
                )
                as Map;
        videoCreates.add(Uri.parse(params['url'] as String).path);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(platformViews, null));
    const channel = MethodChannel('${IosNavigationBar.viewType}/848');
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final clips = _CountingClips();
    var cover = true;
    var insets = const EdgeInsets.only(right: 80);
    var chat = _agent(13);
    var settingsOpened = 0;
    late StateSetter setBar;
    Widget app() => ProviderScope(
      overrides: [presetClipCacheProvider.overrideWithValue(clips)],
      child: MaterialApp(
        builder: (context, child) => IosNavigationMetricsHost(child: child!),
        home: MediaQuery(
          data: const MediaQueryData(viewPadding: EdgeInsets.only(top: 24)),
          child: StatefulBuilder(
            builder: (context, setState) {
              setBar = setState;
              return SizedBox(
                width: 466,
                height: 128,
                child: IosNavigationBar(
                  title: chat.label,
                  subtitle: '',
                  coverPortrait: cover,
                  titleInsets: insets,
                  onTitlePressed: () => settingsOpened++,
                  titleAvatars: [chat],
                ),
              );
            },
          ),
        ),
      ),
    );
    final bar = find.byWidgetPredicate(
      (widget) =>
          widget is UiKitView && widget.viewType == IosNavigationBar.viewType,
    );
    final video = find.byWidgetPredicate(
      (widget) => widget is UiKitView && widget.viewType == 'buzz/avatar-video',
      skipOffstage: false,
    );
    final portrait = find.byType(DmHeaderPortrait, skipOffstage: false);
    final avatar = find.byKey(
      const ValueKey('navigation-header-avatar-settings'),
    );
    int layout() =>
        (tester.widget<UiKitView>(bar).creationParams! as Map)['portraitLayout']
            as int;
    Future<void> slot(double left, int layout) async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          MethodCall('portraitSlot', [left, 14, 40, 40, layout]),
        ),
        (_) {},
      );
      await tester.pump();
      await tester.pump();
    }

    const first = '/avatars/20260925T154625166Z/hevc/gloopies/gloopies-13.mp4';
    const second = '/avatars/20260925T154625166Z/hevc/gloopies/gloopies-7.mp4';

    // A cover header replaced before UIKit places its portrait looks up and
    // creates nothing.
    await tester.pumpWidget(app());
    tester.widget<UiKitView>(bar).onPlatformViewCreated!(848);
    await tester.pump();
    await tester.pump();
    expect(portrait, findsNothing);
    await tester.pumpWidget(const SizedBox());
    expect(clips.lookups, isEmpty);
    expect(videoCreates, isEmpty);

    // A fresh cover header starts its clip when the slot arrives.
    await tester.pumpWidget(app());
    tester.widget<UiKitView>(bar).onPlatformViewCreated!(848);
    await tester.pump();
    expect(portrait, findsNothing);
    await slot(18, layout());
    expect(clips.lookups, [first]);
    expect(videoCreates, [first]);
    expect(tester.getCenter(avatar).dx, 38);
    final player = tester.element(video);
    void expectSamePlayer() {
      expect(video, findsOneWidget);
      expect(tester.element(video), same(player));
      expect(clips.lookups, [first]);
      expect(videoCreates, [first]);
    }

    // Unfold: the portrait moves above the title with the same player.
    setBar(() => cover = false);
    await tester.pump();
    expectSamePlayer();
    await tester.tap(avatar);
    expect(settingsOpened, 1);

    // Fold: the placed portrait stays mounted, hidden, until its slot.
    setBar(() => cover = true);
    await tester.pump();
    expectSamePlayer();
    expect(avatar, findsNothing);
    await tester.tap(find.byType(IosNavigationBar), warnIfMissed: false);
    expect(settingsOpened, 1);
    await slot(18, layout());
    expectSamePlayer();
    expect(tester.getCenter(avatar).dx, 38);
    await tester.tap(avatar);
    expect(settingsOpened, 2);

    // Rail flip: a slot for the old rail side is stale.
    final railRight = layout();
    setBar(() => insets = const EdgeInsets.only(left: 80));
    await tester.pump();
    await slot(18, railRight);
    expectSamePlayer();
    expect(avatar, findsNothing);
    await slot(98, layout());
    expectSamePlayer();
    expect(tester.getCenter(avatar).dx, 118);
    await tester.tap(avatar);
    expect(settingsOpened, 3);

    // A profile update while the slot is pending, then another chat and back,
    // keep the placed portrait and start no clip.
    setBar(() {
      chat = _agent(13, initial: 'B');
      insets = const EdgeInsets.only(right: 80);
    });
    await tester.pump();
    await tester.pump();
    expectSamePlayer();
    expect(avatar, findsNothing);
    setBar(() => chat = _agent(7));
    await tester.pump();
    await tester.pump();
    expectSamePlayer();
    setBar(() => chat = _agent(13, initial: 'B'));
    await tester.pump();
    await tester.pump();
    expectSamePlayer();
    await slot(18, layout());
    expectSamePlayer();
    expect(tester.getCenter(avatar).dx, 38);
    expect(
      tester.widget<DmHeaderPortrait>(find.byType(DmHeaderPortrait)).initial,
      'B',
    );
    await tester.tap(avatar);
    expect(settingsOpened, 4);

    // The bar reused for another chat keeps the old portrait hidden while the
    // slot is pending, and the new chat's clip starts at its own slot.
    setBar(() {
      chat = _agent(7);
      insets = const EdgeInsets.only(left: 80);
    });
    await tester.pump();
    await tester.pump();
    expectSamePlayer();
    expect(avatar, findsNothing);
    await slot(98, layout());
    expect(clips.lookups, [first, second]);
    expect(videoCreates, [first, second]);
    expect(video, findsOneWidget);
    expect(tester.getCenter(avatar).dx, 118);

    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });
}
