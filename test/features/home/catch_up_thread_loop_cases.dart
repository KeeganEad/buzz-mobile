part of 'catch_up_page_test.dart';

/// Serves a thread summary for every summary lookup.
class _SummaryRelay extends _ReactionRelay {
  _SummaryRelay(this.replyCount);
  final int replyCount;

  int get summaryQueries => queries
      .where((filters) => filters.first.extensions['include_summaries'] == true)
      .length;

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final filter = filters.first;
    if (filter.extensions['include_summaries'] != true) {
      return super.queryRelay(filters, timeout: timeout);
    }
    queries.add(filters);
    NostrEvent row(String id, int kind, List<List<String>> tags, String c) =>
        NostrEvent(
          id: id,
          pubkey: author,
          createdAt: 50,
          kind: kind,
          tags: tags,
          content: c,
          sig: '',
        );
    return [
      row(root, EventKind.streamMessage, const [
        ['h', 'mobile'],
      ], 'Opener'),
      row(
        'summary',
        EventKind.channelThreadSummary,
        const [
          ['e', root],
        ],
        '{"reply_count":$replyCount,"descendant_count":$replyCount,'
            '"last_reply_at":100,"participants":[]}',
      ),
      row('bounds', EventKind.channelWindowBounds, [
        ['d', 'mobile:50:${filter.extensions['before_id']}'],
      ], '{"has_more":false,"next_cursor":null}'),
    ];
  }
}

FeedItem _loopReply(int i, {String thread = root}) => FeedItem(
  id: 'loop-reply-$i',
  kind: 9,
  pubkey: i == 2 ? 'other' : author,
  content: i >= 4 ? 'A\nB\nC\nD\nE' : 'Loop reply $i',
  createdAt: 100 + i,
  channelId: 'mobile',
  channelName: 'mobile',
  tags: [
    ['h', 'mobile'],
    ['e', thread, '', 'reply'],
  ],
  category: 'activity',
);

Future<void> _openThreadReplies(WidgetTester tester) async {
  final chip = find.textContaining('thread repl');
  if (chip.evaluate().isEmpty) return;
  await tester.tap(chip.first);
  await tester.pumpAndSettle();
}

void _threadLoopTests() {
  testWidgets(
    'expanded thread messages survive the reply link and a move to first place',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(500, 2000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final rows = [
        _loopReply(9, thread: nestedParentId),
        for (var i = 0; i < 3; i++) _loopReply(i),
      ];
      final live = ValueNotifier(buildInboxItems(rows));
      addTearDown(live.dispose);
      await _openHome(
        tester,
        viewer: 'observer',
        relay: _SummaryRelay(3),
        openerBody: 'One\ntwo\nthree\nfour\nfive',
        inbox: const [],
        liveInbox: live,
        // Leave only the two threads so a reorder crosses the first-card boundary.
        reads: () => _Reads(
          initial: const ReadStateState(
            isReady: true,
            pubkey: 'observer',
            contexts: {'Walkthrough prep': 100},
            version: 0,
          ),
        ),
      );
      await _openThreadReplies(tester);
      final other = find.byKey(
        const ValueKey(('unread-reply', 'loop-reply-9')),
      );
      final thread = find.ancestor(
        of: find.text('Loop reply 2'),
        matching: find.byType(Card),
      );
      Finder inThread(String label) =>
          find.descendant(of: thread, matching: find.text(label));
      expect(find.byType(Card), findsNWidgets(2));
      expect(inThread('See all replies'), findsNothing);
      await tester.tap(inThread('See more'));
      await tester.pumpAndSettle();
      expect(inThread('Show less'), findsOneWidget);

      live.value = buildInboxItems([...rows, _loopReply(4)]);
      await tester.pumpAndSettle();
      expect(inThread('See all replies'), findsOneWidget);
      expect(inThread('Show less'), findsOneWidget);
      expect(
        tester.getTopLeft(other).dy,
        lessThan(tester.getTopLeft(thread).dy),
      );
      await tester.tap(inThread('See more'));
      await tester.pumpAndSettle();
      expect(inThread('Show less'), findsNWidgets(2));

      live.value = buildInboxItems([...rows, _loopReply(4), _loopReply(10)]);
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(thread).dy,
        lessThan(tester.getTopLeft(other).dy),
      );
      expect(inThread('Show less'), findsNWidgets(2));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey(('unread-reply', 'loop-reply-10'))),
          matching: find.text('See more'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('a card that already omits unread replies skips the summary', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final relay = _SummaryRelay(9);
    final live = ValueNotifier(
      buildInboxItems([for (var i = 0; i < 5; i++) _loopReply(i)]),
    );
    addTearDown(live.dispose);
    await _openHome(
      tester,
      viewer: 'observer',
      relay: relay,
      inbox: const [],
      liveInbox: live,
    );
    await _openThreadReplies(tester);
    expect(find.text('See all replies'), findsOneWidget);
    Finder reply(int i) =>
        find.byKey(ValueKey(('unread-reply', 'loop-reply-$i')));
    Finder control(int i, String label) =>
        find.descendant(of: reply(i), matching: find.text(label));
    void expectFits(Finder label) {
      final box = tester.renderObject<RenderBox>(label);
      expect(
        box.size.width,
        greaterThanOrEqualTo(box.getMaxIntrinsicWidth(double.infinity)),
      );
      expect(
        box.size.height,
        greaterThanOrEqualTo(box.getMaxIntrinsicHeight(box.size.width)),
      );
    }

    final more = control(4, 'See more');
    final less = control(4, 'Show less');
    expectFits(more);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expectFits(less);

    // The first sender drops out. The expanded reply joins the first run.
    live.value = buildInboxItems([for (var i = 0; i < 6; i++) _loopReply(i)]);
    await tester.pumpAndSettle();
    expect(less, findsOneWidget);
    expect(control(5, 'See more'), findsOneWidget);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expectFits(less);
    expectFits(control(5, 'See more'));
    expect(find.text('See all replies'), findsOneWidget);
    expect(relay.summaryQueries, 0);
    final loop = find.ancestor(
      of: find.text('See all replies'),
      matching: find.byWidgetPredicate(
        (w) =>
            w is CustomPaint &&
            w.painter.runtimeType.toString() == '_ThreadLoopPainter',
      ),
    );
    final avatars = find.descendant(
      of: loop,
      matching: find.byType(AvatarImage),
    );
    expect(avatars, findsNWidgets(2));
    expect(
      find.descendant(of: loop, matching: find.byType(MessageAuthorMeta)),
      findsNWidgets(2),
    );
    final last = control(5, 'See more');
    expect(
      tester.getBottomLeft(avatars.last).dy,
      greaterThan(tester.getBottomLeft(last).dy),
    );
    final canvas = TestRecordingCanvas();
    tester
        .widget<CustomPaint>(loop)
        .painter!
        .paint(canvas, tester.getSize(loop));
    final stroke = canvas.invocations
        .singleWhere((call) => call.invocation.memberName == #drawPath)
        .invocation
        .positionalArguments;
    final bottom =
        tester.getTopLeft(loop).dy +
        (stroke.first as Path).getBounds().bottom +
        (stroke.last as Paint).strokeWidth / 2;
    expect(tester.getTopLeft(avatars.last).dy - bottom, closeTo(8, 0.01));

    // Becoming the connector's first bubble must also keep the reply open.
    live.value = buildInboxItems([for (var i = 0; i < 7; i++) _loopReply(i)]);
    await tester.pumpAndSettle();
    expect(less, findsOneWidget);
    expect(control(5, 'See more'), findsOneWidget);
    expect(control(6, 'See more'), findsOneWidget);
  });
}
