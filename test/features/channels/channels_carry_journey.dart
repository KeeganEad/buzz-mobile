part of 'channels_sync_journey_test.dart';

class _HeldActivity extends ActivityNotifier {
  final first = Completer<HomeFeedResponse>();
  @override
  Future<HomeFeedResponse> build() => first.future;
}

void _carryJourneys() {
  List<NostrEvent> member(FakeRelay relay, String id) => [
    relay.sign(
      kind: 39002,
      tags: [
        ['d', id],
        ['p', relay.pubkey],
      ],
    ),
    relay.sign(
      kind: 39000,
      tags: [
        ['d', id],
        ['name', id],
        ['t', 'stream'],
        ['public'],
      ],
    ),
  ];

  test(
    'carry evidence waits for the first Activity result after Home settles',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        final relay = FakeRelay();
        relay.seed(member(relay, _channel));
        final activity = _HeldActivity();
        final container = ProviderContainer(
          overrides: [
            ...relay.overrides,
            savedPrefsProvider.overrideWithValue(prefs),
            activityProvider.overrideWith(() => activity),
          ],
        );
        addTearDown(container.dispose);
        container.listen(channelsProvider, (_, _) {});
        async.elapse(const Duration(seconds: 1));
        final source = container.read(buzzV1CarrySourceProvider);
        expect(source.evidenceReady, isTrue);
        container.listen(activityProvider, (_, _) {});
        expect(source.evidenceReady, isFalse);
        activity.first.complete(
          HomeFeedResponse(
            mentions: [],
            needsAction: [],
            activity: [],
            agentActivity: [],
          ),
        );
        async.flushMicrotasks();
        expect(source.evidenceReady, isTrue);
      });
    },
  );

  test('mute controls save opposite edits before the cutoff', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    BuzzV1ActivitySwitch.debugEnabledOverride = true;
    addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
    final root = Directory.systemTemp.createTempSync('activity-edits-');
    addTearDown(() => root.deleteSync(recursive: true));
    final relay = FakeRelay();
    final discovery = Completer<BuzzV1Support>();
    final container = ProviderContainer(
      overrides: [
        ...relay.overrides,
        communityListProvider.overrideWithBuild(
          (ref, notifier) async => [
            Community.create(
              name: 'Test',
              relayUrl: 'https://relay.test',
              nsec: relay.keys.nsec,
            ),
          ],
        ),
        buzzV1DiscoveryProvider.overrideWithValue(
          (origin, {canSend}) => discovery.future,
        ),
        outboxDirectoryLookupProvider.overrideWithValue(() async => root),
        savedPrefsProvider.overrideWithValue(prefs),
      ],
    );
    addTearDown(container.dispose);
    final key = activityStorageKey(relay.pubkey, 'https://relay.test');
    final edits = container.read(activityMuteEditsProvider(key));
    container.listen(channelMutesProvider, (_, _) {});
    await edits.flush();
    await container.read(communityListProvider.future);
    final controls = container.read(channelMutesProvider.notifier);
    controls.muteChannel(_channel);
    controls.unmuteChannel(_channel);
    expect(edits.hasWork, isTrue);
    await edits.firstSaved();
    final reopened = ActivityMuteEdits(prefs, key, () async => root);
    expect(await reopened.savedBatch(), isEmpty);
    reopened.resolveDiscovery(true);
    final batch = await reopened.savedBatch();
    final first = batch.single;
    expect((first.channelId, first.muted), (_channel, true));
    expect(
      await reopened.checkpointBatch(batch, [IntentOutcome.applied]),
      isTrue,
    );
    final second = (await reopened.firstSaved())!;
    expect((second.channelId, second.muted), (_channel, false));
  });

  for (final mode in [
    'remute after recovery',
    'local removal after recovery',
    'roster removal after recovery',
    'empty',
    'post',
    'live',
    'retry',
    'home',
    'remute',
    'quiet',
    'self',
    'marked',
    'read thread',
    'unread thread',
    'late follow',
    'deep follow',
    'late deletion',
    'mention',
    'reconnect',
    'retry page',
    'deletions',
    'during',
    'after',
  ]) {
    final restart = mode.endsWith('after recovery');
    final hasPost = mode != 'empty';
    test('carry recovers only the unmuted channel ($mode)', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        final relay = FakeRelay();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final thread = mode.endsWith(' thread');
        final laterFollow = mode.endsWith(' follow');
        final root = 'a' * 64;
        final mention = relay.sign(
          kind: 9,
          createdAt: now - 2,
          tags: [
            ['h', _channel],
            ['p', relay.pubkey],
          ],
        );
        final recovered = relay.sign(
          kind: 9,
          createdAt: now - 5,
          content: 'hello',
          tags: [
            ['h', _channel],
            if (laterFollow) ...[
              ['e', root, '', 'root'],
              ['e', root, '', 'reply'],
            ],
          ],
        );
        final withMention = mode == 'marked' || mode == 'mention';
        relay.seed([
          for (final id in [_channel, _added, _third]) ...member(relay, id),
          if (mode == 'deletions')
            for (var i = 0; i < 1000; i++)
              relay.sign(
                kind: 9,
                author: relay.keys,
                createdAt: now - 1,
                content: 'self $i',
                tags: [
                  ['h', _channel],
                ],
              ),
          if (mode == 'deep follow' ||
              restart ||
              withMention ||
              [
                'home',
                'quiet',
                'self',
                'deletions',
                'reconnect',
                'retry page',
              ].contains(mode))
            for (var i = 0; i < (withMention ? 999 : 1000); i++)
              relay.sign(
                kind: mode == 'deletions' ? 5 : 9,
                author:
                    mode == 'deep follow' ||
                        restart ||
                        withMention ||
                        ['self', 'reconnect', 'retry page'].contains(mode)
                    ? relay.keys
                    : null,
                createdAt: now - 1,
                content: 'quiet $i',
                tags: [
                  ['h', _channel],
                  if (mode == 'quiet') ['audience', 'agents'],
                ],
              ),
          if (!restart && hasPost && mode != 'live') recovered,
        ]);
        final auth = _HeldHeaders();
        addTearDown(auth.dispose);
        final container = ProviderContainer(
          overrides: [
            ...relay.overrides,
            if (mode == 'remute')
              hostedRelayAuthProvider.overrideWithValue(auth),
            channelMutesProvider.overrideWith(_Mutes.new),
            savedPrefsProvider.overrideWithValue(prefs),
          ],
        );
        addTearDown(container.dispose);
        final mutes = container.read(channelMutesProvider.notifier);
        container.read(readStateProvider);
        async.elapse(const Duration(milliseconds: 100));
        container
            .read(readStateProvider.notifier)
            .markContextRead(_channel, now - 10);
        if (laterFollow) {
          unawaited(
            container
                .read(readStateProvider.notifier)
                .setThreadFollow(_channel, root, false),
          );
          async.flushMicrotasks();
        }
        if (thread) {
          final marks = container.read(readStateProvider.notifier);
          unawaited(marks.setThreadFollow(_channel, root, true));
          if (mode == 'read thread') {
            marks.markContextRead(threadContextKey(root), now, explicit: true);
          }
          async.flushMicrotasks();
        }
        mutes.muteChannel(_channel);
        expect(
          mutedChannelIdsOf(container.read(channelMutesProvider)),
          contains(_channel),
        );
        container.listen(channelsProvider, (_, _) {});
        async.elapse(const Duration(seconds: 1));
        final list = container.read(channelsProvider.notifier);
        final carry = container.read(buzzV1CarrySourceProvider);
        expect(carry.evidenceReady, isTrue);
        expect(list.hasCompleteUnreadWindow(_added), isTrue);
        if (thread) {
          relay.seed([
            for (var i = 0; i < 1000; i++)
              relay.sign(
                kind: 9,
                createdAt: now - 1,
                content: 'reply $i',
                tags: [
                  ['h', _channel],
                  ['e', root, '', 'root'],
                  ['e', root, '', 'reply'],
                ],
              ),
          ]);
        }
        if (withMention) {
          relay.seed([mention]);
          if (mode == 'marked') {
            container
                .read(readStateProvider.notifier)
                .markContextRead(
                  msgContextKey(mention.id),
                  mention.createdAt,
                  explicit: true,
                );
          }
        }
        if (mode == 'live') {
          relay.deliver(
            relay.sign(
              kind: 9,
              createdAt: now,
              content: 'incoming',
              tags: [
                ['h', _channel],
              ],
            ),
          );
          async.elapse(const Duration(milliseconds: 100));
        }
        if (mode == 'retry') {
          relay.failQuery((f) => f['kinds']?.contains(9) == true);
        }
        if (mode == 'remute') {
          final count = relay.queries.length;
          auth.hold = Completer<void>();
          mutes.unmuteChannel(_channel);
          expect(carry.evidenceReady, isFalse);
          async.flushMicrotasks();
          expect(auth.waiting, isTrue);
          mutes.muteChannel(_channel);
          auth.hold!.complete();
          async.flushMicrotasks();
          expect(relay.queries, hasLength(count));
          expect(carry.evidenceReady, isTrue);
          return;
        }
        if (mode == 'home') {
          mutes.unmuteChannel(_channel);
          relay.drop();
          async.elapse(const Duration(seconds: 3));
          expect(list.observedUnreadEventsByChannel[_channel], hasLength(1000));
          final count = relay.queries.length;
          expect(carry.evidenceReady, isTrue);
          expect(
            carry
                .inputs()
                .channels
                .firstWhere((c) => c.id == _channel)
                .rowUnread,
            isTrue,
          );
          async.elapse(const Duration(milliseconds: 100));
          expect(relay.queries, hasLength(count));
          return;
        }
        if (mode == 'reconnect') {
          mutes.unmuteChannel(_channel);
          relay.drop();
          async.elapse(const Duration(seconds: 3));
        }
        if (mode == 'retry page') {
          relay.failQuery((f) => f['before_id'] != null);
        }
        final before = relay.queries.length;
        final hold = relay.holdQuery();
        if (mode != 'reconnect') mutes.unmuteChannel(_channel);
        expect(carry.evidenceReady, !hasPost || mode == 'late follow');
        async.elapse(const Duration(milliseconds: 100));
        expect(carry.evidenceReady, !hasPost || mode == 'late follow');
        expect(list.hasCompleteUnreadWindow(_added), isTrue);
        void traffic() {
          relay.deliver(
            relay.sign(
              kind: 9,
              createdAt: now,
              content: 'unrelated',
              tags: [
                ['h', _third],
              ],
            ),
          );
          async.elapse(const Duration(milliseconds: 100));
        }

        if (mode == 'during') traffic();
        hold.complete();
        if (mode == 'retry' || mode == 'retry page') {
          async.elapse(const Duration(seconds: 1));
          expect(container.read(unreadHistoryIncompleteProvider), isFalse);
          expect(list.hasCompleteUnreadWindow(_added), isTrue);
          expect(carry.evidenceReady, isFalse);
        }
        expect(list.unreadCatchUpSettled, isTrue);
        async.elapse(const Duration(seconds: 1));
        if (mode == 'deletions') {
          // A full page in both streams needs three requests, split over
          // two passes. Neither full page proves that the channel is read.
          expect(relay.queries.skip(before), hasLength(2));
          expect(carry.evidenceReady, isFalse);
          async.elapse(const Duration(seconds: 1));
          expect(relay.queries.skip(before), hasLength(3));
        }
        if (restart) {
          expect(carry.evidenceReady, isTrue);
          expect(
            carry
                .inputs()
                .channels
                .firstWhere((c) => c.id == _channel)
                .rowUnread,
            isFalse,
          );
          final remute = mode.startsWith('remute');
          final history = CarryHistoryReader();
          if (remute) {
            mutes.muteChannel(_channel);
          } else {
            // Keep the channel unmuted. The departure alone must retire
            // the exhausted history before the next roster is installed.
            expect(history.ready(list), isFalse);
            async.elapse(const Duration(seconds: 1));
            if (!history.ready(list)) async.elapse(const Duration(seconds: 1));
            expect(history.ready(list), isTrue);
            expect(history.events(_channel), isNotNull);
            final local = mode.startsWith('local');
            relay.stored.removeWhere(
              (e) => e.kind == 39002 && e.getTagValue('d') == _channel,
            );
            if (local) {
              list.noteConfirmedRemoval(_channel);
              relay.failQuery(
                (f) =>
                    f.containsKey('#p') && (f['kinds'] as List).contains(39002),
              );
            }
            var failed = false;
            unawaited(
              list.fetchFresh().then<void>(
                (_) {},
                onError: (Object e) {
                  failed = true;
                },
              ),
            );
            async.flushMicrotasks();
            expect(failed, local);
            if (!local) {
              expect(list.channelById(_channel)?.isMember, isNot(true));
            }
            relay.seed([member(relay, _channel).first]);
          }
          relay.seed([
            relay.sign(
              kind: 9,
              createdAt: now,
              content: 'unread',
              tags: [
                ['h', _channel],
              ],
            ),
            relay.sign(
              kind: 9,
              author: relay.keys,
              createdAt: now + 1,
              content: 'preview',
              tags: [
                ['h', _channel],
              ],
            ),
          ]);
          if (remute) {
            relay.drop();
            async.elapse(const Duration(seconds: 3));
            mutes.unmuteChannel(_channel);
          } else {
            var joined = false;
            unawaited(
              list.installConfirmedJoin(_channel).then((ok) {
                joined = ok;
              }),
            );
            async.elapse(const Duration(seconds: 3));
            expect(joined, isTrue);
            expect(history.ready(list), isTrue);
            expect(history.events(_channel), isNull);
          }
          if (!carry.evidenceReady) async.elapse(const Duration(seconds: 1));
          expect(carry.evidenceReady, isTrue);
          expect(
            carry
                .inputs()
                .channels
                .firstWhere((c) => c.id == _channel)
                .rowUnread,
            isTrue,
          );
          return;
        }
        if (laterFollow) {
          expect(carry.evidenceReady, isTrue);
          final prior = carry.inputs().channels.firstWhere(
            (c) => c.id == _channel,
          );
          expect(prior.attention || prior.rowUnread, isFalse);
          final held = relay.holdQuery();
          unawaited(
            container
                .read(readStateProvider.notifier)
                .setThreadFollow(_channel, root, true),
          );
          async.flushMicrotasks();
          expect(carry.evidenceReady, isFalse);
          held.complete();
          async.elapse(const Duration(seconds: 2));
          if (!carry.evidenceReady) async.elapse(const Duration(seconds: 1));
          expect(carry.evidenceReady, isTrue);
          final next = carry.inputs().channels.firstWhere(
            (c) => c.id == _channel,
          );
          expect(next.attention || next.rowUnread, isTrue);
          return;
        }
        if (mode == 'late deletion') {
          expect(carry.evidenceReady, isTrue);
          expect(
            carry
                .inputs()
                .channels
                .firstWhere((c) => c.id == _channel)
                .rowUnread,
            isTrue,
          );
          relay.deliver(
            relay.sign(
              kind: 5,
              createdAt: now,
              tags: [
                ['h', _channel],
                ['e', recovered.id],
              ],
            ),
          );
          async.elapse(const Duration(milliseconds: 100));
          expect(carry.evidenceReady, isTrue);
          expect(
            carry
                .inputs()
                .channels
                .firstWhere((c) => c.id == _channel)
                .rowUnread,
            isFalse,
          );
          return;
        }
        if (mode == 'after') traffic();
        expect(carry.evidenceReady, isTrue);
        final row = carry.inputs().channels.firstWhere((c) => c.id == _channel);
        if (mode == 'unread thread') {
          expect(row.attention || row.rowUnread, isTrue);
        } else {
          expect(row.rowUnread, hasPost && mode != 'mention');
        }
        if (withMention) expect(row.attention, mode == 'mention');
        expect(list.observedUnreadEventsByChannel[_channel], isNull);
        expect(list.hasCompleteUnreadWindow(_added), isTrue);
        final filters = relay.queries.skip(before).expand((batch) => batch);
        if (mode == 'retry page' || mode == 'reconnect') {
          final pages = filters.where((f) => f['kinds']?.contains(9) == true);
          expect(
            filters.where((f) => f['kinds']?.contains(5) == true),
            hasLength(1),
          );
          expect(pages.last['before_id'], isNotNull);
          if (mode == 'retry page') {
            expect(pages.first['before_id'], isNull);
            expect(pages.elementAt(1), pages.last);
          }
        }
        if (mode == 'deletions') {
          expect(
            filters.where(
              (f) => f['kinds']?.contains(5) == true && f['before_id'] != null,
            ),
            hasLength(1),
          );
        }
        expect(
          filters.where((f) => f['kinds']?.contains(39002) == true),
          isEmpty,
        );
        expect(
          [
            for (final f in filters)
              if (f['kinds']?.contains(9) == true) ...f['#h'],
          ],
          [
            if (hasPost) _channel,
            if (mode == 'retry page') _channel,
            if ([
              'retry',
              'reconnect',
              'self',
              'deletions',
              'marked',
              'read thread',
              'retry page',
            ].contains(mode))
              _channel,
          ],
        );
      });
    });
  }
  for (final mode in ['timeout', 'remute', 'in flight', 'read mention']) {
    test(
      'carry keeps resolved channels during a continuation ($mode)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        fakeAsync((async) {
          final relay = FakeRelay();
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final mention = relay.sign(
            kind: 9,
            createdAt: now - 2,
            tags: [
              ['h', _channel],
              ['p', relay.pubkey],
            ],
          );
          relay.seed([
            for (final id in [_channel, _added]) ...[
              ...member(relay, id),
              relay.sign(
                kind: 9,
                createdAt: now - 5,
                tags: [
                  ['h', id],
                ],
              ),
              if (id == _added || mode == 'read mention')
                for (var i = 0; i < (id == _added ? 1000 : 999); i++)
                  relay.sign(
                    kind: 9,
                    createdAt: now - 1,
                    author: relay.keys,
                    content: 'self $i',
                    tags: [
                      ['h', id],
                    ],
                  ),
            ],
          ]);
          final auth = _HeldHeaders();
          addTearDown(auth.dispose);
          final container = ProviderContainer(
            overrides: [
              ...relay.overrides,
              hostedRelayAuthProvider.overrideWithValue(auth),
              channelMutesProvider.overrideWith(_Mutes.new),
              savedPrefsProvider.overrideWithValue(prefs),
            ],
          );
          addTearDown(container.dispose);
          final mutes = container.read(channelMutesProvider.notifier);
          final marks = container.read(readStateProvider.notifier);
          async.elapse(const Duration(milliseconds: 100));
          for (final id in [_channel, _added]) {
            marks.markContextRead(id, now - 10);
            mutes.muteChannel(id);
          }
          container.listen(channelsProvider, (_, _) {});
          async.elapse(const Duration(seconds: 1));
          final carry = container.read(buzzV1CarrySourceProvider);
          expect(carry.evidenceReady, isTrue);
          if (mode == 'read mention') relay.seed([mention]);
          final recovery = <Map<String, dynamic>>[];
          var start = relay.queries.length;
          mutes.unmuteChannel(_channel);
          mutes.unmuteChannel(_added);
          final response = mode == 'in flight' ? relay.holdQuery() : null;
          if (mode == 'timeout') {
            relay.failQuery((f) => f['before_id'] != null);
          } else if (response == null) {
            auth.skip = 1;
            auth.hold = Completer<void>();
          }
          expect(carry.evidenceReady, isFalse);
          async.elapse(const Duration(seconds: 1));
          if (mode == 'timeout') {
            recovery.addAll(relay.queries.skip(start).expand((batch) => batch));
            relay.seed(member(relay, _third));
            relay.deliver(
              relay.sign(
                kind: EventKind.memberAddedNotification,
                tags: [
                  ['p', relay.pubkey],
                  ['h', _third],
                ],
              ),
            );
            async.elapse(const Duration(seconds: 3));
            expect(
              container.read(channelsProvider).requireValue.map((c) => c.id),
              contains(_third),
            );
            unawaited(marks.setThreadFollow(_third, 'b' * 64, true));
            async.elapse(const Duration(seconds: 2));
            expect(container.read(readStateProvider).threadFollows, isNotEmpty);
            // Exclude Home's own catch-up for the membership and follow.
            start = relay.queries.length;
            expect(carry.evidenceReady, isFalse);
          } else if (response != null) {
            mutes.muteChannel(_added);
            response.complete();
          } else {
            expect(auth.waiting, isTrue);
            if (mode == 'remute') {
              mutes.muteChannel(_added);
            } else {
              marks.markContextRead(
                msgContextKey(mention.id),
                mention.createdAt,
                explicit: true,
              );
            }
            auth.hold!.complete();
          }
          async.elapse(const Duration(seconds: 1));
          if (!carry.evidenceReady) async.elapse(const Duration(seconds: 1));
          expect(carry.evidenceReady, isTrue);
          final rows = carry.inputs().channels;
          expect(rows.firstWhere((c) => c.id == _channel).rowUnread, isTrue);
          if (mode != 'remute' && mode != 'in flight') {
            expect(rows.firstWhere((c) => c.id == _added).rowUnread, isTrue);
          }
          recovery.addAll(relay.queries.skip(start).expand((batch) => batch));
          for (final id in [_channel, _added]) {
            final own = recovery.where((f) => f['#h']?.contains(id) == true);
            expect(own.where((f) => f['before_id'] == null), hasLength(2));
            expect(
              own.where((f) => f['before_id'] != null),
              hasLength(
                id == _channel
                    ? (mode == 'read mention' ? 1 : 0)
                    : (mode == 'timeout'
                          ? 2
                          : mode == 'remute' || mode == 'in flight'
                          ? 0
                          : 1),
              ),
            );
          }
        });
      },
    );
  }
}

