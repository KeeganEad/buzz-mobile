import 'dart:async';
import 'dart:ui' show FlutterView;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// iOS interactive keyboard dismissal: drag a message list down into the
/// keyboard and the real keyboard follows the finger, then finishes closing
/// or springs back on release, as in the system Messages app.
///
/// UIKit runs the dismissal itself (see the native
/// `InteractiveKeyboardCoordinator`), only for drags that start on an
/// [InteractiveKeyboardDismissRegion]. The engine hears nothing while the
/// keyboard moves, so the native side reports the keyboard's live height as
/// [inset] until it settles, and [InteractiveKeyboardInsetScope] hands that to
/// layout.
abstract final class InteractiveKeyboard {
  /// Whether this platform runs the interactive dismissal.
  static bool get enabled => defaultTargetPlatform == TargetPlatform.iOS;

  /// The keyboard's logical height while a drag moves it, or null when the
  /// engine's own insets apply.
  static final inset = ValueNotifier<double?>(null);

  static const _channel = MethodChannel('buzz/interactive_keyboard');
  static var _listening = false;

  static void _listen() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'inset') throw MissingPluginException(call.method);
      inset.value = (call.arguments as num?)?.toDouble();
    });
  }

  /// The bottom keyboard inset layout should use, in logical pixels.
  static double logicalBottomInset(FlutterView view) =>
      inset.value ?? view.viewInsets.bottom / view.devicePixelRatio;

  /// Whether the keyboard is up, counting one a drag is moving.
  static bool isVisible(FlutterView view) =>
      (inset.value ?? view.viewInsets.bottom) > 0;
}

/// Overrides [MediaQueryData.viewInsets] with [InteractiveKeyboard.inset]
/// while a drag moves the keyboard. Place above every [Scaffold] that resizes
/// for the keyboard.
class InteractiveKeyboardInsetScope extends HookWidget {
  final Widget child;

  const InteractiveKeyboardInsetScope({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    if (!InteractiveKeyboard.enabled) return child;
    useEffect(() {
      InteractiveKeyboard._listen();
      return null;
    }, const []);
    return ValueListenableBuilder<double?>(
      valueListenable: InteractiveKeyboard.inset,
      child: child,
      builder: (context, inset, child) {
        if (inset == null) return child!;
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(
            viewInsets: media.viewInsets.copyWith(bottom: inset),
          ),
          child: child!,
        );
      },
    );
  }
}

/// Lets a drag that starts in [child] move the keyboard.
class InteractiveKeyboardDismissRegion extends HookWidget {
  final Widget child;

  const InteractiveKeyboardDismissRegion({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final pointers = useRef(<int>{});
    useEffect(
      () => () {
        if (pointers.value.isNotEmpty) _arm(false);
      },
      const [],
    );
    if (!InteractiveKeyboard.enabled) return child;

    void down(PointerDownEvent event) {
      if (pointers.value.isEmpty) _arm(true);
      pointers.value.add(event.pointer);
    }

    void up(PointerEvent event) {
      if (!pointers.value.remove(event.pointer)) return;
      if (pointers.value.isEmpty) _arm(false);
    }

    return Listener(
      onPointerDown: down,
      onPointerUp: up,
      onPointerCancel: up,
      child: child,
    );
  }

  static void _arm(bool armed) => unawaited(
    InteractiveKeyboard._channel.invokeMethod<void>('setArmed', armed),
  );
}
