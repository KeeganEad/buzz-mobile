import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;

import '../relay/media_disk_cache.dart';
import '../relay/media_image.dart' show mediaHttpClientProvider;
import '../utils/bounded_fetch.dart';

/// Keeps each preset avatar clip in the media cache after its first play, so
/// later plays read the file instead of streaming the clip again.
///
/// Clips are versioned, immutable CloudFront objects, so a saved clip is
/// never refetched. They are evicted with the rest of the media cache.
class PresetClipCache {
  PresetClipCache(this._disk, this._client);

  final MediaDiskCache _disk;
  final http.Client _client;

  /// Largest clip saved. Catalog clips are at most about 6.2 MB.
  static const maxClipBytes = 8 * 1024 * 1024;

  /// Longest a player waits for the index before streaming instead.
  static const lookupTimeout = Duration(milliseconds: 500);

  /// Downloads queued or in flight, so avatars showing one clip start one
  /// download.
  static final _filling = <(MediaDiskCache, String), Future<void>>{};

  /// Whether any download is queued, in flight or still saving. A [fill]
  /// for a clip whose earlier fill is still saving joins it rather than
  /// downloading again, even if the saved file was removed meanwhile.
  @visibleForTesting
  static bool get isFilling => _filling.isNotEmpty;

  /// The last queued download. Downloads run one at a time, so a screen of
  /// new avatars holds at most one clip in memory and leaves bandwidth for
  /// what the user is watching. One per cache: the provider makes one cache
  /// per media disk cache, and a closed one's downloads are skipped.
  Future<void> _queue = Future.value();

  /// The saved file for [url], or null. On a miss the caller streams [url],
  /// then [fill]s it once the clip plays.
  Future<File?> file(Uri url) =>
      _disk.file(url.toString()).timeout(lookupTimeout, onTimeout: () => null);

  /// Drops [url]'s saved clip, for example when a player can't open it.
  Future<void> remove(Uri url) => _disk.remove(url.toString());

  /// Queues a download of [url] into the cache unless it is already saved,
  /// or joins the download already queued for it. Failures are logged: the
  /// clip only streams again next time.
  Future<void> fill(Uri url) {
    final key = (_disk, url.toString());
    if (_disk.isClosed) return Future.value();
    final queued = _filling[key];
    if (queued != null) return queued;
    // The cache may have closed while this waited its turn.
    final run = _queue = _queue.then(
      (_) => _disk.isClosed ? null : _download(url),
    );
    return _filling[key] = run.whenComplete(() {
      // Not `=> _filling.remove(key)`: that returns this future, which would
      // then wait on itself.
      _filling.remove(key);
    });
  }

  Future<void> _download(Uri url) async {
    try {
      // A cache that can't save would drop the download.
      if (!await _disk.canSave || await _disk.contains(url.toString())) {
        return;
      }
      final response = await boundedGet(
        _client,
        url,
        maxBytes: maxClipBytes,
        cancel: _disk.closed,
      );
      final type = response.headers['content-type'] ?? '';
      if (response.statusCode != 200 || !type.startsWith('video/')) {
        debugPrint(
          '[PresetClipCache] $url: ${response.statusCode} $type, not saved',
        );
        return;
      }
      await _disk.write(
        url.toString(),
        response.bytes,
        immutable: true,
        // AVFoundation won't open a local file without its media extension.
        extension: url.path.split('.').last,
      );
    } on Object catch (error) {
      debugPrint('[PresetClipCache] $url: $error');
    }
  }
}

/// The active community's clip cache, or null when the media cache is off.
final presetClipCacheProvider = Provider<PresetClipCache?>((ref) {
  final disk = ref.watch(mediaDiskCacheProvider);
  if (disk == null) return null;
  return PresetClipCache(disk, ref.watch(mediaHttpClientProvider));
});
