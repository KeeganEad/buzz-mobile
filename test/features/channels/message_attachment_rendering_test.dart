import 'dart:async';
import 'dart:convert';

import 'package:buzz/features/channels/message_content.dart';
import 'package:buzz/features/channels/media_viewer_page.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/media_loading_placeholder.dart';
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

  testWidgets('a late preview stays visible while the viewer warms bytes '
      'for pinch', (tester) async {
    const dataSaver = MethodChannel('buzz/data_saver');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(dataSaver, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(dataSaver, null));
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
    expect(tester.widget<MediaImage>(viewerImage).decodeWidth, isNotNull);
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

    original.add(bytes.sublist(half));
    unawaited(original.close());
    await waitFor(() => progress.evaluate().isEmpty, 'the end of the warmup');
    await _pinch(tester, 0);
    await waitFor(
      () =>
          tester.widget<MediaImage>(viewerImage).decodeWidth == null &&
          painted.evaluate().isNotEmpty &&
          progress.evaluate().isEmpty,
      'the original without a progress bar',
    );
    expect(requests.where((request) => request == url), hasLength(1));
  });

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
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaHttpClientProvider.overrideWithValue(client),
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
      ),
    );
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
