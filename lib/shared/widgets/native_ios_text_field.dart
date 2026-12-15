import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';
import 'native_text_field_bridge.dart';
import 'native_text_runs.dart';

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
/// [TextEditingController] for text, selection and composing range, a
/// [FocusNode], input formatters, a placeholder, and growth from one line up
/// to [maxLines]. The text view owns editing, so selection handles, the edit
/// menu, autocorrect, dictation, text replacement, undo and cursor movement
/// are the system's own.
///
/// The view draws what the controller's `buildTextSpan` describes: the span
/// tree is flattened into style runs (see [nativeStyledText]) so Markdown and
/// chip styling stay in Dart. Hardware-key events reach Dart's key handling
/// through the engine, and [onKeyEvent] sees them first.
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
    this.onPasteImage,
    this.menuItems = const [],
    this.onMenuAction,
    this.onKeyEvent,
    this.keyChords = const [],
    this.runHistoryEdit,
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

  /// Called when the user pastes and the pasteboard holds only an image.
  final VoidCallback? onPasteImage;

  /// Items the native edit menu shows before the system's own, and what
  /// receives the id of the one chosen.
  final List<NativeTextMenuItem> menuItems;
  final ValueChanged<String>? onMenuAction;

  /// Sees hardware-key events first. Enter and Tab without modifiers, and
  /// each of [keyChords], are held back from the text view; an Enter this
  /// reports unhandled still inserts its newline.
  final FocusOnKeyEventCallback? onKeyEvent;
  final List<SingleActivator> keyChords;

  /// Runs an edit the native view made as an Undo (-1) or Redo (1), so the
  /// controller can restore what it held with the text.
  final void Function(int direction, VoidCallback body)? runHistoryEdit;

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
      'menu': [for (final item in menuItems) item.toMap()],
      'claimsKeys': onKeyEvent != null,
      'chords': [
        for (final chord in keyChords)
          {
            'key': chord.trigger.keyLabel.toLowerCase(),
            'command': chord.meta,
            'shift': chord.shift,
            'option': chord.alt,
            'control': chord.control,
          },
      ],
    };
    final configKey = config.toString();
    // The span tree colors its code and chips from these.
    final themeKey = Object.hash(
      context.colors.primary,
      context.colors.onSurface,
      context.colors.surface,
    );

    final channel = useState<MethodChannel?>(null);
    final contentHeight = useState(minHeight);
    // What the text view last held, so each side's own change is not echoed
    // back to it.
    final initial = useMemoized(() => nativeTextSnapshot(controller.value), [
      controller,
    ]);
    final latest = useRef((
      formatters: inputFormatters,
      onTap: onTap,
      onPasteImage: onPasteImage,
      onMenuAction: onMenuAction,
      runHistoryEdit: runHistoryEdit,
      config: config,
      style: style,
    ));
    latest.value = (
      formatters: inputFormatters,
      onTap: onTap,
      onPasteImage: onPasteImage,
      onMenuAction: onMenuAction,
      runHistoryEdit: runHistoryEdit,
      config: config,
      style: style,
    );

    NativeStyledText styledText() => nativeStyledText(
      context,
      controller.buildTextSpan(
        context: context,
        style: latest.value.style,
        withComposing: false,
      ),
      scaler: scaler,
    );
    final bridge = useRef<NativeTextFieldBridge?>(null);

    useEffect(() {
      final native = channel.value;
      if (native == null) return null;
      final fresh = NativeTextFieldBridge(
        channel: native,
        controller: controller,
        focusNode: focusNode,
        formatters: () => latest.value.formatters,
        styledText: styledText,
        initial: initial,
        onHeight: (height) => contentHeight.value = height,
        onTap: () => latest.value.onTap,
        onPasteImage: () => latest.value.onPasteImage,
        onMenuAction: () => latest.value.onMenuAction,
        runHistoryEdit: () => latest.value.runHistoryEdit,
      );
      bridge.value = fresh..attach();
      return () {
        fresh.dispose();
        bridge.value = null;
      };
    }, [channel.value, controller, focusNode]);

    // Theme, scale and text changes restyle the runs even when the value is
    // the same.
    useEffect(() {
      channel.value?.invokeMethod<void>('configure', latest.value.config);
      var cancelled = false;
      scheduleMicrotask(() {
        if (!cancelled) bridge.value?.pushToNative();
      });
      return () => cancelled = true;
    }, [channel.value, configKey, scaler, themeKey]);

    KeyEventResult handleKey(FocusNode node, KeyEvent event) {
      final result = onKeyEvent?.call(node, event) ?? KeyEventResult.ignored;
      if (result == KeyEventResult.ignored &&
          event is KeyDownEvent &&
          (event.logicalKey == LogicalKeyboardKey.enter ||
              event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
        bridge.value?.insertNewline();
      }
      return result;
    }

    final height = contentHeight.value.clamp(minHeight, maxHeight);
    // Only the first build's runs matter: they go out with the view's creation.
    final createdStyle = useRef<NativeStyledText?>(null);
    final created = createdStyle.value ??= styledText();
    return Focus(
      focusNode: focusNode,
      canRequestFocus: !readOnly,
      onKeyEvent: onKeyEvent == null ? null : handleKey,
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
            'runs': created.runs,
            'spoken': created.spoken,
          },
          gestureRecognizers: {
            Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new),
          },
          onPlatformViewCreated: (id) {
            channel.value = MethodChannel('$_viewType/$id');
          },
        ),
      ),
    );
  }
}
