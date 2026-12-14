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

FeedItem _loopReply(int i) => FeedItem(
  id: 'loop-reply-$i',
  kind: 9,
  pubkey: author,
  content: 'Loop reply $i',
  createdAt: 100 + i,
  channelId: 'mobile',
  channelName: 'mobile',
  tags: const [
    ['h', 'mobile'],
    ['e', root, '', 'reply'],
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
  testWidgets('a card that already omits unread replies skips the summary', (
    tester,
  ) async {
    final relay = _SummaryRelay(9);
    final live = ValueNotifier(
      buildInboxItems([for (var i = 0; i < 5; i++) _loopReply(i)]),
    );
    addTearDown(live.dispose);
    await _openHome(tester, relay: relay, inbox: const [], liveInbox: live);
    await _openThreadReplies(tester);
    expect(find.text('See all replies'), findsOneWidget);
    live.value = buildInboxItems([for (var i = 0; i < 6; i++) _loopReply(i)]);
    await tester.pumpAndSettle();
    expect(find.text('Loop reply 5'), findsOneWidget);
    expect(find.text('See all replies'), findsOneWidget);
    expect(relay.summaryQueries, 0);
  });
}
