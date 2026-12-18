part of 'channels_sync_journey_test.dart';

class _ActivityScopes extends QuietAgentScopesNotifier {
  @override
  QuietAgentScopes build() => QuietAgentScopes.of(const [
    QuietAgentConversation.channel(_stream),
    QuietAgentConversation.channel(_dm),
    QuietAgentConversation.channel(_lateStream),
  ]);
}

const _lateStream = '77777777-7777-4777-8777-777777777777';
const _stream = '66666666-6666-4666-8666-666666666666';

class _ActivityProfiles extends UserCacheNotifier {
  final requests = <String>[];
  @override
  Map<String, UserProfile> build() => const {};
  @override
  void requestInBackground(Iterable<String> pubkeys) =>
      requests.addAll(pubkeys);
}

void _backgroundCases(TestWidgetsFlutterBinding binding) {
  test(
    'a grant updates a suspended app and yields to a foreground read',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        var now = DateTime(2026, 10, 20, 12);
        final relay = FakeRelay(now: () => now);
        void addChannel(String id, String name) => relay.seed([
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
              ['name', name],
              ['t', name.endsWith('dm') ? 'dm' : 'stream'],
              ['public'],
            ],
          ),
        ]);
        addChannel(_channel, 'general');
        final profiles = _ActivityProfiles();
        final container = ProviderContainer(
          overrides: [
            ...relay.overrides,
            quietAgentScopesProvider.overrideWith(_ActivityScopes.new),
            userCacheProvider.overrideWith(() => profiles),
            savedPrefsProvider.overrideWithValue(prefs),
            ageSignalProvider.overrideWith(_AgeSignal.new),
            // The stored community list lives in the keychain.
            activeCommunityProvider.overrideWith((ref) async => null),
          ],
        );
        addTearDown(container.dispose);
        final channels = container.listen(channelsProvider, (_, _) {});
        final background = container.read(backgroundRefreshRunProvider);
        List<String> names() => [
          for (final channel in channels.read().requireValue) channel.name,
        ];
        SessionStatus status() => container.read(relaySessionProvider).status;
        void lifecycle(AppLifecycleState state) =>
            binding.handleAppLifecycleStateChanged(state);
        void leave() {
          lifecycle(AppLifecycleState.inactive);
          lifecycle(AppLifecycleState.hidden);
          lifecycle(AppLifecycleState.paused);
        }

        void open() {
          lifecycle(AppLifecycleState.hidden);
          lifecycle(AppLifecycleState.inactive);
          lifecycle(AppLifecycleState.resumed);
        }

        void settle() => async.elapse(const Duration(milliseconds: 50));
        BackgroundRefreshOutcome? outcome;
        void runRefresh() {
          outcome = null;
          unawaited(background.run().then((value) => outcome = value));
          settle();
        }

        settle();
        expect(names(), ['general']);
        final history = relay.holdQuery(match: (f) => f['limit'] == 1000);
        unawaited(container.read(channelsProvider.notifier).refresh());
        settle();
        leave();
        runRefresh();
        expect(outcome, BackgroundRefreshOutcome.incomplete);
        history.complete();
        settle();
        async.elapse(const Duration(minutes: 3));
        now = now.add(const Duration(minutes: 3));
        expect(status(), SessionStatus.disconnected);
        final checks = debugRunActivityChecks;
        debugRunActivityChecks = (run) async => run();
        addTearDown(() => debugRunActivityChecks = checks);
        final sent = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1;
        relay.seed([
          relay.sign(
            kind: 9,
            tags: [
              ['h', _channel],
            ],
            createdAt: sent,
            content: 'new post',
          ),
        ]);
        addChannel(_added, 'added');
        bool latest(Map<String, dynamic> f) =>
            f['limit'] == 20 && f['since'] == null;
        relay.failQuery(latest);
        runRefresh();
        expect(outcome, BackgroundRefreshOutcome.incomplete);
        expect(names(), ['general']);
        final beforeRetry = relay.queries.length;
        runRefresh();
        expect(
          relay.queries
              .skip(beforeRetry)
              .expand((q) => q)
              .where(latest)
              .expand((f) => f['#h'] as List),
          [_added],
        );
        expect(outcome, BackgroundRefreshOutcome.completed);
        expect(names(), unorderedEquals(['general', 'added']));
        final saved = ChannelListSnapshotStorage(
          prefs,
        ).read(relay.pubkey, 'https://relay.test')!;
        expect(
          saved.channels.singleWhere(
            (row) => row['name'] == 'general',
          )['last_message_at'],
          DateTime.fromMillisecondsSinceEpoch(
            sent * 1000,
            isUtc: true,
          ).toIso8601String(),
        );
        expect(
          relay.queries.expand((batch) => batch),
          contains(
            predicate<Map<String, dynamic>>(
              (f) =>
                  f['limit'] == 1000 &&
                  (f['#h'] as List?)?.contains(_added) == true,
            ),
          ),
        );

        // Oversize is not an empty window. Keep the saved head and read
        // from the same boundary next time, even as the clock advances.
        bool historyForGeneral(Map<String, dynamic> f) =>
            f['limit'] == 1000 &&
            (f['#h'] as List?)?.contains(_channel) == true &&
            (f['kinds'] as List?)?.contains(9) == true;
        int startAt(int index) =>
            relay.queries
                    .skip(index)
                    .expand((q) => q)
                    .firstWhere(historyForGeneral)['since']
                as int;
        String? savedTime() =>
            ChannelListSnapshotStorage(prefs)
                    .read(relay.pubkey, 'https://relay.test')!
                    .channels
                    .singleWhere(
                      (row) => row['name'] == 'general',
                    )['last_message_at']
                as String?;
        final previous = savedTime();
        final largeWindow = [
          for (var i = 0; i < 600; i++)
            NostrEvent(
              id: i.toRadixString(16).padLeft(64, '0'),
              pubkey: 'b' * 64,
              kind: 9,
              tags: const [
                ['h', _channel],
              ],
              createdAt: sent + 5,
              content: 'x' * 8192,
              sig: 'a' * 128,
            ),
        ];
        relay.seed(largeWindow);
        final oversized = relay.queries.length;
        relay.failQuery(
          historyForGeneral,
          status: 200,
          body: ' ' * (8 * 1024 * 1024) + '[]',
        );
        runRefresh();
        expect(outcome, BackgroundRefreshOutcome.incomplete);
        expect(savedTime(), previous);
        final retry = relay.queries.length;
        now = now.add(const Duration(minutes: 2));
        runRefresh();
        expect(outcome, BackgroundRefreshOutcome.completed);
        expect(startAt(retry), startAt(oversized));
        int width(int index) => relay.queries
            .skip(index)
            .firstWhere((q) => q.any(historyForGeneral))
            .length;
        expect(width(retry), lessThan(width(oversized)));
        relay.stored.removeWhere(largeWindow.toSet().contains);
        expect(
          savedTime(),
          DateTime.fromMillisecondsSinceEpoch(
            (sent + 5) * 1000,
            isUtc: true,
          ).toIso8601String(),
        );

        bool metadata(Map<String, dynamic> f) =>
            (f['kinds'] as List?)?.contains(39000) == true;
        addChannel(_third, 'third');
        final expired = relay.holdQuery(match: metadata);
        runRefresh();
        expect(outcome, isNull);
        background.expire();
        settle();
        expect(outcome, BackgroundRefreshOutcome.expired);
        expired.complete();
        settle();
        expect(names(), unorderedEquals(['general', 'added']));

        final pending = relay.holdQuery(match: metadata);
        runRefresh();
        expect(outcome, isNull);
        open();
        settle();
        expect(outcome, BackgroundRefreshOutcome.opened);
        expect(names(), unorderedEquals(['general', 'added', 'third']));
        pending.complete();
        settle();
        expect(names(), unorderedEquals(['general', 'added', 'third']));

        // Activity stays mounted even while Home is suspended.
        final mention = relay.sign(
          kind: 9,
          tags: [
            ['h', _stream],
            ['p', relay.pubkey],
          ],
          content: 'hello',
        );
        final lateMention = relay.sign(
          kind: 9,
          tags: [
            ['h', _lateStream],
            ['p', relay.pubkey],
          ],
          content: 'later',
        );
        relay.seed([mention, lateMention]);
        final activity = container.listen(activityProvider, (_, _) {});
        settle();
        expect(
          activity.read().requireValue.mentions.map((e) => e.id),
          contains(mention.id),
        );
        bool unclaimed(NostrEvent mention) => container
            .read(quietAgentMessagesProvider)
            .unknownSenders(
              mention,
              channelType: 'stream',
              markRequested: false,
            )
            .contains(mention.pubkey);
        expect(unclaimed(mention), isTrue);
        leave();
        // Learning the channel type must not trigger a profile query.
        final fresh = relay.sign(
          kind: 9,
          tags: [
            ['h', _stream],
            ['p', relay.pubkey],
          ],
          content: 'fresh',
        );
        relay.seed([fresh]);
        addChannel(_stream, 'stream');
        runRefresh();
        expect(outcome, BackgroundRefreshOutcome.completed);
        expect(
          activity.read().requireValue.mentions.map((e) => e.id),
          contains(fresh.id),
        );
        expect(unclaimed(mention), isTrue);
        expect(profiles.requests, isNot(contains(mention.pubkey)));
        open();
        settle();
        expect(
          profiles.requests.where((key) => key == mention.pubkey),
          hasLength(1),
        );
        settle();
        leave();
        async.elapse(const Duration(minutes: 3));
        now = now.add(const Duration(minutes: 3));
        relay.stored.remove(lateMention);
        addChannel(_lateStream, 'late');
        runRefresh();
        expect(outcome, BackgroundRefreshOutcome.completed);
        expect(unclaimed(lateMention), isTrue);
        expect(profiles.requests, isNot(contains(lateMention.pubkey)));
        addChannel(_dm, 'dm');
        final held = relay.holdQuery(match: (f) => f['limit'] == 1000);
        final beforeDm = relay.queries.length;
        int fetchedDm() => relay.queries
            .skip(beforeDm)
            .expand((q) => q)
            .where(
              (f) =>
                  f['limit'] == 30 && (f['#h'] as List?)?.contains(_dm) == true,
            )
            .length;
        runRefresh();
        expect(outcome, isNull);
        expect(
          channels.read().requireValue.any((c) => c.id == _dm && c.isDm),
          isTrue,
        );
        expect(fetchedDm(), 1);
        held.complete();
        settle();
        expect(outcome, BackgroundRefreshOutcome.completed);
        addChannel(_fourth, 'second dm');
        runRefresh();
        expect(outcome, BackgroundRefreshOutcome.completed);
        expect(fetchedDm(), 2);
        relay.seed([lateMention]);
        open();
        settle();
        expect(fetchedDm(), 3);
        expect(
          profiles.requests.where((key) => key == lateMention.pubkey),
          hasLength(1),
        );
        final post = relay.sign(
          kind: 9,
          tags: [
            ['h', _dm],
          ],
          content: 'back',
        );
        NostrEvent? delivered;
        unawaited(relay.session.publish(post).then((e) => delivered = e));
        settle();
        expect(delivered?.id, post.id);
        // A replay can arrive on either side of suspension. Even a timer
        // already scheduled before the pause must defer the ordinary read.
        NostrEvent reply(String text) => relay.sign(
          kind: 9,
          tags: [
            ['h', _dm],
          ],
          content: text,
        );
        relay.deliver(reply('before'));
        async.flushMicrotasks();
        leave();
        settle();
        relay.deliver(reply('after'));
        settle();
        expect(fetchedDm(), 3);
        addChannel('88888888-8888-4888-8888-888888888888', 'third dm');
        runRefresh();
        expect(status(), SessionStatus.connected);
        expect(outcome, BackgroundRefreshOutcome.completed);
        expect(fetchedDm(), 4);
        open();
        settle();
        expect(fetchedDm(), 5);

        // No membership change. A foreground read supersedes the held
        // background feed, and can see a mention received in the meantime.
        leave();
        final pendingFeed = relay.holdQuery(match: (f) => f['limit'] == 30);
        runRefresh();
        expect(outcome, isNull);
        expect(fetchedDm(), 6);
        final newer = relay.sign(
          kind: 9,
          tags: [
            ['h', _stream],
            ['p', relay.pubkey],
          ],
          content: 'after the grant',
        );
        relay.seed([newer]);
        open();
        settle();
        expect(outcome, BackgroundRefreshOutcome.opened);
        pendingFeed.complete();
        settle();
        expect(fetchedDm(), 7);
        expect(
          activity.read().requireValue.mentions.map((e) => e.id),
          contains(newer.id),
        );
      });
    },
  );

  test('a failed unread request stops the next wave of a grant', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    fakeAsync((async) {
      var now = DateTime(2026, 10, 20, 12);
      final relay = FakeRelay(now: () => now);
      void addChannel(String id, String name) => relay.seed([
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
            ['name', name],
            ['t', 'stream'],
            ['public'],
          ],
        ),
      ]);
      addChannel(_channel, 'general');
      final container = ProviderContainer(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          ageSignalProvider.overrideWith(_AgeSignal.new),
          // The stored community list lives in the keychain.
          activeCommunityProvider.overrideWith((ref) async => null),
        ],
      );
      addTearDown(container.dispose);
      final channels = container.listen(channelsProvider, (_, _) {});
      final background = container.read(backgroundRefreshRunProvider);
      List<String> names() => [
        for (final channel in channels.read().requireValue) channel.name,
      ];
      SessionStatus status() => container.read(relaySessionProvider).status;
      void lifecycle(AppLifecycleState state) =>
          binding.handleAppLifecycleStateChanged(state);
      void leave() {
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.paused);
      }

      void settle() => async.elapse(const Duration(milliseconds: 50));
      BackgroundRefreshOutcome? outcome;
      void runRefresh() {
        outcome = null;
        unawaited(background.run().then((value) => outcome = value));
        settle();
      }

      settle();
      expect(names(), ['general']);
      leave();
      async.elapse(const Duration(minutes: 3));
      now = now.add(const Duration(minutes: 3));
      expect(status(), SessionStatus.disconnected);
      // Each channel needs two filters. Four requests fit in one wave.
      for (var n = 1; n <= 2 * kMaxExplicitChannelValues; n++) {
        addChannel(
          'aaaaaaaa-0000-4000-8000-${n.toString().padLeft(12, '0')}',
          'room $n',
        );
      }
      bool unread(Map<String, dynamic> f) =>
          f['limit'] == 1000 && f.containsKey('#h');
      // Keep the same 257 memberships. The second page overflows at
      // the original size. Subsequent grants must use the smaller size
      // from the start, including after an unrelated history failure.
      bool roster(Map<String, dynamic> f) =>
          (f['kinds'] as List).contains(39002);
      relay.failQuery(
        (f) => roster(f) && f['before_id'] != null,
        status: 200,
        body: ' ' * (8 * 1024 * 1024) + '[]',
      );
      final first = relay.queries.length;
      runRefresh();
      expect(outcome, BackgroundRefreshOutcome.incomplete);
      expect(
        relay.queries
            .skip(first)
            .expand((q) => q)
            .where(roster)
            .map((f) => f['limit']),
        [64, 64],
      );
      expect(names(), ['general']);
      final before = relay.queries.length;
      relay.failQuery(unread);
      runRefresh();
      expect(outcome, BackgroundRefreshOutcome.incomplete);
      expect(
        relay.queries.skip(before).where((batch) => batch.any(unread)),
        hasLength(4),
      );
      runRefresh();
      expect(outcome, BackgroundRefreshOutcome.completed);
      expect(names(), hasLength(257));
      final pages = relay.queries.skip(before).expand((q) => q).where(roster);
      expect(pages.where((f) => f['before_id'] == null), hasLength(2));
      expect(pages.map((f) => f['limit']), everyElement(32));
    });
  });

  // A background run's reads leave the app's retry backoffs alone (five
  // seconds for the first retry, doubling after each). After three runs whose
  // read failed, an open whose first read fails still retries after about
  // five seconds rather than after the fourth step.
  for (final read in [
    'latest messages',
    'unread catch-up',
    'thread root lookup',
    'thread root lookup deadline',
  ]) {
    test('failed grants preserve foreground retry timing for $read', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        var now = DateTime(2026, 10, 20, 12);
        final relay = FakeRelay(now: () => now);
        void addChannel(String id, String name) => relay.seed([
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
              ['name', name],
              ['t', 'stream'],
              ['public'],
            ],
          ),
        ]);
        addChannel(_channel, 'general');
        final container = ProviderContainer(
          overrides: [
            ...relay.overrides,
            savedPrefsProvider.overrideWithValue(prefs),
            ageSignalProvider.overrideWith(_AgeSignal.new),
            // The thread root lookup is for the signed-in user's own roots.
            activeCommunityProvider.overrideWith(
              (ref) async => Community(
                id: 'test',
                name: 'Test',
                relayUrl: 'https://relay.test',
                pubkey: relay.pubkey,
                nsec: relay.keys.nsec,
                addedAt: DateTime(2026),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.listen(presenceProvider, (_, _) {});
        final channels = container.listen(channelsProvider, (_, _) {});
        final background = container.read(backgroundRefreshRunProvider);
        Iterable<Map<String, dynamic>> queries() =>
            relay.queries.expand((filters) => filters);
        bool isMembershipRead(Map<String, dynamic> f) =>
            f.containsKey('#p') &&
            f['kinds'].contains(39002) &&
            f['until'] == null;
        bool isLatest(Map<String, dynamic> f) =>
            f.containsKey('#h') &&
            f['limit'] == 20 &&
            f['since'] == null &&
            f['until'] == null;
        bool isUnread(Map<String, dynamic> f) =>
            f.containsKey('#h') && f['limit'] == 1000;
        final root = 'a' * 64;
        bool isRoot(Map<String, dynamic> f) =>
            (f['ids'] as List?)?.contains(root) == true;
        void lifecycle(AppLifecycleState state) =>
            binding.handleAppLifecycleStateChanged(state);
        void settle() => async.elapse(const Duration(milliseconds: 50));

        // Each run, and then the open, has its read of this kind fail. A relay
        // deadline ends a read without a websocket fallback. The thread root
        // read also fails when its fallback does.
        var channelCount = 0;
        void failRead() {
          switch (read) {
            case 'latest messages':
              addChannel(
                '${++channelCount}0000000-0000-4000-8000-000000000000',
                'new $channelCount',
              );
              relay.failQuery(isLatest, body: '{"error":"query timed out"}');
            case 'unread catch-up':
              relay.failQuery(isUnread, body: '{"error":"query timed out"}');
            case 'thread root lookup':
              relay.failQuery(isRoot);
              relay.refuseReq(isRoot, 'error: unavailable');
            default:
              relay.failQuery(isRoot, body: '{"error":"query timed out"}');
          }
        }

        // The retries of the first two reads read the channel list again.
        int reads() => switch (read) {
          'thread root lookup' ||
          'thread root lookup deadline' => queries().where(isRoot).length,
          _ => queries().where(isMembershipRead).length,
        };

        settle();
        expect(channels.read().requireValue.map((c) => c.name), ['general']);
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.paused);
        async.elapse(const Duration(minutes: 20));
        now = now.add(const Duration(minutes: 20));
        // An unread reply to a root outside the unread window.
        relay.seed([
          relay.sign(
            kind: 9,
            tags: [
              ['h', _channel],
              ['e', root, '', 'reply'],
            ],
            content: 'a reply',
            createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1,
          ),
        ]);

        for (var run = 0; run < 3; run++) {
          failRead();
          final readsBefore = reads();
          unawaited(background.run());
          settle();
          async.elapse(const Duration(seconds: 2));
          expect(reads(), greaterThan(readsBefore), reason: 'run $run');
          async.elapse(const Duration(minutes: 15));
          now = now.add(const Duration(minutes: 15));
        }

        failRead();
        final readsBeforeOpen = reads();
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.resumed);
        settle();
        expect(reads(), readsBeforeOpen + 1);
        final opened = async.elapsed;
        while (reads() < readsBeforeOpen + 2 &&
            async.elapsed < opened + const Duration(minutes: 2)) {
          async.elapse(const Duration(milliseconds: 50));
        }
        expect(reads(), readsBeforeOpen + 2);
        expect(
          async.elapsed - opened,
          lessThanOrEqualTo(const Duration(milliseconds: 6250 + 50)),
        );
      });
    });
  }
}
