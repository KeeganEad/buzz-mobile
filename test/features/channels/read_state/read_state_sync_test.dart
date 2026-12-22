import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/features/activity/inbox_item.dart';
import 'package:buzz/features/activity/inbox_read_state.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_manager.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/read_state/read_state_storage.dart';
import 'package:buzz/shared/theme/community_theme_preference.dart';
import 'package:buzz/shared/read_state/thread_follows_format.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/read_state_snapshot.dart';

import '../../../helpers/signed_event.dart';

part 'read_state_sync_devices.dart';
part 'read_state_sync_live.dart';
part 'read_state_sync_expiry.dart';

class _SyncFixture {
  final channel = 'chan-1';
  final root = 'a' * 64;
  late nostr.Keys keys;
  late ReadStateCrypto crypto;
  late _MemoryRelay relay;
  late SharedPreferences prefs;
  var clock = 1800000000;

  Future<void> reset() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    keys = nostr.Keys.generate();
    crypto = ReadStateCrypto.tryCreate(nsec: keys.nsec, pubkey: keys.public)!;
    relay = _MemoryRelay();
    clock = 1800000000;
  }

  Future<ReadStateManager> device(String name) async {
    final manager = ReadStateManager(
      pubkey: keys.public,
      relayUrl: 'https://$name.example',
      prefs: prefs,
      crypto: crypto,
      relaySession: relay,
      signedEventRelay: SignedEventRelay(session: relay, nsec: keys.nsec),
      remoteEnabled: true,
      onChanged: () {},
      now: () => clock,
    );
    addTearDown(() => manager.dispose(flushPending: false));
    await manager.initialize();
    return manager;
  }

  /// A reconnect: [device] reopens a lost subscription, and the replay's
  /// ready reads the snapshot.
  Future<void> reconnect(ReadStateManager device) async {
    await device.reinitializeRemote();
    relay.ready();
    await pumpEventQueue();
  }

  /// Publishes [from] and lets [to] read the relay, as a reconnect would.
  Future<void> sync(ReadStateManager from, ReadStateManager to) async {
    await from.flush();
    relay.ready();
    await pumpEventQueue();
  }

  Iterable<Map<String, int>> readStateBlobs() => [
    for (final event in relay.retained.values)
      if (hasValidReadStateTags(event))
        decodeReadStateBlob(crypto.decrypt(event.content))!.contexts
      else if (hasValidUnreadStateTags(event))
        decodeReadStateBlob(
          crypto.decrypt(event.content),
          version: 2,
        )!.contexts,
  ];

  ReadStateManager localDevice(
    SharedPreferences prefs, {
    String relayUrl = 'https://phone.example',
    nostr.Keys? identity,
  }) {
    final manager = ReadStateManager(
      pubkey: (identity ?? keys).public,
      relayUrl: relayUrl,
      prefs: prefs,
      crypto: crypto,
      relaySession: null,
      signedEventRelay: null,
      remoteEnabled: false,
      onChanged: () {},
      now: () => clock,
    );
    addTearDown(() => manager.dispose(flushPending: false));
    return manager;
  }

  Future<_FailingStore> recordJournalWrites() async {
    final store = _FailingStore();
    SharedPreferencesStorePlatform.instance = store;
    SharedPreferences.resetStatic();
    prefs = await SharedPreferences.getInstance();
    return store;
  }

  Future<void> reopenPrefs() async {
    SharedPreferences.resetStatic();
    prefs = await SharedPreferences.getInstance();
  }

  String journalKeyOf(SharedPreferences prefs) => prefs.getKeys().singleWhere(
    (key) => key.startsWith('buzz.nip-rs.journal.v1:'),
  );
}

