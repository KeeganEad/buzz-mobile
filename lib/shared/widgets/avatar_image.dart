import 'expressive_list.dart';
import '../theme/theme.dart';
import 'dart:async';
import 'dart:ui' as ui;
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show SynchronousFuture, ValueListenable;
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../animated_avatar.dart';
import '../emoji/emoji_avatar.dart';
import '../push/push_avatar_writer.dart';
import '../relay/relay.dart';
import 'avatar_shape.dart';
import 'pause_when_hidden.dart';

part 'avatar_image_native.dart';

/// An avatar showing a picture link, a legacy emoji avatar, or artwork the
/// app already holds.
///
/// Other pictures embedded in a profile as `data:` URLs show the fallback
/// (see docs/adr/0010).
class AvatarImage extends StatelessWidget {
  final String? imageUrl;

  /// See [AvatarImageContent.imageBytes].
  final Uint8List? imageBytes;
  final double radius;
  final Color? backgroundColor;
  final Widget fallback;
  final bool isAgent;

  /// Optional transition capture. Agent artwork travels without its backing.
  final GlobalKey? captureKey;

  /// Mounted while the visible network picture may belong to an older URL.
  final GlobalKey? pendingKey;

  /// See [AvatarImageContent.fallbackWhileLoading].
  final bool fallbackWhileLoading;

  /// See [AvatarImageContent.notificationSender].
  final String? notificationSender;

  const AvatarImage({
    super.key,
    required this.imageUrl,
    this.imageBytes,
    required this.radius,
    required this.fallback,
    this.backgroundColor,
    this.isAgent = false,
    this.captureKey,
    this.pendingKey,
    this.fallbackWhileLoading = false,
    this.notificationSender,
  });

  @override
  Widget build(BuildContext context) {
    final animatedAvatar = parseAnimatedAvatarUrl(imageUrl);
    final neutral =
        backgroundColor == null ||
        backgroundColor == context.controlSurface ||
        backgroundColor == context.colors.surfaceContainerHighest ||
        backgroundColor == context.colors.primaryContainer;
    final color = animatedAvatar != null
        ? Colors.transparent
        : neutral
        ? SegmentAvatarSurface.of(context) ?? backgroundColor
        : backgroundColor;
    final content = SizedBox.square(
      dimension: radius * 2,
      child: AvatarImageContent(
        imageUrl: animatedAvatar?.posterUrl ?? imageUrl,
        imageBytes: imageBytes,
        fallback: fallback,
        preferThumbnail: true,
        fallbackWhileLoading: fallbackWhileLoading,
        pendingKey: pendingKey,
        // An agent's artwork is not a person's picture.
        notificationSender: isAgent ? null : notificationSender,
      ),
    );
    final clipped = AvatarClip(
      isAgent: isAgent,
      child: isAgent && usesInsetAgentArtwork(imageUrl)
          ? Transform.scale(scale: animatedAvatarArtworkScale, child: content)
          : content,
    );
    Widget capture(Widget child) => captureKey == null
        ? child
        : RepaintBoundary(key: captureKey, child: child);

    // CircleAvatar keeps its theme default when people have no background.
    if (!isAgent) {
      return capture(
        CircleAvatar(radius: radius, backgroundColor: color, child: clipped),
      );
    }
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: color,
        shape: avatarShape(isAgent: true),
      ),
      child: capture(clipped),
    );
  }
}

/// Image content for avatar surfaces whose shape is supplied by their parent.
class AvatarImageContent extends ConsumerStatefulWidget {
  final String? imageUrl;

  /// Encoded artwork the app already holds, shown instead of [imageUrl]: a
  /// community icon, or an avatar downloaded elsewhere for a surface that
  /// can't download it. Never an embedded picture from a profile.
  final Uint8List? imageBytes;
  final Widget fallback;
  final BoxFit fit;
  final GlobalKey? pendingKey;

  /// Load the relay's small JPEG thumbnail for a small relay-hosted image
  /// (see [MediaImage.preferThumbnail]). People and agent avatars set this,
  /// matching desktop. Leave it off for images that may be transparent: the
  /// thumbnail renders transparent areas black.
  final bool preferThumbnail;

  /// Show [fallback] until a network image's first frame. Off by default:
  /// [Image] resets its frame when its provider changes, so a loaded avatar
  /// would drop to the fallback on every size or picture change instead of
  /// keeping the old picture.
  final bool fallbackWhileLoading;

