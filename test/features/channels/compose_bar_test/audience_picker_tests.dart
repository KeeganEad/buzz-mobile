part of '../compose_bar_test.dart';

void audiencePickerTests() {
  testWidgets(
    'Solo legacy Retry uses tagged recipients alone or the saved agent',
    (tester) async {
      final bo = 'b' * 64;
      final ada = 'a' * 64;
      final audience = ValueNotifier<ComposerAudience?>(
        ComposerAudience(
          agents: [
            ComposerAudienceAgent(pubkey: bo, label: 'Bo'),
            ComposerAudienceAgent(pubkey: ada, label: 'Ada'),
          ],
          toolbar: [ada],
          onToolbarChanged: (_) {},
        ),
      );
      addTearDown(audience.dispose);
      final sent = <List<String>>[];
      final implicit = <List<String>>[];
      await tester.pumpWidget(
        _buildComposeBar(
          audience: audience,
          channels: [_makeCurrentChannel()],
          members: [
            ChannelMember(
              pubkey: bo,
              displayName: 'Bo',
              role: 'bot',
              joinedAt: DateTime(2026),
            ),
          ],
          uploadService: _testUploadService(nostr.Keys.generate().nsec),
          onSend: (_, keys, {mediaTags = const []}) async {
            sent.add(keys);
            implicit.add(ComposerSendOrigin.implicitAgents!);
          },
        ),
      );
      await tester.pumpAndSettle();
      final store = ProviderScope.containerOf(
        tester.element(find.byType(ComposeBar)),
      ).read(composeDraftsProvider.notifier);
      for (final tagged in [true, false]) {
        store.save(
          key: 'channel-1',
          channelId: 'channel-1',
          text: tagged ? 'ask @Bo hi' : 'dev@example.org meet @ 5pm @',
          mentions: [
            if (tagged) ComposeDraftMention(start: 4, end: 7, pubkey: bo),
          ],
          attachments: const [
            DraftAttachment(
              kind: DraftAttachmentKind.gif,
              name: 'GIF',
              url: 'https://example.org/g.gif',
              preview: 'https://example.org/p.gif',
            ),
          ],
        );
        expect(store.draftFor('channel-1')!.soloToolbar, isNull);
        final finish = store.beginUpload('channel-1', soloDestination: ada)!;
        await finish(false);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(sent, hasLength(tagged ? 1 : 2));
        expect(sent.last, [tagged ? bo : ada]);
        expect(implicit.last, [if (!tagged) ada]);
      }
      for (final text in [
        'see [@Bob]\n\n[@bob]: https://example.org/bob',
        'ask @(QA) Bo about this',
        'ask @Carol hi',
        'see `ask @D`Angelo today',
        'see `ask @D`Angelo again',
        'see [@Bo](x)',
        'see ask x@Design @Ops today',
        'see ask @Design @Ops today',
        'plain after switch',
      ]) {
        if (!text.contains('@')) {
          audience.value = ComposerAudience(
            agents: audience.value!.agents,
            toolbar: [bo],
            onToolbarChanged: (_) {},
          );
        }
        store.save(
          key: 'channel-1',
          channelId: 'channel-1',
          text: text,
          mentions: [
            if (text.contains('Design'))
              ComposeDraftMention(
                start: text.indexOf('@Design'),
                end: text.indexOf(' today'),
                pubkey: bo,
              ),
            if (text.endsWith('Angelo again'))
              ComposeDraftMention(start: 9, end: 11, pubkey: 'd' * 64),
          ],
          attachments: const [
            DraftAttachment(
              kind: DraftAttachmentKind.gif,
              name: 'GIF',
              url: 'https://example.org/g.gif',
              preview: 'https://example.org/p.gif',
            ),
          ],
        );
        await store.beginUpload('channel-1', soloDestination: ada)!(false);
        await tester.pumpAndSettle();
        final retry = find.byWidgetPredicate(
          (widget) =>
              widget is Text && widget.semanticsLabel == 'Retry $text · GIF',
        );
        await tester.ensureVisible(retry);
        await tester.pumpAndSettle();
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(
          sent,
          hasLength(
            text == 'plain after switch' || text.startsWith('see ask @Design')
                ? 3
                : 2,
          ),
          reason: text,
        );
        if (text.startsWith('see ask @Design')) expect(sent.last, [bo]);
        expect(find.text('Retry'), findsWidgets);
      }
    },
  );

  testWidgets('Solo photo Retry stops if a typed recipient left', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('solo-retry-');
    addTearDown(() => root.deleteSync(recursive: true));
    final source = File('${root.path}/photo.png')..writeAsBytesSync(_pngBytes);
    final audience = ValueNotifier<ComposerAudience?>(
      ComposerAudience(
        agents: const [
          ComposerAudienceAgent(pubkey: 'a', label: 'Ada'),
          ComposerAudienceAgent(pubkey: 'b', label: 'Bo'),
        ],
        toolbar: const ['a', 'b'],
        onToolbarChanged: (_) {},
      ),
    );
    addTearDown(audience.dispose);
    final members = [
      ChannelMember(
        pubkey: 'c' * 64,
        displayName: 'Carol',
        role: 'member',
        joinedAt: DateTime(2025),
      ),
    ];
    var uploads = 0;
    final service = MediaUploadService(
      baseUrl: 'https://relay.example',
      nsec: nostr.Keys.generate().nsec,
      pickGalleryImage: () async => XFile(source.path),
      pickGalleryVideo: () async => null,
      httpClient: http_testing.MockClient((_) async {
        uploads++;
        return http.Response('rejected', 400);
      }),
    );
    await tester.pumpWidget(
      _buildComposeBar(
        overrides: [
          draftFilesProvider.overrideWithValue(
            _ControlledDraftFiles(() async => root),
          ),
        ],
        audience: audience,
        channels: [_makeCurrentChannel()],
        loadMembers: () async => List.of(members),
        uploadService: service,
        onSend: (_, _, {mediaTags = const []}) async => fail('Unexpected send'),
      ),
    );
    await _expandComposer(tester);
    await _openSystemPhotoPicker(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ComposeBar)),
    );
    final drafts = container.read(composeDraftsProvider.notifier);
    await _pumpUntilUpload(
      tester,
      () => drafts.draftFor('channel-1')?.attachments.firstOrNull?.leaf != null,
    );
    await tester.pumpAndSettle();
    await _expandComposer(tester);
    await tester.enterText(find.byType(TextField), '@Carol Hello');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Send'));
    await _pumpUntilUpload(
      tester,
      () => find.text('Retry').evaluate().isNotEmpty,
    );
    expect(uploads, 1);
    expect(
      container.read(composeDraftsProvider).single.soloDestination,
      contains('c' * 64),
    );
    expect(container.read(composeDraftsProvider).single.soloToolbar, [
      'a',
      'b',
    ]);
    audience.value = ComposerAudience(
      agents: audience.value!.agents,
      toolbar: const ['b'],
      onToolbarChanged: (_) {},
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await _pumpUntilUpload(
      tester,
      () => uploads == 2 && find.text('Retry').evaluate().isNotEmpty,
    );
    members.clear();
    container.invalidate(channelMembersProvider('channel-1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(uploads, 2);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.textContaining('Recipients changed'), findsOneWidget);
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.pump(mentionSearchDebounce * 2);
    expect(drafts.draftFor('channel-1')!.soloToolbar, ['a', 'b']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Solo worker, picker and Send agree on case-insensitive names', (
    tester,
  ) async {
    final bo = 'b' * 64;
    final ada = 'a' * 64;
    final audience = ValueNotifier<ComposerAudience?>(null);
    addTearDown(audience.dispose);
    var kept = 0;
    List<String>? reserved;
    List<String>? sent;
    void pick(List<String> keys) => audience.value = ComposerAudience(
      agents: [
        ComposerAudienceAgent(pubkey: ada, label: 'Ada'),
        ComposerAudienceAgent(pubkey: bo, label: 'Ωmega'),
      ],
      toolbar: keys,
      onToolbarChanged: pick,
      onQueueAudience: (keys, _, _, _) => reserved = keys,
    );
    pick([ada]);
    await tester.pumpWidget(
      _buildComposeBar(
        channels: [_makeCurrentChannel()],
        audience: audience,
        aboveComposer: KeepQueuedButton(onPressed: () => kept++),
        members: [
          ChannelMember(
            pubkey: ada,
            displayName: 'Ada',
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
          ChannelMember(
            pubkey: bo,
            displayName: 'Ωmega',
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
        ],
        uploadService: _testUploadService(nostr.Keys.generate().nsec),
        onSend: (_, keys, {mediaTags = const []}) async {
          sent = keys;
        },
      ),
    );
    await _expandComposer(tester);
    final sample = '`@ωmega` ' * 150;
    final repeated = '@ωmega ' * 1200;
    await tester.enterText(
      find.byType(TextField),
      'ask ${repeated}now $sample',
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _pumpUntilUpload(tester, () => reserved != null);
    expect(reserved, [ada, bo]);
    final draft = tester.widget<TextField>(find.byType(TextField)).controller!;
    tester.widget<TextField>(find.byType(TextField)).focusNode!.unfocus();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('audience-row-$bo')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _pumpUntilUpload(tester, () => reserved != null);
    expect(reserved, [ada]);
    expect(draft.text, 'ask now $sample');
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();
    await _expandComposer(tester);
    await tester.enterText(
      find.byType(TextField),
      '@ωmega hi ${'word ' * 225}',
    );
    await tester.pump();
    expect(reserved, isNull);
    await tester.pump(const Duration(milliseconds: 100));
    await _pumpUntilUpload(tester, () => reserved != null);
    expect(reserved, [bo]);
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<AppMenuRow>(find.byKey(ValueKey('audience-row-$bo')))
          .selected,
      isTrue,
    );
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();
    final fenced = '~~~\n@ωmega example\n~~~\n' * 100;
    await tester.enterText(find.byType(TextField), '@ωmega hi\n$fenced');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _pumpUntilUpload(tester, () => reserved != null);
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('audience-row-$ada')));
    await _pumpUntilUpload(
      tester,
      () => tester
          .widget<TextField>(find.byType(TextField))
          .controller!
          .text
          .startsWith('@Ada '),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _pumpUntilUpload(tester, () => reserved?.contains(ada) == true);
    expect(reserved, [ada, bo]);
    await tester.pumpAndSettle();
    if (find.byKey(const ValueKey('audience-picker')).evaluate().isEmpty) {
      await tester.tap(find.byKey(const ValueKey('composer-audience')));
      await tester.pumpAndSettle();
    }
    final keep = find.widgetWithText(TextButton, 'Keep queued');
    final press = tester.widget<TextButton>(keep).onPressed!;
    await tester.tap(find.byKey(ValueKey('audience-row-$bo')));
    press();
    expect(kept, 0);
    await _pumpUntilUpload(
      tester,
      () => !tester
          .widget<TextField>(find.byType(TextField))
          .controller!
          .text
          .contains('@ωmega hi'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _pumpUntilUpload(tester, () => reserved?.length == 1);
    expect(reserved, [ada]);
    await tester.pumpAndSettle();
    tester.widget<TextButton>(keep).onPressed!();
    expect(kept, 1);
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(sent, [ada]);
  });

  testWidgets(
    'Solo picker reveals wrapped rows and leaves modified arrows to the editor',
    (tester) async {
      final selected = <String>[];
      final audience = ValueNotifier<ComposerAudience?>(
        ComposerAudience(
          agents: [
            for (var i = 0; i < 20; i++)
              ComposerAudienceAgent(
                pubkey: 'agent$i',
                label: 'Long agent name number $i with words that wrap',
              ),
          ],
          toolbar: const ['agent0'],
          onToolbarChanged: selected.addAll,
        ),
      );
      addTearDown(audience.dispose);
      await tester.pumpWidget(
        _buildComposeBar(
          audience: audience,
          textScaler: TextScaler.linear(1.5),
          uploadService: _testUploadService(nostr.Keys.generate().nsec),
          onSend: (_, _, {mediaTags = const []}) async {
            fail('unexpected submit');
          },
        ),
      );
      await _expandComposer(tester);
      await tester.enterText(find.byType(TextField), 'first line\nsecond line');
      final field = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      field.selection = const TextSelection.collapsed(offset: 1);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('composer-audience')));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(field.selection.isCollapsed, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('audience-row-agent19')).hitTestable(),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      final second = find.byKey(const ValueKey('audience-row-agent1'));
      final position = Scrollable.of(tester.element(second)).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(second, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(second.hitTestable(), findsOneWidget);
      for (var i = 2; i < 5; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      final row = find.byKey(const ValueKey('audience-row-agent4'));
      expect(row.hitTestable(), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, contains('agent4'));
    },
  );

  testWidgets('Solo resolves pasted names and replaces unavailable picks', (
    tester,
  ) async {
    final audience = ValueNotifier<ComposerAudience?>(null);
    addTearDown(audience.dispose);
    final bo = 'b' * 64;
    void pick(List<String> keys) => audience.value = ComposerAudience(
      agents: [
        const ComposerAudienceAgent(pubkey: 'a', label: 'Ada'),
        ComposerAudienceAgent(pubkey: bo, label: 'Bo'),
      ],
      toolbar: keys,
      onToolbarChanged: pick,
    );
    pick(['departed']);
    await tester.pumpWidget(
      _buildComposeBar(
        audience: audience,
        members: [
          ChannelMember(
            pubkey: bo,
            displayName: 'Bo',
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
        ],
        uploadService: _testUploadService(nostr.Keys.generate().nsec),
        onSend: (_, _, {mediaTags = const []}) async {},
      ),
    );
    await _expandComposer(tester);
    final stack = find.byKey(const ValueKey('composer-audience'));
    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    final ada = find.byKey(const ValueKey('audience-row-a'));
    final bob = find.byKey(ValueKey('audience-row-$bo'));
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    await tap(stack);
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );
    expect(await tester.sendKeyDownEvent(LogicalKeyboardKey.keyX), isFalse);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyX);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(ada, findsNothing);
    await tap(stack);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(ada, findsNothing);
    await _expandComposer(tester);
    await tap(stack);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    expect(await tester.sendKeyDownEvent(LogicalKeyboardKey.enter), isFalse);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(ada, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(audience.value!.toolbar, ['a']);
    await tap(stack);
    await tester.enterText(find.byType(TextField), 'draft');
    await tester.pumpAndSettle();
    audience.value = ComposerAudience(
      agents: const [],
      toolbar: const [],
      loading: true,
      onToolbarChanged: pick,
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      'draft edited during loading',
    );
    await tester.pumpAndSettle();
    final drafts = ProviderScope.containerOf(
      tester.element(find.byType(ComposeBar)),
    ).read(composeDraftsProvider.notifier);
    expect(drafts.draftFor('channel-1')!.soloToolbar, ['a']);
    pick(['a']);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      'hello [@Bo][ref]\n\n[ref]: https://example.org',
    );
    await tester.pumpAndSettle();
    await tap(stack);
    expect(tester.widget<AppMenuRow>(bob).selected, isFalse);
    await tap(stack);
    await tester.enterText(
      find.byType(TextField),
      'text\n~~~\n@Bo this is a longer example',
    );
    await tester.pumpAndSettle();
    await tap(stack);
    expect(tester.widget<AppMenuRow>(bob).selected, isFalse);
    await tap(stack);
    // Replacing a long paste before its preview runs cancels that revision.
    await tester.enterText(find.byType(TextField), '${'[' * 7200} @Bo hi');
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'see ~~~ @Bo hi ~~~ now');
    await tester.pump();
    await tester.pumpAndSettle();
    await tap(stack);
    expect(tester.widget<AppMenuRow>(bob).selected, isTrue);
    await tap(bob);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isNot(contains('@Bo')),
    );
    await tap(stack);
    await tester.enterText(find.byType(TextField), '@Bo hello');
    await tester.pumpAndSettle();
    await tap(stack);
    expect(tester.widget<AppMenuRow>(bob).selected, isTrue);
    expect(tester.widget<AppMenuRow>(ada).selected, isFalse);
    await tap(ada);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '@Ada @Bo hello',
    );
    await tap(bob);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '@Ada hello',
    );
  });

  testWidgets('Solo Android Back dismisses Agents on a collapsed pushed chat', (
    tester,
  ) async {
    final audience = ValueNotifier<ComposerAudience?>(
      ComposerAudience(
        agents: const [ComposerAudienceAgent(pubkey: 'a', label: 'Ada')],
        toolbar: const ['a'],
        onToolbarChanged: (_) {},
      ),
    );
    addTearDown(audience.dispose);
    await tester.pumpWidget(
      _buildComposeBar(
        audience: audience,
        wrapPage: (page) => Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(
              context,
            ).push(MaterialPageRoute<void>(builder: (_) => page)),
            child: const Text('Open chat'),
          ),
        ),
        uploadService: _testUploadService(nostr.Keys.generate().nsec),
        onSend: (_, _, {mediaTags = const []}) async {},
      ),
    );
    await tester.tap(find.text('Open chat'));
    await tester.pumpAndSettle();
    await _expandComposer(tester);
    await tester.enterText(find.byType(TextField), 'my draft');
    await tester.pumpAndSettle();
    tester.widget<TextField>(find.byType(TextField)).focusNode!.unfocus();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();
    final picker = find.byKey(const ValueKey('audience-picker'));
    expect(picker, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(picker, findsNothing);
    expect(find.text('my draft'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Open chat'), findsOneWidget);
  });

  testWidgets('Solo Send follows a refreshed preview once after two taps', (
    tester,
  ) async {
    final roster = Completer<List<ChannelMember>>();
    final member = ChannelMember(
      pubkey: 'c' * 64,
      displayName: 'Carol',
      role: 'member',
      joinedAt: DateTime(2025),
    );
    final audience = ValueNotifier<ComposerAudience?>(null);
    addTearDown(audience.dispose);
    void pick(List<String> keys) => audience.value = ComposerAudience(
      agents: const [
        ComposerAudienceAgent(pubkey: 'a', label: 'Ada'),
        ComposerAudienceAgent(pubkey: 'b', label: 'Bo'),
      ],
      toolbar: keys,
      onToolbarChanged: pick,
    );
    pick(['a']);
    final delivered = <String>[];
    final ownership = <String>[];
    await tester.pumpWidget(
      _buildComposeBar(
        audience: audience,
        channels: [_makeCurrentChannel()],
        cachedMembers: [member],
        membersFuture: roster.future,
        uploadService: _testUploadService(nostr.Keys.generate().nsec),
        onSend: (content, keys, {mediaTags = const []}) async {
          delivered.addAll(keys);
          ownership.addAll(ComposerSendOrigin.implicitAgents!);
        },
      ),
    );
    await _expandComposer(tester);
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      '@Carol hello [site](https://example.org)',
    );
    await tester.pump(const Duration(milliseconds: 40));
    await tester.tap(find.byTooltip('Send'));
    await tester.tap(find.byTooltip('Send'));
    roster.complete([member]);
    await tester.pumpAndSettle();
    expect(delivered, [member.pubkey]);
    expect(ownership, isEmpty);
  });

  testWidgets('Solo freezes recipients and ownership before a roster refresh', (
    tester,
  ) async {
    final roster = Completer<List<ChannelMember>>();
    final member = ChannelMember(
      pubkey: 'c' * 64,
      displayName: 'Carol',
      role: 'member',
      joinedAt: DateTime(2025),
    );
    final audience = ValueNotifier<ComposerAudience?>(null);
    addTearDown(audience.dispose);
    void pick(List<String> keys) => audience.value = ComposerAudience(
      agents: const [
        ComposerAudienceAgent(pubkey: 'a', label: 'Ada'),
        ComposerAudienceAgent(pubkey: 'b', label: 'Bo'),
      ],
      toolbar: keys,
      onToolbarChanged: pick,
    );
    pick(['a']);
    final delivered = <String>[];
    final ownership = <String>[];
    await tester.pumpWidget(
      _buildComposeBar(
        audience: audience,
        channels: [_makeCurrentChannel()],
        cachedMembers: [member],
        membersFuture: roster.future,
        uploadService: _testUploadService(nostr.Keys.generate().nsec),
        onSend: (content, keys, {mediaTags = const []}) async {
          delivered.addAll(keys);
          ownership.addAll(ComposerSendOrigin.implicitAgents!);
        },
      ),
    );
    await _expandComposer(tester);
    await tester.enterText(find.byType(TextField), 'Ask @ca');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Carol').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    expect(delivered, isEmpty);
    pick(['b']);
    await tester.pump();
    roster.complete([member]);
    await tester.pumpAndSettle();
    expect(delivered, ['a', member.pubkey]);
    expect(ownership, ['a']);
    expect(audience.value!.toolbar, ['b']);
  });

  testWidgets(
    'Solo picker zooms only on iOS and keeps focus on both platforms',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      final audience = ValueNotifier<ComposerAudience?>(
        ComposerAudience(
          agents: const [ComposerAudienceAgent(pubkey: 'a', label: 'Ada')],
          toolbar: const ['a'],
          onToolbarChanged: (_) {},
        ),
      );
      addTearDown(audience.dispose);
      await tester.pumpWidget(
        _buildComposeBar(
          uploadService: _testUploadService(nostr.Keys.generate().nsec),
          draftMembers: const [],
          audience: audience,
          onSend:
              (
                content,
                mentions, {
                mediaTags = const <List<String>>[],
              }) async {},
        ),
      );
      await _expandComposer(tester);
      final trigger = find.byKey(const ValueKey('composer-audience'));
      final row = find.byKey(const ValueKey('audience-row-a'));
      final source = tester.getCenter(trigger);
      await tester.tap(trigger);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final opening = tester.getCenter(row);
      await tester.pumpAndSettle();
      final open = tester.getCenter(row);
      if (defaultTargetPlatform == TargetPlatform.android) {
        final context = tester.element(row);
        final card = tester.widget<Material>(
          find.ancestor(of: row, matching: find.byType(Material)).first,
        );
        expect(card.color, appPopoverColor(context));
        expect(card.shape, appPopoverShape(context));
        expect(card.elevation, appPopoverElevation);
        expect(card.shadowColor, appPopoverShadowColor(context));
        expect(opening, open);
      } else {
        expect((opening - source).distance, lessThan((open - source).distance));
      }
      await tester.tap(trigger);
      await tester.pump();
      if (defaultTargetPlatform == TargetPlatform.android) {
        expect(row, findsNothing);
      } else {
        await tester.pump(const Duration(milliseconds: 140));
        expect(
          (tester.getCenter(row) - source).distance,
          lessThan((open - source).distance),
        );
      }
      await tester.pumpAndSettle();
      expect(row, findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
      );
    },
    variant: TargetPlatformVariant(<TargetPlatform>{
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
  testWidgets('the Solo picker toggles who the draft addresses and keeps the '
      'last agent', (tester) async {
    final audience = ValueNotifier<ComposerAudience?>(null);
    addTearDown(audience.dispose);
    void setToolbar(List<String> toolbar) => audience.value = ComposerAudience(
      agents: const [
        ComposerAudienceAgent(pubkey: 'a', label: 'Ada'),
        ComposerAudienceAgent(pubkey: 'b', label: 'Bo'),
        ComposerAudienceAgent(pubkey: 'c', label: 'Cy'),
      ],
      toolbar: toolbar,
      onToolbarChanged: setToolbar,
    );
    audience.value = ComposerAudience(
      agents: const [],
      toolbar: const [],
      onToolbarChanged: setToolbar,
    );
    await tester.pumpWidget(
      _buildComposeBar(
        uploadService: _testUploadService(nostr.Keys.generate().nsec),
        draftMembers: const [],
        audience: audience,
        onSend:
            (content, mentions, {mediaTags = const <List<String>>[]}) async {},
      ),
    );
    expect(find.byTooltip('Emoji'), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-audience')), findsNothing);
    await _expandComposer(tester);
    expect(find.byTooltip('Emoji'), findsOneWidget);
    final stack = find.byKey(const ValueKey('composer-audience'));
    final face = find.descendant(of: stack, matching: find.byType(AvatarImage));
    expect(face, findsNothing);
    expect(
      find.descendant(of: stack, matching: find.byType(BuzzAgentIcon)),
      findsOneWidget,
    );
    await tester.tap(stack);
    await tester.pumpAndSettle();
    expect(find.text('No agents available in this chat.'), findsOneWidget);
    await tester.tap(stack);
    await tester.pumpAndSettle();
    expect(audience.value!.toolbar, isEmpty);
    setToolbar(['a']);
    await tester.pumpAndSettle();
    expect(tester.widget<AvatarImage>(face).isAgent, isTrue);
    expect(tester.getSize(face), const Size.square(26));
    expect(tester.getSize(stack), const Size.square(32));
    expect(tester.getCenter(face), tester.getCenter(stack));
    expect(
      find.descendant(of: stack, matching: find.text('A')),
      findsOneWidget,
    );
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('audience-picker')), findsOneWidget);

    List<String> selected() => [
      for (final key in ['a', 'b', 'c'])
        if (tester
            .widget<AppMenuRow>(find.byKey(ValueKey('audience-row-$key')))
            .selected)
          key,
    ];
    Future<void> toggle(String key) async {
      await tester.tap(find.byKey(ValueKey('audience-row-$key')));
      await tester.pumpAndSettle();
    }

    expect(selected(), ['a']);
    final ada = find.byKey(const ValueKey('audience-row-a'));
    final avatar = find.descendant(of: ada, matching: find.byType(AvatarImage));
    final label = find.descendant(of: ada, matching: find.text('Ada'));
    final check = find.descendant(
      of: ada,
      matching: find.byIcon(BuzzIcons.check),
    );
    expect(tester.getRect(label).left - tester.getRect(avatar).right, 8);
    expect(
      tester.getRect(check).left,
      greaterThan(tester.getRect(label).right),
    );
    expect(tester.widget<AppMenuRow>(ada).useSelectionCheckmark, isTrue);
    expect(find.byIcon(BuzzIcons.check), findsOneWidget);
    Future<void> checkMotion(String key, String stable) async {
      await tester.tap(find.byKey(ValueKey('audience-row-$key')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      Finder slot(String id) => find.descendant(
        of: stack,
        matching: find.byKey(ValueKey<Object>(id)),
      );
      double opacity(String id) => tester
          .widget<Opacity>(
            find.descendant(of: slot(id), matching: find.byType(Opacity)).first,
          )
          .opacity;
      expect(opacity(key), closeTo(0.5, 0.02));
      expect(opacity(stable), 1);
      final transform = tester.widget<Transform>(
        find.descendant(of: slot(key), matching: find.byType(Transform)).first,
      );
      expect(transform.transform.entry(0, 0), closeTo(0.825, 0.02));
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pumpAndSettle();
    }

    await checkMotion('b', 'a');
    expect(audience.value!.toolbar, ['a', 'b']);
    expect(selected(), ['a', 'b']);
    expect(find.byIcon(BuzzIcons.check), findsNWidgets(2));
    await checkMotion('a', 'b');
    expect(find.descendant(of: stack, matching: find.text('A')), findsNothing);
    expect(audience.value!.toolbar, ['b']);
    expect(selected(), ['b']);
    // The draft always keeps someone to address.
    await toggle('b');
    expect(audience.value!.toolbar, ['b']);
    expect(selected(), ['b']);
    expect(find.byIcon(BuzzIcons.check), findsOneWidget);
    // Toggling edits who it goes to, never the text, and the menu stays open.
    expect(find.text('hello'), findsOneWidget);
    final picker = find.byKey(const ValueKey('audience-picker'));
    expect(picker, findsOneWidget);
    tester.widget<TextField>(find.byType(TextField)).focusNode!.unfocus();
    await tester.pumpAndSettle();
    expect(picker, findsNothing);
    expect(stack, findsOneWidget);
    expect(tester.getSize(stack), const Size.square(32));
    await tester.tap(stack);
    await tester.pumpAndSettle();
    expect(picker, findsOneWidget);
    await tester.tap(find.byTooltip('Emoji'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(picker, findsNothing);
  });

  testWidgets('while a person\'s tag opens the draft, the picker edits the '
      'opening tags and leaves the toolbar', (tester) async {
    final alice = 'a' * 64;
    final audience = ValueNotifier<ComposerAudience?>(null);
    addTearDown(audience.dispose);
    void setToolbar(List<String> toolbar) => audience.value = ComposerAudience(
      agents: const [
        ComposerAudienceAgent(pubkey: 'a', label: 'Ada'),
        ComposerAudienceAgent(pubkey: 'b', label: 'Bo'),
      ],
      toolbar: toolbar,
      onToolbarChanged: setToolbar,
    );
    setToolbar(['a']);
    final signer = nostr.Keys.generate();
    await tester.pumpWidget(
      _buildComposeBar(
        uploadService: _testUploadService(signer.nsec),
        currentPubkey: signer.public,
        members: [
          ChannelMember(
            pubkey: alice,
            displayName: 'Alice',
            role: 'member',
            joinedAt: DateTime(2025),
          ),
        ],
        channels: [_makeCurrentChannel()],
        searchPeople: (_) async => const [],
        audience: audience,
        onSend:
            (content, mentions, {mediaTags = const <List<String>>[]}) async {},
      ),
    );
    await _expandComposer(tester);
    final field = find.byType(TextField);
    final controller = tester.widget<TextField>(field).controller!;
    await tester.enterText(field, '@al');
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('mention-suggestions-popover')),
        matching: find.text('Alice'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(field, '${controller.text}hi');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('composer-audience')));
    await tester.pumpAndSettle();

    List<String> selected() => [
      for (final key in ['a', 'b'])
        if (tester
            .widget<AppMenuRow>(find.byKey(ValueKey('audience-row-$key')))
            .selected)
          key,
    ];
    Future<void> toggle(String key) async {
      await tester.tap(find.byKey(ValueKey('audience-row-$key')));
      await tester.pumpAndSettle();
    }

    // Alice decides alone, so the stack shows none of its agents.
    expect(selected(), isEmpty);
    // Adding an agent joins the opening tags, so the tags keep deciding.
    await toggle('a');
    expect(controller.text, startsWith('@Ada '));
    expect(selected(), ['a']);
    await toggle('b');
    expect(controller.text, startsWith('@Bo @Ada '));
    expect(selected(), ['a', 'b']);
    expect(audience.value!.toolbar, ['a']);
    // Removing a typed agent removes its tag; the tags still decide.
    await toggle('a');
    expect(controller.text, isNot(contains('@Ada')));
    expect(selected(), ['b']);
    // It leaves the toolbar too, so it can't return once the tags go.
    expect(audience.value!.toolbar, isEmpty);
    // The last agent stays.
    await toggle('b');
    expect(selected(), ['b']);
    expect(controller.text, contains('Alice'));
    expect(audience.value!.toolbar, isEmpty);
  });
}
