import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_flags.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_heal.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nostr/nostr.dart' as nostr;

import 'fake_buzz_v1_relay.dart';
import 'memory_activity_storage.dart';

// A BIP-340 test vector key, not anyone's account.
final _keys = nostr.Keys(
  'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
);
const _relayUrl = 'https://relay.example.org';
const _vectorsPath = 'test/shared/relay/buzz_v1/relay_unread_vectors.json';

/// What the heal reads of NIP-RS, as a test sets it.
class _Source implements HealSource {
  _Source(this.reads, {this.mark = _never});

  final Map<String, int> reads;
  final bool Function(String channelId, String? rootId) mark;
  @override
  bool settled = true;

  static bool _never(String _, String? _) => false;

  /// How many times the hand marks were read: once per scan.
  int scans = 0;

  @override
  Map<String, int> own() => reads;

  @override
  HandMarks marks() {
    scans++;
    return mark;
  }
}

class _Fixed implements math.Random {
  _Fixed(this.value);

  final double value;

  @override
  double nextDouble() => value;

  @override
  bool nextBool() => true;

  @override
  int nextInt(int max) => 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBuzzV1Relay relay;
  late _Disk disk;
  late MemoryActivityFlagStorage steps;
  final vectors =
      jsonDecode(File(_vectorsPath).readAsStringSync()) as Map<String, dynamic>;

  setUp(() {
    debugSimulateProcessRestart();
    disk = _Disk();
    steps = MemoryActivityFlagStorage();
    relay = FakeBuzzV1Relay(pubkey: _keys.public);
  });

  /// Saved as an earlier start left it: the carryover settled, not the heal.
  Future<void> carriedEarlier() async =>
      steps.flags = const ActivityFlags(carried: true);

  /// One start: a store over the saved record, and its heal. Neither the
  /// store's queue nor the relay waits on NIP-RS here, so only the heal's own
  /// guards hold a write back.
  ({ActivityStore store, ActivityHeal heal}) start(
    FakeAsync async,
    HealSource source, {
    double random = 0.5,
  }) {
    final client = BuzzV1Client(
      relayOrigin: Uri.parse(_relayUrl),
      nsec: _keys.nsec,
      pubkey: _keys.public,
      http: RelayHttpQueryClient(client: relay.client),
    );
    final store = ActivityStore(
      read: client.activity,
      write: client.readState,
      storage: _DiskStorage(disk),
      flags: steps,
      random: _Fixed(0),
    );
    final heal = ActivityHeal(
      store: store,
      source: source,
      random: _Fixed(random),
    );
    addTearDown(() {
      heal.dispose();
      store.dispose();
    });
    // The saved record loads before anything else happens.
    async.flushMicrotasks();
    return (store: store, heal: heal);
  }

  /// The binding's triggers: a list read, then the heal.
  void trigger(FakeAsync async, ({ActivityStore store, ActivityHeal heal}) s) {
    unawaited(s.store.sync());
    async.flushMicrotasks();
    unawaited(s.heal.run());
    async.flushMicrotasks();
  }

  void wait(FakeAsync async, Duration time) {
    async.elapse(time);
    async.flushMicrotasks();
  }

  /// Every intent the relay was sent, answered or not.
  List<Object?> sent() => [
    for (final request in relay.requests)
      if (request.method == 'POST')
        ...((jsonDecode(request.body) as Map)['intents'] as List),
  ];

  List<int> posts() => [
    for (final request in relay.requests)
      if (request.method == 'POST')
        ((jsonDecode(request.body) as Map)['intents'] as List).length,
  ];

  /// The relay tags each outcome: `{"status": "applied"}`.
  http.Response answer(
    List<String> outcomes, {
    List<Object?> rows = const [],
  }) => http.Response(
    jsonEncode({
      'outcomes': [
        for (final outcome in outcomes) {'status': outcome},
      ],
      'rows': rows,
    }),
    200,
  );

  Map<String, Object?> markThrough(String channel) => {
    'type': 'mark_through',
    'target': {'channel_id': channel},
    'message_id': hex('e'),
  };

