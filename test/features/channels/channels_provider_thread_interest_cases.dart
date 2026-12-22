part of 'channels_provider_test.dart';

class _CountingPrefsStore extends InMemorySharedPreferencesStore {
  _CountingPrefsStore() : super.empty();

  final writesByKey = <String, int>{};

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    writesByKey.update(key, (n) => n + 1, ifAbsent: () => 1);
    return super.setValue(valueType, key, value);
  }
}

class _RootLookupRelay extends _FakeRelaySession {
  _RootLookupRelay(
    List<NostrEvent> messages, {
    Map<String, String> channelTypes = const {_channelA: 'stream'},
  }) : super(
         recentMessages: messages,
         memberships: [
           for (final id in channelTypes.keys) _membership(id, 'me'),
         ],
         metadata: [
           for (final MapEntry(key: id, value: type) in channelTypes.entries)
             _meta(id: id, name: 'chat-${id[0]}', channelType: type),
         ],
       );
  int attempts = 0;
  int otherQueries = 0;
  bool fail = false;

  /// While set, a root lookup waits for it before it answers.
  Completer<void>? hold;
  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (filters.isNotEmpty &&
        filters.every(
          (f) => f.ids != null && f.authors?.contains('me') == true,
        )) {
      attempts++;
      await hold?.future;
      if (fail) throw RelayException(503, '{"error":"query timed out"}');
      return [
        for (final filter in filters)
          for (final id in filter.ids!)
            if (id.startsWith('a'))
              NostrEvent(
                id: id,
                pubkey: 'me',
                createdAt: 1,
                kind: 9,
                tags: [
                  ['h', filter.tags['#h']!.single],
                ],
                content: 'old root',
                sig: '',
              ),
      ];
    }
    otherQueries++;
    return super.queryRelay(filters, timeout: timeout);
  }
}

class _QuietScopes extends QuietAgentScopesNotifier {
  @override
  QuietAgentScopes build() => QuietAgentScopes.none;

  void set(QuietAgentScopes scopes) => state = scopes;
}

