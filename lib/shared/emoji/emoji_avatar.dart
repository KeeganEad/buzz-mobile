import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// Desktop-compatible colors offered for emoji avatar backgrounds.
const emojiAvatarColors = <int>[
  0xFFFFF4CC,
  0xFFFFE75C,
  0xFFFFB84D,
  0xFFFF8652,
  0xFFF6534F,
  0xFFFF6B9A,
  0xFFFB60C4,
  0xFFD66BFF,
  0xFFB141FF,
  0xFF7C5CFF,
  0xFF476CFF,
  0xFF3399FF,
  0xFF63C6F2,
  0xFF41EBC1,
  0xFF2ED3A2,
  0xFF73EF75,
  0xFF9FE870,
  0xFFC7D36F,
  0xFFCCCCCC,
  0xFF8A8F98,
  0xFF4B5563,
  0xFF000000,
  0xFFFFFFFF,
];

/// The edge, in pixels, of every emoji avatar image this app draws.
const emojiAvatarEdge = 512;

/// The emoji and background colour of a legacy emoji avatar: the SVG picture
/// older clients saved for an emoji avatar (see docs/adr/0010). Nothing here
/// renders SVG; only these two values are read from it.
class LegacyEmojiAvatar {
  const LegacyEmojiAvatar._({required this.emoji, required this.colorValue});

  /// The system emoji shown in the avatar.
  final String emoji;

  /// The ARGB background colour.
  final int colorValue;

  /// Reads a legacy emoji avatar from a profile picture, or returns null for
  /// any other picture. Results are cached by picture.
  static LegacyEmojiAvatar? parse(String? picture) {
    final value = picture?.trim();
    if (value == null || !value.startsWith('data:image/svg+xml')) return null;
    final cached = _parsed.remove(value);
    final avatar = cached ?? _parse(value);
    _remember(_parsed, value, avatar);
    return avatar.$1;
  }

  static (LegacyEmojiAvatar?,) _parse(String picture) {
    if (picture.length > _maximumPictureLength) return (null,);
    try {
      final svg = utf8.decode(UriData.parse(picture).contentAsBytes());
      final color = _fill.firstMatch(svg)?[1];
      final text = _text.firstMatch(svg)?[1];
      if (color == null || text == null || !_hex.hasMatch(color)) {
        return (null,);
      }
      final emoji = text
          .replaceAll('&gt;', '>')
          .replaceAll('&lt;', '<')
          .replaceAll('&amp;', '&');
      if (emoji.isEmpty || emoji.length > 64) return (null,);
      return (
        LegacyEmojiAvatar._(
          emoji: emoji,
          colorValue: 0xFF000000 | int.parse(color.substring(1), radix: 16),
        ),
      );
    } on FormatException {
      return (null,);
    }
  }

  static final _fill = RegExp(r'<rect\b[^>]*\sfill="([^"]+)"');
  static final _text = RegExp(r'<text\b[^>]*>(.*?)</text>');
  static final _hex = RegExp(r'^#[0-9a-fA-F]{6}$');
  static final _parsed = <String, (LegacyEmojiAvatar?,)>{};
}

/// The PNG for a legacy emoji avatar [picture], drawn once and shared by every
/// surface that shows it, or null when [picture] isn't one.
Future<Uint8List?>? legacyEmojiAvatarPng(String? picture) {
  final avatar = LegacyEmojiAvatar.parse(picture);
  if (avatar == null) return null;
  final key = picture!.trim();
  final cached = _pngs.remove(key);
  final png =
      cached ??
      (renderEmojiAvatarPng(avatar.emoji, avatar.colorValue)..catchError((_) {
        _pngs.remove(key);
        return null;
      }));
  _remember(_pngs, key, png);
  return png;
}

/// Draws [emoji] on a solid [color] as an [emojiAvatarEdge] PNG. Emoji avatars
/// are saved as this image, and legacy emoji avatars are shown as it.
///
/// Text advances and baselines are not the visible bounds of a colour emoji,
/// so the emoji's painted pixels are centred, at most [_glyph] across. Drawing
/// runs on the calling (root) isolate, since Flutter draws only there; the
/// pixel scan runs on a background isolate, and rasterizing and PNG encoding
/// on the engine's threads.
Future<Uint8List?> renderEmojiAvatarPng(String emoji, int color) async {
  final text = TextPainter(
    text: TextSpan(
      text: emoji,
      style: const TextStyle(fontSize: _glyph, height: 1),
    ),
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  try {
    final ink = await _inkBounds(text);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawColor(Color(color), BlendMode.src);
    if (ink != null) {
      final longest = ink.width > ink.height ? ink.width : ink.height;
      final scale = longest > _glyph ? _glyph / longest : 1.0;
      canvas
        ..translate(emojiAvatarEdge / 2, emojiAvatarEdge / 2)
        ..scale(scale)
        ..translate(-ink.center.dx, -ink.center.dy);
      text.paint(canvas, Offset.zero);
    }
    final picture = recorder.endRecording();
    final raster = await picture.toImage(emojiAvatarEdge, emojiAvatarEdge);
    picture.dispose();
    try {
      final data = await raster.toByteData(format: ui.ImageByteFormat.png);
      return data?.buffer.asUint8List();
    } finally {
      raster.dispose();
    }
  } finally {
    text.dispose();
  }
}

/// The painted pixels of [text] in its own coordinates, or null if none.
Future<Rect?> _inkBounds(TextPainter text) async {
  const pad = _glyph / 2;
  final width = (text.width + pad * 2).ceil();
  final height = (text.height + pad * 2).ceil();
  final recorder = ui.PictureRecorder();
  text.paint(Canvas(recorder), const Offset(pad, pad));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final ByteData? rgba;
  try {
    rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  } finally {
    image.dispose();
  }
  if (rgba == null) return null;
  final pixels = rgba;
  final bounds = await Isolate.run(() => _opaqueBounds(pixels, width, height));
  return bounds?.shift(const Offset(-pad, -pad));
}

Rect? _opaqueBounds(ByteData pixels, int width, int height) {
  var left = width;
  var top = height;
  var right = -1;
  var bottom = -1;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      // Skip the nearly transparent fringe around emoji artwork.
      if (pixels.getUint8((y * width + x) * 4 + 3) < 8) continue;
      if (x < left) left = x;
      if (x > right) right = x;
      if (y < top) top = y;
      if (y > bottom) bottom = y;
    }
  }
  if (right < left || bottom < top) return null;
  return Rect.fromLTRB(
    left.toDouble(),
    top.toDouble(),
    right + 1.0,
    bottom + 1.0,
  );
}

const _glyph = emojiAvatarEdge * 258 / 512;
// A legacy emoji avatar is a few hundred bytes; anything far larger isn't one.
const _maximumPictureLength = 8192;
const _maximumCached = 64;
final _pngs = <String, Future<Uint8List?>>{};

// Map literals keep insertion order, so the first key is the least recent.
void _remember<V>(Map<String, V> cache, String key, V value) {
  cache[key] = value;
  while (cache.length > _maximumCached) {
    cache.remove(cache.keys.first);
  }
}
