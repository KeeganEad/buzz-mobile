import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:buzz/shared/relay/media_auth.dart';
import 'package:crypto/crypto.dart';
import 'package:buzz/shared/relay/media_disk_cache.dart';
import 'package:buzz/shared/relay/media_image.dart';
import 'package:buzz/shared/utils/bounded_fetch.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:nostr/nostr.dart' as nostr;

// Minimal valid 1x1 transparent PNG.
final _pngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAA'
  'AAYAAjCB0C8AAAAASUVORK5CYII=',
);

const _relayBase = 'https://relay.example.com';
const _mediaUrl = '$_relayBase/media/abc123.png';

// A 1x1 GIF with one frame per delay, in centiseconds.
Uint8List _gif(List<int> delays) => Uint8List.fromList([
  ...ascii.encode('GIF89a'),
  1, 0, 1, 0, 0x80, 0, 0, // 1x1, two-colour global table
  0, 0, 0, 0xff, 0xff, 0xff,
  for (final delay in delays) ...[
    0x21, 0xf9, 4, 0, delay & 0xff, delay >> 8, 0, 0, // frame delay
    0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0, // 1x1 image
    2, 2, 0x44, 1, 0, // one pixel
  ],
  0x3b,
]);

/// A [size]-pixel square PNG, distinguishable from [_pngBytes] by width.
Future<Uint8List> _square(int size) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    Rect.fromLTWH(0, 0, size.toDouble(), size.toDouble()),
    Paint()..color = const Color(0xFF336699),
  );
  final image = await recorder.endRecording().toImage(size, size);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

MediaGetAuthService _auth({String? nsec, DateTime Function()? now}) =>
    MediaGetAuthService(baseUrl: _relayBase, nsec: nsec, now: now);

/// A disk cache in memory, so tests can order loads without real I/O.
class _MemoryDiskCache extends Fake implements MediaDiskCache {
  final saved = <String, Uint8List>{};

  @override
  bool get isClosed => false;

  @override
  Future<void> get closed => Completer<void>().future;

  @override
  Future<MediaDiskCacheHit?> read(String url) async {
    final bytes = saved[url];
    return bytes == null ? null : (bytes: bytes, isStale: false);
  }

  @override
  Future<void> write(
    String url,
    Uint8List bytes, {
    required bool immutable,
    String extension = 'file',
  }) async => saved[url] = bytes;
}