/// Two installations of one identity against one in-memory relay: the NIP-RS
/// Buzz profile's synced mark read, whole-channel mark unread and thread
/// follows. Each device gets its own storage scope through its own relay URL.
void main() {
  final fixture = _SyncFixture();
  setUp(fixture.reset);
  // Keep the viewport journal cases together before cross-device sync.
  final localDevice = fixture.localDevice;
  final channel = fixture.channel;
  test(
    'viewport marks save without rewriting the journal and survive restart',
    () async {
      final store = await fixture.recordJournalWrites();
      var prefs = fixture.prefs;
      final clock = fixture.clock;
      final phone = localDevice(prefs);
      await pumpEventQueue();
      final journalKey = prefs.getKeys().singleWhere(
        (key) => key.startsWith('buzz.nip-rs.journal.v1:'),
      );
      final sideKey = journalKey.replaceFirst('.v1:', '.v1.reads:');
      final journalBefore = prefs.getString(journalKey);
      var fullWrites = 0;
      store.onJournal = (raw) async {
        if (raw.startsWith('{"v":')) fullWrites++;
      };
      final marks = {
        channel: clock,
        for (final index in [1, 2, 3]) msgContextKey('message-$index'): clock,
      };
      for (final MapEntry(:key, :value) in marks.entries) {
        phone.markContextRead(key, value, fromReadingDwell: true);
        await pumpEventQueue();
      }
      // Reopen from the persistent store rather than the SharedPreferences cache.
      SharedPreferences.resetStatic();
      prefs = await SharedPreferences.getInstance();
      final reopened = localDevice(prefs);
      expect(fullWrites, 0);
      expect(prefs.getString(journalKey), journalBefore);
      expect(reopened.effectiveContexts, marks);

      expect(
        localDevice(prefs, relayUrl: 'https://other.example').effectiveContexts,
        isEmpty,
      );
      expect(
        localDevice(prefs, identity: nostr.Keys.generate()).effectiveContexts,
        isEmpty,
      );
      await pumpEventQueue();

      final side = prefs.getString(sideKey)!;
      store.fail = true;
      await reopened.flush(foldViewportReads: true);
      await prefs.reload();
      expect(prefs.getString(journalKey), journalBefore);
      expect(prefs.getString(sideKey), side);

      store.fail = false;
      final writesBeforeRetry = fullWrites;
      final retryMark = msgContextKey('after-failed-fold');
      marks[retryMark] = clock + 1;
      // A reads-only save on this same writer must retry the failed full save.
      reopened.markContextRead(retryMark, clock + 1, fromReadingDwell: true);
      await pumpEventQueue();
      expect(fullWrites, writesBeforeRetry + 1);
      expect(prefs.getString(sideKey), isNull);
      final folded = prefs.getString(journalKey);
      final foldedGeneration = (jsonDecode(folded!) as Map)['readsGen'] as int;
      expect(
        foldedGeneration,
        greaterThan((jsonDecode(side) as Map)['gen'] as int),
      );
      expect((jsonDecode(folded) as Map)['local'], {channel: clock});

      // A kill after the full save can leave a stale side record behind.
      // Inject an unrelated frontier to make a mismatched replay observable.
      for (final leftover in [
        jsonEncode({
          'gen': foldedGeneration - 1,
          'reads': {'stale': clock},
        }),
        '{"gen":',
        side,
        jsonEncode({
          'gen': foldedGeneration,
          'reads': {channel: clock - 1},
        }),
      ]) {
        await prefs.setString(sideKey, leftover);
        SharedPreferences.resetStatic();
        prefs = await SharedPreferences.getInstance();
        final recovered = localDevice(prefs);
        expect(recovered.effectiveContexts, marks);
        await recovered.flush(foldViewportReads: true);
        expect(prefs.getString(sideKey), isNull);
      }
    },
  );

  test(
    'a fenced viewport save hands off its unsaved read to the new writer',
    () async {
      await fixture.recordJournalWrites();
      var prefs = fixture.prefs;
      final clock = fixture.clock;
      final phone = localDevice(prefs);
      await pumpEventQueue();

      phone.markContextRead(channel, clock, fromReadingDwell: true);
      phone.dispose(flushPending: false);
      final successor = localDevice(prefs);
      expect(successor.getEffectiveTimestamp(channel), clock);
      await pumpEventQueue();

      SharedPreferences.resetStatic();
      prefs = await SharedPreferences.getInstance();
      expect(localDevice(prefs).getEffectiveTimestamp(channel), clock);
    },
  );

  test(
    'an open session folds a viewport record that exceeds its cap',
    () async {
      await fixture.recordJournalWrites();
      var prefs = fixture.prefs;
      final clock = fixture.clock;
      final phone = localDevice(prefs);
      await pumpEventQueue();

      for (var i = 0; i < 512; i++) {
        phone.markContextRead(
          msgContextKey('mark-$i'),
          clock,
          fromReadingDwell: true,
        );
      }
      await pumpEventQueue();
      expect(prefs.getKeys().any((key) => key.contains('.v1.reads:')), isTrue);
      phone.markContextRead(
        msgContextKey('overflow'),
        clock,
        fromReadingDwell: true,
      );
      await pumpEventQueue();
      expect(prefs.getKeys().any((key) => key.contains('.v1.reads:')), isFalse);
      SharedPreferences.resetStatic();
      prefs = await SharedPreferences.getInstance();
      expect(localDevice(prefs).effectiveContexts, hasLength(513));
    },
  );

  test(
    'publish waits for a pending viewport write and skips idle saves',
    () async {
      final store = await fixture.recordJournalWrites();
      final phone = await fixture.device('phone');
      await pumpEventQueue();
      final writing = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      var fullWrites = 0;
      store.onJournal = (raw) async {
        final record = jsonDecode(raw) as Map;
        if (record.containsKey('v')) fullWrites++;
        if (record['reads'] case final Map reads
            when reads[channel] == fixture.clock && !writing.isCompleted) {
          writing.complete();
          await release.future;
        }
      };
      final fetchesBefore = fixture.relay.fetches;
      phone.markContextRead(channel, fixture.clock, fromReadingDwell: true);
      final publishing = phone.flush();
      await writing.future.timeout(const Duration(seconds: 2));
      expect(fixture.relay.fetches, fetchesBefore);
      expect(fixture.relay.retained, isEmpty);
      expect(fullWrites, 0);

      release.complete();
      await publishing;
      expect(fixture.readStateBlobs(), [
        {channel: fixture.clock},
      ]);
      final writesAfterPublish = fullWrites;
      await phone.flush();
      expect(fullWrites, writesAfterPublish);
    },
  );

  test(
    'a side record left from before a rollback never matches a later save',
    () async {
      final store = await fixture.recordJournalWrites();
      localDevice(fixture.prefs).markContextRead(channel, fixture.clock);
      await pumpEventQueue();
      final journalKey = fixture.journalKeyOf(fixture.prefs);
      final sideKey = journalKey.replaceFirst('.v1:', '.v1.reads:');
      // What an older build leaves: a journal without `readsGen`, beside the
      // newer build's unfolded generation-1 read.
      final legacy = jsonDecode(fixture.prefs.getString(journalKey)!) as Map;
      legacy.remove('readsGen');
      await fixture.prefs.setString(journalKey, jsonEncode(legacy));
      await fixture.prefs.setString(
        sideKey,
        jsonEncode({
          'gen': 1,
          'reads': {channel: fixture.clock + 60},
        }),
      );
      store.failRemove = true;
      await fixture.reopenPrefs();
      final upgraded = localDevice(fixture.prefs);
      expect(upgraded.getEffectiveTimestamp(channel), fixture.clock);
      await pumpEventQueue();
      upgraded.dispose(flushPending: false);

      await fixture.reopenPrefs();
      expect(fixture.prefs.getString(sideKey), isNotNull);
      expect(
        (jsonDecode(fixture.prefs.getString(journalKey)!) as Map)['readsGen'],
        isNot(1),
      );
      expect(
        localDevice(fixture.prefs).getEffectiveTimestamp(channel),
        fixture.clock,
      );
    },
  );

  test('pause saves viewport reads before a slow relay answers', () async {
    await fixture.recordJournalWrites();
    final phone = await fixture.device('phone');
    await pumpEventQueue();
    final reply = msgContextKey('reply');
    phone.markContextRead(channel, fixture.clock, fromReadingDwell: true);
    phone.markContextRead(reply, fixture.clock, fromReadingDwell: true);
    await pumpEventQueue();
    final snapshot = Completer<void>();
    addTearDown(() {
      if (!snapshot.isCompleted) snapshot.complete();
    });
    fixture.relay.hold = snapshot.future;

    final pausing = phone.flush(foldViewportReads: true);
    await pumpEventQueue();
    await fixture.reopenPrefs();
    final journalKey = fixture.journalKeyOf(fixture.prefs);
    final observed =
        (jsonDecode(fixture.prefs.getString(journalKey)!) as Map)['observed']
            as Map;
    expect(observed, containsPair(channel, fixture.clock));
    expect(observed, containsPair(reply, fixture.clock));
    expect(
      fixture.prefs.getString(journalKey.replaceFirst('.v1:', '.v1.reads:')),
      isNull,
    );

    snapshot.complete();
    await pausing;
  });

  test('pause retries a failed viewport fold', () async {
    final store = await fixture.recordJournalWrites();
    final phone = localDevice(fixture.prefs);
    await pumpEventQueue();
    phone.markContextRead(channel, fixture.clock, fromReadingDwell: true);
    await pumpEventQueue();
    store.fail = true;
    store.onJournal = (raw) async {
      if (raw.startsWith('{"v":')) store.fail = false;
    };

    await phone.flush(foldViewportReads: true);
    await fixture.reopenPrefs();
    final journal =
        jsonDecode(
              fixture.prefs.getString(fixture.journalKeyOf(fixture.prefs))!,
            )
            as Map;
    expect(journal['observed'], containsPair(channel, fixture.clock));
  });

  fixture.devicesTests();
  fixture.liveTests();
  fixture.expiryTests();
}

