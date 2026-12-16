part of 'channels_provider_test.dart';

void _unreadReadinessCases() {
  test(
    'recap watermark requires a complete window for the current channel generation',
    () async {
      final session = _FakeRelaySession(
        enforceHistoryLimits: true,
        memberships: [_membership(_channelA, 'me')],
        metadata: [_meta(id: _channelA, name: 'Alpha')],
        recentMessages: [
          for (var i = 0; i < 1001; i++)
            NostrEvent(
              id: 'post-$i',
              pubkey: 'alice',
              createdAt: 100 + i,
              kind: 9,
              tags: const [
                ['h', _channelA],
              ],
              content: 'post',
              sig: '',
            ),
        ],
      );
      final container = _buildContainer(session: session);
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();
      expect(notifier.hasCompleteUnreadWindow(_channelA), isFalse);
      session.memberships = [
        ...session.memberships,
        _membership(_channelB, 'me'),
      ];
      session.metadata = [
        ...session.metadata,
        _meta(id: _channelB, name: 'Bravo'),
      ];
      session.pauseNextUnreadCatchUpQuery();
      await notifier.refresh();
      await session.nextUnreadCatchUpQueryStarted;
      expect(notifier.hasCompleteUnreadWindow(_channelB), isFalse);
      session.resumePausedUnreadCatchUpQuery();
      await notifier.waitForUnreadCatchUp();
      expect(notifier.hasCompleteUnreadWindow(_channelB), isTrue);
      await notifier.refresh();
      await notifier.waitForUnreadCatchUp();
      expect(notifier.hasCompleteUnreadWindow(_channelB), isTrue);
      expect(notifier.hasCompleteUnreadWindow(_channelA), isFalse);
    },
  );
  test(
    'recap watermark needs the mute state and read time its window used',
    () async {
      final session = _FakeRelaySession(
        memberships: [_membership(_channelA, 'me')],
        metadata: [_meta(id: _channelA, name: 'Alpha')],
      );
      final mutes = _TestMutes(initiallyMuted: {_channelA});
      final container = _buildContainer(
        session: session,
        mutes: mutes,
        overrides: [readStateProvider.overrideWith(_ReadyReadState.new)],
      );
      addTearDown(container.dispose);
      final notifier = container.read(channelsProvider.notifier);
      final readState =
          container.read(readStateProvider.notifier) as _ReadyReadState;
      readState.read({_channelA: 500});
      await container.read(channelsProvider.future);
      await notifier.waitForUnreadCatchUp();
      expect(notifier.hasCompleteUnreadWindow(_channelA), isTrue);

      // Unmuting exposes older backlog the muted window never asked for.
      mutes.unmute();
      expect(notifier.hasCompleteUnreadWindow(_channelA), isFalse);
      await notifier.refresh();
      await notifier.waitForUnreadCatchUp();
      expect(notifier.hasCompleteUnreadWindow(_channelA), isTrue);

      // So does a read time that moved back: the window starts after it.
      readState.read({_channelA: 100});
      expect(notifier.hasCompleteUnreadWindow(_channelA), isFalse);
      readState.read({_channelA: 900});
      expect(notifier.hasCompleteUnreadWindow(_channelA), isTrue);

      // A post skipped while muted is missing from the window after unmute.
      mutes.mute(_channelA);
      session.emit(_signedPost(950));
      await _settle();
      mutes.unmute();
      expect(notifier.hasCompleteUnreadWindow(_channelA), isFalse);

      // So is one skipped while a catch-up is out, whatever that fetch saw.
      mutes.mute(_channelA);
      await notifier.refresh();
      await notifier.waitForUnreadCatchUp();
      mutes.unmute();
      session.pauseNextUnreadCatchUpQuery();
      final refreshing = notifier.refresh();
      await session.nextUnreadCatchUpQueryStarted;
      mutes.mute(_channelA);
      session.emit(_signedPost(960));
      await _settle();
      mutes.unmute();
      session.resumePausedUnreadCatchUpQuery();
      await refreshing;
      await notifier.waitForUnreadCatchUp();
      expect(notifier.hasCompleteUnreadWindow(_channelA), isFalse);
    },
  );
  test(
    'retired unread completion cannot overwrite destination settlement',
    () async {
      final session = _FakeRelaySession(
        memberships: [_membership(_channelA, 'me')],
        metadata: [_meta(id: _channelA, name: 'Alpha')],
      )..pauseNextUnreadCatchUpQuery();
      final container = _buildContainer(session: session);
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      await session.nextUnreadCatchUpQueryStarted;
      final notifier = container.read(channelsProvider.notifier);

      session.memberships = [_membership(_channelB, 'me')];
      session.metadata = [_meta(id: _channelB, name: 'Bravo')];
      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'https://bravo.example');
      await container.read(channelsProvider.future);
      await notifier.waitForUnreadCatchUp();

      // Alpha finishes after Bravo has already settled. Its finally path must
      // not replace Bravo's generation, even when Alpha's request failed.
      session.failClaimedUnreadCatchUpQuery = true;
      session.resumePausedUnreadCatchUpQuery();
      await _settle();
      var settled = false;
      unawaited(notifier.waitForUnreadCatchUp().then((_) => settled = true));
      await _settle();
      expect(
        settled,
        isTrue,
        reason: 'Retired history overwrote destination settlement',
      );
      expect(
        container.read(channelsProvider).requireValue.single.id,
        _channelB,
      );
    },
  );

  // A list read that fails keeps the list, but it has retired the unread
  // catch-up that was under way and starts none. The initial latest-message
  // read succeeds here, so no list retry is pending to hide that.
  for (final when in ['while its request is out', 'between two slices']) {
    _testWithClock('a refresh that fails $when of an unread catch-up settles '
        'it as incomplete and retries it', (clock) {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final session = _FakeRelaySession(
        memberships: [_membership(_channelA, 'me')],
        metadata: [_meta(id: _channelA, name: 'Alpha')],
        recentMessages: [
          for (var i = 0; i < 3; i++)
            NostrEvent(
              id: 'mention-$i',
              pubkey: 'alice',
              createdAt: now - 5 - i,
              kind: 9,
              tags: const [
                ['h', _channelA],
                ['p', 'me'],
              ],
              content: 'hi',
              sig: '',
            ),
        ],
      )..pauseNextUnreadCatchUpQuery();
      final container = _buildContainer(session: session);
      container.read(channelsProvider);
      clock.flushMicrotasks();
      final notifier = container.read(channelsProvider.notifier);
      final slice = debugUnreadCatchUpSlice;
      final pause = debugUnreadCatchUpPause;
      var failed = false;
      void failRefresh() {
        failed = true;
        session.membershipFailures = 1;
        unawaited(notifier.refresh());
      }

      debugUnreadCatchUpSlice = 1;
      debugUnreadCatchUpPause = () async {
        await null;
        if (!failed) failRefresh();
      };
      try {
        // Home is already waiting when the refresh fails.
        var settled = false;
        notifier.waitForUnreadCatchUp().then((_) => settled = true);
        clock.flushMicrotasks();
        expect(settled, isFalse);
        if (when == 'while its request is out') {
          failRefresh();
          clock.flushMicrotasks();
        }
        session.resumePausedUnreadCatchUpQuery();
        clock.flushMicrotasks();
        expect(failed, isTrue);
        expect(session.membershipFailures, 0);
        // The response went with the retired catch-up.
        expect(notifier.observedUnreadEventsByChannel, isEmpty);
        expect(settled, isTrue, reason: 'Home would keep loading');
        expect(container.read(unreadHistoryIncompleteProvider), isTrue);

        // The retry reads the list again, and its catch-up reads the posts.
        clock.elapse(const Duration(seconds: 7));
        clock.flushMicrotasks();
        expect(
          notifier.observedUnreadEventsByChannel[_channelA]?.keys,
          unorderedEquals(['mention-0', 'mention-1', 'mention-2']),
        );
        expect(container.read(unreadHistoryIncompleteProvider), isFalse);
        settled = false;
        notifier.waitForUnreadCatchUp().then((_) => settled = true);
        clock.flushMicrotasks();
        expect(settled, isTrue);
      } finally {
        debugUnreadCatchUpSlice = slice;
        debugUnreadCatchUpPause = pause;
        container.dispose();
      }
    });
  }

  // The other failed list reads: each leaves unread history and the wait as
  // they were, and schedules no retry.
  _testWithClock('a failed list read settles no unread catch-up but one it '
      'retired unsettled', (clock) {
    final session = _FakeRelaySession(
      memberships: [_membership(_channelA, 'me')],
      metadata: [_meta(id: _channelA, name: 'Alpha')],
      membershipFailures: 1,
    );
    final container = _buildContainer(session: session);
    container.listen(channelsProvider, (_, _) {});
    clock.flushMicrotasks();
    final notifier = container.read(channelsProvider.notifier);
    var waits = 0;
    var settled = 0;
    void expectWait({required bool settles}) {
      waits++;
      notifier.waitForUnreadCatchUp().then((_) => settled++);
      clock.flushMicrotasks();
      expect(settled, settles ? waits : 0);
    }

    try {
      // The first read of all fails: there is no list, so no catch-up.
      expect(container.read(channelsProvider).hasError, isTrue);
      expect(container.read(unreadHistoryIncompleteProvider), isFalse);
      expectWait(settles: false);
      expect(session.membershipFailures, 0);
      clock.elapse(const Duration(minutes: 10));
      expect(session.membershipRequestCount, 0);

      // A refresh loads the list, and its catch-up's request stays out.
      session.pauseNextUnreadCatchUpQuery();
      unawaited(notifier.refresh());
      clock.flushMicrotasks();
      expect(container.read(channelsProvider).requireValue, hasLength(1));

      // Of two refreshes started together the newer retires the older, which
      // ends without a result of its own. The newer is held at its metadata.
      final gate = session.metadataGate = Completer<void>();
      unawaited(notifier.refresh());
      unawaited(notifier.refresh());
      clock.flushMicrotasks();
      session.resumePausedUnreadCatchUpQuery();
      clock.flushMicrotasks();
      expect(container.read(unreadHistoryIncompleteProvider), isFalse);
      expectWait(settles: false);
      session.metadataGate = null;
      gate.complete();
      clock.flushMicrotasks();
      expect(container.read(unreadHistoryIncompleteProvider), isFalse);
      expectWait(settles: true);

      // A refresh that fails once the catch-up has settled.
      final requests = session.membershipRequestCount;
      session.membershipFailures = 1;
      unawaited(notifier.refresh());
      clock.flushMicrotasks();
      expect(session.membershipFailures, 0);
      expect(container.read(unreadHistoryIncompleteProvider), isFalse);
      expectWait(settles: true);
      clock.elapse(const Duration(minutes: 10));
      expect(session.membershipRequestCount, requests);
    } finally {
      container.dispose();
    }
  });

  // The retry such a failed read asks for is a list read, and the list's own
  // retry may be pending already. The backoffs come due 3.75 to 6.25 s after
  // they are scheduled, so the times below hold whatever the jitter.
  for (final due in ['with a read of its own to make', 'with none to make']) {
    _testWithClock('a refresh that fails an unread catch-up shares a pending '
        'list retry $due', (clock) {
      final session =
          _FakeRelaySession(
              memberships: [_membership(_channelA, 'me')],
              metadata: [_meta(id: _channelA, name: 'Alpha')],
            )
            // The first latest-message read times out, which schedules the
            // list retry: 3.75 to 6.25 s from now.
            ..latestBatchError = RelayException(
              503,
              '{"error":"query timed out"}',
            )
            ..pauseNextUnreadCatchUpQuery();
      final container = _buildContainer(session: session);
      container.listen(channelsProvider, (_, _) {});
      clock.flushMicrotasks();
      final notifier = container.read(channelsProvider.notifier);
      try {
        expect(container.read(channelsProvider).requireValue, hasLength(1));
        // What one list read asks of the membership index.
        final perRead = session.membershipRequestCount;
        session.latestBatchError = null;
        if (due == 'with none to make') {
          // A refresh at 1 s reads all the retry was for, and leaves its
          // timer. Its catch-up's request stays out in turn.
          clock.elapse(const Duration(seconds: 1));
          session.pauseNextUnreadCatchUpQuery();
          unawaited(notifier.refresh());
          clock.flushMicrotasks();
          expect(session.membershipRequestCount, perRead * 2);
          clock.elapse(const Duration(seconds: 2));
        } else {
          clock.elapse(const Duration(seconds: 3));
        }

        // At 3 s, with unread history still out, a refresh fails.
        final reads = session.membershipRequestCount;
        final timers = clock.pendingTimers.length;
        session.membershipFailures = 1;
        unawaited(notifier.refresh());
        clock.flushMicrotasks();
        expect(session.membershipFailures, 0);
        expect(container.read(unreadHistoryIncompleteProvider), isTrue);
        expect(clock.pendingTimers, hasLength(timers), reason: 'a new timer');

        // The list retry's read is held at its metadata until 10 s. A retry
        // of the catch-up's own would come due at 6.75 to 9.25 s, with that
        // read out, and ask for another.
        final gate = session.metadataGate = Completer<void>();
        clock.elapse(const Duration(seconds: 7));
        expect(session.membershipRequestCount, reads + perRead);
        expect(container.read(unreadHistoryIncompleteProvider), isTrue);
        session.metadataGate = null;
        gate.complete();
        clock.flushMicrotasks();
        expect(container.read(unreadHistoryIncompleteProvider), isFalse);
        var settled = false;
        notifier.waitForUnreadCatchUp().then((_) => settled = true);
        clock.flushMicrotasks();
        expect(settled, isTrue);

        // That read answered the failure: once the 10 s between list reads
        // have passed, nothing reads memberships or unread history again.
        final queries = session.queryBatches.length;
        clock.elapse(const Duration(seconds: 7));
        expect(session.membershipRequestCount, reads + perRead);
        expect(session.queryBatches, hasLength(queries));
        clock.elapse(const Duration(minutes: 10));
        expect(session.membershipRequestCount, reads + perRead);
        expect(session.queryBatches, hasLength(queries));
      } finally {
        container.dispose();
      }
    });
  }

  // The catch-up's own retry may be pending too, from unread history that
  // failed earlier. Left to come due, it would count a change once the list
  // retry's read had begun, and the list would be read again for nothing.
  // So the failed refresh leaves one retry pending, whichever was due first.
  _testWithClock('a refresh that fails an unread catch-up leaves one retry '
      "pending when the catch-up's own was", (clock) {
    final session = _FakeRelaySession(
      memberships: [_membership(_channelA, 'me')],
      metadata: [_meta(id: _channelA, name: 'Alpha')],
    );
    final container = _buildContainer(session: session);
    container.listen(channelsProvider, (_, _) {});
    clock.flushMicrotasks();
    final notifier = container.read(channelsProvider.notifier);
    try {
      // The unread history of a refresh times out at 0 s: its retry is due
      // at 3.75 to 6.25 s.
      final perRead = session.membershipRequestCount;
      session.unreadCatchUpError = RelayException(
        503,
        '{"error":"query timed out"}',
      );
      unawaited(notifier.refresh());
      clock.flushMicrotasks();
      session.unreadCatchUpError = null;
      expect(container.read(unreadHistoryIncompleteProvider), isTrue);
      // Another refresh succeeds, and its catch-up's request stays out.
      session.pauseNextUnreadCatchUpQuery();
      unawaited(notifier.refresh());
      clock.flushMicrotasks();
      expect(session.membershipRequestCount, perRead * 3);

      // At 1 s a refresh fails. The list retry it schedules takes the place
      // of the catch-up's.
      clock.elapse(const Duration(seconds: 1));
      final reads = session.membershipRequestCount;
      final timers = clock.pendingTimers.length;
      session.membershipFailures = 1;
      unawaited(notifier.refresh());
      clock.flushMicrotasks();
      expect(session.membershipFailures, 0);
      expect(container.read(unreadHistoryIncompleteProvider), isTrue);
      expect(clock.pendingTimers, hasLength(timers), reason: 'a second retry');

      // The retry's read is held at its metadata until 9 s, past the time
      // either retry could come due.
      final gate = session.metadataGate = Completer<void>();
      clock.elapse(const Duration(seconds: 8));
      expect(session.membershipRequestCount, reads + perRead);
      session.metadataGate = null;
      gate.complete();
      clock.flushMicrotasks();
      expect(container.read(unreadHistoryIncompleteProvider), isFalse);

      // That read answered both failures: nothing reads memberships or
      // unread history again.
      final queries = session.queryBatches.length;
      clock.elapse(const Duration(minutes: 10));
      expect(session.membershipRequestCount, reads + perRead);
      expect(session.queryBatches, hasLength(queries));
    } finally {
      container.dispose();
    }
  });

  // A list read someone waits for can be out when the retry comes due: here
  // one for a link to a channel the list does not hold, begun after the
  // failure. A read of the retry's own would retire it and leave the link
  // to ask again. The retry waits for it instead, and is made after all if
  // that read fails.
  for (final outcome in ['succeeds', 'fails']) {
    _testWithClock('the retry after a refresh fails an unread catch-up waits '
        'for a newer list read, which $outcome', (clock) {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final session = _FakeRelaySession(
        memberships: [_membership(_channelA, 'me')],
        metadata: [_meta(id: _channelA, name: 'Alpha')],
        recentMessages: [
          NostrEvent(
            id: 'mention',
            pubkey: 'alice',
            createdAt: now - 5,
            kind: 9,
            tags: const [
              ['h', _channelA],
              ['p', 'me'],
            ],
            content: 'hi',
            sig: '',
          ),
        ],
      )..pauseNextUnreadCatchUpQuery();
      final container = _buildContainer(session: session);
      container.listen(channelsProvider, (_, _) {});
      clock.flushMicrotasks();
      final notifier = container.read(channelsProvider.notifier);
      try {
        // A refresh fails at 0 s with unread history out: the retry is due
        // at 3.75 to 6.25 s.
        final perRead = session.membershipRequestCount;
        session.membershipFailures = 1;
        unawaited(notifier.refresh());
        clock.flushMicrotasks();
        session.resumePausedUnreadCatchUpQuery();
        clock.flushMicrotasks();
        expect(session.membershipFailures, 0);
        expect(container.read(unreadHistoryIncompleteProvider), isTrue);

        // At 3 s a link asks for a fresh list. Its read is held at its
        // metadata until 7 s, by when the retry has come due.
        clock.elapse(const Duration(seconds: 3));
        final reads = session.membershipRequestCount;
        final gate = session.metadataGate = Completer<void>();
        List<Channel>? fresh;
        Object? refused;
        notifier
            .fetchFresh(fetchLastMessage: false)
            .then<void>(
              (channels) => fresh = channels,
              onError: (Object error) => refused = error,
            );
        clock.flushMicrotasks();
        expect(session.membershipRequestCount, reads + perRead);
        clock.elapse(const Duration(seconds: 4));
        expect(
          session.membershipRequestCount,
          reads + perRead,
          reason: "a second list read retired the link's",
        );
        expect(refused, isNull);

        if (outcome == 'fails') session.metadataError = Exception('down');
        session.metadataGate = null;
        gate.complete();
        clock.flushMicrotasks();
        session.metadataError = null;
        if (outcome == 'succeeds') {
          expect(fresh, hasLength(1));
        } else {
          expect(refused, isNot(isA<StaleChannelRefresh>()));
          expect(container.read(unreadHistoryIncompleteProvider), isTrue);
          // The retry that waited is made after another backoff: 7.5 to
          // 12.5 s on.
          clock.elapse(const Duration(seconds: 13));
          expect(session.membershipRequestCount, reads + perRead * 2);
        }
        // Either way the list was read once more and unread history with it.
        expect(container.read(unreadHistoryIncompleteProvider), isFalse);
        expect(notifier.observedUnreadEventsByChannel[_channelA]?.keys, [
          'mention',
        ]);
        final after = session.membershipRequestCount;
        final queries = session.queryBatches.length;
        clock.elapse(const Duration(minutes: 10));
        expect(session.membershipRequestCount, after);
        expect(session.queryBatches, hasLength(queries));

        // The list has been read, so the backoff starts over: the retry
        // after another such failure is due in 3.75 to 6.25 s again.
        session.pauseNextUnreadCatchUpQuery();
        unawaited(notifier.refresh());
        clock.flushMicrotasks();
        session.membershipFailures = 1;
        unawaited(notifier.refresh());
        clock.flushMicrotasks();
        session.resumePausedUnreadCatchUpQuery();
        clock.flushMicrotasks();
        expect(container.read(unreadHistoryIncompleteProvider), isTrue);
        final again = session.membershipRequestCount;
        clock.elapse(const Duration(seconds: 7));
        expect(session.membershipRequestCount, again + perRead);
        expect(container.read(unreadHistoryIncompleteProvider), isFalse);
      } finally {
        container.dispose();
      }
    });
  }

  // The wait is only for a read that began after the last change. Here the
  // list changes once a link's read is out, so that read cannot have seen
  // the change: the read that comes due is made, and retires it, as before.
  _testWithClock('a list read that comes due does not wait for one that '
      'began before the change', (clock) {
    final session = _FakeRelaySession(
      memberships: [_membership(_channelA, 'me')],
      metadata: [_meta(id: _channelA, name: 'Alpha')],
    );
    final container = _buildContainer(session: session);
    container.listen(channelsProvider, (_, _) {});
    clock.flushMicrotasks();
    final notifier = container.read(channelsProvider.notifier);
    try {
      final perRead = session.membershipRequestCount;
      final gate = session.metadataGate = Completer<void>();
      Object? refused;
      notifier
          .fetchFresh(fetchLastMessage: false)
          .then<void>((_) {}, onError: (Object error) => refused = error);
      clock.flushMicrotasks();
      expect(session.membershipRequestCount, perRead * 2);

      session.emit(_listNotice());
      clock.elapse(const Duration(seconds: 3));
      expect(
        session.membershipRequestCount,
        perRead * 3,
        reason: 'waited for a read that began before the change',
      );
      session.metadataGate = null;
      gate.complete();
      clock.flushMicrotasks();
      expect(refused, isA<StaleChannelRefresh>());
    } finally {
      container.dispose();
    }
  });

  // Nor is it for a background read, which a read that comes due queues
  // behind, as before: if the background read fails, the queued one is made
  // once the gap between two reads is over, not after another backoff.
  _testWithClock('a list read that comes due queues behind a background '
      'read', (clock) {
    final session = _FakeRelaySession(
      memberships: [_membership(_channelA, 'me')],
      metadata: [_meta(id: _channelA, name: 'Alpha')],
    )..pauseNextUnreadCatchUpQuery();
    final container = _buildContainer(session: session);
    container.listen(channelsProvider, (_, _) {});
    clock.flushMicrotasks();
    final notifier = container.read(channelsProvider.notifier);
    try {
      // A refresh fails at 0 s with unread history out: the retry is due at
      // 3.75 to 6.25 s.
      final perRead = session.membershipRequestCount;
      session.membershipFailures = 1;
      unawaited(notifier.refresh());
      clock.flushMicrotasks();
      session.resumePausedUnreadCatchUpQuery();
      clock.flushMicrotasks();
      expect(container.read(unreadHistoryIncompleteProvider), isTrue);

      // A list notice at 0.5 s starts a background read at 2.5 s, held at
      // its metadata. The retry comes due inside the gap after that read
      // began, and at 12.5 s, the gap over, queues behind it.
      clock.elapse(const Duration(milliseconds: 500));
      final reads = session.membershipRequestCount;
      final gate = session.metadataGate = Completer<void>();
      session.emit(_listNotice());
      clock.elapse(const Duration(seconds: 2));
      expect(session.membershipRequestCount, reads + perRead);
      clock.elapse(const Duration(milliseconds: 17500));
      expect(session.membershipRequestCount, reads + perRead);

      // The background read fails at 20 s. The queued read is made at
      // 22.5 s, when the gap is over. A retry would be due at 27.5 s or
      // later.
      session.metadataError = Exception('down');
      session.metadataGate = null;
      gate.complete();
      clock.flushMicrotasks();
      session.metadataError = null;
      expect(session.membershipRequestCount, reads + perRead);
      clock.elapse(const Duration(seconds: 3));
      expect(session.membershipRequestCount, reads + perRead * 2);
      expect(container.read(unreadHistoryIncompleteProvider), isFalse);
    } finally {
      container.dispose();
    }
  });

  for (final failure in ['deadline', 'exception', 'read-state unavailable']) {
    test('destination unread $failure permits degraded landing', () async {
      final session = _UnreadFailureSession(failure);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          appLifecycleProvider.overrideWith(() => _FakeAppLifecycleNotifier()),
          relaySessionProvider.overrideWith(() => session),
          myPubkeyProvider.overrideWith(
            (ref) => ref.watch(_testPubkeyProvider),
          ),
          if (failure == 'read-state unavailable')
            readStateProvider.overrideWith(
              _UnavailableDestinationReadState.new,
            ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();

      session.memberships = [_membership(_channelB, 'me')];
      session.metadata = [_meta(id: _channelB, name: 'Bravo')];
      session.failDestination = true;
      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'https://bravo.example');
      expect(
        (await container.read(channelsProvider.future)).single.id,
        _channelB,
      );
      var landed = false;
      unawaited(notifier.waitForUnreadCatchUp().then((_) => landed = true));

      if (failure != 'read-state unavailable') {
        await session.started.future;
        await _settle();
        expect(landed, isFalse);
        session.emit(
          const NostrEvent(
            id: 'retained-mention',
            pubkey: 'alice',
            createdAt: 50,
            kind: 9,
            tags: [
              ['h', _channelB],
              ['p', 'me'],
            ],
            content: 'Hi',
            sig: 'sig',
          ),
        );
        expect(
          notifier.observedUnreadEventsByChannel[_channelB],
          contains('retained-mention'),
        );
        session.release.complete();
      }
      // No 20-second presentation timeout or unrelated reconciliation needed.
      await _settle();
      expect(
        landed,
        isTrue,
        reason: 'Terminal history must settle this destination',
      );
      expect(
        container.read(channelsProvider).requireValue.single.id,
        _channelB,
      );
      if (failure != 'read-state unavailable') {
        expect(
          notifier.observedUnreadEventsByChannel[_channelB],
          contains('retained-mention'),
        );
      }
    });
  }
}

class _UnreadFailureSession extends _FakeRelaySession {
  _UnreadFailureSession(this.failure)
    : super(
        memberships: [_membership(_channelA, 'me')],
        metadata: [_meta(id: _channelA, name: 'Alpha')],
      );

  final String failure;
  bool failDestination = false;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (failDestination &&
        filters.isNotEmpty &&
        filters.every((filter) => filter.since != null)) {
      started.complete();
      await release.future;
      if (failure == 'deadline') {
        throw RelayException(503, '{"error":"query timed out"}');
      }
      throw StateError('Unread history unavailable');
    }
    return super.queryRelay(filters, timeout: timeout);
  }

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (failDestination &&
        filter.since != null &&
        filter.kinds.contains(EventKind.streamMessageV2)) {
      throw StateError('Unread fallback unavailable');
    }
    return super.fetchHistory(filter, timeout: timeout);
  }
}

class _UnavailableDestinationReadState extends ReadStateNotifier {
  @override
  ReadStateState build() {
    if (ref.watch(relayConfigProvider).baseUrl == 'https://bravo.example') {
      throw StateError('Destination read state unavailable');
    }
    return const ReadStateState.inert();
  }
}
