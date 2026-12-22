part of 'message_content_test.dart';

class _PreviewCache extends MediaDiskCache {
  _PreviewCache(this.fifth, this.relay) : super.open(null);
  final String fifth;
  final bool relay;
  final writes = <String, Uint8List>{};
  final saved = Completer<void>();
  @override
  Future<void> write(
    String url,
    Uint8List bytes, {
    required bool immutable,
    String extension = 'file',
  }) async {
    writes[url] = bytes;
    if (!saved.isCompleted) saved.complete();
  }

  final reused = Completer<void>();
  final reading = Completer<void>();
  final release = Completer<void>();
  final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEElEQVR4nGNgaPj/H4xhDABS0gn5PEa22gAAAABJRU5ErkJggg==',
  );

  @override
  Future<MediaDiskCacheHit?> read(String url) async {
    final written = writes[url];
    if (written != null) {
      if (!reused.isCompleted) reused.complete();
      return (bytes: written, isStale: false);
    }
    if (relay && (url == fifth || url.endsWith('.large.webp'))) return null;
    if (url == fifth || url.endsWith('.medium.webp')) {
      if (!reading.isCompleted) reading.complete();
      await release.future;
      return (bytes: png, isStale: !relay);
    }
    return (bytes: png, isStale: false);
  }
}

