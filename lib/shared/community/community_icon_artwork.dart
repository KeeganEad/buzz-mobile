import 'dart:typed_data';
import 'dart:ui' as ui;

import '../emoji/emoji_avatar.dart';

const _maximumSourceEdge = 4096;
const _maximumSourcePixels = 4 * 1024 * 1024;
const _maximumCachedEdge = 512;
const _maximumEncodedBytes = 256 * 1024;

/// Rejects pathological raster dimensions before decoding and returns a small
/// first-frame PNG to keep. A legacy emoji avatar becomes its shared PNG; any
/// other SVG is refused, since nothing here renders SVG.
Future<Uint8List?> prepareCommunityIconArtwork(String artwork) async {
  try {
    final legacy = legacyEmojiAvatarPng(artwork);
    if (legacy != null) return await legacy;
    final data = UriData.parse(artwork);
    if (data.mimeType == 'image/svg+xml') return null;
    final bytes = data.contentAsBytes();
    if (bytes.length > _maximumEncodedBytes) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final width = descriptor.width;
        final height = descriptor.height;
        if (width <= 0 ||
            height <= 0 ||
            width > _maximumSourceEdge ||
            height > _maximumSourceEdge ||
            width * height > _maximumSourcePixels) {
          return null;
        }
        final codec = await descriptor.instantiateCodec(
          targetWidth: width >= height
              ? width.clamp(1, _maximumCachedEdge)
              : null,
          targetHeight: height > width
              ? height.clamp(1, _maximumCachedEdge)
              : null,
        );
        try {
          final frame = await codec.getNextFrame();
          try {
            final png = await frame.image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            if (png == null || png.lengthInBytes > _maximumEncodedBytes) {
              return null;
            }
            return png.buffer.asUint8List();
          } finally {
            frame.image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  } catch (_) {
    return null;
  }
}