extension on _SyncFixture {
  /// [from]'s own unread record, as it last published it.
  Map<String, int> ownUnread(ReadStateManager from) {
    final journal = ReadStateStorage(prefs).readJournal(
      '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(from.relayUrl))}',
    )!;
    final record =
        relay.retained['$readStateUnreadDTagPrefix${journal['unreadSlot']}']!;
    return decodeReadStateBlob(
      crypto.decrypt(record.content),
      version: 2,
    )!.contexts;
  }

  /// The channel group in [from]'s own unread record.
  Map<String, int> ownGroup(ReadStateManager from) {
    final blob = ownUnread(from);
    return {
      for (final key in [
        channel,
        'ov_s:$channel',
        'ov_c:$channel',
        'ov_b:$channel',
      ])
        key: ?blob[key],
    };
  }

  /// Peers' groups that overfill the unread record once merged.
  Future<void> overfill() async {
    for (var peer = 0; peer < 3; peer++) {
      relay.retained['read-state-unread-v2:peer$peer'] = _readStateEvent(
        unread: true,
        keys: keys,
        crypto: crypto,
        clientId: 'peer$peer',
        slot: 'peer$peer',
        contexts: {
          for (var index = 0; index < 160; index++)
            for (final id in ['$peer-$index'.padLeft(36, '0')]) ...{
              id: clock - 100,
              'ov_s:$id': clock - 90,
              'ov_c:$id': 0,
              'ov_b:$id': clock - 100,
            },
        },
        createdAt: clock - 50,
      );
    }
  }
}

