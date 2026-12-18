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
  Directory directory, {
  Future<Directory?> Function()? root,
  DateTime Function()? clock,
}) {
  final container = _buildContainer(
    session: session,
    overrides: [
      _testPubkeyProvider.overrideWith(_ActivityPubkey.new),
      readStateProvider.overrideWith(_ActivityReadState.new),
      if (clock != null) channelDirectoryClockProvider.overrideWithValue(clock),
      savedMessageScopeProvider.overrideWithValue(_savedPageScope),
      savedMessageStoreProvider.overrideWith(
        (ref) => SavedMessageStore(
          root: root ?? () async => directory,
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

class _GrantStorage extends ChannelListSnapshotStorage {
  _GrantStorage(super.prefs);
  final writes = <ChannelListSnapshot>[];
  bool accept = true;
  @override
  Future<SnapshotWrite> writeResult(
    ChannelListSnapshotToken token,
    ChannelListSnapshot snapshot,
  ) {
    writes.add(snapshot);
    return accept
        ? super.writeResult(token, snapshot)
        : Future.value(SnapshotWrite.failed);
  }
}

class _GrantRelay extends _FakeRelaySession {
  _GrantRelay()
    : super(
        memberships: [_membership(_channelA, _activityPk)],
        metadata: [_meta(id: _channelA, name: 'general')],
        enforceHistoryLimits: true,
      );

  final lookups = <List<String>>[];
  final history = <int>[];
  Completer<void>? sibling;
  NostrEvent? original;
  final sizes = <int>[];
  final batches = <List<String>>[];
  Completer<void>? ordinary;
  final membershipEntered = Completer<void>();
  Completer<void>? membership;
  String? stallOtherThan;
  final stalled = Completer<List<String>>();
  int ordinaryRequests = 0;
  final starts = <String, int>{};

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (membership != null && filters.first.kinds.contains(39002)) {
      if (!membershipEntered.isCompleted) membershipEntered.complete();
      await membership!.future;
    }
    if (ordinary != null &&
        filters.first.ids != null &&
        filters.first.authors?.contains(_activityPk) == true) {
      if (!started.isCompleted) started.complete();
      ordinaryRequests++;
      await ordinary!.future;
      return [];
    }
    return super.queryRelay(filters, timeout: timeout);
  }

  final started = Completer<void>();
  Completer<void>? hold;
  final failedLookups = <int>{};

  @override
  Future<List<NostrEvent>> queryInBackground(
    List<NostrFilter> filters,
    bool Function() canSend, {
    Future<void>? cancel,
  }) async {
    if (!canSend()) throw StateError('retired read');
    if (filters.length == 1 && filters.single.tags.containsKey('#d')) {
      return fetchHistory(filters.single);
    }
    if (filters.first.ids case final ids?
        when filters.first.authors?.contains(_activityPk) == true) {
      sizes.add(
        utf8.encode(jsonEncode([for (final f in filters) f.toJson()])).length,
      );
      batches.add([for (final f in filters) ...f.ids!]);
      lookups.add(ids);
      if (!started.isCompleted) started.complete();
      final number = lookups.length;
      if (hold != null &&
          (stallOtherThan == null
              ? number == 1
              : !filters.any((f) => f.tags['#h']!.contains(stallOtherThan)))) {
        stalled.complete(batches.last);
        await hold!.future;
        if (stallOtherThan != null) throw RelayException(503, 'unavailable');
      }
      if (failedLookups.contains(number)) {
        throw RelayException(503, 'unavailable');
      }
      return [?original];
    }
    if (filters.first.limit == 1000 &&
        filters.first.tags.containsKey('#h') &&
        filters.first.since != null) {
      history.add(filters.first.since!);
      for (final filter in filters) {
        if (filter.kinds.contains(9)) {
          starts[filter.tags['#h']!.single] = filter.since!;
        }
      }
      if (!filters.any((f) => f.tags['#h']?.contains(_channelA) == true)) {
        await sibling?.future;
      }
    }
    return queryRelay(filters);
  }
}

void _savedPageCatchUpCases() {
  test('oversized snapshot still advances channel history', () async {
    SharedPreferences.setMockInitialValues({});
    final storage = _GrantStorage(await SharedPreferences.getInstance());
    final session = _GrantRelay();
    final container = _buildContainer(
      session: session,
      overrides: [
        _testPubkeyProvider.overrideWith(_ActivityPubkey.new),
        channelListSnapshotStorageProvider.overrideWithValue(storage),
      ],
    );
    addTearDown(container.dispose);
    await container.read(channelsProvider.future);
    final notifier = container.read(channelsProvider.notifier);
    await notifier.waitForUnreadCatchUp();
    session.memberships.add(_membership(_channelB, _activityPk));
    session.metadata.add(
      _meta(
        id: _channelB,
        name: 'large',
        description: 'x' * (2 * 1024 * 1024 + 16),
      ),
    );
    storage.writes.clear();
    final run = BackgroundRefresh(
      prepare: () async => true,
      refresh: notifier.refreshForBackgroundRun,
    );
    expect(await run.run(), BackgroundRefreshOutcome.completed);
    expect(storage.writes, isNotEmpty);
    final first = session.starts[_channelB]!;
    await run.run();
    expect(session.starts[_channelB], greaterThan(first));
  });

  for (final ordinary in [true, false]) {
    test(
      ordinary
          ? 'ordinary page confirmation survives a membership wait'
          : 'foreground takes ownership before a retired page read finishes',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'buzz-takeover',
        );
        addTearDown(() => directory.delete(recursive: true));
        final session = _GrantRelay();
        final entered = Completer<void>();
        final resume = Completer<void>();
        var stall = false;
        var clock = DateTime.now();
        final container = _containerWithSavedPages(
          session,
          directory,
          clock: () => clock,
          root: () async {
            if (stall) {
              stall = false;
              entered.complete();
              await resume.future;
            }
            return directory;
          },
        );
        await container.read(channelsProvider.future);
        final notifier = container.read(channelsProvider.notifier);
        await notifier.waitForUnreadCatchUp();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        session.memberships.add(_membership(_channelB, _activityPk));
        session.metadata.add(_meta(id: _channelB, name: 'new'));
        final saved = _othersPost(_channelB, now - 3600, 'saved');
        await _savePage(container, _channelB, [saved]);
        session.recentMessages = [
          _othersPost(
            _channelB,
            now,
            'thread',
            tags: [
              ['e', 'a' * 64, '', 'reply'],
            ],
          ),
        ];
        final run = BackgroundRefresh(
          prepare: () async => true,
          refresh: notifier.refreshForBackgroundRun,
        );
        stall = true;
        final later = _othersPost(_channelB, now + 1, 'later');
        if (ordinary) {
          await notifier.refresh();
          await notifier.waitForUnreadCatchUp();
          await entered.future.timeout(const Duration(seconds: 4));
          session.membership = Completer<void>();
          session.recentMessages = [later];
          final refresh = notifier.refresh();
          try {
            await session.membershipEntered.future.timeout(
              const Duration(seconds: 4),
            );
            resume.complete();
            await _pageIds(container, _channelB);
            await _settle();
          } finally {
            if (!resume.isCompleted) resume.complete();
            session.membership!.complete();
          }
          await refresh;
        } else {
          final result = run.run();
          try {
            await entered.future.timeout(const Duration(seconds: 4));
            run.expire();
            expect(await result, BackgroundRefreshOutcome.expired);
            // Give the second read a distinct whole-second history cursor.
            clock = clock.add(const Duration(seconds: 1));
            await notifier.refresh();
            await notifier.waitForUnreadCatchUp();
          } finally {
            resume.complete();
          }
          expect(await _pageIds(container, _channelB), [saved.id]);
          await _settle();
          session.recentMessages = [later];
          await notifier.refresh();
        }
        await notifier.waitForUnreadCatchUp();
        await _waitForPageLength(container, _channelB, 2);
        expect(await _pageIds(container, _channelB), [saved.id, later.id]);
      },
    );
  }
  test('a purge marker leaves history free to advance', () async {
    final directory = await Directory.systemTemp.createTemp('buzz-purge');
    addTearDown(() => directory.delete(recursive: true));
    final marker = await File('${directory.path}/saved_message_purge').create();
    final session = _GrantRelay();
    final container = _containerWithSavedPages(session, directory);
    await container.read(channelsProvider.future);
    final notifier = container.read(channelsProvider.notifier);
    await notifier.waitForUnreadCatchUp();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    session.recentMessages = [_othersPost(_channelA, now, 'new')];
    final run = BackgroundRefresh(
      prepare: () async => true,
      refresh: notifier.refreshForBackgroundRun,
    );
    expect(await run.run(), BackgroundRefreshOutcome.completed);
    expect(marker.existsSync(), isTrue);
    expect(await _pageIds(container, _channelA), isNull);
  });

  test(
    'pages in the same response advance before a later write stalls',
    () async {
      final directory = await Directory.systemTemp.createTemp('buzz-stall');
      addTearDown(() => directory.delete(recursive: true));
      final session = _GrantRelay();
      final entered = Completer<void>();
      final resume = Completer<void>();
      var count = 0;
      var stall = -1;
      final container = _containerWithSavedPages(
        session,
        directory,
        root: () async {
          if (++count == stall) {
            entered.complete();
            await resume.future;
          }
          return directory;
        },
      );
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      for (final id in [_channelB, _channelC, _channelE]) {
        session.memberships.add(_membership(id, _activityPk));
        session.metadata.add(_meta(id: id, name: id));
        await _savePage(container, id, [_othersPost(id, now - 3600, 'saved')]);
      }
      session.memberships.add(_membership(_channelD, _activityPk));
      session.metadata.add(_meta(id: _channelD, name: 'missing'));
      session.recentMessages = [
        for (final id in [_channelB, _channelC, _channelD, _channelE])
          _othersPost(id, now, 'new'),
        _othersPost(
          _channelD,
          now,
          'thread',
          tags: [
            ['e', 'b' * 64, '', 'reply'],
          ],
        ),
      ];
      final run = BackgroundRefresh(
        prepare: () async => true,
        refresh: notifier.refreshForBackgroundRun,
      );
      stall = count + 3;
      final result = run.run();
      try {
        await entered.future.timeout(const Duration(seconds: 4));
        await _settle();
        expect(session.lookups, isNotEmpty);
        run.expire();
        expect(await result, BackgroundRefreshOutcome.expired);
      } finally {
        resume.complete();
      }
      await _settle();
      // The queued write for C never reached the worker and E never queued.
      expect(count, stall);
      expect(await _pageIds(container, _channelC), hasLength(1));
      expect(await _pageIds(container, _channelE), hasLength(1));
      final previous = Map.of(session.starts);
      await run.run();
      expect(session.starts[_channelD], greaterThan(previous[_channelD]!));
      expect([
        for (final id in [_channelB, _channelC])
          if (session.starts[id]! > previous[id]!) id,
      ], hasLength(1));
    },
  );

  for (final delayed in [true, false]) {
    test(
      delayed
          ? 'snapshot acknowledgment covers recovered replies before a sibling finishes'
          : 'fast original-post recovery shares the first snapshot',
      () async {
        SharedPreferences.setMockInitialValues({});
        final storage = _GrantStorage(await SharedPreferences.getInstance());
        final session = _GrantRelay();
        for (var i = 0; i < 64; i++) {
          final id = 'bbbbbbbb-0000-4000-8000-${i.toString().padLeft(12, '0')}';
          session.memberships.add(_membership(id, _activityPk));
          session.metadata.add(_meta(id: id, name: 'room $i'));
        }
        final container = _buildContainer(
          session: session,
          overrides: [
            _testPubkeyProvider.overrideWith(_ActivityPubkey.new),
            channelListSnapshotStorageProvider.overrideWithValue(storage),
          ],
        );
        addTearDown(container.dispose);
        await container.read(channelsProvider.future);
        final notifier = container.read(channelsProvider.notifier);
        await notifier.waitForUnreadCatchUp();
        final run = BackgroundRefresh(
          prepare: () async => true,
          refresh: notifier.refreshForBackgroundRun,
        );
        storage.writes.clear();
        storage.accept = false;
        expect(await run.run(), BackgroundRefreshOutcome.incomplete);
        expect(storage.writes, hasLength(1));
        storage.accept = true;
        storage.writes.clear();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        session.original = _signedPost(now - 3600);
        session.recentMessages = [
          _othersPost(
            _channelA,
            now,
            'reply',
            tags: [
              ['e', session.original!.id, '', 'reply'],
            ],
          ),
        ];
        session.sibling = Completer<void>();
        if (delayed) session.hold = Completer<void>();
        final result = run.run();
        try {
          if (delayed) {
            await _waitUntil(() => storage.writes.isNotEmpty);
            session.hold!.complete();
          }
          await _waitUntil(
            () => storage.writes.any(
              (s) => s.channels.any(
                (c) =>
                    c['name'] == 'general' &&
                    c['last_message_at'] ==
                        DateTime.fromMillisecondsSinceEpoch(
                          now * 1000,
                          isUtc: true,
                        ).toIso8601String(),
              ),
            ),
          );
        } finally {
          session.sibling!.complete();
        }
        expect(await result, BackgroundRefreshOutcome.completed);
        expect(storage.writes, hasLength(delayed ? 2 : 1));
      },
    );
  }

  for (final ordinary in [true, false]) {
    test(
      ordinary
          ? 'a grant skips an ordinary root lookup in flight'
          : 'root requests fit the relay body and retry only failed channels',
      () async {
        final session = _GrantRelay();
        final ids = [
          for (var i = 0; i < (ordinary ? 129 : 16); i++)
            'aaaaaaaa-0000-4000-8000-${i.toString().padLeft(12, '0')}',
        ];
        session.memberships = [
          for (final id in ids) _membership(id, _activityPk),
        ];
        session.metadata = [for (final id in ids) _meta(id: id, name: id)];
        final container = _buildContainer(
          session: session,
          overrides: [_testPubkeyProvider.overrideWith(_ActivityPubkey.new)],
        );
        addTearDown(container.dispose);
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        session.recentMessages = [
          for (final (index, id) in ids.indexed)
            for (var i = 0; i < (ordinary ? 1 : 1000); i++)
              NostrEvent(
                id: (1000000 + index * 1000 + i)
                    .toRadixString(16)
                    .padLeft(64, '0'),
                pubkey: 'another',
                createdAt: now,
                kind: 9,
                tags: [
                  ['h', id],
                  [
                    'e',
                    (index * 1000 + i).toRadixString(16).padLeft(64, '0'),
                    '',
                    'reply',
                  ],
                ],
                content: 'reply',
                sig: '',
              ),
        ];
        final messages = session.recentMessages;
        if (ordinary) {
          session.ordinary = Completer<void>();
        } else {
          session.recentMessages = [];
        }
        await container.read(channelsProvider.future);
        final notifier = container.read(channelsProvider.notifier);
        await notifier.waitForUnreadCatchUp();
        final run = BackgroundRefresh(
          prepare: () async => true,
          refresh: notifier.refreshForBackgroundRun,
        );
        if (ordinary) {
          await session.started.future.timeout(const Duration(seconds: 3));
          await Future<void>.delayed(Duration.zero);
          final outcome = await run.run();
          session.ordinary!.complete();
          expect(session.ordinaryRequests, 2);
          expect(outcome, BackgroundRefreshOutcome.incomplete);
          expect(session.lookups, isEmpty);
          return;
        }
        // Leave 200 pending in the first channel before its next 1,000.
        session.failedLookups.add(1);
        session.recentMessages = [
          for (var i = 0; i < 200; i++)
            NostrEvent(
              id: (2000000 + i).toRadixString(16).padLeft(64, '0'),
              pubkey: 'another',
              createdAt: now,
              kind: 9,
              tags: [
                ['h', ids.first],
                [
                  'e',
                  (20000 + i).toRadixString(16).padLeft(64, '0'),
                  '',
                  'reply',
                ],
              ],
              content: 'reply',
              sig: '',
            ),
        ];
        expect(await run.run(), BackgroundRefreshOutcome.incomplete);
        session.batches.clear();
        session.recentMessages = messages;
        session.stallOtherThan = ids.first;
        session.hold = Completer<void>();
        final result = run.run();
        final first = await session.stalled.future.timeout(
          const Duration(seconds: 10),
        );
        await _settle();
        final concurrent = session.batches.length;
        session.hold!.complete();
        expect(await result, BackgroundRefreshOutcome.incomplete);
        expect(concurrent, 3);
        expect(session.sizes, everyElement(lessThan(1 << 20)));
        expect(session.batches.expand((ids) => ids).toSet(), hasLength(16200));
        session.recentMessages = [];
        session.hold = null;
        final count = session.batches.length;
        await run.run();
        expect(
          session.batches.skip(count).expand((ids) => ids),
          unorderedEquals(first),
        );
      },
    );
  }

  test(
    'a rejected page write recovers immediately on foreground refresh',
    () async {
      final directory = await Directory.systemTemp.createTemp('buzz-retry');
      addTearDown(() => directory.delete(recursive: true));
      final session = _GrantRelay();
      var operations = 0;
      var reject = -1;
      final container = _containerWithSavedPages(
        session,
        directory,
        root: () async {
          if (++operations == reject) {
            throw const FileSystemException('write rejected');
          }
          return directory;
        },
      );
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final saved = _othersPost(_channelA, now - 3600, 'saved');
      await _savePage(container, _channelA, [saved]);
      (container.read(readStateProvider.notifier) as _ActivityReadState)
          .markReadThrough(_channelA, saved.createdAt);
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();
      final post = _othersPost(_channelA, now - 30, 'retry me');
      session.recentMessages = [post];
      final run = BackgroundRefresh(
        prepare: () async => true,
        refresh: notifier.refreshForBackgroundRun,
      );
      // Let the store read the saved span, then fail the queued merge.
      reject = operations + 2;
      final outcome = await run.run();
      expect(operations, reject);
      expect(await _pageIds(container, _channelA), [saved.id]);
      await notifier.refresh();
      await notifier.waitForUnreadCatchUp();
      await _waitForPageLength(container, _channelA, 2);
      expect(await _pageIds(container, _channelA), [saved.id, post.id]);
      expect(outcome, BackgroundRefreshOutcome.incomplete);
    },
  );

  test(
    'expiry during a root lookup keeps the badge, activity and saved page',
    () async {
      final directory = await Directory.systemTemp.createTemp('buzz-expiry');
      addTearDown(() => directory.delete(recursive: true));
      final session = _GrantRelay();
      final container = _containerWithSavedPages(session, directory);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final saved = _othersPost(_channelA, now - 60, 'saved');
      final post = _othersPost(
        _channelA,
        now - 2,
        'new post',
        tags: [
          ['p', _activityPk],
        ],
      );
      final reply = _othersPost(
        _channelA,
        now - 1,
        'reply',
        tags: [
          ['e', 'a' * 64, '', 'reply'],
        ],
      );
      await _savePage(container, _channelA, [saved]);
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();
      final run = BackgroundRefresh(
        prepare: () async => true,
        refresh: notifier.refreshForBackgroundRun,
      );
      final lifecycle =
          container.read(appLifecycleProvider.notifier)
              as _FakeAppLifecycleNotifier;
      lifecycle.pause();
      session.recentMessages = [
        for (var i = 0; i < 598; i++) _fillerPost(_channelA, i, now - 3),
        post,
        reply,
      ];
      session.hold = Completer<void>();
      final result = run.run();
      await Future.any([
        session.started.future,
        result.then((r) => fail('ended before lookup: $r')),
      ]);
      await _waitForPageLength(container, _channelA, 2);
      run.expire();
      expect(await result, BackgroundRefreshOutcome.expired);
      session.hold!.complete();
      session.setStatus(SessionStatus.disconnected);
      lifecycle.resume();
      expect(
        notifier
            .observedUnreadEventsByChannel[_channelA]?[post.id]
            ?.countsTowardBadge,
        isTrue,
      );
      expect(
        notifier.activityFor(_channelA).at,
        greaterThanOrEqualTo(post.createdAt),
      );
      expect(await _pageIds(container, _channelA), contains(post.id));
      // Only the second window is returned, as after the skew overlap.
      lifecycle.pause();
      final newer = _othersPost(_channelA, now, 'second window');
      session.recentMessages = [
        for (var i = 600; i < 1199; i++) _fillerPost(_channelA, i, now - 1),
        newer,
      ];
      expect(await run.run(), BackgroundRefreshOutcome.completed);
      lifecycle.resume();
      expect(await _pageIds(container, _channelA), contains(newer.id));
      expect(session.lookups, [
        ['a' * 64],
        ['a' * 64],
      ]);
    },
  );

  test(
    '500 unresolved replies plus 600 pause history until lookup succeeds',
    () async {
      final directory = await Directory.systemTemp.createTemp('buzz-roots');
      addTearDown(() => directory.delete(recursive: true));
      final session = _GrantRelay();
      final container = _containerWithSavedPages(session, directory);
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();
      final run = BackgroundRefresh(
        prepare: () async => true,
        refresh: notifier.refreshForBackgroundRun,
      );
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      NostrEvent reply(int n) => NostrEvent(
        id: (n + 10000).toRadixString(16).padLeft(64, '0'),
        pubkey: 'another',
        createdAt: now,
        kind: 9,
        tags: [
          ['h', _channelA],
          ['e', n.toRadixString(16).padLeft(64, '0'), '', 'reply'],
        ],
        content: 'reply',
        sig: '',
      );
      session.failedLookups.addAll([1, 2, 4]);
      session.recentMessages = [for (var i = 0; i < 500; i++) reply(i)];
      expect(await run.run(), BackgroundRefreshOutcome.incomplete);
      session.recentMessages = [for (var i = 500; i < 1100; i++) reply(i)];
      expect(await run.run(), BackgroundRefreshOutcome.incomplete);
      expect(session.history, hasLength(2));

      expect(await run.run(), BackgroundRefreshOutcome.incomplete);
      expect(session.history, hasLength(2));
      expect(session.lookups.map((ids) => ids.length), [500, 1000, 1000, 100]);
      expect(
        session.lookups.skip(2).expand((ids) => ids).toSet(),
        hasLength(1100),
      );
      session.recentMessages = [];
      expect(await run.run(), BackgroundRefreshOutcome.completed);
      expect(session.history, hasLength(3));
      expect(session.lookups, hasLength(5));
      expect(
        session.lookups.last,
        session.lookups[3],
        reason: 'retry only the failed batch',
      );
    },
  );

  test('resume checks senders only for retained unread messages', () async {
    final session = _GrantRelay();
    final container = _buildContainer(
      session: session,
      overrides: [
        _testPubkeyProvider.overrideWith(_ActivityPubkey.new),
        quietAgentScopesProvider.overrideWith(_NamedForAgents.new),
        knownAgentPubkeysProvider.overrideWithValue({}),
      ],
    );
    addTearDown(container.dispose);
    await container.read(channelsProvider.future);
    final notifier = container.read(channelsProvider.notifier);
    await notifier.waitForUnreadCatchUp();
    final lifecycle =
        container.read(appLifecycleProvider.notifier)
            as _FakeAppLifecycleNotifier;
    lifecycle.pause();
    final run = BackgroundRefresh(
      prepare: () async => true,
      refresh: notifier.refreshForBackgroundRun,
    );
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    NostrEvent message(int i) => NostrEvent(
      id: i.toRadixString(16).padLeft(64, '0'),
      pubkey: (i + 5000).toRadixString(16).padLeft(64, '0'),
      createdAt: now - 3 + i ~/ 400,
      kind: 9,
      tags: [
        ['h', _channelA],
      ],
      content: 'post',
      sig: '',
    );
    for (var start = 0; start < 1200; start += 400) {
      session.recentMessages = [
        for (var i = start; i < start + 400; i++) message(i),
      ];
      expect(await run.run(), BackgroundRefreshOutcome.completed);
    }
    lifecycle.resume();
    final quiet = container.read(quietAgentMessagesProvider);
    // The lifecycle dispatch must be free to start reconnect first.
    expect(
      quiet.unknownSenders(
        message(1199),
        channelType: 'stream',
        markRequested: false,
      ),
      [message(1199).pubkey],
    );
    await Future<void>.delayed(Duration.zero);
    expect(quiet.unknownSenders(message(0), channelType: 'stream'), [
      message(0).pubkey,
    ]);
    expect(quiet.unknownSenders(message(1199), channelType: 'stream'), isEmpty);
  });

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
