import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:buzz/shared/read_state/thread_follows_format.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_follows.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nostr/nostr.dart' as nostr;

import 'fake_buzz_v1_relay.dart';

// A BIP-340 test vector key, not anyone's account.
final _keys = nostr.Keys(
  'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
);
const _channel = 'a5f83450-f4a9-41a6-8190-73d99d534a8e';
String _key(String c) => threadFollowKey(_channel, hex(c));

Map<String, ThreadFollowChoice> _known(RelayFollows relay) =>
    relayThreadFollowChoices(relay, const {});

/// One device: its synced choices and what it learned from the relay.
class _Device {
  _Device(FakeBuzzV1Relay relay, [this.own = const {}]) {
    final client = BuzzV1Client(
      relayOrigin: Uri.parse('https://relay.example.org'),
      nsec: _keys.nsec,
      pubkey: _keys.public,
      http: RelayHttpQueryClient(client: relay.client),
    );
    follows = RelayFollowSync(
      read: client.follows,
      write: client.readState,
      entries: () => saving ? null : (all: synced, own: own),
      channels: () => channels,
      publish: (next) {
        relayFollows = next;
        published++;
      },
      random: math.Random(1),
    );
    addTearDown(follows.dispose);
  }

  /// Made here, and on other devices.
  Map<String, ThreadFollowChoice> own;
  Map<String, ThreadFollowChoice> peers = const {};
  Map<String, ThreadFollowChoice> get synced => {...own, ...peers};
  bool saving = false;
  RelayFollows relayFollows = const {};
  int published = 0;
  Map<String, bool> channels = {_channel: false};
  Map<String, ThreadFollowChoice> get known => _known(relayFollows);
  Map<String, ThreadFollowChoice> get shown =>
      relayThreadFollowChoices(relayFollows, synced);
  late final RelayFollowSync follows;
}