/// Polls [done] until it holds, failing after five seconds.
Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    MediaImageProvider.debugResetCooldowns();
    MediaImageProvider.debugNow = DateTime.now;
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  group('withBrowserFrameTiming', () {
    Future<List<Duration>> durations(Uint8List bytes) async {
      final codec = withBrowserFrameTiming(
        await ui.instantiateImageCodec(bytes),
      );
      final result = <Duration>[];
      for (var i = 0; i < codec.frameCount; i++) {
        final frame = await codec.getNextFrame();
        result.add(frame.duration);
        frame.image.dispose();
      }
      codec.dispose();
      return result;
    }

    test('shows frames of 10 ms or less for 100 ms, like browsers', () async {
      expect(await durations(_gif([0, 1, 2, 5])), const [
        Duration(milliseconds: 100),
        Duration(milliseconds: 100),
        Duration(milliseconds: 20),
        Duration(milliseconds: 50),
      ]);
    });

    test('leaves a still image alone', () async {
      final codec = await ui.instantiateImageCodec(_pngBytes);
      expect(withBrowserFrameTiming(codec), same(codec));
      codec.dispose();
    });

    test('is applied to the frames MediaImageProvider plays', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      final client = http_testing.MockClient(
        (_) async => http.Response.bytes(_gif([1, 5]), 200),
      );
      final stream = MediaImageProvider(
        url: '$_relayBase/media/fast.gif',
        auth: _auth(),
        client: client,
      ).resolve(ImageConfiguration.empty);
      var frames = 0;
      final listener = ImageStreamListener((image, _) {
        image.dispose();
        frames += 1;
      });
      stream.addListener(listener);
      addTearDown(() => stream.removeListener(listener));

      // The completer shows a frame on the app frame it scheduled, once the
      // one it asks for has been on screen for that frame's duration.
      Future<void> appFrame(Duration at) async {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (binding.transientCallbackCount == 0) {
          if (DateTime.now().isAfter(deadline)) fail('no app frame scheduled');
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        binding.handleBeginFrame(at);
        binding.handleDrawFrame();
      }

      const start = Duration(seconds: 1);
      await appFrame(start);
      expect(frames, 1);
      // The first frame asks for 10 ms; it shows for 100 ms, not 50.
      await appFrame(start + const Duration(milliseconds: 50));
      expect(frames, 1);
      await appFrame(start + const Duration(milliseconds: 100));
      expect(frames, 2);
    });
  });

  group('MediaGetAuthService mint-per-request', () {
    test('consecutive calls return distinct headers (mint-per-request)', () {
      final nsec = nostr.Keys.generate().nsec;
      final auth = _auth(nsec: nsec);
      final first = auth.headersFor(_mediaUrl);
      final second = auth.headersFor(_mediaUrl);
      expect(first, isNotEmpty);
      // With lifetime == margin == 60s, refreshAt == signedAt, so the cache
      // never hits: each call produces a fresh proof.
      expect(identical(first, second), isFalse);
      expect(second['Authorization'], isNot(first['Authorization']));
    });

    test('each call produces a fresh token regardless of elapsed time', () {
      final nsec = nostr.Keys.generate().nsec;
      var current = DateTime.utc(2026, 7, 21, 12);
      final auth = _auth(nsec: nsec, now: () => current);

      final first = auth.headersFor(_mediaUrl);
      // No elapsed time: still mints fresh.
      final atZero = auth.headersFor(_mediaUrl);
      expect(identical(atZero, first), isFalse);
      expect(atZero['Authorization'], isNot(first['Authorization']));

      // Advance clock: still mints fresh.
      current = current.add(const Duration(seconds: 30));
      final at30 = auth.headersFor(_mediaUrl);
      expect(identical(at30, first), isFalse);
      expect(at30['Authorization'], isNot(first['Authorization']));
    });

    test('non-relay URLs get no headers even with a key', () {
      final nsec = nostr.Keys.generate().nsec;
      final auth = _auth(nsec: nsec);
      expect(auth.headersFor('https://elsewhere.com/media/abc.png'), isEmpty);
      expect(auth.headersFor('$_relayBase/not-media/abc.png'), isEmpty);
    });
  });

  group('relayThumbnailUrls', () {
    final hash = 'ab' * 32;
    final auth = _auth();

    test(
      'maps relay blobs of any format to the WebP, then JPEG, thumbnail',
      () {
        for (final ext in ['.jpg', '.jpeg', '.png', '.webp', '.gif', '']) {
          expect(relayThumbnailUrls('$_relayBase/media/$hash$ext', auth), [
            '$_relayBase/media/$hash.thumb.webp',
            '$_relayBase/media/$hash.thumb.jpg',
          ]);
        }
      },
    );

    test('leaves everything else alone', () {
      for (final url in [
        'https://elsewhere.example/media/$hash.jpg',
        '$_relayBase/media/$hash.thumb.jpg',
        '$_relayBase/media/$hash.thumb.webp',
        '$_relayBase/media/$hash.jpg?v=2',
        '$_relayBase/media/not-a-hash.jpg',
        '$_relayBase/avatars/$hash.jpg',
        '$_relayBase/media/$hash.JPG',
      ]) {
        expect(relayThumbnailUrls(url, auth), isEmpty, reason: url);
        expect(relayVariantUrl(url, auth, MediaVariant.medium), isNull);
      }
    });

    test('names each variant after the original upload', () {
      expect(
        [
          for (final variant in MediaVariant.values)
            relayVariantUrl('$_relayBase/media/$hash.gif', auth, variant),
        ],
        [
          '$_relayBase/media/$hash.emoji.webp',
          '$_relayBase/media/$hash.medium.webp',
          '$_relayBase/media/$hash.large.webp',
        ],
      );
    });

    test('covers a drawn width with the smallest photo variant', () {
      expect(
        [
          for (final width in [1, 1280, 1281, 2560, 2561])
            MediaVariant.covering(width, 4 / 3, dataSaver: false),
        ],
        [
          MediaVariant.medium,
          MediaVariant.medium,
          MediaVariant.large,
          MediaVariant.large,
          null,
        ],
      );
    });

    test('covers a portrait image by its longer side', () {
      // A 1200x4800 upload's medium copy is only 320px wide.
      expect(
        MediaVariant.covering(320, 1 / 4, dataSaver: false),
        MediaVariant.medium,
      );
      expect(
        MediaVariant.covering(630, 1 / 4, dataSaver: false),
        MediaVariant.large,
      );
      expect(MediaVariant.covering(641, 1 / 4, dataSaver: false), isNull);
    });

    test('loads medium for an unknown shape and under data saver', () {
      expect(
        MediaVariant.covering(100, null, dataSaver: false),
        MediaVariant.medium,
      );
      expect(
        MediaVariant.covering(2561, 1 / 4, dataSaver: true),
        MediaVariant.medium,
      );
    });
  });

  group('MediaImageProvider cache identity', () {
    test('equal url + same auth service => equal keys', () {
      final auth = _auth(nsec: nostr.Keys.generate().nsec);
      final client = http.Client();
      addTearDown(client.close);
      final a = MediaImageProvider(url: _mediaUrl, auth: auth, client: client);
      final b = MediaImageProvider(url: _mediaUrl, auth: auth, client: client);
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
    });

    test('different auth service (relay/account switch) => unequal keys', () {
      final client = http.Client();
      addTearDown(client.close);
      final a = MediaImageProvider(
        url: _mediaUrl,
        auth: _auth(nsec: nostr.Keys.generate().nsec),
        client: client,
      );
      final b = MediaImageProvider(
        url: _mediaUrl,
        auth: _auth(nsec: nostr.Keys.generate().nsec),
        client: client,
      );
      expect(a, isNot(equals(b)));
    });

    test('transport client is not part of identity', () {
      final auth = _auth(nsec: nostr.Keys.generate().nsec);
      final c1 = http.Client();
      final c2 = http.Client();
      addTearDown(c1.close);
      addTearDown(c2.close);
      expect(
        MediaImageProvider(url: _mediaUrl, auth: auth, client: c1),
        equals(MediaImageProvider(url: _mediaUrl, auth: auth, client: c2)),
      );
    });
  });

  group('MediaImageProvider fetching', () {
    test('a variant waits briefly while the relay builds it, then loads the '
        'original, and remembers only that the relay has none', () async {
      MediaImageProvider.debugResetMissingVariants();
      MediaImageProvider.debugVariantRetryDelay = Duration.zero;
      addTearDown(
        () => MediaImageProvider.debugVariantRetryDelay = const Duration(
          seconds: 1,
        ),
      );
      final hash = 'cd' * 32;
      final requested = <String>[];
      var emojiBuilds = 1;
      final client = http_testing.MockClient((request) async {
        final suffix = request.url.pathSegments.last.substring(hash.length);
        requested.add(suffix);
        return switch (suffix) {
          '.emoji.webp' when emojiBuilds-- > 0 => http.Response(
            '',
            503,
            headers: {'retry-after': '0'},
          ),
          '.large.webp' => http.Response('', 503),
          '.medium.webp' => http.Response('', 404),
          _ => http.Response.bytes(_pngBytes, 200),
        };
      });
      Future<Uint8List> load(MediaVariant variant) => MediaImageProvider(
        url: '$_relayBase/media/$hash.png',
        auth: _auth(),
        client: client,
        variant: variant,
      ).loadEncodedBytes(cancel: Completer<void>().future);

      expect(await load(MediaVariant.emoji), _pngBytes);
      expect(requested, ['.emoji.webp', '.emoji.webp']);

      // A relay that stays busy gets a short wait, then the original loads.
      requested.clear();
      expect(await load(MediaVariant.large), _pngBytes);
      expect(requested, [...List.filled(3, '.large.webp'), '.png']);

      // The 503 isn't remembered, so the next load asks for the variant again.
      requested.clear();
      await load(MediaVariant.large);
      expect(requested.first, '.large.webp');

      requested.clear();
      expect(await load(MediaVariant.medium), _pngBytes);
      expect(requested, ['.medium.webp', '.png']);

      // The 404 is remembered, so the next load goes straight to the original.
      requested.clear();
      await load(MediaVariant.medium);
      expect(requested, ['.png']);
    });

    test('shows a saved original without waiting on its variant', () async {
      final directory = await Directory.systemTemp.createTemp('media_variant');
      final cache = MediaDiskCache.open(directory);
      addTearDown(() async {
        await cache.dispose();
        await directory.delete(recursive: true);
      });
      final original = '$_relayBase/media/${'ef' * 32}.png';
      await cache.write(original, _pngBytes, immutable: true);
      final requested = <String>[];
      final client = http_testing.MockClient((request) async {
        requested.add(request.url.toString());
        throw const SocketException('offline');
      });

      final bytes = await MediaImageProvider(
        url: original,
        auth: _auth(),
        client: client,
        diskCache: cache,
        variant: MediaVariant.medium,
      ).loadEncodedBytes(cancel: Completer<void>().future);

      expect(bytes, _pngBytes);
      expect(requested, isEmpty);
    });

    test(
      'a variant that fails to decode goes on cooldown, not its original',
      () async {
        MediaImageProvider.debugResetCooldowns();
        addTearDown(MediaImageProvider.debugResetCooldowns);
        final original = '$_relayBase/media/${'b3' * 32}.png';
        final requested = <String>[];
        final client = http_testing.MockClient((request) async {
          requested.add(request.url.toString());
          return request.url.toString() == original
              ? http.Response.bytes(_pngBytes, 200)
              : http.Response('not an image', 200);
        });
        Future<Uint8List> load({MediaVariant? variant}) => MediaImageProvider(
          url: original,
          auth: _auth(),
          client: client,
          variant: variant,
        ).loadEncodedBytes(cancel: Completer<void>().future);

        await expectLater(load(variant: MediaVariant.emoji), throwsA(anything));
        requested.clear();
        await expectLater(
          load(variant: MediaVariant.emoji),
          throwsA(isA<MediaImageCooldownException>()),
        );
        expect(requested, isEmpty);
        expect(await load(), _pngBytes);
        expect(requested, [original]);
      },
    );

    test('saves original bytes a variant URL served as the original', () async {
      final directory = await Directory.systemTemp.createTemp('media_variant');
      final cache = MediaDiskCache.open(directory);
      addTearDown(() async {
        await cache.dispose();
        await directory.delete(recursive: true);
      });
      // Each file is named by its bytes' hash, as the relay names uploads.
      final files = {
        for (final bytes in [_pngBytes, await _square(2), await _square(3)])
          sha256.convert(bytes).toString(): bytes,
      };
      final [pngHash, galleryHash, otherHash] = files.keys.toList();
      final requested = <String>[];
      final client = http_testing.MockClient((request) async {
        requested.add(request.url.toString());
        final path = request.url.path;
        final hash = path.split('/').last.split('.').first;
        // The copy of a2 is in the original's format but resized.
        final bytes = files[hash] ?? files[otherHash]!;
        final type = path.endsWith('.webp') && !path.contains('a2' * 32)
            ? 'image/webp'
            : 'image/png';
        return http.Response.bytes(bytes, 200, headers: {'content-type': type});
      });
      Future<Uint8List> load(String url, {MediaVariant? variant}) =>
          MediaImageProvider(
            url: url,
            auth: _auth(),
            client: client,
            diskCache: cache,
            variant: variant,
          ).loadEncodedBytes(cancel: Completer<void>().future);
      Future<void> settle(String url) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!await cache.contains(url) &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      // The relay served the original's PNG at the medium URL. It is saved
      // once, as the original, which both a pinch and the preview reuse.
      final small = '$_relayBase/media/$pngHash.png';
      await load(small, variant: MediaVariant.medium);
      await settle(small);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        await cache.contains(small.replaceFirst('.png', '.medium.webp')),
        isFalse,
      );
      requested.clear();
      expect(await load(small), _pngBytes);
      expect(await load(small, variant: MediaVariant.medium), _pngBytes);
      expect(requested, isEmpty);

      // A resized copy is not the original, even in the original's format.
      final large = '$_relayBase/media/${'a2' * 32}.png';
      await load(large, variant: MediaVariant.medium);
      await settle(large.replaceFirst('.png', '.medium.webp'));
      expect(await cache.contains(large), isFalse);

      // A WebP original served unchanged has a variant's type, but its bytes
      // match the hash in its URL.
      final webp = '$_relayBase/media/$pngHash.webp';
      await load(webp, variant: MediaVariant.medium);
      await settle(webp);
      expect(await cache.contains(webp), isTrue);
      expect(
        await cache.contains(webp.replaceFirst('.webp', '.medium.webp')),
        isFalse,
      );

      // The background download of the size a saved smaller copy stands in
      // for is saved as the original too.
      final gallery = '$_relayBase/media/$galleryHash.png';
      final galleryLarge = gallery.replaceFirst('.png', '.large.webp');
      await cache.write(
        gallery.replaceFirst('.png', '.medium.webp'),
        files[galleryHash]!,
        immutable: true,
      );
      requested.clear();
      await load(gallery, variant: MediaVariant.large);
      await settle(gallery);
      expect(requested, [galleryLarge]);
      expect(await cache.contains(galleryLarge), isFalse);
    });

    // A prefetch has no disk cache; a background download runs behind a saved
    // smaller copy.
    for (final (name, previewSaves, savedMedium) in [
      ('preview', true, false),
      ('prefetch', false, false),
      ('background', true, true),
    ]) {
      test('a load of the original waits for a $name variant download, and '
          'reuses and saves it when the relay served the original', () async {
        final cache = _MemoryDiskCache();
        final served = '$_relayBase/media/${sha256.convert(_pngBytes)}.png';
        final built = '$_relayBase/media/${'c3' * 32}.png';
        final auth = _auth();
        final requested = <String>[];
        final release = Completer<void>();
        final client = http_testing.MockClient((request) async {
          requested.add(request.url.toString());
          await release.future;
          return http.Response.bytes(_pngBytes, 200);
        });
        Future<Uint8List> load(
          String url, {
          MediaVariant? variant,
          bool saves = true,
        }) => MediaImageProvider(
          url: url,
          auth: auth,
          client: client,
          diskCache: saves ? cache : null,
          variant: variant,
          fullResolution: variant == null,
        ).loadEncodedBytes(cancel: Completer<void>().future);

        if (savedMedium) {
          for (final url in [served, built]) {
            cache.saved[url.replaceFirst('.png', '.medium.webp')] = _pngBytes;
          }
        }
        final previews = [
          for (final url in [served, built])
            load(url, variant: MediaVariant.large, saves: previewSaves),
        ];
        await _until(() => requested.length == 2);
        final originals = [load(served), load(built)];
        // Nothing here waits on real I/O, so this runs both loads up to the
        // point where they need the network.
        await pumpEventQueue();
        expect(requested, everyElement(endsWith('.large.webp')));
        release.complete();
        expect(
          await Future.wait([...previews, ...originals]),
          everyElement(_pngBytes),
        );
        // Only the built copy, whose bytes aren't its original's, needs the
        // original downloaded.
        expect(requested.where((url) => !url.contains('.large.')), [built]);
        await _until(() => cache.saved.containsKey(served));
      });
    }

    test('a load of the original stops waiting for a variant that is being '
        'built or stalls, and never starts once abandoned', () {
      fakeAsync((async) {
        String photo(String byte) => '$_relayBase/media/${byte * 32}.png';
        final (building, stalled, slow, left) = (
          photo('d1'),
          photo('d2'),
          photo('d3'),
          photo('d4'),
        );
        final auth = _auth();
        final requested = <String>[];
        final slowBody = StreamController<List<int>>();
        final client = http_testing.MockClient.streaming((request, _) async {
          final url = request.url.toString();
          requested.add(url);
          if (!url.contains('.medium.')) {
            return http.StreamedResponse(const Stream.empty(), 500);
          }
          if (url.contains('d1d1')) {
            return http.StreamedResponse(const Stream.empty(), 503);
          }
          if (url.contains('d3d3')) {
            return http.StreamedResponse(slowBody.stream, 200);
          }
          return Completer<http.StreamedResponse>().future;
        });
        final leave = Completer<void>();
        void load(String url, {MediaVariant? variant}) =>
            MediaImageProvider(
                  url: url,
                  auth: auth,
                  client: client,
                  variant: variant,
                  fullResolution: variant == null,
                )
                .loadEncodedBytes(
                  cancel: variant == null && url == left
                      ? leave.future
                      : Completer<void>().future,
                )
                .ignore();
        bool started(String url) => requested.contains(url);

        for (final url in [building, stalled, slow, left]) {
          load(url, variant: MediaVariant.medium);
        }
        async.flushMicrotasks();
        for (final url in [building, stalled, slow, left]) {
          load(url);
        }
        async.flushMicrotasks();
        expect(started(building), isTrue);
        expect(started(stalled), isFalse);
        leave.complete();

        // Bytes keep arriving for the slow one, so sharing it still pays.
        for (var second = 0; second < 4; second++) {
          slowBody.add([0]);
          async.elapse(const Duration(seconds: 1));
        }
        expect(started(stalled), isTrue);
        expect(started(slow), isFalse);
        expect(started(left), isFalse);
        async.elapse(const Duration(minutes: 5));
      });
    });

    test('shows a saved copy of another size at once', () async {
      final directory = await Directory.systemTemp.createTemp('media_variant');
      final cache = MediaDiskCache.open(directory);
      addTearDown(() async {
        await cache.dispose();
        await directory.delete(recursive: true);
      });
      final original = '$_relayBase/media/${'5e' * 32}.png';
      String sized(String name) => original.replaceFirst('.png', '.$name.webp');
      await cache.write(sized('medium'), _pngBytes, immutable: true);
      final requested = <String>[];
      final release = Completer<void>();
      final client = http_testing.MockClient((request) async {
        requested.add(request.url.toString());
        await release.future;
        return http.Response.bytes(_pngBytes, 200);
      });
      MediaImageProvider load(MediaVariant variant) => MediaImageProvider(
        url: original,
        auth: _auth(),
        client: client,
        diskCache: cache,
        variant: variant,
      );

      // A wider layout asks for large: the saved medium copy shows while
      // large downloads for the next load.
      expect(
        await load(
          MediaVariant.large,
        ).loadEncodedBytes(cancel: Completer<void>().future),
        _pngBytes,
      );
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (requested.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(requested, [sized('large')]);
      release.complete();
      while (!await cache.contains(sized('large')) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await cache.contains(sized('large')), isTrue);

      // A saved larger copy covers a smaller request as is.
      await cache.remove(sized('medium'));
      requested.clear();
      expect(
        await load(
          MediaVariant.medium,
        ).loadEncodedBytes(cancel: Completer<void>().future),
        _pngBytes,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(requested, isEmpty);
    });

    test('a preview shows any saved size before failing, but a '
        'full-resolution load waits for the original', () async {
      MediaImageProvider.debugResetMissingVariants();
      final directory = await Directory.systemTemp.createTemp('media_variant');
      final cache = MediaDiskCache.open(directory);
      addTearDown(() async {
        await cache.dispose();
        await directory.delete(recursive: true);
      });
      final savedLarge = _gif([10]);
      final requested = <String>[];
      final client = http_testing.MockClient((request) async {
        requested.add(request.url.toString());
        if (request.url.path.endsWith('.medium.webp')) {
          return http.Response('', 404);
        }
        throw const SocketException('offline');
      });
      Future<Uint8List> load(
        String url, {
        MediaVariant? variant,
        bool fullResolution = false,
        bool saved = true,
      }) => MediaImageProvider(
        url: url,
        auth: _auth(),
        client: client,
        diskCache: saved ? cache : null,
        variant: variant,
        fullResolution: fullResolution,
      ).loadEncodedBytes(cancel: Completer<void>().future);

      // Wide enough to need the original, offline, with large saved.
      final wide = '$_relayBase/media/${'c4' * 32}.png';
      await cache.write(
        wide.replaceFirst('.png', '.large.webp'),
        savedLarge,
        immutable: true,
      );
      expect(await load(wide), savedLarge);
      // Offline, and the background refresh put the original on cooldown.
      await expectLater(load(wide, fullResolution: true), throwsA(anything));

      // A remembered 404 still finds the saved large copy.
      final missing = '$_relayBase/media/${'c5' * 32}.png';
      await expectLater(
        load(missing, variant: MediaVariant.medium, saved: false),
        throwsA(isA<SocketException>()),
      );
      await cache.write(
        missing.replaceFirst('.png', '.large.webp'),
        savedLarge,
        immutable: true,
      );
      requested.clear();
      expect(await load(missing, variant: MediaVariant.medium), savedLarge);
      expect(requested, isNot(contains(endsWith('.medium.webp'))));
    });

    test('a fallback after a 404 shares the original download with a '
        'full-resolution load, whichever starts first', () async {
      MediaImageProvider.debugResetMissingVariants();
      final auth = _auth();
      for (final fallbackFirst in [true, false]) {
        final original =
            '$_relayBase/media/${(fallbackFirst ? 'd6' : 'd7') * 32}.png';
        final requested = <String>[];
        final release = Completer<void>();
        final client = http_testing.MockClient((request) async {
          requested.add(request.url.toString());
          if (request.url.path.endsWith('.medium.webp')) {
            return http.Response('', 404);
          }
          await release.future;
          return http.Response.bytes(_pngBytes, 200);
        });
        Future<Uint8List> load({MediaVariant? variant}) => MediaImageProvider(
          url: original,
          auth: auth,
          client: client,
          variant: variant,
          fullResolution: variant == null,
        ).loadEncodedBytes(cancel: Completer<void>().future);
        Future<void> originalRequested() async {
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (!requested.contains(original) &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }

        final first = load(variant: fallbackFirst ? MediaVariant.medium : null);
        await originalRequested();
        final second = load(
          variant: fallbackFirst ? null : MediaVariant.medium,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        release.complete();
        expect(await first, _pngBytes);
        expect(await second, _pngBytes);
        expect(
          requested.where((url) => url == original),
          hasLength(1),
          reason: 'fallbackFirst: $fallbackFirst',
        );
      }
    });

    test('a smaller saved copy repaints once the requested size '
        'downloads', () async {
      final directory = await Directory.systemTemp.createTemp('media_variant');
      final cache = MediaDiskCache.open(directory);
      addTearDown(() async {
        await cache.dispose();
        await directory.delete(recursive: true);
      });
      final original = '$_relayBase/media/${'e8' * 32}.png';
      await cache.write(
        original.replaceFirst('.png', '.medium.webp'),
        _pngBytes,
        immutable: true,
      );
      final large = await _square(4);
      final release = Completer<void>();
      final client = http_testing.MockClient((request) async {
        await release.future;
        return http.Response.bytes(
          large,
          200,
          headers: {'content-type': 'image/webp'},
        );
      });
      final widths = <int>[];
      final stream = MediaImageProvider(
        url: original,
        auth: _auth(),
        client: client,
        diskCache: cache,
        variant: MediaVariant.large,
      ).resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener(
        (image, _) => widths.add(image.image.width),
      );
      stream.addListener(listener);
      addTearDown(() => stream.removeListener(listener));
      Future<void> waitFor(int frames) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (widths.length < frames && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      await waitFor(1);
      expect(widths, [1]);
      release.complete();
      await waitFor(2);
      expect(widths, [1, 4]);
    });

    test('a stand-in off screen takes the sharper copy, and a failed one '
        'retries when shown again', () async {
      final directory = await Directory.systemTemp.createTemp('media_variant');
      final cache = MediaDiskCache.open(directory);
      addTearDown(() async {
        await cache.dispose();
        await directory.delete(recursive: true);
      });
      var now = DateTime(2026, 12, 14);
      MediaImageProvider.debugNow = () => now;
      addTearDown(() => MediaImageProvider.debugNow = DateTime.now);
      final large = await _square(4);
      for (final failFirst in [false, true]) {
        final original =
            '$_relayBase/media/${(failFirst ? 'ea' : 'e9') * 32}.png';
        await cache.write(
          original.replaceFirst('.png', '.medium.webp'),
          _pngBytes,
          immutable: true,
        );
        var requests = 0;
        final release = Completer<void>();
        final client = http_testing.MockClient((request) async {
          requests++;
          await release.future;
          if (failFirst && requests == 1) return http.Response('', 500);
          return http.Response.bytes(
            large,
            200,
            headers: {'content-type': 'image/webp'},
          );
        });
        final provider = MediaImageProvider(
          url: original,
          auth: _auth(),
          client: client,
          diskCache: cache,
          variant: MediaVariant.large,
        );
        final stream = provider.resolve(ImageConfiguration.empty);
        Future<List<int>> show(int frames) async {
          final widths = <int>[];
          final listener = ImageStreamListener(
            (image, _) => widths.add(image.image.width),
          );
          stream.addListener(listener);
          addTearDown(() => stream.removeListener(listener));
          await _until(() => widths.length >= frames);
          return widths;
        }

        // The medium shows, then scrolls away before large arrives.
        final shown = ImageStreamListener((_, _) {});
        stream.addListener(shown);
        await _until(() => requests == 1);
        stream.removeListener(shown);
        release.complete();
        if (failFirst) {
          // The failure puts the URL on cooldown just before the stand-in
          // marks itself for a retry.
          final largeUrl = original.replaceFirst('.png', '.large.webp');
          await _until(
            () => MediaImageProvider.debugCooldownUrls.contains(largeUrl),
          );
          await Future<void>.delayed(const Duration(milliseconds: 10));
          // Shown again after the cooldown, it retries.
          now = now.add(const Duration(hours: 1));
          expect(await show(2), [1, 4], reason: 'retried');
          expect(requests, 2);
        } else {
          // Probing the current frame starts nothing when no retry waits.
          await _until(() {
            int? width;
            final probe = ImageStreamListener((image, _) {
              width = image.image.width;
            });
            stream
              ..addListener(probe)
              ..removeListener(probe);
            return width == 4;
          });
          expect(await show(1), [4], reason: 'kept off screen');
          expect(requests, 1);
        }
      }
    });

    test('a stand-in whose requested size the relay lacks takes the '
        'original', () async {
      MediaImageProvider.debugResetMissingVariants();
      final directory = await Directory.systemTemp.createTemp('media_variant');
      final cache = MediaDiskCache.open(directory);
      addTearDown(() async {
        await cache.dispose();
        await directory.delete(recursive: true);
      });
      final original = '$_relayBase/media/${'eb' * 32}.png';
      await cache.write(
        original.replaceFirst('.png', '.medium.webp'),
        _pngBytes,
        immutable: true,
      );
      final large = await _square(4);
      final requested = <String>[];
      final client = http_testing.MockClient((request) async {
        requested.add(request.url.path);
        if (request.url.path.endsWith('.large.webp')) {
          return http.Response('', 404);
        }
        return http.Response.bytes(
          large,
          200,
          headers: {'content-type': 'image/png'},
        );
      });
      Future<List<int>> show(int frames) async {
        final widths = <int>[];
        final stream = MediaImageProvider(
          url: original,
          auth: _auth(),
          client: client,
          diskCache: cache,
          variant: MediaVariant.large,
        ).resolve(ImageConfiguration.empty);
        final listener = ImageStreamListener(
          (image, _) => widths.add(image.image.width),
        );
        stream.addListener(listener);
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (widths.length < frames && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        stream.removeListener(listener);
        return widths;
      }

      expect(await show(2), [1, 4]);
      expect(requested, [endsWith('.large.webp'), endsWith('.png')]);
      // A later load reads the saved original without asking for the
      // missing variant again.
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
      expect(await show(1), [4]);
      expect(requested, hasLength(2));
    });

    test('a load joining an original download shows the bytes already '
        'loaded', () async {
      MediaImageProvider.debugResetMissingVariants();
      final original = '$_relayBase/media/${'d8' * 32}.png';
      final auth = _auth();
      final release = Completer<void>();
      final requested = <String>[];
      final client = _StreamingClient((request) async {
        requested.add(request.url.path);
        if (request.url.path.endsWith('.medium.webp')) {
          return http.StreamedResponse(const Stream.empty(), 404);
        }
        Stream<List<int>> body() async* {
          yield _pngBytes.sublist(0, 10);
          await release.future;
          yield _pngBytes.sublist(10);
        }

        return http.StreamedResponse(
          body(),
          200,
          contentLength: _pngBytes.length,
        );
      });
      MediaImageProvider provider({MediaVariant? variant}) =>
          MediaImageProvider(
            url: original,
            auth: auth,
            client: client,
            variant: variant,
            fullResolution: variant == null,
          );
      final firstChunk = Completer<void>();
      final pinch = provider().resolve(ImageConfiguration.empty);
      final pinchListener = ImageStreamListener(
        (image, _) => image.dispose(),
        onChunk: (_) {
          if (!firstChunk.isCompleted) firstChunk.complete();
        },
      );
      pinch.addListener(pinchListener);
      await firstChunk.future.timeout(const Duration(seconds: 5));

      // The variant is missing, so this load joins the pinch's download.
      final joined = Completer<int>();
      final fallback = provider(
        variant: MediaVariant.medium,
      ).resolve(ImageConfiguration.empty);
      final fallbackListener = ImageStreamListener(
        (image, _) => image.dispose(),
        onChunk: (event) {
          if (!joined.isCompleted) joined.complete(event.cumulativeBytesLoaded);
        },
      );
      fallback.addListener(fallbackListener);
      final loaded = await joined.future.timeout(const Duration(seconds: 5));
      expect(loaded, 10);

      release.complete();
      await _wait(fallback);
      pinch.removeListener(pinchListener);
      fallback.removeListener(fallbackListener);
      expect(requested.where((path) => path.endsWith('.png')), hasLength(1));
      PaintingBinding.instance.imageCache.clear();
    });

    test('a background download of the original shares it with a '
        'full-resolution load, whichever starts first', () async {
      final auth = _auth();
      for (final refreshFirst in [true, false]) {
        final directory = await Directory.systemTemp.createTemp('media_orig');
        final cache = MediaDiskCache.open(directory);
        addTearDown(() async {
          await cache.dispose();
          await directory.delete(recursive: true);
        });
        final original =
            '$_relayBase/media/${(refreshFirst ? 'f6' : 'f7') * 32}.png';
        // Only the large copy is saved; this preview needs the original.
        await cache.write(
          original.replaceFirst('.png', '.large.webp'),
          _pngBytes,
          immutable: true,
        );
        final requested = <String>[];
        final release = Completer<void>();
        final client = http_testing.MockClient((request) async {
          requested.add(request.url.toString());
          await release.future;
          return http.Response.bytes(_pngBytes, 200);
        });
        Future<Uint8List> load({required bool fullResolution}) =>
            MediaImageProvider(
              url: original,
              auth: auth,
              client: client,
              diskCache: cache,
              fullResolution: fullResolution,
            ).loadEncodedBytes(cancel: Completer<void>().future);
        Future<void> originalRequested() async {
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (!requested.contains(original) &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }

        final Future<Uint8List> pinch;
        if (refreshFirst) {
          // The preview shows the large copy and fetches the original behind
          // it; the pinch comes while that download is open.
          expect(await load(fullResolution: false), _pngBytes);
          await originalRequested();
          pinch = load(fullResolution: true);
        } else {
          pinch = load(fullResolution: true);
          await originalRequested();
          expect(await load(fullResolution: false), _pngBytes);
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        release.complete();
        expect(await pinch, _pngBytes);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(
          requested.where((url) => url == original),
          hasLength(1),
          reason: 'refreshFirst: $refreshFirst',
        );
      }
    });

    test(
      'a URL without a variant to load shares downloads and cooldowns',
      () async {
        MediaImageProvider.debugResetCooldowns();
        addTearDown(MediaImageProvider.debugResetCooldowns);
        const url = 'https://example.test/photo.png';
        var status = 200;
        final requested = <String>[];
        final release = Completer<void>();
        final client = http_testing.MockClient((request) async {
          requested.add(request.url.toString());
          await release.future;
          return status == 200
              ? http.Response.bytes(_pngBytes, 200)
              : http.Response('', status);
        });
        final auth = _auth();
        MediaImageProvider load(MediaVariant? variant) => MediaImageProvider(
          url: url,
          auth: auth,
          client: client,
          variant: variant,
        );

        final loads = [
          load(
            MediaVariant.medium,
          ).loadEncodedBytes(cancel: Completer<void>().future),
          load(null).loadEncodedBytes(cancel: Completer<void>().future),
        ];
        release.complete();
        expect(await Future.wait(loads), [_pngBytes, _pngBytes]);
        expect(requested, [url]);

        status = 500;
        await expectLater(
          load(null).loadEncodedBytes(cancel: Completer<void>().future),
          throwsA(isA<NetworkImageLoadException>()),
        );
        await expectLater(
          load(
            MediaVariant.medium,
          ).loadEncodedBytes(cancel: Completer<void>().future),
          throwsA(isA<MediaImageCooldownException>()),
        );
        expect(requested, [url, url]);
      },
    );

    test(
      'oversized image streams abort before decode and preserve the client',
      () async {
        for (final declared in [true, false]) {
          var cancelled = false;
          var aborted = false;
          var delivered = false;
          final controller = StreamController<List<int>>(
            onCancel: () => cancelled = true,
          );
          final client = _StreamingClient((request) async {
            if (request.url.path.endsWith('valid.png')) {
              return http.StreamedResponse(Stream.value(_pngBytes), 200);
            }
            (request as http.AbortableRequest).abortTrigger!.then((_) {
              aborted = true;
            });
            // Never finish: the loader must stop as soon as the cap is crossed.
            controller.add(Uint8List(MediaImageProvider.maxResponseBytes));
            controller.add([0]);
            return http.StreamedResponse(
              controller.stream,
              200,
              contentLength: declared
                  ? MediaImageProvider.maxResponseBytes + 1
                  : null,
            );
          });
          final provider = MediaImageProvider(
            url: 'https://avatar.example/$declared.png',
            auth: _auth(),
            client: client,
            onBytesLoaded: (_) => delivered = true,
          );
          final error = await _waitError(
            provider.resolve(ImageConfiguration.empty),
          ).timeout(const Duration(seconds: 2));
          expect(error, isA<ResponseTooLargeException>());
          expect(cancelled, isTrue);
          expect(aborted, isTrue);
          expect(delivered, isFalse);
          await controller.close();
          await _wait(
            MediaImageProvider(
              url: 'https://avatar.example/valid.png',
              auth: _auth(),
              client: client,
            ).resolve(ImageConfiguration.empty),
          );
          PaintingBinding.instance.imageCache.clear();
        }
      },
    );

    test('reports only bytes that decoded to observers', () async {
      final client = http_testing.MockClient((request) async {
        if (request.url.path.endsWith('broken.png')) {
          return http.Response('<html>error</html>', 200);
        }
        // Opens a codec, then fails its first frame.
        if (request.url.path.endsWith('truncated.png')) {
          return http.Response.bytes(_pngBytes.sublist(0, 41), 200);
        }
        return http.Response.bytes(_pngBytes, 200);
      });
      final delivered = <String>[];
      MediaImageProvider provider(String url) => MediaImageProvider(
        url: url,
        auth: _auth(),
        client: client,
        onBytesLoaded: (_) => delivered.add(url),
      );
      for (final name in ['broken', 'truncated']) {
        expect(
          await _waitError(
            provider(
              'https://emoji.example/$name.png',
            ).resolve(ImageConfiguration.empty),
          ),
          isNotNull,
        );
      }
      await _wait(
        provider(
          'https://emoji.example/ok.png',
        ).resolve(ImageConfiguration.empty),
      );
      expect(delivered, ['https://emoji.example/ok.png']);
      PaintingBinding.instance.imageCache.clear();
    });

    test('resolves one fetch for repeated resolves of the same key', () async {
      var fetches = 0;
      final client = http_testing.MockClient((request) async {
        fetches += 1;
        return http.Response.bytes(_pngBytes, 200);
      });
      final auth = _auth(nsec: nostr.Keys.generate().nsec);

      for (var i = 0; i < 3; i++) {
        final provider = MediaImageProvider(
          url: _mediaUrl,
          auth: auth,
          client: client,
        );
        final completer = provider.resolve(ImageConfiguration.empty);
        await _wait(completer);
      }
      expect(fetches, 1);
    });

    test(
      'abandoning a load another consumer still waits for keeps it cached',
      () async {
        var fetches = 0;
        var aborted = false;
        final response = Completer<void>();
        final client = _StreamingClient((request) async {
          fetches += 1;
          (request as http.AbortableRequest).abortTrigger!.then((_) {
            if (!response.isCompleted) aborted = true;
          });
          await response.future;
          return http.StreamedResponse(Stream.value(_pngBytes), 200);
        });
        final provider = MediaImageProvider(
          url: _mediaUrl,
          auth: _auth(),
          client: client,
        );
        const config = ImageConfiguration.empty;
        final cell = provider.resolve(config);
        final cellListener = ImageStreamListener((_, _) {});
        cell.addListener(cellListener);
        final prefetch = provider.resolve(config);
        final loaded = Completer<void>();
        final prefetchListener = ImageStreamListener((image, _) {
          image.dispose();
          if (!loaded.isCompleted) loaded.complete();
        });
        prefetch.addListener(prefetchListener);

        // The cell scrolls away while the prefetch still wants the image.
        cell.removeListener(cellListener);
        abandonPendingImage(cell, provider, config);
        response.complete();
        await loaded.future.timeout(const Duration(seconds: 2));
        prefetch.removeListener(prefetchListener);

        expect(aborted, isFalse);
        expect(
          PaintingBinding.instance.imageCache.containsKey(provider),
          isTrue,
        );
        await _wait(provider.resolve(config));
        expect(fetches, 1);
      },
    );

    testWidgets('a chat photo retries after disposal during a disk miss', (
      tester,
    ) async {
      final cache = _HeldMiss();
      var downloads = 0;
      final client = http_testing.MockClient((_) async {
        downloads++;
        return http.Response.bytes(_pngBytes, 200);
      });
      final row = ProviderScope(
        overrides: [
          mediaGetAuthServiceProvider.overrideWithValue(_auth()),
          mediaHttpClientProvider.overrideWithValue(client),
          mediaDiskCacheProvider.overrideWithValue(cache),
        ],
        child: const MaterialApp(
          home: MediaImage(
            url: 'https://example.org/row.png',
            decodeWidth: 240,
          ),
        ),
      );
      await tester.pumpWidget(row);
      await tester.pump();
      expect(cache.lookup.isCompleted, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      cache.release.complete();
      await tester.pump();
      expect(downloads, 0);

      for (var visit = 1; visit <= 2; visit++) {
        await tester.pumpWidget(row);
        final painted = find.byWidgetPredicate(
          (w) => w is RawImage && w.image != null,
        );
        for (var i = 0; i < 100 && painted.evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(painted, findsOneWidget);
        expect(downloads, visit);
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
      }
    });

    test('a viewer can retry after leaving during a disk lookup', () async {
      final cache = _HeldMiss();
      var downloads = 0;
      final photo = MediaImageProvider(
        url: _mediaUrl,
        auth: _auth(),
        client: http_testing.MockClient((_) async {
          downloads++;
          return http.Response.bytes(_pngBytes, 200);
        }),
        diskCache: cache,
        fullResolution: true,
      );
      final left = Completer<void>();
      final first = photo.loadEncodedBytes(cancel: left.future);
      await cache.lookup.future;
      left.complete();
      await pumpEventQueue();
      cache.release.complete();
      await expectLater(first, throwsA(isA<FetchCancelledException>()));
      expect(downloads, 0);
      expect(
        await photo.loadEncodedBytes(cancel: Completer<void>().future),
        _pngBytes,
      );
      expect(downloads, 1);
    });

    test('abandoning a load nobody else waits for aborts it', () async {
      final started = Completer<void>();
      final aborted = Completer<void>();
      final client = _StreamingClient((request) async {
        started.complete();
        (request as http.AbortableRequest).abortTrigger!.then((_) {
          if (!aborted.isCompleted) aborted.complete();
        });
        await aborted.future;
        throw http.RequestAbortedException(request.url);
      });
      final provider = MediaImageProvider(
        url: _mediaUrl,
        auth: _auth(),
        client: client,
      );
      final stream = provider.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener((_, _) {});
      stream.addListener(listener);
      await started.future.timeout(const Duration(seconds: 2));
      stream.removeListener(listener);
      abandonPendingImage(stream, provider, ImageConfiguration.empty);
      await aborted.future.timeout(const Duration(seconds: 2));
      expect(
        PaintingBinding.instance.imageCache.containsKey(provider),
        isFalse,
      );
    });

    test('one URL shown at two decode sizes downloads once', () async {
      var fetches = 0;
      final response = Completer<void>();
      final client = http_testing.MockClient((request) async {
        fetches += 1;
        await response.future;
        return http.Response.bytes(_pngBytes, 200);
      });
      final auth = _auth(nsec: nostr.Keys.generate().nsec);
      ImageStream resolveAt(int width) => ResizeImage(
        MediaImageProvider(url: _mediaUrl, auth: auth, client: client),
        width: width,
      ).resolve(ImageConfiguration.empty);

      final small = _wait(resolveAt(40));
      final large = _wait(resolveAt(120));
      await pumpEventQueue();
      response.complete();
      await Future.wait([small, large]);

      expect(fetches, 1);
    });

    test(
      'a download shared by two sizes outlives one abandoned size',
      () async {
        var fetches = 0;
        var aborts = 0;
        final response = Completer<void>();
        final client = _StreamingClient((request) async {
          fetches += 1;
          final trigger = (request as http.AbortableRequest).abortTrigger!;
          unawaited(
            trigger.then((_) {
              if (!response.isCompleted) aborts += 1;
            }),
          );
          await Future.any([response.future, trigger]);
          if (!response.isCompleted) {
            throw http.RequestAbortedException(request.url);
          }
          return http.StreamedResponse(Stream.value(_pngBytes), 200);
        });
        final auth = _auth(nsec: nostr.Keys.generate().nsec);
        final base = MediaImageProvider(
          url: _mediaUrl,
          auth: auth,
          client: client,
        );
        const config = ImageConfiguration.empty;
        final smallProvider = ResizeImage(base, width: 40);
        final largeProvider = ResizeImage(base, width: 120);
        final small = smallProvider.resolve(config);
        final smallListener = ImageStreamListener((_, _) {});
        small.addListener(smallListener);
        final largeDone = _wait(largeProvider.resolve(config));
        await pumpEventQueue();

        small.removeListener(smallListener);
        abandonPendingImage(small, smallProvider, config);
        await pumpEventQueue();
        expect(aborts, 0);
        response.complete();
        await largeDone.timeout(const Duration(seconds: 2));
        expect(fetches, 1);
        expect(aborts, 0);
        expect(MediaImageProvider.debugCooldownUrls, isEmpty);
      },
    );

    test('sends auth headers with the fetch', () async {
      Map<String, String>? seen;
      final client = http_testing.MockClient((request) async {
        seen = request.headers;
        return http.Response.bytes(_pngBytes, 200);
      });
      final auth = _auth(nsec: nostr.Keys.generate().nsec);
      final provider = MediaImageProvider(
        url: _mediaUrl,
        auth: auth,
        client: client,
      );
      await _wait(provider.resolve(ImageConfiguration.empty));
      expect(seen?['Authorization'], startsWith('Nostr '));
    });

    test(
      'a slow body that keeps arriving outlives the stall timeout',
      () async {
        const gap = Duration(milliseconds: 60);
        final client = _StreamingClient((request) async {
          // Honor the abort trigger the way the real IO client does.
          var aborted = false;
          (request as http.AbortableRequest).abortTrigger!.then((_) {
            aborted = true;
          });
          Stream<List<int>> trickle() async* {
            for (var i = 0; i < _pngBytes.length; i += 12) {
              await Future<void>.delayed(gap);
              if (aborted) throw http.RequestAbortedException(request.url);
              yield _pngBytes.sublist(i, (i + 12).clamp(0, _pngBytes.length));
            }
          }

          return http.StreamedResponse(trickle(), 200);
        });
        final stopwatch = Stopwatch()..start();
        await _wait(
          MediaImageProvider(
            url: _mediaUrl,
            auth: _auth(),
            client: client,
            stallTimeout: gap * 2.5,
          ).resolve(ImageConfiguration.empty),
        ).timeout(const Duration(seconds: 5));
        // The whole body took several stall windows; only gaps are bounded.
        expect(stopwatch.elapsed, greaterThan(gap * 5));
      },
    );

    test('a body that never ends is aborted at the fetch cap', () async {
      final client = _StreamingClient((request) async {
        var aborted = false;
        (request as http.AbortableRequest).abortTrigger!.then((_) {
          aborted = true;
        });
        Stream<List<int>> endless() async* {
          while (true) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            if (aborted) throw http.RequestAbortedException(request.url);
            yield const [0];
          }
        }

        return http.StreamedResponse(endless(), 200);
      });
      final error = await _waitError(
        MediaImageProvider(
          url: _mediaUrl,
          auth: _auth(),
          client: client,
          stallTimeout: const Duration(seconds: 5),
          maxFetchDuration: const Duration(milliseconds: 200),
        ).resolve(ImageConfiguration.empty),
      ).timeout(const Duration(seconds: 3));
      expect(error, isA<http.RequestAbortedException>());
    });

    test('failed URL is not refetched until cooldown elapses', () async {
      var fetches = 0;
      final client = http_testing.MockClient((request) async {
        fetches += 1;
        return http.Response('rate limited', 429);
      });
      final auth = _auth(nsec: nostr.Keys.generate().nsec);
      var current = DateTime.utc(2026, 7, 21, 12);
      MediaImageProvider.debugNow = () => current;

      Future<Object?> attempt() async {
        final provider = MediaImageProvider(
          url: _mediaUrl,
          auth: auth,
          client: client,
        );
        return _waitError(provider.resolve(ImageConfiguration.empty));
      }

      expect(await attempt(), isA<NetworkImageLoadException>());
      expect(fetches, 1);

      // Within cooldown: suppressed, no network call.
      expect(await attempt(), isA<MediaImageCooldownException>());
      expect(fetches, 1);

      // After cooldown: retried.
      current = current.add(const Duration(seconds: 31));
      expect(await attempt(), isA<NetworkImageLoadException>());
      expect(fetches, 2);
    });

    test(
      'honors Retry-After on 429 (capped) without reading the body',
      () async {
        var fetches = 0;
        // A body that never ends: the error must not wait for it.
        Stream<List<int>> endless() async* {
          while (true) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            yield const [0];
          }
        }

        final client = _StreamingClient((request) async {
          fetches += 1;
          return http.StreamedResponse(
            endless(),
            429,
            headers: {'retry-after': '120'},
          );
        });
        final auth = _auth(nsec: nostr.Keys.generate().nsec);
        var current = DateTime.utc(2026, 7, 21, 12);
        MediaImageProvider.debugNow = () => current;

        Future<Object?> attempt() async {
          final provider = MediaImageProvider(
            url: _mediaUrl,
            auth: auth,
            client: client,
          );
          return _waitError(provider.resolve(ImageConfiguration.empty));
        }

        final error = await attempt().timeout(const Duration(seconds: 3));
        expect(error, isA<NetworkImageLoadException>());
        expect(fetches, 1);

        current = current.add(const Duration(seconds: 60));
        expect(await attempt(), isA<MediaImageCooldownException>());
        expect(fetches, 1);

        current = current.add(const Duration(seconds: 61));
        await attempt();
        expect(fetches, 2);
      },
    );
  });

  group('stalls', () {
    // Each row stalls at a different point; both must abort at the stall
    // timeout, well before the fetch cap, and put the URL on cooldown.
    final rows =
        <
          String,
          Future<http.StreamedResponse> Function(
            http.BaseRequest request,
            Future<void> aborted,
          )
        >{
          'headers never arrive': (request, aborted) async {
            await aborted;
            throw http.RequestAbortedException(request.url);
          },
          'the body stops partway': (request, aborted) async {
            Stream<List<int>> body() async* {
              yield _pngBytes.sublist(0, 8);
              await aborted;
              throw http.RequestAbortedException(request.url);
            }

            return http.StreamedResponse(body(), 200);
          },
        };
    for (final MapEntry(key: name, value: respond) in rows.entries) {
      test('a silent connection is aborted when $name', () async {
        final client = _StreamingClient(
          (request) => respond(
            request,
            (request as http.AbortableRequest).abortTrigger!,
          ),
        );
        final stopwatch = Stopwatch()..start();
        final error = await _waitError(
          MediaImageProvider(
            url: _mediaUrl,
            auth: _auth(),
            client: client,
            stallTimeout: const Duration(milliseconds: 150),
            maxFetchDuration: const Duration(seconds: 30),
          ).resolve(ImageConfiguration.empty),
        ).timeout(const Duration(seconds: 5));
        expect(error, isA<http.RequestAbortedException>());
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
        expect(MediaImageProvider.debugCooldownUrls, [_mediaUrl]);
      });
    }
  });

  testWidgets('an image that leaves before it loads stops downloading, '
      'unless another widget still shows it', (tester) async {
    var aborted = false;
    var requests = 0;
    final client = _StreamingClient((request) async {
      requests += 1;
      // A slow link: the body has started but does not finish in this test.
      final body = StreamController<List<int>>()..add(const [0]);
      (request as http.AbortableRequest).abortTrigger!.then((_) {
        aborted = true;
        body
          ..addError(http.RequestAbortedException(request.url))
          ..close();
      });
      return http.StreamedResponse(body.stream, 200);
    });
    final shown = ValueNotifier(2);
    addTearDown(shown.dispose);
    // A fast fling: the scrollable asks images to defer loading.
    final flinging = ValueNotifier(true);
    addTearDown(flinging.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaGetAuthServiceProvider.overrideWithValue(_auth()),
          mediaHttpClientProvider.overrideWithValue(client),
        ],
        child: MaterialApp(
          home: ListenableBuilder(
            listenable: Listenable.merge([shown, flinging]),
            builder: (_, _) => SingleChildScrollView(
              physics: flinging.value ? const _DeferringPhysics() : null,
              child: Column(
                children: [
                  for (var i = 0; i < shown.value; i++)
                    const SizedBox.square(
                      dimension: 40,
                      child: MediaImage(url: _mediaUrl),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 3; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
    }

    await settle();
    // Nothing downloads while the fling defers loading.
    expect(requests, 0);

    flinging.value = false;
    await settle();
    // Both copies share one download.
    expect(requests, 1);

    // One copy scrolls away; the other still shows the image.
    shown.value = 1;
    await settle();
    expect(aborted, isFalse);

    // The last one leaves: the download stops, and the URL itself did not
    // fail, so it is not put on cooldown.
    shown.value = 0;
    await settle();
    expect(aborted, isTrue);
    expect(MediaImageProvider.debugCooldownUrls, isEmpty);
  });
}

Future<void> _wait(ImageStream stream) {
  final done = Completer<void>();
  late final ImageStreamListener listener;
  listener = ImageStreamListener(
    (image, sync) {
      image.dispose();
      stream.removeListener(listener);
      if (!done.isCompleted) done.complete();
    },
    onError: (error, stack) {
      stream.removeListener(listener);
      if (!done.isCompleted) done.completeError(error, stack);
    },
  );
  stream.addListener(listener);
  return done.future;
}

Future<Object?> _waitError(ImageStream stream) async {
  try {
    await _wait(stream);
    return null;
  } catch (e) {
    return e;
  }
}

class _StreamingClient extends http.BaseClient {
  _StreamingClient(this.respond);
  final Future<http.StreamedResponse> Function(http.BaseRequest) respond;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      respond(request);
}

/// Physics that always recommend deferring image loads, as during a fling.
class _DeferringPhysics extends ScrollPhysics {
  const _DeferringPhysics({super.parent});

  @override
  _DeferringPhysics applyTo(ScrollPhysics? ancestor) =>
      _DeferringPhysics(parent: buildParent(ancestor));

  @override
  bool recommendDeferredLoading(
    double velocity,
    ScrollMetrics metrics,
    BuildContext context,
  ) => true;
}

class _HeldMiss extends _MemoryDiskCache {
  final lookup = Completer<void>();
  final release = Completer<void>();

  @override
  Future<MediaDiskCacheHit?> read(String url) async {
    if (!lookup.isCompleted) lookup.complete();
    await release.future;
    return null;
  }
}
