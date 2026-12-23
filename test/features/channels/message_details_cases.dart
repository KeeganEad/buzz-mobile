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

  testWidgets('details keeps captioned photos out of the clipped preview', (
    tester,
  ) async {
    const url = 'https://example.com/photo.png';
    for (final gap in ['\n', '\n\n']) {
      await tester.pumpWidget(message('Caption$gap![photo]($url)'));
      await tester.pumpAndSettle();
      expect(find.text('Show more'), findsNothing);
      expect(_imagePreview(url), findsOneWidget);
      expect(tester.getSize(_imagePreview(url)).height, greaterThan(80));
    }
  });

  testWidgets('details keeps visible bullets and actions accessible', (
    tester,
  ) async {
    final launcher = _FakeUrlLauncher();
    String tree() => tester
        .binding
        .renderViews
        .single
        .owner!
        .semanticsOwner!
        .rootSemanticsNode!
        .toStringDeep();
    await tester.pumpWidget(
      message(
        'Summary:\n- First\n- Second\n- Third\n- Fourth\n- Fifth\n- Sixth\n\nMore',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tree(),
      stringContainsInOrder(['Summary:', 'First', 'Second', 'Third']),
    );
    expect(tree(), isNot(contains(RegExp('Fourth|Fifth|Sixth|\uFFFC'))));

    const url = 'https://example.org/plan';
    await tester.pumpWidget(
      message(
        '[Visible]($url)  \ntwo  \nthree  \nfour  \nhidden  \n[Secret](https://example.org/hidden)',
      ),
    );
    await tester.pumpAndSettle();
    expect(tree(), isNot(contains(RegExp('hidden|Secret'))));
    final visible = tester.getSemantics(find.bySemanticsLabel('Visible'));
    visible.owner!.performAction(visible.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(launcher.launched, [url]);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(launcher.launched, [url, url]);

    await tester.pumpWidget(
      message(
        '```dart\none\ntwo\nthree\nfour\nfive\nsix\n```\n\nMore',
        id: 'code',
      ),
    );
    await tester.pumpAndSettle();
    final copy = tester.getSemantics(find.bySemanticsLabel('Copy code'));
    expect(copy.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    expect(tree(), isNot(contains('six')));

    final key = 'a' * 64;
    final taps = <String>[];
    await tester.pumpWidget(
      _testable(
        MessageContent(
          content: '@Scout  \ntwo  \nthree  \nfour  \nhidden  \nsix',
          detailsId: 'mention',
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

    final mention = tester.getSemantics(
      find.bySemanticsLabel(RegExp('Scout')).last,
    );
    mention.owner!.performAction(mention.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(taps, [key]);
  });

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
      expect(find.byKey(const ValueKey('details-fade')), findsOneWidget);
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
    final text = List.filled(35, 'word').join(' ');
    await tester.pumpWidget(message(text, width: 160));
    await tester.pumpAndSettle();
    final bubble = find.byKey(const ValueKey('message-text-bubble-0'));
    final height = tester.getSize(bubble).height;
    expect(height, lessThan(120));
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    expect(tester.getSize(bubble).height, greaterThan(height));
    await tester.pumpWidget(message(text, details: false, width: 160));
    await tester.pumpAndSettle();
    expect(find.text('Show more'), findsNothing);
    expect(find.text('Show less'), findsNothing);
    expect(tester.getSize(bubble).height, greaterThan(height));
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

  testWidgets('details keeps the same lines in place through both settles', (
    tester,
  ) async {
    const text =
        '**Opening** line.\n\nNext line with **bold** words that wrap.\n\nLast paragraph.';
    await tester.pumpWidget(message(text, width: 270));
    await tester.pumpAndSettle();
    final surface = find.byType(LocalSendBubbleSurface);
    final opening = _findRich('Opening').first;
    final next = _findRich('Next line').first;
    final initial = tester.renderObject<RenderParagraph>(opening);
    final following = tester.renderObject<RenderParagraph>(next);
    Rect bounds(Finder line) =>
        tester.getRect(line).shift(-tester.getTopLeft(surface));
    final firstBounds = bounds(opening);
    final nextBounds = bounds(next);
    void expectStable() {
      expect(tester.renderObject(opening), same(initial));
      expect(tester.renderObject(next), same(following));
      expect(bounds(opening), firstBounds);
      expect(bounds(next), nextBounds);
    }

    for (final label in ['Show more', 'Show less']) {
      await tester.tap(find.text(label));
      await tester.pump();
      expectStable();
      await tester.pump(const Duration(milliseconds: 72));
      expectStable();
      await tester.pump(const Duration(milliseconds: 196));
      expectStable();
      await tester.pumpAndSettle();
      expectStable();
    }
  });

  testWidgets('details clips a long opening in place before the next block', (
    tester,
  ) async {
    const text = 'one  \ntwo  \nthree  \nfour  \nfive  \nsix\n\nLater block';
    await tester.pumpWidget(message(text));
    await tester.pumpAndSettle();
    final mask = find.byKey(const ValueKey('details-fade'));
    final next = _findRich('Later block');
    final opening = _findRich('one').first;
    final original = tester.renderObject<RenderParagraph>(opening);
    final collapsed = tester.getRect(mask);
    expect(tester.getRect(next).top, greaterThan(collapsed.bottom));
    expect(tester.getRect(opening).bottom, greaterThan(collapsed.bottom));
    expect(find.bySemanticsLabel('Later block'), findsNothing);
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(next).bottom,
      lessThanOrEqualTo(tester.getRect(mask).bottom + .1),
    );
    expect(tester.renderObject(opening), same(original));
    await tester.tap(find.text('Show less'));
    await tester.pumpAndSettle();
    expect(tester.getRect(mask), collapsed);
    expect(tester.renderObject(opening), same(original));
    expect(tester.getRect(next).top, greaterThan(collapsed.bottom));
  });

  testWidgets('details bubble and chevron bounce past both resting positions', (
    tester,
  ) async {
    final text = [
      'Brief',
      for (var i = 0; i < 6; i++) 'More detail $i.',
    ].join('\n\n');
    await tester.pumpWidget(message(text));
    await tester.pumpAndSettle();
    final bubble = find.byType(LocalSendBubbleSurface);
    final arrow = find.byKey(const ValueKey('details-expand-arrow'));
    double height() => tester.getSize(bubble).height;
    double sine() => tester.widget<Transform>(arrow).transform.entry(1, 0);
    final closed = height();
    for (final label in ['Show more', 'Show less']) {
      final opening = label == 'Show more';
      final start = height();
      await tester.tap(find.text(label));
      await tester.pump();
      expect(height(), closeTo(start, .01));
      await tester.pump(const Duration(milliseconds: 268));
      final peak = height();
      final arrowAtPeak = sine();
      await tester.pumpAndSettle();
      final end = height();
      expect(peak, opening ? greaterThan(end) : lessThan(end));
      expect((peak - end) / (end - start), closeTo(.0152, .002));
      expect(arrowAtPeak, lessThan(0));
      expect(sine(), closeTo(0, .001));
    }
    expect(height(), closed);
  });

  testWidgets('details height and arrow reverse together mid-spring', (
    tester,
  ) async {
    const text = 'Brief\n\nMore lines here.\n\nLast paragraph.';
    await tester.pumpWidget(message(text));
    await tester.pumpAndSettle();
    final arrow = find.byKey(const ValueKey('details-expand-arrow'));
    double height() => tester.getSize(find.byType(MessageContent)).height;
    double rotation() => tester.widget<Transform>(arrow).transform.entry(0, 0);
    final closed = height();
    expect(rotation(), 1);
    await tester.tap(find.text('Show more'));
    await tester.pump();
    expect(height(), closeTo(closed, .01));
    await tester.pump(const Duration(milliseconds: 64));
    final mid = height();
    final turn = rotation();
    expect(mid, greaterThan(closed));
    expect(turn, inExclusiveRange(-1, 1));
    await tester.tap(find.text('Show less'));
    await tester.pump();
    expect(height(), closeTo(mid, .01));
    expect(rotation(), closeTo(turn, .001));
    await tester.pumpAndSettle();
    expect(height(), closed);
    expect(rotation(), 1);
    expect(_findRich('Last paragraph.'), findsNothing);
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    expect(height(), greaterThan(mid));
    expect(rotation(), -1);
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
    expect(_findRich('Last paragraph.'), findsWidgets);
    await tester.pumpAndSettle();
    expect(mid, inExclusiveRange(height(), open));
    await tester.pumpWidget(message(text, open: true, reduced: true));
    await tester.tap(find.text('Show more'));
    await tester.pump();
    expect(height(), open);
    await tester.tap(find.text('Show less'));
    await tester.pump();
    expect(_findRich('Last paragraph.'), findsNothing);
  });
}
