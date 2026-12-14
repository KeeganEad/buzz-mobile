import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// Keeps one silent native player for the life of the portrait.
///
/// While [visible] is false the layer is hidden behind the poster rather than
/// removed, so a returning route resumes the loaded video instead of fetching
/// it again. [playing] pauses and resumes that same player.
class IosAvatarVideo extends HookWidget {
  const IosAvatarVideo({
    super.key,
    required this.url,
    required this.visible,
    required this.playing,
    required this.poster,
    this.onFailed,
    this.onReady,
  });

  final Uri url;
  final bool visible;
  final bool playing;
  final Widget poster;

  /// Called once if the player cannot load or play [url].
  final VoidCallback? onFailed;

  /// Called once, the first time the player shows [url]'s first frame.
  final VoidCallback? onReady;

  @override
  Widget build(BuildContext context) {
    final channel = useState<MethodChannel?>(null);
    final state = useState('loading');
    useEffect(() {
      final current = channel.value;
      if (current == null) return null;
      var active = true;
      var receivedEvent = false;
      current.setMethodCallHandler((call) async {
        if (active && call.method == 'state') {
          receivedEvent = true;
          state.value = call.arguments as String;
        }
      });
      Future<void> readState() async {
        try {
          final initial = await current.invokeMethod<String>('state');
          if (active && !receivedEvent) state.value = initial ?? 'loading';
        } on PlatformException {
          if (active) state.value = 'failed';
        } on MissingPluginException {
          if (active) state.value = 'failed';
        }
      }

      readState();
      return () {
        active = false;
        current.setMethodCallHandler(null);
      };
    }, [channel.value]);
    useEffect(() {
      unawaited(_setPlaying(channel.value, playing));
      return null;
    }, [channel.value, playing]);
    useEffect(() {
      final current = channel.value;
      // Flutter defers native view disposal, so stop playback explicitly.
      return () => unawaited(_setPlaying(current, false));
    }, [channel.value]);
    final failed = state.value == 'failed';
    useEffect(() {
      if (failed) onFailed?.call();
      return null;
    }, [failed]);
    final ready = visible && state.value == 'ready';
    final wasReady = useRef(false);
    useEffect(() {
      if (ready && !wasReady.value) {
        wasReady.value = true;
        onReady?.call();
      }
      return null;
    }, [ready]);
    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: AnimatedOpacity(
            opacity: ready ? 0 : 1,
            duration: ready ? const Duration(milliseconds: 160) : Duration.zero,
            child: poster,
          ),
        ),
        if (state.value != 'failed')
          IgnorePointer(
            child: Opacity(
              opacity: ready ? 1 : 0,
              child: UiKitView(
                viewType: 'buzz/avatar-video',
                creationParams: {'url': url.toString()},
                creationParamsCodec: const StandardMessageCodec(),
                onPlatformViewCreated: (id) {
                  if (context.mounted) {
                    channel.value = MethodChannel('buzz/avatar-video/$id');
                  }
                },
              ),
            ),
          ),
      ],
    );
  }
}

Future<void> _setPlaying(MethodChannel? channel, bool playing) async {
  if (channel == null) return;
  try {
    await channel.invokeMethod<void>('setPlaying', playing);
  } on PlatformException {
    // The state listener reports failures.
  } on MissingPluginException {
    // The view is already gone.
  }
}
