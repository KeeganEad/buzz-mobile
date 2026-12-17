import 'dart:async';
import 'dart:typed_data';

import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../shared/relay/media_auth.dart';
import '../../shared/relay/media_image.dart';

/// Older senders omitted duration. Relay MP4s are fast-start, so the movie
/// header precedes the audio. Never prepare a player or fetch external links.
final voiceNoteDurationProvider = FutureProvider.autoDispose
    .family<Duration?, String>((ref, url) async {
      final auth = ref.watch(mediaGetAuthServiceProvider);
      if (!auth.isRelayMediaUrl(url)) return null;
      final uri = Uri.parse(url);
      if (!RegExp(r'^/media/[a-f0-9]{64}\.(mp4|m4a)$').hasMatch(uri.path)) {
        return null;
      }
      final client = ref.watch(mediaHttpClientProvider);
      final stop = Completer<void>();
      void abort() {
        if (!stop.isCompleted) stop.complete();
      }

      ref.onDispose(abort);
      final deadline = Timer(const Duration(seconds: 8), abort);
      const limit = 4096;
      try {
        final request =
            http.AbortableRequest('GET', uri, abortTrigger: stop.future)
              ..followRedirects = false
              ..headers.addAll(auth.headersFor(url))
              ..headers['Range'] = 'bytes=0-${limit - 1}';
        final response = await client.send(request);
        if (response.statusCode != 206 && response.statusCode != 200) {
          await response.stream.listen(null).cancel();
          return null;
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.stream) {
          final remaining = limit - bytes.length;
          if (chunk.length >= remaining) {
            bytes.add(chunk.sublist(0, remaining));
            break;
          }
          bytes.add(chunk);
        }
        return _movieDuration(ByteData.sublistView(bytes.takeBytes()));
      } on Exception {
        // Playback can still obtain the duration after a failed range request.
        return null;
      } finally {
        deadline.cancel();
        abort();
      }
    });

Duration? _movieDuration(ByteData data) {
  var end = data.lengthInBytes;
  var inMovie = false;
  for (var offset = 0; offset + 8 <= end;) {
    final size = data.getUint32(offset);
    final type = data.getUint32(offset + 4);
    if (size < 8) return null;
    if (!inMovie && type == 0x6d6f6f76) {
      // moov
      inMovie = true;
      if (offset + size < end) end = offset + size;
      offset += 8;
      continue;
    }
    if (inMovie && type == 0x6d766864) {
      // mvhd
      if (offset + 9 > end) return null;
      final version = data.getUint8(offset + 8);
      if (version > 1) return null;
      final requiredSize = version == 1 ? 40 : 28;
      if (size < requiredSize || offset + requiredSize > end) return null;
      final scale = data.getUint32(offset + (version == 1 ? 28 : 20));
      final ticks = version == 1
          ? data.getUint64(offset + 32)
          : data.getUint32(offset + 24);
      if (scale == 0 || ticks <= 0 || ticks > scale * 1800) return null;
      return Duration(milliseconds: (ticks * 1000 / scale).round());
    }
    offset += size;
  }
  return null;
}
