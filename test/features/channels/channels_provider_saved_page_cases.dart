part of 'channels_provider_test.dart';

const _savedPageScope = (communityId: 'community', pubkey: 'me');
const _channelF = '66666666-6666-4666-8666-666666666666';

SavedMessagePage _savedPageOf(String channelId) =>
    (channelId: channelId, rootId: '');

/// An unsigned post that only fills a catch-up window towards its limit.
NostrEvent _fillerPost(String channelId, int index, int at) => NostrEvent(
  id: index.toRadixString(16).padLeft(64, '0'),
  pubkey: 'someone-else',
  createdAt: at,
  kind: EventKind.streamMessageV2,
  tags: [
    ['h', channelId],
  ],
  content: 'filler',
  sig: 'sig',
);

NostrEvent _signedDeletion(String channelId, String target, int at) =>
    NostrEvent.fromJson(
      signNostrEvent(
        kind: EventKind.deletion,
        content: '',
        secretKey: _aliceKey,
        createdAt: at,
        tags: [
          ['h', channelId],
          ['e', target],
        ],
      ).toMap(),
    );

/// A post by someone else, which unread catch-up counts and saved pages keep.
NostrEvent _othersPost(
  String channelId,
  int at,
  String text, {
  List<List<String>> tags = const [],
}) => _signedPost(
  at,
  channel: channelId,
  content: text,
  key: _aliceKey,
  tags: tags,
);

