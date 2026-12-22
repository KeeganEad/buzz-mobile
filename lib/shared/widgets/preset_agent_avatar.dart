import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../animated_avatar.dart';
import '../http/data_saver.dart';
import 'avatar_image.dart';
import 'avatar_shape.dart';
import 'preset_clip_cache.dart';
import 'ios_avatar_video.dart';
import 'android_transparent_avatar.dart';

/// Plays the transparent video paired with a bundled character poster.
class PresetAgentAvatar extends HookConsumerWidget {
  const PresetAgentAvatar({
    super.key,
    required this.imageUrl,
    required this.size,
    required this.fallback,
    this.posterPlaceholder,
    this.artworkScale = animatedAvatarArtworkScale,
    this.saveClip = true,
  });

  final String imageUrl;
  final double size;
  final double artworkScale;
  final Widget fallback;

  /// A preloaded poster for spatial transitions in the character picker.
  final Widget? posterPlaceholder;

  /// Whether a clip that isn't saved yet is saved for later opens. A
  /// preview of characters the user is only browsing streams instead, so
  /// browsing doesn't fill the media cache.
  final bool saveClip;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final poster = parseAnimatedAvatarUrl(imageUrl)?.posterUrl ?? imageUrl;
    final uri = Uri.tryParse(poster);
    final canPlay =
        RegExp(
          r'^/avatars/[A-Za-z0-9_-]+/poster/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+\.png$',
        ).hasMatch(uri?.path ?? '') &&
        uri?.scheme == 'https' &&
        uri?.host == 'dwwgwmfqqjotj.cloudfront.net' &&
        !MediaQuery.disableAnimationsOf(context);
    // A hidden tab pauses video as TickerMode does.
    final animationsOn =
        TickerMode.valuesOf(context).enabled && Visibility.of(context);
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    final isAndroid = defaultTargetPlatform == TargetPlatform.android;
    final route = ModalRoute.of(context);
    useListenable(isIos ? route?.animation : null);
    useListenable(isIos ? route?.secondaryAnimation : null);
    // UIKit video layers cannot reliably follow Flutter's Hero clipping and
    // route opacity. Keep them out of the composition until navigation settles.
    final routeSettled =
        (route?.animation == null ||
            route!.animation!.status == AnimationStatus.completed) &&
        (route?.secondaryAnimation == null ||
            route!.secondaryAnimation!.status == AnimationStatus.dismissed);
    final showNativeVideo =
        !isIos || (routeSettled && route?.isCurrent != false && animationsOn);
    // Only the path names the clip, so a poster's query, fragment, port or
    // user info never makes a second cache entry for the same clip.
    final videoUrl = canPlay
        ? Uri.https(
            uri!.host,
            uri.path
                .replaceFirst('/poster/', isIos ? '/hevc/' : '/webm/')
                .replaceFirst(RegExp(r'\.png$'), isIos ? '.mp4' : '.webm'),
          )
        : null;
    // iOS plays a clip saved by an earlier open from its file. Android's
    // WebView already keeps clips in its HTTP cache.
    final clips = isIos ? ref.watch(presetClipCacheProvider) : null;
    // Unknown counts as on: the poster shows until the first answer.
    final dataSaverOn = ref.watch(dataSaverProvider) ?? true;
    final lookup = useMemoized(
      () => videoUrl == null || clips == null ? null : clips.file(videoUrl),
      [videoUrl, clips],
    );
    // Not the previous lookup's file: it may be another character's, or from
    // a closed community's cache.
    final saved = useFuture(lookup, preserveState: false);
    // A saved clip the player couldn't open streams instead, in this mount.
    final brokenFile = useState<String?>(null);
    final fallingBack =
        brokenFile.value != null && saved.data?.path == brokenFile.value;
    final clipFile = fallingBack ? null : saved.data;
    // The file whose fallback stream has been shown. A portrait that isn't
    // playing (hidden, or the app inactive) waits to stream, since the player
    // starts loading as soon as it exists; once shown, the stream stays.
    final streamedFor = useRef<String?>(null);
    final sourceKnown =
        lookup == null || saved.connectionState == ConnectionState.done;
    final lifecycle = useAppLifecycleState();
    final playing =
        showNativeVideo &&
        animationsOn &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed);
    // Keyed by URL so a new character never shows the previous one's poster
    // while its own loads.
    final posterImage = KeyedSubtree(
      key: ValueKey(poster),
      child:
          posterPlaceholder ??
          AvatarImageContent(
            imageUrl: poster,
            preferThumbnail: true,
            fallback: fallback,
          ),
    );
    final Widget artwork;
    if (videoUrl == null) {
      artwork = posterImage;
    } else if (isIos && !sourceKnown) {
      artwork = posterImage;
    } else if (dataSaverOn && (!isIos || clipFile == null)) {
      // A clip is several megabytes. Under data saver only an iOS clip
      // that is already saved plays.
      artwork = posterImage;
    } else if (isIos &&
        fallingBack &&
        !playing &&
        streamedFor.value != brokenFile.value) {
      artwork = posterImage;
    } else if (isIos) {
      if (fallingBack) streamedFor.value = brokenFile.value;
      final source = clipFile == null ? videoUrl : Uri.file(clipFile.path);
      artwork = IosAvatarVideo(
        key: ValueKey(source),
        url: source,
        // A saved clip that fails to play is dropped, and the clip streams.
        onFailed: clipFile == null
            ? null
            : () {
                unawaited(clips?.remove(videoUrl));
                // The player reports failure while it builds.
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (context.mounted) brokenFile.value = clipFile.path;
                });
              },
        // A streamed clip is saved only once its first frame is ready, so an
        // avatar scrolled past or hidden before then downloads nothing extra.
        onReady: clipFile == null && saveClip
            ? () {
                // Data saver may have come on since the clip started.
                if (ref.read(dataSaverProvider) ?? true) return;
                unawaited(clips?.fill(videoUrl));
              }
            : null,
        visible: showNativeVideo,
        playing: playing,
        poster: posterImage,
      );
    } else if (isAndroid) {
      artwork = AndroidTransparentAvatar(
        key: ValueKey(videoUrl),
        url: videoUrl,
        playing: playing,
        fallback: posterImage,
      );
    } else {
      artwork = _VideoAvatar(
        url: videoUrl,
        playing: playing,
        poster: posterImage,
      );
    }
    final scaled = Transform.scale(scale: artworkScale, child: artwork);
    return SizedBox.square(
      dimension: size,
      // A fixed tree shape keeps the iOS player across visibility changes.
      child: isIos && videoUrl != null
          ? scaled
          : AvatarClip(isAgent: true, child: scaled),
    );
  }
}

