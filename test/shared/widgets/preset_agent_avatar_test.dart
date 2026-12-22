import 'dart:async';
import 'dart:io';

import 'package:buzz/shared/widgets/dm_header_portrait.dart';
import 'package:buzz/shared/widgets/ios_avatar_video.dart';
import 'package:buzz/shared/relay/media_disk_cache.dart';
import 'package:buzz/shared/relay/media_image.dart';
import 'package:buzz/shared/widgets/preset_agent_avatar.dart';
import 'package:buzz/shared/widgets/preset_clip_cache.dart';
import 'package:buzz/shared/widgets/avatar_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _posterA =
    'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z/poster/gloopies/gloopies-13.png';
const _clipA =
    'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z/hevc/gloopies/gloopies-13.mp4';
const _posterB =
    'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z/poster/gloopies/gloopies-2.png';
const _clipB =
    'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z/hevc/gloopies/gloopies-2.mp4';

/// Answers data saver queries with [on]'s current value, as the OS would.
void _answerDataSaver(WidgetTester tester, bool Function() on) {
  const channel = MethodChannel('buzz/data_saver');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (_) async => on());
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

/// A real media cache in a temp directory, a client that serves every clip,
/// and the native avatar views' requests, for iOS journeys.
class _ClipHarness {
  _ClipHarness._(this.tester, this.directory, this.disk);

  static Future<_ClipHarness> start(WidgetTester tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('preset_agent_avatar_test'),
    ))!;
    addTearDown(() => tester.runAsync(() => directory.delete(recursive: true)));
    // The cache's own I/O and timers need the real event loop.
    final disk = (await tester.runAsync(
      () async => MediaDiskCache.open(directory),
    ))!;
    final harness = _ClipHarness._(tester, directory, disk);
    _answerDataSaver(tester, () => harness.dataSaver);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') {
        final args = call.arguments as Map;
        final params =
            const StandardMessageCodec().decodeMessage(
                  ByteData.sublistView(args['params'] as Uint8List),
                )
                as Map;
        harness.urls.add(params['url'] as String);
        final channel = MethodChannel('buzz/avatar-video/${args['id']}');
        harness._channels.add(channel);
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => harness.state,
        );
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      for (final channel in harness._channels) {
        messenger.setMockMethodCallHandler(channel, null);
      }
    });
    return harness;
  }

  final WidgetTester tester;
  final Directory directory;
  final MediaDiskCache disk;

  /// The URL each native avatar view was created with.
  final urls = <String>[];

  /// The state the native views report.
  var state = 'ready';

  /// Whether the OS reports data saver on.
  var dataSaver = false;
  final _channels = <MethodChannel>[];
  final clipRequests = <Uri>[];

  late final client = MockClient((request) async {
    if (request.url.path.endsWith('.mp4')) clipRequests.add(request.url);
    return http.Response.bytes(
      List.filled(1024, 7),
      200,
      headers: {'content-type': 'video/mp4'},
    );
  });

  Widget avatar(String poster, {bool cache = true, bool hidden = false}) =>
      ProviderScope(
        overrides: [
          mediaDiskCacheProvider.overrideWithValue(cache ? disk : null),
          mediaHttpClientProvider.overrideWithValue(client),
        ],
        child: MaterialApp(
          home: TickerMode(
            enabled: !hidden,
            child: PresetAgentAvatar(
              imageUrl: poster,
              size: 64,
              fallback: const Text('A'),
            ),
          ),
        ),
      );

  /// Reports [value] from every native avatar view, as the player does when
  /// its state changes.
  Future<void> report(String value) async {
    state = value;
    for (final channel in _channels) {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('state', value)),
        (_) {},
      );
    }
    await tester.pump();
  }

  /// Whether [clip] is saved, or null while the cache is still busy. A
  /// lookup joins one the widget has in flight for the same URL, which
  /// finishes only when fake time pumps, so runAsync alone could wait on it
  /// forever. The lookup is bounded instead.
  ///
  /// Also null while a download is still saving. The index shows a clip
  /// well before its fill finishes recording it, and the next open's fill
  /// would join that one instead of downloading again.
  Future<bool?> saved(String clip) async {
    if (PresetClipCache.isFilling) return null;
    return tester.runAsync<bool?>(
      () => disk
          .contains(clip)
          .then<bool?>((saved) => saved)
          .timeout(const Duration(milliseconds: 20), onTimeout: () => null),
    );
  }

  /// Real disk I/O runs only in runAsync. Each round gives it a moment,
  /// then runs microtasks without advancing fake time past the lookup
  /// timeout, until [done] holds.
  Future<void> settleUntil(FutureOr<bool> Function() done) async {
    for (var i = 0; i < 2000; i++) {
      if (await done()) return;
      await rounds(1);
    }
    fail('the avatar never reached the expected state: $urls $clipRequests');
  }

  /// A few rounds, for what should not happen once the avatar has settled.
  Future<void> rounds([int count = 20]) async {
    for (var i = 0; i < count; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump();
    }
  }

  /// Shows [poster]'s avatar until it creates a native view and [until]
  /// holds, then removes it.
  Future<void> open(
    String poster, {
    FutureOr<bool> Function()? until,
    bool hidden = false,
  }) async {
    final views = urls.length;
    await tester.pumpWidget(avatar(poster, hidden: hidden));
    await settleUntil(
      () async => urls.length > views && (until == null || await until()),
    );
    await rounds();
    await tester.pumpWidget(const SizedBox.shrink());
    await rounds();
  }

  /// Closes the cache. Closing waits on index work the widget started in
  /// fake time, so it needs both clocks to advance. Then lets the lookups'
  /// timeouts and the downloads' fetch timers expire.
  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    var closed = false;
    unawaited(disk.dispose().whenComplete(() => closed = true));
    for (var i = 0; i < 50 && !closed; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(seconds: 1));
    }
    expect(closed, isTrue);
    await tester.pump(const Duration(minutes: 5));
    debugDefaultTargetPlatformOverride = null;
  }
}

