part of 'forum_widgets_test.dart';

class _ReplySession extends _CountingForumSession {
  _ReplySession(this.nsec, this.events) : super(null);
  final String nsec;
  final List<NostrEvent> events;
  List<Override> get overrides => [
    relayConfigProvider.overrideWithBuild(
      (_, _) => RelayConfig(baseUrl: 'https://relay.example', nsec: nsec),
    ),
    relaySessionProvider.overrideWith(() => this),
  ];

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    if (event.kind == EventKind.forumComment ||
        event.kind == EventKind.forumPost) {
      events.add(event);
      if (events.length == 1) throw Exception('Reply rejected');
    }
    return event;
  }
}

Future<void> _replyDraft(WidgetTester tester) async {
  final events = <NostrEvent>[];
  final nsec = nostr.Keys.generate().nsec;
  Future<void> open(String id) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _testPrefs.reload();
    await tester.pumpWidget(
      _buildThreadPage(
        session: _ReplySession(nsec, events),
        postEventId: id,
        threadResponse: ForumThreadResponse(
          post: _makePost(eventId: id),
          replies: const [],
          totalReplies: 0,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  await open('post1');
  await tester.tap(find.text('Reply to this post…'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(EditableText), 'Draft reply');
  await tester.pump();
  final field = tester.widget<EditableText>(find.byType(EditableText));
  expect(field.style.fontSize, messageBodyTextStyle.fontSize);
  expect(field.style.height, messageBodyTextStyle.height);

  final scope = ProviderScope.containerOf(
    tester.element(find.byType(ForumThreadPage)),
  );
  final draft = scope.read(composeDraftsProvider).single;
  scope
      .read(composeDraftsProvider.notifier)
      .save(
        key: draft.key,
        channelId: draft.channelId,
        threadHeadId: draft.threadHeadId,
        text: draft.text,
        attachments: const [
          DraftAttachment(
            kind: DraftAttachmentKind.gif,
            name: 'Cat',
            url: 'https://example.org/cat.gif',
            preview: 'https://example.org/cat.png',
          ),
        ],
      );
  await tester.pumpAndSettle();
  await tester.tap(find.byIcon(BuzzIcons.arrowUp).hitTestable());
  await tester.pumpAndSettle();
  expect(find.text('Retry'), findsOneWidget);
  expect(events, hasLength(1));
  await open('post2');
  expect(find.text('Retry'), findsNothing);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpWidget(
    _buildPostsView(
      session: _ReplySession(nsec, events),
      postsResponse: const ForumPostsResponse(posts: []),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('New post'));
  await tester.pumpAndSettle();
  expect(find.text('Retry'), findsNothing);
  await open('post1');
  await tester.tap(find.text('Retry'));
  await tester.pumpAndSettle();
  expect(events, hasLength(2));
  expect(events.last.kind, EventKind.forumComment);
  expect(events.last.tags, contains(equals(['e', 'post1', '', 'reply'])));
  expect(events.last.content, contains('Draft reply'));
  expect(events.last.content, contains('cat.gif'));
  expect(find.text('Retry'), findsNothing);
  await tester.pumpWidget(const SizedBox.shrink());
  // Let the fake session's pending channel-list subscriptions expire.
  await tester.pump(const Duration(milliseconds: 500));
}