class _VideoAvatar extends HookWidget {
  const _VideoAvatar({
    required this.url,
    required this.playing,
    required this.poster,
  });

  final Uri url;
  final bool playing;
  final Widget poster;

  @override
  Widget build(BuildContext context) {
    final controller = useMemoized(
      () => VideoPlayerController.networkUrl(
        url,
        videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
      ),
      [url],
    );
    final ready = useState<VideoPlayerController?>(null);
    final failed = useListenableSelector(
      controller,
      () => controller.value.hasError,
    );
    useEffect(() {
      var active = true;
      Future<void> initialize() async {
        try {
          await controller.initialize();
          if (!active) return;
          await controller.setVolume(0);
          await controller.setLooping(true);
          if (active) ready.value = controller;
        } catch (_) {
          // Keep showing the poster.
        }
      }

      unawaited(initialize());
      return () {
        active = false;
        unawaited(controller.dispose().catchError((Object _) {}));
      };
    }, [controller]);
    useEffect(() {
      if (ready.value == controller) {
        unawaited(
          (playing ? controller.play() : controller.pause()).catchError((
            Object _,
          ) {
            if (context.mounted && ready.value == controller) {
              ready.value = null;
            }
          }),
        );
      }
      return null;
    }, [controller, ready.value, playing]);
    return ready.value == controller && !failed
        ? VideoPlayer(controller)
        : poster;
  }
}
