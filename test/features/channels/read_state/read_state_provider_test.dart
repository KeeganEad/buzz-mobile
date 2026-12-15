import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_heal.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_switch.dart';
import 'package:buzz/shared/read_state/read_state_manager.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/read_state/read_state_time.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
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

  Future<ReadStateNotifier> pumpNotifier({
    Map<String, Object> Function(String pubkey)? stored,
  }) async {
    final keys = nostr.Keys.generate();
    SharedPreferences.setMockInitialValues(stored?.call(keys.public) ?? {});
    final prefs = await SharedPreferences.getInstance();
    final nsec = keys.nsec;
    config = _FakeRelayConfig(nsec);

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

  // Relay marks wait for NIP-RS: a snapshot that read, or a relay that
  // doesn't offer read state, settles it; a failed one does not, nor one
  // the relay holds but can't serve, and a publish failure after a good
  // snapshot says nothing about it.
  for (final (name, error, settled) in <(String, Object?, bool)>[
    ('reads', null, true),
    (
      'is not offered',
      const FormatException('Atomic read-state snapshot not discovered'),
      true,
    ),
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
      expect(state().nipRsSettled, isTrue);

      session.snapshotError = error;
      container.invalidate(readStateProvider);
      expect(state().nipRsSettled, isFalse);
      await settle();
      await flushMicrotasks();
      expect(state().nipRsSettled, settled);

      session.snapshotError = null;
      session.failPublishes = true;
      session.setStatus(SessionStatus.connected);
      await flushMicrotasks();
      notifier.markContextRead(channelId, now);
      await notifier.flush();
      await flushMicrotasks();
      if (error == null) {
        expect(state().syncError, isNotNull);
        expect(state().nipRsSettled, isTrue);
      }
    });
  }

  test('a snapshot that fails after a good one unsettles NIP-RS until it '
      'reads again', () async {
    final notifier = await pumpNotifier();
    expect(state().nipRsSettled, isTrue);

    session.snapshotError = TimeoutException('offline');
    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(state().syncError, isNotNull);
    expect(state().nipRsSettled, isFalse);

    session.snapshotError = null;
    await notifier.retrySync();
    await flushMicrotasks();
    expect(state().nipRsSettled, isTrue);
  });

  test('a snapshot a changed connection throws away unmerged leaves NIP-RS '
      'unsettled after a failed one', () async {
    final notifier = await pumpNotifier();
    session.snapshotError = TimeoutException('offline');
    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    expect(state().nipRsSettled, isFalse);

    // A flush's own snapshot reads, but the socket changed while it was out.
    session
      ..snapshotError = null
      ..connectionChanges = true;
    notifier.markContextRead(channelId, now);
    await notifier.flush().catchError((Object _) {});
    await flushMicrotasks();
    expect(state().nipRsSettled, isFalse);

    session.connectionChanges = false;
    await notifier.retrySync();
    await flushMicrotasks();
    expect(state().nipRsSettled, isTrue);
  });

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

    // Another account's record says nothing about this one's state.
    session.retained['read-state:theirs'] = garbled('theirs', pubkey: 'b' * 64);
    await reread();
    expect(state().nipRsSettled, isTrue);

    // Another device of this account wrote state this one can't read.
    session.retained['read-state:peer'] = garbled('peer');
    await reread();
    expect(state().nipRsSettled, isFalse);

    session.retained.remove('read-state:peer');
    await reread();
    expect(state().nipRsSettled, isTrue);
  });

  test('a legacy channel catch-up ends only a force it covers', () async {
    final notifier = await pumpNotifier();
    notifier.markContextRead(activityContextKey(channelId), now - 10);
    notifier.markContextUnread(
      msgKey,
      channelId: channelId,
      channelCatchUp: true,
    );
    notifier.markContextUnread(otherMsgKey, channelId: channelId);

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

  test('the relay heal reads only this device\'s own reads, and honors its '
      'own hand marks', () async {
    // Own reads are kept only with relay unreads built in.
    BuzzV1ActivitySwitch.debugEnabledOverride = true;
    addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
    final notifier = await pumpNotifier();
    session.setStatus(SessionStatus.connected);
    await flushMicrotasks();
    const dm = 'dm-1';
    const root = 'root-1';
    // Mobile reads a conversation on open, so a DM opened shows read.
    notifier.markContextRead(dm, 1000);
    notifier.markContextRead(channelId, 1000);
    notifier.markContextRead(threadContextKey(root), 1000);
    // A first-landing baseline is not a read this device made.
    notifier.seedContextRead(otherChannelId, 1000);
    notifier.markContextRead(msgContextKey('open'), 1000);

    ActivityRow row(String id, {String? rootId, String channel = ''}) =>
        ActivityRow(
          kind: rootId == null
              ? ActivityRowKind.channel
              : ActivityRowKind.thread,
          id: rootId ?? id,
          channelId: rootId == null ? id : channel,
          rootId: rootId,
          at: 1001,
          unread: true,
          muted: false,
          preview: const ActivityPreview(id: 'p', pubkey: 'k', createdAt: 1000),
        );
    final rows = [
      row(dm),
      row(channelId),
      row(otherChannelId),
      row(root, rootId: root, channel: channelId),
    ];
    final source = _NotifierHealSource(notifier);
    List<String> healed() => [
      for (final intent in healIntents(rows, source))
        intent.rootId ?? intent.channelId,
    ];

    expect(healed(), [dm, channelId, root]);
    expect(notifier.ownContexts, isNot(contains(otherChannelId)));

    // A message marked unread in the channel holds the channel row and
    // the thread row only when it is in that thread.
    notifier.markContextUnread(msgKey, channelId: channelId);
    expect(healed(), [dm, root]);
    notifier.markContextUnread(
      otherMsgKey,
      channelId: channelId,
      threadRootId: root,
    );
    expect(healed(), [dm]);
    notifier.markContextRead(channelId, now, clearForcedMessages: true);
    expect(healed(), [dm, channelId, root]);

    // A synced channel unread holds the channel row, not its thread row,
    // until a read passes it.
    expect(notifier.markContextUnread(channelId, channelId: channelId), isTrue);
    expect(healed(), [dm, root]);
    notifier.markContextRead(channelId, now + 5);
    expect(healed(), [dm, channelId, root]);
  });
}

/// The heal's own-reads and hand-mark inputs, straight from the notifier.
class _NotifierHealSource implements HealSource {
  _NotifierHealSource(this._notifier);

  final ReadStateNotifier _notifier;

  @override
  bool get settled => true;

  @override
  Map<String, int> own() => _notifier.ownContexts;

  @override
  HandMarks marks() => _notifier.handMarkedUnread().covers;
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
  int fetchCount = 0;
  int subscribeCount = 0;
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
    return const SessionState(status: SessionStatus.disconnected);
  }

  @override
  Future<List<NostrEvent>> fetchReadStateSnapshot({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    fetchCount++;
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
    final unsubscribe = await subscribe(filter, onEvent, onClosed: onClosed);
    _open.add(onStatusChanged);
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
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
