part of 'channel_detail_page_test.dart';

void threadTitleCapsuleTests() {
  testWidgets(
    'Fold cover switches between passport pills and tall Pixel titles',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 640);
      addTearDown(tester.view.reset);
      final root = _textMsg(id: 'cover-root', pubkey: 'alice', content: 'Root');
      final timeline = formatTimeline([root]);
      await tester.pumpWidget(
        AndroidFoldable(
          child: _buildTestable(
            messages: [root],
            home: ThreadDetailPage(
              threadHead: timeline.single,
              allMessages: timeline,
              channelId: _testChannel.id,
              currentPubkey: 'self',
              isMember: true,
              isArchived: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      void expectInline(String key) {
        final title = tester.getRect(find.byKey(ValueKey(key)));
        final avatar = tester.getRect(find.byType(DmHeaderPortrait).first);
        expect(avatar.right, lessThan(title.left));
        expect(avatar.top, lessThan(title.center.dy));
        expect(avatar.bottom, greaterThan(title.center.dy));
      }

      Future<void> checkCover(String key) async {
        expectInline(key);
        tester.view.physicalSize = const Size(400, 866);
        await tester.pumpAndSettle();
        final portrait = tester.getRect(find.byType(DmHeaderPortrait).first);
        final title = tester.getRect(find.byKey(ValueKey(key)));
        expect(portrait.bottom, lessThanOrEqualTo(title.top + 0.01));
        expect(portrait.center.dx, closeTo(title.center.dx, 1));
        tester.view.physicalSize = const Size(400, 640);
        await tester.pumpAndSettle();
        expectInline(key);
      }

      await checkCover('thread-app-bar-title');
      await tester.tap(find.byType(DmHeaderPortrait).first);
      await tester.pumpAndSettle();
      await checkCover('channel-header-name');
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expectInline('thread-app-bar-title');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('Fold title lifts only for a single animated chat avatar', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(852, 883);
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const poster = 'https://relay.example/media/poster.png';
    const animated =
        '$poster#buzz-anim=https%3A%2F%2Frelay.example%2Fmedia%2Favatar.png';
    final client = http_testing.MockClient(
      (_) async => http.Response.bytes(_transparentPng, 200),
    );
    addTearDown(client.close);
    for (final (personalChat, url, lift) in [
      (true, poster, 0.0),
      (false, animated, 0.0),
      (true, animated, 6.0),
    ]) {
      await tester.pumpWidget(
        ConversationRailBackScope(
          enabled: true,
          child: ConversationPaneScope(
            controller: pane,
            child: _buildTestable(
              personalChat: personalChat,
              messages: const [],
              members: [
                ChannelMember(
                  pubkey: 'alice',
                  role: 'bot',
                  joinedAt: DateTime(2025),
                ),
              ],
              users: {
                'alice': UserProfile(
                  pubkey: 'alice',
                  displayName: 'Alice',
                  avatarUrl: url,
                ),
              },
              knownAgentPubkeys: const {'alice'},
              mediaClient: client,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final portrait = find.byKey(const ValueKey('dm-header-avatar'));
      final title = find.byKey(const ValueKey('channel-header-text-stack'));
      final name = find.byKey(const ValueKey('channel-header-name'));
      expect(
        tester.getBottomLeft(portrait).dy - tester.getTopLeft(title).dy,
        closeTo(lift, 0.01),
      );
      expect(
        FrostedScaffold.visibleHeaderHeightOf(
              tester.element(find.byKey(const ValueKey('conversation-sheet'))),
            ) -
            tester.getBottomLeft(title).dy,
        closeTo(12 + lift, 0.01),
      );
      expect(
        tester.getCenter(name).dx,
        closeTo(tester.getCenter(portrait).dx, 0.01),
      );
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('Fold group centers name and chevron at the sheet midpoint', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    for (final count in [2, 3, 4]) {
      final label = count == 3 ? 'Very long conversation name ' * 5 : 'Team';
      await tester.pumpWidget(
        ConversationRailBackScope(
          enabled: true,
          child: _buildTestable(
            messages: const [],
            channel: _testChannel.copyWith(name: label),
            textScaler: TextScaler.linear(count == 3 ? 2 : 1),
            members: [
              for (var i = 0; i < count; i++)
                ChannelMember(
                  pubkey: 'user-$i',
                  role: 'member',
                  joinedAt: DateTime(2025),
                ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final name = find.byKey(const ValueKey('channel-header-name'));
      final avatar = find.byKey(const ValueKey('dm-header-avatar'));
      expect(
        find.descendant(of: avatar, matching: find.byType(DmHeaderPortrait)),
        findsNWidgets(count),
      );
      final center = tester
          .getCenter(find.byKey(const ValueKey('conversation-sheet')))
          .dx;
      final row = tester
          .getRect(name)
          .expandToInclude(tester.getRect(find.byIcon(BuzzIcons.chevronDown)));
      expect(row.center.dx, closeTo(center, 0.01));
      expect(tester.getCenter(avatar).dx, closeTo(center, 0.01));
      expect(tester.widget<Text>(name).overflow, TextOverflow.ellipsis);
      expect(tester.widget<Text>(name).maxLines, 1);
      expect(find.bySemanticsLabel(label), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    }
  });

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

  testWidgets('opening a thread parent hands Back to the fold rail', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 52);
    addTearDown(tester.view.reset);
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    final root = _textMsg(id: 'rail-root', pubkey: 'alice', content: 'Root');
    final timeline = formatTimeline([root]);
    await tester.pumpWidget(
      ConversationRailBackScope(
        enabled: true,
        child: ConversationPaneScope(
          controller: pane,
          child: _buildTestable(
            messages: [root],
            home: ThreadDetailPage(
              threadHead: timeline.single,
              allMessages: timeline,
              channelId: _testChannel.id,
              currentPubkey: 'self',
              isMember: true,
              isArchived: false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    void expectStacked(String key) {
      final title = tester.getRect(find.byKey(ValueKey(key)));
      final portrait = tester.getRect(find.byType(DmHeaderPortrait).first);
      expect(
        title.center.dx,
        closeTo(tester.getCenter(find.byType(Scaffold).last).dx, 1),
      );
      expect(portrait.center.dx, closeTo(title.center.dx, 1));
      expect(portrait.center.dy, lessThan(title.top));
      expect(portrait.top, closeTo(8, 1));
      expect(
        tester.widget<Text>(find.byKey(ValueKey(key))).style?.fontSize,
        14,
      );
      final header = tester.getRect(
        find.byKey(
          ValueKey(
            key == 'thread-app-bar-title'
                ? 'thread-app-bar-title-button'
                : 'channel-header-settings-trigger',
          ),
        ),
      );
      final thread = key == 'thread-app-bar-title';
      expect(header.height, thread ? 96 : 82);
      final sheet = find.byKey(const ValueKey('conversation-sheet'));
      final sheetTop = FrostedScaffold.visibleHeaderHeightOf(
        tester.element(sheet),
      );
      final last = thread
          ? tester.getRect(find.byKey(const ValueKey('thread-app-bar-channel')))
          : title;
      expect(sheetTop - last.bottom, closeTo(thread ? 8 : 12, 1));
      expect(portrait.bottom, lessThanOrEqualTo(title.top + 0.01));
      expect(header.contains(portrait.center), isTrue);
      expect(find.byIcon(BuzzIcons.chevronDown), findsOneWidget);
    }

    expectStacked('thread-app-bar-title');
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('thread-app-bar-channel')))
          .style
          ?.fontSize,
      12,
    );
    await tester.tap(find.byType(DmHeaderPortrait).first);
    await tester.pumpAndSettle();
    final parent = tester.element(find.byType(ChannelDetailPage));
    expectStacked('channel-header-name');
    expect(ModalRoute.of(parent), isA<ConversationPageRoute<void>>());
    expect(find.byTooltip('Back'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('the Flutter thread title is a heading until its conversation '
      'loads, then a button that opens it', (tester) async {
    final channel = _testChannel;
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    final channels = _FakeChannelsNotifier([]);
    final root = _textMsg(id: 'title-root', pubkey: 'alice', content: 'Root');
    final timeline = formatTimeline([root]);
    await tester.pumpWidget(
      _buildTestable(
        messages: [root],
        channel: channel,
        channelsNotifier: channels,
        home: ConversationPaneScope(
          controller: pane,
          child: ThreadDetailPage(
            threadHead: timeline.single,
            allMessages: timeline,
            channelId: channel.id,
            currentPubkey: 'self',
            isMember: true,
            isArchived: false,
          ),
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
    expect(
      find.descendant(of: button, matching: find.byType(DmHeaderPortrait)),
      findsOneWidget,
    );
    expect(tester.getSize(button).width, lessThan(240));
    final subtitle = find.byKey(const ValueKey('thread-app-bar-channel'));
    expect(tester.getTopLeft(title).dx, tester.getTopLeft(subtitle).dx);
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