  test('the shared vectors are the file both apps vendor, unchanged', () {
    expect(
      sha256.convert(File(_vectorsPath).readAsBytesSync()).toString(),
      '97c2d5803471af096325ef47881e8048f3ca619e60b699d66ae140afeb19332c',
    );
  });

  for (final vector in vectors['heal'] as List) {
    final name = (vector as Map)['name'];
    test('shared heal vector $name', () async {
      await carriedEarlier();
      relay.put(Map<String, Object?>.from(vector['row'] as Map));
      final override = vector['channel_override'] as Map?;
      final source = _Source(
        Map<String, int>.from(vector['own'] as Map),
        mark: (_, rootId) =>
            vector['local_unread'] != 'none' ||
            // A synced channel unread (never a thread's), judged as NIP-RS
            // judges it against the read position.
            rootId == null &&
                override != null &&
                isOverrideActive(
                  (
                    s: override['set'] as int,
                    c: override['clear'] as int,
                    b: override['baseline'] as int,
                  ),
                  override['frontier'] as int,
                  now: override['set'] as int,
                ),
      );
      fakeAsync((async) {
        final run = start(async, source);
        trigger(async, run);
        wait(async, healJitter);
        expect(sent(), vector['expect']);
        expect(run.store.healed, isTrue);
      });
    });
  }

  test(
    'the shared carry vectors need a carryover mobile does not have',
    () {},
    skip:
        'mobile has no carryover yet: its vectors (${(vectors['carry'] as List).length}) '
        'arrive with that change',
  );

  test('the heal runs once, on a start after the carryover, from a list the '
      'relay answered, once NIP-RS has settled', () async {
    relay
      ..put(channelRow('general', at: 1000, unread: true))
      ..put(channelRow('news', at: 1000, unread: true))
      ..put(channelRow('dm1', at: 1000, unread: true, kind: 'dm'));
    // Own reads cover the two channels; the DM has none (a peer's don't count).
    final reads = {'general': 1005, 'news': 1005};
    fakeAsync((async) {
      // The start whose carryover settles is not the start that heals.
      final first = start(async, _Source(reads));
      trigger(async, first);
      first.store.settleCarryover();
      trigger(async, first);
      wait(async, healJitter * 2);
      expect(first.store.carried, isTrue);
      expect(first.store.carriedBefore, isFalse);
      expect(sent(), isEmpty);
      expect(first.store.healed, isFalse);
    });

    // Next start: the saved copy shows `general` unread, but the relay has
    // since had it read elsewhere, which only a fresh read shows.
    relay.put(channelRow('general', at: 1000));
    debugSimulateProcessRestart();
    final source = _Source(reads);
    fakeAsync((async) {
      final second = start(async, source);
      expect(second.store.state.rows['channel:general']!.unread, isTrue);
      unawaited(second.heal.run());
      wait(async, healJitter * 2);
      expect(sent(), isEmpty, reason: 'only the saved copy');

      source.settled = false;
      trigger(async, second);
      wait(async, healJitter * 2);
      expect(sent(), isEmpty, reason: 'NIP-RS not settled');

      // Settled: the jitter holds the first write back.
      source.settled = true;
      unawaited(second.heal.run());
      wait(async, healJitter ~/ 2 - const Duration(milliseconds: 1));
      expect(sent(), isEmpty);
      wait(async, const Duration(milliseconds: 1));
      expect(sent(), [markThrough('news')]);
      expect(second.store.healed, isTrue);
      expect(steps.flags!.healed, isTrue);
    });

    // Healed once, healed for good: a later start writes nothing.
    fakeAsync((async) {
      final third = start(async, _Source(reads));
      expect(third.store.healed, isTrue);
      trigger(async, third);
      wait(async, healJitter * 2);
      expect(sent(), [markThrough('news')]);
    });
  });

