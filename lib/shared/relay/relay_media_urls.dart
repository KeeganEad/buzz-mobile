import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'media_auth.dart';

final _relayBlobPath = RegExp(r'^/media/([0-9a-f]{64})(?:\.[a-z0-9]{1,8})?$');

/// Copies the relay makes of an uploaded image on first request, besides
/// its thumbnails, smallest first. block/buzz `docs/media-handling.md` sets
/// their sizes and rules. The relay never upscales: an original that
/// already fits is served as is, so a variant URL can return a GIF or PNG.
enum MediaVariant {
  /// Custom emoji. Keeps animation.
  emoji(128),

  /// Timeline images. An animated upload is served as its original.
  medium(1280),

  /// Timeline images too wide for medium, and what the viewer zooms into
  /// while data saver is on.
  large(2560);

  const MediaVariant(this.longEdge);

  /// The variant's longer side, in pixels.
  final int longEdge;

  /// The variants sized for photos, smallest first.
  static const photos = [medium, large];

  /// The smallest photo variant that covers an image of [aspectRatio]
  /// (width / height) drawn [physicalWidth] device pixels wide, or null when
  /// only the original does. A variant bounds the longer side, so a portrait
  /// image needs a longer one than its width. Medium when the shape is
  /// unknown, or when [dataSaver] is on: the data saved beats the softness.
  static MediaVariant? covering(
    num physicalWidth,
    double? aspectRatio, {
    required bool dataSaver,
  }) {
    if (dataSaver || aspectRatio == null) return medium;
    final longEdge = physicalWidth / math.min(1, aspectRatio);
    if (longEdge <= medium.longEdge) return medium;
    if (longEdge <= large.longEdge) return large;
    return null;
  }
}

/// [url]'s parsed form and content hash when it is an original relay
/// upload, which is all the relay derives thumbnails and variants from.
({Uri uri, String hash})? _relayOriginal(String url, MediaGetAuthService auth) {
  if (!auth.isRelayMediaUrl(url)) return null;
  final uri = Uri.parse(url);
  if (uri.hasQuery || uri.hasFragment) return null;
  final match = _relayBlobPath.firstMatch(uri.path);
  if (match == null) return null;
  return (uri: uri, hash: match[1]!);
}

/// The relay's generated thumbnails for a relay-hosted image, best first, or
/// empty when [url] is not one. Relays write `/media/<sha256>.thumb.webp`,
/// which keeps transparency, beside the `.thumb.jpg` that every relay
/// writes. Older relays, and images uploaded before WebP thumbnails, have
/// only the JPEG. Both are at most 320px on their longer side and still, so
/// animation is lost. This matches desktop's small avatars (buzz-app
/// `mediaUrl`).
List<String> relayThumbnailUrls(String url, MediaGetAuthService auth) {
  final original = _relayOriginal(url, auth);
  if (original == null) return const [];
  return [
    for (final ext in ['webp', 'jpg'])
      original.uri
          .replace(path: '/media/${original.hash}.thumb.$ext')
          .toString(),
  ];
}

/// The URL of [url]'s [variant], or null when [url] is not an original
/// relay upload. Events keep the original URL; clients derive variants only
/// when loading.
String? relayVariantUrl(
  String url,
  MediaGetAuthService auth,
  MediaVariant variant,
) {
  final original = _relayOriginal(url, auth);
  return original?.uri
      .replace(path: '/media/${original.hash}.${variant.name}.webp')
      .toString();
}

/// Whether [bytes] are [url]'s original upload, which the relay names by its
/// SHA-256. Hashed off the UI thread, since an original can be large.
Future<bool> isRelayOriginal(
  String url,
  MediaGetAuthService auth,
  Uint8List bytes,
) async {
  final hash = _relayOriginal(url, auth)?.hash;
  if (hash == null) return false;
  return await Isolate.run(() => sha256.convert(bytes).toString()) == hash;
}
