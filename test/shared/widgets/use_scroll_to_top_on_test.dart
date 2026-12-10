import 'package:buzz/shared/widgets/use_scroll_to_top_on.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_test/flutter_test.dart';

class _List extends HookWidget {
  const _List(this.signal, this.controller);

  final ValueNotifier<int> signal;
  final ScrollController controller;

  @override
  Widget build(BuildContext context) {
    useScrollToTopOn(signal, controller);
    return ListView.builder(
      controller: controller,
      itemExtent: 50,
      itemCount: 100,
      itemBuilder: (_, index) => Text('$index'),
    );
  }
}

class _Signal extends ValueNotifier<int> {
  _Signal() : super(0);

  bool get listening => hasListeners;
}

void main() {
  for (final reducedMotion in [false, true]) {
    testWidgets('a signal scrolls back to the top, reduced motion '
        '$reducedMotion', (tester) async {
      final signal = ValueNotifier(0);
      final controller = ScrollController();
      addTearDown(signal.dispose);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reducedMotion),
            child: _List(signal, controller),
          ),
        ),
      );
      controller.jumpTo(1000);
      await tester.pump();
      signal.value++;
      await tester.pump();
      if (!reducedMotion) {
        expect(controller.offset, greaterThan(0));
        await tester.pumpAndSettle();
      }
      expect(controller.offset, 0);
    });
  }

  testWidgets('stops listening once gone', (tester) async {
    final signal = _Signal();
    final controller = ScrollController();
    addTearDown(signal.dispose);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: _List(signal, controller)));
    expect(signal.listening, isTrue);
    await tester.pumpWidget(const SizedBox());
    expect(signal.listening, isFalse);
  });
}
