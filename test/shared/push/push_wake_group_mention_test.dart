import 'dart:async';
import 'dart:io';

import 'package:buzz/shared/push/push_wake_resolver.dart';
import 'package:buzz/shared/push/push_wake_runner.dart';
import 'package:buzz/shared/push/shown_message_store.dart';
import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/push_wake_fixture.dart';

// Room for a busy runner; no scenario here depends on how fast it is.
const _timeouts = PushWakeTimeouts(
  request: Duration(seconds: 15),
  metadata: Duration(seconds: 10),
  total: Duration(seconds: 30),
);

/// A lease that opted into group push is woken for mentions of a group I'm
/// in. The wake finds them by reading mentions of me, and shows each as the
/// relay matched it: as if it tagged me with `p`.
void main() {
  late Directory directory;
  late PushWakeFixture fixture;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('push-wake-group-');
    fixture = PushWakeFixture(directory);
  });
  tearDown(() => directory.deleteSync(recursive: true));

  List<List<Map<String, dynamic>>> mentionReads(FakePushRelay relay) => [
    for (final query in relay.queries)
      if (query.any((filter) => filter.containsKey('#t'))) query,
  ];

  test('a group mention alerts once, beside a mention by name', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final mention = relay.message(room, friend, 'you', mention: relay.me);
    final group = relay.groupMention(room, friend, 'the team');
    // Not shown: my own group mention from another device, and a mention of
    // a group I'm not in.
    relay.groupMention(room, relay.me, 'from my laptop');
    relay.groupMention(room, friend, 'others', group: 'elsewhere');

    final result = await fixture.wake(timeouts: _timeouts);

    expect(result.incomplete, isFalse);
    expect(result.notifications.map((n) => n.eventId), [group.id, mention.id]);
    final shown = result.notifications.first;
    expect(shown.category, PushWakeCategory.mention);
    expect(shown.title, 'Friend');
    expect(shown.body, 'the team');
    expect(shown.conversationTitle, '#${room.name}');
    // One read, alone, and further back than the message fetch: a community
    // with no record looks back one window for each.
    final since =
        pushWakeClock.millisecondsSinceEpoch ~/ 1000 -
        shownGroupMentionReorderWindow.inSeconds;
    expect(mentionReads(relay), [
      [
        {
          '#t': ['buzz:mentions', 'buzz:mentions-groups'],
          '#p': [relay.me.pubkey],
          'since': since,
          'limit': pushWakeMessagePageSize,
          'consistency': 'strong',
        },
      ],
    ]);

    // The next wake reads again and shows nothing twice.
    final again = await fixture.wake(timeouts: _timeouts);
    expect(again.notifications, isEmpty);
    expect(mentionReads(relay), hasLength(2));
  });

  test('the mentions read reaches further back than ordinary messages do, and '
      'shows only group mentions from there, once', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    // Shown first, so every window counts from it.
    final newest = relay.message(
      room,
      friend,
      'newest',
      mention: relay.me,
      age: Duration.zero,
    );
    final first = await fixture.wake(timeouts: _timeouts);
    expect(first.notifications.map((n) => n.eventId), [newest.id]);

    const past = Duration(seconds: 950);
    final late = relay.groupMention(room, friend, 'late team', age: past);
    // As on main, history: mentions by name, also beside a group, and DMs,
    // also ones that mention a group. The mentions read returns three.
    relay.message(room, friend, 'late you', mention: relay.me, age: past);
    relay.message(
      room,
      friend,
      'late you and team',
      mention: relay.me,
      age: past,
      extraTags: [
        ['g', 'team'],
      ],
    );
    relay.message(dm, friend, 'late dm', age: past);
    relay.groupMention(dm, friend, 'late dm team', age: past);
    // Past both windows.
    relay.groupMention(
      room,
      friend,
      'old team',
      age: const Duration(seconds: 1010),
    );

    final result = await fixture.wake(timeouts: _timeouts);
    expect(result.notifications.map((n) => n.eventId), [late.id]);
    expect(relay.eligibilityRequests.last['event_ids'], [late.id]);
    // The record still knows it on every wake that can read it again.
    for (var i = 0; i < 2; i++) {
      final again = await fixture.wake(timeouts: _timeouts);
      expect(again.notifications, isEmpty);
    }
  });

  // Shown while nothing newer has been: neither a community with no record
  // nor one with only an old baseline may fetch ordinary messages from
  // further back afterwards.
  for (final (name, baseline, reach, age, oldAge) in [
    // From before the message fetch starts, and from inside it.
    ('no record, late', null, Duration.zero, 950, 1820),
    ('no record', null, Duration.zero, 890, 1200),
    (
      'an old baseline, late',
      const Duration(hours: 3),
      pushWakeDeliveryWindow,
      950,
      1820,
    ),
    (
      'an old baseline',
      const Duration(hours: 3),
      pushWakeDeliveryWindow,
      890,
      1200,
    ),
  ]) {
    test('a group mention does not bring back older ordinary messages: '
        '$name', () async {
      final relay = fixture.addCommunity()..groupsOptIn = true;
      final store = DirectoryShownMessageStore(
        Directory('${directory.path}/late'),
        now: () => pushWakeClock,
      );
      if (baseline != null) {
        await store.recordBaseline(
          relay.community.id,
          pushWakeClock.subtract(baseline),
        );
      }
      final before = await store.newestShown(relay.community.id);
      final room = relay.channel();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final late = relay.groupMention(
        room,
        friend,
        'late team',
        age: reach + Duration(seconds: age),
      );
      final old = reach + Duration(seconds: oldAge);
      relay.message(room, friend, 'old you', mention: relay.me, age: old);
      relay.message(dm, friend, 'old dm', age: old);

      final result = await fixture.wake(store: store, timeouts: _timeouts);
      expect(result.notifications.map((n) => n.eventId), [late.id]);
      expect(await store.newestShown(relay.community.id), before);
      for (var i = 0; i < 2; i++) {
        final again = await fixture.wake(store: store, timeouts: _timeouts);
        expect(again.notifications, isEmpty);
      }
      expect(await store.newestShown(relay.community.id), before);
    });
  }

  test('a group mention never moves the message fetch past what a failed page '
      'left unread', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final store = DirectoryShownMessageStore(
      Directory('${directory.path}/pages'),
      now: () => pushWakeClock,
    );
    await store.recordBaseline(
      relay.community.id,
      pushWakeClock.subtract(const Duration(hours: 3)),
    );
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final direct = relay.message(
      dm,
      friend,
      'older dm',
      age: const Duration(minutes: 57),
    );
    // An ordinary message, but only the mentions read reaches it.
    final beside = relay.groupMention(
      dm,
      friend,
      'dm for the team',
      age: const Duration(minutes: 12),
    );
    for (var i = 0; i < pushWakeMessagePageSize + 5; i++) {
      relay.message(dm, relay.me, 'mine $i', age: const Duration(minutes: 5));
    }
    final group = relay.groupMention(
      room,
      friend,
      'the team',
      age: Duration.zero,
    );

    relay.laterPagesFail = true;
    final before = await store.newestShown(relay.community.id);
    final cut = await fixture.wake(store: store, timeouts: _timeouts);
    expect(cut.failedCommunityIds, [relay.communityId]);
    expect(cut.notifications.map((n) => n.eventId), {group.id, beside.id});
    expect(await store.newestShown(relay.community.id), before);

    relay.laterPagesFail = false;
    final next = await fixture.wake(store: store, timeouts: _timeouts);
    expect(next.notifications.map((n) => n.eventId), [direct.id]);
  });

  test('the mentions read starts from the newest group mention shown, and the '
      'message fetch does not', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final store = DirectoryShownMessageStore(
      Directory('${directory.path}/start'),
      now: () => pushWakeClock,
    );
    await store.recordBaseline(
      relay.community.id,
      pushWakeClock.subtract(const Duration(hours: 3)),
    );
    final room = relay.channel();
    final friend = relay.person('Friend');
    int? mentionsSince() => mentionReads(relay).last.single['since'] as int?;
    int at(Duration age) =>
        pushWakeClock.subtract(age).millisecondsSinceEpoch ~/ 1000;

    final group = relay.groupMention(
      room,
      friend,
      'the team',
      age: const Duration(minutes: 10),
    );
    final first = await fixture.wake(store: store, timeouts: _timeouts);
    expect(first.notifications.map((n) => n.eventId), [group.id]);
    expect(
      mentionsSince(),
      at(pushWakeDeliveryWindow + shownGroupMentionReorderWindow),
    );

    // An older one never moves it back, even when it is the only one the
    // relay allows.
    final older = relay.groupMention(
      room,
      friend,
      'the team before',
      age: const Duration(minutes: 20),
    );
    relay.queued = {older.id};
    for (final expected in [
      [older.id],
      <String>[],
    ]) {
      final again = await fixture.wake(store: store, timeouts: _timeouts);
      expect(again.notifications.map((n) => n.eventId), expected);
      expect(
        mentionsSince(),
        at(const Duration(minutes: 10) + shownGroupMentionReorderWindow),
      );
    }
    final message = relay.queries.firstWhere(
      (query) => !query.any((f) => f.containsKey('#t')),
    );
    expect(
      message.first['since'],
      at(pushWakeDeliveryWindow + shownMessageReorderWindow),
    );
    final last = relay.queries.lastWhere(
      (query) =>
          query.any((f) => f.containsKey('since')) &&
          !query.any((f) => f.containsKey('#t')),
    );
    expect(last.first['since'], message.first['since']);
  });

  test(
    'a wake that finishes late never moves the mentions read back',
    () async {
      final relay = fixture.addCommunity()..groupsOptIn = true;
      final store = DirectoryShownMessageStore(
        Directory('${directory.path}/overlap'),
        now: () => pushWakeClock,
      );
      await store.recordBaseline(
        relay.community.id,
        pushWakeClock.subtract(const Duration(hours: 3)),
      );
      final room = relay.channel();
      final friend = relay.person('Friend');
      final older = relay.groupMention(
        room,
        friend,
        'the team before',
        age: const Duration(minutes: 50),
      );
      final release = Completer<void>();
      final held = HeldClaimShownMessageStore(store, older.id, release.future);
      final late = fixture.wake(store: held, timeouts: _timeouts);
      while (!held.entered) {
        await Future<void>.delayed(Duration.zero);
      }

      // The next wake shows a newer mention while the first still claims.
      final newer = relay.groupMention(
        room,
        friend,
        'the team',
        age: Duration.zero,
      );
      relay.queued = {newer.id};
      final next = await fixture.wake(
        store: DirectoryShownMessageStore(
          Directory('${directory.path}/overlap'),
          now: () => pushWakeClock,
        ),
        timeouts: _timeouts,
      );
      expect(next.notifications.map((n) => n.eventId), [newer.id]);
      release.complete();
      expect((await late).notifications.map((n) => n.eventId), [older.id]);

      // Unshown, and too far behind the newest one to be news.
      relay.queued = null;
      relay.groupMention(
        room,
        friend,
        'long ago',
        age: const Duration(seconds: 2200),
      );
      final last = await fixture.wake(store: store, timeouts: _timeouts);
      expect(last.notifications, isEmpty);
      expect(
        mentionReads(relay).last.single['since'],
        pushWakeClock.millisecondsSinceEpoch ~/ 1000 -
            shownGroupMentionReorderWindow.inSeconds,
      );
    },
  );

  test('a group mention in a muted conversation is not shown', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final muted = relay.dmChannel();
    relay.mute(muted);
    final room = relay.channel();
    final friend = relay.person('Friend');
    relay.groupMention(muted, friend, 'muted team');
    final shown = relay.groupMention(room, friend, 'the team');

    final result = await fixture.wake(timeouts: _timeouts);

    expect(result.notifications.map((n) => n.eventId), [shown.id]);
  });

  test('a lease that did not opt in makes no mentions read', () async {
    final relay = fixture.addCommunity();
    final room = relay.channel();
    final friend = relay.person('Friend');
    final mention = relay.message(room, friend, 'you', mention: relay.me);
    relay.groupMention(room, friend, 'the team');

    final result = await fixture.wake(timeouts: _timeouts);

    expect(result.notifications.map((n) => n.eventId), [mention.id]);
    expect(mentionReads(relay), isEmpty);

    // Nor does one that opted into groups without preview eligibility.
    relay
      ..groupsOptIn = true
      ..groupsEligibility = false;
    await fixture.wake(timeouts: _timeouts);
    expect(mentionReads(relay), isEmpty);
  });

  test('a mentions read that fails leaves the wake as it was', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final failures = <String, http.Response Function()>{
      'refused': () => http.Response('bad filter', 400),
      'busy': () => http.Response('busy', 503),
      'unreachable': () => throw const SocketException('connection refused'),
      'malformed': () => http.Response(
        '[{',
        200,
        headers: {'content-type': 'application/json'},
      ),
    };
    for (final MapEntry(:key, :value) in failures.entries) {
      final mention = relay.message(room, friend, key, mention: relay.me);
      final group = relay.groupMention(room, friend, 'team $key');
      relay.mentionsResponse = value;

      final result = await fixture.wake(timeouts: _timeouts);

      expect(result.notifications.map((n) => n.eventId), [
        mention.id,
      ], reason: key);
      expect(result.incomplete, isFalse, reason: key);
      expect(result.relayBusy, isFalse, reason: key);
      expect(result.unreported, isFalse, reason: key);

      // Nothing was claimed for it, so the next wake shows it.
      relay.mentionsResponse = null;
      final next = await fixture.wake(timeouts: _timeouts);
      expect(next.notifications.map((n) => n.eventId), [group.id], reason: key);
    }
  });

  test('a mentions read that hangs never holds the messages past the '
      'generic notification', () {
    fakeAsync((async) {
      final relay = fixture.addCommunity()..groupsOptIn = true;
      final room = relay.channel();
      final friend = relay.person('Friend');
      final mention = relay.message(room, friend, 'you', mention: relay.me);
      relay.groupMention(room, friend, 'the team');
      relay.mentionsHold = Completer<void>();
      const untilGeneric = Duration(seconds: 2);

      PushWakeResult? result;
      fixture
          .wake(
            store: _MemoryShownStore(),
            timeouts: const PushWakeTimeouts(untilGeneric: untilGeneric),
          )
          .then((r) => result = r);
      async.elapse(untilGeneric - const Duration(milliseconds: 1));

      expect(result, isNotNull);
      expect(result!.notifications.map((n) => n.eventId), [mention.id]);
      expect(result!.incomplete, isFalse);
    });
  });

  test('messages fetched just before the generic notification answer before '
      'it, whatever the mentions read is doing', () {
    fakeAsync((async) {
      final relay = fixture.addCommunity()..groupsOptIn = true;
      final room = relay.channel();
      final friend = relay.person('Friend');
      final mention = relay.message(room, friend, 'you', mention: relay.me);
      relay.mentionsHold = Completer<void>();
      final fetch = relay.hold = Completer<void>();
      const untilGeneric = Duration(seconds: 2);
      // The fetch answers inside the margin before the generic notification.
      Timer(const Duration(milliseconds: 1950), fetch.complete);

      PushWakeResult? result;
      fixture
          .wake(
            store: _MemoryShownStore(),
            timeouts: const PushWakeTimeouts(untilGeneric: untilGeneric),
            // The wake's budget follows fake time.
            stopwatch: clock.stopwatch,
          )
          .then((r) => result = r);
      async.elapse(untilGeneric - const Duration(milliseconds: 1));

      expect(result, isNotNull);
      expect(result!.notifications.map((n) => n.eventId), [mention.id]);
    });
  });

  test('only the mentions the relay woke this phone for are shown', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final queued = relay.groupMention(room, friend, 'queued');
    // Named by `p` beside a group, the union passes the hellthread limit:
    // the relay queued no wake, whatever the phone counts.
    relay.message(
      room,
      friend,
      'everyone',
      extraMentions: List.generate(19, (_) => nostr.Keys.generate().public),
      extraTags: [
        ['g', 'team'],
      ],
    );
    final unqueued = relay.groupMention(room, friend, 'not queued');
    relay.queued = {queued.id};

    final result = await fixture.wake(timeouts: _timeouts);

    expect(result.notifications.map((n) => n.eventId), [queued.id]);
    // Every group candidate went to eligibility under the lease's address.
    final asked = relay.eligibilityRequests.single;
    expect(asked['installation_id'], FakePushRelay.eligibilityInstallation);
    expect(asked['event_ids'], hasLength(3));
    // The others stay unclaimed, so a later wake can still show them once
    // the relay has queued them.
    relay.queued = {queued.id, unqueued.id};
    final next = await fixture.wake(timeouts: _timeouts);
    expect(next.notifications.map((n) => n.eventId), [unqueued.id]);
  });

  test('ordinary alerts on an opted-in lease are exactly as on main', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final mention = relay.message(room, friend, 'you', mention: relay.me);
    final direct = relay.message(dm, friend, 'hi');
    // 20 named besides me: over the hellthread limit, which still counts
    // for a message the subscriptions fetched.
    relay.message(
      room,
      friend,
      'crowded',
      mention: relay.me,
      extraMentions: List.generate(20, (_) => nostr.Keys.generate().public),
    );
    // The relay would refuse them all, but ordinary alerts never ask it.
    relay.queued = {};

    final result = await fixture.wake(timeouts: _timeouts);

    expect(result.notifications.map((n) => n.eventId).toSet(), {
      mention.id,
      direct.id,
    });
    expect(relay.eligibilityRequests, isEmpty);
  });

  test('a failed eligibility check drops only the group mentions', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final mention = relay.message(room, friend, 'you', mention: relay.me);
    final group = relay.groupMention(room, friend, 'the team');
    final failures = <String, http.Response Function()>{
      'busy': () => http.Response('busy', 503),
      'malformed': () => http.Response(
        '{"eligible_event_ids":"no"}',
        200,
        headers: {'content-type': 'application/json'},
      ),
    };
    for (final MapEntry(:key, :value) in failures.entries) {
      relay.eligibleResponse = value;
      final result = await fixture.wake(timeouts: _timeouts);
      expect(
        result.notifications.map((n) => n.eventId),
        key == 'busy' ? [mention.id] : isEmpty,
        reason: key,
      );
      expect(result.failedCommunityIds, isEmpty, reason: key);
    }
    // Nothing was claimed for it, so the next wake shows it.
    relay.eligibleResponse = null;
    final next = await fixture.wake(timeouts: _timeouts);
    expect(next.notifications.map((n) => n.eventId), [group.id]);
  });

  test('a wake that joins a run in progress still gets the read', () async {
    final relay = fixture.addCommunity()..groupsOptIn = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final first = relay.message(room, friend, 'first', mention: relay.me);
    final runner = PushWakeRunner(
      (timeouts) => fixture.wake(timeouts: timeouts),
      budget: _timeouts.total,
    );
    final fetch = relay.hold = Completer<void>();

    final run = runner.wake();
    // The first pass has had its mentions answer, and its message fetch is
    // still out when the next wake arrives with a group mention.
    while (mentionReads(relay).isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    final group = relay.groupMention(room, friend, 'the team');
    final joined = runner.wake();
    relay.hold = null;
    fetch.complete();

    final result = await run;
    expect(await joined, same(result));
    expect(result.notifications.map((n) => n.eventId), {first.id, group.id});
    expect(mentionReads(relay), hasLength(2));
  });
}

/// Shown messages in memory, so a fake-time wake never waits on real files.
class _MemoryShownStore implements ShownMessageStore {
  final _shown = <String>{};

  @override
  Future<ShownRecordNewest?> newestShown(String community) async => null;

  @override
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  }) async {}

  @override
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt, {
    Duration window = shownMessageReorderWindow,
    bool movesNewest = true,
  }) async => _shown.add('$community:$eventId');

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt,
  ) async => _shown.add('$community:$eventId');
}