  test('a store built again in the process that carried does not heal until '
      'the next start', () async {
    relay.put(channelRow('general', at: 1000, unread: true));
    fakeAsync((async) {
      final carried = start(async, _Source({'general': 1005}));
      trigger(async, carried);
      carried.store.settleCarryover();
      // A community switched away and back, or a reconnect, builds another.
      final again = start(async, _Source({'general': 1005}));
      expect([again.store.carried, again.store.carriedBefore], [true, false]);
      trigger(async, again);
      wait(async, healJitter * 2);
      expect(sent(), isEmpty);

      debugSimulateProcessRestart();
      final next = start(async, _Source({'general': 1005}));
      expect(next.store.carriedBefore, isTrue);
      // Settling again on a start that already carried changes nothing:
      // another store built in this start still heals.
      next.store.settleCarryover();
      expect(
        start(async, _Source({'general': 1005})).store.carriedBefore,
        isTrue,
      );
      trigger(async, next);
      wait(async, healJitter);
      expect(sent(), [markThrough('general')]);
    });
  });

  test(
    'a source that throws backs the heal off like an unknown outcome',
    () async {
      await carriedEarlier();
      relay.put(channelRow('general', at: 1000, unread: true));
      var failing = true;
      fakeAsync((async) {
        final run = start(
          async,
          _Source(
            {'general': 1005},
            mark: (_, _) {
              if (failing) throw StateError('source failed');
              return false;
            },
          ),
        );
        trigger(async, run);
        wait(async, healJitter ~/ 2);
        expect(sent(), isEmpty);
        expect(run.store.healed, isFalse);

        failing = false;
        wait(async, const Duration(milliseconds: 1500));
        expect(sent(), [markThrough('general')]);
        expect(run.store.healed, isTrue);
      });
    },
  );

  test('an unknown outcome is resent unchanged, and the heal is saved only '
      'once every outcome is known', () async {
    await carriedEarlier();
    relay.put(channelRow('general', at: 1000, unread: true));
    fakeAsync((async) {
      final run = start(async, _Source({'general': 1005}));
      trigger(async, run);
      relay.queued.add(answer(['unknown']));
      wait(async, healJitter);
      wait(async, const Duration(seconds: 1));
      expect(sent(), [markThrough('general'), markThrough('general')]);
      expect(run.store.healed, isTrue);
    });
  });

  test('access changing while a heal mark is out leaves the heal unsaved, '
      'and the next list answer heals at once from the fresh rows', () async {
    await carriedEarlier();
    relay.put(channelRow('general', at: 1000, unread: true));
    fakeAsync((async) {
      final run = start(async, _Source({'general': 1005}));
      trigger(async, run);
      relay.hold = Completer<void>();
      wait(async, healJitter ~/ 2);
      expect(posts(), [1]);

      // Access changes while the mark is out: it completes as unknown, and
      // the heal neither saves nor backs off.
      run.store.clear();
      async.flushMicrotasks();
      expect(run.store.healed, isFalse);
      relay.hold!.complete();
      relay.hold = null;
      trigger(async, run);
      wait(async, const Duration(milliseconds: 100));
      expect(posts(), [1, 1]);
      expect(run.store.healed, isTrue);
    });
  });

  test('an outcome the relay leaves unknown is not resent in place: the heal '
      'backs off, unsaved, and sends it again', () async {
    await carriedEarlier();
    relay.put(channelRow('general', at: 1000, unread: true));
    fakeAsync((async) {
      final run = start(async, _Source({'general': 1005}));
      trigger(async, run);
      relay.queued.add(answer(['unknown']));
      wait(async, healJitter ~/ 2);
      expect(posts(), [1]);
      expect(run.store.healed, isFalse);
      // The heal waits 1.5 s here.
      wait(async, const Duration(milliseconds: 1499));
      expect(posts(), [1]);
      wait(async, const Duration(milliseconds: 1));
      expect(posts(), [1, 1]);
      expect(run.store.healed, isTrue);
    });
  });

