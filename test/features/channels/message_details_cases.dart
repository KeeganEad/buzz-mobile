part of 'message_content_test.dart';

void messageDetailsTests() {
  Widget message(
    String text, {
    bool details = true,
    bool open = false,
    String id = 'a',
    double width = 320,
    bool reduced = false,
  }) => _testable(
    SingleChildScrollView(
      child: SizedBox(
        width: width,
        child: MessageContent(
          content: text,
          detailsId: id,
          openDetails: open,
          bubble: true,
          baseStyle: chatBodyTextStyle,
          tags: details
              ? const [
                  ['audience', 'details'],
                ]
              : const [],
        ),
      ),
    ),
    disableAnimations: reduced,
  );

  testWidgets('details resolves qualified mentions across the whole message', (
    tester,
  ) async {
    final key = 'a' * 64;
    final taps = <String>[];
    await tester.pumpWidget(
      _testable(
        MessageContent(
          content: '@Scout\n\n@Scout ($key)',
          detailsId: 'mentions',
          bubble: true,
          tags: [
            ['audience', 'details'],
            ['p', key],
          ],
          mentionNames: {key: 'Scout'},
          onMentionTap: taps.add,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(_findRich('@Scout').first);
    expect(taps, isEmpty);
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    await tester.tap(_findRich('@Scout').first);
    expect(taps, isEmpty);
    await tester.tap(find.text('Scout (aaaaaaaa…aaaa)'));
    expect(taps, [key]);

    await tester.pumpWidget(
      _testable(
        MessageContent(
          content: '@Scout  \ntwo  \nthree  \nfour  \nhidden',
          detailsId: 'inline',
          bubble: true,
          tags: [
            ['audience', 'details'],
            ['p', key],
          ],
          mentionLabels: {key: 'Scout (design)'},
          mentionNames: {key: 'Scout'},
          onMentionTap: taps.add,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp(r'@Scout \(design\)')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Scout (design)'));
    expect(taps, [key, key]);
  });

  testWidgets(
    'folded details hides clipped text and code from focus and semantics',
    (tester) async {
      await tester.pumpWidget(
        message('one  \ntwo  \nthree  \nfour  \nhidden\n```dart\nsecret\n```'),
      );
      await tester.pumpAndSettle();
      String tree() => tester
          .binding
          .renderViews
          .single
          .owner!
          .semanticsOwner!
          .rootSemanticsNode!
          .toStringDeep();
      expect(tree(), contains('four'));
      expect(tree(), isNot(contains(RegExp('hidden|secret|Copy code'))));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(Focus.of(tester.element(find.text('Show more'))).hasFocus, isTrue);
      await tester.tap(find.text('Show more'));
      await tester.pumpAndSettle();
      expect(tree(), contains('hidden'));
      expect(find.byTooltip('Copy code'), findsOneWidget);
      await tester.pumpWidget(
        message('```dart\none\ntwo\nthree\nfour\nfive\n```', id: 'code'),
      );
      await tester.pumpAndSettle();
      expect(tree(), contains('one'));
      expect(tree(), isNot(contains('five')));
      await tester.tap(find.text('Show more'));
      await tester.pumpAndSettle();
      expect(tree(), contains('Copy code'));

      await tester.pumpWidget(
        message(
          'Summary:\n- alpha\n- bravo\n- charlie\n- delta\n- echo\n- foxtrot\n\nMore',
          id: 'bullets',
        ),
      );
      await tester.pumpAndSettle();
      const visible = 'Summary:\nalpha\nbravo\ncharlie';
      expect(find.text(visible), findsOneWidget);
      expect(find.bySemanticsLabel(visible), findsOneWidget);
      expect(tree(), isNot(contains(RegExp('delta|echo|foxtrot|\uFFFC'))));
    },
  );

  testWidgets(
    'details remeasures the same message when the bubble width changes',
    (tester) async {
      final text = List.filled(7, 'word').join(' ');
      await tester.pumpWidget(message(text, width: 160));
      await tester.pumpAndSettle();
      expect(find.text('Show more'), findsOneWidget);
      await tester.pumpWidget(message(text, width: 400));
      await tester.pumpAndSettle();
      expect(find.text('Show more'), findsNothing);
    },
  );

  testWidgets(
    'details shows four lines before offering expansion on the fifth',
    (tester) async {
      const four = 'one  \ntwo  \nthree  \nfour';
      await tester.pumpWidget(message(four));
      await tester.pumpAndSettle();
      expect(find.text('Show more'), findsNothing);
      await tester.pumpWidget(message('$four  \nfive'));
      await tester.pumpAndSettle();
      expect(find.text('Show more'), findsOneWidget);
    },
  );

  testWidgets(
    'details reveals later blocks and folds back to the opening brief',
    (tester) async {
      await tester.pumpWidget(
        message('# Heading\n\nOpening\n\nPreview\n\nHidden paragraph'),
      );
      await tester.pumpAndSettle();
      expect(_findRich('Opening'), findsWidgets);
      expect(find.bySemanticsLabel('Heading'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text('Show more'),
          matching: find.byType(LocalSendBubbleSurface),
        ),
        findsOneWidget,
      );
      final control = find.byType(TextButton);
      void expectToggle(bool expanded) {
        final node = tester.getSemantics(control);
        expect(
          node,
          isSemantics(
            isButton: true,
            hasExpandedState: true,
            isExpanded: expanded,
          ),
        );
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      }

      expectToggle(false);
      final surface = find.byType(LocalSendBubbleSurface);
      expect(
        tester.getCenter(control).dx,
        closeTo(tester.getCenter(surface).dx, .1),
      );
      expect(
        tester.widget<TextButton>(control).style?.alignment,
        Alignment.bottomCenter,
      );
      expect(_findRich('Hidden paragraph'), findsNothing);
      await tester.tap(find.text('Show more'));
      await tester.pumpAndSettle();
      expectToggle(true);
      expect(_findRich('Hidden paragraph'), findsWidgets);
      await tester.tap(find.text('Show less'));
      await tester.pumpAndSettle();
      expect(_findRich('Hidden paragraph'), findsNothing);
    },
  );

  testWidgets('details measures wrapping and leaves ordinary messages alone', (
    tester,
  ) async {
    final text = "${List.filled(35, 'word').join(' ')} hidden";
    await tester.pumpWidget(message(text, width: 160));
    await tester.pumpAndSettle();
    final bubble = find.byKey(const ValueKey('message-text-bubble-0'));
    final height = tester.getSize(bubble).height;
    expect(height, lessThan(120));
    expect(find.bySemanticsLabel(RegExp('hidden')), findsNothing);
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    expect(tester.getSize(bubble).height, greaterThan(height));
    await tester.pumpWidget(message(text, details: false, width: 160));
    await tester.pumpAndSettle();
    expect(find.text('Show more'), findsNothing);
    expect(find.text('Show less'), findsNothing);
    expect(tester.getSize(bubble).height, greaterThan(height));
  });

  testWidgets('details offers readable link labels and distinguishes embeds', (
    tester,
  ) async {
    final url = 'https://example.org/${'x' * 1300}';
    await tester.pumpWidget(
      message(
        '[Release blocked](buzz://channel/580ca78b-9dae-46f3-8854-bd671853ba32)\n'
        '[Diagram](https://example.org/d.png)\n![Diagram](https://example.org/d.png)\n\nMore',
      ),
    );
    await tester.pumpAndSettle();
    const labels = 'Release blocked\nDiagram\nImage';
    expect(find.text(labels), findsOneWidget);
    expect(find.bySemanticsLabel(labels), findsOneWidget);
    await tester.pumpWidget(message('  [Schedule]($url)'));
    await tester.pumpAndSettle();
    expect(find.text('Link'), findsOneWidget);
    expect(find.bySemanticsLabel('Link'), findsOneWidget);
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    expect(_findRich('Schedule'), findsWidgets);
  });

  testWidgets('short details have no toggle, including when auto-opened', (
    tester,
  ) async {
    for (final open in [false, true]) {
      await tester.pumpWidget(message('Short', open: open));
      await tester.pumpAndSettle();
      expect(find.text('Show more'), findsNothing);
      expect(find.text('Show less'), findsNothing);
    }
  });

  testWidgets('latest own details opens once and respects manual collapse', (
    tester,
  ) async {
    const text = 'Brief\n\nExtra';
    await tester.pumpWidget(message(text, open: true));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show less'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(message(text, open: true));
    await tester.pumpAndSettle();
    expect(find.text('Show more'), findsOneWidget);
    await tester.pumpWidget(message(text, open: true, id: 'b'));
    await tester.pumpAndSettle();
    expect(find.text('Show less'), findsOneWidget);
  });

  testWidgets(
    'details keeps a caption readable before loading a distant photo',
    (tester) async {
      await tester.pumpWidget(
        message('Caption${'\n' * 20000}![photo](https://example.org/a.jpg)'),
      );
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Caption'), findsOneWidget);
      expect(find.text('Show more'), findsOneWidget);
    },
  );

  testWidgets('an auto-opened message folds smoothly on the first tap', (
    tester,
  ) async {
    const text = 'Summary\n\nFull explanation.\n\nLast paragraph.';
    await tester.pumpWidget(message(text, open: true));
    await tester.pumpAndSettle();
    double height() => tester.getSize(find.byType(MessageContent)).height;
    final open = height();
    await tester.tap(find.text('Show less'));
    await tester.pump();
    expect(height(), open);
    await tester.pump(const Duration(milliseconds: 64));
    final mid = height();
    expect(_findRich('Summary'), findsWidgets);
    await tester.pumpAndSettle();
    final closed = height();
    expect(mid, inExclusiveRange(closed, open));
    await tester.tap(find.text('Show more'));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 64));
    expect(height(), inExclusiveRange(closed, open));
    await tester.tap(find.text('Show less'));
    await tester.pumpAndSettle();
    expect(find.text('Show more'), findsOneWidget);
    await tester.pumpWidget(message(text, open: true, reduced: true));
    await tester.tap(find.text('Show more'));
    await tester.pump();
    expect(height(), open);
    await tester.tap(find.text('Show less'));
    await tester.pump();
    expect(_findRich('Last paragraph.'), findsNothing);
  });
}