class _Mutes extends ChannelMutesNotifier {
  @override
  ChannelMutesState build() =>
      const ChannelMutesState(isReady: true, relayLoaded: true);
  @override
  void muteChannel(String channelId) => state = ChannelMutesState(
    isReady: true,
    relayLoaded: true,
    store: ChannelMuteStore(
      channels: {
        ...state.store.channels,
        _third: const ChannelMuteEntry(muted: true, updatedAt: 1),
        channelId: const ChannelMuteEntry(muted: true, updatedAt: 1),
      },
    ),
  );
  @override
  void unmuteChannel(String channelId) => state = ChannelMutesState(
    isReady: true,
    relayLoaded: true,
    store: ChannelMuteStore(
      channels: Map.of(state.store.channels)..remove(channelId),
    ),
  );
}

class _HeldHeaders extends HostedRelayAuth {
  _HeldHeaders() : super(BuilderlabAccountClient());
  Completer<void>? hold;
  int skip = 0;
  bool waiting = false;

  @override
  bool protects(RelayConfig config) => hold != null;

  @override
  Future<Map<String, String>> headers(
    RelayConfig config, {
    bool Function()? isCurrentSocket,
    bool background = false,
    bool fresh = false,
  }) async {
    if (skip-- > 0) return const {};
    waiting = true;
    await hold?.future;
    return const {};
  }
}
