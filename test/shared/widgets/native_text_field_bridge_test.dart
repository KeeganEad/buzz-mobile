import 'package:buzz/shared/widgets/native_text_field_bridge.dart';
import 'package:buzz/shared/widgets/native_text_runs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _UpperCaseFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) => newValue.copyWith(text: newValue.text.toUpperCase());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/native_text_field');

  late TextEditingController controller;
  late FocusNode focusNode;
  late List<MethodCall> sent;
  late NativeTextFieldBridge bridge;
  late List<String> events;
  var runs = <Map<String, Object?>>[];
  var formatters = <TextInputFormatter>[];

  Future<void> fromNative(String method, Map<String, Object?> arguments) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, arguments),
          ),
          (_) {},
        );
  }

  setUp(() {
    controller = TextEditingController(text: 'hello');
    focusNode = FocusNode();
    sent = [];
    events = [];
    formatters = [];
    runs = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          sent.add(call);
          return null;
        });
    bridge = NativeTextFieldBridge(
      channel: channel,
      controller: controller,
      focusNode: focusNode,
      formatters: () => formatters,
      styledText: () => NativeStyledText(
        runs: runs,
        spoken: controller.text,
        length: controller.text.length,
      ),
      initial: nativeTextSnapshot(controller.value),
      onHeight: (height) => events.add('height $height'),
      onTap: () =>
          () => events.add('tap'),
      onPasteImage: () =>
          () => events.add('pasteImage'),
      onMenuAction: () =>
          (id) => events.add('menu $id'),
      runHistoryEdit: () => (direction, body) {
        events.add('history $direction');
        body();
      },
    )..attach();
    sent.clear();
  });

  tearDown(() {
    bridge.dispose();
    focusNode.dispose();
    controller.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('a native edit reaches the controller through the formatters, with '
      'its composing range, and is not echoed back', () async {
    formatters = [_UpperCaseFormatter()];
    await fromNative('value', {
      'text': 'hellos',
      'start': 6,
      'end': 6,
      'composingStart': 5,
      'composingEnd': 6,
    });

    expect(controller.text, 'HELLOS');
    expect(controller.selection, const TextSelection.collapsed(offset: 6));
    expect(controller.value.composing, const TextRange(start: 5, end: 6));
    await pumpEventQueue();
    // The formatter changed the text, so only that goes back.
    expect(sent.map((c) => c.method), ['setValue']);
    expect(sent.single.arguments['text'], 'HELLOS');

    sent.clear();
    await fromNative('value', {'text': 'HELLOS', 'start': 6, 'end': 6});
    await pumpEventQueue();
    expect(sent, isEmpty);
    expect(controller.value.composing, TextRange.empty);
  });

  test(
    'a native Undo or Redo runs the edit inside the history scope',
    () async {
      await fromNative('value', {
        'text': 'hell',
        'start': 4,
        'end': 4,
        'history': -1,
      });
      await fromNative('value', {'text': 'hello', 'start': 5, 'end': 5});

      expect(events, ['history -1']);
      expect(controller.text, 'hello');
    },
  );

  test('a controller change goes out with its style runs, and a restyle '
      'alone is sent once', () async {
    controller.value = const TextEditingValue(
      text: 'hello **b**',
      selection: TextSelection.collapsed(offset: 11),
    );
    runs = [
      {'start': 6, 'end': 8, 'size': 0.01},
    ];
    bridge.pushToNative();
    await pumpEventQueue();

    expect(sent.map((c) => c.method), ['setValue', 'setValue']);
    expect(sent.last.arguments, {
      'text': 'hello **b**',
      'start': 11,
      'end': 11,
      'runs': [
        {'start': 6, 'end': 8, 'size': 0.01},
      ],
      'spoken': 'hello **b**',
    });

    sent.clear();
    bridge.pushToNative();
    await pumpEventQueue();
    expect(sent, isEmpty);
  });

  test('taps, image pastes, menu actions and height reach their '
      'callbacks', () async {
    await fromNative('tap', {});
    await fromNative('pasteImage', {});
    await fromNative('menuAction', {'id': 'format:2'});
    await fromNative('height', {'height': 42});

    expect(events, ['tap', 'pasteImage', 'menu format:2', 'height 42.0']);
  });
}
