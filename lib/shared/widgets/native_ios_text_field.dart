import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';

/// Whether the composer uses [NativeIosTextField] on iOS.
///
/// Off under `flutter test`, where platform views can't run, so widget tests
/// keep exercising the Flutter `TextField`.
final bool nativeIosComposerEnabled =
    defaultTargetPlatform == TargetPlatform.iOS &&
    !Platform.environment.containsKey('FLUTTER_TEST');

/// A multiline text field backed by a native iOS `UITextView`.
///
/// It mirrors the parts of Flutter's `TextField` that a composer drives: a
/// [TextEditingController] for text and selection, a [FocusNode], input
/// formatters, a placeholder, and growth from one line up to [maxLines]. The
/// text view owns editing, so selection handles, the edit menu, autocorrect,
/// dictation, text replacement and cursor movement are the system's own.
///
/// Gaps against `TextField`: no styled spans (the controller's `buildTextSpan`
/// is not drawn), no content insertion (pasted images), no hardware-key
/// handling through Flutter, and no custom context menu.
class NativeIosTextField extends HookWidget {
  const NativeIosTextField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.style,
    required this.hintText,
    required this.hintColor,
    this.inputFormatters = const [],
    this.readOnly = false,
    this.maxLines = 10,
    this.horizontalInset = 0,
    this.verticalInset = 0,
    this.onTap,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final TextStyle style;
  final String hintText;
  final Color hintColor;
  final List<TextInputFormatter> inputFormatters;
  final bool readOnly;
  final int maxLines;
  final double horizontalInset;
  final double verticalInset;

  /// Called when the text view is tapped, after it takes focus.
  final VoidCallback? onTap;

  static const _viewType = 'buzz/native_ios_text_field';

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final fontSize = scaler.scale(style.fontSize ?? 14);
    final lineHeight = fontSize * (style.height ?? 1.2);
    final minHeight = lineHeight + 2 * verticalInset;
    final maxHeight = lineHeight * maxLines + 2 * verticalInset;
    final config = <String, Object?>{
      'fontFamily': style.fontFamily,
      'fontSize': fontSize,
      'fontWeight': (style.fontWeight ?? FontWeight.w400).value,
      'lineHeight': lineHeight,
      'letterSpacing': style.letterSpacing ?? 0,
      'textColor': (style.color ?? context.colors.onSurface).toARGB32(),
      'hintColor': hintColor.toARGB32(),
      'tintColor': context.colors.primary.toARGB32(),
      'placeholder': hintText,
      'dark': context.theme.brightness == Brightness.dark,
      'readOnly': readOnly,
      'horizontalInset': horizontalInset,
      'verticalInset': verticalInset,
    };
    final configKey = Object.hashAll(config.values);

    final channel = useState<MethodChannel?>(null);
    final contentHeight = useState(minHeight);
    // What the text view last held, so each side's own change is not echoed
    // back to it.
    final initial = useMemoized(() => _snapshot(controller.value), [
      controller,
    ]);
    final known = useRef<_Snapshot?>(null);
    final latest = useRef((
      formatters: inputFormatters,
      onTap: onTap,
      config: config,
    ));
    latest.value = (formatters: inputFormatters, onTap: onTap, config: config);

    useEffect(() {
      final native = channel.value;
      if (native == null) return null;

      void pushToNative() {
        final next = _snapshot(controller.value);
        if (known.value == next) return;
        known.value = next;
        native.invokeMethod<void>('setValue', {
          'text': next.text,
          'start': next.start,
          'end': next.end,
        });
      }

      void takeNativeValue(Map<Object?, Object?> arguments) {
        final text = arguments['text']! as String;
        final selection = TextSelection(
          baseOffset: arguments['start']! as int,
          extentOffset: arguments['end']! as int,
        );
        final old = controller.value;
        var value = TextEditingValue(text: text, selection: selection);
        if (value.text == old.text &&
            value.selection.start == old.selection.start &&
            value.selection.end == old.selection.end) {
          known.value = _snapshot(value);
          return;
        }
        // The text view's value is already what it shows; `pushToNative`
        // sends back only what the formatters then changed.
        known.value = _snapshot(value);
        for (final formatter in latest.value.formatters) {
          value = formatter.formatEditUpdate(old, value);
        }
        controller.value = value;
      }

      var nativeFocused = false;
      void pushFocus() {
        if (focusNode.hasFocus == nativeFocused) return;
        nativeFocused = focusNode.hasFocus;
        native.invokeMethod<void>('setFocused', focusNode.hasFocus);
      }

      native.setMethodCallHandler((call) async {
        final arguments = call.arguments as Map<Object?, Object?>?;
        switch (call.method) {
          case 'value':
            takeNativeValue(arguments!);
          case 'focus':
            nativeFocused = arguments!['focused']! as bool;
            if (nativeFocused) {
              focusNode.requestFocus();
            } else {
              focusNode.unfocus();
            }
          case 'height':
            contentHeight.value = (arguments!['height']! as num).toDouble();
          case 'tap':
            latest.value.onTap?.call();
          default:
            throw MissingPluginException(call.method);
        }
      });
      controller.addListener(pushToNative);
      focusNode.addListener(pushFocus);
      pushToNative();
      pushFocus();
      return () {
        controller.removeListener(pushToNative);
        focusNode.removeListener(pushFocus);
        native.setMethodCallHandler(null);
      };
    }, [channel.value, controller, focusNode]);

    useEffect(() {
      channel.value?.invokeMethod<void>('configure', latest.value.config);
      return null;
    }, [channel.value, configKey]);

    final height = contentHeight.value.clamp(minHeight, maxHeight);
    return Focus(
      focusNode: focusNode,
      canRequestFocus: !readOnly,
      child: SizedBox(
        height: height,
        child: UiKitView(
          viewType: _viewType,
          layoutDirection: Directionality.of(context),
          creationParamsCodec: const StandardMessageCodec(),
          creationParams: {
            ...config,
            'text': initial.text,
            'start': initial.start,
            'end': initial.end,
          },
          gestureRecognizers: {
            Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new),
          },
          onPlatformViewCreated: (id) {
            known.value = initial;
            channel.value = MethodChannel('$_viewType/$id');
          },
        ),
      ),
    );
  }
}

typedef _Snapshot = ({String text, int start, int end});

_Snapshot _snapshot(TextEditingValue value) {
  final length = value.text.length;
  final selection = value.selection;
  return (
    text: value.text,
    start: selection.isValid ? selection.start.clamp(0, length) : length,
    end: selection.isValid ? selection.end.clamp(0, length) : length,
  );
}
