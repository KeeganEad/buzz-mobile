part of '../channel_detail_page_test.dart';

/// The routes on the navigators it observes, oldest first.
class _RouteStack extends NavigatorObserver {
  final routes = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      routes.add(route);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      routes.remove(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      routes.remove(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final at = routes.indexOf(oldRoute!);
    routes[at] = newRoute!;
  }
}

void _conversationPathTests() {
  group('One path into conversations', () {
    final root = _textMsg(
      id: threadIdRoot,
      pubkey: 'alice',
      content: 'Thread root',
      createdAt: 1000,
    );
    final users = {
      'alice': const UserProfile(pubkey: 'alice', displayName: 'Alice'),
    };
    final threadTimeline = formatTimeline([root]);
    ThreadDetailPage thread() => ThreadDetailPage(
      threadHead: threadTimeline.single,
      allMessages: threadTimeline,
      channelId: _channelId,
      currentPubkey: 'self',
      isMember: true,
      isArchived: false,
    );
    final title = find.byKey(const ValueKey('thread-app-bar-title-button'));

    testWidgets('the thread title returns to the channel under it', (
      tester,
    ) async {
      final stack = _RouteStack();
      await tester.pumpWidget(
        _buildTestable(
          messages: [root],
          threadReplies: const {threadIdRoot: []},
          users: users,
          navigatorObservers: [stack],
        ),
      );
      await tester.pumpAndSettle();
      final channel = tester.element(find.byType(ChannelDetailPage));
      unawaited(pushThreadPage(channel, thread()));
      await tester.pumpAndSettle();
      expect(stack.routes, hasLength(2));

      await tester.tap(title);
      await tester.pumpAndSettle();

      expect(stack.routes, hasLength(1));
      expect(find.byType(ThreadDetailPage), findsNothing);
      expect(tester.element(find.byType(ChannelDetailPage)), same(channel));
    });

    testWidgets("a non-member's thread title returns to the channel it "
        'opened over', (tester) async {
      final stack = _RouteStack();
      final open = _testChannel.copyWith(isMember: false);
      await tester.pumpWidget(
        _buildTestable(
          messages: [root],
          threadReplies: const {threadIdRoot: []},
          users: users,
          channel: open,
          initialThreadRootId: threadIdRoot,
          navigatorObservers: [stack],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ThreadDetailPage), findsOneWidget);
      expect(stack.routes, hasLength(2));
      final channel = tester.element(
        find.byType(ChannelDetailPage, skipOffstage: false),
      );

      await tester.tap(title);
      await tester.pumpAndSettle();

      expect(stack.routes, hasLength(1));
      expect(find.byType(ThreadDetailPage), findsNothing);
      expect(tester.element(find.byType(ChannelDetailPage)), same(channel));
    });

    testWidgets('an in-place DM thread title opens at the newest messages', (
      tester,
    ) async {
      final dm = Channel(
        id: _channelId,
        name: 'DM',
        channelType: 'dm',
        visibility: 'private',
        description: 'Direct message',
        createdBy: 'alice',
        createdAt: DateTime(2025),
        memberCount: 2,
        participants: const ['Self', 'Alice'],
        participantPubkeys: const ['self', 'alice'],
        isMember: true,
      );
      await tester.pumpWidget(
        _buildTestable(
          channel: dm,
          messages: [
            root,
            for (var i = 1; i <= 44; i++)
              _textMsg(
                id: 'dm$i',
                pubkey: 'alice',
                content: 'DM $i',
                createdAt: 1000 + i,
              ),
          ],
          threadReplies: const {threadIdRoot: []},
          users: users,
          initialThreadRootId: threadIdRoot,
          initialThreadRouteBehavior: InitialThreadRouteBehavior.inPlace,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(title);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChannelDetailPage>(find.byType(ChannelDetailPage).last)
            .initialMessageId,
        isNull,
      );
      expect(find.text('DM 44').hitTestable(), findsOneWidget);
    });

    testWidgets('a thread shown in place opens its channel over itself at '
        'the root, and Back returns to the thread', (tester) async {
      final stack = _RouteStack();
      await tester.pumpWidget(
        _buildTestable(
          messages: [root],
          threadReplies: const {threadIdRoot: []},
          users: users,
          initialThreadRootId: threadIdRoot,
          initialThreadRouteBehavior: InitialThreadRouteBehavior.inPlace,
          navigatorObservers: [stack],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ThreadDetailPage), findsOneWidget);
      expect(stack.routes, hasLength(1));

      await tester.tap(title);
      await tester.pumpAndSettle();

      expect(stack.routes, hasLength(2));
      final channel = find.byType(ChannelDetailPage).last;
      expect(
        tester.widget<ChannelDetailPage>(channel).initialMessageId,
        root.id,
      );
      final rootRow = find.byKey(ValueKey('channel-message-group-${root.id}'));
      expect(
        _landingDecoration(tester, rootRow).color!.a,
        closeTo(landingHighlightOpacity, 0.001),
      );

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(stack.routes, hasLength(1));
      expect(find.byType(ThreadDetailPage), findsOneWidget);
    });

    testWidgets('a plain open keeps the chat on top, even one opened at a '
        'message', (tester) async {
      final stack = _RouteStack();
      final message = _textMsg(
        id: 'msg1',
        pubkey: 'alice',
        content: 'Hello',
        createdAt: 1000,
      );
      await tester.pumpWidget(
        _buildTestable(
          messages: [message],
          users: users,
          initialMessageId: 'msg1',
          navigatorObservers: [stack],
        ),
      );
      await tester.pumpAndSettle();
      final page = find.byType(ChannelDetailPage);
      final shown = tester.element(page);
      // A row, a pin or Home, and an inline link from a page over it.
      await openConversation(shown, ConversationTarget(channel: _testChannel));
      await openConversation(
        shown,
        ConversationTarget(channel: _testChannel),
        usePane: false,
        routeBuilder: (builder) =>
            ConversationPageRoute<void>(builder: builder),
      );
      await tester.pumpAndSettle();

      expect(stack.routes, hasLength(1));
      expect(tester.element(page), same(shown));

      // Another message in it is its own page.
      unawaited(
        openConversation(
          shown,
          ConversationTarget(channel: _testChannel, messageId: 'msg2'),
        ),
      );
      await tester.pumpAndSettle();
      expect(stack.routes, hasLength(2));
    });

    Future<_RouteStack> pumpThreadWork(WidgetTester tester) async {
      final stack = _RouteStack();
      await tester.pumpWidget(
        _buildTestable(
          messages: [root],
          threadReplies: const {threadIdRoot: []},
          users: users,
          navigatorObservers: [stack],
          extraOverrides: [
            mediaUploadServiceProvider.overrideWithValue(
              _StagingUploadService(),
            ),
            voiceNoteRecorderFactoryProvider.overrideWithValue(
              _HeldRecorder.new,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      return stack;
    }

    final recording = find.byKey(const ValueKey('voice-note-recorder-stop'));
    for (final (work, start, held) in [
      ('a staged photo', _stagePhoto, find.byTooltip('Remove attachment')),
      ('a recording', _startRecording, recording),
    ]) {
      testWidgets('the thread title stays put while the thread holds $work', (
        tester,
      ) async {
        final stack = await pumpThreadWork(tester);
        final channel = tester.element(find.byType(ChannelDetailPage));
        unawaited(pushThreadPage(channel, thread()));
        await tester.pumpAndSettle();
        final routes = [...stack.routes];
        await start(tester);

        await tester.tap(title);
        await tester.pumpAndSettle();

        expect(stack.routes, routes);
        expect(held, findsOneWidget);
      });
    }

    // A nested thread's link and a photo's Reply, from the viewer, both open
    // a thread over the thread.
    Future<void> tapNested(WidgetTester tester) => tester.tap(
      find.byKey(const ValueKey('nested-thread-summary-$threadIdParent')),
    );
    Future<void> replyToMedia(WidgetTester tester) async => tester
        .widgetList<MessageContent>(
          find.descendant(
            of: find.byType(ThreadDetailPage),
            matching: find.byType(MessageContent),
          ),
        )
        .firstWhere((content) => content.onMediaReply != null)
        .onMediaReply!();
    for (final (opening, open) in [
      ('a nested thread', tapNested),
      ('a media reply', replyToMedia),
    ]) {
      testWidgets('$opening stays shut rather than cover a recording', (
        tester,
      ) async {
        final parent = _textMsg(
          id: threadIdParent,
          pubkey: 'alice',
          content: 'Parent',
          createdAt: 1001,
          extraTags: [
            ['e', threadIdRoot, '', 'reply'],
          ],
        );
        final child = _textMsg(
          id: 'nested-child',
          pubkey: 'alice',
          content: 'Child',
          createdAt: 1002,
          extraTags: [
            ['e', threadIdRoot, '', 'root'],
            ['e', threadIdParent, '', 'reply'],
          ],
        );
        final stack = _RouteStack();
        await tester.pumpWidget(
          _buildTestable(
            messages: [root, parent, child],
            threadReplies: {
              threadIdRoot: [parent, child],
            },
            users: users,
            navigatorObservers: [stack],
            extraOverrides: [
              voiceNoteRecorderFactoryProvider.overrideWithValue(
                _HeldRecorder.new,
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        final timeline = formatTimeline([root, parent, child]);
        unawaited(
          pushThreadPage(
            tester.element(find.byType(ChannelDetailPage)),
            ThreadDetailPage(
              threadHead: timeline.firstWhere((m) => m.id == threadIdRoot),
              allMessages: timeline,
              channelId: _channelId,
              currentPubkey: 'self',
              isMember: true,
              isArchived: false,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('nested-thread-summary-$threadIdParent')),
          findsOneWidget,
        );
        await _startRecording(tester);
        final routes = [...stack.routes];

        await open(tester);
        await tester.pumpAndSettle();

        expect(stack.routes, routes);
        expect(find.text('Finish or discard your voice note first'), findsOne);
        expect(recording, findsOneWidget);
      });
    }

    testWidgets('the thread title stays put rather than cover a recording', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(590, 800);
      addTearDown(tester.view.reset);
      final stack = await pumpThreadWork(tester);
      // A thread not over its channel opens the channel over itself.
      unawaited(
        Navigator.of(
          tester.element(find.byType(ChannelDetailPage)),
        ).push(MaterialPageRoute<void>(builder: (_) => thread())),
      );
      await tester.pumpAndSettle();
      final routes = [...stack.routes];
      await _startRecording(tester);
      final recorder = tester.element(recording);
      for (final width in [610.0, 590.0]) {
        tester.view.physicalSize = Size(width, 800);
        await tester.pumpAndSettle();
        expect(recording, findsOneWidget);
        expect(tester.element(recording), same(recorder));
      }

      await tester.tap(title);
      await tester.pumpAndSettle();

      expect(stack.routes, routes);
      expect(recording, findsOneWidget);
    });

    // A Messages unread row with one thread target: the pane highlights the
    // channel, and a member's thread is the page itself.
    final threadRow = ConversationTarget(
      channel: _testChannel,
      threadRootId: threadIdRoot,
    );
    Future<ConversationPaneController> pumpPane(
      WidgetTester tester, {
      required Size size,
      _FakeMessagesNotifier? messages,
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      final pane = ConversationPaneController();
      addTearDown(pane.dispose);
      await tester.pumpWidget(
        _buildTestable(
          messages: [root],
          messagesNotifier: messages,
          threadReplies: const {threadIdRoot: []},
          users: users,
          home: AdaptiveConversationPane(
            controller: pane,
            list: Builder(
              builder: (context) => Column(
                children: [
                  for (final (label, target, selection, pin) in [
                    (
                      'Home card',
                      ConversationTarget(
                        channel: _testChannel,
                        messageId: threadIdRoot,
                      ),
                      threadIdRoot,
                      false,
                    ),
                    ('Thread row', threadRow, _testChannel.id, false),
                    (
                      'Row',
                      ConversationTarget(channel: _testChannel),
                      null,
                      false,
                    ),
                    (
                      'Pin',
                      ConversationTarget(channel: _testChannel),
                      null,
                      true,
                    ),
                  ])
                    TextButton(
                      onPressed: () => openConversation(
                        context,
                        target,
                        selectionId: selection,
                        returnToChat: pin,
                      ),
                      child: Text(label),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      return pane;
    }

    testWidgets('a thread shown in place has no Back in a split view, keeps '
        'a phone Back, and gives its channel up', (tester) async {
      final messages = _FakeMessagesNotifier([root]);
      final pane = await pumpPane(
        tester,
        size: const Size(1024, 768),
        messages: messages,
      );
      await tester.tap(find.text('Thread row'));
      await tester.pumpAndSettle();
      expect(find.byType(ThreadDetailPage), findsOneWidget);
      // Back would only empty the pane.
      expect(find.byTooltip('Back'), findsNothing);

      // The channel behind it stops formatting its timeline.
      var rebuilds = 0;
      debugOnBuildMainTimelineEntries = () => rebuilds++;
      addTearDown(() => debugOnBuildMainTimelineEntries = null);
      messages.setMessages([
        root,
        _textMsg(
          id: 'later',
          pubkey: 'alice',
          content: 'Later',
          createdAt: 2000,
        ),
      ]);
      await tester.pumpAndSettle();
      expect(rebuilds, 0);
      expect(pane.selectedId, _testChannel.id);

      // A row or a pin brings the channel back in its place.
      for (final tap in ['Row', 'Pin']) {
        await tester.tap(find.text(tap));
        await tester.pumpAndSettle();
        expect(find.byType(ThreadDetailPage), findsNothing, reason: tap);
        expect(find.byType(ChannelDetailPage), findsOneWidget, reason: tap);
        expect(pane.selectedId, _testChannel.id, reason: tap);
        await tester.tap(find.text('Thread row'));
        await tester.pumpAndSettle();
        expect(find.byType(ThreadDetailPage), findsOneWidget);
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await pumpPane(tester, size: const Size(400, 800));
      await tester.tap(find.text('Thread row'));
      await tester.pumpAndSettle();
      expect(find.byType(ThreadDetailPage), findsOneWidget);
      expect(find.byTooltip('Back'), findsOneWidget);
    });

    testWidgets('a plain open of a chat selected by a message selects it '
        'by the channel, on the same page', (tester) async {
      final pane = await pumpPane(tester, size: const Size(1024, 768));
      await tester.tap(find.text('Home card'));
      await tester.pumpAndSettle();
      final chat = tester.element(find.byType(ChannelDetailPage));
      expect(pane.selectedId, threadIdRoot);

      await tester.tap(find.text('Row'));
      await tester.pumpAndSettle();

      expect(pane.selectedId, _testChannel.id);
      expect(tester.element(find.byType(ChannelDetailPage)), same(chat));
    });

    testWidgets('in a pane, a row or pin keeps a selected chat holding '
        'staged work', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1024, 768);
      addTearDown(tester.view.reset);
      final pane = ConversationPaneController();
      addTearDown(pane.dispose);
      final uploads = _StagingUploadService();
      final message = _textMsg(
        id: 'msg1',
        pubkey: 'alice',
        content: 'Hello',
        createdAt: 1000,
      );
      await tester.pumpWidget(
        _buildTestable(
          messages: [message],
          users: users,
          extraOverrides: [
            mediaUploadServiceProvider.overrideWithValue(uploads),
          ],
          home: AdaptiveConversationPane(
            controller: pane,
            list: Builder(
              builder: (context) => Column(
                children: [
                  for (final (label, target, selection, pin) in [
                    // The Messages list highlights an Unread row by channel.
                    (
                      'Unread row',
                      ConversationTarget(
                        channel: _testChannel,
                        messageId: 'msg1',
                      ),
                      _testChannel.id,
                      false,
                    ),
                    (
                      'Row',
                      ConversationTarget(channel: _testChannel),
                      null,
                      false,
                    ),
                    (
                      'Pin',
                      ConversationTarget(channel: _testChannel),
                      null,
                      true,
                    ),
                  ])
                    TextButton(
                      onPressed: () => openConversation(
                        context,
                        target,
                        selectionId: selection,
                        returnToChat: pin,
                      ),
                      child: Text(label),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Unread row'));
      await tester.pumpAndSettle();
      final chat = tester.element(find.byType(ChannelDetailPage));
      final chatRoute = ModalRoute.of(chat)!;
      final pages = find.byType(ChannelDetailPage, skipOffstage: false);
      await _stagePhoto(tester);

      for (final tap in ['Row', 'Pin', 'Row']) {
        await tester.tap(find.text(tap));
        await tester.pumpAndSettle();
        expect(tester.element(find.byType(ChannelDetailPage)), same(chat));
        expect(chatRoute.isCurrent, isTrue, reason: tap);
        expect(pages, findsOneWidget, reason: tap);
        expect(find.byTooltip('Remove attachment'), findsOneWidget);
      }
    });
  });
}

/// Picks one photo and uploads it, so the composer holds a staged
/// attachment until it is sent or removed.
class _StagingUploadService extends MediaUploadService {
  _StagingUploadService()
    : super(
        baseUrl: 'https://relay.example',
        nsec: null,
        pickGalleryImage: () async => null,
        pickGalleryVideo: () async => null,
      );

  @override
  Future<List<XFile>> pickGalleryImages() async => [
    XFile.fromData(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      ),
      name: 'photo.png',
      mimeType: 'image/png',
    ),
  ];

  @override
  Future<BlobDescriptor> uploadImage(
    XFile image, {
    ValueChanged<double>? onProgress,
    UploadCancellationToken? cancellationToken,
    MediaUploadUsage? usage,
  }) async => const BlobDescriptor(
    url: 'https://relay.example/photo.png',
    sha256: 'photo',
    size: 10,
    type: 'image/png',
    uploaded: 1,
  );
}

/// A recorder that keeps recording until stopped.
class _HeldRecorder implements VoiceNoteRecorder {
  final _levels = StreamController<double>.broadcast(sync: true);

  @override
  Stream<double> get levels => _levels.stream;

  @override
  Future<void> start() async => _levels.add(0.5);

  @override
  Future<VoiceNoteRecording> stop() async => VoiceNoteRecording(
    file: XFile('/tmp/held-voice-note.m4a', mimeType: 'audio/mp4'),
    duration: const Duration(seconds: 1),
    waveform: const [0.5],
  );

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() => _levels.close();
}

Future<void> _startRecording(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Add attachment').last);
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(const ValueKey('attachment-menu-item-voice note')),
  );
  await tester.pumpAndSettle();
  expect(
    find.byKey(const ValueKey('voice-note-recorder-stop')),
    findsOneWidget,
  );
}

Future<void> _stagePhoto(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Add attachment').last);
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('attachment-menu-item-photos')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.tap(find.text('All photos'));
  await tester.pumpAndSettle();
  expect(find.byTooltip('Remove attachment'), findsOneWidget);
}
