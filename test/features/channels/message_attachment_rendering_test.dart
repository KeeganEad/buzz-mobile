import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:buzz/features/channels/message_content.dart';
import 'package:buzz/features/channels/media_viewer_page.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/media_loading_placeholder.dart';
import 'package:flutter/gestures.dart' show Drag;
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

class _DelayedCache extends MediaDiskCache {
  _DelayedCache() : super.open(null);
  String? warm;
  final saved = Completer<void>();
  @override
  Future<MediaDiskCacheHit?> read(String url) async => url == warm
      ? (bytes: base64Decode(mediaCodecFixtures['png']!), isStale: false)
      : null;

  @override
  Future<void> write(
    String url,
    Uint8List bytes, {
    required bool immutable,
    String extension = 'file',
  }) => saved.future;
}

void _dataSaver(WidgetTester tester, FutureOr<bool> Function() on) {
  const channel = MethodChannel('buzz/data_saver');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (_) async => on());
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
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
      'reuses with Data Saver on', (tester) async {
    _dataSaver(tester, () => true);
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
    await _pinch(tester, 0);
    await _waitForImages(tester);
    await tester.pumpAndSettle();
    expect(requests, [
      url.replaceFirst('.png', '.medium.webp'),
      url.replaceFirst('.png', '.large.webp'),
    ]);
  });

  testWidgets(
    'a pinch joins the preload and keeps the preview offline, then a later '
    'pinch retries it',
    (tester) async {
      final offline = Completer<void>();
      final url = '$_base/media/${'cd' * 32}.png';
      final requests = <String>[];
      var originalFails = true;
      _dataSaver(tester, () => false);
      final client = MockClient((request) async {
        requests.add(request.url.toString());
        if (request.url.toString() == url && originalFails) {
          await offline.future;
          throw const SocketException('offline');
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

      expect(requests.where((request) => request == url), hasLength(1));
      expect(
        find.descendant(
          of: viewerImage,
          matching: find.byWidgetPredicate(
            (w) => w is RawImage && w.image != null,
          ),
        ),
        findsOneWidget,
      );
      await _pinch(tester, 0);
      expect(requests.where((request) => request == url), hasLength(1));
      offline.complete();
      await waitFor(
        () => requests.contains(url) && showsPreview(),
        'the medium copy after the original failed',
      );
      expect(find.text('Failed to load image'), findsNothing);

      Navigator.of(tester.element(viewerImage)).pop();
      await tester.pumpAndSettle();
      originalFails = false;
      await tester.tap(
        find.byKey(ValueKey('message-media-image-preview:$url')),
      );
      await tester.pumpAndSettle();
      await tester.drag(viewerImage, const Offset(-40, 0));
      await tester.pumpAndSettle();
      await _pinch(tester, 0);
      await waitFor(showsOriginal, 'the original on pinch');
      expect(requests.where((request) => request == url), hasLength(2));
    },
  );

  for (final phase in ['validation', 'save', 'a visit without disk cache']) {
    testWidgets('zoom and export share the original during $phase', (
      tester,
    ) async {
      final bytes = base64Decode(mediaCodecFixtures['png']!);
      final cache = phase == 'a visit without disk cache'
          ? MediaDiskCache.open(null)
          : _DelayedCache();
      var gets = 0;
      final photo = MediaImageProvider(
        url: '$_base/media/${'ac' * 32}.png',
        fullResolution: true,
        auth: MediaGetAuthService(
          baseUrl: _base,
          nsec: nostr.Keys.generate().nsec,
        ),
        client: MockClient((_) async {
          gets++;
          return http.Response.bytes(bytes, 200);
        }),
        diskCache: cache,
      );
      final cancel = Completer<void>();
      var validated = false;
      final warm = photo
          .loadEncodedBytes(cancel: cancel.future)
          .then((_) => validated = true);
      // Drain the HTTP response. Native codec work needs real time.
      await tester.pump();
      if (phase != 'validation') {
        for (var i = 0; !validated && i < 100; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }
      expect(validated, phase != 'validation');
      if (phase == 'save') {
        cancel.complete();
        await tester.pump();
      }
      expect((await photo.originalForExport())?.$1, bytes);
      await tester.pumpWidget(Image(image: photo));
      await _waitForImages(tester);
      await warm;
      expect(gets, 1);
      if (cache is _DelayedCache) cache.saved.complete();
      if (!cancel.isCompleted) cancel.complete();
      await tester.pump();
      expect(await photo.originalForExport(), isNull);
    });
  }

  testWidgets('a slow preview serving original bytes supplies zoom while '
      'the disk save is pending', (tester) async {
    _dataSaver(tester, () => false);
    final cache = _DelayedCache();
    final url = '$_base/media/${'ef' * 32}.png';
    final response = Completer<http.Response>();
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add(request.url.toString());
      return response.future;
    });
    await tester.pumpWidget(
      _app(
        '![photo]($url)',
        tags: [
          ['imeta', 'url $url', 'm image/png', 'dim 4000x3000', 'alt Photo'],
        ],
        overrides: [
          mediaDiskCacheProvider.overrideWithValue(cache),
          mediaHttpClientProvider.overrideWithValue(client),
          mediaGetAuthServiceProvider.overrideWithValue(
            MediaGetAuthService(baseUrl: _base, nsec: null),
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(ValueKey('message-media-image-preview:$url')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(requests, [url.replaceFirst('.png', '.medium.webp')]);
    response.complete(
      http.Response.bytes(
        base64Decode(mediaCodecFixtures['png']!),
        200,
        headers: {'content-type': 'image/png'},
      ),
    );
    await _waitForImages(tester);
    await tester.pumpAndSettle();
    final viewer = find.byKey(
      const ValueKey('message-media-image-viewer-image:0'),
    );
    expect(tester.widget<MediaImage>(viewer).decodeWidth, isNotNull);
    expect(requests, hasLength(1));
    final photo = mediaImageProviderFor(
      tester.element(viewer) as WidgetRef,
      url,
    );
    expect(
      (await photo.originalForExport())?.$1,
      base64Decode(mediaCodecFixtures['png']!),
    );
    cache.saved.complete();
  });

  testWidgets(
    'a pinch keeps a late preview visible and shows progress during preload',
    (tester) async {
      _dataSaver(tester, () => false);
      final url = '$_base/media/${'ef' * 32}.png';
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
          original.stream,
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
            mediaGetAuthServiceProvider.overrideWithValue(
              MediaGetAuthService(baseUrl: _base, nsec: null),
            ),
          ],
        ),
      );
      await tester.pump();
      expect(requests, [url.replaceFirst('.png', '.medium.webp')]);

      // Opened before the medium copy arrives.
      await tester.tap(
        find.byKey(ValueKey('message-media-image-preview:$url')),
      );
      final progress = find.bySemanticsLabel('Loading full resolution');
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

      await tester.pump(const Duration(milliseconds: 500));
      medium.complete(bytes);
      await waitFor(() => requests.contains(url), 'automatic original request');
      await _pinch(tester, 0);
      await waitFor(
        () => requests.contains(url) && progress.evaluate().isNotEmpty,
        'the original loading',
      );

      final painted = find.descendant(
        of: find.byKey(const ValueKey('message-media-image-viewer-gesture:0')),
        matching: find.byWidgetPredicate(
          (widget) => widget is RawImage && widget.image != null,
        ),
      );
      await waitFor(
        () => painted.evaluate().isNotEmpty,
        'the medium copy while the original loads',
      );
      expect(painted, findsOneWidget);
      expect(find.bySemanticsLabel('Photo'), findsOneWidget);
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

      original.add(bytes.sublist(half));
      unawaited(original.close());
      final viewerImage = find.byKey(
        const ValueKey('message-media-image-viewer-image:0'),
      );
      await waitFor(
        () =>
            tester.widget<MediaImage>(viewerImage).decodeWidth == null &&
            progress.evaluate().isEmpty,
        'the original without a progress bar',
      );
      expect(requests.where((request) => request == url), hasLength(1));
    },
  );

  testWidgets('jumping past an abandoned pinch does not restart its download', (
    tester,
  ) async {
    _dataSaver(tester, () => true);
    final urls = [
      for (final hash in ['aa', 'bb', 'cc', 'dd'])
        '$_base/media/${hash * 32}.png',
    ];
    final target = urls[1].replaceFirst('.png', '.large.webp');
    final held = Completer<void>();
    final zooms = <String>[];
    final client = MockClient((request) async {
      if (request.url.path.endsWith('.large.webp') ||
          urls.contains(request.url.toString())) {
        zooms.add(request.url.toString());
        await held.future;
      }
      return http.Response.bytes(base64Decode(mediaCodecFixtures['png']!), 200);
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaHttpClientProvider.overrideWithValue(client),
          mediaGetAuthServiceProvider.overrideWithValue(
            MediaGetAuthService(baseUrl: _base, nsec: null),
          ),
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
      ),
    );
    await _waitForImages(tester);
    await tester.pumpAndSettle();
    await _pinch(tester, 1);
    for (var i = 0; i < 100 && zooms.isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    final provider = fullResolutionMediaImageProvider(
      tester.element(
            find.byKey(const ValueKey('message-media-image-viewer-image:1')),
          )
          as WidgetRef,
      urls[1],
      variant: MediaVariant.large,
    );
    final cache = PaintingBinding.instance.imageCache;
    expect(cache.statusForKey(provider).pending, isTrue);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.bySemanticsLabel('Loading full resolution'), findsOneWidget);
    expect(zooms, [target]);
    await tester.tap(find.byKey(const ValueKey('page-indicator-dot-0')));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('Loading full resolution'), findsNothing);
    expect(cache.statusForKey(provider).pending, isFalse);
    await tester.tap(find.byKey(const ValueKey('page-indicator-dot-3')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(
      tester.widget<PageView>(find.byType(PageView)).controller!.page!.round(),
      1,
    );
    await tester.pumpAndSettle();
    expect(tester.widget<PageView>(find.byType(PageView)).controller!.page, 3);
    expect(zooms, [target]);
    held.complete();
  });

  testWidgets('a jump across the gallery preloads only the photo it lands '
      'on', (tester) async {
    var saver = false;
    final permission = Completer<bool>();
    // The provider also checks once at initialization.
    var checks = -1;
    _dataSaver(tester, () => ++checks == 2 ? permission.future : saver);
    final first = Completer<void>();
    final urls = [
      for (final hash in ['a1', 'b2', 'c3', 'd4'])
        '$_base/media/${hash * 32}.png',
    ];
    final cache = _DelayedCache()
      ..warm = urls[2].replaceFirst('.png', '.medium.webp');
    final large = Completer<void>();
    final requests = <String>[];
    final client = MockClient((request) async {
      requests.add(request.url.toString());
      if (request.url.toString() == urls.first) await first.future;
      if (request.url.path.endsWith('.large.webp')) await large.future;
      return http.Response.bytes(base64Decode(mediaCodecFixtures['png']!), 200);
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaDiskCacheProvider.overrideWithValue(cache),
          mediaHttpClientProvider.overrideWithValue(client),
          mediaGetAuthServiceProvider.overrideWithValue(
            MediaGetAuthService(baseUrl: _base, nsec: null),
          ),
        ],
        child: MaterialApp(
          home: MediaImageViewerPage(
            imageUrl: urls.first,
            heroTag: urls.first,
            galleryItems: [
              for (final url in urls)
                MediaViewerImage(
                  url: url,
                  heroTag: url,
                  previewDecodeWidth: url == urls[2] ? 500 : 300,
                  aspectRatio: 4 / 3,
                ),
            ],
          ),
        ),
      ),
    );
    Iterable<String> originals() => requests.where(urls.contains);
    // A painted preview can still be hashing its bytes in another isolate.
    Future<void> waitFor(bool Function() ready, String event) async {
      for (var i = 0; i < 200; i++) {
        if (ready()) return;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      fail('Missing $event after $checks checks and $requests');
    }

    Future<void> jump(int index) async {
      final before = checks;
      await tester.tap(find.byKey(ValueKey('page-indicator-dot-$index')));
      await tester.pumpAndSettle();
      await waitFor(() => checks > before, 'settled check for $index');
      await tester.pumpAndSettle();
      expect(checks, before + 1);
    }

    await waitFor(() => originals().contains(urls.first), 'first original');
    expect(originals(), [urls.first]);
    final pages = find.byType(PageView);
    final pager = tester.widget<PageView>(pages).controller!;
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

    // A snap-back keeps the slow first transfer.
    final swipe = partialDrag(-40);
    swipe.end(DragEndDetails(primaryVelocity: 0));
    await tester.pumpAndSettle();
    expect(originals(), [urls.first]);
    expect(checks, 1);
    first.complete();

    // A permission answer from before the drag cannot start a download.
    await jump(3);
    final drag = partialDrag(40);
    permission.complete(false);
    await tester.pump(const Duration(milliseconds: 100));
    expect(originals(), [urls.first]);
    drag.end(DragEndDetails(primaryVelocity: 0));
    await tester.pumpAndSettle();
    expect(checks, 3);
    await waitFor(() => originals().contains(urls.last), 'last original');
    expect(originals(), [urls.first, urls.last]);

    await jump(2);
    expect(requests, contains(urls[2].replaceFirst('.png', '.large.webp')));
    expect(originals(), [urls.first, urls.last]);
    large.complete();
    cache.saved.complete();
    saver = true;
    PaintingBinding.instance.imageCache.clear();
    await jump(0);
    expect(originals(), [urls.first, urls.last]);
  });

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
