part of 'avatar_image.dart';

/// Renders the same avatar sources used by Flutter as a PNG for native bars.
/// [bytes] is artwork the app already holds (see
/// [AvatarImageContent.imageBytes]), shown instead of [url].
Future<Uint8List?> nativeAvatarImage({
  required String? url,
  Uint8List? bytes,
  ValueListenable<bool>? cancelled,
  required String initial,
  bool isAgent = false,
  bool circular = false,
  double dimension = 72,
  ui.ImageByteFormat format = ui.ImageByteFormat.png,
  required Color background,
  required Color foreground,
  required List<ImageProvider> Function(String url) networkImages,
}) async {
  final animatedAvatar = parseAnimatedAvatarUrl(url);
  final poster = animatedAvatar?.posterUrl ?? url;
  final source = _AvatarSource.parse(poster, bytes);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final bounds = Rect.fromLTWH(0, 0, dimension, dimension);
  canvas.clipPath(avatarPath(bounds, isAgent: isAgent && !circular));
  canvas.drawColor(background, BlendMode.src);
  final imageBounds = isAgent && usesInsetAgentArtwork(url)
      ? bounds.deflate(dimension * (1 - animatedAvatarArtworkScale) / 2)
      : bounds;
  var rendered = false;
  try {
    switch (source) {
      case _LegacyEmojiAvatarSource(:final image):
        final loaded = await _loadNativeAvatar(
          image,
          dimension.toInt(),
          cancelled,
        );
        paintImage(
          canvas: canvas,
          rect: bounds,
          image: loaded.image,
          fit: BoxFit.cover,
        );
        loaded.dispose();
        rendered = true;
      case _BytesAvatarSource(:final bytes):
        final loaded = await _loadNativeAvatar(
          MemoryImage(bytes),
          dimension.toInt(),
          cancelled,
        );
        paintImage(
          canvas: canvas,
          rect: imageBounds,
          image: loaded.image,
          fit: BoxFit.cover,
        );
        loaded.dispose();
        rendered = true;
      case _NetworkAvatarSource(:final url):
        final providers = networkImages(url);
        for (var i = 0; i < providers.length; i++) {
          final ImageInfo image;
          try {
            image = await _loadNativeAvatar(
              providers[i],
              dimension.toInt(),
              cancelled,
            );
          } on NetworkImageLoadException catch (error) {
            // A missing relay thumbnail moves on to the next one.
            if (error.statusCode == 404 && i < providers.length - 1) continue;
            rethrow;
          }
          paintImage(
            canvas: canvas,
            rect: imageBounds,
            image: image.image,
            fit: BoxFit.cover,
          );
          image.dispose();
          rendered = true;
          break;
        }
      case null:
        break;
    }
  } catch (_) {
    // Match the normal avatar's initial fallback when media is unavailable.
  }
  if (cancelled?.value == true) {
    recorder.endRecording().dispose();
    return null;
  }
  if (!rendered) _paintNativeAvatarText(canvas, initial, 32, foreground);
  final picture = recorder.endRecording();
  final image = await picture.toImage(dimension.toInt(), dimension.toInt());
  picture.dispose();
  try {
    return (await image.toByteData(format: format))?.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

Future<ImageInfo> _loadNativeAvatar(
  ImageProvider provider,
  int dimension,
  ValueListenable<bool>? cancelled,
) async {
  if (cancelled?.value == true) throw StateError('Avatar load cancelled');
  final resized = ResizeImage(
    provider,
    width: dimension,
    height: dimension,
    policy: ResizeImagePolicy.fit,
  );
  final stream = resized.resolve(ImageConfiguration.empty);
  final completer = Completer<ImageInfo?>();
  var displayExpired = false;
  var settled = false;
  late final ImageStreamListener listener;
  late final VoidCallback onCancelled;
  void finish({bool abandon = false}) {
    if (settled) return;
    settled = true;
    cancelled?.removeListener(onCancelled);
    stream.removeListener(listener);
    if (abandon) abandonPendingImage(stream, resized, ImageConfiguration.empty);
  }

  onCancelled = () {
    if (cancelled?.value != true || settled) return;
    completer.completeError(StateError('Avatar load cancelled'));
    finish(abandon: true);
  };
  listener = ImageStreamListener(
    (image, _) {
      if (settled) return;
      completer.complete(displayExpired ? null : image.clone());
      finish();
    },
    onError: (Object error, StackTrace? stack) {
      if (settled) return;
      completer.completeError(error, stack);
      finish();
    },
  );
  cancelled?.addListener(onCancelled);
  stream.addListener(listener);
  // This bounds how long the UI waits, not the network request. Keep listening
  // until the load settles so a later sheet dismissal can still cancel it.
  final image = await completer.future.timeout(
    const Duration(seconds: 10),
    onTimeout: () {
      displayExpired = true;
      return null;
    },
  );
  if (image == null) throw TimeoutException('Avatar display wait expired');
  return image;
}

void _paintNativeAvatarText(
  Canvas canvas,
  String text,
  double size,
  Color color,
) {
  final painter = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(fontSize: size, color: color, height: 1),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  painter.paint(
    canvas,
    Offset((72 - painter.width) / 2, (72 - painter.height) / 2),
  );
  painter.dispose();
}