NostrEvent _readStateEvent({
  required nostr.Keys keys,
  required ReadStateCrypto crypto,
  required String clientId,
  required String slot,
  required Map<String, int> contexts,
  required int createdAt,
  // The version-2 unread record instead of read positions.
  bool unread = false,
}) => signedBy(
  keys,
  NostrEvent(
    id: 'event-$clientId-$createdAt',
    pubkey: keys.public,
    createdAt: createdAt,
    kind: EventKind.readState,
    tags: [
      [
        'd',
        unread
            ? '$readStateUnreadDTagPrefix${_unreadSlot(slot)}'
            : '$readStateDTagPrefix$slot',
      ],
      ['t', unread ? readStateUnreadTag : 'read-state'],
    ],
    content: crypto.encrypt(
      jsonEncode(
        ReadStateBlob(
          clientId: clientId,
          contexts: contexts,
          version: unread ? 2 : 1,
        ).toJson(),
      ),
    ),
    sig: 'sig',
  ),
);

NostrEvent _followEvent({
  required ReadStateCrypto crypto,
  required nostr.Keys keys,
  required String slot,
  required Map<String, ThreadFollowChoice> choices,
  required int createdAt,
  String clientId = 'peer',
  String? content,
}) => signedBy(
  keys,
  NostrEvent(
    id: 'follow-$slot-$createdAt',
    pubkey: keys.public,
    createdAt: createdAt,
    kind: EventKind.readState,
    tags: [
      ['d', '$threadFollowsDTagPrefix$slot'],
      ['t', threadFollowsTag],
    ],
    content: crypto.encrypt(
      content ??
          ThreadFollowsBlob(
            clientId: clientId,
            entries: {
              for (final MapEntry(:key, :value) in choices.entries)
                key: {'follow': value.follow, 'at': value.at},
            },
          ).encode(),
    ),
    sig: 'sig',
  ),
);

/// A relay that keeps the newest event per coordinate and serves them all as
/// the read-state snapshot.
class _MemoryRelay extends RelaySessionNotifier {
  final retained = <String, NostrEvent>{};
  final _live = <void Function(NostrEvent)>[];
  bool failNext = false;
  int fetches = 0;

  /// Runs as each event reaches the relay, before it is stored.
  void Function(NostrEvent event)? beforePublish;
  bool offline = false;

  /// Holds each snapshot read started while set, until it completes.
  Future<void>? hold;

  /// Fails each snapshot read started while set, after any [hold].
  Object? fetchError;

