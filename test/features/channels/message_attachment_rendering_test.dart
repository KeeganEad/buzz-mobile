import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:buzz/features/channels/message_content.dart';
import 'package:buzz/features/channels/media_viewer_page.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/media_loading_placeholder.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/message_link_finders.dart';
import '../../helpers/media_codec_fixtures.dart';

const _base = 'https://relay.example';

Widget _app(
  String content, {
  List<List<String>> tags = const [],
  List<Override> overrides = const [],
}) => ProviderScope(
  overrides: overrides,
  child: MaterialApp(
    theme: AppTheme.light(),
    home: Scaffold(
      body: MessageContent(
        content: content,
        tags: tags,
        channelNames: const {'general': 'channel-id'},
      ),
    ),
  ),
);

// Image codecs complete outside the fake test clock. Wait for actual pixels,
// rather than waiting for an indefinitely animated loading shimmer to settle.
Future<void> _waitForImages(WidgetTester tester) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    final images = tester.widgetList<RawImage>(find.byType(RawImage));
    if (images.any((image) => image.image != null) &&
        find.byType(MediaLoadingPlaceholder).evaluate().isEmpty) {
      return;
    }
  }
  fail('Media did not produce a decoded image frame');
}

Future<void> _waitForWidth(
  WidgetTester tester,
  Finder images,
  double width,
) async {
  for (var frame = 0; frame < 150; frame++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    if (tester
        .widgetList<RawImage>(images)
        .any((w) => (w.image?.width ?? 0) >= width)) {
      return;
    }
  }
  fail(
    'Expected at least $width pixels, got ${tester.widgetList<RawImage>(images).map((w) => w.image?.width)}',
  );
}