  test('a mark the person makes while a heal slice is out goes as soon as the '
      'relay answers the slice, even with an outcome left unknown; the heal '
      'sends that mark again as it was, not one for a newer message', () async {
    await carriedEarlier();
    relay.put(channelRow('general', at: 1000, unread: true));
    fakeAsync((async) {
      final run = start(async, _Source({'general': 2000}));
      trigger(async, run);
      relay.hold = Completer<void>();
      wait(async, healJitter ~/ 2);
      expect(posts(), [1]);

      List<IntentOutcome>? mine;
      run.store
          .send([ReadIntent.markThrough('other', hex('f'))])
          .then((o) => mine = o);
      relay.queued.add(answer(['unknown']));
      relay.hold!.complete();
      relay.hold = null;
      async.flushMicrotasks();
      expect(posts(), [1, 1]);
      expect(mine, [IntentOutcome.applied]);

      // A newer message arrives on the row, read here too.
      relay.put({
        ...channelRow('general', at: 1500, unread: true),
        'preview': {'id': hex('d'), 'pubkey': hex('b'), 'created_at': 1500},
      });
      unawaited(run.store.sync());
      wait(async, const Duration(seconds: 2));
      expect(sent()[2], markThrough('general'));
      // That leaves the newer message unread: the next pass reads it.
      expect(posts(), [1, 1, 1, 1]);
      expect((sent()[3]! as Map)['message_id'], hex('d'));
      expect(run.store.healed, isTrue);
    });
  });

  test('the heal waits for a mark still in flight rather than count its row '
      'read', () async {
    await carriedEarlier();
    relay.put(channelRow('general', at: 1000, unread: true));
    fakeAsync((async) {
      final run = start(async, _Source({'general': 1005}));
      trigger(async, run);
      relay.hold = Completer<void>();
      unawaited(run.store.send([ReadIntent.markThrough('general', hex('e'))]));
      wait(async, healJitter);
      expect(posts(), [1]);
      expect(run.store.healed, isFalse);

      relay.queued.add(
        answer(['applied'], rows: [channelRow('general', at: 1000)]),
      );
      relay.hold!.complete();
      wait(async, const Duration(seconds: 10));
      // Only the hand mark went out; the heal found nothing left to send.
      expect(posts(), [1]);
      expect(run.store.healed, isTrue);
    });
  });

  test('230 rows go out 100 to a request', () async {
    await carriedEarlier();
    for (var i = 0; i < 230; i++) {
      relay.put(channelRow('c$i', at: 1000, unread: true));
    }
    fakeAsync((async) {
      final run = start(
        async,
        _Source({for (var i = 0; i < 230; i++) 'c$i': 1000}),
      );
      trigger(async, run);
      wait(async, healJitter);
      expect(posts(), [100, 100, 30]);
      expect(sent().map((i) => (i as Map)['type']).toSet(), {'mark_through'});
      expect(run.store.healed, isTrue);
    });
  });

  /// One full pass: 450 marks, 100 to a request.
  const passSizes = [100, 100, 100, 100, 50];
  final pass = [for (final size in passSizes) 'POST $size'];

  List<String> methods() => [
    for (final request in relay.requests)
      request.method == 'POST'
          ? 'POST ${((jsonDecode(request.body) as Map)['intents'] as List).length}'
          : 'GET',
  ];

  test(
    'the heal goes a slice at a time: a mark made while one is out goes '
    'before the next, and a row marked unread meanwhile is left out',
    () async {
      await carriedEarlier();
      for (var i = 0; i < 150; i++) {
        relay.put(channelRow('c$i', at: 1000, unread: true));
      }
      final held = <String>{};
      fakeAsync((async) {
        final run = start(
          async,
          _Source({
            for (var i = 0; i < 150; i++) 'c$i': 1000,
          }, mark: (channelId, _) => held.contains(channelId)),
        );
        trigger(async, run);
        relay.hold = Completer<void>();
        wait(async, healJitter);
        expect(posts(), [100]);

        // The person marks c120 unread: in force once the relay answers.
        unawaited(
          run.store
              .send([ReadIntent.markThrough('other', hex('f'))])
              .then((_) => held.add('c120')),
        );
        async.flushMicrotasks();
        relay.hold!.complete();
        relay.hold = null;
        async.flushMicrotasks();
        // No slice is chosen while the person's mark is out.
        expect(posts(), [100, 1]);
        wait(async, const Duration(seconds: 2));
        expect(posts(), [100, 1, 49]);
        expect(
          sent()
              .skip(101)
              .map((i) => ((i as Map)['target'] as Map)['channel_id']),
          isNot(contains('c120')),
        );
        expect(run.store.healed, isTrue);
      });
    },
  );