void main() {
  late FakeBuzzV1Relay relay;

  setUp(() {
    relay = FakeBuzzV1Relay(pubkey: _keys.public);
    debugRunBuzzV1Decode = <T>(decode) => SynchronousFuture(decode());
  });

  List<String> reads() => [
    for (final request in relay.requests)
      if (request.method == 'GET') request.url.query,
  ];

  test('imports choices with their own times, another device reads them back, '
      'and an older one never replaces a newer', () async {
    relay.follow(_channel, hex('2'), 'followed', 60);
    final phone = _Device(relay, {
      _key('1'): (follow: true, at: 0),
      _key('2'): (follow: false, at: 50),
      // Not a relay channel.
      threadFollowKey('room', hex('3')): (follow: true, at: 9),
    });
    await phone.follows.sync();
    expect(relay.intents, [
      {
        'type': 'set_follow',
        'target': {'channel_id': _channel, 'root_id': hex('1')},
        'follow': 'followed',
        'at': 0,
      },
    ]);
    final both = {
      _key('1'): (follow: true, at: 0),
      _key('2'): (follow: true, at: 60),
    };
    expect(phone.known, both);
    final tablet = _Device(relay);
    await tablet.follows.sync();
    expect(tablet.known, both);
    expect(relay.intents, hasLength(1));

    // A live choice goes out at once, and only once.
    phone.own = {_key('2'): (follow: false, at: 70)};
    await phone.follows.check();
    await phone.follows.check();
    expect(relay.intents, hasLength(2));
    expect(relay.followOf(hex('2'))!['follow'], 'unfollowed');
  });

  test('a failed send reads what another device chose before it retries', () {
    fakeAsync((async) {
      final phone = _Device(relay, {_key('1'): (follow: true, at: 80)});
      relay.failAfter(1, http.Response('', 503));
      phone.follows.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(2));
      relay.follow(_channel, hex('1'), 'unfollowed', 90);

      // In the background the wait holds and nothing goes out.
      phone.follows.pause();
      async.elapse(const Duration(minutes: 1));
      expect(relay.requests, hasLength(2));
      phone.follows.unpause();
      phone.follows.sync();
      async.flushMicrotasks();
      expect(reads(), ['after=0&limit=500', 'after=0&limit=500']);
      expect(relay.intents, isEmpty);
      expect(phone.known, {_key('1'): (follow: false, at: 90)});

      // A read right after the last one is skipped.
      phone.follows.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(3));
    });
  });

  test('waits longer after each failed write, though its reads work', () {
    fakeAsync((async) {
      final phone = _Device(relay, {_key('1'): (follow: true, at: 80)});
      // Every write fails; the read before each one works.
      for (var write = 0; write < 40; write++) {
        relay.failAfter(2 * write + 1, http.Response('', 503));
      }
      phone.follows.sync();
      async.elapse(const Duration(minutes: 10));
      expect(relay.requests.length, inInclusiveRange(16, 28));
      expect(relay.intents, isEmpty);
    });
  });

  test(
    'sends an unfollow made in the same second as a follow already sent',
    () async {
      final phone = _Device(relay, {_key('1'): (follow: true, at: 80)});
      await phone.follows.sync();
      phone.own = {_key('1'): (follow: false, at: 80)};
      await phone.follows.check();
      expect(relay.followOf(hex('1'))!['follow'], 'unfollowed');
    },
  );

  test(
    'a refused choice is not repeated, and a refused read sends nothing',
    () async {
      final phone = _Device(relay, {_key('1'): (follow: true, at: 80)});
      relay.failAfter(0, http.Response('', 403));
      await phone.follows.sync();
      expect(relay.requests, hasLength(1));
      relay.failAfter(
        1,
        http.Response('{"outcomes":[{"status":"blocked"}]}', 200),
      );
      await phone.follows.sync();
      await phone.follows.check();
      expect(relay.requests, hasLength(3));
      expect(phone.known, isEmpty);
    },
  );

  test('reads every page, keeps one read before a failure, and starts over on '
      'reset', () {
    Map<String, Object?> page(String c, int next, {bool more = false}) => {
      'follows': [
        {
          'channel_id': _channel,
          'root_id': hex(c),
          'follow': 'followed',
          'at': 5,
        },
      ],
      'next': next,
      'more': more,
      'reset': false,
    };
    http.Response json(Object body) => http.Response(jsonEncode(body), 200);
    relay.queued.addAll([
      json(page('1', 4, more: true)),
      json(page('2', 9)),
      json(page('4', 12, more: true)),
      http.Response('', 500),
      json({'follows': <Object>[], 'next': 12, 'more': false, 'reset': false}),
      json({'follows': <Object>[], 'next': 0, 'more': false, 'reset': true}),
      json(page('3', 2)),
    ]);
    fakeAsync((async) {
      final phone = _Device(relay);
      phone.follows.sync();
      async.flushMicrotasks();
      expect(phone.known.keys, [_key('1'), _key('2')]);
      // The retry has nothing new, but the page before the failure counts.
      phone.follows.sync(force: true);
      async.elapse(const Duration(seconds: 30));
      expect(phone.known.keys, [_key('1'), _key('2'), _key('4')]);
      phone.follows.sync(force: true);
      async.flushMicrotasks();
      expect(phone.known.keys, [_key('3')]);
    });
    expect(reads(), [
      for (final after in [0, 4, 9, 12, 12, 12, 0]) 'after=$after&limit=500',
    ]);
  });

  for (final reset in [false, true]) {
    test(
      'page 20 with ${reset ? "reset" : "more"} still needs a final page',
      () async {
        final phone = _Device(relay, {_key('1'): (follow: true, at: 80)});
        for (var i = 1; i <= 20; i++) {
          relay.queued.add(
            http.Response(
              jsonEncode({
                'follows': [
                  {
                    'channel_id': _channel,
                    'root_id': hex('2'),
                    'follow': 'followed',
                    'at': i,
                  },
                ],
                'next': i,
                'more': true,
                'reset': reset && i == 20,
              }),
              200,
            ),
          );
        }
        await phone.follows.sync();
        expect(phone.published, 0);
        expect(relay.intents, isEmpty);
        await phone.follows.sync(unchanged: (after: 0, next: 30));
        expect(reads()[20], 'after=${reset ? 0 : 20}&limit=500');
        expect(relay.intents, hasLength(1));
      },
    );
  }

  test('an overflowing relay copy stays incomplete across passes', () async {
    var calls = 0;
    var published = 0;
    final sync = RelayFollowSync(
      read: (after) async {
        calls++;
        return FollowPage(
          follows: [
            for (var i = 1; i <= activityPageLimit; i++)
              RelayFollow(
                channelId: _channel,
                rootId: (after + i).toRadixString(16).padLeft(64, '0'),
                follow: RelayFollowState.followed,
                at: 60,
              ),
          ],
          next: after + activityPageLimit,
          more: calls < 21,
          reset: false,
        );
      },
      write: (_) => throw StateError('unexpected write'),
      entries: () => null,
      channels: () => const {},
      publish: (_) => published++,
      random: math.Random(1),
    );
    addTearDown(sync.dispose);
    await sync.sync();
    await sync.sync(force: true);
    expect(calls, 21);
    expect(published, 0);
  });

  test('sends only where the relay takes it, and joining a channel reads from '
      'the start', () async {
    const joined = 'b5f83450-f4a9-41a6-8190-73d99d534a8e';
    const dm = 'c5f83450-f4a9-41a6-8190-73d99d534a8e';
    final phone = _Device(relay, {
      threadFollowKey(joined, hex('1')): (follow: true, at: 5),
      threadFollowKey(dm, hex('2')): (follow: true, at: 5),
    })..channels = {_channel: false, dm: true};
    relay.follow(_channel, hex('9'), 'followed', 1);
    await phone.follows.sync();
    expect(relay.intents, isEmpty);
    phone.channels = {...phone.channels, joined: false};
    phone.follows.joined();
    await pumpEventQueue();
    expect(reads(), ['after=0&limit=500', 'after=0&limit=500']);
    expect(relay.intents, hasLength(1));
    expect(relay.followOf(hex('1'))!['follow'], 'followed');
  });

  test('ignores only the choices dated more than a day ahead, and sends '
      'none', () async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    relay
      ..follow(_channel, hex('1'), 'followed', 0xfffffffe)
      ..follow(_channel, hex('2'), 'followed', now + 90000)
      ..follow(_channel, hex('3'), 'followed', now + 80000);
    final phone = _Device(relay, {_key('1'): (follow: false, at: 0xffffffff)});
    await phone.follows.sync();
    expect(phone.known, {_key('3'): (follow: true, at: now + 80000)});
    expect(relay.intents, isEmpty);
  });

  test('a join reads again after a refusal for good', () async {
    final phone = _Device(relay);
    relay
      ..failAfter(0, http.Response('', 403))
      ..follow(_channel, hex('1'), 'followed', 5);
    await phone.follows.sync();
    phone.follows.joined();
    await pumpEventQueue();
    expect(phone.known.keys, [_key('1')]);
  });

  group('with requests held', () {
    late List<({int after, Completer<FollowPage> page})> reads;
    late Completer<IntentResponse> write;
    late Map<String, ThreadFollowChoice> known;
    late RelayFollowSync follows;
    final mine = {_key('1'): (follow: true, at: 80)};

    RelayFollow choice(String c, RelayFollowState follow, int at) =>
        RelayFollow(
          channelId: _channel,
          rootId: hex(c),
          follow: follow,
          at: at,
        );
    FollowPage page(List<RelayFollow> follows, int next, {bool more = false}) =>
        FollowPage(follows: follows, next: next, more: more, reset: false);

    setUp(() {
      reads = [];
      write = Completer();
      known = const {};
      follows = RelayFollowSync(
        read: (after) {
          reads.add((after: after, page: Completer()));
          return reads.last.page.future;
        },
        write: (_) => write.future,
        entries: () => (all: mine, own: mine),
        channels: () => {_channel: false},
        publish: (next) => known = _known(next),
        random: math.Random(1),
      );
      addTearDown(follows.dispose);
    });

    test('background reset keeps the previous copy until recovery', () async {
      final first = follows.sync();
      reads.last.page.complete(
        page([choice('1', RelayFollowState.unfollowed, 90)], 3),
      );
      await first;
      final next = follows.sync(force: true);
      follows.pause();
      reads.last.page.complete(
        const FollowPage(follows: [], next: 0, more: false, reset: true),
      );
      await next;
      follows.unpause();
      unawaited(follows.check());
      await pumpEventQueue();
      expect(known[_key('1')]?.at, 90);
      final recovery = follows.sync(unchanged: (after: 0, next: 6));
      expect(reads.last.after, 0);
      reads.last.page.complete(
        page([choice('1', RelayFollowState.unfollowed, 91)], 6),
      );
      await recovery;
      expect(known[_key('1')]?.at, 91);
    });

    for (final (state, at) in [
      (RelayFollowState.unfollowed, 80),
      (RelayFollowState.unfollowed, 90),
      (RelayFollowState.auto, 80),
    ]) {
      test('a read asked for during a send runs, and the send\'s older answer '
          'does not undo it (${state.name} at $at)', () async {
        unawaited(follows.sync());
        reads.last.page.complete(page([], 3));
        await pumpEventQueue();
        follows.joined();
        await pumpEventQueue();
        expect(reads.map((read) => read.after), [0, 0]);
        reads.last.page.complete(page([choice('1', state, at)], 5));
        await pumpEventQueue();
        write.complete(
          IntentResponse(
            const [IntentOutcome.applied],
            const [],
            [choice('1', RelayFollowState.followed, 80)],
          ),
        );
        await pumpEventQueue();
        expect(known, {
          if (state == RelayFollowState.unfollowed)
            _key('1'): (follow: false, at: at),
        });
      });
    }

    test(
      'a read cut short by leaving the app goes on when it returns',
      () async {
        unawaited(follows.sync());
        reads.last.page.complete(page([], 3));
        await pumpEventQueue();
        follows.joined();
        await pumpEventQueue();
        follows.pause();
        reads.last.page.complete(
          page([choice('2', RelayFollowState.followed, 5)], 2, more: true),
        );
        await pumpEventQueue();
        follows.unpause();
        unawaited(follows.sync());
        await pumpEventQueue();
        expect(reads.map((read) => read.after), [0, 0, 2]);
      },
    );

    test('peer choices arriving mid-read wait for a fresh read, and a join '
        'mid-send halts the next batch until its reread finishes', () async {
      const joined = 'b5f83450-f4a9-41a6-8190-73d99d534a8e';
      final readReqs = <({int after, Completer<FollowPage> page})>[];
      final writeBatches =
          <({List<ReadIntent> intents, Completer<IntentResponse> reply})>[];
      var own = <String, ThreadFollowChoice>{_key('1'): (follow: true, at: 10)};
      var peers = <String, ThreadFollowChoice>{};
      var channels = <String, bool>{_channel: false};
      final sync = RelayFollowSync(
        read: (after) {
          readReqs.add((after: after, page: Completer()));
          return readReqs.last.page.future;
        },
        write: (intents) {
          writeBatches.add((intents: intents, reply: Completer()));
          return writeBatches.last.reply.future;
        },
        entries: () => (all: {...own, ...peers}, own: own),
        channels: () => channels,
        publish: (_) {},
        random: math.Random(1),
      );
      addTearDown(sync.dispose);

      // Start initial read; a peer choice arrives while the read is in flight.
      unawaited(sync.sync());
      peers = {_key('2'): (follow: true, at: 20)};
      readReqs.last.page.complete(page([], 1));
      await pumpEventQueue();

      // Only the choice present at read start is sent, not the mid-read peer.
      expect(writeBatches, hasLength(1));
      expect(writeBatches.single.intents.map((i) => i.rootId), [hex('1')]);

      // Join a channel while batch 1 is in flight.
      channels = {...channels, joined: false};
      own = {...own, threadFollowKey(joined, hex('3')): (follow: true, at: 30)};
      sync.joined();
      await pumpEventQueue();
      expect(readReqs.map((r) => r.after), [0, 0]);

      // Completing batch 1 must NOT start batch 2 while the join reread runs.
      writeBatches.single.reply.complete(
        const IntentResponse([IntentOutcome.applied], [], []),
      );
      await pumpEventQueue();
      expect(writeBatches, hasLength(1));

      // Once the join reread finishes (already having peer '2'), only '3' goes.
      readReqs.last.page.complete(
        page([choice('2', RelayFollowState.followed, 20)], 2),
      );
      await pumpEventQueue();
      expect(writeBatches, hasLength(2));
      expect(writeBatches.last.intents.map((i) => i.rootId), [hex('3')]);

      // If another join read fails (entering backoff) before batch 2 returns,
      // completing batch 2 must NOT start batch 3 during backoff.
      own = {...own, _key('4'): (follow: true, at: 40)};
      sync.joined();
      await pumpEventQueue();
      expect(readReqs, hasLength(3));
      readReqs.last.page.completeError(BuzzV1Exception(503));
      await pumpEventQueue();
      writeBatches.last.reply.complete(
        const IntentResponse([IntentOutcome.applied], [], []),
      );
      await pumpEventQueue();
      expect(writeBatches, hasLength(2));
    });

    test('a same-second auto wins over an inferred follow, whether returned '
        'in the write answer or on the next read', () async {
      unawaited(follows.sync());
      reads.last.page.complete(page([], 3));
      await pumpEventQueue();
      // Even when the POST omits the winning auto row, a subsequent GET with
      // auto at the same second replaces the inferred follow.
      write.complete(const IntentResponse([IntentOutcome.applied], [], []));
      await pumpEventQueue();
      expect(known, {_key('1'): (follow: true, at: 80)});

      unawaited(follows.sync(force: true));
      reads.last.page.complete(
        page([choice('1', RelayFollowState.auto, 80)], 4),
      );
      await pumpEventQueue();
      expect(known, isEmpty);
    });
  });

  test('shows the newest choice, the relay\'s or a synced one', () async {
    const dm = 'c5f83450-f4a9-41a6-8190-73d99d534a8e';
    final inDm = threadFollowKey(dm, hex('3'));
    final phone = _Device(relay, {_key('1'): (follow: true, at: 10)})
      ..channels = {_channel: false, dm: true}
      ..saving = true;
    relay.follow(_channel, hex('2'), 'followed', 20);
    // Read, but not imported: a choice here is still being saved.
    await phone.follows.sync();
    final both = {
      _key('1'): (follow: true, at: 10),
      _key('2'): (follow: true, at: 20),
    };
    expect(relay.intents, isEmpty);
    expect(phone.shown, both);
    phone.saving = false;
    await phone.follows.check();
    expect(relay.intents, hasLength(1));
    expect(phone.shown, both);

    // A reset on the relay is not undone by the older synced choice.
    relay.follow(_channel, hex('1'), 'auto', 30);
    await phone.follows.sync(force: true);
    expect(phone.shown, {_key('2'): (follow: true, at: 20)});

    // Shown before the relay answers, and a DM's though the relay has none.
    relay.failAfter(0, http.Response('', 403));
    phone
      ..own = {_key('2'): (follow: false, at: 40)}
      ..peers = {inDm: (follow: true, at: 40)};
    await phone.follows.check();
    expect(phone.shown, {...phone.own, ...phone.peers});
  });

  test('reads for a choice from another device, and sends it only if the relay '
      'lacks it', () async {
    final phone = _Device(relay);
    await phone.follows.sync();
    relay.follow(_channel, hex('1'), 'followed', 50);
    phone.peers = {_key('1'): (follow: true, at: 50)};
    await phone.follows.check();
    expect(reads(), hasLength(2));
    expect(relay.intents, isEmpty);
    expect(phone.shown, phone.peers);

    // Shown though the read for it fails.
    relay.failAfter(0, http.Response('', 403));
    phone.peers = {_key('1'): (follow: false, at: 60)};
    await phone.follows.check();
    expect(relay.intents, isEmpty);
    expect(phone.shown, phone.peers);

    await phone.follows.sync(force: true);
    expect(reads(), hasLength(4));
    expect(relay.intents, hasLength(1));
    expect(phone.shown, phone.peers);
  });

  test('a read that brings nothing new publishes nothing', () async {
    final phone = _Device(relay);
    relay.follow(_channel, hex('1'), 'followed', 1);
    await phone.follows.sync();
    final published = phone.published;
    relay.follow(_channel, hex('1'), 'followed', 1);
    await phone.follows.sync(force: true);
    expect(phone.published, published);
  });

  test('never sends a choice made here that a newer one replaced, so two '
      'refusals cannot alternate', () async {
    final phone = _Device(relay, {_key('1'): (follow: true, at: 10)})
      ..peers = {_key('1'): (follow: false, at: 20)};
    relay.failAfter(
      1,
      http.Response('{"outcomes":[{"status":"invalid"}]}', 200),
    );
    await phone.follows.sync();
    await pumpEventQueue();
    expect(relay.requests, hasLength(2));
    expect(relay.intents, isEmpty);
    expect(phone.shown, phone.peers);
  });

  test('refusals stay for the session by thread, time, and direction: neither '
      'blocked nor invalid retries on join, and a refused follow does not '
      'suppress a same-second unfollow', () async {
    final phone = _Device(relay, {
      _key('1'): (follow: true, at: 80),
      _key('2'): (follow: true, at: 80),
    });
    relay.failAfter(
      1,
      http.Response(
        '{"outcomes":[{"status":"blocked"},{"status":"invalid"}]}',
        200,
      ),
    );
    await phone.follows.sync();
    expect(relay.requests, hasLength(2));
    phone.follows.joined();
    await pumpEventQueue();
    expect(relay.requests, hasLength(3));
    expect(relay.intents, isEmpty);

    // Same-second unfollow is a different direction, so it is still sent.
    phone.own = {
      _key('1'): (follow: false, at: 80),
      _key('2'): (follow: true, at: 80),
    };
    await phone.follows.check();
    expect(relay.intents, hasLength(1));
    expect(relay.followOf(hex('1'))!['follow'], 'unfollowed');
  });

  test('a page it cannot read fails, rather than skip a change', () {
    Map<String, Object?> page(Object? follow) => {
      'follows': [follow],
      'next': 4,
      'more': false,
      'reset': false,
    };
    final wire = {
      'channel_id': _channel,
      'root_id': hex('1'),
      'follow': 'auto',
      'at': 3,
    };
    expect(
      parseFollowPage(page(wire)).follows.single.follow,
      RelayFollowState.auto,
    );
    for (final bad in [
      {...wire, 'follow': 'later'},
      {...wire, 'at': -1},
      {...wire, 'root_id': 'x'},
      null,
    ]) {
      expect(
        () => parseFollowPage(page(bad)),
        throwsA(isA<ActivityFormatException>()),
      );
    }
  });
}
