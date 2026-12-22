import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_manager.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/read_state/read_state_time.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:buzz/shared/relay/read_state_snapshot.dart';
import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

/// Drives the production [ReadStateNotifier] (real bookkeeping, real
/// [ReadStateManager]) against an inert fake relay session, so a defect in
/// the forced-unread map removal or the manager-emission path fails here
/// instead of being masked by a fake notifier.
void main() {
  const channelId = 'chan-1';
  const otherChannelId = 'chan-2';
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final msgKey = msgContextKey('msg-1');
  final otherMsgKey = msgContextKey('msg-2');

  late ProviderContainer container;
  late _FakeRelayConfig config;
  late _FakeRelaySession session;
  late nostr.Keys viewer;

  Future<ReadStateNotifier> pumpNotifier({
    bool refuseLive = false,
    bool readyOnSubscribe = true,
    Map<String, Object> Function(String pubkey)? stored,
  }) async {
    final keys = viewer = nostr.Keys.generate();
    SharedPreferences.setMockInitialValues(stored?.call(keys.public) ?? {});
    final prefs = await SharedPreferences.getInstance();
    final nsec = keys.nsec;
    config = _FakeRelayConfig(nsec);

    container = ProviderContainer(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        relayConfigProvider.overrideWith(() => config),
        relaySessionProvider.overrideWith(
          () => _FakeRelaySession(
            refuseLive: refuseLive,
            readyOnSubscribe: readyOnSubscribe,
          ),
        ),
        activeCommunityProvider.overrideWith((ref) async => null),
        appLifecycleProvider.overrideWith(_FakeAppLifecycle.new),
      ],
    );
    addTearDown(container.dispose);

    final notifier = container.read(readStateProvider.notifier);
    // Let the async activeCommunity resolution, the resulting rebuild, and
    // the manager initialize() microtasks run.
    await container.read(activeCommunityProvider.future);
    for (var i = 0; i < 10 && !container.read(readStateProvider).isReady; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(container.read(readStateProvider).isReady, isTrue);
    session =
        container.read(relaySessionProvider.notifier) as _FakeRelaySession;
    return notifier;
  }

  ReadStateState state() => container.read(readStateProvider);

  Future<void> flushMicrotasks() async {
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> settle() async {
    for (var i = 0; i < 10 && !state().isReady; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(state().isReady, isTrue);
  }

  test('read marks stay with the community they were made in', () async {
    // Recent, so the saved copy keeps message marks.
    final readAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final at = unixSecondsToDateTime(readAt).toIso8601String();
    // Upgrading from the identity-wide marks: they may be another
    // community's, and the relay keeps the published ones, so none is taken.
    final notifier = await pumpNotifier(
      stored: (pubkey) => {
        'buzz.channel-read-state.v2:$pubkey': jsonEncode({
          channelId: at,
          otherMsgKey: at,
        }),
      },
    );
    expect(state().contexts, isEmpty);
    notifier.markContextRead(msgKey, readAt);

    // Each community keeps its own marks, even for a channel with the same id.
    config.switchTo('http://localhost:2');
    container.read(readStateProvider);
    await settle();
    expect(state().contexts, isEmpty);
    container
        .read(readStateProvider.notifier)
        .markContextRead(channelId, readAt + 5);

    config.switchTo('http://localhost:1');
    container.read(readStateProvider);
    await settle();
    expect(state().effectiveTimestamp(msgKey), readAt);
    expect(state().contexts[channelId], isNull);
    expect(state().effectiveTimestamp(channelId), state().retentionFloor);
  });

  test('the minute tick publishes nothing when only the clock moved', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final keys = nostr.Keys.generate();
    // Half a minute past an hour, so the 60th tick crosses the next one.
    fakeAsync(initialTime: DateTime.utc(2026, 1, 1, 12, 0, 30), (async) {
      final tickContainer = ProviderContainer(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          relayConfigProvider.overrideWith(() => _FakeRelayConfig(keys.nsec)),
          relaySessionProvider.overrideWith(_FakeRelaySession.new),
          activeCommunityProvider.overrideWith((ref) async => null),
          appLifecycleProvider.overrideWith(_FakeAppLifecycle.new),
        ],
      );
      var publishes = 0;
      tickContainer.listen(readStateProvider, (_, _) => publishes++);
      for (var i = 0; i < 20; i++) {
        async.elapse(Duration.zero);
      }
      expect(tickContainer.read(readStateProvider).isReady, isTrue);
      async.elapse(const Duration(seconds: 5));
      publishes = 0;

      // Each tick used to publish a new state and rebuild every reader.
      async.elapse(const Duration(minutes: 3));
      expect(publishes, 0);

      // The retention floor still advances once the tick crosses the hour.
      final floor = tickContainer.read(readStateProvider).retentionFloor;
      async.elapse(const Duration(minutes: 56));
      expect(publishes, 0);
      async.elapse(const Duration(minutes: 1));
      expect(publishes, 1);
      expect(
        tickContainer.read(readStateProvider).retentionFloor,
        greaterThan(floor),
      );

      // A real change still publishes.
      tickContainer
          .read(readStateProvider.notifier)
          .markContextRead(channelId, dateTimeToUnixSeconds(clock.now())!);
      expect(publishes, 2);
      tickContainer.dispose();
      async.flushMicrotasks();
    });
  });

  test('a mark made before the next manager starts is kept', () async {
    final notifier = await pumpNotifier();
    // The switch retires this community's manager; the next one has not been
    // built yet when the mark arrives.
    config.switchTo('http://localhost:2');
    notifier.markContextRead(channelId, now);
    await settle();
    expect(state().effectiveTimestamp(channelId), now);
  });

  test('a disconnect and reconnect keeps the manager and forced unread '
      'flags, and resyncs once on connect', () async {
    final notifier = await pumpNotifier();
    // Persists on the same manager, so it survives only if that manager does.
    notifier.markContextRead(channelId, now);
    notifier.markContextUnread(msgKey, channelId: channelId);
    expect(session.fetchCount, 1);
    expect(session.subscribeCount, 1);
    final version = state().version;

    for (final status in [
      SessionStatus.disconnected,
      SessionStatus.connecting,
      SessionStatus.reconnecting,
    ]) {
      session.setStatus(status);
      await flushMicrotasks();
      // No rebuild: still ready, flags kept, and nothing refetched.
      expect(state().isReady, isTrue, reason: status.name);
      expect(state().isForcedUnread(msgKey), isTrue, reason: status.name);
      expect(state().effectiveTimestamp(channelId), now);
      expect(session.fetchCount, 1, reason: status.name);
      expect(session.subscribeCount, 1, reason: status.name);
    }

    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();

    // The replayed subscription's ready rereads the snapshot on the same
    // manager, which keeps its subscription.
    expect(session.fetchCount, 2);
    expect(session.subscribeCount, 1);
    expect(session.liveSubscriptions, 1);
    expect(state().isReady, isTrue);
    expect(state().isForcedUnread(msgKey), isTrue);
    expect(state().locallyForcedChannelIds, {channelId});
    expect(state().effectiveTimestamp(channelId), now);
    expect(state().version, greaterThanOrEqualTo(version));

    // A second reconnect resyncs the same way.
    session.setStatus(SessionStatus.disconnected);
    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(session.fetchCount, 3);
    expect(session.liveSubscriptions, 1);
    expect(state().isForcedUnread(msgKey), isTrue);
  });

  test('a reading clear while the socket is down waits for the reconnect '
      'snapshot', () async {
    final notifier = await pumpNotifier();
    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    notifier.markContextRead(channelId, now);
    expect(notifier.markContextUnread(channelId, channelId: channelId), isTrue);
    await notifier.flush();

    session.setStatus(SessionStatus.reconnecting);
    // A snapshot read while the stream is still down does not count.
    final fetches = session.fetchCount;
    notifier.markContextRead(otherChannelId, now);
    await notifier.flush();
    expect(session.fetchCount, greaterThan(fetches));
    expect(notifier.clearForcedUnread(channelId), isFalse);
    expect(state().locallyForcedChannelIds, {channelId});

    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(state().locallyForcedChannelIds, isEmpty);
  });

  test('a session rebuild (auth completing) keeps the manager and reopens '
      'its live subscription on connect', () async {
    final notifier = await pumpNotifier();
    notifier.markContextUnread(msgKey, channelId: channelId);
    expect(session.subscribeCount, 1);

    // The manager initialized before auth. Auth completing rebuilds the
    // session in place, which drops its live subscriptions without a CLOSED.
    container.read(_sessionRebuildProvider.notifier).rebuild();
    container.read(relaySessionProvider);
    expect(session.liveSubscriptions, 0);

    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(session.subscribeCount, 2);
    expect(session.liveSubscriptions, 1);
    expect(state().isForcedUnread(msgKey), isTrue);
  });

  test('a session rebuild during the live subscribe reopens it on the new '
      'session', () async {
    final gate = Completer<void>();
    _subscribeGate = gate.future;
    addTearDown(() => _subscribeGate = null);
    final keys = nostr.Keys.generate();
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    config = _FakeRelayConfig(keys.nsec);
    container = ProviderContainer(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        relayConfigProvider.overrideWith(() => config),
        relaySessionProvider.overrideWith(_FakeRelaySession.new),
        activeCommunityProvider.overrideWith((ref) async => null),
        appLifecycleProvider.overrideWith(_FakeAppLifecycle.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(readStateProvider);
    await container.read(activeCommunityProvider.future);
    container.read(readStateProvider);
    await flushMicrotasks();
    session =
        container.read(relaySessionProvider.notifier) as _FakeRelaySession;
    expect(session.subscribeCount, 1);
    expect(state().isReady, isFalse);

    // Auth completes while the subscribe waits for ready.
    container.read(_sessionRebuildProvider.notifier).rebuild();
    container.read(relaySessionProvider);
    _subscribeGate = null;
    gate.complete();
    await settle();

    expect(session.subscribeCount, 2);
    expect(session.liveSubscriptions, 1);
  });

  test('switching account rebuilds the manager and drops forced unread '
      'flags', () async {
    final notifier = await pumpNotifier();
    notifier.markContextUnread(msgKey, channelId: channelId);
    expect(session.fetchCount, 1);
    final pubkey = state().pubkey;

    config.switchAccount(nostr.Keys.generate().nsec);
    container.read(readStateProvider);
    await settle();

    expect(state().pubkey, isNot(pubkey));
    expect(state().forcedUnreadContexts, isEmpty);
    expect(session.fetchCount, 2);
    expect(session.subscribeCount, 2);
    expect(session.liveSubscriptions, 1);
  });

  test('switching community rebuilds the manager and drops forced unread '
      'flags', () async {
    final notifier = await pumpNotifier();
    notifier.markContextUnread(msgKey, channelId: channelId);

    config.switchTo('http://localhost:2');
    container.read(readStateProvider);
    await settle();

    expect(state().forcedUnreadContexts, isEmpty);
    expect(session.fetchCount, 2);
    expect(session.liveSubscriptions, 1);
  });

  test('message unread → read → unread round-trips through the real '
      'notifier', () async {
    final notifier = await pumpNotifier();

    // Force the message unread.
    notifier.markContextUnread(msgKey, channelId: channelId);
    expect(state().isForcedUnread(msgKey), isTrue);
    expect(state().locallyForcedChannelIds, {channelId});

    // Mark read: the force flag must drop out of the production map AND the
    // marker must land in the manager's effective contexts.
    notifier.markContextRead(msgKey, now);
    expect(state().isForcedUnread(msgKey), isFalse);
    expect(state().forcedUnreadContexts, isEmpty);
    expect(state().effectiveTimestamp(msgKey), now);

    // Force unread again: read markers are monotonic, so the flag is the
    // only mechanism — it must win even though the marker persists.
    notifier.markContextUnread(msgKey, channelId: channelId);
    expect(state().isForcedUnread(msgKey), isTrue);
    expect(state().effectiveTimestamp(msgKey), now);
  });

  test('explicit channel-level Mark read clears forced message entries in '
      'that channel only', () async {
    final notifier = await pumpNotifier();

    notifier.markContextUnread(msgKey, channelId: channelId);
    notifier.markContextUnread(otherMsgKey, channelId: otherChannelId);

    // Channel tile "Mark as read" passes clearForcedMessages: true.
    notifier.markContextRead(channelId, now, clearForcedMessages: true);

    expect(state().isForcedUnread(msgKey), isFalse);
    expect(state().isForcedUnread(otherMsgKey), isTrue);
    expect(state().locallyForcedChannelIds, {otherChannelId});
    expect(state().effectiveTimestamp(channelId), now);
  });

  test(
    'a channel read that moves no frontier preserves forced message entries',
    () async {
      final notifier = await pumpNotifier();
      notifier.markContextRead(channelId, now);

      notifier.markContextUnread(msgKey, channelId: channelId);

      // Channel open with nothing new marks the channel read at the same
      // frontier, without clearForcedMessages.
      notifier.markContextRead(channelId, now);

      expect(state().isForcedUnread(msgKey), isTrue);
      expect(state().locallyForcedChannelIds, {channelId});
      expect(state().effectiveTimestamp(channelId), now);
    },
  );

  test('a device-local message force ends once the covering frontier moves '
      'past where it was', () async {
    final notifier = await pumpNotifier();
    notifier.markContextRead(channelId, now - 10);
    notifier.markContextUnread(msgKey, channelId: channelId);
    expect(state().isForcedUnread(msgKey), isTrue);

    // A frontier advance, here or merged from another device, reads past it.
    notifier.markContextRead(channelId, now);

    expect(state().isForcedUnread(msgKey), isFalse);
    expect(state().locallyForcedChannelIds, isEmpty);
  });

  // Only a complete snapshot can release relay marks.
  for (final (name, error, settled) in <(String, Object?, bool)>[
    ('reads', null, true),
    ('times out', TimeoutException('offline'), false),
    ('is too large to serve', RelayException(413, ''), false),
    (
      'is unreadable',
      RelayException(
        503,
        jsonEncode({'error': 'read_state_snapshot_unreadable'}),
      ),
      false,
    ),
  ]) {
    test('NIP-RS is settled only once its snapshot $name', () async {
      final notifier = await pumpNotifier();
      expect(container.read(nipRsSettledProvider), isTrue);

      session.snapshotError = error;
      container.invalidate(readStateProvider);
      expect(container.read(nipRsSettledProvider), isFalse);
      await settle();
      await flushMicrotasks();
      expect(container.read(nipRsSettledProvider), settled);

      session.snapshotError = null;
      session.failPublishes = true;
      session.setStatus(SessionStatus.connected);
      await flushMicrotasks();
      notifier.markContextRead(channelId, now);
      await notifier.flush();
      await flushMicrotasks();
      if (error == null) {
        expect(state().syncError, isNotNull);
        expect(container.read(nipRsSettledProvider), isTrue);
      }
    });
  }

  test(
    'a failed flush retires the cached verdict during the next flush',
    () async {
      final notifier = await pumpNotifier();
      notifier.markContextRead(channelId, now);
      expect(container.read(nipRsSettledProvider), isTrue);
      final first = Completer<List<NostrEvent>>();
      final second = Completer<List<NostrEvent>>();
      session.pending.addAll([first, second]);
      final work = notifier.flush();
      await flushMicrotasks();
      expect(session.pending, hasLength(1));
      final again = notifier.flush();
      first.completeError(TimeoutException('offline'));
      await flushMicrotasks();
      expect(session.pending, isEmpty);
      final settled = container.read(nipRsSettledProvider);
      second.complete([]);
      await Future.wait([work, again]);
      expect(settled, isFalse);
      expect(container.read(nipRsSettledProvider), isTrue);
    },
  );

  test(
    'a refused live subscription still allows overrides after HTTP sync',
    () async {
      final notifier = await pumpNotifier(refuseLive: true);
      expect(
        container.read(relaySessionProvider).status,
        SessionStatus.connected,
      );
      expect(session.liveSubscriptions, 0);
      expect(session.subscribeCount, greaterThan(0));
      final before = session.fetchCount;
      notifier.markContextRead(channelId, now);
      await notifier.flush();
      expect(session.fetchCount, greaterThan(before));
      expect(container.read(nipRsSettledProvider), isFalse);
      expect(
        notifier.markContextUnread(channelId, channelId: channelId),
        isTrue,
      );
      await notifier.flush();
      expect(notifier.clearForcedUnread(channelId), isTrue);
      expect(container.read(nipRsSettledProvider), isFalse);
    },
  );

  test(
    'an HTTP snapshot before the first live ready cannot release marks',
    () async {
      await pumpNotifier(readyOnSubscribe: false);
      expect(session.fetchCount, greaterThan(0));
      expect(container.read(nipRsSettledProvider), isFalse);
      final snapshot = Completer<List<NostrEvent>>();
      session.pending.add(snapshot);
      session._open.single(RelaySubscriptionStatus.ready);
      await flushMicrotasks();
      expect(session.pending, isEmpty);
      expect(container.read(nipRsSettledProvider), isFalse);
      snapshot.complete([]);
      await flushMicrotasks();
      expect(container.read(nipRsSettledProvider), isTrue);
    },
  );

  test(
    'terminal live closure requires a new subscription and snapshot',
    () async {
      await pumpNotifier();
      expect(container.read(nipRsSettledProvider), isTrue);
      session.readyOnSubscribe = false;
      session.closeLive!('closed');
      expect(container.read(nipRsSettledProvider), isFalse);
      session.setStatus(SessionStatus.disconnected);
      session.setStatus(SessionStatus.connected);
      await flushMicrotasks();
      expect(session.subscribeCount, 2);
      expect(container.read(nipRsSettledProvider), isFalse);
      session.setStatus(SessionStatus.connected);
      await flushMicrotasks();
      expect(container.read(nipRsSettledProvider), isTrue);
    },
  );

  test('a snapshot that fails after a good one unsettles NIP-RS until it '
      'reads again', () async {
    final notifier = await pumpNotifier();
    expect(container.read(nipRsSettledProvider), isTrue);

    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(container.read(nipRsSettledProvider), isTrue);
    session.setStatus(SessionStatus.disconnected);
    expect(container.read(nipRsSettledProvider), isFalse);
    session.snapshotError = TimeoutException('offline');
    session.setStatus(SessionStatus.connected);
    expect(container.read(nipRsSettledProvider), isFalse);
    await flushMicrotasks();
    expect(state().syncError, isNotNull);
    expect(container.read(nipRsSettledProvider), isFalse);

    session.snapshotError = null;
    await notifier.retrySync();
    await flushMicrotasks();
    expect(container.read(nipRsSettledProvider), isTrue);
  });

  test('a snapshot a changed connection throws away unmerged leaves NIP-RS '
      'unsettled after a failed one', () async {
    final notifier = await pumpNotifier();
    session.snapshotError = TimeoutException('offline');
    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(container.read(nipRsSettledProvider), isFalse);

    // A flush's own snapshot reads, but the socket changed while it was out.
    session
      ..snapshotError = null
      ..connectionChanges = true;
    notifier.markContextRead(channelId, now);
    await notifier.flush().catchError((Object _) {});
    await flushMicrotasks();
    expect(container.read(nipRsSettledProvider), isFalse);

    session.connectionChanges = false;
    await notifier.retrySync();
    await flushMicrotasks();
    expect(container.read(nipRsSettledProvider), isTrue);
  });

  NostrEvent unreadablePeer() => NostrEvent.fromJson(
    nostr.Event.from(
      kind: 30078,
      secretKey: viewer.secret,
      content: 'not a ciphertext',
      createdAt: now,
      tags: [
        ['d', 'read-state:${'a' * 32}'],
        ['t', 'read-state'],
      ],
    ).toMap(),
  );

  test(
    'cold resume during the first read with a refused clear does not queue a second read',
    () async {
      final notifier = await pumpNotifier();
      session.setStatus(SessionStatus.connected);
      await flushMicrotasks();
      expect(
        notifier.markContextUnread(channelId, channelId: channelId),
        isTrue,
      );
      await notifier.flush();
      await flushMicrotasks();
      final first = Completer<List<NostrEvent>>();
      session.pending.add(first);
      final before = session.fetchCount;
      container.invalidate(readStateProvider);
      final restarted = container.read(readStateProvider.notifier);
      await flushMicrotasks();
      expect(session.fetchCount, before + 1);
      expect(state().isForcedUnread(channelId), isTrue);
      final peer = unreadablePeer();
      session.deliver(peer);
      expect(restarted.clearForcedUnread(channelId), isFalse);
      expect(state().syncError, isNotNull);
      (container.read(appLifecycleProvider.notifier) as _FakeAppLifecycle)
          .resume();
      await flushMicrotasks();
      first.complete([...session.retained.values, peer]);
      await flushMicrotasks();
      expect(session.fetchCount, before + 1);
      expect(container.read(nipRsSettledProvider), isFalse);
    },
  );

  for (final live in [false, true]) {
    test('resume replays a timed out publish with an unreadable '
        '${live ? "live" : "snapshot"} peer slot', () async {
      final notifier = await pumpNotifier();
      final peer = unreadablePeer();
      if (!live) session.retained['peer'] = peer;
      session.setStatus(SessionStatus.connected);
      await flushMicrotasks();
      session.timeoutAck = true;
      notifier.markContextRead(channelId, now);
      await notifier.flush();
      await flushMicrotasks();
      final pending = session.attempted.single;
      if (live) {
        session.retained['peer'] = peer;
        session.deliver(peer);
      }
      await flushMicrotasks();
      expect(container.read(nipRsSettledProvider), isFalse);
      session.timeoutAck = false;
      (container.read(appLifecycleProvider.notifier) as _FakeAppLifecycle)
          .resume();
      await flushMicrotasks();
      expect(session.attempted.map((e) => e.id), [pending.id, pending.id]);
      expect(session.attempted.last.toJson(), pending.toJson());
    });
  }

  test('a snapshot with an own record that does not decrypt leaves NIP-RS '
      'unsettled until one that does', () async {
    final notifier = await pumpNotifier();
    notifier.markContextRead(channelId, now);
    await notifier.flush();
    await flushMicrotasks();
    final published = session.retained.values.firstWhere(
      (event) => event.tags.any(
        (tag) => tag.first == 'd' && tag[1].startsWith('read-state:'),
      ),
    );
    NostrEvent garbled(String slot, {String? pubkey}) => NostrEvent(
      id: 'f' * 64,
      pubkey: pubkey ?? published.pubkey,
      createdAt: published.createdAt,
      kind: published.kind,
      tags: [
        for (final tag in published.tags)
          tag.first == 'd' ? ['d', 'read-state:$slot'] : tag,
      ],
      content: 'not a ciphertext',
      sig: published.sig,
    );
    Future<void> reread() async {
      session.setStatus(SessionStatus.disconnected);
      session.setStatus(SessionStatus.connected);
      await flushMicrotasks();
    }

    // Neither a foreign record nor a non-protocol slot blocks recovery.
    session.retained['read-state:theirs'] = garbled('b' * 32, pubkey: 'b' * 64);
    session.retained['read-state:peer'] = garbled('peer');
    await reread();
    expect(container.read(nipRsSettledProvider), isTrue);
    final key = published.tags.singleWhere((t) => t.first == 'd')[1];
    session.retained[key] = garbled(key.split(':').last);
    await reread();
    expect(container.read(nipRsSettledProvider), isFalse);

    bool markUnread() =>
        notifier.markContextUnread(otherChannelId, channelId: otherChannelId);
    expect(markUnread(), isFalse);
    notifier.markContextRead(otherChannelId, now);
    await notifier.flush();
    await flushMicrotasks();
    expect(state().syncError, isNotNull);
    final beforeRetry = session.fetchCount;
    session.retained[key] = published;
    session.deliver(published);
    final lifecycle =
        container.read(appLifecycleProvider.notifier) as _FakeAppLifecycle;
    for (var i = 0; i < 3; i++) {
      lifecycle.resume();
      await flushMicrotasks();
    }
    expect(state().syncFailed, isTrue);
    expect(session.fetchCount, beforeRetry);
    await notifier.retrySync();
    await flushMicrotasks();
    expect(session.fetchCount, beforeRetry + 1);
    expect(container.read(nipRsSettledProvider), isTrue);
    // The pending publication can now finish against the repaired slot.
    await notifier.flush();
    await flushMicrotasks();
    expect(state().syncFailed, isFalse);
    expect(container.read(nipRsSettledProvider), isTrue);

    expect(markUnread(), isTrue);
    await notifier.flush();
    session.retained[key] = garbled(key.split(':').last);
    await reread();
    expect(notifier.clearForcedUnread(otherChannelId), isFalse);
    final refusedAt = session.fetchCount;
    lifecycle.resume();
    await flushMicrotasks();
    expect(session.fetchCount, refusedAt);
    session.retained[key] = published;
    await reread();
    expect(state().isForcedUnread(otherChannelId), isFalse);
    expect(state().syncFailed, isFalse);

    for (final tag in ['read-state', readStateUnreadTag]) {
      final event = nostr.Event.from(
        kind: 30078,
        secretKey: viewer.secret,
        content: 'not a ciphertext',
        createdAt: now + 1,
        tags: [
          ['d', '$tag:${'a' * 32}'],
          ['t', tag],
        ],
      );
      final interrupted = tag == readStateUnreadTag;
      if (interrupted) session._open.single(RelaySubscriptionStatus.retrying);
      session.deliver(NostrEvent.fromJson(event.toMap()));
      expect(container.read(nipRsSettledProvider), isFalse, reason: tag);
      expect(state().syncFailed, isTrue);
      final before = session.fetchCount;
      session.deliver(published);
      await flushMicrotasks();
      expect(session.fetchCount, before);
      await notifier.retrySync();
      await flushMicrotasks();
      expect(container.read(nipRsSettledProvider), !interrupted);
      if (interrupted) {
        session._open.single(RelaySubscriptionStatus.ready);
        await flushMicrotasks();
      }
      expect(container.read(nipRsSettledProvider), isTrue);
    }
    expect(markUnread(), isTrue);
  });

  test('a legacy channel catch-up ends only a force it covers', () async {
    final notifier = await pumpNotifier();
    notifier.markContextRead(activityContextKey(channelId), now - 10);
    notifier.markContextUnread(
      msgKey,
      channelId: channelId,
      channelCatchUp: true,
    );
    notifier.markContextUnread(
      otherMsgKey,
      channelId: channelId,
      threadRootId: 'root',
    );
    expect(
      notifier.coversUndisplayedMark(
        channelId,
        threadContextKey('other'),
        const {},
      ),
      isFalse,
    );
    expect(
      notifier.coversUndisplayedMark(
        channelId,
        threadContextKey('root'),
        const {},
      ),
      isTrue,
    );
    expect(
      notifier.coversUndisplayedMark(channelId, threadContextKey('root'), {
        'msg-2': now,
      }),
      isFalse,
    );
    expect(
      notifier.coversUndisplayedMark(
        channelId,
        activityContextKey(channelId),
        const {},
      ),
      isTrue,
    );

    // An older peer advances `activity:<channel>`, not the channel frontier.
    notifier.markContextRead(activityContextKey(channelId), now);

    expect(state().isForcedUnread(msgKey), isFalse);
    // A mention, reply or DM is not read by channel catch-up; it stays.
    expect(state().isForcedUnread(otherMsgKey), isTrue);
  });

  test(
    'clearing a channel force keeps its marker and message forces',
    () async {
      final notifier = await pumpNotifier();

      notifier.markContextUnread(channelId, channelId: channelId);
      notifier.markContextUnread(msgKey, channelId: channelId);

      // Reading to the bottom ends the channel force without reading anything.
      notifier.clearForcedUnread(channelId);

      expect(state().isForcedUnread(channelId), isFalse);
      expect(state().isForcedUnread(msgKey), isTrue);
      // A never-read channel stores no frontier; the floor still reads its
      // old messages.
      expect(state().contexts[channelId], isNull);
      expect(state().effectiveTimestamp(channelId), state().retentionFloor);
    },
  );

  test('reading to the bottom while read state is not loaded fails, then '
      'clears once it loads', () async {
    final notifier = await pumpNotifier();
    notifier.markContextRead(channelId, now - 10);
    expect(notifier.markContextUnread(channelId, channelId: channelId), isTrue);
    await notifier.flush();

    // Restored from the journal, with no snapshot.
    session.failSnapshots = true;
    container.invalidate(readStateProvider);
    await settle();
    await flushMicrotasks();
    expect(state().isForcedUnread(channelId), isTrue);
    expect(notifier.clearForcedUnread(channelId), isFalse);
    expect(state().failedClears, {channelId});
    expect(state().syncError, isNotNull);

    session.failSnapshots = false;
    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(state().isForcedUnread(channelId), isFalse);
    expect(state().failedClears, isEmpty);
    expect(state().syncError, isNull);
    await notifier.flush();

    final pubkey = state().pubkey!;
    final crypto = ReadStateCrypto.tryCreate(
      nsec: config.nsec,
      pubkey: pubkey,
    )!;
    final unread = session.retained.values.singleWhere(hasValidUnreadStateTags);
    final group = decodeReadStateBlob(
      crypto.decrypt(unread.content),
      version: 2,
    )!.contexts;
    expect(
      group['ov_c:$channelId'],
      greaterThan(group['ov_s:$channelId'] ?? 0),
    );
    final peer = ReadStateManager(
      pubkey: pubkey,
      relayUrl: 'https://peer.example',
      prefs: await SharedPreferences.getInstance(),
      crypto: crypto,
      relaySession: session,
      signedEventRelay: SignedEventRelay(session: session, nsec: config.nsec),
      remoteEnabled: true,
      onChanged: () {},
    );
    addTearDown(() => peer.dispose(flushPending: false));
    await peer.initialize();
    expect(peer.activeChannelOverrides, isEmpty);
  });

  test('automatic channel-open read still clears a channel-level force for '
      'the same channel', () async {
    final notifier = await pumpNotifier();

    notifier.markContextRead(channelId, now);
    // Channel marked unread from the tile, message forced from the sheet.
    expect(notifier.markContextUnread(channelId, channelId: channelId), isTrue);
    notifier.markContextUnread(msgKey, channelId: channelId);

    notifier.markContextRead(channelId, now);

    // Opening the channel ends the channel's manual unread even though no
    // frontier moved, but the message-level force survives until acted on.
    expect(state().isForcedUnread(channelId), isFalse);
    expect(state().isForcedUnread(msgKey), isTrue);
    expect(state().locallyForcedChannelIds, {channelId});
  });
}

class _FakeRelayConfig extends RelayConfigNotifier {
  String nsec;

  _FakeRelayConfig(this.nsec);

  @override
  RelayConfig build() => RelayConfig(baseUrl: 'http://localhost:1', nsec: nsec);

  void switchTo(String baseUrl) =>
      state = RelayConfig(baseUrl: baseUrl, nsec: nsec);

  void switchAccount(String newNsec) {
    nsec = newNsec;
    state = RelayConfig(baseUrl: state.baseUrl, nsec: newNsec);
  }
}

/// Relay session that returns no history and counts the read-state fetches
/// and live subscriptions the manager makes, keeping it fully local while
/// exercising its real code paths. Its status is driven by [setStatus].
/// Stands in for auth completing, which rebuilds the session in place.
final _sessionRebuildProvider = NotifierProvider<_SessionRebuild, int>(
  _SessionRebuild.new,
);

class _SessionRebuild extends Notifier<int> {
  @override
  int build() => 0;

  void rebuild() => state++;
}

Future<void>? _subscribeGate;

class _FakeRelaySession extends RelaySessionNotifier {
  _FakeRelaySession({this.refuseLive = false, this.readyOnSubscribe = true});
  bool readyOnSubscribe;
  final bool refuseLive;
  final pending = <Completer<List<NostrEvent>>>[];
  void Function(String)? closeLive;
  int fetchCount = 0;
  int subscribeCount = 0;
  late void Function(NostrEvent) deliver;
  int liveSubscriptions = 0;

  final List<void Function(RelaySubscriptionStatus)> _open = [];

  /// A connect replays each open live subscription, whose EOSE reports
  /// ready after the connected listeners ran.
  void setStatus(SessionStatus status) {
    state = SessionState(status: status);
    if (status != SessionStatus.connected) return;
    for (final onStatusChanged in [..._open]) {
      onStatusChanged(RelaySubscriptionStatus.ready);
    }
  }

  @override
  SessionState build() {
    ref.watch(_sessionRebuildProvider);
    // Like the real session, a rebuild drops every live subscription.
    ref.onDispose(() {
      _open.clear();
      liveSubscriptions = 0;
      debugDispose();
    });
    return SessionState(
      status: refuseLive ? SessionStatus.connected : SessionStatus.disconnected,
    );
  }

  @override
  Future<ReadStateRead> fetchReadStateSnapshot({
    Duration timeout = const Duration(seconds: 8),
    ReadStateCursor? after,
    void Function()? onCompleteQuery,
  }) async => (events: await _fakeSnapshotEvents(), cursor: null, delta: false);

  Future<List<NostrEvent>> _fakeSnapshotEvents() async {
    fetchCount++;
    if (pending.isNotEmpty) return pending.removeAt(0).future;
    if (failSnapshots) throw TimeoutException('offline');
    if (snapshotError case final error?) throw error;
    return retained.values.toList();
  }

  /// Read-state events published, newest per coordinate, served back as
  /// the snapshot.
  final retained = <String, NostrEvent>{};

  /// Makes every snapshot read fail, as offline.
  bool failSnapshots = false;

  /// Fails every snapshot read with this error.
  Object? snapshotError;

  /// Makes every publish fail.
  bool failPublishes = false;
  bool timeoutAck = false;
  final attempted = <NostrEvent>[];

  /// Makes every connection fence captured from now on throw, as when the
  /// socket changes while a snapshot is out.
  bool connectionChanges = false;

  @override
  void Function() captureConnectionFence() => () {
    if (connectionChanges) {
      throw StateError('Relay connection changed; fresh snapshot required');
    }
  };

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    attempted.add(event);
    if (timeoutAck) throw RelayAckTimeoutError('no acknowledgement', timeout);
    if (failPublishes) throw StateError('publish refused');
    retained[event.tags.firstWhere((tag) => tag.first == 'd')[1]] = event;
    return event;
  }

  @override
  Future<void Function()> subscribeWithStatus(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
    required void Function(RelaySubscriptionStatus status) onStatusChanged,
    bool resumeSince = true,
  }) async {
    if (refuseLive) {
      subscribeCount++;
      onClosed?.call('subscription cap');
      throw StateError('subscription cap');
    }
    final unsubscribe = await subscribe(filter, onEvent, onClosed: onClosed);
    deliver = onEvent;
    _open.add(onStatusChanged);
    if (readyOnSubscribe) onStatusChanged(RelaySubscriptionStatus.ready);
    closeLive = (reason) {
      _open.remove(onStatusChanged);
      unsubscribe();
      onClosed?.call(reason);
    };
    return () {
      _open.remove(onStatusChanged);
      unsubscribe();
    };
  }

  @override
  Future<void Function()> subscribe(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
  }) async {
    subscribeCount++;
    liveSubscriptions++;
    final dropped = liveSubscriptionOwner;
    var open = true;
    await _subscribeGate;
    return () {
      if (dropped != liveSubscriptionOwner) open = false;
      if (open) liveSubscriptions--;
      open = false;
    };
  }
}

class _FakeAppLifecycle extends AppLifecycleNotifier {
  void resume() {
    state = AppLifecycleState.inactive;
    state = AppLifecycleState.resumed;
  }

  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