  test('one since read follows each pass of up to 450 marks, not each '
      'request, and hand marks are read once a scan', () async {
    await carriedEarlier();
    for (var i = 0; i < 1000; i++) {
      relay.put(channelRow('c$i', at: 1000, unread: true));
    }
    final source = _Source({for (var i = 0; i < 1000; i++) 'c$i': 1000});
    fakeAsync((async) {
      final run = start(async, source);
      trigger(async, run);
      final before = relay.requests.length;
      source.scans = 0;
      wait(async, healJitter);
      expect(methods().skip(before), [
        ...pass,
        'GET',
        ...pass,
        'GET',
        'POST 100',
        'GET',
      ]);
      // A scan per request, and one that found nothing left.
      expect(source.scans, 12);
      expect(run.store.healed, isTrue);
    });
  });

  test('a since read held after a pass holds the next pass until it has '
      'read', () async {
    await carriedEarlier();
    for (var i = 0; i < 1000; i++) {
      relay.put(channelRow('c$i', at: 1000, unread: true));
    }
    final source = _Source({for (var i = 0; i < 1000; i++) 'c$i': 1000});
    fakeAsync((async) {
      final run = start(async, source);
      trigger(async, run);
      final before = relay.requests.length;
      // The pass's 5 writes, then its since read fails.
      relay.failAfter(5, http.Response('', 503));
      wait(async, healJitter);
      wait(async, const Duration(minutes: 1));
      expect(methods().skip(before).take(7), [...pass, 'GET', 'GET']);
      expect(posts(), [...passSizes, ...passSizes, 100]);
      expect(run.store.healed, isTrue);
    });
  });

  test('a since read still held when the heal tries again holds the next '
      'pass until it has read', () async {
    await carriedEarlier();
    for (var i = 0; i < 1000; i++) {
      relay.put(channelRow('c$i', at: 1000, unread: true));
    }
    final source = _Source({for (var i = 0; i < 1000; i++) 'c$i': 1000});
    fakeAsync((async) {
      final run = start(async, source);
      trigger(async, run);
      final before = relay.requests.length;
      // The pass's 5 writes, then the relay asks for 10 minutes before its
      // since read: past several of the heal's backoffs.
      relay.failAfter(
        5,
        http.Response('', 429, headers: {'retry-after': '600'}),
      );
      wait(async, healJitter);
      wait(async, const Duration(minutes: 5));
      // Nothing more queued behind the wait.
      expect(run.store.marksPending, isFalse);
      expect(posts(), passSizes);

      wait(async, const Duration(minutes: 15));
      expect(methods().skip(before), [
        ...pass,
        'GET',
        'GET',
        ...pass,
        'GET',
        'POST 100',
        'GET',
      ]);
      expect(run.store.healed, isTrue);
    });
  });

  for (final (name, leave) in [
    (
      'the person marks its row unread by hand',
      (ActivityStore store, Set<String> held) => held.add('general'),
    ),
    (
      'a list read shows its row read',
      (ActivityStore store, Set<String> held) {
        relay.put(channelRow('general', at: 1005, unread: false));
        unawaited(store.sync());
      },
    ),
  ]) {
    test('a mark left unknown is dropped once $name', () async {
      await carriedEarlier();
      relay.put(channelRow('general', at: 1000, unread: true));
      final held = <String>{};
      fakeAsync((async) {
        final run = start(
          async,
          _Source({
            'general': 1005,
          }, mark: (channelId, _) => held.contains(channelId)),
        );
        trigger(async, run);
        relay.queued.add(answer(['unknown']));
        wait(async, healJitter ~/ 2);
        expect(posts(), [1]);
        leave(run.store, held);
        wait(async, const Duration(seconds: 10));
        expect(posts(), [1]);
        expect(run.store.healed, isTrue);
      });
    });
  }