/// The channel list over a real saved store in [directory], with the read
/// positions the test sets.
ProviderContainer _containerWithSavedPages(
  _FakeRelaySession session,
  Directory directory,
) {
  final container = _buildContainer(
    session: session,
    overrides: [
      _testPubkeyProvider.overrideWith(_ActivityPubkey.new),
      readStateProvider.overrideWith(_ActivityReadState.new),
      savedMessageScopeProvider.overrideWithValue(_savedPageScope),
      savedMessageStoreProvider.overrideWith(
        (ref) => SavedMessageStore(
          root: () async => directory,
          diagnostics: const NoopDiagnosticReporter(),
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Future<void> _savePage(
  ProviderContainer container,
  String channelId,
  List<NostrEvent> events,
) {
  final store = container.read(savedMessageStoreProvider);
  return store.save(
    store.capture(_savedPageScope, _savedPageOf(channelId)),
    events,
    relayAuthor: null,
  );
}

Future<List<String>?> _pageIds(
  ProviderContainer container,
  String channelId,
) async {
  final store = container.read(savedMessageStoreProvider);
  final events = await store.read(
    store.capture(_savedPageScope, _savedPageOf(channelId)),
  );
  return events?.map((event) => event.id).toList();
}

/// Waits for the merge, which runs on the store's worker after the catch-up
/// returns, to give [channelId]'s page [length] events.
Future<void> _waitForPageLength(
  ProviderContainer container,
  String channelId,
  int length,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    if ((await _pageIds(container, channelId))?.length == length) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('$channelId never reached $length saved events');
}

void _savedPageCatchUpCases() {
  test('a catch-up extends the saved pages its window connects to', () async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final directory = await Directory.systemTemp.createTemp('buzz-page-merge');
    addTearDown(() => directory.delete(recursive: true));

    // A connects. The window deletes one saved post and one of its own, and
    // holds a thread reply.
    final aSaved = _othersPost(_channelA, now - 3600, 'a saved');
    final aDeleted = _othersPost(_channelA, now - 3500, 'a deleted');
    final aKept = _othersPost(_channelA, now - 3400, 'a kept');
    final a1 = _othersPost(_channelA, now - 200, 'a1');
    final a2 = _othersPost(_channelA, now - 150, 'a2');
    final aGone = _othersPost(_channelA, now - 120, 'a gone');
    final aReply = _othersPost(
      _channelA,
      now - 100,
      'a reply',
      tags: [
        ['e', a1.id, '', 'reply'],
      ],
    );
    // B's read position moved past its saved page, so its window leaves a gap.
    final bSaved = _othersPost(_channelB, now - 3600, 'b saved');
    // C was never opened, so it has no page.
    final c1 = _othersPost(_channelC, now - 60, 'c1');
    // E is one event short of the limit and whole. F reaches the limit, which
    // may have cut its window off.
    final eSaved = _othersPost(_channelE, now - 3600, 'e saved');
    final e1 = _othersPost(_channelE, now - 70, 'e1');
    final fSaved = _othersPost(_channelF, now - 3600, 'f saved');
    final f1 = _othersPost(_channelF, now - 70, 'f1');

    final channels = [_channelA, _channelB, _channelC, _channelE, _channelF];
    final session = _FakeRelaySession(
      memberships: [for (final id in channels) _membership(id, _activityPk)],
      metadata: [for (final id in channels) _meta(id: id, name: 'c-$id')],
      recentMessages: [
        a1,
        a2,
        aGone,
        aReply,
        _signedDeletion(_channelA, aDeleted.id, now - 130),
        _signedDeletion(_channelA, aGone.id, now - 110),
        _othersPost(_channelB, now - 50, 'b1'),
        c1,
        e1,
        f1,
        for (var i = 0; i < 998; i++) _fillerPost(_channelE, i, now - 80),
        for (var i = 0; i < 999; i++)
          _fillerPost(_channelF, 5000 + i, now - 80),
      ],
    );
    final container = _containerWithSavedPages(session, directory);
    await _savePage(container, _channelA, [aSaved, aDeleted, aKept]);
    await _savePage(container, _channelB, [bSaved]);
    await _savePage(container, _channelE, [eSaved]);
    await _savePage(container, _channelF, [fSaved]);
    (container.read(readStateProvider.notifier) as _ActivityReadState)
      ..markReadThrough(_channelA, aKept.createdAt)
      ..markReadThrough(_channelB, now - 100)
      ..markReadThrough(_channelE, eSaved.createdAt)
      ..markReadThrough(_channelF, fSaved.createdAt);

    await container.read(channelsProvider.future);
    await container.read(channelsProvider.notifier).waitForUnreadCatchUp();
    await _waitForPageLength(container, _channelE, 2);
    await _waitForPageLength(container, _channelA, 4);

    expect(
      await _pageIds(container, _channelA),
      unorderedEquals([aSaved.id, aKept.id, a1.id, a2.id]),
      reason:
          'new top-level posts join; deleted posts, the reply and the '
          'deletions do not',
    );
    expect(await _pageIds(container, _channelB), [bSaved.id], reason: 'gap');
    expect(await _pageIds(container, _channelC), isNull, reason: 'no page');
    expect(await _pageIds(container, _channelE), [eSaved.id, e1.id]);
    expect(await _pageIds(container, _channelF), [
      fSaved.id,
    ], reason: 'a window at the limit may be cut off');
  });

  test(
    'quiet reconnects keep a page connected until a read passes it',
    () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final directory = await Directory.systemTemp.createTemp(
        'buzz-page-chain',
      );
      addTearDown(() => directory.delete(recursive: true));
      final aSaved = _othersPost(_channelA, now - 3600, 'a saved');
      final bSaved = _othersPost(_channelB, now - 3600, 'b saved');
      final session = _FakeRelaySession(
        memberships: [
          _membership(_channelA, _activityPk),
          _membership(_channelB, _activityPk),
        ],
        metadata: [
          _meta(id: _channelA, name: 'alpha'),
          _meta(id: _channelB, name: 'bravo'),
        ],
      );
      final container = _containerWithSavedPages(session, directory);
      await _savePage(container, _channelA, [aSaved]);
      await _savePage(container, _channelB, [bSaved]);
      final reads =
          container.read(readStateProvider.notifier) as _ActivityReadState;
      reads
        ..markReadThrough(_channelA, aSaved.createdAt)
        ..markReadThrough(_channelB, bSaved.createdAt);
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();

      // The first reconnect found nothing. The next starts well after the saved
      // page's newest post, but continues the first read, so it still connects.
      final a1 = _othersPost(_channelA, now - 30, 'a1');
      session.recentMessages = [a1];
      await notifier.refresh();
      await notifier.waitForUnreadCatchUp();
      await _waitForPageLength(container, _channelA, 2);
      expect(await _pageIds(container, _channelA), [aSaved.id, a1.id]);

      // Reading on past the page, as live posts do, leaves what lies between
      // unknown, so the page stays as it is. B is whole and shows the merge ran.
      final a2 = _othersPost(_channelA, now - 5, 'a2');
      final b1 = _othersPost(_channelB, now - 4, 'b1');
      reads.markReadThrough(_channelA, now - 10);
      session.recentMessages = [a1, a2, b1];
      await notifier.refresh();
      await notifier.waitForUnreadCatchUp();
      await _waitForPageLength(container, _channelB, 2);
      expect(await _pageIds(container, _channelA), [aSaved.id, a1.id]);
    },
  );

  test('a window the page could not take ends the run of reads', () async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final directory = await Directory.systemTemp.createTemp('buzz-page-hole');
    addTearDown(() => directory.delete(recursive: true));
    final aSaved = _othersPost(_channelA, now - 7200, 'a saved');
    final bSaved = _othersPost(_channelB, now - 7200, 'b saved');
    // Together over the saved page's size limit, so the merge skips them,
    // and old enough that the next catch-up does not read them again.
    final huge = [
      for (var index = 0; index < 25; index++)
        _othersPost(
          _channelA,
          now - 7000 + index,
          '$index ${'x' * (100 * 1024)}',
        ),
    ];
    final session = _FakeRelaySession(
      memberships: [
        _membership(_channelA, _activityPk),
        _membership(_channelB, _activityPk),
      ],
      metadata: [
        _meta(id: _channelA, name: 'alpha'),
        _meta(id: _channelB, name: 'bravo'),
      ],
      recentMessages: huge,
    );
    final container = _containerWithSavedPages(session, directory);
    await _savePage(container, _channelA, [aSaved]);
    await _savePage(container, _channelB, [bSaved]);
    (container.read(readStateProvider.notifier) as _ActivityReadState)
      ..markReadThrough(_channelA, aSaved.createdAt)
      ..markReadThrough(_channelB, bSaved.createdAt);
    await container.read(channelsProvider.future);
    final notifier = container.read(channelsProvider.notifier);
    await notifier.waitForUnreadCatchUp();
    // The first read's lookup and its skipped write, in queue order.
    await _pageIds(container, _channelA);
    expect(await _pageIds(container, _channelA), [aSaved.id]);

    // Joining this read to the page would hide the skipped posts. B is whole
    // and shows the merge ran.
    final a1 = _othersPost(_channelA, now - 30, 'a1');
    final b1 = _othersPost(_channelB, now - 30, 'b1');
    session.recentMessages = [...huge, a1, b1];
    await notifier.refresh();
    await notifier.waitForUnreadCatchUp();
    await _waitForPageLength(container, _channelB, 2);
    expect(await _pageIds(container, _channelA), [aSaved.id]);
  });

  test('a window that only skipped an edited post ends the run', () async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final directory = await Directory.systemTemp.createTemp('buzz-page-edit');
    addTearDown(() => directory.delete(recursive: true));
    final aSaved = _othersPost(_channelA, now - 3600, 'a saved');
    final bSaved = _othersPost(_channelB, now - 3600, 'b saved');
    final edited = _othersPost(_channelA, now - 3000, 'before the edit');
    final session = _FakeRelaySession(
      memberships: [
        _membership(_channelA, _activityPk),
        _membership(_channelB, _activityPk),
      ],
      metadata: [
        _meta(id: _channelA, name: 'alpha'),
        _meta(id: _channelB, name: 'bravo'),
      ],
    );
    final container = _containerWithSavedPages(session, directory);
    await _savePage(container, _channelA, [aSaved]);
    await _savePage(container, _channelB, [bSaved]);
    container.read(savedMessageStoreProvider).removeChannelEvents(
      _savedPageScope,
      _channelA,
      {edited.id},
      edited: true,
    );
    // History fetched before the edit lands after it, clearing its record.
    await _savePage(container, _channelA, [aSaved]);
    (container.read(readStateProvider.notifier) as _ActivityReadState)
      ..markReadThrough(_channelA, aSaved.createdAt)
      ..markReadThrough(_channelB, bSaved.createdAt);

    // The first read brings only the edited post, which the page leaves out.
    session.recentMessages = [edited];
    await container.read(channelsProvider.future);
    final notifier = container.read(channelsProvider.notifier);
    await notifier.waitForUnreadCatchUp();
    await _pageIds(container, _channelA);
    expect(await _pageIds(container, _channelA), [aSaved.id]);

    // Joining the next read to the page would put a1 above the hole. B is
    // whole and shows the merge ran.
    final a1 = _othersPost(_channelA, now - 30, 'a1');
    final b1 = _othersPost(_channelB, now - 30, 'b1');
    session.recentMessages = [a1, b1];
    await notifier.refresh();
    await notifier.waitForUnreadCatchUp();
    await _waitForPageLength(container, _channelB, 2);
    expect(await _pageIds(container, _channelA), [aSaved.id]);
  });

  for (final retired in [false, true]) {
    test(
      'a catch-up ${retired ? 'retired mid-flight leaves' : 'that lands extends'} '
      'the saved page ${retired ? 'alone' : ''}',
      () async {
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final directory = await Directory.systemTemp.createTemp(
          'buzz-page-gate',
        );
        addTearDown(() => directory.delete(recursive: true));
        final aSaved = _othersPost(_channelA, now - 3600, 'a saved');
        final a1 = _othersPost(_channelA, now - 30, 'a1');
        final session = _FakeRelaySession(
          memberships: const [],
          metadata: [_meta(id: _channelA, name: 'alpha')],
          recentMessages: [a1],
        );
        final container = _containerWithSavedPages(session, directory);
        await _savePage(container, _channelA, [aSaved]);
        expect(await container.read(channelsProvider.future), isEmpty);

        session.memberships = [_membership(_channelA, _activityPk)];
        session.pauseNextUnreadCatchUpQuery();
        final refresh = container
            .read(channelsProvider.notifier)
            .retryDirectory();
        await session.nextUnreadCatchUpQueryStarted;
        if (retired) {
          // A community switch while the response is out retires the catch-up.
          session.memberships = const [];
          session.metadata = [_meta(id: _channelB, name: 'bravo')];
          container
              .read(relayConfigProvider.notifier)
              .update(baseUrl: 'https://community-b.example');
          await container.read(channelsProvider.future);
        }
        session.resumePausedUnreadCatchUpQuery();
        await refresh;
        await _settle();

        if (retired) {
          // The store's queue is FIFO: the first read waits for the lookup
          // and the second for any write the lookup queued.
          await _pageIds(container, _channelA);
          expect(await _pageIds(container, _channelA), [aSaved.id]);
        } else {
          await _waitForPageLength(container, _channelA, 2);
          expect(await _pageIds(container, _channelA), [aSaved.id, a1.id]);
        }
      },
    );
  }
}
