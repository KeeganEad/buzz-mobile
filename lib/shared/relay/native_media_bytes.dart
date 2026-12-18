import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../custom_emoji/custom_emoji_render.dart';
import 'media_auth.dart';
import 'media_disk_cache.dart';
import 'media_image.dart';

/// Serves `mediaBytes` requests from an iOS view that decodes images itself,
/// such as the emoji picker or the reactions sheet. Loading here shares the
/// media disk cache and variant handling of chat surfaces, and the auth each
/// request needs. The view cancels a request it no longer needs with
/// `cancelMediaBytes`; [close] cancels the rest.
class NativeMediaBytes {
  NativeMediaBytes({
    required this.lookup,
    required this.isSaved,
    required this.load,
  });

  /// Custom emoji, loaded as their emoji variant. [remember] picks which
  /// loaded emoji other surfaces may reuse from memory.
  factory NativeMediaBytes.emoji(
    ProviderContainer container, {
    bool Function(String url)? remember,
  }) {
    final emojiBytes = container.read(customEmojiBytesCacheProvider);
    final auth = container.read(mediaGetAuthServiceProvider);
    final client = container.read(mediaHttpClientProvider);
    final MediaDiskCache? diskCache = container.read(mediaDiskCacheProvider);
    return NativeMediaBytes(
      lookup: emojiBytes.lookup,
      isSaved: (url) async {
        if (diskCache == null) return false;
        final variantUrl = relayVariantUrl(url, auth, MediaVariant.emoji);
        return await diskCache.contains(url) ||
            variantUrl != null && await diskCache.contains(variantUrl);
      },
      load: (url, cancel) async {
        final bytes = await MediaImageProvider(
          url: url,
          auth: auth,
          client: client,
          diskCache: diskCache,
          variant: MediaVariant.emoji,
        ).loadEncodedBytes(cancel: cancel);
        if (remember?.call(url) ?? true) emojiBytes.remember(url, bytes);
        return bytes;
      },
    );
  }

  /// Bytes another surface already loaded, or null.
  final Uint8List? Function(String url) lookup;

  /// Whether [url] is saved on disk, so loading it needs no download slot.
  final Future<bool> Function(String url) isSaved;

  /// Loads [url]'s bytes, giving up once `cancel` completes.
  final Future<Uint8List> Function(String url, Future<void> cancel) load;

  /// Downloads at once. Like the native loader this replaced, a few at a
  /// time lets a cold set of emoji finish its first ones instead of sharing
  /// bandwidth across all of them.
  static const maxDownloads = 4;

  // One per running request, dropped when it ends: a finished load stays
  // attached to its handle, and through it to the downloaded bytes.
  final _cancels = <int, Completer<void>>{};
  final _waiting = Queue<Completer<void>>();
  var _downloads = 0;
  var _closed = false;

  /// Answers [call] when it requests or cancels media bytes, else null.
  Future<Object?>? handle(MethodCall call) {
    switch (call.method) {
      case 'mediaBytes':
        final arguments = call.arguments as Map<Object?, Object?>;
        return _request(arguments['id']! as int, arguments['url']! as String);
      case 'cancelMediaBytes':
        _cancels.remove(call.arguments as int)?.complete();
        return Future.value();
    }
    return null;
  }

  Future<Uint8List> _request(int id, String url) async {
    if (lookup(url) case final bytes?) return bytes;
    if (_closed) throw StateError('Media bytes load cancelled');
    final cancel = _cancels[id] = Completer<void>();
    var downloading = false;
    try {
      // A saved copy loads at once, without waiting for a slot.
      if (!await isSaved(url)) {
        downloading = await _startDownload(cancel.future);
      }
      // Cancelled during the disk check or while queued.
      if (cancel.isCompleted) throw StateError('Media bytes load cancelled');
      return await load(url, cancel.future);
    } finally {
      _cancels.remove(id);
      if (downloading) _finishDownload();
    }
  }

  /// Waits for a download slot; false when [cancel] comes first.
  Future<bool> _startDownload(Future<void> cancel) async {
    if (_downloads < maxDownloads) {
      _downloads++;
      return true;
    }
    final slot = Completer<void>();
    _waiting.add(slot);
    await Future.any([slot.future, cancel]);
    if (slot.isCompleted) return true;
    _waiting.remove(slot);
    return false;
  }

  void _finishDownload() {
    if (_waiting.isNotEmpty) {
      // Hands the slot over.
      _waiting.removeFirst().complete();
    } else {
      _downloads--;
    }
  }

  void close() {
    _closed = true;
    for (final cancel in _cancels.values) {
      cancel.complete();
    }
    _cancels.clear();
  }
}