  /// Delivers [event] to live subscribers without retaining it.
  void deliver(NostrEvent event) {
    for (final onEvent in List.of(_live)) {
      onEvent(event);
    }
  }

  List<NostrEvent> followEvents() => [
    for (final event in retained.values)
      if (threadFollowsSlotOf(event) != null) event,
  ];

  /// Whether each read was a delta, in order.
  final reads = <bool>[];

  /// Holds complete reads only, so a delta can finish while one waits.
  Future<void>? holdComplete;

  /// Refuses every delta, so the transport reads in full instead, as after
  /// a 400 from a relay that predates deltas.
  bool rejectDelta = false;

  /// Fails every complete read, as a link too slow for the whole snapshot
  /// does, while deltas still succeed.
  bool failComplete = false;

  /// The event ids retained when each cursor was issued. A delta from a
  /// cursor carries what has been stored since, as the relay's receive-time
  /// cursor does.
  final _cursors = <Set<String>>[];

  @override
  Future<ReadStateRead> fetchReadStateSnapshot({
    Duration timeout = const Duration(seconds: 8),
    ReadStateCursor? after,
    void Function()? onCompleteQuery,
  }) async {
    if (offline) throw TimeoutException('offline');
    fetches++;
    final held = hold;
    final error = fetchError;
    if (held != null) await held;
    if (rejectDelta) after = null;
    final seen = after == null ? null : _cursors[after.value];
    // The transport reports a complete query before it sends it.
    if (seen == null) onCompleteQuery?.call();
    if (error != null) throw error;
    final heldComplete = holdComplete;
    if (seen == null && heldComplete != null) await heldComplete;
    reads.add(seen != null);
    if (failComplete && seen == null) throw TimeoutException('slow link');
    _cursors.add({for (final event in retained.values) event.id});
    return (
      events: [
        for (final event in retained.values)
          if (seen == null || !seen.contains(event.id)) event,
      ],
      cursor: (
        origin: 'https://relay.example',
        viewer: '',
        community: '',
        value: _cursors.length - 1,
      ),
      delta: seen != null,
    );
  }

  final List<void Function(RelaySubscriptionStatus)> _statusListeners = [];

  /// Reports every live subscription ready again, as a reconnect's replay
  /// does.
  void ready() {
    for (final listener in List.of(_statusListeners)) {
      listener(RelaySubscriptionStatus.ready);
    }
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
    _statusListeners.add(onStatusChanged);
    onStatusChanged(RelaySubscriptionStatus.ready);
    return () {
      _statusListeners.remove(onStatusChanged);
      unsubscribe();
    };
  }

  @override
  Future<void Function()> subscribe(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
  }) async {
    if (offline) throw TimeoutException('offline');
    _live.add(onEvent);
    return () => _live.remove(onEvent);
  }

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    if (failNext) {
      failNext = false;
      throw TimeoutException('relay timeout');
    }
    beforePublish?.call(event);
    final d = event.tags.firstWhere((tag) => tag.first == 'd')[1];
    final head = retained[d];
    // NIP-01 replaceable: a newer created_at wins, then the lower id.
    if (head == null ||
        event.createdAt > head.createdAt ||
        event.createdAt == head.createdAt && event.id.compareTo(head.id) < 0) {
      retained[d] = event;
    }
    deliver(event);
    // What `RelaySessionNotifier._handleOk` returns: the ID only.
    return NostrEvent(
      id: event.id,
      pubkey: '',
      createdAt: 0,
      kind: 0,
      tags: [],
      content: '',
      sig: '',
    );
  }
}

/// A conforming 32-lowercase-hex unread slot named after [name].
String _unreadSlot(String name) => name.codeUnits
    .map((c) => c.toRadixString(16))
    .join()
    .padRight(32, '0')
    .substring(0, 32);

/// Shared preferences whose journal writes fail while [fail] is set.
class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore() : super.empty();
  bool fail = false;

  /// Runs on each journal write after its JSON was encoded.
  Future<void> Function(String encoded)? onJournal;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    final journal = key.contains('buzz.nip-rs.journal');
    final failing = fail;
    if (journal) await onJournal?.call(value as String);
    if (failing && journal) return false;
    return super.setValue(valueType, key, value);
  }

  /// Fails removing a side record, leaving it stored, while set.
  bool failRemove = false;

  @override
  Future<bool> remove(String key) async {
    if (failRemove && key.contains('buzz.nip-rs.journal.v1.reads:')) {
      return false;
    }
    return super.remove(key);
  }
}
