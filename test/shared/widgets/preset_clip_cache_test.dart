import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:buzz/shared/relay/media_disk_cache.dart';
import 'package:buzz/shared/widgets/preset_clip_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final clipUrl = Uri.parse(
    'https://dwwgwmfqqjotj.cloudfront.net/avatars/20260925T154625166Z/hevc/gloopies/gloopies-13.mp4',
  );
  final clip = Uint8List.fromList(List.filled(1024, 7));
  late Directory directory;
  late MediaDiskCache disk;
  late List<Uri> requests;

  PresetClipCache clips({String type = 'video/mp4', int status = 200}) =>
      PresetClipCache(
        disk,
        MockClient((request) async {
          requests.add(request.url);
          return http.Response.bytes(
            clip,
            status,
            headers: {'content-type': type},
          );
        }),
      );

  group('with a saving cache', () {
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('preset_clip_cache');
      disk = MediaDiskCache.open(directory);
      requests = [];
    });

    tearDown(() async {
      await disk.dispose();
      await directory.delete(recursive: true);
    });

    test('a second open reads the saved file without a request', () async {
      // The first open streams the clip; the download saves it meanwhile.
      expect(await clips().file(clipUrl), isNull);
      await clips().fill(clipUrl);
      expect(requests, [clipUrl]);

      // A later open, even from a new cache object, reads the file.
      final saved = await clips().file(clipUrl);
      expect(await saved!.readAsBytes(), clip);
      expect(saved.path, endsWith('.mp4'));
      expect(requests, [clipUrl]);
    });

    test('downloads one clip at a time', () async {
      final other = clipUrl.replace(
        path: clipUrl.path.replaceFirst('gloopies-13', 'gloopies-2'),
      );
      final sent = Completer<void>();
      final first = Completer<void>();
      final cache = PresetClipCache(
        disk,
        MockClient((request) async {
          requests.add(request.url);
          if (request.url == clipUrl) {
            sent.complete();
            await first.future;
          }
          return http.Response.bytes(
            clip,
            200,
            headers: {'content-type': 'video/mp4'},
          );
        }),
      );
      final both = Future.wait([cache.fill(clipUrl), cache.fill(other)]);
      await sent.future;
      // Gives the second fill time to send, which it must not.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, [clipUrl]);
      first.complete();
      await both;
      expect(requests, [clipUrl, other]);
      expect(await disk.contains(clipUrl.toString()), isTrue);
      expect(await disk.contains(other.toString()), isTrue);
    });

    test('overlapping fills of one clip send one request', () async {
      // Avatars showing one clip join its pending fill, even one that fails.
      final sent = Completer<void>();
      final reply = Completer<void>();
      final cache = PresetClipCache(
        disk,
        MockClient((request) async {
          requests.add(request.url);
          if (!sent.isCompleted) sent.complete();
          await reply.future;
          return http.Response('', 503);
        }),
      );
      final first = cache.fill(clipUrl);
      await sent.future;
      final rest = [cache.fill(clipUrl), cache.fill(clipUrl)];
      reply.complete();
      await Future.wait([first, ...rest]);
      expect(requests, [clipUrl]);

      // A later play retries.
      await cache.fill(clipUrl);
      expect(requests, [clipUrl, clipUrl]);
    });

    test('saves only a successful video response', () async {
      await clips(status: 403, type: 'application/xml').fill(clipUrl);
      await clips(type: 'text/html').fill(clipUrl);
      expect(await disk.contains(clipUrl.toString()), isFalse);
    });
  });

  test('downloads nothing when the cache cannot save', () async {
    final sent = <Uri>[];
    final unsaved = MediaDiskCache.open(null);
    addTearDown(unsaved.dispose);
    final cache = PresetClipCache(
      unsaved,
      MockClient((request) async {
        sent.add(request.url);
        return http.Response.bytes(
          clip,
          200,
          headers: {'content-type': 'video/mp4'},
        );
      }),
    );
    expect(await cache.file(clipUrl), isNull);
    await cache.fill(clipUrl);
    expect(sent, isEmpty);
  });
}
