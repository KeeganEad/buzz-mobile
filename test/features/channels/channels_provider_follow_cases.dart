part of 'channels_provider_test.dart';

/// Merged thread follow choices a test sets directly, as a peer's would
/// arrive through read state.
class _TestFollows extends ThreadFollowsNotifier {
  @override
  ThreadFollowsState build() => const ThreadFollowsState(incomplete: false);

  void choose({
    Set<String> followed = const {},
    Set<String> unfollowed = const {},
    Map<String, String> channelByRoot = const {},
  }) => state = ThreadFollowsState(
    followedRootIds: followed,
    unfollowedRootIds: unfollowed,
    channelByRoot: channelByRoot,
    incomplete: false,
  );
}

void _threadFollowCases() {
  group('thread follow re-evaluation', () {
    final root = 'f' * 64;
    final base = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 100;
    final reply = NostrEvent(
      id: 'follow-reply',
      pubkey: 'alice',
      createdAt: base + 50,
      kind: 9,
      tags: [
        ['h', _channelA],
        ['e', root, '', 'root'],
        ['e', root, '', 'reply'],
      ],
      content: 'reply',
      sig: 'sig',
    );

    Future<(ProviderContainer, _FakeRelaySession, _TestFollows)> start({
      String channelType = 'stream',
      List<String> labels = const [],
      Set<String> muted = const {},
      _TestMutes? mutes,
    }) async {
      final session = _FakeRelaySession(
        memberships: [_membership(_channelA, 'me')],
        metadata: [
          _meta(
            id: _channelA,
            name: 'general',
            channelType: channelType,
            labels: labels,
          ),
        ],
      );
      final follows = _TestFollows();
      final container = _buildContainer(
        session: session,
        follows: follows,
        mutes: mutes ?? _TestMutes(initiallyMuted: muted),
      );
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      await _settle();
      return (container, session, follows);
    }

    Map<String, ObservedUnreadEvent> observed(ProviderContainer container) =>
        container
            .read(channelsProvider.notifier)
            .observedUnreadEventsByChannel[_channelA] ??
        const {};

    test('a thread the viewer replied in counts as followed until they '
        'unfollow it', () async {
      final (container, session, follows) = await start();
      final notifier = container.read(channelsProvider.notifier);
      expect(notifier.followsThread(root, channelId: _channelA), isFalse);

      session.emit(
        NostrEvent(
          id: 'own-reply',
          pubkey: 'me',
          createdAt: base + 60,
          kind: 9,
          tags: [
            ['h', _channelA],
            ['e', root, '', 'root'],
            ['e', root, '', 'reply'],
          ],
          content: 'mine',
          sig: 'sig',
        ),
      );
      await _settle();
      expect(notifier.followsThread(root, channelId: _channelA), isTrue);

      follows.choose(unfollowed: {root});
      expect(notifier.followsThread(root, channelId: _channelA), isFalse);

      follows.choose(followed: {'e' * 64});
      expect(notifier.followsThread('e' * 64, channelId: _channelA), isTrue);
    });

    test('in an unmuted DM only an explicit follow counts, since every '
        'reply reaches Activity there anyway', () async {
      final mutes = _TestMutes();
      final (container, session, follows) = await start(
        channelType: 'dm',
        mutes: mutes,
      );
      final notifier = container.read(channelsProvider.notifier);
      session.emit(
        NostrEvent(
          id: 'own-reply',
          pubkey: 'me',
          createdAt: base + 60,
          kind: 9,
          tags: [
            ['h', _channelA],
            ['e', root, '', 'root'],
            ['e', root, '', 'reply'],
          ],
          content: 'mine',
          sig: 'sig',
        ),
      );
      await _settle();
      expect(notifier.followsThread(root, channelId: _channelA), isFalse);

      mutes.mute(_channelA);
      await _settle();
      expect(notifier.followsThread(root, channelId: _channelA), isTrue);

      mutes.unmute();
      follows.choose(followed: {root});
      expect(notifier.followsThread(root, channelId: _channelA), isTrue);
    });

    test('in a Solo chat only an explicit follow counts, since it takes '
        'no thread replies', () async {
      final (container, session, follows) = await start(
        labels: const ['buzz.solo'],
      );
      final notifier = container.read(channelsProvider.notifier);
      session.emit(
        NostrEvent(
          id: root,
          pubkey: 'me',
          createdAt: base + 60,
          kind: 9,
          tags: const [
            ['h', _channelA],
          ],
          content: 'mine',
          sig: 'sig',
        ),
      );
      await _settle();
      expect(notifier.channelById(_channelA)?.isSolo, isTrue);
      expect(notifier.followsThread(root, channelId: _channelA), isFalse);

      follows.choose(followed: {root});
      expect(notifier.followsThread(root, channelId: _channelA), isTrue);
    });

    test('an already-counted reply stops counting once its thread is '
        'unfollowed', () async {
      final (container, session, follows) = await start();
      follows.choose(followed: {root});
      session.emit(reply);
      await _settle();
      expect(observed(container), contains(reply.id));

      follows.choose(unfollowed: {root});
      await _settle();
      expect(observed(container), isNot(contains(reply.id)));
    });

    test('a reply skipped while unfollowed counts once the thread is '
        'followed', () async {
      final (container, session, follows) = await start();
      follows.choose(unfollowed: {root});
      session.emit(reply);
      await _settle();
      expect(observed(container), isNot(contains(reply.id)));

      session.recentMessages = [reply];
      follows.choose(followed: {root});
      await _settle();
      await container.read(channelsProvider.notifier).waitForUnreadCatchUp();
      expect(observed(container), contains(reply.id));
    });

    /// Applies [before], then [widen], after a first catch-up and returns the `since` of the
    /// next catch-up's filters, per channel.
    Future<Map<String, Set<int?>>> sinceAfter(
      void Function(_TestFollows follows) widen, {
      void Function(_TestFollows follows)? before,
    }) async {
      final session = _FakeRelaySession(
        memberships: [
          _membership(_channelA, 'me'),
          _membership(_channelB, 'me'),
        ],
        metadata: [
          _meta(id: _channelA, name: 'general'),
          _meta(id: _channelB, name: 'random'),
        ],
      );
      final follows = _TestFollows();
      final container = _buildContainer(session: session, follows: follows);
      addTearDown(container.dispose);
      bool isUnread(List<NostrFilter> batch) =>
          batch.isNotEmpty && batch.every((filter) => filter.since != null);
      await container.read(channelsProvider.future);
      await _waitUntil(() => session.queryBatches.any(isUnread));
      await _settle();
      before?.call(follows);
      await _settle();

      final count = session.queryBatches.where(isUnread).length;
      widen(follows);
      await _waitUntil(
        () => session.queryBatches.where(isUnread).length > count,
      );
      await _settle();
      return {
        for (final channelId in [_channelA, _channelB])
          channelId: {
            for (final filter in session.queryBatches.lastWhere(isUnread))
              if (filter.tags['#h']?.contains(channelId) ?? false) filter.since,
          },
      };
    }

    test(
      'a newly followed thread re-catches up only its own channel',
      () async {
        final since = await sinceAfter(
          (follows) => follows.choose(
            followed: {root},
            channelByRoot: {root: _channelA},
          ),
        );
        // Never read: the followed thread's channel asks for its whole window
        // again; the other channel keeps its incremental cursor.
        expect(since[_channelA], {0});
        expect(
          since[_channelB],
          allOf(isNotEmpty, everyElement(greaterThan(0))),
        );
      },
    );

    test('a followed thread in an unknown channel re-catches up every '
        'channel', () async {
      final since = await sinceAfter(
        (follows) => follows.choose(followed: {root}),
      );
      expect(since[_channelA], {0});
      expect(since[_channelB], {0});
    });

    test('a removed unfollow re-catches up the channel it had', () async {
      final since = await sinceAfter(
        before: (follows) => follows.choose(
          unfollowed: {root},
          channelByRoot: {root: _channelA},
        ),
        // Back to automatic: the next state no longer names the channel.
        (follows) => follows.choose(),
      );
      expect(since[_channelA], {0});
      expect(since[_channelB], allOf(isNotEmpty, everyElement(greaterThan(0))));
    });

    // The reader's own reply makes the thread theirs.
    final ownReply = NostrEvent(
      id: 'own-reply',
      pubkey: 'me',
      createdAt: base + 40,
      kind: 9,
      tags: reply.tags,
      content: 'mine',
      sig: 'sig',
    );
    final post = NostrEvent(
      id: 'channel-post',
      pubkey: 'alice',
      createdAt: base + 60,
      kind: 9,
      tags: [
        ['h', _channelA],
      ],
      content: 'ordinary post',
      sig: 'sig',
    );

    Iterable<String> activity(ProviderContainer container) => container
        .read(channelsProvider.notifier)
        .observedActivityEvents(container.read(channelsProvider).requireValue)
        .map((event) => event.id);

    for (final channelType in ['stream', 'dm']) {
      test('a reply in your thread gets through a muted $channelType, '
          'while its own posts stay quiet', () async {
        final (container, session, _) = await start(
          channelType: channelType,
          muted: {_channelA},
        );
        session.emit(ownReply);
        await _settle();
        session
          ..emit(reply)
          ..emit(post);
        await _settle();
        expect(observed(container), contains(reply.id));
        expect(activity(container), [reply.id]);
        expect(observed(container), isNot(contains(post.id)));
      });
    }

    test(
      'a reply in someone else\'s thread stays quiet in a muted channel',
      () async {
        final (container, session, _) = await start(muted: {_channelA});
        session.emit(reply);
        await _settle();
        expect(observed(container), isEmpty);
      },
    );

    test('a muted thread stays quiet in an unmuted channel', () async {
      final (container, session, follows) = await start();
      session.emit(ownReply);
      follows.choose(unfollowed: {root});
      await _settle();
      session.emit(reply);
      await _settle();
      expect(observed(container), isNot(contains(reply.id)));
      expect(activity(container), isEmpty);
    });

    test(
      'muting a DM quiets what already arrived, but not your threads',
      () async {
        final mutes = _TestMutes();
        final (container, session, _) = await start(
          channelType: 'dm',
          mutes: mutes,
        );
        session.emit(ownReply);
        await _settle();
        session
          ..emit(reply)
          ..emit(post);
        await _settle();
        expect(activity(container), unorderedEquals([reply.id, post.id]));

        mutes.mute(_channelA);
        await _settle();
        expect(activity(container), [reply.id]);
        expect(observed(container), isNot(contains(post.id)));
      },
    );

    test(
      'a follows rebuild with the same choices judges nothing again',
      () async {
        final mutes = _TestMutes();
        final (container, session, follows) = await start(mutes: mutes);
        session.recentMessages = [post];
        await container.read(channelsProvider.notifier).refresh();
        await container.read(channelsProvider.notifier).waitForUnreadCatchUp();
        await _settle();
        expect(observed(container), contains(post.id));
        // Held, then quieted where it is read.
        mutes.mute(_channelA);
        await _settle();
        expect(observed(container), isNot(contains(post.id)));
        final notifier = container.read(channelsProvider.notifier);
        final first = notifier.admittedCacheEntry(_channelA);
        expect(first, isNotNull);

        // A read mark here or on another device rebuilds thread follows with
        // the same choices; the judged result is reused.
        follows.choose();
        await _settle();
        observed(container);
        expect(
          identical(notifier.admittedCacheEntry(_channelA), first),
          isTrue,
        );
        // A real change judges again.
        follows.choose(unfollowed: {root});
        await _settle();
        observed(container);
        expect(
          identical(notifier.admittedCacheEntry(_channelA), first),
          isFalse,
        );
      },
    );

    test('a mute arriving after catch-up quiets what it read', () async {
      final mutes = _TestMutes();
      final (container, session, _) = await start(
        channelType: 'dm',
        mutes: mutes,
      );
      session.recentMessages = [post];
      await container.read(channelsProvider.notifier).refresh();
      await container.read(channelsProvider.notifier).waitForUnreadCatchUp();
      await _settle();
      expect(activity(container), [post.id]);

      // As a mute synced from another device arrives.
      mutes.mute(_channelA);
      await _settle();
      expect(activity(container), isEmpty);
      expect(observed(container), isEmpty);
    });

    test('in a muted DM, dropping a follow back to automatic quiets its '
        'reply', () async {
      final (container, session, follows) = await start(
        channelType: 'dm',
        muted: {_channelA},
      );
      follows.choose(followed: {root});
      session.emit(reply);
      await _settle();
      expect(observed(container), contains(reply.id));

      // No unfollow is added: the follow just goes back to automatic. The
      // list republishes, so surfaces built from it (the Activity inbox)
      // judge the reply again.
      var published = 0;
      final subscription = container.listen(
        channelsProvider,
        (_, _) => published++,
      );
      addTearDown(subscription.close);
      follows.choose();
      await _settle();
      expect(observed(container), isNot(contains(reply.id)));
      expect(published, greaterThan(0));
    });

    for (final muted in [false, true]) {
      // Desktop parity: an unmuted DM counts every thread, as on main; a
      // muted one honors your unfollow.
      final label = muted ? 'quiets' : 'still counts';
      test('an unfollowed thread you took part in $label in '
          '${muted ? 'a muted' : 'an unmuted'} DM', () async {
        final (container, session, follows) = await start(
          channelType: 'dm',
          muted: {if (muted) _channelA},
        );
        session.emit(ownReply);
        follows.choose(followed: {root});
        await _settle();
        follows.choose(unfollowed: {root});
        await _settle();
        session.emit(reply);
        await _settle();
        if (muted) {
          expect(observed(container), isNot(contains(reply.id)));
          expect(activity(container), isEmpty);
        } else {
          expect(observed(container), contains(reply.id));
          expect(activity(container), [reply.id]);
        }
      });
    }

    test('an unfollow in a muted DM quiets a counted thread reply, not a '
        'mention, and following again brings it back', () async {
      final (container, session, follows) = await start(
        channelType: 'dm',
        muted: {_channelA},
      );
      final mention = NostrEvent(
        id: 'tagged-reply',
        pubkey: 'alice',
        createdAt: base + 55,
        kind: 9,
        tags: [
          ...reply.tags,
          ['p', 'me'],
        ],
        content: '@me',
        sig: 'sig',
      );
      session.emit(ownReply);
      await _settle();
      session
        ..emit(reply)
        ..emit(mention)
        ..emit(post);
      await _settle();
      expect(activity(container), unorderedEquals([reply.id, mention.id]));

      follows.choose(unfollowed: {root});
      await _settle();
      expect(activity(container), [mention.id]);

      follows.choose(followed: {root});
      await _settle();
      expect(activity(container), unorderedEquals([reply.id, mention.id]));
    });

    for (final synced in [false, true]) {
      test('mute then unmute brings back the unread state '
          '(${synced ? 'synced from the relay' : 'on this device'})', () async {
        final mutes = _TestMutes();
        final (container, session, _) = await start(
          channelType: 'dm',
          mutes: mutes,
        );
        if (synced) {
          // Held evidence came from catch-up, as after a restart.
          session.recentMessages = [post];
          await container.read(channelsProvider.notifier).refresh();
          await container
              .read(channelsProvider.notifier)
              .waitForUnreadCatchUp();
        } else {
          session.emit(post);
        }
        await _settle();
        expect(activity(container), [post.id]);
        expect(observed(container), contains(post.id));

        mutes.mute(_channelA);
        await _settle();
        expect(activity(container), isEmpty);
        expect(observed(container), isEmpty);

        mutes.unmute();
        await _settle();
        expect(activity(container), [post.id]);
        expect(observed(container), contains(post.id));
      });
    }

    test('a mute during an in-flight catch-up stays quiet', () async {
      final mutes = _TestMutes();
      final (container, session, _) = await start(
        channelType: 'dm',
        mutes: mutes,
      );
      final notifier = container.read(channelsProvider.notifier);
      session.recentMessages = [post];
      final refresh = notifier.refresh();
      // The mute lands before the catch-up's evidence is merged.
      mutes.mute(_channelA);
      await refresh;
      await notifier.waitForUnreadCatchUp();
      await _settle();
      expect(activity(container), isEmpty);
      expect(observed(container), isEmpty);
    });
  });
}