void main() {
  testWidgets('iOS agent portrait keeps one silent player while hidden', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final messenger = tester.binding.defaultBinaryMessenger;
    final channels = <MethodChannel>[];
    final playback = <bool>[];
    var creates = 0;
    var initialState = 'loading';
    _answerDataSaver(tester, () => false);
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') {
        creates++;
        final args = call.arguments as Map;
        expect(args['viewType'], 'buzz/avatar-video');
        final params =
            const StandardMessageCodec().decodeMessage(
                  ByteData.sublistView(args['params'] as Uint8List),
                )
                as Map;
        expect(params['url'], endsWith('/hevc/gloopies/gloopies-13.mp4'));
        final channel = MethodChannel('buzz/avatar-video/${args['id']}');
        channels.add(channel);
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setPlaying') {
            playback.add(call.arguments as bool);
            return null;
          }
          return initialState;
        });
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      for (final channel in channels) {
        messenger.setMockMethodCallHandler(channel, null);
      }
    });
    Widget surface({
      bool visible = true,
      bool reduced = false,
    }) => ProviderScope(
      child: MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: TickerMode(
            enabled: visible,
            child: const DmHeaderPortrait(
              imageUrl:
                  'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z/poster/gloopies/gloopies-13.png',
              isAgent: true,
              initial: 'A',
              size: 64,
            ),
          ),
        ),
      ),
    );
    Future<void> report(String state) async {
      await messenger.handlePlatformMessage(
        channels.last.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('state', state),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    double posterOpacity() =>
        tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity;
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsOneWidget);
    expect(posterOpacity(), 1);
    await report('ready');
    expect(creates, 1);
    expect(playback, [true]);
    expect(posterOpacity(), 0);

    // Covering the route hides and pauses the same player.
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    nav.push<void>(MaterialPageRoute(builder: (_) => const SizedBox()));
    await tester.pumpAndSettle();
    nav.pop();
    await tester.pumpAndSettle();
    expect(creates, 1);
    expect(playback, [true, false, true]);
    expect(posterOpacity(), 0);

    // An inactive app freezes on the current frame.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsOneWidget);
    expect(playback.last, false);
    expect(posterOpacity(), 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(creates, 1);
    expect(playback.last, true);

    // A hidden tab keeps the player behind its poster.
    await tester.pumpWidget(surface(visible: false));
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsOneWidget);
    expect(playback.last, false);
    expect(posterOpacity(), 1);
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(creates, 1);
    expect(posterOpacity(), 0);

    // A failure after reveal restores the same poster.
    final posterElement = tester.element(find.byType(AvatarImageContent));
    await report('failed');
    expect(find.byType(UiKitView), findsNothing);
    expect(tester.element(find.byType(AvatarImageContent)), posterElement);
    expect(posterOpacity(), 1);

    await tester.pumpWidget(surface(reduced: true));
    await tester.pumpAndSettle();
    expect(find.byType(UiKitView), findsNothing);
    initialState = 'ready';
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(creates, 2);
    expect(posterOpacity(), 0);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(playback.last, false);
    debugDefaultTargetPlatformOverride = null;
  });
  testWidgets('Android uses transparent renderer and pauses offscreen', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final messenger = tester.binding.defaultBinaryMessenger;
    final playback = <bool>[];
    var rejectPlayback = false;
    var frameReady = false;
    var frameFailed = false;
    var readinessCalls = 0;
    var dataSaver = false;
    _answerDataSaver(tester, () => dataSaver);
    final channels = <MethodChannel>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') {
        final args = call.arguments as Map;
        expect(args['viewType'], 'buzz/transparent-avatar');
        final channel = MethodChannel('buzz/transparent-avatar/${args['id']}');
        channels.add(channel);
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'isReady') {
            readinessCalls++;
            return frameFailed
                ? 'failed'
                : frameReady
                ? 'ready'
                : 'loading';
          }
          if (call.method == 'setPlaying') {
            if (rejectPlayback) throw PlatformException(code: 'unavailable');
            playback.add(call.arguments as bool);
          }
          return null;
        });
        return 1;
      }
      if (call.method == 'resize') {
        final args = call.arguments as Map;
        return {'width': args['width'], 'height': args['height']};
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      for (final channel in channels) {
        messenger.setMockMethodCallHandler(channel, null);
      }
    });
    Widget surface({
      bool visible = true,
      bool reduced = false,
    }) => ProviderScope(
      child: MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: TickerMode(
            enabled: visible,
            child: const PresetAgentAvatar(
              imageUrl:
                  'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z/poster/gloopies/gloopies-13.png',
              size: 50.4,
              fallback: Text('Swiss'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(find.byType(AndroidView), findsOneWidget);
    // The poster stays until Chromium has actually presented a video frame.
    expect(find.byType(AvatarImageContent), findsOneWidget);
    // A slow download must still become visible after the old ten-second cap.
    for (var i = 0; i < 220; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    frameReady = true;
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();
    expect(
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity,
      0,
    );
    expect(playback.last, true);
    await tester.pumpWidget(surface(visible: false));
    await tester.pumpAndSettle();
    expect(playback.last, false);
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(playback.last, true);
    await tester.pumpWidget(surface(reduced: true));
    await tester.pumpAndSettle();
    expect(find.byType(AndroidView), findsNothing);
    frameReady = false;
    frameFailed = true;
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(find.byType(AndroidView), findsNothing);
    expect(find.byType(AvatarImageContent), findsOneWidget);
    final stoppedAt = readinessCalls;
    await tester.pump(const Duration(seconds: 15));
    await tester.pumpWidget(surface(visible: false));
    await tester.pumpWidget(surface());
    await tester.pump(const Duration(seconds: 15));
    expect(readinessCalls, stoppedAt);
    await tester.pumpWidget(surface(reduced: true));
    await tester.pumpAndSettle();
    frameFailed = false;
    rejectPlayback = true;
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(find.byType(AndroidView), findsNothing);
    expect(find.byType(AvatarImageContent), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Under data saver the clip isn't loaded at all; the poster stays.
    rejectPlayback = false;
    dataSaver = true;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(surface());
    await tester.pumpAndSettle();
    expect(find.byType(AndroidView), findsNothing);
    expect(find.byType(AvatarImageContent), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
  });
  testWidgets('iOS plays a saved clip from its file', (tester) async {
    final clips = await _ClipHarness.start(tester);

    // Under data saver a clip that isn't saved doesn't stream.
    clips.dataSaver = true;
    await tester.pumpWidget(clips.avatar(_posterA));
    await clips.rounds();
    expect(clips.urls, isEmpty);
    expect(find.byType(AvatarImageContent), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    clips.dataSaver = false;

    // A miss streams the clip. Once it plays, one download saves it.
    clips.state = 'loading';
    await tester.pumpWidget(clips.avatar(_posterA));
    await clips.settleUntil(() => clips.urls.isNotEmpty);
    await clips.rounds();
    expect(clips.urls, [_clipA]);
    expect(clips.clipRequests, isEmpty);
    await clips.report('ready');
    await clips.settleUntil(() async => await clips.saved(_clipA) == true);
    expect(clips.clipRequests, [Uri.parse(_clipA)]);
    await tester.pumpWidget(const SizedBox.shrink());
    await clips.rounds();

    // The next open plays the saved file with no request, even under data
    // saver.
    clips.dataSaver = true;
    await clips.open(_posterA);
    clips.dataSaver = false;
    expect(
      clips.urls.last,
      startsWith(Uri.file(clips.directory.path).toString()),
    );
    expect(clips.urls.last, endsWith('.mp4'));
    expect(clips.clipRequests, hasLength(1));

    // A saved file the player can't open is removed, and the same avatar
    // streams the clip instead.
    clips.state = 'failed';
    final views = clips.urls.length;
    await clips.open(
      _posterA,
      until: () async =>
          clips.urls.length > views + 1 && await clips.saved(_clipA) == false,
    );
    expect(clips.urls.sublist(views), [startsWith('file://'), _clipA]);
    clips.state = 'ready';
    await clips.open(
      _posterA,
      until: () async => await clips.saved(_clipA) == true,
    );
    expect(clips.urls.last, _clipA);

    // A hidden avatar whose saved file fails waits for the poster to show
    // before it streams, then keeps the stream once hidden again.
    clips.state = 'failed';
    final hiddenViews = clips.urls.length;
    await tester.pumpWidget(clips.avatar(_posterA, hidden: true));
    await clips.settleUntil(
      () async =>
          clips.urls.length > hiddenViews && await clips.saved(_clipA) == false,
    );
    await clips.rounds();
    expect(clips.urls.sublist(hiddenViews), [startsWith('file://')]);
    await tester.pumpWidget(clips.avatar(_posterA));
    await clips.settleUntil(() => clips.urls.length > hiddenViews + 1);
    expect(clips.urls.last, _clipA);
    await tester.pumpWidget(clips.avatar(_posterA, hidden: true));
    await clips.rounds();
    expect(clips.urls.sublist(hiddenViews), [startsWith('file://'), _clipA]);
    expect(find.byType(IosAvatarVideo), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await clips.rounds();

    // Nor does one whose file fails while the app is inactive, as under
    // Control Center, until it resumes.
    clips.state = 'ready';
    await clips.open(
      _posterA,
      until: () async => await clips.saved(_clipA) == true,
    );
    clips.state = 'failed';
    final inactiveViews = clips.urls.length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpWidget(clips.avatar(_posterA));
    await clips.settleUntil(
      () async =>
          clips.urls.length > inactiveViews &&
          await clips.saved(_clipA) == false,
    );
    await clips.rounds();
    expect(clips.urls.sublist(inactiveViews), [startsWith('file://')]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await clips.settleUntil(() => clips.urls.length > inactiveViews + 1);
    expect(clips.urls.last, _clipA);
    await clips.close();
  });

  testWidgets('iOS saves a clip by its https path alone, once it plays', (
    tester,
  ) async {
    final clips = await _ClipHarness.start(tester);

    await tester.pumpWidget(
      clips.avatar(_posterA.replaceFirst('https:', 'http:')),
    );
    await clips.settleUntil(
      () => find.byType(AvatarImageContent).evaluate().isNotEmpty,
    );
    await clips.rounds();
    expect(clips.urls, isEmpty);
    expect(clips.clipRequests, isEmpty);
    expect(await clips.saved(_clipA.replaceFirst('https:', 'http:')), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());

    // An avatar gone before its clip plays fetches and saves nothing.
    clips.state = 'loading';
    await clips.open(_posterA);
    expect(clips.urls, [_clipA]);
    expect(clips.clipRequests, isEmpty);
    expect(await clips.saved(_clipA), isFalse);

    // Nor does one that is ready but hidden, like a portrait under another
    // route or in a background tab.
    clips.state = 'ready';
    await clips.open(_posterA, hidden: true);
    expect(clips.urls.last, _clipA);
    expect(clips.clipRequests, isEmpty);
    expect(await clips.saved(_clipA), isFalse);

    // A poster's query and fragment don't name a separate clip.
    await clips.open(
      '$_posterA?x#y',
      until: () async => await clips.saved(_clipA) == true,
    );
    expect(clips.urls.last, _clipA);
    expect(clips.clipRequests, [Uri.parse(_clipA)]);
    await clips.open(_posterA);
    expect(clips.urls.last, startsWith('file://'));
    expect(clips.clipRequests, hasLength(1));
    await clips.close();
  });

  testWidgets('iOS drops a saved file when its cache goes away', (
    tester,
  ) async {
    final clips = await _ClipHarness.start(tester);
    await tester.runAsync(
      () => clips.disk.write(
        _clipA,
        Uint8List.fromList(List.filled(1024, 7)),
        immutable: true,
        extension: 'mp4',
      ),
    );
    await tester.pumpWidget(clips.avatar(_posterA));
    await clips.settleUntil(() => clips.urls.isNotEmpty);
    expect(clips.urls.last, startsWith('file://'));
    // No community cache now, and another character.
    await tester.pumpWidget(clips.avatar(_posterB, cache: false));
    await clips.settleUntil(() => clips.urls.last != clips.urls.first);
    expect(clips.urls.last, _clipB);
    await clips.close();
  });
}