  test('a since read refused after a pass holds the next pass until a read '
      'applies, though the refusal settled what it was to cover', () async {
    await carriedEarlier();
    for (var i = 0; i < 1000; i++) {
      relay.put(channelRow('c$i', at: 1000, unread: true));
    }
    final source = _Source({for (var i = 0; i < 1000; i++) 'c$i': 1000});
    fakeAsync((async) {
      final run = start(async, source);
      trigger(async, run);
      final before = relay.requests.length;
      relay.failAfter(5, http.Response('', 403));
      wait(async, healJitter);
      wait(async, const Duration(minutes: 10));
      // The heal asks again, but the store waits for an access check.
      expect(methods().skip(before), [...pass, 'GET']);
      expect(run.store.awaitingAccess, isTrue);

      // The next trigger reads; the heal goes on after it.
      unawaited(run.store.sync());
      wait(async, const Duration(minutes: 6));
      expect(methods().skip(before), [
        ...pass,
        'GET',
        'GET',
        ...pass,
        'GET',
        'POST 100',
        'GET',
      ]);
      expect(run.store.healed, isTrue);
    });
  });

  test('a heal slice the network fails is still resent in place', () async {
    await carriedEarlier();
    relay.put(channelRow('general', at: 1000, unread: true));
    fakeAsync((async) {
      final run = start(async, _Source({'general': 1005}));
      trigger(async, run);
      relay.queued.add(http.Response('', 503));
      wait(async, healJitter ~/ 2);
      expect(posts(), [1]);
      // The queue's own backoff, well inside the heal's.
      wait(async, const Duration(seconds: 1));
      expect(posts(), [1, 1]);
      expect(run.store.healed, isTrue);
    });
  });

  test('a request that leaves a mark unknown ends the pass; the next pass '
      'sends it again as it was, first', () async {
    await carriedEarlier();
    for (var i = 0; i < 230; i++) {
      relay.put(channelRow('c$i', at: 1000, unread: true));
    }
    fakeAsync((async) {
      final run = start(
        async,
        _Source({for (var i = 0; i < 230; i++) 'c$i': 1000}),
      );
      trigger(async, run);
      relay.queued.add(answer([...List.filled(99, 'applied'), 'unknown']));
      wait(async, healJitter ~/ 2);
      expect(posts(), [100]);
      expect(run.store.healed, isFalse);

      wait(async, const Duration(seconds: 2));
      expect(posts(), [100, 100, 31]);
      expect(sent()[100], markThrough('c99'));
      expect(run.store.healed, isTrue);
    });
  });

  test('a pass with an outcome still unknown sends only that intent again: '
      'a muted row that applied is not resent', () async {
    await carriedEarlier();
    relay
      ..put({...channelRow('quiet', at: 1000), 'state': 'muted'})
      ..put(channelRow('general', at: 1000, unread: true))
      ..put(channelRow('news', at: 1000, unread: true));
    fakeAsync((async) {
      final run = start(
        async,
        _Source({'quiet': 1000, 'general': 1000, 'news': 1000}),
      );
      trigger(async, run);
      relay.queued.add(answer(['applied', 'applied', 'unknown']));
      wait(async, healJitter ~/ 2);
      expect(posts(), [3]);
      expect(run.store.healed, isFalse);
      final last = (sent().last! as Map)['target'];

      // The relay still lists all three: only the unknown one goes again.
      wait(async, const Duration(seconds: 2));
      expect(posts(), [3, 1]);
      expect((sent().last! as Map)['target'], last);
      expect(run.store.healed, isTrue);
    });
  });

  test('the heal backs off from 2 s, doubling to 5 minutes, with jitter', () {
    Duration backoff(int failures, double random) =>
        healBackoff(failures, _Fixed(random));
    expect(backoff(0, 0), const Duration(seconds: 1));
    expect(backoff(0, 1), const Duration(seconds: 2));
    expect(backoff(1, 1), const Duration(seconds: 4));
    expect(backoff(30, 1), const Duration(minutes: 5));
    expect(backoff(30, 0), const Duration(seconds: 150));
  });
}

/// The saved record as the database holds it: every store built on it
/// reads and writes the same copy, as the stores of one process share the
/// file.
class _Disk {
  SavedActivity? saved;
}

class _DiskStorage implements ActivityStorage {
  _DiskStorage(this._disk);

  final _Disk _disk;
  bool _closed = false;

  @override
  Future<SavedActivity?> load() async => _closed ? null : _disk.saved;

  @override
  void save(SavedActivity saved, {ActivityChanges? changes}) {
    if (!_closed) _disk.saved = saved;
  }

  @override
  void clear() {
    if (!_closed) _disk.saved = null;
  }

  @override
  void close() => _closed = true;
}
