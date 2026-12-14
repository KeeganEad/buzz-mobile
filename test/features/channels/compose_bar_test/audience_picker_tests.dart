part of '../compose_bar_test.dart';

void audiencePickerTests() {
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
    setToolbar(['a']);
    await tester.pumpWidget(
      _buildComposeBar(
        uploadService: _testUploadService(nostr.Keys.generate().nsec),
        draftMembers: const [],
        audience: audience,
        onSend:
            (content, mentions, {mediaTags = const <List<String>>[]}) async {},
      ),
    );
    await _expandComposer(tester);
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
    await toggle('b');
    expect(audience.value!.toolbar, ['a', 'b']);
    expect(selected(), ['a', 'b']);
    await toggle('a');
    expect(audience.value!.toolbar, ['b']);
    expect(selected(), ['b']);
    // The draft always keeps someone to address.
    await toggle('b');
    expect(audience.value!.toolbar, ['b']);
    expect(selected(), ['b']);
    // Toggling edits who it goes to, never the text, and the menu stays open.
    expect(find.text('hello'), findsOneWidget);
    expect(find.byKey(const ValueKey('audience-picker')), findsOneWidget);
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
