part of 'message_content_test.dart';

void messageDetailsTests() {
  Widget message(
    String text, {
    bool open = false,
    String id = 'a',
    bool reduced = false,
  }) => _testable(
    SingleChildScrollView(
      child: SizedBox(
        width: 320,
        child: MessageContent(
          content: text,
          detailsId: id,
          openDetails: open,
          bubble: true,
          baseStyle: chatBodyTextStyle,
          tags: const [
            ['audience', 'details'],
          ],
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
  });

  testWidgets('folded details keeps the whole opening and its actions', (
    tester,
  ) async {
    await tester.pumpWidget(
      message('# Heading\none  \ntwo  \nthree  \nfour  \nfive\n\nLater'),
    );
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('five')), findsOneWidget);
    expect(_findRich('Later'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(_findRich('Later'), findsWidgets);

    await tester.pumpWidget(
      message(
        '```dart\none\n\ntwo\nthree\nfour\nfive\n```\n\nLater',
        id: 'code',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Copy code'), findsOneWidget);
    expect(_findRich('Later'), findsNothing);
    await tester.pumpWidget(
      message('<!-- note -->\nOpening\n\nLater', id: 'comment'),
    );
    await tester.pumpAndSettle();
    expect(_findRich('Opening'), findsWidgets);
    expect(_findRich('Later'), findsNothing);
  });

  testWidgets(
    'details reveals later blocks and folds back to the opening brief',
    (tester) async {
      await tester.pumpWidget(
        message('# Heading\n\nOpening\n\nPreview\n\nHidden paragraph'),
      );
      await tester.pumpAndSettle();
      expect(_findRich('Opening'), findsWidgets);
      expect(_findRich('Heading'), findsWidgets);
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