Future<void> _pinch(WidgetTester tester, int index) async {
  final center = tester.getCenter(
    find.byKey(ValueKey('message-media-image-viewer-image:$index')),
  );
  final left = await tester.startGesture(center - const Offset(0, 30));
  final right = await tester.startGesture(center + const Offset(0, 30));
  for (var step = 1; step <= 8; step++) {
    await left.moveTo(center - Offset(0, 30.0 + step * 20));
    await right.moveTo(center + Offset(0, 30.0 + step * 20));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await left.up();
  await right.up();
}

Widget _gallery(
  List<String> urls,
  http.Client client,
  MediaGetAuthService auth,
) => ProviderScope(
  overrides: [
    mediaHttpClientProvider.overrideWithValue(client),
    mediaDiskCacheProvider.overrideWithValue(null),
    mediaGetAuthServiceProvider.overrideWithValue(auth),
  ],
  child: MaterialApp(
    home: MediaImageViewerPage(
      initialIndex: 1,
      imageUrl: urls[1],
      heroTag: urls[1],
      galleryItems: [
        for (final url in urls)
          MediaViewerImage(
            url: url,
            heroTag: url,
            previewDecodeWidth: 300,
            aspectRatio: 4 / 3,
          ),
      ],
    ),
  ),
);

void main() {
  setUp(() {
    MediaImageProvider.debugResetCooldowns();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  for (final fixture in mediaCodecFixtures.entries) {
    for (final angled in [false, true]) {
      testWidgets(
        '${fixture.key} ${angled ? 'angle' : 'plain'} image downloads and opens',
        (tester) async {
          final url = '$_base/media/photo.${fixture.key}?download=1&v=2';
          final requests = <http.Request>[];
          final client = MockClient((request) async {
            requests.add(request);
            return http.Response.bytes(base64Decode(fixture.value), 200);
          });
          final auth = MediaGetAuthService(
            baseUrl: _base,
            nsec: nostr.Keys.generate().nsec,
          );
          await tester.pumpWidget(
            _app(
              '${angled ? 'oops [ text ' : 'Look\n'}'
              '![photo \\[Q4\\]](${angled ? '<$url>' : url})',
              tags: [
                [
                  'imeta',
                  'url $url',
                  'm image/${fixture.key}',
                  'dim 2x2',
                  'alt Photo',
                ],
              ],
              overrides: [
                mediaHttpClientProvider.overrideWithValue(client),
                mediaGetAuthServiceProvider.overrideWithValue(auth),
              ],
            ),
          );
          await _waitForImages(tester);
          await tester.pumpAndSettle();
          expect(requests, hasLength(1));
          expect(requests.single.url.toString(), url);
          expect(
            requests.single.headers['Authorization'],
            startsWith('Nostr '),
          );
          expect(find.text('Image unavailable'), findsNothing);
          expect(tester.takeException(), isNull);
          await tester.tap(
            find.byKey(ValueKey('message-media-image-preview:$url')),
          );
          await _waitForImages(tester);
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<MediaImageViewerPage>(find.byType(MediaImageViewerPage))
                .imageUrl,
            url,
          );
          expect(find.text('Failed to load image'), findsNothing);
        },
      );
    }
  }

  testWidgets('a relay photo downloads only its medium copy, which the viewer '
      'reuses while data saver is on', (tester) async {
    const dataSaver = MethodChannel('buzz/data_saver');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(dataSaver, (_) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(dataSaver, null));
    final url = '$_base/media/${'ab' * 32}.png';
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add(request.url.toString());
      return http.Response.bytes(base64Decode(mediaCodecFixtures['png']!), 200);
    });
    await tester.pumpWidget(
      _app(
        '![photo]($url)',
        tags: [
          ['imeta', 'url $url', 'm image/png', 'dim 4000x3000', 'alt Photo'],
        ],
        overrides: [
          mediaHttpClientProvider.overrideWithValue(client),
          mediaGetAuthServiceProvider.overrideWithValue(
            MediaGetAuthService(baseUrl: _base, nsec: null),
          ),
        ],
      ),
    );
    await _waitForImages(tester);
    await tester.pumpAndSettle();
    expect(requests, [url.replaceFirst('.png', '.medium.webp')]);

    await tester.tap(find.byKey(ValueKey('message-media-image-preview:$url')));
    await _waitForImages(tester);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<MediaImageViewerPage>(find.byType(MediaImageViewerPage))
          .imageUrl,
      url,
    );
    expect(requests, hasLength(1));

    // A pinch zooms into the large copy, never the original.
    await _pinch(tester, 0);
    await _waitForImages(tester);
    await tester.pumpAndSettle();
    expect(requests, [
      url.replaceFirst('.png', '.medium.webp'),
      url.replaceFirst('.png', '.large.webp'),
    ]);
  });

  testWidgets(
    'a pinch keeps the medium copy when the original fails, and a later '
    'pinch retries it',
    (tester) async {
      addTearDown(() => MediaImageProvider.debugNow = DateTime.now);
      final url = '$_base/media/${'cd' * 32}.png';
      final requests = <String>[];
      var originalFails = true;
      final client = MockClient((request) async {
        requests.add(request.url.toString());
        if (request.url.toString() == url && originalFails) {
          return http.Response('', 500);
        }
        return http.Response.bytes(
          base64Decode(mediaCodecFixtures['png']!),
          200,
        );
      });
      await tester.pumpWidget(
        _app(
          '![photo]($url)',
          tags: [
            ['imeta', 'url $url', 'm image/png', 'dim 4000x3000', 'alt Photo'],
          ],
          overrides: [
            mediaHttpClientProvider.overrideWithValue(client),
            mediaGetAuthServiceProvider.overrideWithValue(
              MediaGetAuthService(baseUrl: _base, nsec: null),
            ),
          ],
        ),
      );
      await _waitForImages(tester);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(ValueKey('message-media-image-preview:$url')),
      );
      await _waitForImages(tester);
      await tester.pumpAndSettle();

      final viewerImage = find.byKey(
        const ValueKey('message-media-image-viewer-image:0'),
      );
      // The viewer shows the original once its decode width is gone and no
      // fallback image sits beneath it.
      bool showsOriginal() =>
          tester.widget<MediaImage>(viewerImage).decodeWidth == null &&
          find
              .descendant(of: viewerImage, matching: find.byType(MediaImage))
              .evaluate()
              .isEmpty &&
          tester
              .widgetList<RawImage>(
                find.descendant(
                  of: viewerImage,
                  matching: find.byType(RawImage),
                ),
              )
              .any((image) => image.image != null);
      bool showsPreview() =>
          tester.widget<MediaImage>(viewerImage).decodeWidth != null &&
          tester
              .widgetList<RawImage>(
                find.descendant(
                  of: viewerImage,
                  matching: find.byType(RawImage),
                ),
              )
              .any((image) => image.image != null);
      Future<void> waitFor(bool Function() done, String what) async {
        for (var attempt = 0; attempt < 200; attempt++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 16));
          if (done()) return;
        }
        fail('Viewer never showed $what');
      }

      await _pinch(tester, 0);
      await waitFor(
        () => requests.contains(url) && showsPreview(),
        'the medium copy after the original failed',
      );
      expect(find.text('Failed to load image'), findsNothing);

      originalFails = false;
      MediaImageProvider.debugNow = () =>
          DateTime.now().add(const Duration(minutes: 5));
      await _pinch(tester, 0);
      await waitFor(showsOriginal, 'the original on the second pinch');
      expect(requests.where((request) => request == url), hasLength(2));
    },
  );

  testWidgets('a slow external photo supplies its own preview', (tester) async {
    const url = 'https://images.example.org/photo.png';
    const dataSaver = MethodChannel('buzz/data_saver');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(dataSaver, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(dataSaver, null));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.reset);
    final bytes = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(Colors.red, BlendMode.src);
      final image = await recorder.endRecording().toImage(1200, 900);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return data!.buffer.asUint8List();
    });
    final loading = Completer<void>();
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add(request.url.toString());
      await loading.future;
      return http.Response.bytes(bytes!, 200);
    });
    await tester.pumpWidget(
      _app(
        '![photo]($url)',
        tags: [
          ['imeta', 'url $url', 'm image/png', 'dim 4000x3000', 'alt Photo'],
        ],
        overrides: [
          mediaDiskCacheProvider.overrideWithValue(null),
          mediaHttpClientProvider.overrideWithValue(client),
          mediaGetAuthServiceProvider.overrideWithValue(
            MediaGetAuthService(baseUrl: _base, nsec: null),
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('message-media-image-preview:$url')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    loading.complete();
    final viewerImage = find.byKey(
      const ValueKey('message-media-image-viewer-image:0'),
    );
    final painted = find.descendant(
      of: viewerImage,
      matching: find.byType(RawImage),
    );
    final width = tester.getSize(viewerImage).width;
    expect(width, greaterThan(320));
    await _waitForWidth(tester, painted, width);
    expect(tester.widget<MediaImage>(viewerImage).decodeWidth, isNull);
    await _pinch(tester, 0);
    await _waitForWidth(tester, painted, 1200);
    expect(requests, [url]);
  });

  final response = ValueVariant<bool>({true, false});
  testWidgets(
    'settled viewer joins a fallback or unchanged medium without disk',
    (tester) async {
      const channel = MethodChannel('buzz/data_saver');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final fallback = response.currentValue!;
      final extension = fallback ? 'jpg' : 'png';
      final bytes = base64Decode(mediaCodecFixtures[extension]!);
      final original = '$_base/media/${sha256.convert(bytes)}';
      final url = '$original.$extension';
      final medium = '$original.medium.webp';
      final release = Completer<void>();
      final requests = <String>[];
      final client = MockClient((request) async {
        final source = request.url.toString();
        requests.add(source);
        if (fallback && source == medium) return http.Response('', 404);
        await release.future;
        return http.Response.bytes(bytes, 200);
      });
      await tester.pumpWidget(
        _gallery(
          ['$_base/unused.png', url],
          client,
          MediaGetAuthService(baseUrl: _base, nsec: null),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final expected = [medium, if (fallback) url];
      expect(requests, expected);
      release.complete();
      final image = find.byKey(
        const ValueKey('message-media-image-viewer-image:1'),
      );
      final pixels = find.descendant(
        of: image,
        matching: find.byType(RawImage),
      );
      // Allow the relay content hash and the full decode to finish outside
      // the fake clock. A painted fallback alone is not the selected image.
      final preview = find.descendant(
        of: image,
        matching: find.byType(MediaImage),
      );
      for (var i = 0; i < 150; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 10));
        if (preview.evaluate().isEmpty &&
            tester.widgetList<RawImage>(pixels).any((w) => w.image != null)) {
          break;
        }
      }
      expect(preview, findsNothing);
      expect(tester.widget<RawImage>(pixels).image, isNotNull);
      expect(tester.widget<MediaImage>(image).decodeWidth, isNull);
      await _pinch(tester, 1);
      expect(requests, expected);
    },
    variant: response,
  );

  final network = ValueVariant<bool>({true, false});
  testWidgets('a late preview stays visible while the original '
      'loads for pinch', (tester) async {
    const dataSaver = MethodChannel('buzz/data_saver');
    final messenger = tester.binding.defaultBinaryMessenger;
    var metered = false;
    messenger.setMockMethodCallHandler(dataSaver, (_) async => metered);
    addTearDown(() => messenger.setMockMethodCallHandler(dataSaver, null));
    final url = '$_base/media/${'ef' * 32}.png';
    final auth = MediaGetAuthService(baseUrl: _base, nsec: null);
    final bytes = base64Decode(mediaCodecFixtures['png']!);
    final original = StreamController<List<int>>();
    final medium = Completer<List<int>>();
    final requests = <String>[];
    final client = MockClient.streaming((request, _) async {
      requests.add(request.url.toString());
      if (request.url.toString() != url) {
        return http.StreamedResponse(Stream.fromFuture(medium.future), 200);
      }
      return http.StreamedResponse(
        requests.where((r) => r == url).length == 1
            ? original.stream
            : Stream.value(bytes),
        200,
        contentLength: bytes.length,
      );
    });
    await tester.pumpWidget(
      _app(
        '![photo]($url)',
        tags: [
          ['imeta', 'url $url', 'm image/png', 'dim 4000x3000', 'alt Photo'],
        ],
        overrides: [
          mediaHttpClientProvider.overrideWithValue(client),
          mediaGetAuthServiceProvider.overrideWithValue(auth),
          mediaDiskCacheProvider.overrideWithValue(null),
        ],
      ),
    );
    await tester.pump();
    expect(requests, [url.replaceFirst('.png', '.medium.webp')]);

    // Opened before the medium copy arrives.
    await tester.tap(find.byKey(ValueKey('message-media-image-preview:$url')));
    final progress = find.byType(LinearProgressIndicator);
    Future<void> waitFor(bool Function() done, String what) async {
      for (var attempt = 0; attempt < 200; attempt++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
        if (done()) return;
      }
      fail('Viewer never showed $what');
    }

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    // The medium copy may hold the original's bytes, so the original waits
    // for it instead of downloading the same file twice.
    expect(requests, isNot(contains(url)));
    medium.complete(bytes);
    final painted = find.descendant(
      of: find.byKey(const ValueKey('message-media-image-viewer-gesture:0')),
      matching: find.byWidgetPredicate(
        (widget) => widget is RawImage && widget.image != null,
      ),
    );
    await waitFor(
      () => requests.contains(url) && painted.evaluate().isNotEmpty,
      'the medium copy while the original loads',
    );
    expect(painted, findsOneWidget);
    expect(find.bySemanticsLabel('Photo'), findsOneWidget);
    final viewerImage = find.byKey(
      const ValueKey('message-media-image-viewer-image:0'),
    );
    expect(tester.widget<MediaImage>(viewerImage).decodeWidth, isNull);
    await waitFor(() => progress.evaluate().isNotEmpty, 'the original loading');
    final half = bytes.length ~/ 2;
    original.add(bytes.sublist(0, half));
    await waitFor(
      () =>
          tester
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value ==
          half / bytes.length,
      'half the original downloaded',
    );

    if (network.currentValue!) {
      // Resuming on a metered connection must still reuse the live original.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      metered = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await _pinch(tester, 0);
      expect(requests, [url.replaceFirst('.png', '.medium.webp'), url]);
    }
    original.add(bytes.sublist(half));
    unawaited(original.close());
    await waitFor(() => progress.evaluate().isEmpty, 'the end of the warmup');
    if (!metered) await _pinch(tester, 0);
    await waitFor(
      () =>
          tester.widget<MediaImage>(viewerImage).decodeWidth == null &&
          painted.evaluate().isNotEmpty &&
          progress.evaluate().isEmpty,
      'the original without a progress bar',
    );
    metered = false;
    // Return without a disk file. Flutter still has the exact pinch frame.
    final photo = MediaImageProvider(
      url: url,
      auth: auth,
      client: client,
      fullResolution: true,
    );
    final cache = PaintingBinding.instance.imageCache;
    await waitFor(
      () => cache.statusForKey(photo).keepAlive,
      'the cached zoom frame',
    );
    final cachedFrame = tester.widget<RawImage>(painted).image!.clone();
    addTearDown(cachedFrame.dispose);
    Navigator.of(tester.element(viewerImage)).pop();
    await tester.pumpAndSettle();
    expect(cache.statusForKey(photo).keepAlive, isTrue);
    await tester.tap(find.byKey(ValueKey('message-media-image-preview:$url')));
    await tester.pumpAndSettle();
    await waitFor(
      () =>
          painted.evaluate().isNotEmpty &&
          tester.widget<RawImage>(painted).image!.isCloneOf(cachedFrame),
      'the exact cached frame before pinch',
    );
    expect(tester.widget<MediaImage>(viewerImage).decodeWidth, isNull);
    await _pinch(tester, 0);
    expect(painted, findsOneWidget);
    expect(requests.where((request) => request == url), hasLength(1));
  }, variant: network);

  final saver = ValueVariant<bool>({true, false});
  testWidgets('a dot return restores the zoom source only at rest', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/data_saver');
    final messenger = tester.binding.defaultBinaryMessenger;
    final metered = saver.currentValue!;
    messenger.setMockMethodCallHandler(channel, (_) async => metered);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final urls = [
      for (final hash in ['ab', 'bc']) '$_base/media/${hash * 32}.png',
    ];
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add(request.url.toString());
      return http.Response.bytes(base64Decode(mediaCodecFixtures['png']!), 200);
    });
    await tester.pumpWidget(
      _gallery(urls, client, MediaGetAuthService(baseUrl: _base, nsec: null)),
    );
    await _waitForImages(tester);
    await tester.pumpAndSettle();
    await _pinch(tester, 1);
    final image = find.byKey(
      const ValueKey('message-media-image-viewer-image:1'),
    );
    final zoomFrame = find.descendant(
      of: image,
      matching: find.byType(RawImage),
    );
    final fallback = find.descendant(
      of: image,
      matching: find.byType(MediaImage),
    );
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
      if (fallback.evaluate().isEmpty &&
          tester.widget<RawImage>(zoomFrame).image != null) {
        break;
      }
    }
    expect(fallback, findsNothing);
    final frame = tester.widget<RawImage>(zoomFrame).image!.clone();
    addTearDown(frame.dispose);
    await tester.pumpAndSettle();
    final chosen = metered ? MediaVariant.large : null;
    expect(tester.widget<MediaImage>(image).variant, chosen);
    await tester.tap(find.byKey(const ValueKey('page-indicator-dot-0')));
    await tester.pumpAndSettle();
    await _waitForImages(tester);
    await tester.tap(find.byKey(const ValueKey('page-indicator-dot-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      tester
          .widget<PageView>(find.byType(PageView))
          .controller!
          .position
          .isScrollingNotifier
          .value,
      isTrue,
    );
    expect(tester.widget<MediaImage>(image).decodeWidth, isNotNull);
    await tester.pumpAndSettle();
    await _waitForImages(tester);
    expect(tester.widget<MediaImage>(image).decodeWidth, isNull);
    expect(tester.widget<MediaImage>(image).variant, chosen);
    expect(
      find.descendant(
        of: image,
        matching: find.byWidgetPredicate(
          (w) => w is RawImage && w.image != null,
        ),
      ),
      findsOneWidget,
    );
    final source = metered
        ? urls[1].replaceFirst('.png', '.large.webp')
        : urls[1];
    expect(tester.widget<RawImage>(zoomFrame).image!.isCloneOf(frame), isTrue);
    expect(requests.where((r) => r == source), hasLength(1));
  }, variant: saver);

  final failedPage = ValueVariant<int>({1, 0});
  testWidgets('a late medium failure displays the original automatically', (
    tester,
  ) async {
    const dataSaver = MethodChannel('buzz/data_saver');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(dataSaver, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(dataSaver, null));
    final urls = [
      for (final hash in ['c1', 'd2']) '$_base/media/${hash * 32}.png',
    ];
    final index = failedPage.currentValue!;
    final url = urls[index];
    final medium = url.replaceFirst('.png', '.medium.webp');
    final release = Completer<void>();
    final requests = <String>[];
    final client = MockClient((request) async {
      final source = request.url.toString();
      requests.add(source);
      if (source == medium) {
        await release.future;
        return http.Response('', 500);
      }
      if (source == url) await release.future;
      return http.Response.bytes(base64Decode(mediaCodecFixtures['png']!), 200);
    });
    await tester.pumpWidget(
      _gallery(urls, client, MediaGetAuthService(baseUrl: _base, nsec: null)),
    );
    await tester.pump();
    if (index == 0) {
      await tester.tap(find.byKey(const ValueKey('page-indicator-dot-0')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }
    await tester.pump(const Duration(seconds: 2));
    expect(requests, contains(medium));
    release.complete();
    final painted = find.descendant(
      of: find.byKey(ValueKey('message-media-image-viewer-image:$index')),
      matching: find.byWidgetPredicate((w) => w is RawImage && w.image != null),
    );
    for (var i = 0; i < 100 && painted.evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(requests.where((r) => r == url), hasLength(1));
    expect(painted, findsOneWidget);
  }, variant: failedPage);

  final timing = ValueVariant<String>({'before', 'after'});
  testWidgets('a jump across the gallery ignores an answer from before '
      'the drag', (tester) async {
    const dataSaver = MethodChannel('buzz/data_saver');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(dataSaver, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(dataSaver, null));
    final urls = [
      for (final hash in ['a1', 'b2', 'c3', 'd4'])
        '$_base/media/${hash * 32}.png',
    ];
    final requests = <String>[];
    final cancelled = <String>[];
    final auth = MediaGetAuthService(baseUrl: _base, nsec: null);
    final held = Completer<void>();
    final client = MockClient.streaming((request, _) async {
      final url = request.url.toString();
      requests.add(url);
      if (urls.contains(url)) {
        unawaited(
          (request as http.AbortableRequest).abortTrigger!.then(
            (_) => cancelled.add(url),
          ),
        );
        await held.future;
      }
      return http.StreamedResponse(
        Stream.value(base64Decode(mediaCodecFixtures['png']!)),
        200,
      );
    });
    await tester.pumpWidget(_gallery(urls, client, auth));
    Iterable<String> originals() => requests.where(urls.contains);
    Future<void> until(bool Function() done) async {
      for (var frame = 0; frame < 200 && !done(); frame++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(done(), isTrue, reason: requests.toString());
    }

    await until(() => originals().contains(urls[1]));
    final pager = tester.widget<PageView>(find.byType(PageView)).controller!;
    Drag partialDrag(double dx) {
      final drag = pager.position.drag(DragStartDetails(), () {});
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: Offset(dx, 0),
          primaryDelta: dx,
        ),
      );
      expect(pager.page, isNot(pager.page!.roundToDouble()));
      return drag;
    }

    // Snapping back keeps the same transfer.
    final drag = partialDrag(-40);
    await tester.pump();
    drag.end(DragEndDetails(primaryVelocity: 0));
    await until(() => !pager.position.isScrollingNotifier.value);
    expect(pager.page, 1);
    expect(originals(), [urls[1]]);
    expect(cancelled, isEmpty);

    final distance = pager.position.viewportDimension * .57;
    final reversal = partialDrag(-distance);
    await tester.pump();
    expect(pager.page, greaterThan(1.5));
    reversal.update(
      DragUpdateDetails(
        globalPosition: Offset.zero,
        delta: Offset(distance, 0),
        primaryDelta: distance,
      ),
    );
    reversal.end(DragEndDetails(primaryVelocity: 0));
    await until(() => !pager.position.isScrollingNotifier.value);
    expect(pager.page, 1);
    expect(originals(), [urls[1]]);
    expect(cancelled, isEmpty);

    // Catch a moving page. Touching it sends ScrollEnd at a fractional
    // position before the next drag begins.
    final flight = partialDrag(-pager.position.viewportDimension * .64);
    flight.end(DragEndDetails(primaryVelocity: 0));
    pager.position.hold(() {});
    await tester.pump();
    expect(pager.page, closeTo(1.64, .01));
    expect(cancelled, isEmpty);
    final back = partialDrag(pager.position.viewportDimension * .60);
    back.end(DragEndDetails(primaryVelocity: 0));
    await until(() => !pager.position.isScrollingNotifier.value);
    expect(pager.page, 1);
    expect(originals(), [urls[1]]);
    expect(cancelled, isEmpty);

    // A second reader keeps B alive when the viewer leaves it.
    final leave = Completer<void>();
    MediaImageProvider(
      url: urls[1],
      auth: auth,
      client: client,
      fullResolution: true,
    ).loadEncodedBytes(cancel: leave.future).ignore();
    await tester.tap(find.byKey(const ValueKey('page-indicator-dot-0')));
    await until(() => originals().contains(urls.first));
    expect(cancelled, isEmpty);
    leave.complete();
    await tester.pump();
    expect(cancelled, [urls[1]]);

    // Passes the abandoned photo and one never opened.
    await tester.tap(find.byKey(const ValueKey('page-indicator-dot-3')));
    await until(() => originals().contains(urls.last));
    expect(cancelled, [urls[1], urls.first]);
    expect(originals(), [urls[1], urls.first, urls.last]);
    final permission = Completer<bool>();
    var checks = 0;
    messenger.setMockMethodCallHandler(dataSaver, (_) async {
      checks++;
      return permission.future;
    });
    pager.jumpToPage(2);
    await until(() => checks == 1);
    // Let the platform answer on either side of the first drag frame.
    final stale = partialDrag(40);
    if (timing.currentValue == 'after') await tester.pump();
    permission.complete(false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(originals(), [urls[1], urls.first, urls.last]);
    stale.end(DragEndDetails(primaryVelocity: 0));
    await until(() => originals().contains(urls[2]));
    expect(checks, 2);
    expect(originals(), [urls[1], urls.first, urls.last, urls[2]]);
    held.complete();
  }, variant: timing);

  for (final title in ['(Video title)', r'"A \"preview\""']) {
    for (final item in [
      ('mp4', 'video/mp4'),
      ('mov', 'video/quicktime'),
      ('webm', 'video/webm'),
      ('bin', 'video/mp4'),
    ]) {
      testWidgets('${item.$1} uses video metadata with title $title', (
        tester,
      ) async {
        final url = '$_base/media/clip (1).${item.$1}';
        final expected = '$_base/media/clip%20%281%29.${item.$1}';
        await tester.pumpWidget(
          _app(
            'oops [ text ![clip \\[Q4\\]](<$url> $title)',
            tags: [
              ['imeta', 'url $url', 'm ${item.$2}'],
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(ValueKey('message-media-video-preview:$expected')),
          findsOneWidget,
        );
        expect(find.text('Image unavailable'), findsNothing);
      });
    }

    for (final (stem, angled) in [
      ('report [Q4]', false),
      ('report [Q4]', true),
      ('report [Q4', true),
      ('report Q4]', true),
      (r'report \ [Q4]', true),
    ]) {
      for (final extension in ['pdf', 'txt', 'zip', 'mp3', 'svg']) {
        testWidgets(
          '$stem.$extension angled=$angled title $title opens with auth and filename',
          (tester) async {
            final url = '$_base/media/report.$extension';
            final blob = BlobDescriptor(
              url: url,
              sha256: 'a' * 64,
              size: 1,
              type: 'application/octet-stream',
              uploaded: 0,
              filename: '$stem.$extension',
            );
            final markdown = blob.toMarkdownImage().replaceFirst(
              '($url)',
              angled ? '(<$url> $title)' : '($url)',
            );
            String? opened;
            String? filename;
            Map<String, String>? headers;
            await tester.pumpWidget(
              _app(
                '${angled ? 'oops [ then ' : ''}$markdown',
                overrides: [
                  mediaGetAuthServiceProvider.overrideWithValue(
                    MediaGetAuthService(
                      baseUrl: _base,
                      nsec: nostr.Keys.generate().nsec,
                    ),
                  ),
                  openDownloadedFileProvider.overrideWithValue((
                    url,
                    auth,
                    name,
                  ) async {
                    opened = url;
                    headers = auth;
                    filename = name;
                  }),
                ],
              ),
            );
            await tester.tapAt(linkCenter(tester, '$stem.$extension'));
            await tester.pump();
            expect(opened, url);
            expect(filename, '$stem.$extension');
            expect(headers?['Authorization'], startsWith('Nostr '));
            expect(find.byType(MediaImage), findsNothing);
          },
        );
      }
    }
  }

  testWidgets(
    'mixed angle/plain gallery retains URLs, metadata and viewer items',
    (tester) async {
      const first = '$_base/media/photo(1).png';
      const second = '$_base/media/photo2.png';
      const normalizedFirst = '$_base/media/photo%281%29.png';
      final client = MockClient(
        (_) async =>
            http.Response.bytes(base64Decode(mediaCodecFixtures['png']!), 200),
      );
      await tester.pumpWidget(
        _app(
          'oops [ text ![inline](<$second>)\n![first](<$first>)\n![second \\[Q4\\]]($second)',
          tags: [
            [
              'imeta',
              'url $first',
              'm image/png',
              'dim 2x2',
              'alt First photo',
            ],
            ['imeta', 'url $second', 'm image/png', 'dim 2x2'],
          ],
          overrides: [mediaHttpClientProvider.overrideWithValue(client)],
        ),
      );
      await _waitForImages(tester);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('message-media-image-preview:$second')),
        findsOneWidget,
      );
      expect(find.text('2 images'), findsOneWidget);
      expect(find.bySemanticsLabel('Open second [Q4]'), findsOneWidget);
      expect(find.bySemanticsLabel('Open First photo'), findsOneWidget);
      expect(find.text('Image unavailable'), findsNothing);
      await tester.tap(
        find.byKey(
          const ValueKey('message-media-carousel-item:$normalizedFirst'),
        ),
      );
      await _waitForImages(tester);
      await tester.pumpAndSettle();
      final viewer = tester.widget<MediaImageViewerPage>(
        find.byType(MediaImageViewerPage),
      );
      expect(viewer.galleryItems!.map((item) => item.url), [
        normalizedFirst,
        second,
      ]);
    },
  );
}
