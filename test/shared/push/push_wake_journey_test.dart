import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/push/foreground_shown_recorder.dart';
import 'package:buzz/shared/push/push_avatar_cache.dart';
import 'package:buzz/shared/push/push_wake_groups.dart'
    show PushWakeGroupMemory, pushWakeUnknownRetry;
import 'package:buzz/shared/push/push_wake_resolver.dart';
import 'package:buzz/shared/push/shown_message_store.dart';

import 'package:buzz/shared/push/push_wake_runner.dart';
import 'package:buzz/shared/push/android_push_wake.dart'
    show pushWakeChannelPayload;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/push_wake_fixture.dart';

// Payload and pagination assertions allow for a busy test runner.
// The deadline scenarios below supply their own short budgets.
const _contentTimeouts = PushWakeTimeouts(
  request: Duration(seconds: 15),
  metadata: Duration(seconds: 10),
  total: Duration(seconds: 30),
);

void main() {
  late Directory directory;
  late PushWakeFixture fixture;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('push-wake-');
    fixture = PushWakeFixture(directory);
  });
  tearDown(() => directory.deleteSync(recursive: true));

  // The message fetches a relay saw, without the name lookups after them.
  Iterable<List<Map<String, dynamic>>> messageQueries(FakePushRelay relay) =>
      relay.queries.where((query) => query.first.containsKey('since'));

  // Records a message as shown [age] ago, as an earlier wake would have.
  Future<void> shownAgo(FakePushRelay relay, Duration age) async {
    expect(
      await fixture.openStore().claim(
        relay.communityId,
        age.inSeconds.toRadixString(16).padLeft(64, '0'),
        pushWakeClock.subtract(age),
      ),
      isTrue,
    );
  }

  group('a message the app received in the foreground', () {
    ForegroundShownRecorder appRecorder(FakePushRelay relay) =>
        ForegroundShownRecorder(
          communityId: relay.communityId,
          myPubkey: relay.me.pubkey,
          subscriptions: relay.community.pushSubscriptionState.authoritative,
          isForeground: () => true,
          openStore: () async => fixture.openStore(),
          reporter: const NoopDiagnosticReporter(),
        );

    test('a group mention seen in the app does not notify from a later, '
        'unrelated wake', () async {
      final relay = fixture.addCommunity();
      relay.groupMentions = true;
      final room = relay.channel();
      final friend = relay.person('Friend');
      final eng = relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
      );
      final mention = relay.message(
        room,
        friend,
        '@eng ship it',
        extraTags: [
          ['g', eng],
        ],
        age: const Duration(minutes: 2),
      );
      // Seen live while the app was open; then the app goes to the
      // background.
      var foreground = true;
      final recording = ForegroundShownRecorder(
        communityId: relay.communityId,
        myPubkey: relay.me.pubkey,
        subscriptions: relay.community.pushSubscriptionState.authoritative,
        isForeground: () => foreground,
        openStore: () async => fixture.openStore(),
        reporter: const NoopDiagnosticReporter(),
        groupMentions: () async => true,
      )..observe(mention);
      await recording.idle;
      foreground = false;

      // A push for something else in another community wakes the phone.
      final other = fixture.addCommunity();
      final unrelated = other.message(
        other.dmChannel(),
        other.person('Other'),
        'hello',
      );
      final result = await fixture.wake();

      expect(result.notifications.map((n) => n.eventId), [unrelated.id]);
      // And once nothing ordinary is waiting, still no banner for it.
      expect((await fixture.wake()).notifications, isEmpty);
    });

    for (final groupMentions in [false, true]) {
      test(
        'group mentions seen in the app ${groupMentions ? 'count against '
                  'their own cap' : 'are not recorded with group mentions off'}'
        ', and never take an ordinary record\'s place',
        () async {
          const kept = DirectoryShownMessageStore.maxRecorded;
          final relay = fixture.addCommunity();
          relay.groupMentions = groupMentions;
          final room = relay.channel();
          final friend = relay.person('Friend');
          final eng = relay.group(
            'eng',
            joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
          );
          // The ordinary records at their cap, the oldest a DM from ten
          // minutes ago.
          final store = fixture.openStore();
          final dm = pushWakeClock.subtract(const Duration(minutes: 10));
          await store.recordShown(relay.communityId, _hex(1), dm);
          for (var n = 2; n <= kept; n++) {
            await store.recordShown(
              relay.communityId,
              _hex(n),
              pushWakeClock.subtract(Duration(milliseconds: (kept - n) * 200)),
            );
          }
          // Group mentions seen in the app.
          final recording = ForegroundShownRecorder(
            communityId: relay.communityId,
            myPubkey: relay.me.pubkey,
            subscriptions: relay.community.pushSubscriptionState.authoritative,
            isForeground: () => true,
            openStore: () async => fixture.openStore(),
            reporter: const NoopDiagnosticReporter(),
            groupMentions: () async => groupMentions,
          );
          final mentions = [
            for (var i = 0; i < 20; i++)
              relay.message(
                room,
                friend,
                '@eng $i',
                extraTags: [
                  ['g', eng],
                ],
                age: Duration(seconds: 30 - i),
              ),
          ];
          for (final mention in mentions) {
            recording.observe(mention);
          }
          await recording.idle;
          await (fixture.openStore() as DirectoryShownMessageStore)
              .trimRecorded(relay.communityId);

          // The DM is still recorded.
          expect(await store.isShown(relay.communityId, _hex(1), dm), isTrue);
          final recorded = [
            for (final mention in mentions)
              await store.isShown(
                relay.communityId,
                mention.id,
                DateTime.fromMillisecondsSinceEpoch(
                  mention.createdAt * 1000,
                  isUtc: true,
                ),
              ),
          ];
          expect(recorded.every((shown) => shown == groupMentions), isTrue);
        },
      );
    }

    test('does not notify on the first wake, which still looks back one '
        'reorder window from now', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      relay.message(dm, friend, 'history', age: const Duration(minutes: 25));
      final seen = relay.message(
        dm,
        friend,
        'seen in the app',
        age: const Duration(minutes: 14),
      );
      final missed = relay.message(dm, friend, 'arrived with the app closed');

      final recording = appRecorder(relay)..observe(seen);
      await recording.idle;
      final result = await fixture.wake();

      expect(result.notifications.map((n) => n.eventId), [missed.id]);
    });

    test('past the bound on its records still does not notify, and a '
        'message it never received still does', () async {
      const kept = DirectoryShownMessageStore.maxRecorded;
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      // Received in the app over days during which no wake ran.
      final store = fixture.openStore();
      for (var n = 0; n < kept + 600; n++) {
        await store.recordShown(
          relay.communityId,
          n.toRadixString(16).padLeft(64, '0'),
          pushWakeClock.subtract(Duration(minutes: 30 + n)),
        );
      }
      final seen = relay.message(
        dm,
        friend,
        'seen in the app',
        age: const Duration(minutes: 1),
      );
      final missed = relay.message(dm, friend, 'arrived with the app closed');

      final recording = appRecorder(relay)..observe(seen);
      await recording.idle;
      final claims = [
        for (final entry in directory.listSync(recursive: true))
          if (entry is File && entry.uri.pathSegments.last.startsWith('c-'))
            entry,
      ];
      expect(
        claims.length,
        lessThanOrEqualTo(kept + DirectoryShownMessageStore.maxPrunedPerWake),
      );
      final result = await fixture.wake();

      expect(result.notifications.map((n) => n.eventId), [missed.id]);
    });

    test('does not hide an older one it never received', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      // The last wake was two hours ago.
      final old = relay.message(
        dm,
        friend,
        'old',
        age: const Duration(hours: 2),
      );
      expect(
        await fixture.openStore().claim(
          relay.communityId,
          old.id,
          DateTime.fromMillisecondsSinceEpoch(
            old.createdAt * 1000,
            isUtc: true,
          ),
        ),
        isTrue,
      );
      final missed = relay.message(
        dm,
        friend,
        'sent while the phone was offline',
        age: const Duration(minutes: 50),
      );
      final seen = relay.message(
        dm,
        friend,
        'seen in the app',
        age: const Duration(minutes: 1),
      );

      final recording = appRecorder(relay)..observe(seen);
      await recording.idle;
      final result = await fixture.wake();

      expect(result.notifications.map((n) => n.eventId), [missed.id]);
      // The wake fetched both, so the next one starts after them.
      expect((await fixture.wake()).notifications, isEmpty);
    });

    // Records [count] DMs as received in the app, one every [spacing] and
    // ending now, after a wake two hours ago.
    Future<List<NostrEvent>> receivedInApp(
      FakePushRelay relay,
      int count,
      Duration spacing,
    ) async {
      await shownAgo(relay, const Duration(hours: 2));
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final received = [
        for (var i = count - 1; i >= 0; i--)
          relay.message(
            dm,
            friend,
            'seen in the app',
            at: pushWakeClock.subtract(spacing * i),
          ),
      ];
      final recording = appRecorder(relay);
      received.forEach(recording.observe);
      await recording.idle;
      return received;
    }

    test('more than one fetch can read moves the next fetch past them, '
        'with one generic notification', () async {
      final relay = fixture.addCommunity();
      final received = await receivedInApp(
        relay,
        260,
        const Duration(seconds: 15),
      );

      final first = await fixture.wake();
      expect(first.incomplete, isTrue);
      expect(first.notifications, isEmpty);

      final before = messageQueries(relay).length;
      final second = await fixture.wake();
      expect(second.incomplete, isFalse);
      expect(second.notifications, isEmpty);
      expect(messageQueries(relay).length - before, lessThanOrEqualTo(2));
      expect(
        (await fixture.openStore().newestShown(relay.communityId))?.at,
        DateTime.fromMillisecondsSinceEpoch(
          received.last.createdAt * 1000,
          isUtc: true,
        ),
      );
    });

    test('a fetch that reads them all moves the next fetch past them and '
        'prunes the old records', () async {
      final relay = fixture.addCommunity();
      await receivedInApp(relay, 60, const Duration(minutes: 1));

      final first = await fixture.wake();
      expect(first.incomplete, isFalse);
      expect(first.notifications, isEmpty);

      final before = messageQueries(relay).length;
      expect((await fixture.wake()).notifications, isEmpty);
      expect(messageQueries(relay).length - before, 1);

      // Watermarks older than the reorder window go; what was shown stays
      // only as long as some read can still reach it.
      final seconds = pushWakeClock.millisecondsSinceEpoch ~/ 1000;
      final markers = [
        for (final entry in directory.listSync(recursive: true))
          if (entry is File) entry.uri.pathSegments.last,
      ];
      expect(markers, isNotEmpty);
      for (final marker in markers) {
        expect(
          int.parse(marker.split('-')[1]),
          greaterThanOrEqualTo(
            seconds -
                (marker.startsWith('c-')
                        ? shownMessageRetention
                        : shownMessageReorderWindow)
                    .inSeconds,
          ),
          reason: marker,
        );
      }
    });
  });

  for (final upgraded in [false, true]) {
    test('a future-dated DM fetched again does not hide an older one'
        '${upgraded ? ', after the first claim in the layout before watermarks '
                  'had their own directory' : ''}', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      // Sent from a phone whose clock runs 12 minutes fast.
      final stamp = pushWakeClock.add(const Duration(minutes: 12));
      final ahead = relay.message(dm, friend, 'from the future', at: stamp);
      final later = pushWakeClock.add(const Duration(minutes: 6));

      if (upgraded) {
        // As the release before claimed it: a claim marker at the stamp and a
        // watermark beside it, capped at the claim time.
        String name(String kind, DateTime time) =>
            '$kind-${(time.millisecondsSinceEpoch ~/ 1000).toString().padLeft(12, '0')}-${ahead.id}';
        final community = Directory(
          '${directory.path}/${sha256.convert(relay.communityId.codeUnits)}',
        )..createSync(recursive: true);
        File('${community.path}/${name('c', stamp)}').createSync();
        File('${community.path}/${name('w', pushWakeClock)}').createSync();
      } else {
        expect((await fixture.wake()).notifications.map((n) => n.eventId), [
          ahead.id,
        ]);
      }
      expect((await fixture.wake(at: later)).notifications, isEmpty);
      // Inside the first wake's window, but committed after the second read
      // it, or on a page that read failed.
      final unseen = relay.message(
        dm,
        friend,
        'arrived late',
        at: pushWakeClock.subtract(const Duration(minutes: 10)),
      );

      final result = await fixture.wake(at: later);
      expect(result.notifications.map((n) => n.eventId), [unseen.id]);
      expect((await fixture.wake(at: later)).notifications, isEmpty);
    });
  }

  test('a DM and a mention notify, and nothing else does', () async {
    final relay = fixture.addCommunity();
    final dm = relay.dmChannel();
    final muted = relay.dmChannel();
    final room = relay.channel();
    final friend = relay.person('Friend');
    final bystander = relay.person('Bystander');
    relay.mute(muted);

    final direct = relay.message(dm, friend, 'hello **there**');
    final mention = relay.message(
      room,
      friend,
      'look at this',
      mention: relay.me,
    );
    // Not notifying: my own message from another device, a muted DM, a
    // hellthread tagging more people than the limit, chatter that doesn't
    // mention me, and a message with no text.
    relay.message(dm, relay.me, 'sent from my laptop');
    relay.message(muted, friend, 'muted');
    relay.message(
      room,
      friend,
      'everyone!',
      mention: relay.me,
      extraMentions: List.generate(20, (_) => nostr.Keys.generate().public),
    );
    relay.message(room, bystander, 'unrelated');
    relay.message(dm, friend, '`` ``');

    final result = await fixture.wake();

    expect(result.incomplete, isFalse);
    expect(result.notifications.map((n) => n.eventId), [mention.id, direct.id]);

    // Messages are read from the writer, so one that just arrived is not
    // missed to a lagging replica. Names can come from any replica.
    for (final filter in relay.queries.expand((query) => query)) {
      expect(
        filter['consistency'],
        filter.containsKey('since') ? 'strong' : isNull,
        reason: '$filter',
      );
    }
    final [first, second] = result.notifications;
    expect(first.category, PushWakeCategory.mention);
    expect(first.title, 'Friend');
    expect(first.body, 'look at this');
    expect(first.conversationTitle, '#${room.name}');
    expect(first.target.channelId, room.id);
    expect(first.target.eventId, mention.id);
    expect(second.category, PushWakeCategory.directMessage);
    expect(second.body, 'hello there');
    expect(second.conversationTitle, isNull);
    expect(second.conversationId, isNot(first.conversationId));

    // Tapping a reply opens the thread of the message it answers, as in the
    // inbox: a reply to a reply opens its direct parent's thread, and a
    // broadcast reply is a top-level message with no thread.
    List<List<String>> replyTo(NostrEvent root, [NostrEvent? parent]) => [
      ['e', root.id, '', 'root'],
      ['e', (parent ?? root).id, '', 'reply'],
    ];
    final start = relay.message(dm, friend, 'thread start');
    final reply = relay.message(
      dm,
      friend,
      'first reply',
      extraTags: replyTo(start),
    );
    final nested = relay.message(
      dm,
      friend,
      'reply to the reply',
      extraTags: replyTo(start, reply),
    );
    final broadcast = relay.message(
      dm,
      friend,
      'also for the channel',
      extraTags: [
        ...replyTo(start, reply),
        ['broadcast', '1'],
      ],
    );
    expect(
      {
        for (final n in (await fixture.wake()).notifications)
          n.eventId: n.target.threadRootId,
      },
      {
        start.id: null,
        reply.id: start.id,
        nested.id: reply.id,
        broadcast.id: null,
      },
    );

    // Names come from signed events only. A profile or channel name that
    // fails verification leaves the short key and no channel name, and the
    // message still shows.
    final stranger = relay.person('Impostor', forged: true);
    final lookalike = relay.channel(forged: true);
    final forged = relay.message(
      lookalike,
      stranger,
      'trust me',
      mention: relay.me,
    );
    final unnamed = (await fixture.wake()).notifications.single;
    expect(unnamed.eventId, forged.id);
    expect(unnamed.title, shortPubkey(stranger.pubkey));
    expect(unnamed.conversationTitle, isNull);
  });

  test('a mention of a group the user is in notifies like a mention, from '
      'when they joined', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    // A DM lease too: a group mention in a channel is still a mention.
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final joined = pushWakeClock.subtract(const Duration(minutes: 10));
    // Added again later while already in it: the join time stays.
    final eng = relay.group(
      'eng',
      joinedAt: joined,
      readdedAt: pushWakeClock.subtract(const Duration(minutes: 2)),
    );
    final design = relay.group(
      'design',
      mentionable: false,
      joinedAt: joined,
      others: List.generate(30, (_) => nostr.Keys.generate().public),
    );
    final legacy = relay.group(
      'legacy',
      mentionable: false,
      labelOnly: true,
      joinedAt: joined,
    );
    final ops = relay.group('ops');
    final left = relay.group(
      'left',
      joinedAt: joined,
      leftAt: joined.add(const Duration(minutes: 1)),
    );
    final gone = relay.group('gone', joinedAt: joined, leaveNoticeLost: true);
    final crowd = relay.group(
      'crowd',
      joinedAt: joined,
      others: List.generate(20, (_) => nostr.Keys.generate().public),
    );
    // A group the user isn't in, whose members still count: with the user,
    // 21 people.
    final others = relay.group(
      'others',
      others: List.generate(20, (_) => nostr.Keys.generate().public),
    );
    List<List<String>> g(String id) => [
      ['g', id],
    ];

    final mention = relay.message(
      room,
      friend,
      '@eng ship it',
      extraTags: g(eng),
    );
    // Not notifying: a group that isn't mentionable (with or without the
    // relay's label), one the user isn't in or has left (even when only its
    // newest roster says so), one whose members
    // pass the lease's limit, one that does with another group's members,
    // and a mention from before the user joined.
    relay.message(room, friend, '@design look', extraTags: g(design));
    relay.message(room, friend, '@legacy look', extraTags: g(legacy));
    relay.message(room, friend, '@ops look', extraTags: g(ops));
    relay.message(room, friend, '@left look', extraTags: g(left));
    relay.message(room, friend, '@gone look', extraTags: g(gone));
    relay.message(room, friend, '@crowd look', extraTags: g(crowd));
    relay.message(
      room,
      friend,
      '@eng @others look',
      extraTags: [...g(eng), ...g(others)],
    );
    relay.message(
      room,
      friend,
      '@eng old news',
      extraTags: g(eng),
      at: joined.subtract(const Duration(minutes: 1)),
    );
    final direct = relay.message(dm, friend, 'hi');
    // A mention of the user that also names a group that isn't mentionable:
    // that group reaches nobody, so the mention shows.
    final named = relay.message(
      room,
      friend,
      'look @design',
      mention: relay.me,
      extraTags: g(design),
    );

    // The ordinary filters' messages come first: their wake reads no group
    // state at all.
    final first = await fixture.wake();

    expect(first.incomplete, isFalse);
    expect(
      {for (final n in first.notifications) n.eventId: n.category},
      {
        direct.id: PushWakeCategory.directMessage,
        named.id: PushWakeCategory.mention,
      },
    );
    expect(
      relay.queries.where(FakePushRelay.asksAboutGroups),
      isEmpty,
      reason: 'group reads wait until nothing else shows',
    );

    // The group mention's own wake finds nothing else new, so it looks for
    // group mentions. A group past the limit is known to be quiet, so the
    // wake is complete.
    final second = await fixture.wake();

    expect(second.incomplete, isFalse);
    expect(
      {for (final n in second.notifications) n.eventId: n.category},
      {mention.id: PushWakeCategory.mention},
    );
    expect(second.notifications.single.target.channelId, room.id);
    expect(second.notifications.single.title, 'Friend');
  });

  test('group reads never cost what the ordinary filters find', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(minutes: 10)),
    );
    final mention = relay.message(
      room,
      friend,
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    const short = PushWakeTimeouts(
      request: Duration(milliseconds: 300),
      metadata: Duration(milliseconds: 100),
      total: Duration(milliseconds: 800),
    );

    // A DM on the first page shows, named, though every group read would
    // stall: none is sent.
    relay.groupsStall = true;
    final direct = relay.message(dm, friend, 'hi');
    final withDm = await fixture.wake(timeouts: short);
    expect(withDm.incomplete, isFalse);
    expect(withDm.notifications.map((n) => (n.eventId, n.title)), [
      (direct.id, 'Friend'),
    ]);
    expect(relay.queries.where(FakePushRelay.asksAboutGroups), isEmpty);

    // With nothing else new, a stalled group read ends inside the budget
    // and finds nothing: the wake is as main's, complete and not busy, so no
    // generic notification stays.
    final stalled = await fixture.wake(timeouts: short);
    expect(stalled.notifications, isEmpty);
    expect(stalled.incomplete, isFalse);
    expect(stalled.relayBusy, isFalse);

    // So is one on a relay that accepts only the ordinary query, one whose
    // roster read is turned away busy, and one missing the roster.
    relay.groupsStall = false;
    relay.groupStatus = 400;
    final refused = await fixture.wake();
    expect(refused.notifications, isEmpty);
    expect(refused.incomplete, isFalse);
    relay.groupStatus = null;
    relay.rosterStatus = 503;
    final busy = await fixture.wake();
    expect(busy.notifications, isEmpty);
    expect(busy.incomplete, isFalse);
    expect(busy.relayBusy, isFalse);
    relay.rosterStatus = null;
    relay.withoutRosters = true;
    final unread = await fixture.wake();
    expect(unread.notifications, isEmpty);
    expect(unread.incomplete, isFalse);

    // A mention whose roster couldn't be read waits before it is tried
    // again, then shows once the relay answers.
    relay.withoutRosters = false;
    relay.queries.clear();
    expect((await fixture.wake()).notifications, isEmpty);
    expect(
      relay.queries
          .expand((q) => q)
          .where((f) => (f['kinds'] as List).contains(39002)),
      isEmpty,
    );
    final retry = pushWakeClock.add(pushWakeUnknownRetry);
    expect(
      (await fixture.wake(at: retry)).notifications.map((n) => n.eventId),
      [mention.id],
    );

    // A later wake finds it shown already, so it reads no rosters for it.
    relay.queries.clear();
    final again = await fixture.wake(at: retry.add(const Duration(minutes: 1)));
    expect(again.notifications, isEmpty);
    expect(again.incomplete, isFalse);
    expect(
      relay.queries
          .expand((q) => q)
          .where((f) => (f['kinds'] as List).contains(39002)),
      isEmpty,
    );
  });

  test('a full page of group mentions the user can\'t be notified for '
      'pages on to one it can', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final joined = pushWakeClock.subtract(const Duration(minutes: 30));
    final eng = relay.group('eng', joinedAt: joined);
    // Inside the first wake's look-back.
    final wanted = relay.message(
      room,
      friend,
      '@eng the real one',
      extraTags: [
        ['g', eng],
      ],
      at: pushWakeClock.subtract(const Duration(minutes: 12)),
    );
    // Newer, and a whole page of them, each also naming a group whose
    // members take it past the lease's limit.
    final crowd = relay.group(
      'crowd',
      others: List.generate(20, (_) => nostr.Keys.generate().public),
    );
    for (var i = 0; i < pushWakeMessagePageSize; i++) {
      relay.message(
        room,
        friend,
        '@eng @crowd noise $i',
        extraTags: [
          ['g', eng],
          ['g', crowd],
        ],
        at: pushWakeClock.subtract(Duration(minutes: 10, seconds: i)),
      );
    }

    final result = await fixture.wake();

    expect(result.notifications.map((n) => n.eventId), [wanted.id]);
  });

  test('a group page that fails keeps the scan where it was, so the older '
      'mention is found once the relay recovers', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(minutes: 50)),
    );
    // Older than a reorder window before this wake, so a scan moved on to
    // now would never read it again.
    final wanted = relay.message(
      room,
      friend,
      '@eng the real one',
      extraTags: [
        ['g', eng],
      ],
      at: pushWakeClock.subtract(const Duration(minutes: 30)),
    );
    // A newer page of mentions past the lease's limit, judged quiet.
    final crowd = relay.group(
      'crowd',
      others: List.generate(20, (_) => nostr.Keys.generate().public),
    );
    for (var i = 0; i < pushWakeMessagePageSize; i++) {
      relay.message(
        room,
        friend,
        '@eng @crowd noise $i',
        extraTags: [
          ['g', eng],
          ['g', crowd],
        ],
        at: pushWakeClock.subtract(Duration(minutes: 10, seconds: i)),
      );
    }

    // The page with the older mention fails.
    relay.laterGroupPageStatus = 503;
    expect((await fixture.wake()).notifications, isEmpty);

    // The relay recovers; a later wake reads back to it.
    relay.laterGroupPageStatus = null;
    final later = pushWakeClock.add(const Duration(minutes: 5));
    expect(
      (await fixture.wake(at: later)).notifications.map((n) => n.eventId),
      [wanted.id],
    );
  });

  test(
    'a group mention waiting behind an ordinary message still shows',
    () async {
      // The phone was unreachable for half an hour: a group mention from 20
      // minutes ago and a DM from a minute ago are both waiting.
      final relay = fixture.addCommunity();
      relay.groupMentions = true;
      final room = relay.channel();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final eng = relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 2)),
      );
      await fixture.openStore().recordBaseline(
        relay.communityId,
        pushWakeClock.subtract(const Duration(minutes: 30)),
      );
      final mention = relay.message(
        room,
        friend,
        '@eng ship it',
        extraTags: [
          ['g', eng],
        ],
        age: const Duration(minutes: 20),
      );
      final direct = relay.message(
        dm,
        friend,
        'hi',
        age: const Duration(minutes: 1),
      );

      expect((await fixture.wake()).notifications.map((n) => n.eventId), [
        direct.id,
      ]);
      // The DM moved the ordinary record past the group mention's reorder
      // window; the group mentions' own record still reaches it.
      final second = await fixture.wake();
      expect(second.notifications.map((n) => n.eventId), [mention.id]);
      expect(second.incomplete, isFalse);
      // Shown once.
      expect((await fixture.wake()).notifications, isEmpty);
    },
  );

  test('a direct mention that also names a group shows once, however '
      'far ordinary messages move on', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 2)),
    );
    final both = relay.message(
      room,
      friend,
      '@me @eng look',
      mention: relay.me,
      extraTags: [
        ['g', eng],
      ],
      age: const Duration(minutes: 21),
    );
    final early = pushWakeClock.subtract(const Duration(minutes: 20));
    expect(
      (await fixture.wake(at: early)).notifications.map((n) => n.eventId),
      [both.id],
    );
    // A DM 19 minutes later moves the ordinary messages' window past it.
    final direct = relay.message(
      dm,
      friend,
      'hi',
      age: const Duration(minutes: 1),
    );
    expect((await fixture.wake()).notifications.map((n) => n.eventId), [
      direct.id,
    ]);

    // The group read still reaches it, and finds it shown.
    final later = await fixture.wake(
      at: pushWakeClock.add(const Duration(minutes: 1)),
    );
    expect(later.notifications, isEmpty);
    expect(later.incomplete, isFalse);
  });

  test('hours of only group mentions after one ordinary message keep the '
      'record bounded and show each once', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 2)),
    );
    final direct = relay.message(
      dm,
      friend,
      'hi',
      age: const Duration(minutes: 1),
    );
    expect((await fixture.wake()).notifications.map((n) => n.eventId), [
      direct.id,
    ]);
    // Then only group mentions, one every half hour for four hours. The
    // ordinary read still starts at the DM, so it reads it on every wake.
    for (var i = 1; i <= 8; i++) {
      final at = pushWakeClock.add(Duration(minutes: 30 * i));
      final mention = relay.message(
        room,
        friend,
        '@eng $i',
        extraTags: [
          ['g', eng],
        ],
        at: at,
      );
      final woke = await fixture.wake(at: at.add(const Duration(minutes: 1)));
      expect(woke.notifications.map((n) => n.eventId), [
        mention.id,
      ], reason: '$i');
    }

    // What no read can reach any more is gone: the DM's record stays in the
    // ordinary record, as on main, and only the group mentions of the last
    // hour and its reorder window remain in their own.
    final record = Directory(
      '${directory.path}/${sha256.convert(relay.communityId.codeUnits)}',
    );
    List<String> claims(Directory directory) => [
      for (final entry in directory.listSync())
        if (entry is File && entry.uri.pathSegments.last.startsWith('c-'))
          entry.uri.pathSegments.last,
    ];
    expect(claims(record), hasLength(1));
    expect(claims(record).single, endsWith(direct.id));
    expect(claims(Directory('${record.path}/groups')), hasLength(3));
    // And none shows again.
    expect(
      (await fixture.wake(
        at: pushWakeClock.add(const Duration(hours: 4, minutes: 2)),
      )).notifications,
      isEmpty,
    );
  });

  group('the group record on the ordinary path', () {
    // Already-shown messages the next wake fetches again, and one new DM.
    Future<({FakePushRelay relay, NostrEvent fresh})> shownThenFresh() async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      // Shown already, as earlier wakes would have.
      final store = fixture.openStore();
      for (var i = 0; i < 12; i++) {
        final seen = relay.message(
          dm,
          friend,
          'seen $i',
          age: Duration(seconds: 60 - i),
        );
        expect(
          await store.claim(
            relay.communityId,
            seen.id,
            DateTime.fromMillisecondsSinceEpoch(
              seen.createdAt * 1000,
              isUtc: true,
            ),
          ),
          isTrue,
        );
      }
      final fresh = relay.message(dm, friend, 'new', age: Duration.zero);
      return (relay: relay, fresh: fresh);
    }

    test('a stalled group record costs a wake one bounded wait in all, not '
        'one per message', () async {
      final (:relay, :fresh) = await shownThenFresh();
      final overrides = GroupRecordOverrides(GroupRecordReads.stall);
      final clock = Stopwatch()..start();
      final result = await IOOverrides.runWithIOOverrides(
        () => fixture.wake(at: pushWakeClock.add(const Duration(seconds: 1))),
        overrides,
      );
      clock.stop();

      expect(result.notifications.map((n) => n.eventId), [fresh.id]);
      expect(overrides.reads, greaterThan(0));
      expect(
        clock.elapsed,
        lessThan(
          DirectoryShownMessageStore.otherRecordCheck +
              const Duration(milliseconds: 500),
        ),
      );
    });

    test('the ordinary path never waits for the group record: with the '
        'relay\'s answer held and the group read stalled, the DM shows as '
        'soon as the answer comes', () async {
      final (:relay, :fresh) = await shownThenFresh();
      // The relay answers late; the group record never does.
      const held = Duration(milliseconds: 600);
      relay.hold = Completer<void>();
      final answering = Timer(held, () => relay.hold!.complete());
      addTearDown(answering.cancel);
      final overrides = GroupRecordOverrides(GroupRecordReads.stall);
      final clock = Stopwatch()..start();
      final result = await IOOverrides.runWithIOOverrides(
        () => fixture.wake(at: pushWakeClock.add(const Duration(seconds: 1))),
        overrides,
      );
      clock.stop();

      expect(result.notifications.map((n) => n.eventId), [fresh.id]);
      // The group read started with the wake, and nothing waited for it.
      expect(overrides.reads, greaterThan(0));
      expect(clock.elapsed - held, lessThan(const Duration(milliseconds: 150)));
    });

    test('enrollment and turning push back on never wait for the group '
        'record', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final overrides = GroupRecordOverrides(GroupRecordReads.holdCreate);
      final enrolled = pushWakeClock.subtract(const Duration(minutes: 40));
      await IOOverrides.runWithIOOverrides(() async {
        // Enrollment's baseline, then turning push back on, as each records
        // it, with the group record's creation held.
        await recordAndroidPushBaseline(
          () async => fixture.openStore(at: enrolled),
          relay.communityId,
          now: () => enrolled,
        ).timeout(const Duration(seconds: 1));
        await recordAndroidPushBaseline(
          () async => fixture.openStore(at: enrolled),
          relay.communityId,
          restart: true,
          now: () => enrolled,
        ).timeout(const Duration(seconds: 1));
      }, overrides);
      expect(overrides.creates, greaterThan(0));
      final missed = relay.message(
        dm,
        friend,
        'while unreachable',
        age: const Duration(minutes: 35),
      );

      expect((await fixture.wake()).notifications.map((n) => n.eventId), [
        missed.id,
      ]);
    });

    test('a group record that can\'t be written never costs the ordinary '
        'baseline', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      // Something in the group record's place, so it can't be created.
      final record = Directory(
        '${directory.path}/${sha256.convert(relay.communityId.codeUnits)}',
      )..createSync(recursive: true);
      File('${record.path}/groups').writeAsStringSync('in the way');

      // Push turned back on 40 minutes ago, as main records it.
      final enrolled = pushWakeClock.subtract(const Duration(minutes: 40));
      await recordAndroidPushBaseline(
        () async => fixture.openStore(at: enrolled),
        relay.communityId,
        restart: true,
        now: () => enrolled,
      );
      final missed = relay.message(
        dm,
        friend,
        'while unreachable',
        age: const Duration(minutes: 35),
      );

      expect((await fixture.wake()).notifications.map((n) => n.eventId), [
        missed.id,
      ]);
      // And the group reads start at the baseline.
      expect(
        (await fixture.openStore().groupProgress(relay.communityId)).floor,
        enrolled,
      );
    });
  });

  test('turning push back on starts group mentions there too', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 2)),
    );
    // Sent while push was off.
    relay.message(
      room,
      friend,
      '@eng while off',
      extraTags: [
        ['g', eng],
      ],
      age: const Duration(minutes: 40),
    );
    await fixture.openStore().recordBaseline(
      relay.communityId,
      pushWakeClock.subtract(const Duration(minutes: 5)),
      restart: true,
    );
    final direct = relay.message(
      dm,
      friend,
      'hi',
      age: const Duration(minutes: 1),
    );
    expect((await fixture.wake()).notifications.map((n) => n.eventId), [
      direct.id,
    ]);
    // The DM passed the baseline, but group mentions still start from it.
    final next = await fixture.wake();
    expect(next.notifications, isEmpty);
    expect(next.incomplete, isFalse);

    // So they do once a later message has moved the ordinary record past the
    // baseline's reorder window, and the baseline itself is gone.
    final then = pushWakeClock.add(const Duration(minutes: 12));
    final again = relay.message(dm, friend, 'still there?', at: then);
    expect(
      (await fixture.wake(
        at: then.add(const Duration(minutes: 1)),
      )).notifications.map((n) => n.eventId),
      [again.id],
    );
    final last = await fixture.wake(at: then.add(const Duration(minutes: 2)));
    expect(last.notifications, isEmpty);
    expect(last.incomplete, isFalse);
  });

  test('a busy relay on a later page of group mentions leaves the wake as '
      'main', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(minutes: 30)),
    );
    final crowd = relay.group(
      'crowd',
      others: List.generate(20, (_) => nostr.Keys.generate().public),
    );
    // A full page of group mentions past the limit, so the wake reads on.
    for (var i = 0; i < pushWakeMessagePageSize; i++) {
      relay.message(
        room,
        friend,
        '@eng @crowd noise $i',
        extraTags: [
          ['g', eng],
          ['g', crowd],
        ],
        at: pushWakeClock.subtract(Duration(minutes: 10, seconds: i)),
      );
    }
    relay.laterGroupPageStatus = 503;

    final result = await fixture.wake();

    expect(result.notifications, isEmpty);
    expect(result.incomplete, isFalse);
    expect(result.relayBusy, isFalse);
  });

  test('ordinary messages come first across the whole wake', () async {
    // Community A has a DM. Community B has nothing ordinary, and its group
    // reads stall, or answer with twenty newer group mentions.
    final a = fixture.addCommunity();
    final dm = a.dmChannel();
    final alice = a.person('Alice');
    final b = fixture.addCommunity();
    b.groupMentions = true;
    final bob = b.person('Bob');
    final eng = b.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final rooms = [b.channel(), b.channel(), b.channel()];
    final mentions = [
      for (var i = 0; i < 20; i++)
        b.message(
          rooms[i % 3],
          bob,
          '@eng $i',
          extraTags: [
            ['g', eng],
          ],
          age: Duration(seconds: 30 - i),
        ),
    ];
    final direct = a.message(dm, alice, 'hi', age: const Duration(minutes: 1));
    const short = PushWakeTimeouts(
      request: Duration(milliseconds: 300),
      metadata: Duration(milliseconds: 100),
      total: Duration(milliseconds: 800),
    );

    // B's group reads would stall: none starts, since A has an ordinary
    // message to show, and the wake answers with it, complete.
    b.groupsStall = true;
    final first = await fixture.wake(timeouts: short);
    expect(first.notifications.map((n) => n.eventId), [direct.id]);
    expect(first.incomplete, isFalse);
    expect(b.queries.where(FakePushRelay.asksAboutGroups), isEmpty);

    // With nothing ordinary left, the next wake looks for B's group mentions.
    b.groupsStall = false;
    final second = await fixture.wake();
    expect(second.notifications.map((n) => n.eventId).toSet(), {
      for (final m in mentions) m.id,
    });
  });

  test('a relay whose group mention lookup stalls never makes a clean wake '
      'incomplete', () async {
    final relay = fixture.addCommunity();
    relay.groupMentionsLookupStalls = true;
    relay.channel();
    final result = await fixture.wake();
    expect(result.notifications, isEmpty);
    expect(result.incomplete, isFalse);
    expect(relay.queries.where(FakePushRelay.asksAboutGroups), isEmpty);
  });

  test('a short pass still looks for group mentions, naming what it finds '
      'by key when names would not fit', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final mention = relay.message(
      room,
      friend,
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    // As a rerun with 1.2 s left: less than the names lookup's 1.5 s.
    final result = await fixture.wake(
      timeouts: const PushWakeTimeouts(total: Duration(milliseconds: 1200)),
    );
    expect(result.notifications.map((n) => n.eventId), [mention.id]);
    expect(result.incomplete, isFalse);
  });

  test('group reads end before the generic notification would show', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    relay.message(
      room,
      friend,
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    relay.groupsStall = true;
    final clock = Stopwatch()..start();
    final result = await fixture.wake(
      timeouts: const PushWakeTimeouts(
        untilGeneric: Duration(milliseconds: 300),
      ),
    );
    clock.stop();
    // Long before the five-second budget: the generic notification never
    // had to show for a wake main would have answered empty.
    expect(clock.elapsed, lessThan(const Duration(milliseconds: 1500)));
    expect(result.notifications, isEmpty);
    expect(result.incomplete, isFalse);
  });

  group('the whole group phase ends before the generic notification', () {
    const generic = PushWakeTimeouts(untilGeneric: Duration(milliseconds: 500));
    late FakePushRelay relay;
    late FakePerson friend;
    late NostrEvent mention;
    setUp(() {
      relay = fixture.addCommunity();
      relay.groupMentions = true;
      final room = relay.channel();
      friend = relay.person('Friend');
      final eng = relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
      );
      mention = relay.message(
        room,
        friend,
        '@eng ship it',
        extraTags: [
          ['g', eng],
        ],
      );
    });

    test('a stalled group memory read leaves the wake as main', () async {
      final clock = Stopwatch()..start();
      final result = await fixture.wake(
        timeouts: generic,
        store: StalledGroupMemoryStore(fixture.openStore()),
      );
      clock.stop();
      expect(clock.elapsed, lessThan(const Duration(milliseconds: 1500)));
      expect(result.notifications, isEmpty);
      expect(result.incomplete, isFalse);
    });

    test('a group claim that stalls is reported, and shown no more', () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final held = HeldClaimShownMessageStore(
        fixture.openStore(),
        mention.id,
        release.future,
      );
      final clock = Stopwatch()..start();
      final result = await fixture.wake(timeouts: generic, store: held);
      clock.stop();
      // Answered before the generic notification, nothing to show, but a
      // claim it stopped waiting for: the generic notification stands in for
      // it.
      expect(clock.elapsed, lessThan(const Duration(milliseconds: 1000)));
      expect(held.entered, isTrue);
      expect(result.notifications, isEmpty);
      expect(result.incomplete, isFalse);
      expect(result.unreported, isTrue);

      // The claim lands, so the message is recorded as shown, and a store
      // opened afresh doesn't show it again.
      release.complete();
      expect(await held.recorded, isTrue);
      final reopened = await fixture.wake();
      expect(reopened.notifications, isEmpty);
      expect(reopened.unreported, isFalse);
    });

    test(
      'a slow names lookup leaves a found group mention its short key',
      () async {
        relay.slowProfiles = true;
        final clock = Stopwatch()..start();
        final result = await fixture.wake(timeouts: generic);
        clock.stop();
        expect(clock.elapsed, lessThan(const Duration(milliseconds: 1000)));
        expect(result.notifications.map((n) => (n.eventId, n.title)), [
          (mention.id, shortPubkey(friend.pubkey)),
        ]);
        expect(result.incomplete, isFalse);
      },
    );
  });

  test(
    'a wake that couldn\'t read everywhere looks for no group mentions',
    () async {
      final down = fixture.addCommunity();
      down.dmChannel();
      down.unreachable = true;
      final relay = fixture.addCommunity();
      relay.groupMentions = true;
      final room = relay.channel();
      final friend = relay.person('Friend');
      final eng = relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
      );
      relay.message(
        room,
        friend,
        '@eng ship it',
        extraTags: [
          ['g', eng],
        ],
      );

      final result = await fixture.wake();

      // As main: the unreachable community fails, so the generic fallback
      // stays, and no group mention replaces it.
      expect(result.failedCommunityIds, [down.communityId]);
      expect(result.notifications, isEmpty);
      expect(relay.queries.where(FakePushRelay.asksAboutGroups), isEmpty);
    },
  );

  test('group memory written while the clock ran fast is read again', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(minutes: 30)),
    );
    final mention = relay.message(
      room,
      friend,
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    // Remembered two hours ahead, with no groups yet.
    final fast = pushWakeClock.add(const Duration(hours: 2));
    await fixture.openStore().writeGroupMemory(
      relay.communityId,
      PushWakeGroupMemory(
        viewer: relay.me.pubkey,
        key: relay.relayKey.public,
        asOf: fast.millisecondsSinceEpoch ~/ 1000,
      ).toJson(fast.millisecondsSinceEpoch ~/ 1000),
    );

    final result = await fixture.wake();

    expect(result.notifications.map((n) => n.eventId), [mention.id]);
    final notices = [for (final query in relay.queries) ...query].singleWhere(
      (f) => (f['kinds'] as List).contains(EventKind.memberAddedNotification),
    );
    expect(notices.containsKey('since'), isFalse);
  });

  test(
    'a wake that stalls never replaces a later save in the same second',
    () async {
      final relay = fixture.addCommunity();
      relay.groupMentions = true;
      // An older wake, before the viewer joined, whose first save stalls.
      final writing = Completer<void>();
      final release = Completer<void>();
      final held = _HeldGroupMemoryWrite(
        fixture.openStore(),
        writing: writing,
        release: release.future,
      );
      final older = fixture.groupStage(store: held)(
        const Duration(seconds: 5),
        null,
      );
      await writing.future;

      // The viewer joins, and a wake in the same second saves the join.
      final eng = relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(minutes: 1)),
      );
      await fixture.wake();
      release.complete();
      await older;

      final kept = PushWakeGroupMemory.read(
        await fixture.openStore().readGroupMemory(relay.communityId),
        viewer: relay.me.pubkey,
        key: relay.relayKey.public,
        now: pushWakeClock.millisecondsSinceEpoch ~/ 1000,
      );
      expect(kept.joined.keys, [eng]);
    },
  );

  test(
    'a scan that finishes late never replaces a newer wake\'s memory',
    () async {
      final relay = fixture.addCommunity();
      relay.groupMentions = true;
      relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
      );
      int seconds(DateTime at) => at.millisecondsSinceEpoch ~/ 1000;
      // An older wake whose first save stalls.
      var clock = pushWakeClock;
      final writing = Completer<void>();
      final release = Completer<void>();
      final held = _HeldGroupMemoryWrite(
        fixture.openStore(),
        writing: writing,
        release: release.future,
      );
      final older = fixture.groupStage(store: held, now: () => clock)(
        const Duration(seconds: 5),
        null,
      );
      await writing.future;

      // A newer wake reads and saves meanwhile.
      final later = pushWakeClock.add(const Duration(minutes: 2));
      await fixture.wake(at: later);
      clock = later.add(const Duration(minutes: 1));
      release.complete();
      await older;

      final kept = PushWakeGroupMemory.read(
        await fixture.openStore().readGroupMemory(relay.communityId),
        viewer: relay.me.pubkey,
        key: relay.relayKey.public,
        now: seconds(clock),
      );
      expect(kept.asOf, seconds(later));
    },
  );

  test(
    'group reads remember the viewer\'s groups and what didn\'t notify',
    () async {
      final relay = fixture.addCommunity();
      relay.groupMentions = true;
      final room = relay.channel();
      final friend = relay.person('Friend');
      final eng = relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
      );
      final crowd = relay.group(
        'crowd',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
        others: List.generate(20, (_) => nostr.Keys.generate().public),
      );
      // Past the limit: quiet.
      relay.message(
        room,
        friend,
        '@crowd look',
        extraTags: [
          ['g', crowd],
        ],
      );
      expect((await fixture.wake()).notifications, isEmpty);
      List<Map<String, dynamic>> filters() => [
        for (final query in relay.queries) ...query,
      ];
      final firstNotices = filters().singleWhere(
        (f) => (f['kinds'] as List).contains(EventKind.memberAddedNotification),
      );
      expect(firstNotices.containsKey('since'), isFalse);

      // The next wake reads only the newer notices, from its last read less the
      // reorder window, and no rosters for the message judged quiet.
      relay.queries.clear();
      final later = pushWakeClock.add(const Duration(minutes: 3));
      // Joined just now, and mentioned since.
      final ops = relay.group(
        'ops',
        joinedAt: pushWakeClock.add(const Duration(minutes: 1)),
      );
      final opsMention = relay.message(
        room,
        friend,
        '@ops now',
        extraTags: [
          ['g', ops],
        ],
        at: pushWakeClock.add(const Duration(minutes: 2)),
      );
      // And the remembered group still notifies.
      final engMention = relay.message(
        room,
        friend,
        '@eng now',
        extraTags: [
          ['g', eng],
        ],
        at: pushWakeClock.add(const Duration(minutes: 2, seconds: 1)),
      );
      final second = await fixture.wake(at: later);
      expect(second.notifications.map((n) => n.eventId).toSet(), {
        opsMention.id,
        engMention.id,
      });
      final notices = filters().singleWhere(
        (f) => (f['kinds'] as List).contains(EventKind.memberAddedNotification),
      );
      expect(
        notices['since'],
        pushWakeClock.millisecondsSinceEpoch ~/ 1000 -
            shownMessageReorderWindow.inSeconds,
      );
      final rosters = filters().singleWhere(
        (f) => (f['kinds'] as List).contains(39002),
      );
      expect(rosters['#d'], isNot(contains(crowd)));
      // Messages read and judged on the last wake aren't read again: the
      // group messages start a reorder window before that scan.
      final groupMessages = filters().firstWhere((f) => f.containsKey('#g'));
      expect(
        groupMessages['since'],
        pushWakeClock.millisecondsSinceEpoch ~/ 1000 -
            shownMessageReorderWindow.inSeconds,
      );
    },
  );

  test(
    'a stalled enrollment read never holds a wake that joins with a DM',
    () async {
      final a = fixture.addCommunity();
      final dm = a.dmChannel();
      final b = fixture.addCommunity();
      b.groupMentions = true;
      // Whether any relay offers group mentions takes forever to read.
      fixture.enrollmentHold = Completer<void>();
      addTearDown(() => fixture.enrollmentHold!.complete());
      final runner = fixture.runner();
      final asked = fixture.enrollmentRead;
      final first = runner.wake();
      await asked;
      final message = a.message(
        dm,
        a.person('Alice'),
        'hi',
        age: Duration.zero,
      );
      final sinceJoin = Stopwatch()..start();
      final joined = runner.wake();
      final result = await first.timeout(const Duration(seconds: 3));
      expect(identical(await joined, result), isTrue);
      expect(result.notifications.map((n) => n.eventId), [message.id]);
      expect(sinceJoin.elapsed, lessThan(pushWakeGroupStageMax));
    },
  );

  test(
    'a joined run keeps ordinary messages first, named, with their time',
    () async {
      // Community A gets DMs; community B offers group mentions, with twenty
      // newer ones waiting across three rooms.
      final a = fixture.addCommunity();
      final dm = a.dmChannel();
      final alice = a.person('Alice');
      final b = fixture.addCommunity();
      b.groupMentions = true;
      final bob = b.person('Bob');
      final eng = b.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
      );
      final rooms = [b.channel(), b.channel(), b.channel()];
      final mentions = [
        for (var i = 0; i < 20; i++)
          b.message(
            rooms[i % 3],
            bob,
            '@eng $i',
            extraTags: [
              ['g', eng],
            ],
            age: Duration(seconds: 30 - i),
          ),
      ];

      // A wake that finds nothing ordinary runs the group stage, whose reads
      // stall. A DM arrives and its wake joins: it cancels the stage at once
      // and reruns in the same run, as main reruns for a wake joining an
      // ordinary pass, so the DM shows, named, under the first push's timer
      // (two seconds) and with its fallback still to come.
      b.groupsStall = true;
      final runner = fixture.runner();
      final staged = b.held('groups');
      final clock = Stopwatch()..start();
      final first = runner.wake();
      await staged;
      final dmFirst = a.message(
        dm,
        alice,
        'are you there?',
        age: Duration.zero,
      );
      final sinceJoin = Stopwatch()..start();
      final joined = runner.wake();
      final rerun = await first;
      clock.stop();
      // The stage was cancelled at once, not left to its own deadline.
      expect(sinceJoin.elapsed, lessThan(pushWakeGroupStageMax));
      expect(identical(await joined, rerun), isTrue);
      expect(rerun.notifications.map((n) => (n.eventId, n.title)), [
        (dmFirst.id, 'Alice'),
      ]);
      expect(rerun.interrupted, isFalse);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));

      // Another DM, whose wake is joined while the first pass reads: pass one
      // claims it, and the group stage doesn't run, so no group mention can
      // push it out of the cap.
      b.groupsStall = false;
      final second = a.message(dm, alice, 'hello?', age: Duration.zero);
      a.hold = Completer<void>();
      final secondRunner = fixture.runner();
      final reading = a.held('hold');
      final run = secondRunner.wake();
      await reading;
      final rejoined = secondRunner.wake();
      a.hold!.complete();
      final both = await run;
      await rejoined;
      expect(both.notifications.map((n) => n.eventId), [second.id]);
      expect(both.notifications.single.title, 'Alice');

      // With nothing ordinary left, a later wake shows the group mentions.
      final later = await fixture.runner().wake();
      expect(later.notifications.map((n) => n.eventId).toSet(), {
        for (final m in mentions) m.id,
      });
      expect(later.notifications.every((n) => n.group), isTrue);

      // And every final cap keeps ordinary notifications first.
      final capped = capPushWakeNotifications([
        ...later.notifications,
        ...both.notifications,
      ]);
      expect(capped.first.eventId, second.id);
      expect(capped, hasLength(pushWakeMaxNotifications));
    },
  );

  test('a wake joining after a group claim, whose rerun can\'t read '
      'everywhere, keeps the generic notification main would show', () async {
    final a = fixture.addCommunity();
    final dm = a.dmChannel();
    final alice = a.person('Alice');
    final b = fixture.addCommunity();
    b.groupMentions = true;
    final eng = b.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final mention = b.message(
      b.channel(),
      b.person('Bob'),
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    // The group stage claims the mention, then waits on its sender's name.
    b.slowProfiles = true;
    final runner = fixture.runner();
    final naming = b.held('profiles');
    final run = runner.wake();
    await naming;
    // A DM's wake joins, and its rerun, in the same run, can't reach A.
    a.message(dm, alice, 'are you there?', age: Duration.zero);
    a.unreachable = true;
    final joined = runner.wake();
    final result = await run;
    expect(identical(await joined, result), isTrue);

    // The claimed mention is shown, by its short key.
    expect(result.notifications.map((n) => (n.eventId, n.group)), [
      (mention.id, true),
    ]);
    expect(result.failedCommunityIds, [a.communityId]);
    // The ordinary passes alone found nothing and couldn't read everywhere,
    // where main shows the generic notification: the native handler shows it
    // as main does, sound included, beside the mention.
    expect(result.ordinaryIncomplete, isTrue);
    expect(result.relayBusy, isFalse);
    expect(pushWakeChannelPayload(result)['ordinaryIncomplete'], isTrue);
  });

  for (final protected in [false, true]) {
    test(
      'with group mentions off, the group stage costs a wake nothing'
      '${protected ? ', on a relay that requires an identity' : ''}',
      () async {
        final relay = fixture.addCommunity();
        relay.protected = protected;
        relay.channel();
        final store = _CountingGroupReads(fixture.openStore());
        final withStage = Stopwatch()..start();
        final result = await fixture.wake(store: store);
        withStage.stop();
        // Nothing of the group stage's is read.
        expect(store.groupReads, 0);
        final asked = [...relay.queries];
        final authorized = fixture.authorizationRequests;
        relay.queries.clear();
        fixture.authorizationRequests = 0;
        final withoutStage = Stopwatch()..start();
        final ordinary = await resolvePushWake(
          store: fixture.openStore(),
          loadCommunities: () async => [relay.community],
          relayHeaders: fixture.authorization().headers,
          httpClient: fixture.client,
          now: () => pushWakeClock,
        );
        withoutStage.stop();
        // The same requests, authorization included, and the same answer as
        // main's wake alone, and no measurable time added.
        expect(asked, relay.queries);
        expect(authorized, fixture.authorizationRequests);
        expect(result.notifications, ordinary.notifications);
        expect(result.incomplete, ordinary.incomplete);
        expect(
          (withStage.elapsed - withoutStage.elapsed).abs(),
          lessThan(const Duration(milliseconds: 100)),
        );
      },
    );
  }

  test('on a relay that requires an identity, the group stage reuses the '
      'wake\'s authorization', () async {
    final relay = fixture.addCommunity();
    relay.protected = true;
    relay.groupMentions = true;
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final mention = relay.message(
      relay.channel(),
      relay.person('Friend'),
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );

    final result = await fixture.wake();

    expect(result.notifications.map((n) => n.eventId), [mention.id]);
    // Only the ordinary pass asked for it.
    expect(fixture.authorizationRequests, 1);
  });

  test('serial pushes: a stalled group read holds the next push for at most '
      'the group stage\'s time', () async {
    // Firebase hands the service one push at a time: the second push's wake
    // starts only once the first returns.
    final a = fixture.addCommunity();
    final dm = a.dmChannel();
    final alice = a.person('Alice');
    final b = fixture.addCommunity();
    b.groupMentions = true;
    final eng = b.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    b.message(
      b.channel(),
      b.person('Bob'),
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    b.groupsStall = true;
    final runner = fixture.runner();

    final clock = Stopwatch()..start();
    final first = await runner.wake(untilGeneric: const Duration(seconds: 2));
    final secondStarts = clock.elapsed;
    final direct = a.message(dm, alice, 'hi', age: Duration.zero);
    final second = await runner.wake(untilGeneric: const Duration(seconds: 2));

    expect(first.notifications, isEmpty);
    expect(first.incomplete, isFalse);
    // Main's empty wake, plus at most the group stage's own time.
    expect(
      secondStarts,
      lessThan(pushWakeGroupStageMax + const Duration(milliseconds: 300)),
    );
    expect(second.notifications.map((n) => (n.eventId, n.title)), [
      (direct.id, 'Alice'),
    ]);
  });

  for (final (missing, newer) in [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    test('a roster read that ${missing ? 'lacks the roster' : 'fails'} keeps '
        'the scan\'s progress and waits its retry'
        '${newer ? ', past a newer mention shown meanwhile' : ''}', () async {
      final relay = fixture.addCommunity();
      relay.groupMentions = true;
      final room = relay.channel();
      final friend = relay.person('Friend');
      final eng = relay.group(
        'eng',
        joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
      );
      final mention = relay.message(
        room,
        friend,
        '@eng ship it',
        extraTags: [
          ['g', eng],
        ],
        // Old enough that a scan moved on to the next wake would start after it,
        // though still within the relay's delivery window.
        age: const Duration(minutes: 35),
      );
      List<Map<String, dynamic>> filters() => [
        for (final query in relay.queries) ...query,
      ];
      bool rosters(Map<String, dynamic> f) =>
          (f['kinds'] as List).contains(39002);
      Map<String, dynamic> notices() => filters().singleWhere(
        (f) => (f['kinds'] as List).contains(EventKind.memberAddedNotification),
      );

      if (missing) {
        relay.withoutRosters = true;
      } else {
        relay.rosterStatus = 503;
      }
      expect((await fixture.wake()).notifications, isEmpty);
      expect(filters().where(rosters), hasLength(1));

      // The notices it read are kept, so the next reads only the newer ones,
      // and the mention waits its retry: no roster read for it yet.
      relay.rosterStatus = null;
      relay.withoutRosters = false;
      relay.queries.clear();
      final soon = pushWakeClock.add(const Duration(minutes: 1));
      if (newer) {
        // A newer group mention shows meanwhile, which moves no read's start
        // past the one waiting.
        final fresh = relay.message(
          room,
          friend,
          '@eng and another',
          extraTags: [
            ['g', eng],
          ],
          at: soon,
        );
        expect(
          (await fixture.wake(at: soon)).notifications.map((n) => n.eventId),
          [fresh.id],
        );
      } else {
        expect((await fixture.wake(at: soon)).notifications, isEmpty);
        expect(filters().where(rosters), isEmpty);
      }
      expect(notices()['since'], isNotNull);

      // After its retry, the mention, still within the scan, shows.
      final retry = pushWakeClock.add(pushWakeUnknownRetry);
      expect(
        (await fixture.wake(at: retry)).notifications.map((n) => n.eventId),
        [mention.id],
      );
    });
  }

  test('a mention whose group metadata the answer left out holds the scan, '
      'and is found once the metadata comes', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final mention = relay.message(
      relay.channel(),
      relay.person('Friend'),
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
      // Old enough that a scan moved on to now would never read it again.
      age: const Duration(minutes: 35),
    );

    relay.groupMetadataMissing = true;
    expect((await fixture.wake()).notifications, isEmpty);

    relay.groupMetadataMissing = false;
    final later = pushWakeClock.add(const Duration(minutes: 5));
    expect(
      (await fixture.wake(at: later)).notifications.map((n) => n.eventId),
      [mention.id],
    );
    // The metadata is asked for as strongly as the messages beside it.
    final metadata = [for (final query in relay.queries) ...query].firstWhere(
      (f) => (f['kinds'] as List).contains(39000) && f['#d'] != null,
    );
    expect(metadata['consistency'], 'strong');
  });

  test('each step a group read finishes is saved, so a stage that runs out '
      'of time resumes there', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final mention = relay.message(
      relay.channel(),
      relay.person('Friend'),
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    Iterable<Map<String, dynamic>> notices() =>
        [for (final query in relay.queries) ...query].where(
          (f) =>
              (f['kinds'] as List).contains(EventKind.memberAddedNotification),
        );

    // The notices come; the group messages don't, before the stage's time.
    relay.groupMessagesStall = true;
    expect((await fixture.wake()).notifications, isEmpty);
    expect(notices().single.containsKey('since'), isFalse);

    // The next wake reads only the notices since.
    relay.groupMessagesStall = false;
    relay.queries.clear();
    final later = pushWakeClock.add(const Duration(minutes: 1));
    expect(
      (await fixture.wake(at: later)).notifications.map((n) => n.eventId),
      [mention.id],
    );
    expect(notices().single['since'], isNotNull);
  });

  test('on a slow link, where each group request takes 330 ms, a mention is '
      'found within a few wakes', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final mention = relay.message(
      relay.channel(),
      relay.person('Friend'),
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    relay.groupDelay = const Duration(milliseconds: 330);

    // Messages, then rosters, take two round trips more than the stage's
    // 600 ms: each wake gets further, and the rosters a wake couldn't read
    // in time are read beside the next wake's first reads.
    final shown = <String>[];
    for (var wake = 0; wake < 4 && shown.isEmpty; wake++) {
      final result = await fixture.wake(
        at: pushWakeClock.add(Duration(seconds: wake)),
      );
      shown.addAll(result.notifications.map((n) => n.eventId));
      // Lets the reads cut off with the stage let go.
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    expect(shown, [mention.id]);
  });

  test('a roster read the stage cut off for its own time is tried again at '
      'once, with no retry wait', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(hours: 1)),
    );
    final mention = relay.message(
      relay.channel(),
      relay.person('Friend'),
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );

    relay.rostersStall = true;
    final reading = relay.held('rosters');
    expect((await fixture.wake()).notifications, isEmpty);
    await reading;
    // The roster read, cut off with the stage, lets go just after it: give
    // it that moment, in which nothing may be saved for a retry.
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // A healthy wake a minute later reads the roster and shows it.
    relay.rostersStall = false;
    final later = pushWakeClock.add(const Duration(minutes: 1));
    expect(
      (await fixture.wake(at: later)).notifications.map((n) => n.eventId),
      [mention.id],
    );
  });

  test('the group stage\'s budget never takes the rerun reserve', () {
    const second = Duration(seconds: 1);
    // At most its own short budget.
    expect(pushWakeGroupStageBudget(left: second * 5), pushWakeGroupStageMax);
    // The reserve and its answer margin stay for a rerun, as the avatar read
    // leaves them, even with no generic notification to come.
    expect(
      pushWakeGroupStageBudget(
        left: const Duration(milliseconds: 1500),
        reserve: second,
      ),
      const Duration(milliseconds: 400),
    );
    expect(
      pushWakeGroupStageBudget(
        left: const Duration(milliseconds: 1050),
        reserve: second,
      ),
      Duration.zero,
    );
    // And it ends a margin before the generic notification still to come.
    expect(
      pushWakeGroupStageBudget(
        left: second * 5,
        untilGeneric: const Duration(milliseconds: 400),
      ),
      const Duration(milliseconds: 300),
    );
  });

  test('on a relay without group mentions, a wake reads exactly as '
      'before', () async {
    // The relay doesn't advertise group mentions, though it holds a
    // mentionable group the user is in and a mention of it.
    final relay = fixture.addCommunity();
    final room = relay.channel();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      joinedAt: pushWakeClock.subtract(const Duration(minutes: 10)),
    );
    relay.message(
      room,
      friend,
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );
    final direct = relay.message(dm, friend, 'hi');

    final result = await fixture.wake();

    expect(result.notifications.map((n) => n.eventId), [direct.id]);
    // Main's two requests: the message fetch, one filter per lease, and the
    // names of what shows.
    final since =
        pushWakeClock.millisecondsSinceEpoch ~/ 1000 -
        shownMessageReorderWindow.inSeconds;
    expect(relay.queries, [
      [
        for (final subscription
            in relay.community.pushSubscriptionState.authoritative)
          {
            ...subscription.filter.toJson(),
            'since': since,
            'limit': pushWakeMessagePageSize,
            'consistency': 'strong',
          },
      ],
      [
        {
          'kinds': [EventKind.profile],
          'authors': [friend.pubkey],
          'limit': 1,
        },
      ],
    ]);
  });

  test('without mentionable groups, a wake reads no member list', () async {
    final relay = fixture.addCommunity();
    relay.groupMentions = true;
    final room = relay.channel();
    final friend = relay.person('Friend');
    final eng = relay.group(
      'eng',
      mentionable: false,
      joinedAt: pushWakeClock.subtract(const Duration(minutes: 10)),
    );
    relay.message(
      room,
      friend,
      '@eng ship it',
      extraTags: [
        ['g', eng],
      ],
    );

    expect((await fixture.wake()).notifications, isEmpty);
    // No roster is read: no message named a group the user is notified for.
    expect(
      relay.queries
          .expand((query) => query)
          .where((filter) => (filter['kinds'] as List).contains(39002)),
      isEmpty,
    );
  });

  test('a channel title is taken only from the relay key', () async {
    final relay = fixture.addCommunity();
    final friend = relay.person('Friend');
    final real = relay.channel();
    // Validly signed, but by a key that is not the relay's.
    final lookalike = relay.channel(signedBy: nostr.Keys.generate());
    // A relay that ignores the `authors` it was asked for still can't pass
    // another key's channel name off as its own.
    relay.ignoresAuthors = true;
    final fromReal = relay.message(real, friend, 'one', mention: relay.me);
    final fromLookalike = relay.message(
      lookalike,
      friend,
      'two',
      mention: relay.me,
    );

    final result = await fixture.wake();
    final titles = {
      for (final n in result.notifications) n.eventId: n.conversationTitle,
    };
    expect(titles, {fromReal.id: '#${real.name}', fromLookalike.id: isNull});
    final lookup = relay.queries
        .expand((filters) => filters)
        .singleWhere((filter) => (filter['kinds'] as List).contains(39000));
    expect(lookup['authors'], [relay.relayKey.public]);
  });

  test('without a known relay key, channel titles are not looked up', () async {
    final relay = fixture.addCommunity();
    final friend = relay.person('Friend');
    final channel = relay.channel();
    final message = relay.message(channel, friend, 'one', mention: relay.me);

    final result = await fixture.wake(relayMetadataKey: (_) async => null);

    final notification = result.notifications.single;
    expect(notification.eventId, message.id);
    expect(notification.conversationTitle, isNull);
    // The sender's name is still looked up and still verified.
    expect(notification.title, 'Friend');
    expect(
      relay.queries.expand((filters) => filters),
      everyElement(
        predicate<Map<String, dynamic>>(
          (filter) => !(filter['kinds'] as List).contains(39000),
        ),
      ),
    );
  });

  test('a relay key that fails to read costs no sender name', () async {
    final relay = fixture.addCommunity();
    final friend = relay.person('Friend');
    final message = relay.message(relay.dmChannel(), friend, 'hi');

    final result = await fixture.wake(
      relayMetadataKey: (_) async => throw const FormatException('corrupt'),
    );

    final notification = result.notifications.single;
    expect(notification.eventId, message.id);
    expect(notification.title, 'Friend');
    expect(result.incomplete, isFalse);
  });

  group('sender avatars', () {
    Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));
    String? avatarOf(PushWakeResult result, String title) {
      final avatar = result.notifications
          .singleWhere((n) => n.title == title)
          .avatar;
      return avatar == null ? null : utf8.decode(avatar);
    }

    test('a notification shows the avatar the app saved, and a sender the '
        'app never showed gets their letter', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      // The app saved this picture, animated fragment and all; a wake finds it
      // under the same key.
      final picture = 'https://${relay.host}/media/${'ab' * 32}.png#still';
      await PushAvatarCache(
        fixture.avatarDirectory(relay.community),
      ).write(pushAvatarCacheKey(picture)!, bytes('saved'));
      relay.message(dm, relay.person('Friend', picture: picture), 'hi');
      relay.message(
        relay.dmChannel(),
        relay.person('Stranger', picture: 'https://cdn.example.org/a.png'),
        'hello',
      );

      final result = await fixture.wake();

      expect(avatarOf(result, 'Friend'), 'saved');
      expect(avatarOf(result, 'Stranger'), isNull);
    });

    test('a healthy community keeps its names and avatar while another '
        'community stalls', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final picture = 'https://${relay.host}/media/${'cd' * 32}.png';
      await PushAvatarCache(
        fixture.avatarDirectory(relay.community),
      ).write(pushAvatarCacheKey(picture)!, bytes('saved'));
      final direct = relay.message(
        dm,
        relay.person('Friend', picture: picture),
        'hi',
      );
      // Another community, with group mentions, never answers, so the wake
      // runs out its budget waiting on it.
      final stalled = fixture.addCommunity();
      stalled.groupMentions = true;
      stalled.dmChannel();
      stalled.silent = true;

      final result = await fixture.wake(
        timeouts: const PushWakeTimeouts(total: Duration(seconds: 1)),
      );

      // Named and pictured as on main: its lookups never waited for the
      // stalled community.
      expect(result.notifications.map((n) => n.eventId), [direct.id]);
      expect(avatarOf(result, 'Friend'), 'saved');
      expect(result.failedCommunityIds, [stalled.communityId]);
    });

    test(
      'slow storage costs the avatars, never the names or the time',
      () async {
        final relay = fixture.addCommunity();
        final dm = relay.dmChannel();
        final picture = 'data:image/png;base64,${base64.encode(bytes('png'))}';
        final friend = relay.person('Friend', picture: picture);
        await PushAvatarCache(
          fixture.avatarDirectory(relay.community),
        ).write(picture, bytes('thumb:png'));
        relay.message(dm, friend, 'one');

        // The cache never answers, so the notification goes out named, with
        // the letter, once the short avatar read gives up, long before the
        // wake's budget, and the community counts as read.
        final held = fixture.cacheHold = Completer<void>();
        final result = await fixture.wake(
          timeouts: const PushWakeTimeouts(avatars: Duration(milliseconds: 20)),
        );
        expect(held.isCompleted, isFalse);
        expect(result.notifications.single.title, 'Friend');
        expect(avatarOf(result, 'Friend'), isNull);
        expect(result.failedCommunityIds, isEmpty);

        // Names ready inside the last moments before the generic notification
        // go out at once, with the letter: the read would end too late for
        // its answer to arrive first, so it never starts.
        relay.message(dm, friend, 'two');
        final reads = fixture.cacheReads;
        final early = await fixture.wake(
          timeouts: const PushWakeTimeouts(untilGeneric: pushWakeAnswerMargin),
        );
        expect(fixture.cacheReads, reads);
        expect(early.notifications.single.body, 'two');
        expect(avatarOf(early, 'Friend'), isNull);
        expect(early.incomplete, isFalse);

        // A pass with less than a rerun's time plus the read's cap left keeps
        // the rerun's time, so a wake that joins it still gets its pass.
        const minimumPass = Duration(seconds: 1);
        final started = Completer<void>();
        final runner = PushWakeRunner((timeouts) {
          if (!started.isCompleted) started.complete();
          return fixture.wake(timeouts: timeouts);
        }, minimumPass: minimumPass);
        relay.message(dm, friend, 'three');
        final fetch = relay.hold = Completer<void>();
        // No generic notification is coming, so only the reserve keeps the
        // held read from taking the rerun's time.
        final first = runner.wake(
          remaining: minimumPass + pushWakeAnswerMargin,
        );
        await started.future.timeout(const Duration(seconds: 1));
        final four = relay.message(dm, friend, 'four');
        final joined = runner.wake();
        relay.hold = null;
        fetch.complete();
        final run = await first;
        expect(await joined, same(run));
        expect(run.notifications.map((n) => n.body), ['four', 'three']);
        expect(run.notifications.first.eventId, four.id);
        expect(run.incomplete, isFalse);
        held.complete();
        fixture.cacheHold = null;

        // Read in time, the same cache gives the next notification its avatar.
        relay.message(dm, friend, 'five');
        expect(avatarOf(await fixture.wake(), 'Friend'), 'thumb:png');
      },
    );

    test('from the generic notification on, a wake reads no avatars', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final picture = 'data:image/png;base64,${base64.encode(bytes('png'))}';
      final friend = relay.person('Friend', picture: picture);
      await PushAvatarCache(
        fixture.avatarDirectory(relay.community),
      ).write(picture, bytes('thumb:png'));

      // Due now, or already past: the real timer may fire a little after the
      // time native code gave, so the read never starts.
      for (final untilGeneric in [
        Duration.zero,
        const Duration(milliseconds: -500),
      ]) {
        final message = relay.message(dm, friend, '$untilGeneric');
        final reads = fixture.cacheReads;
        final result = await fixture.wake(
          timeouts: PushWakeTimeouts(untilGeneric: untilGeneric),
        );
        expect(fixture.cacheReads, reads);
        expect(result.notifications.single.eventId, message.id);
        expect(avatarOf(result, 'Friend'), isNull);
      }

      // With no generic notification coming, the read runs.
      relay.message(dm, friend, 'later');
      final reads = fixture.cacheReads;
      final result = await fixture.wake();
      expect(fixture.cacheReads, reads + 1);
      expect(avatarOf(result, 'Friend'), 'thumb:png');
    });
  });

  test('a direct message does not wait for the relay key', () async {
    final relay = fixture.addCommunity();
    final friend = relay.person('Friend');
    final message = relay.message(relay.dmChannel(), friend, 'hi');

    final result = await fixture.wake(
      relayMetadataKey: (_) => Completer<String?>().future,
    );

    final notification = result.notifications.single;
    expect(notification.eventId, message.id);
    expect(notification.title, 'Friend');
    expect(result.incomplete, isFalse);
  });

  test('the names step does not wait for the relay key', () async {
    final relay = fixture.addCommunity();
    final friend = relay.person('Friend');
    final mention = relay.message(
      relay.channel(),
      friend,
      'hi',
      mention: relay.me,
    );
    final dm = relay.message(relay.dmChannel(), friend, 'hello');

    final watch = Stopwatch()..start();
    final result = await fixture.wake(
      relayMetadataKey: (_) => Completer<String?>().future,
      timeouts: const PushWakeTimeouts(
        metadata: Duration(seconds: 3),
        total: Duration(seconds: 5),
      ),
    );

    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    final byId = {for (final n in result.notifications) n.eventId: n};
    expect(byId.keys, unorderedEquals([mention.id, dm.id]));
    expect(byId[mention.id]!.title, 'Friend');
    expect(byId[dm.id]!.title, 'Friend');
    expect(byId[mention.id]!.conversationTitle, isNull);
    expect(result.incomplete, isFalse);
  });

  test(
    'a pending relay key leaves a short names budget to the profiles',
    () async {
      final relay = fixture.addCommunity();
      final friend = relay.person('Friend');
      final mention = relay.message(
        relay.channel(),
        friend,
        'hi',
        mention: relay.me,
      );
      final dm = relay.message(relay.dmChannel(), friend, 'hello');

      final result = await fixture.wake(
        relayMetadataKey: (_) => Completer<String?>().future,
        timeouts: const PushWakeTimeouts(metadata: Duration(milliseconds: 100)),
      );

      final profileQueries = relay.queries.where(
        (filters) => filters.any(
          (filter) => (filter['kinds'] as List).contains(EventKind.profile),
        ),
      );
      expect(profileQueries, hasLength(1));
      final byId = {for (final n in result.notifications) n.eventId: n};
      expect(byId.keys, unorderedEquals([mention.id, dm.id]));
      expect(byId[mention.id]!.title, 'Friend');
      expect(byId[dm.id]!.title, 'Friend');
      expect(result.incomplete, isFalse);
    },
  );

  test('shown messages stay shown, and a missed wake is recovered', () async {
    final relay = fixture.addCommunity();
    final first = relay.dmChannel();
    final second = relay.dmChannel();
    final friend = relay.person('Friend');
    // History from before this install knew about the community.
    relay.message(first, friend, 'ancient', age: const Duration(hours: 2));
    final arrived = relay.message(first, friend, 'one');

    expect((await fixture.wake()).notifications.map((n) => n.eventId), [
      arrived.id,
    ]);
    expect((await fixture.wake()).notifications, isEmpty);

    // Several messages arrive across two conversations while no wake does.
    final b = relay.message(second, friend, 'two');
    final c = relay.message(first, friend, 'three');
    final d = relay.message(second, friend, 'four');
    final recovered = await fixture.wake();
    expect(recovered.notifications.map((n) => n.eventId), [d.id, c.id, b.id]);
    expect(
      recovered.notifications.map((n) => n.conversationId).toSet(),
      hasLength(2),
    );
    expect((await fixture.wake()).notifications, isEmpty);

    // Later wakes fetch from the last shown message, not from the start.
    final since = relay.queries.last.first['since'] as int;
    expect(
      since,
      greaterThan(
        pushWakeClock
                .subtract(const Duration(hours: 1))
                .millisecondsSinceEpoch ~/
            1000,
      ),
    );

    // A message stamped earlier than one already shown (clock skew or
    // delivery order) still notifies, once.
    final older = relay.message(
      first,
      friend,
      'five',
      age: const Duration(minutes: 10),
    );
    expect(older.createdAt, lessThan(d.createdAt));
    expect((await fixture.wake()).notifications.map((n) => n.eventId), [
      older.id,
    ]);
    expect((await fixture.wake()).notifications, isEmpty);

    // After a long quiet spell, every message since the last shown one
    // notifies, however far apart they arrived.
    final quiet = fixture.addCommunity();
    await shownAgo(quiet, const Duration(hours: 2));
    final quietDm = quiet.dmChannel();
    final quietFriend = quiet.person('Friend');
    final earlier = quiet.message(
      quietDm,
      quietFriend,
      'while you were away',
      age: const Duration(minutes: 50),
    );
    final latest = quiet.message(quietDm, quietFriend, 'and now');
    final caughtUp = await fixture.wake();
    expect(caughtUp.incomplete, isFalse);
    expect(
      caughtUp.notifications
          .where((n) => n.target.communityId == quiet.communityId)
          .map((n) => n.eventId),
      [latest.id, earlier.id],
    );

    // Messages that can't notify can fill a page of the fetch, and an
    // eligible one behind them must still show: here a DM behind messages
    // already shown, and a mention behind mentions in a muted channel.
    final crowded = fixture.addCommunity();
    final crowdedDm = crowded.dmChannel();
    final mutedDm = crowded.dmChannel();
    final crowdedRoom = crowded.channel();
    crowded.mute(mutedDm);
    final chatty = crowded.person('Chatty');
    const buriedAge = Duration(minutes: 12);
    final buriedDm = crowded.message(
      crowdedDm,
      chatty,
      'buried',
      age: buriedAge,
    );
    final buriedMention = crowded.message(
      crowdedRoom,
      chatty,
      'buried mention',
      mention: crowded.me,
      age: buriedAge,
    );
    for (var i = 0; i < pushWakeMessagePageSize + 5; i++) {
      final seen = crowded.message(crowdedDm, chatty, 'seen $i');
      expect(
        await fixture.openStore().claim(
          crowded.communityId,
          seen.id,
          DateTime.fromMillisecondsSinceEpoch(
            seen.createdAt * 1000,
            isUtc: true,
          ),
        ),
        isTrue,
      );
      crowded.message(mutedDm, chatty, 'muted $i', mention: crowded.me);
    }
    final dug = await fixture.wake();
    expect(dug.incomplete, isFalse);
    expect(
      dug.notifications
          .where((n) => n.target.communityId == crowded.communityId)
          .map((n) => n.eventId),
      unorderedEquals([buriedDm.id, buriedMention.id]),
    );
    expect(crowded.queries.first.every((f) => f['until'] == null), isTrue);
    expect(crowded.queries[1].every((f) => f['until'] != null), isTrue);
    expect((await fixture.wake()).notifications, isEmpty);

    // Subscriptions overlap: a DM that mentions me answers the DM filter and
    // also matches the mention filter. Being older than the room's mentions,
    // it must not move the mention filter's next page past them.
    final overlap = fixture.addCommunity();
    final palDm = overlap.dmChannel();
    final noisyDm = overlap.dmChannel();
    final room = overlap.channel();
    overlap.mute(noisyDm);
    final pal = overlap.person('Pal');
    final expected = [
      overlap
          .message(
            palDm,
            pal,
            'dm mention',
            mention: overlap.me,
            age: const Duration(minutes: 13),
          )
          .id,
      for (final minutes in [12, 11, 10])
        overlap
            .message(
              room,
              pal,
              'mention $minutes',
              mention: overlap.me,
              age: Duration(minutes: minutes),
            )
            .id,
    ];
    for (var i = 0; i < pushWakeMessagePageSize + 5; i++) {
      overlap.message(noisyDm, pal, 'muted $i', mention: overlap.me);
    }
    final untangled = await fixture.wake(timeouts: _contentTimeouts);
    expect(untangled.incomplete, isFalse);
    expect(
      untangled.notifications
          .where((n) => n.target.communityId == overlap.communityId)
          .map((n) => n.eventId),
      unorderedEquals(expected),
    );
  });

  test('every community notifies, each from its own relay', () async {
    final relays = [fixture.addCommunity(), fixture.addCommunity()];
    final events = <String>[];
    for (final relay in relays) {
      final dm = relay.dmChannel();
      events.add(relay.message(dm, relay.person('Friend'), 'hi').id);
    }

    final result = await fixture.wake();

    expect(result.notifications.map((n) => n.eventId).toSet(), events.toSet());
    expect(
      result.notifications.map((n) => n.target.communityId).toSet(),
      relays.map((r) => r.communityId).toSet(),
    );

    // Storage fails midway through one community. The other community's
    // message and the one claimed before the failure still show, and the
    // failing community is reported so the next wake finishes it, even
    // when the message left over arrived long after the one claimed.
    final [healthy, _] = relays;
    // A community whose last shown message is old, so the one left over is
    // also far from the one claimed.
    final failing = fixture.addCommunity();
    final newer = healthy.message(
      healthy.dmChannel(),
      healthy.person('A'),
      'a',
    );
    await shownAgo(failing, const Duration(hours: 2));
    final failingDm = failing.dmChannel();
    final friend = failing.person('B');
    final claimed = failing.message(
      failingDm,
      friend,
      'older',
      age: const Duration(minutes: 40),
    );
    final skipped = failing.message(failingDm, friend, 'newer');
    final partial = await fixture.wake(
      store: FailingShownMessageStore(
        fixture.openStore(),
        failing.communityId,
        succeed: 1,
      ),
    );
    expect(partial.notifications.map((n) => n.eventId).toSet(), {
      newer.id,
      claimed.id,
    });
    expect(partial.failedCommunityIds, [failing.communityId]);
    expect((await fixture.wake()).notifications.map((n) => n.eventId), [
      skipped.id,
    ]);
  });

  test(
    'a burst is bounded per conversation and overall, and not repeated',
    () async {
      final relay = fixture.addCommunity();
      final friend = relay.person('Friend');
      final channels = List.generate(4, (_) => relay.dmChannel());
      for (final channel in channels) {
        for (var i = 0; i < 12; i++) {
          relay.message(channel, friend, 'message $i');
        }
      }

      final result = await fixture.wake();

      expect(result.notifications, hasLength(pushWakeMaxNotifications));
      final counts = <String, int>{};
      for (final n in result.notifications) {
        counts.update(n.conversationId, (c) => c + 1, ifAbsent: () => 1);
      }
      expect(
        counts.values.every((c) => c <= pushWakeMaxPerConversation),
        isTrue,
      );
      // The messages left out are recorded as shown, so they don't resurface.
      expect((await fixture.wake()).notifications, isEmpty);
    },
  );

  group('slow and unreachable relays', () {
    const timeouts = PushWakeTimeouts(
      request: Duration(milliseconds: 150),
      metadata: Duration(milliseconds: 100),
      total: Duration(milliseconds: 600),
    );

    test('return what they have inside the budget, and recover', () async {
      // Room for the healthy relay to answer on a busy runner. The silent
      // one is still cut by the request budget, and the dead one at once.
      const budget = PushWakeTimeouts(
        request: Duration(seconds: 2),
        metadata: Duration(seconds: 1),
        total: Duration(seconds: 3),
      );
      final slow = fixture.addCommunity();
      final healthy = fixture.addCommunity();
      final dead = fixture.addCommunity();
      final slowMessage = slow.message(
        slow.dmChannel(),
        slow.person('Friend'),
        'slow',
      );
      final healthyMessage = healthy.message(
        healthy.dmChannel(),
        healthy.person('Friend'),
        'fast',
      );
      slow.silent = true;
      dead.unreachable = true;

      final watch = Stopwatch()..start();
      final result = await fixture.wake(timeouts: budget);

      // It gives up on the silent relay rather than waiting for it.
      expect(watch.elapsed, lessThan(budget.total * 2));
      expect(result.notifications.map((n) => n.eventId), [healthyMessage.id]);
      expect(result.incomplete, isTrue);
      expect(
        result.failedCommunityIds,
        [dead.communityId, slow.communityId]..sort(),
      );

      // Nothing was recorded for the communities that failed, so the next
      // wake finds their messages once they answer.
      slow.silent = false;
      dead.unreachable = false;
      final next = await fixture.wake(timeouts: budget);
      expect(next.incomplete, isFalse);
      expect(next.notifications.map((n) => n.eventId), [slowMessage.id]);
    });

    // The scenarios below each get their own fixture and the roomy budgets,
    // so a busy runner can't push a wake over the deadline they don't test.
    test(
      'a relay that answers with too much costs only its community',
      () async {
        // A relay that answers with more than a wake will buffer, inflate or
        // verify costs only its own community, and its messages are still
        // there once it behaves.
        final hostile = fixture.addCommunity();
        final hostileMessage = hostile.message(
          hostile.dmChannel(),
          hostile.person('Friend'),
          'hostile',
        );
        final signed = jsonEncode(hostileMessage.toJson());
        // A healthy community beside it, so a failure that spread would show.
        final neighbour = fixture.addCommunity();
        final neighbourMessage = neighbour.message(
          neighbour.dmChannel(),
          neighbour.person('Friend'),
          'fine',
        );
        final hostileAnswers = <String, http.Response Function()>{
          // Tiny on the wire, huge once inflated.
          'a gzip bomb': () => http.Response.bytes(
            gzip.encode(
              utf8.encode('[${' ' * (pushWakeMaxResponseBytes + 1)}]'),
            ),
            200,
            headers: {'content-type': 'application/json'},
          ),
          'an oversized body': () => http.Response(
            '[${' ' * (pushWakeMaxResponseBytes + 1)}]',
            200,
            headers: {'content-type': 'application/json'},
          ),
          'more events than asked for': () => http.Response(
            '[${List.filled(1000, signed).join(',')}]',
            200,
            headers: {'content-type': 'application/json'},
          ),
        };
        final shown = <String>[];
        for (final MapEntry(:key, :value) in hostileAnswers.entries) {
          hostile.hostileResponse = value;
          final attempt = await fixture.wake(timeouts: _contentTimeouts);
          expect(attempt.failedCommunityIds, [
            hostile.communityId,
          ], reason: key);
          expect(
            attempt.notifications.where(
              (n) => n.target.communityId == hostile.communityId,
            ),
            isEmpty,
            reason: key,
          );
          shown.addAll(attempt.notifications.map((n) => n.eventId));
        }
        // The neighbour's message was shown by the first wake, and only once.
        expect(shown, [neighbourMessage.id]);
        hostile.hostileResponse = null;
        final recovered = await fixture.wake(timeouts: _contentTimeouts);
        expect(recovered.notifications.map((n) => n.eventId), [
          hostileMessage.id,
        ]);
      },
    );

    test('a page too big to take is asked for again, halved', () async {
      // A page too big to take is asked for again with half the events, and
      // the fetch carries on at that size.
      final heavy = fixture.addCommunity();
      final heavyDm = heavy.dmChannel();
      heavy.mute(heavyDm);
      final bulky = heavy.person('Friend');
      final small = heavy.message(
        heavy.channel(),
        bulky,
        'small',
        mention: heavy.me,
        age: const Duration(minutes: 12),
      );
      final bulk = 'x' * 90000;
      for (var i = 0; i < 60; i++) {
        heavy.message(heavyDm, bulky, bulk, mention: heavy.me);
      }
      final halved = await fixture.wake(timeouts: _contentTimeouts);
      expect(halved.incomplete, isFalse);
      expect(halved.notifications.map((n) => n.eventId), [small.id]);
      expect(
        [for (final query in messageQueries(heavy)) query.first['limit']],
        [pushWakeMessagePageSize, 25, 25, 25],
      );
    });

    test('more history than the page cap leaves it unfinished', () async {
      // A relay with more history than the page cap allows still shows the
      // newest messages, and leaves its community unfinished.
      final endless = fixture.addCommunity();
      final endlessDm = endless.dmChannel();
      endless.mute(endlessDm);
      final noisy = endless.person('Friend');
      for (
        var i = 0;
        i < pushWakeMessagePageSize * pushWakeMaxMessagePages;
        i++
      ) {
        endless.message(endlessDm, noisy, 'noise $i', mention: endless.me);
      }
      final newest = endless.message(
        endless.channel(),
        noisy,
        'newest',
        mention: endless.me,
      );
      // A healthy community beside it, so a cap that spread would show.
      final neighbour = fixture.addCommunity();
      final neighbourMessage = neighbour.message(
        neighbour.dmChannel(),
        neighbour.person('Friend'),
        'fine',
      );
      final capped = await fixture.wake(timeouts: _contentTimeouts);
      expect(capped.failedCommunityIds, [endless.communityId]);
      expect(
        capped.notifications
            .where((n) => n.target.communityId == neighbour.communityId)
            .map((n) => n.eventId),
        [neighbourMessage.id],
      );
      expect(
        capped.notifications
            .where((n) => n.target.communityId == endless.communityId)
            .map((n) => n.eventId),
        [newest.id],
      );
      expect(messageQueries(endless), hasLength(pushWakeMaxMessagePages));
    });

    test('a later page failing leaves it unfinished, and resumes', () async {
      // A later page failing leaves the community unfinished too, and the
      // next wake reads on from what was shown.
      final flaky = fixture.addCommunity();
      final flakyDm = flaky.dmChannel();
      flaky.mute(flakyDm);
      final flakyFriend = flaky.person('Friend');
      final older = flaky.message(
        flaky.channel(),
        flakyFriend,
        'older',
        mention: flaky.me,
        age: const Duration(minutes: 12),
      );
      for (var i = 0; i < pushWakeMessagePageSize + 5; i++) {
        flaky.message(flakyDm, flakyFriend, 'noise $i', mention: flaky.me);
      }
      final latest = flaky.message(
        flaky.channel(),
        flakyFriend,
        'latest',
        mention: flaky.me,
      );
      flaky.unreachableAfter = 1;
      final cut = await fixture.wake(timeouts: _contentTimeouts);
      expect(cut.failedCommunityIds, contains(flaky.communityId));
      expect(
        cut.notifications
            .where((n) => n.target.communityId == flaky.communityId)
            .map((n) => n.eventId),
        [latest.id],
      );
      flaky.unreachableAfter = null;
      final resumed = await fixture.wake(timeouts: _contentTimeouts);
      expect(
        resumed.notifications
            .where((n) => n.target.communityId == flaky.communityId)
            .map((n) => n.eventId),
        [older.id],
      );
    });

    test('a full page inside one second stops the fetch', () async {
      // A full page inside one second can't be paged by time: the next
      // request would answer the same page. The fetch stops there, leaving
      // the community unfinished, rather than spending its pages on repeats.
      final stuck = fixture.addCommunity();
      final stuckDm = stuck.dmChannel();
      stuck.mute(stuckDm);
      final stuckFriend = stuck.person('Friend');
      stuck.message(
        stuck.channel(),
        stuckFriend,
        'behind',
        mention: stuck.me,
        age: const Duration(minutes: 12),
      );
      final second = pushWakeClock.subtract(const Duration(minutes: 1));
      for (var i = 0; i < pushWakeMessagePageSize + 5; i++) {
        stuck.message(
          stuckDm,
          stuckFriend,
          'same second $i',
          mention: stuck.me,
          at: second,
        );
      }
      final repeated = await fixture.wake(timeouts: _contentTimeouts);
      expect(repeated.failedCommunityIds, contains(stuck.communityId));
      expect(messageQueries(stuck), hasLength(2));
    });

    test('with nothing found say so, so the caller can fall back', () async {
      final relay = fixture.addCommunity()..unreachable = true;
      relay.message(relay.dmChannel(), relay.person('Friend'), 'hi');

      final result = await fixture.wake(timeouts: timeouts);

      expect(result.notifications, isEmpty);
      expect(result.incomplete, isTrue);

      // The budget starts with the wake, so a community list that never
      // loads can't hold it past that either.
      final unloaded = await fixture
          .wake(
            timeouts: timeouts,
            loadCommunities: () => Completer<List<Community>>().future,
          )
          .timeout(const Duration(seconds: 2));
      expect(unloaded.notifications, isEmpty);
      expect(unloaded.interrupted, isTrue);

      // The runner passes that on, so the caller still falls back.
      final run = await PushWakeRunner(
        (timeouts) => fixture.wake(
          timeouts: timeouts,
          loadCommunities: () => Completer<List<Community>>().future,
        ),
      ).wake(remaining: Duration.zero).timeout(const Duration(seconds: 2));
      expect(run.notifications, isEmpty);
      expect(run.incomplete, isTrue);
    });

    test('the whole wake stops at its total budget, claims included', () async {
      final relay = fixture.addCommunity()..silent = true;
      final first = relay
          .message(relay.dmChannel(), relay.person('Friend'), 'hi')
          .id;
      const patient = PushWakeTimeouts(
        request: Duration(seconds: 30),
        total: Duration(milliseconds: 300),
      );

      final watch = Stopwatch()..start();
      final result = await fixture.wake(timeouts: patient);

      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(result.failedCommunityIds, [relay.communityId]);

      // Storage that stalls on one claim past the budget doesn't hold the
      // wake. Messages not yet claimed stay unclaimed for the next wake. A
      // claim that only wins after the wake answered is recorded as shown but
      // never returned, so its community is reported incomplete, the wake is
      // marked unreported, and the caller falls back.
      relay.silent = false;
      final friend = relay.person('Friend');
      final sent = [
        first,
        for (var i = 0; i < 3; i++)
          for (final channel in [relay.dmChannel()])
            for (var j = 0; j < 6; j++)
              relay.message(channel, friend, 'message $i $j').id,
      ];
      const tight = PushWakeTimeouts(
        request: Duration(seconds: 30),
        metadata: Duration(seconds: 30),
        total: Duration(milliseconds: 700),
      );
      // The oldest is claimed first, so the resolver always reaches it
      // before the deadline, however slow the runner.
      final heldId = sent.first;
      final release = Completer<void>();
      final heldStore = HeldClaimShownMessageStore(
        fixture.openStore(),
        heldId,
        release.future,
      );
      final stopped = Stopwatch()..start();
      final partial = await fixture.wake(store: heldStore, timeouts: tight);
      expect(stopped.elapsed, lessThan(const Duration(seconds: 2)));
      expect(heldStore.entered, isTrue);
      release.complete();
      expect(await heldStore.recorded, isTrue);
      final partialIds = partial.notifications.map((n) => n.eventId).toList();
      expect(partialIds, isNot(contains(heldId)));
      expect(partial.failedCommunityIds, [relay.communityId]);
      expect(partial.unreported, isTrue);
      final rest = await fixture.wake();
      expect(rest.incomplete, isFalse);
      expect(
        [...partialIds, ...rest.notifications.map((n) => n.eventId)]..sort(),
        [...sent.where((id) => id != heldId)]..sort(),
      );

      relay.slowProfiles = true;
      final late = relay.message(relay.dmChannel(), friend, 'late names');
      final lookup = Stopwatch()..start();
      final unnamed = await fixture.wake(timeouts: tight);
      expect(lookup.elapsed, lessThan(const Duration(seconds: 2)));
      expect(unnamed.notifications.map((n) => n.eventId), [late.id]);
      // Cut short outside any claim, everything it claimed is returned.
      expect(unnamed.unreported, isFalse);

      // Storage that never answers for one community holds back neither the
      // others nor what it claimed before it stalled, and the community is
      // left for the next wake.
      final healthy = fixture.addCommunity();
      final stalled = fixture.addCommunity();
      final healthyFriend = healthy.person('Friend');
      final stalledFriend = stalled.person('Friend');
      final healthyDm = healthy.dmChannel();
      final stalledDm = stalled.dmChannel();
      final fine = healthy.message(healthyDm, healthyFriend, 'fine');
      final claimedFirst = stalled.message(stalledDm, stalledFriend, 'first');
      stalled.message(stalledDm, stalledFriend, 'second');
      final hung = Stopwatch()..start();
      final cutShort = await fixture
          .wake(
            store: StalledShownMessageStore(
              fixture.openStore(),
              stalled.communityId,
              succeed: 1,
            ),
            timeouts: tight,
          )
          .timeout(const Duration(seconds: 3));
      expect(hung.elapsed, lessThan(const Duration(seconds: 2)));
      expect(cutShort.failedCommunityIds, [stalled.communityId]);
      expect(cutShort.notifications.map((n) => n.eventId).toSet(), {
        fine.id,
        claimedFirst.id,
      });
      // The claim still running may yet win, recording a message the wake
      // never returned, so the wake says so.
      expect(cutShort.unreported, isTrue);

      // A stalled claim for a message with nothing to show would not have
      // been returned anyway, so nothing is lost.
      final blank = fixture.addCommunity();
      blank.message(blank.dmChannel(), blank.person('Friend'), '  \n\t ');
      final blankStall = await fixture
          .wake(
            store: StalledShownMessageStore(
              fixture.openStore(),
              blank.communityId,
              succeed: 0,
            ),
            timeouts: tight,
          )
          .timeout(const Duration(seconds: 3));
      expect(blankStall.failedCommunityIds, [blank.communityId]);
      expect(blankStall.unreported, isFalse);

      // Once the budget is spent, nothing more is sent to a relay.
      final gate = Completer<void>();
      int queried() => fixture.relays.fold(0, (n, r) => n + r.queries.length);
      final before = queried();
      final gated = await fixture.wake(
        store: SlowShownMessageStore(
          fixture.openStore(),
          Duration.zero,
          newestGate: gate.future,
        ),
        timeouts: const PushWakeTimeouts(total: Duration(milliseconds: 300)),
      );
      expect(gated.notifications, isEmpty);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(queried(), before);
    });
  });

  group('overlapping writers', () {
    Future<void> untilQueries(FakePushRelay relay, int count) async {
      while (relay.queries.length < count) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('two wakes in different isolates never notify twice', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final sent = [
        for (var i = 0; i < 5; i++) relay.message(dm, friend, 'message $i').id,
      ];
      final release = relay.hold = Completer<void>();

      // Each opens its own store over the same files.
      final wakes = [
        fixture.wake(store: fixture.openStore()),
        fixture.wake(store: fixture.openStore()),
      ];
      await untilQueries(relay, 2);
      release.complete();
      final results = await Future.wait(wakes);

      final shown = [
        for (final result in results)
          ...result.notifications.map((n) => n.eventId),
      ];
      expect(shown, unorderedEquals(sent));
    });

    test('the app marking a message seen during a run is respected', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final seen = relay.message(dm, friend, 'already on screen');
      final unseen = relay.message(dm, friend, 'not yet');
      final release = relay.hold = Completer<void>();

      final wake = fixture.wake();
      await untilQueries(relay, 1);
      // The foreground app shows the message and records it.
      expect(
        await fixture.openStore().claim(
          relay.communityId,
          seen.id,
          DateTime.fromMillisecondsSinceEpoch(
            seen.createdAt * 1000,
            isUtc: true,
          ),
        ),
        isTrue,
      );
      release.complete();

      expect((await wake).notifications.map((n) => n.eventId), [unseen.id]);
    });

    test('a wake mid-run reruns once, and loses and repeats nothing', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final before = relay.message(dm, friend, 'before the fetch');
      final release = relay.hold = Completer<void>();
      var passes = 0;
      final runner = PushWakeRunner((timeouts) {
        passes++;
        return fixture.wake(timeouts: timeouts);
      });

      final first = runner.wake();
      await untilQueries(relay, 1);
      // A message arrives after the fetch started, and its wake finds a run
      // already going.
      final after = relay.message(dm, friend, 'after the fetch');
      final second = runner.wake();
      final third = runner.wake();
      release.complete();
      relay.hold = null;

      final results = await Future.wait([first, second, third]);

      expect(passes, 2);
      for (final result in results) {
        expect(result.notifications.map((n) => n.eventId), [
          after.id,
          before.id,
        ]);
      }

      // All passes share one budget: when the first pass leaves too little
      // of it, a wake mid-run does not start another pass. The run returns
      // what it found, and is incomplete, since the later wake's message was
      // never looked for and the caller must fall back for it.
      final short = PushWakeRunner(
        (timeouts) {
          passes++;
          return fixture.wake(timeouts: timeouts);
        },
        budget: const Duration(seconds: 5),
        minimumPass: const Duration(seconds: 10),
      );
      final late = relay.message(dm, friend, 'during a slow pass');
      final slow = relay.hold = Completer<void>();
      final queries = relay.queries.length;
      final fourth = short.wake();
      await untilQueries(relay, queries + 1);
      final fifth = short.wake();
      slow.complete();
      relay.hold = null;

      for (final result in await Future.wait([fourth, fifth])) {
        expect(result.notifications.map((n) => n.eventId), [late.id]);
        expect(result.incomplete, isTrue);
      }
      expect(passes, 3);

      // A rerun that fails keeps what the first pass already claimed, and
      // reports the run incomplete, so an empty first pass still ends in the
      // generic notification.
      var failingPasses = 0;
      final failing = PushWakeRunner((timeouts) {
        if (++failingPasses > 1) throw StateError('storage unreadable');
        return fixture.wake(timeouts: timeouts);
      });
      final kept = relay.message(dm, friend, 'before a failed rerun');
      final held = relay.hold = Completer<void>();
      final queriesBefore = relay.queries.length;
      final sixth = failing.wake();
      await untilQueries(relay, queriesBefore + 1);
      final seventh = failing.wake();
      held.complete();
      relay.hold = null;
      for (final result in await Future.wait([sixth, seventh])) {
        expect(result.notifications.map((n) => n.eventId), [kept.id]);
        expect(result.incomplete, isTrue);
      }
      expect(failingPasses, 2);

      failingPasses = 0;
      final emptyHeld = relay.hold = Completer<void>();
      final emptyBefore = relay.queries.length;
      final eighth = failing.wake();
      await untilQueries(relay, emptyBefore + 1);
      final ninth = failing.wake();
      emptyHeld.complete();
      relay.hold = null;
      for (final result in await Future.wait([eighth, ninth])) {
        expect(result.notifications, isEmpty);
        expect(result.incomplete, isTrue);
        expect(result.unreported, isFalse);
      }
      expect(failingPasses, 2);

      // A message lost by one pass stays lost, so a clean rerun still
      // reports it.
      var lostPasses = 0;
      final losing = PushWakeRunner((timeouts) async {
        final result = await fixture.wake(timeouts: timeouts);
        return ++lostPasses > 1
            ? result
            : PushWakeResult(
                notifications: result.notifications,
                unreported: true,
              );
      });
      final lostHeld = relay.hold = Completer<void>();
      final lostBefore = relay.queries.length;
      final tenth = losing.wake();
      await untilQueries(relay, lostBefore + 1);
      final eleventh = losing.wake();
      lostHeld.complete();
      relay.hold = null;
      for (final result in await Future.wait([tenth, eleventh])) {
        expect(result.incomplete, isFalse);
        expect(result.unreported, isTrue);
      }
      expect(lostPasses, 2);
    });
  });

  test('a first wake long after enrollment finds the message that caused it, '
      'and nothing older than a wake can be', () async {
    final relay = fixture.addCommunity();
    final dm = relay.dmChannel();
    final friend = relay.person('Friend');
    // Sent well before push was set up, and while the phone was unreachable.
    final before = relay.message(
      dm,
      friend,
      'before',
      age: const Duration(hours: 5),
    );
    // Sent after enrollment, but its wake expired at the relay long ago.
    final expired = relay.message(
      dm,
      friend,
      'expired',
      age: const Duration(hours: 2),
    );
    final missed = relay.message(
      dm,
      friend,
      'while the phone was away',
      age: const Duration(minutes: 50),
    );
    // Push was set up three hours ago, and no wake has run since.
    await fixture.openStore().recordBaseline(
      relay.communityId,
      pushWakeClock.subtract(const Duration(hours: 3)),
    );

    final result = await fixture.wake();
    expect(result.incomplete, isFalse);
    expect(result.notifications.map((n) => n.eventId), [missed.id]);
    expect(
      result.notifications.map((n) => n.eventId),
      isNot(anyOf(contains(before.id), contains(expired.id))),
    );
    // Shown now, so the next wake does not repeat it.
    expect((await fixture.wake()).notifications, isEmpty);
  });

  test('a community whose messages never notify reads only the last hour '
      'on every wake', () async {
    final relay = fixture.addCommunity();
    final dm = relay.dmChannel();
    // Push was set up two days ago, and since then only I have written, from
    // another device, more than the wake reads in its pages.
    await fixture.openStore().recordBaseline(
      relay.communityId,
      pushWakeClock.subtract(const Duration(days: 2)),
    );
    for (var i = 0; i < 300; i++) {
      relay.message(
        dm,
        relay.me,
        'from my laptop $i',
        at: pushWakeClock.subtract(Duration(hours: 2, minutes: i)),
      );
    }

    for (var wake = 0; wake < 2; wake++) {
      final before = relay.queries.length;
      final result = await fixture.wake();
      // Complete, so no generic alert is posted for it.
      expect(result.incomplete, isFalse);
      expect(result.notifications, isEmpty);
      expect(relay.queries.length - before, lessThan(3));
    }
  });

  group('a baseline written while the phone clock ran fast', () {
    // Turned on while the clock was 40 minutes fast; it has since been
    // corrected.
    Future<void> enableFast(FakePushRelay relay) =>
        DirectoryShownMessageStore(
          fixture.directory,
          now: () => pushWakeClock.add(const Duration(minutes: 40)),
        ).recordBaseline(
          relay.communityId,
          pushWakeClock.add(const Duration(minutes: 40)),
          restart: true,
        );

    test('does not hide the message that caused a wake', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      await enableFast(relay);
      final cause = relay.message(
        dm,
        friend,
        'just now',
        age: const Duration(minutes: 1),
      );

      final result = await fixture.wake();
      expect(result.notifications.map((n) => n.eventId), [cause.id]);
      expect((await fixture.wake()).notifications, isEmpty);
    });

    test('turned back on 90 seconds fast, through a wake that reaches no '
        'relay, does not show a notified message again', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final notified = relay.message(
        dm,
        friend,
        'notified',
        age: const Duration(minutes: 14),
      );
      expect((await fixture.wake()).notifications.map((n) => n.eventId), [
        notified.id,
      ]);
      // Push turned off and back on with the clock 90 seconds fast.
      final ahead = pushWakeClock.add(const Duration(seconds: 90));
      await DirectoryShownMessageStore(
        fixture.directory,
        now: () => ahead,
      ).recordBaseline(relay.communityId, ahead, restart: true);
      relay.unreachable = true;
      await fixture.wake(at: ahead);
      relay.unreachable = false;
      // The clock has since been corrected.
      final fresh = relay.message(
        dm,
        friend,
        'just now',
        age: const Duration(minutes: 1),
      );

      final result = await fixture.wake();
      expect(result.notifications.map((n) => n.eventId), [fresh.id]);
    });

    test('turned back on a few seconds fast does not bring back the earlier '
        'opt-in', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      // Push was set up two days ago and nothing has been shown since.
      await fixture.openStore().recordBaseline(
        relay.communityId,
        pushWakeClock.subtract(const Duration(days: 2)),
      );
      // Sent while push was off.
      final whileOff = relay.message(
        dm,
        friend,
        'while off',
        age: const Duration(minutes: 40),
      );
      // Turned back on with the clock 3 seconds fast; it has since been
      // corrected.
      final ahead = pushWakeClock.add(const Duration(seconds: 3));
      await DirectoryShownMessageStore(
        fixture.directory,
        now: () => ahead,
      ).recordBaseline(relay.communityId, ahead, restart: true);
      final fresh = relay.message(
        dm,
        friend,
        'just now',
        age: const Duration(minutes: 1),
      );

      final result = await fixture.wake();
      expect(result.notifications.map((n) => n.eventId), [fresh.id]);
      expect(
        result.notifications.map((n) => n.eventId),
        isNot(contains(whileOff.id)),
      );
    });

    test('does not outrank a message shown after the correction', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      await enableFast(relay);
      // A wake after the correction showed this one.
      final shown = relay.message(
        dm,
        friend,
        'shown',
        age: const Duration(minutes: 30),
      );
      expect(
        await fixture.openStore().claim(
          relay.communityId,
          shown.id,
          DateTime.fromMillisecondsSinceEpoch(
            shown.createdAt * 1000,
            isUtc: true,
          ),
        ),
        isTrue,
      );
      // Its wake arrives 25 minutes late.
      final delayed = relay.message(
        dm,
        friend,
        'delayed',
        age: const Duration(minutes: 25),
      );

      final result = await fixture.wake();
      expect(result.notifications.map((n) => n.eventId), [delayed.id]);
    });
  });
}

/// Holds the first group memory write until [release], saying when it starts.
class _HeldGroupMemoryWrite extends SlowShownMessageStore {
  _HeldGroupMemoryWrite(
    ShownMessageStore inner, {
    required this.writing,
    required this.release,
  }) : super(inner, Duration.zero);

  final Completer<void> writing;
  final Future<void> release;

  @override
  Future<void> writeGroupMemory(
    String community,
    String memory, {
    bool Function(String? current)? replaces,
  }) async {
    if (!writing.isCompleted) {
      writing.complete();
      await release;
    }
    return super.writeGroupMemory(community, memory, replaces: replaces);
  }
}

/// Counts the reads only the group stage makes.
class _CountingGroupReads extends SlowShownMessageStore {
  _CountingGroupReads(ShownMessageStore inner) : super(inner, Duration.zero);

  int groupReads = 0;

  @override
  Future<String?> readGroupMemory(String community) {
    groupReads++;
    return super.readGroupMemory(community);
  }

  @override
  Future<ShownGroupProgress> groupProgress(String community) {
    groupReads++;
    return super.groupProgress(community);
  }
}

String _hex(int n) => n.toRadixString(16).padLeft(64, '0');