Future<void> _waitForPreview(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 200 && !ready(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(ready(), true);
}

void carouselPreviewTests() {
  for (final target in ['stale external', 'large', 'original']) {
    final relay = target != 'stale external';
    for (final webp in [false, if (target == 'large') true]) {
      testWidgets(
        'deferred $target reuses a completed ${webp ? "WebP" : "PNG"} write at another width',
        (tester) async {
          const base = 'https://relay.example';
          final url = relay
              ? '$base/media/${'ef' * 32}.png'
              : 'https://example.com/stale.png';
          final disk = _PreviewCache(url, relay)..release.complete();
          final requests = <String>[];
          final client = MockClient((request) async {
            requests.add(request.url.toString());
            return http.Response.bytes(
              base64Decode(
                webp
                    ? 'UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA=='
                    : 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
              ),
              200,
              headers: {'content-type': webp ? 'image/webp' : 'image/png'},
            );
          });
          addTearDown(client.close);
          final provider = MediaImageProvider(
            url: url,
            auth: MediaGetAuthService(baseUrl: base, nsec: null),
            client: client,
            diskCache: disk,
            variant: target == 'large' ? MediaVariant.large : null,
          );
          final widths = <int>[];
          void record(ImageInfo image, bool sync) {
            widths.add(image.image.width);
            image.dispose();
          }

          final hidden = provider.resolve(ImageConfiguration.empty);
          final preload = MediaPrecacheListener(record);
          hidden.addListener(preload);
          await _waitForPreview(tester, () => widths.isNotEmpty);
          hidden.removeListener(preload);
          expect(widths, [2]);
          expect(requests, isEmpty);
          final other = ResizeImage(
            provider,
            width: 1,
          ).resolve(ImageConfiguration.empty);
          final visible = ImageStreamListener(record);
          other.addListener(visible);
          await _waitForPreview(tester, () => disk.saved.isCompleted);
          other.removeListener(visible);
          await tester.pump();
          widths.clear();
          final restored = provider.resolve(ImageConfiguration.empty);
          expect(restored.completer, same(hidden.completer));
          restored.addListener(visible);
          expect(widths, [2]);
          if (relay) {
            await _waitForPreview(tester, () => widths.length > 1);
            restored.removeListener(visible);
          } else {
            // The current external preview stays until the next disk load.
            await _waitForPreview(tester, () => disk.reused.isCompleted);
            restored.removeListener(visible);
            await provider.evict();
            final next = provider.resolve(ImageConfiguration.empty);
            next.addListener(visible);
            await _waitForPreview(tester, () => widths.length > 1);
            next.removeListener(visible);
          }
          final large = url.replaceFirst('.png', '.large.webp');
          expect(requests, [target == 'large' ? large : url]);
          expect(disk.writes.keys, [webp ? large : url]);
          expect(widths, [2, 1]);
          await disk.dispose();
        },
      );
    }
    testWidgets('hidden fifth photo waits for a reader ($target)', (
      tester,
    ) async {
      _mockConnectivity(tester);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['id'];
          final channel = MethodChannel('buzz/ios_media_carousel/$id');
          messenger.setMockMethodCallHandler(channel, (_) async => null);
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      const base = 'https://relay.example';
      for (final shared in [false, true]) {
        final hash = (shared ? 'ac' : 'bd') * 32;
        final dimensions = target == 'large' ? '1000x1000' : '1000x2100';
        final fifth = relay
            ? '$base/media/$hash.png'
            : 'https://example.com/$hash.png';
        final urls = [
          for (var i = 0; i < 4; i++) 'https://example.com/$hash-$i.png',
          fifth,
        ];
        final disk = _PreviewCache(fifth, relay);
        final requests = <String>[];
        final client = MockClient((request) async {
          requests.add(request.url.toString());
          return http.Response.bytes(
            disk.png,
            200,
            headers: {'content-type': 'image/png'},
          );
        });
        await tester.pumpWidget(
          _testable(
            MessageContent(
              content: urls.map((url) => '![image]($url)').join('\n'),
              tags: [
                for (final url in urls)
                  ['imeta', 'url $url', 'm image/png', 'dim $dimensions'],
              ],
            ),
            overrides: [
              mediaDiskCacheProvider.overrideWithValue(disk),
              mediaHttpClientProvider.overrideWithValue(client),
              mediaGetAuthServiceProvider.overrideWithValue(
                MediaGetAuthService(baseUrl: base, nsec: null),
              ),
            ],
          ),
        );
        final provider = tester
            .widget<IosMediaCarousel>(find.byType(IosMediaCarousel))
            .providers
            .last;
        final key = await provider.obtainKey(ImageConfiguration.empty);
        final cache = PaintingBinding.instance.imageCache;

        await _waitForPreview(tester, () => disk.reading.isCompleted);
        var painted = false;
        final listener = ImageStreamListener((image, _) {
          painted = true;
          image.dispose();
        });
        ImageStream subscribe() {
          final stream = provider.resolve(ImageConfiguration.empty);
          stream.addListener(listener);
          return stream;
        }

        ImageStream? visible = shared ? subscribe() : null;
        disk.release.complete();
        await _waitForPreview(tester, () => cache.statusForKey(key).keepAlive);
        await tester.pumpWidget(const SizedBox());
        if (!shared) {
          expect(cache.statusForKey(key).live, isFalse);
          expect(requests, isEmpty);
          visible = subscribe();
        }
        expect(painted, true);
        await _waitForPreview(tester, () => disk.saved.isCompleted);
        visible!.removeListener(listener);
        painted = false;
        final again = subscribe();
        expect(painted, true);
        await tester.pump();
        expect(requests, [
          target == 'large' ? fifth.replaceFirst('.png', '.large.webp') : fifth,
        ]);
        again.removeListener(listener);
        client.close();
        await disk.dispose();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets(
    'iOS prepares five thumbnails before scrolling with two preload requests',
    (tester) async {
      final started = <String>[];

      final responses = <String, Completer<http.Response>>{};
      final urls = List.generate(
        10,
        (i) => 'https://example.com/preload-$i.png',
      );
      final messenger = tester.binding.defaultBinaryMessenger;
      const connectivity = MethodChannel(
        'dev.fluttercommunity.plus/connectivity_status',
      );
      messenger.setMockMethodCallHandler(connectivity, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(connectivity, null));
      final channels = <MethodChannel>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['id'];
          final channel = MethodChannel('buzz/ios_media_carousel/$id');
          channels.add(channel);
          messenger.setMockMethodCallHandler(channel, (_) async => null);
        }
        return null;
      });
      final aborted = <String>{};
      final client = MockClient.streaming((request, _) async {
        final url = request.url.toString();
        started.add(url);
        final response = responses[url] = Completer<http.Response>();
        if (request case http.Abortable(:final abortTrigger?)) {
          unawaited(
            abortTrigger.then((_) {
              // The provider also fires the trigger after a finished load.
              if (response.isCompleted) return;
              aborted.add(url);
              response.completeError(http.RequestAbortedException(request.url));
            }),
          );
        }
        final body = await response.future;
        return http.StreamedResponse(
          Stream.value(body.bodyBytes),
          body.statusCode,
        );
      });
      Future<void> waitForCount(int count) async {
        for (
          var attempt = 0;
          attempt < 100 && started.length < count;
          attempt++
        ) {
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        }
        expect(started.length, count);
      }

      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aL1sAAAAASUVORK5CYII=',
      );
      void release(String url) {
        final response = responses[url]!;
        if (!response.isCompleted) {
          response.complete(http.Response.bytes(png, 200));
        }
      }

      addTearDown(() async {
        for (final response in responses.values) {
          if (!response.isCompleted) response.complete(http.Response('', 404));
        }
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
        for (final channel in channels) {
          messenger.setMockMethodCallHandler(channel, null);
        }

        client.close();
      });
      await tester.pumpWidget(
        _testable(
          MessageContent(
            content: urls.map((url) => '![image]($url)').join('\n'),
          ),
          overrides: [
            mediaGetAuthServiceProvider.overrideWithValue(
              MediaGetAuthService(baseUrl: 'https://example.com', nsec: null),
            ),
            mediaHttpClientProvider.overrideWithValue(client),
          ],
        ),
      );
      await tester.pump();
      {
        await waitForCount(2);
        expect(started, hasLength(2));
        for (var i = 0; i < 3; i++) {
          release(started[i]);
          await waitForCount(i + 3);
          expect(started, hasLength(i + 3));
        }
        release(started[3]);
        release(started[4]);
      }
      await tester.pumpAndSettle();
      expect(started.toSet(), urls.take(5).toSet());
      Future<void> page(int index) async {
        await messenger.handlePlatformMessage(
          channels.single.name,
          channels.single.codec.encodeMethodCall(MethodCall('page', index)),
          (_) {},
        );
        await tester.pump();
        await tester.pump();
      }

      // Jumping to the end prefetches around the new page.
      await page(9);
      await waitForCount(7);
      expect(started.skip(5), [urls[9], urls[8]]);
      Future<void> native(String method, Object argument) async {
        await tester.runAsync(
          () => messenger.handlePlatformMessage(
            channels.single.name,
            channels.single.codec.encodeMethodCall(
              MethodCall(method, argument),
            ),
            (_) {},
          ),
        );
        await tester.pump();
      }

      // A native cell that cancels and comes back while the prefetch is still
      // loading joins that download instead of starting another.
      await native('subscribeImage', {'id': 'a', 'index': 9});
      await native('cancelImage', 'a');
      await native('subscribeImage', {'id': 'b', 'index': 9});
      for (var attempt = 0; attempt < 10; attempt++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(started, hasLength(7));
      expect(aborted, isEmpty);
      await native('cancelImage', 'b');
      // Leaving before they finish abandons both downloads and frees the
      // workers for the new window.
      await page(0);
      for (var attempt = 0; attempt < 100 && aborted.length < 2; attempt++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(aborted, {urls[9], urls[8]});
      await waitForCount(9);
      expect(started.skip(7), [urls[0], urls[1]]);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('outgoing gallery starts at the right and mirrors its spacing', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final channels = <MethodChannel>[];
    final configs = <Map<Object?, Object?>>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') {
        final id = (call.arguments as Map)['id'];
        final channel = MethodChannel('buzz/ios_media_carousel/$id');
        channels.add(channel);
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'configure') {
            configs.add(Map<Object?, Object?>.from(call.arguments as Map));
          }
          return null;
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
    final counts = <Rect>[];
    final widths = <double>[];
    for (final own in [false, true]) {
      await tester.pumpWidget(
        _testable(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 50),
            child: MessageContent(
              key: ValueKey(own),
              ownMessage: own,
              bubble: false,
              mediaCarouselTrailingOverflow: Grid.gutter,
              content:
                  '![one](https://example.com/mirror-one.png)\n![two](https://example.com/mirror-two.png)',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      counts.add(
        tester.getRect(
          find.byKey(const ValueKey('message-media-carousel-count')),
        ),
      );
      widths.add(
        tester
            .getSize(find.byKey(const ValueKey('message-media-carousel')))
            .width,
      );
      expect(configs.last['rtl'], own);
    }
    expect(widths[0], widths[1]);
    expect(counts[0].left, closeTo(800 - counts[1].right, 0.1));
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
