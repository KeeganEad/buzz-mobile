part of 'channel_detail_page_test.dart';

void threadTitleCapsuleTests() {
  for (final dm in [false, true]) {
    testWidgets('iOS thread capsule uses live display name dm=$dm', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final channel = Channel(
        id: _testChannel.id,
        visibility: 'open',
        description: '',
        createdBy: 'self',
        createdAt: _testChannel.createdAt,
        memberCount: 2,
        isMember: true,
        name: dm ? 'DM' : 'engineering',
        channelType: dm ? 'dm' : 'stream',
        participantPubkeys: dm ? ['self', 'alice'] : [],
        participants: dm ? ['Me', 'Alice'] : [],
      );
      final channels = _FakeChannelsNotifier([channel]);
      final root = _textMsg(
        id: 'capsule-root',
        pubkey: 'alice',
        content: 'Root',
      );
      final timeline = formatTimeline([root]);
      await tester.pumpWidget(
        _buildTestable(
          messages: [root],
          channel: channel,
          channelsNotifier: channels,
          users: const {
            'alice': UserProfile(pubkey: 'alice', displayName: 'Alice'),
          },
          home: ThreadDetailPage(
            threadHead: timeline.single,
            allMessages: timeline,
            channelId: channel.id,
            currentPubkey: 'self',
            isMember: true,
            isArchived: false,
          ),
        ),
      );
      await tester.pumpAndSettle();
      Map params() =>
          tester
                  .widget<UiKitView>(
                    find.byWidgetPredicate(
                      (widget) =>
                          widget is UiKitView &&
                          widget.viewType == 'buzz/ios_navigation_bar',
                    ),
                  )
                  .creationParams!
              as Map;
      expect(params()['title'], 'Thread');
      expect(params()['subtitle'], dm ? 'Alice' : 'engineering');
      expect(params()['titleEnabled'], true);
      // VoiceOver names the conversation the title opens, not "settings".
      expect(
        params()['titleAccessibilityLabel'],
        'Thread, open ${dm ? 'Alice' : 'engineering'}',
      );
      channels.setChannels([channel.copyWith(name: 'Renamed conversation')]);
      await tester.pumpAndSettle();
      expect(params()['subtitle'], 'Renamed conversation');
      expect(params()['titleEnabled'], true);
      expect(
        params()['titleAccessibilityLabel'],
        'Thread, open Renamed conversation',
      );
      channels.setChannels([]);
      await tester.pumpAndSettle();
      // An empty subtitle keeps the shared capsule while metadata is absent,
      // and with nothing to open the title is no action.
      expect(params()['subtitle'], '');
      expect(params()['titleEnabled'], false);
      expect(params()['titleAccessibilityLabel'], isNull);
      expect(tester.takeException(), isNull);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('the Flutter thread title is a heading until its conversation '
      'loads, then a button that opens it', (tester) async {
    final channel = _testChannel;
    final channels = _FakeChannelsNotifier([]);
    final root = _textMsg(id: 'title-root', pubkey: 'alice', content: 'Root');
    final timeline = formatTimeline([root]);
    await tester.pumpWidget(
      _buildTestable(
        messages: [root],
        channel: channel,
        channelsNotifier: channels,
        home: ThreadDetailPage(
          threadHead: timeline.single,
          allMessages: timeline,
          channelId: channel.id,
          currentPubkey: 'self',
          isMember: true,
          isArchived: false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final semantics = tester.ensureSemantics();
    final title = find.byKey(const ValueKey('thread-app-bar-title'));
    final button = find.byKey(const ValueKey('thread-app-bar-title-button'));

    void expectHeading() {
      expect(button, findsNothing);
      final data = tester.getSemantics(title).getSemanticsData();
      expect(data.label, 'Thread');
      expect(data.hint, isEmpty);
      expect(data.flagsCollection.isButton, isFalse);
      expect(data.hasAction(ui.SemanticsAction.tap), isFalse);
    }

    expectHeading();
    await tester.tap(title, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byType(ChannelDetailPage), findsNothing);

    channels.setChannels([channel]);
    await tester.pumpAndSettle();
    final data = tester.getSemantics(button).getSemanticsData();
    expect(data.label, 'Thread, open ${channel.name}');
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.hasAction(ui.SemanticsAction.tap), isTrue);

    channels.setChannels([]);
    await tester.pumpAndSettle();
    expectHeading();
    semantics.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