  /// The pubkey of the person this avatar shows, set where they appear as
  /// someone who may message the user (messages, the inbox, DMs). On Android
  /// the bytes this widget loads are then saved for their notifications (see
  /// [PushAvatarWriter]); the writer never fetches. Null saves nothing.
  final String? notificationSender;

  const AvatarImageContent({
    super.key,
    required this.imageUrl,
    this.imageBytes,
    required this.fallback,
    this.fit = BoxFit.cover,
    this.pendingKey,
    this.preferThumbnail = false,
    this.fallbackWhileLoading = false,
    this.notificationSender,
  });

  @override
  ConsumerState<AvatarImageContent> createState() => _AvatarImageContentState();
}

class _AvatarImageContentState extends ConsumerState<AvatarImageContent> {
  _AvatarSource? _source;

  @override
  void initState() {
    super.initState();
    _parse();
  }

  @override
  void didUpdateWidget(AvatarImageContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.imageUrl != oldWidget.imageUrl ||
        widget.imageBytes != oldWidget.imageBytes) {
      _parse();
    }
  }

  void _parse() =>
      _source = _AvatarSource.parse(widget.imageUrl, widget.imageBytes);

  @override
  Widget build(BuildContext context) {
    final centeredFallback = Center(child: widget.fallback);
    final sender = widget.notificationSender;
    final writer = sender == null ? null : ref.watch(pushAvatarWriterProvider);

    return switch (_source) {
      _LegacyEmojiAvatarSource(:final image) => LayoutBuilder(
        builder: (context, constraints) {
          final edge =
              (constraints.biggest.shortestSide *
                      MediaQuery.devicePixelRatioOf(context))
                  .ceil()
                  .clamp(1, emojiAvatarEdge);
          return Image(
            image: ResizeImage(image, width: edge, height: edge),
            fit: widget.fit,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => centeredFallback,
          );
        },
      ),
      _BytesAvatarSource(:final bytes) => PauseWhenHidden(
        child: Image.memory(
          bytes,
          fit: widget.fit,
          errorBuilder: (_, _, _) => centeredFallback,
        ),
      ),
      _NetworkAvatarSource(:final url) => MediaImage(
        url: url,
        fit: widget.fit,
        preferThumbnail: widget.preferThumbnail,
        onShownBytesLoaded: writer == null
            ? null
            : (bytes) => unawaited(
                writer.save(sender: sender!, picture: url, image: bytes),
              ),
        frameBuilder: widget.pendingKey == null && !widget.fallbackWhileLoading
            ? null
            : (_, child, frame, synchronous) {
                if (synchronous || frame != null) return child;
                if (widget.fallbackWhileLoading) return centeredFallback;
                return KeyedSubtree(key: widget.pendingKey, child: child);
              },
        errorBuilder: (_, _, _) => centeredFallback,
      ),
      null => centeredFallback,
    };
  }
}

sealed class _AvatarSource {
  const _AvatarSource();

  static _AvatarSource? parse(String? value, [Uint8List? bytes]) {
    if (bytes != null) return _BytesAvatarSource(bytes);
    final url = value?.trim();
    if (url == null || url.isEmpty) return null;
    if (!url.startsWith('data:')) return _NetworkAvatarSource(url);
    return LegacyEmojiAvatar.parse(url) == null
        ? null
        : _LegacyEmojiAvatarSource(_LegacyEmojiAvatarImage(url));
  }
}

class _LegacyEmojiAvatarSource extends _AvatarSource {
  final _LegacyEmojiAvatarImage image;
  const _LegacyEmojiAvatarSource(this.image);
}

class _BytesAvatarSource extends _AvatarSource {
  final Uint8List bytes;
  const _BytesAvatarSource(this.bytes);
}

class _NetworkAvatarSource extends _AvatarSource {
  final String url;
  const _NetworkAvatarSource(this.url);
}

/// A legacy emoji avatar, shown as its shared PNG (see [legacyEmojiAvatarPng]).
@immutable
class _LegacyEmojiAvatarImage extends ImageProvider<_LegacyEmojiAvatarImage> {
  const _LegacyEmojiAvatarImage(this.picture);

  final String picture;

  @override
  Future<_LegacyEmojiAvatarImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _LegacyEmojiAvatarImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final png = await legacyEmojiAvatarPng(picture);
    if (png == null) throw StateError('Not a legacy emoji avatar');
    return decode(await ui.ImmutableBuffer.fromUint8List(png));
  }

  @override
  bool operator ==(Object other) =>
      other is _LegacyEmojiAvatarImage && other.picture == picture;

  @override
  int get hashCode => picture.hashCode;
}
