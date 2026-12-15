import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'native_text_runs.dart';

/// One item the native edit menu adds before the system's own.
class NativeTextMenuItem {
  const NativeTextMenuItem({
    required this.id,
    required this.title,
    this.children = const [],
    this.requiresSelection = false,
    this.requiresText = false,
  });

  /// What [NativeTextFieldBridge.onMenuAction] receives when it is chosen.
  final String id;
  final String title;

  /// When not empty, this item opens a submenu of these items.
  final List<NativeTextMenuItem> children;

  /// Shown only while text is selected.
  final bool requiresSelection;

  /// Shown only while the pasteboard also holds text, so the system's Paste
  /// keeps the text and this item takes the image.
  final bool requiresText;

  Map<String, Object?> toMap() => {
    'id': id,
    'title': title,
    if (children.isNotEmpty) 'children': [for (final c in children) c.toMap()],
    if (requiresSelection) 'requiresSelection': true,
    if (requiresText) 'requiresText': true,
  };
}

typedef NativeTextSnapshot = ({String text, int start, int end});

NativeTextSnapshot nativeTextSnapshot(TextEditingValue value) {
  final length = value.text.length;
  final selection = value.selection;
  return (
    text: value.text,
    start: selection.isValid ? selection.start.clamp(0, length) : length,
    end: selection.isValid ? selection.end.clamp(0, length) : length,
  );
}

/// The Dart end of one native text view's method channel.
///
/// Dart owns the value: edits arrive as `value` calls and are run through the
/// formatters into the controller, and controller changes go out as
/// `setValue` with the styled runs the controller's span tree describes. Each
/// side's own change is not echoed back to it.
class NativeTextFieldBridge {
  NativeTextFieldBridge({
    required this.channel,
    required this.controller,
    required this.focusNode,
    required this.formatters,
    required this.styledText,
    required this.initial,
    required this.onHeight,
    required this.onTap,
    required this.onPasteImage,
    required this.onMenuAction,
    required this.runHistoryEdit,
  });

  final MethodChannel channel;
  final TextEditingController controller;
  final FocusNode focusNode;
  final List<TextInputFormatter> Function() formatters;
  final NativeStyledText Function() styledText;
  final ValueChanged<double> onHeight;
  final VoidCallback? Function() onTap;
  final VoidCallback? Function() onPasteImage;
  final ValueChanged<String>? Function() onMenuAction;

  /// Runs [body] with the controller told which way the history is moving,
  /// for an Undo (-1) or Redo (1) the native view performed.
  final void Function(int direction, VoidCallback body)? Function()
  runHistoryEdit;

  /// What the native view held when it was created.
  NativeTextSnapshot initial;

  late NativeTextSnapshot _known = initial;
  late String _sentStyle = _styleSignature(styledText());
  bool _nativeFocused = false;

  static String _styleSignature(NativeStyledText styled) =>
      '${styled.runs}|${styled.spoken}';

  void attach() {
    channel.setMethodCallHandler(_handleCall);
    controller.addListener(pushToNative);
    focusNode.addListener(pushFocus);
    pushFocus();
    // Building the span reads the theme, which a hook may not do while it
    // initializes.
    scheduleMicrotask(() {
      if (!_disposed) pushToNative();
    });
  }

  bool _disposed = false;

  void dispose() {
    _disposed = true;
    controller.removeListener(pushToNative);
    focusNode.removeListener(pushFocus);
    channel.setMethodCallHandler(null);
  }

  Future<Object?> _handleCall(MethodCall call) async {
    final arguments = call.arguments as Map<Object?, Object?>?;
    switch (call.method) {
      case 'value':
        _takeNativeValue(arguments!);
      case 'focus':
        _nativeFocused = arguments!['focused']! as bool;
        if (_nativeFocused) {
          focusNode.requestFocus();
        } else {
          focusNode.unfocus();
        }
      case 'height':
        onHeight((arguments!['height']! as num).toDouble());
      case 'tap':
        onTap()?.call();
      case 'pasteImage':
        onPasteImage()?.call();
      case 'menuAction':
        onMenuAction()?.call(arguments!['id']! as String);
      default:
        throw MissingPluginException(call.method);
    }
    return null;
  }

  void pushToNative() {
    final next = nativeTextSnapshot(controller.value);
    final styled = styledText();
    final style = _styleSignature(styled);
    if (_known == next && _sentStyle == style) return;
    assert(
      styled.length == next.text.length,
      'The span tree covers ${styled.length} characters of '
      '${next.text.length}; native offsets would drift',
    );
    _known = next;
    _sentStyle = style;
    channel.invokeMethod<void>('setValue', {
      'text': next.text,
      'start': next.start,
      'end': next.end,
      'runs': styled.runs,
      'spoken': styled.spoken,
    });
  }

  void pushFocus() {
    if (focusNode.hasFocus == _nativeFocused) return;
    _nativeFocused = focusNode.hasFocus;
    channel.invokeMethod<void>('setFocused', focusNode.hasFocus);
  }

  /// Tells the native view a claimed Enter went unhandled, so it inserts the
  /// newline the system would have.
  void insertNewline() => channel.invokeMethod<void>('insertNewline');

  void _takeNativeValue(Map<Object?, Object?> arguments) {
    final history = arguments['history'] as int? ?? 0;
    final run = runHistoryEdit();
    if (history != 0 && run != null) {
      run(history, () => _applyNativeValue(arguments));
    } else {
      _applyNativeValue(arguments);
    }
  }

  void _applyNativeValue(Map<Object?, Object?> arguments) {
    final text = arguments['text']! as String;
    final selection = TextSelection(
      baseOffset: arguments['start']! as int,
      extentOffset: arguments['end']! as int,
    );
    final composingStart = arguments['composingStart'] as int? ?? -1;
    final composingEnd = arguments['composingEnd'] as int? ?? -1;
    final composing = composingStart < 0
        ? TextRange.empty
        : TextRange(start: composingStart, end: composingEnd);
    final old = controller.value;
    var value = TextEditingValue(
      text: text,
      selection: selection,
      composing: composing,
    );
    if (value.text == old.text &&
        value.selection.start == old.selection.start &&
        value.selection.end == old.selection.end &&
        value.composing == old.composing) {
      _known = nativeTextSnapshot(value);
      return;
    }
    // The text view's value is already what it shows; `pushToNative` sends
    // back only what the formatters then changed.
    _known = nativeTextSnapshot(value);
    for (final formatter in formatters()) {
      value = formatter.formatEditUpdate(old, value);
    }
    controller.value = value;
  }
}
