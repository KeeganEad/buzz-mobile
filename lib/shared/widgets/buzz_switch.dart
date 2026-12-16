import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// Uses the installed iOS version's switch, with Flutter handling input.
class BuzzSwitch extends HookWidget {
  const BuzzSwitch({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      return Switch.adaptive(value: value, onChanged: onChanged);
    }
    final channel = useState<MethodChannel?>(null);
    final hasFocus = useState(false);
    final highlightMode = useState(FocusManager.instance.highlightMode);
    useEffect(() {
      void listener(FocusHighlightMode mode) => highlightMode.value = mode;
      FocusManager.instance.addHighlightModeListener(listener);
      return () => FocusManager.instance.removeHighlightModeListener(listener);
    }, const []);
    final enabled = onChanged != null;
    final dark = Theme.of(context).brightness == Brightness.dark;
    // The hidden Flutter switch paints no focus ring, so UIKit draws one.
    final focused =
        hasFocus.value && highlightMode.value == FocusHighlightMode.traditional;
    final options = {
      'value': value,
      'enabled': enabled,
      'dark': dark,
      'focused': focused,
    };
    final current = channel.value;
    useEffect(() {
      if (current != null) {
        unawaited(
          current
              .invokeMethod<void>('update', options)
              .onError<MissingPluginException>((_, _) {}),
        );
      }
      return null;
    }, [current, value, enabled, dark, focused]);

    return SizedBox(
      width: 64,
      height: 48,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ExcludeSemantics(
            child: ExcludeFocus(
              child: UiKitView(
                viewType: 'buzz/switch',
                creationParams: options,
                creationParamsCodec: const StandardMessageCodec(),
                onPlatformViewCreated: (id) {
                  if (context.mounted) {
                    channel.value = MethodChannel('buzz/switch/$id');
                  }
                },
              ),
            ),
          ),
          // Keep the existing adaptive switch's gestures, keyboard handling
          // and merged row semantics. UIKit supplies only the visible control.
          Opacity(
            opacity: 0,
            alwaysIncludeSemantics: true,
            child: Switch.adaptive(
              value: value,
              onChanged: onChanged,
              onFocusChange: (focus) => hasFocus.value = focus,
            ),
          ),
        ],
      ),
    );
  }
}