void _threadInterestCases() {
  for (final named in [false, true]) {
    _testWithClock(
      'a reply admitted by the root lookup is classified after it: '
      '${named ? 'a channel named meanwhile quiets an agent' : 'an agent counts outside named channels'}',
      (clock) {
        final reply = NostrEvent(
          id: 'reply-a',
          pubkey: 'scout',
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          kind: 9,
          tags: [
            ['h', _channelA],
            ['e', 'a' * 64, '', 'reply'],
          ],
          content: 'step done',
          sig: '',
        );
        final relay = _RootLookupRelay([reply])..hold = Completer<void>();
        final container = _buildContainer(
          session: relay,
          overrides: [
            quietAgentScopesProvider.overrideWith(_QuietScopes.new),
            knownAgentPubkeysProvider.overrideWithValue({'scout'}),
          ],
        );
        addTearDown(container.dispose);
        container.read(channelsProvider);
        clock.flushMicrotasks();
        expect(relay.attempts, 1, reason: 'the root lookup is in flight');
        if (named) {
          (container.read(quietAgentScopesProvider.notifier) as _QuietScopes)
              .set(
                QuietAgentScopes.of(const [
                  QuietAgentConversation.channel(_channelA),
                ]),
              );
          // The change lands while the lookup is still out (the app's
          // widgets read the classifier), so there is no recorded reply for
          // it to prune.
          container.read(quietAgentMessagesProvider);
          clock.flushMicrotasks();
        }
        relay.hold!.complete();
        clock.flushMicrotasks();
        final observed = container
            .read(channelsProvider.notifier)
            .observedUnreadEventsByChannel[_channelA]?['reply-a'];
        expect(observed, named ? isNull : isNotNull);
      },
    );
  }
  for (final unavailable in ['connected', 'background', 'offline']) {
    _testWithClock(
      'root lookup retries the original replies after the unread cursor advances and remembers successful misses: $unavailable',
      (clock) {
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final events = [
          for (final prefix in ['a', 'b'])
            NostrEvent(
              id: 'reply-$prefix',
              pubkey: 'alice',
              createdAt: now,
              kind: 9,
              tags: [
                ['h', _channelA],
                ['e', prefix * 64, '', 'reply'],
              ],
              content: 'reply',
              sig: '',
            ),
        ];
        final relay = _RootLookupRelay(events)..fail = true;
        final container = _buildContainer(session: relay);
        addTearDown(container.dispose);
        container.read(channelsProvider);
        clock.flushMicrotasks();
        expect(relay.attempts, 1);
        final notifier = container.read(channelsProvider.notifier);
        if (unavailable == 'offline') {
          relay.setStatus(SessionStatus.disconnected);
        }
        if (unavailable == 'background') {
          (container.read(appLifecycleProvider.notifier)
                  as _FakeAppLifecycleNotifier)
              .pause();
        }
        relay.fail = false;
        relay.recentMessages = [];
        final previousQueries = relay.otherQueries;
        clock.elapse(const Duration(seconds: 10));
        if (unavailable != 'connected') {
          expect(relay.attempts, 1);
          return;
        }
        expect(relay.otherQueries, previousQueries);
        expect(relay.attempts, 2);
        expect(
          notifier
              .observedUnreadEventsByChannel[_channelA]?['reply-a']
              ?.activityEvent,
          isNotNull,
        );
        relay.recentMessages = events;
        unawaited(notifier.refresh());
        clock.flushMicrotasks();
        expect(relay.attempts, 2);
      },
    );
  }
  _testWithClock('a root lookup retry skips a reply that passed the cutoff', (
    async,
  ) {
    int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final from = now();
    final reply = NostrEvent(
      id: 'reply-a',
      pubkey: 'alice',
      // Inside the cutoff at the first lookup, and past it two seconds on.
      createdAt: readStateFloor(from) + 2,
      kind: 9,
      tags: [
        ['h', _channelA],
        ['e', 'a' * 64, '', 'reply'],
      ],
      content: 'reply',
      sig: '',
    );
    final relay = _RootLookupRelay([reply])..fail = true;
    final container = _buildContainer(
      session: relay,
      overrides: [
        // An idle screen publishes the floor once an hour.
        readStateProvider.overrideWith(
          () => _FixedReadState(
            ReadStateState(
              isReady: true,
              pubkey: 'me',
              contexts: const {},
              version: 1,
              retentionFloor: readStateFloor(from) - 3600,
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(channelsProvider);
    async.flushMicrotasks();
    expect(relay.attempts, 1);
    relay.fail = false;
    relay.recentMessages = [];
    // The cutoff reads the wall clock, so wait for it to pass the reply.
    while (now() < from + 2) {
      sleep(const Duration(milliseconds: 20));
    }
    async.elapse(const Duration(seconds: 10));
    expect(relay.attempts, 1);
    expect(
      container
          .read(channelsProvider.notifier)
          .observedUnreadEventsByChannel[_channelA]?['reply-a'],
      isNull,
    );
  });

  test('one catch-up judges every post by its own channel: mentions, mutes, '
      'thread follows, and replies to the reader\'s older posts', () async {
    const stream = _channelA;
    const mutedStream = _channelB;
    const dm = _channelD;
    const mutedDm = _channelE;
    const opened = '66666666-6666-4666-8666-666666666666';
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // The lookup answers for IDs that start with `a`: the reader's own posts,
    // older than this window. Any other root is someone else's thread.
    String mine(int n) => 'a${'$n' * 63}';
    final theirs = 'b' * 64;
    final unfollowed = {mine(2), mine(4), mine(5), mine(6)};
    NostrEvent post(
      String id,
      String channel,
      int age, {
      String? replyTo,
      List<List<String>> tags = const [],
    }) => NostrEvent(
      id: id,
      pubkey: 'alice',
      createdAt: now - age,
      kind: 9,
      tags: [
        ['h', channel],
        // Mixed case: thread IDs are compared in lower case.
        if (replyTo != null) ['e', replyTo.toUpperCase(), '', 'root'],
        if (replyTo != null) ['e', replyTo, '', 'reply'],
        ...tags,
      ],
      content: id,
      sig: '',
    );
    const mention = [
      ['p', 'ME'],
    ];
    const broadcast = [
      ['broadcast', '1'],
    ];
    // In each chat the newest posts are ones that must not count, so the
    // chat's latest time shows whether one was recorded anyway.
    final events = [
      post('plain', stream, 50),
      post('mention', stream, 49, tags: mention),
      post(
        'workflow owner',
        stream,
        48,
        tags: const [
          ['p', 'me', '', 'owner'],
          ['buzz:workflow', 'true'],
        ],
      ),
      post('reply to mine', stream, 47, replyTo: mine(1)),
      post(
        'broadcast reply to mine',
        stream,
        46,
        replyTo: mine(3),
        tags: broadcast,
      ),
      post('reply to mine, unfollowed', stream, 20, replyTo: mine(2)),
      post('reply to theirs', stream, 19, replyTo: theirs),
      post(
        'quiet reply to mine',
        stream,
        18,
        replyTo: mine(1),
        tags: const [
          ['audience', 'agents'],
        ],
      ),
      post('muted: reply to mine', mutedStream, 50, replyTo: mine(1)),
      post('muted: mention', mutedStream, 49, tags: mention),
      post(
        'muted: reply to mine, unfollowed',
        mutedStream,
        20,
        replyTo: mine(4),
      ),
      post('muted: plain', mutedStream, 19),
      post('dm: plain', dm, 50),
      post('dm: reply to mine, unfollowed', dm, 40, replyTo: mine(5)),
      post('dm: reply to theirs', dm, 20, replyTo: theirs),
      post('muted dm: reply to mine', mutedDm, 50, replyTo: mine(1)),
      post(
        'muted dm: reply to mine, unfollowed',
        mutedDm,
        20,
        replyTo: mine(6),
      ),
      post('opened: plain', opened, 50),
      post('opened: reply to mine', opened, 20, replyTo: mine(1)),
    ];
    final relay =
        _RootLookupRelay(
            events,
            channelTypes: const {
              stream: 'stream',
              mutedStream: 'stream',
              dm: 'dm',
              mutedDm: 'dm',
              opened: 'stream',
            },
          )
          ..hold = Completer<void>()
          // Leaves each chat's latest time to what the catch-up records.
          ..latestBatchError = RelayException(
            503,
            '{"error":"query timed out"}',
          );
    final reads = _ReadyReadState();
    final container = _buildContainer(
      session: relay,
      mutes: _TestMutes(initiallyMuted: {mutedStream, mutedDm}),
      follows: _TestFollows(),
      overrides: [readStateProvider.overrideWith(() => reads)],
    );
    addTearDown(container.dispose);
    (container.read(threadFollowsProvider.notifier) as _TestFollows).choose(
      unfollowed: unfollowed,
    );
    final channels = container.listen(channelsProvider, (_, _) {});
    await container.read(channelsProvider.future);
    await _settle();
    expect(relay.attempts, 1);

    final notifier = container.read(channelsProvider.notifier);
    // What each counted post is: (thread root, mention or DM, adds the
    // attention dot, listed in Activity).
    Map<String, Map<String, (String?, bool, bool, bool)>> unread() => {
      for (final MapEntry(key: channel, value: byId)
          in notifier.observedUnreadEventsByChannel.entries)
        if (byId.isNotEmpty)
          channel: {
            for (final observed in byId.values)
              observed.id: (
                observed.rootId,
                observed.highPriority,
                observed.attention,
                observed.activityEvent != null,
              ),
          },
    };
    Map<String, int?> latest() => {
      for (final channel in channels.read().requireValue)
        channel.id: switch (channel.lastMessageAt) {
          final at? => now - at.millisecondsSinceEpoch ~/ 1000,
          null => null,
        },
    };
    const ordinary = (null, false, false, false);
    const mentioned = (null, true, true, true);
    // Before the lookup answers, a reply to an older post is in no thread
    // the reader is known to be in.
    expect(unread(), {
      stream: {
        'plain': ordinary,
        'mention': mentioned,
        'workflow owner': ordinary,
        'broadcast reply to mine': ordinary,
      },
      mutedStream: {'muted: mention': mentioned},
      dm: {'dm: plain': mentioned},
      opened: {'opened: plain': ordinary},
    });
    expect(latest(), {
      stream: 46,
      mutedStream: 49,
      dm: 50,
      mutedDm: null,
      opened: 50,
    });

    // The reader opens one chat while the lookup is out.
    reads.read({opened: now});
    relay.hold!.complete();
    await _settle();

    (String?, bool, bool, bool) threadReply(String root) =>
        (root, false, true, true);
    expect(unread(), {
      stream: {
        'plain': ordinary,
        'mention': mentioned,
        'workflow owner': ordinary,
        'reply to mine': threadReply(mine(1)),
        // Also sent to the channel, so it is read like a top-level post.
        'broadcast reply to mine': mentioned,
      },
      mutedStream: {
        'muted: mention': mentioned,
        'muted: reply to mine': threadReply(mine(1)),
      },
      dm: {
        'dm: plain': mentioned,
        // An unfollow quiets a DM's thread only while the DM is muted.
        'dm: reply to mine, unfollowed': (mine(5), true, true, true),
      },
      mutedDm: {'muted dm: reply to mine': (mine(1), true, true, true)},
      opened: {'opened: plain': ordinary},
    });
    expect(latest(), {
      stream: 46,
      mutedStream: 49,
      dm: 40,
      mutedDm: 50,
      opened: 50,
    });
    expect(
      [
        for (final event in notifier.observedActivityEvents(
          channels.read().requireValue,
        ))
          event.id,
      ],
      unorderedEquals([
        'mention',
        'reply to mine',
        'broadcast reply to mine',
        'muted: mention',
        'muted: reply to mine',
        'dm: plain',
        'dm: reply to mine, unfollowed',
        'muted dm: reply to mine',
      ]),
    );
  });

  test('unread catch-up saves own thread interest once per batch', () async {
    const self = 'me';
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    String hexId(String prefix, int i) =>
        '$prefix${i.toRadixString(16).padLeft(63, '0')}';
    final replyRoots = [for (var i = 0; i < 40; i++) hexId('a', i)];
    final ownRoots = [for (var i = 0; i < 10; i++) hexId('b', i)];
    final session = _FakeRelaySession(
      memberships: [_membership(_channelA, self)],
      metadata: [_meta(id: _channelA, name: 'general')],
      recentMessages: [
        for (final (i, root) in replyRoots.indexed)
          NostrEvent(
            id: hexId('c', i),
            pubkey: self,
            createdAt: now - 600 + i,
            kind: 9,
            tags: [
              ['h', _channelA],
              ['e', root, '', 'root'],
              ['e', root, '', 'reply'],
            ],
            content: 'reply $i',
            sig: '',
          ),
        for (final (i, root) in ownRoots.indexed)
          NostrEvent(
            id: root,
            pubkey: self,
            createdAt: now - 300 + i,
            kind: 9,
            tags: const [
              ['h', _channelA],
            ],
            content: 'root $i',
            sig: '',
          ),
      ],
    );
    final store = _CountingPrefsStore();
    SharedPreferencesStorePlatform.instance = store;
    SharedPreferences.resetStatic();
    addTearDown(() {
      SharedPreferences.resetStatic();
      SharedPreferences.setMockInitialValues({});
    });
    final prefs = await SharedPreferences.getInstance();
    final container = _buildContainer(
      session: session,
      overrides: [savedPrefsProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);

    await container.read(channelsProvider.future);
    await _settle();

    const participated = 'buzz-thread-participation.v1:me';
    const authored = 'buzz-thread-authored.v1:me';
    Set<String> saved(String key) => {
      ...(jsonDecode(prefs.getString(key)!) as List).cast<String>(),
    };
    expect(saved(participated), replyRoots.toSet());
    expect(saved(authored), ownRoots.toSet());
    expect(store.writesByKey['flutter.$participated'], 1);
    expect(store.writesByKey['flutter.$authored'], 1);
  });
}
