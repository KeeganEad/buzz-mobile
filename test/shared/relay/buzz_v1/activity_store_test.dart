import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:math' as math;

import 'package:clock/clock.dart';

import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart'
    show HostedRequestExpired;
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_flags.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_intent_queue.dart'
    show ActivityWrite;
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBuzzV1Relay relay;
  late MemoryActivityStorage storage;
  late MemoryActivityFlagStorage flags;

  setUp(() {
    debugSimulateProcessRestart();
    storage = MemoryActivityStorage();
    flags = MemoryActivityFlagStorage();
    relay = FakeBuzzV1Relay(pubkey: _keys.public);
  });

  BuzzV1Client client() => BuzzV1Client(
    relayOrigin: Uri.parse(_relayUrl),
    nsec: _keys.nsec,
    pubkey: _keys.public,
    http: RelayHttpQueryClient(client: relay.client),
  );

  ActivityStore open({
    math.Random? random,
    List<ValueListenable<bool>> gates = const [],
    VoidCallback? onRefused,
    ActivityRead? read,
    ActivityWrite? write,
  }) {
    final store = ActivityStore(
      read: read ?? client().activity,
      write: write ?? client().readState,
      storage: storage,
      flags: flags,
      gates: gates,
      onRefused: onRefused,
      random: random,
      awaitCarryover: false,
    );
    addTearDown(store.dispose);
    return store;
  }

  test(
    'a first start fills the list, a restart reads only what changed',
    () async {
      relay
        ..pageSize = 2
        ..put(channelRow('general', at: 30, unread: true))
        ..put(channelRow('random', at: 20))
        ..put(channelRow('dm1', at: 10, kind: 'dm', unread: true))
        ..put(threadRow(hex('a'), 'general', at: 5, unread: true));

      final first = open();
      // A load still pending never shows as an empty list.
      expect(first.state.status, ActivityStatus.loading);
      await first.loaded;
      expect(first.state.status, ActivityStatus.empty);
      await first.sync();

      expect(first.state.status, ActivityStatus.ready);
      expect(first.state.rows.keys, {
        'channel:general',
        'channel:random',
        'dm:dm1',
        'thread:${hex('a')}',
      });
      expect(first.state.totals!.channel, 1);
      expect(relay.requests.map((r) => r.url.query), [
        'limit=500',
        'limit=500&before=2',
      ]);
      expect(storage.saved!.marker, relay.marker);
      expect(storage.saved!.rows, hasLength(4));
      first.dispose();
      storage.closed = false;

      final markerAtClose = relay.marker;
      relay
        ..put(channelRow('random', at: 40, unread: true))
        ..remove('channel', 'general');
      final second = open();
      // The saved list loads off the UI isolate, then shows before any
      // request.
      expect(second.state.status, ActivityStatus.loading);
      await second.loaded;
      expect(second.state.status, ActivityStatus.ready);
      expect(second.state.rows, hasLength(4));
      relay.requests.clear();
      await second.sync();

      expect(relay.requests.single.url.queryParameters, {
        'since': markerAtClose,
      });
      expect(second.state.rows.keys, {'channel:random', 'dm:dm1'});
      expect(second.state.rows['channel:random']!.unread, isTrue);
      expect(second.state.totals!.channel, 1);
    },
  );

  test(
    'reset re-reads page one and drops rows the relay no longer lists',
    () async {
      relay.put(channelRow('general', at: 1));
      final store = open();
      await store.sync();
      final old = relay.marker;
      relay
        ..expired.add(old)
        ..remove('channel', 'general')
        ..put(channelRow('random', at: 2));
      relay.requests.clear();

      await store.sync();

      expect(relay.requests.map((r) => r.url.query), [
        'since=$old',
        'limit=500',
      ]);
      expect(store.state.rows.keys, {'channel:random'});
      expect(store.state.status, ActivityStatus.ready);
    },
  );

  test('a refusal or malformed page keeps the last good rows, stale, and '
      'waits for the next trigger', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1));
      var refused = 0;
      final store = open(onRefused: () => refused++);
      store.sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.ready);

      relay.queued.add(http.Response('{"rows":[{"kind":"channel"}]}', 200));
      store.sync();
      async.flushMicrotasks();
      expect(refused, 0);
      expect(store.state.status, ActivityStatus.stale);
      expect(store.state.rows.keys, {'channel:general'});

      // No timer reads again by itself, and nothing holds back the next
      // trigger: it reads at once.
      relay.requests.clear();
      async.elapse(const Duration(minutes: 10));
      expect(relay.requests, isEmpty);
      expect(store.retryAt, isNull);
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(1));
      expect(store.state.status, ActivityStatus.ready);

      // A refusal (here a relay that turned /buzz/v1 off) is the same: the
      // very next trigger reads.
      relay.queued.add(http.Response('', 404));
      store.sync();
      async.flushMicrotasks();
      expect(refused, 1);
      expect(store.state.status, ActivityStatus.stale);
      expect(store.retryAt, isNull);
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(3));
      expect(store.state.status, ActivityStatus.ready);

      // So is one that names a wait: access that came back reads at once.
      relay.queued.add(http.Response('', 403, headers: {'retry-after': '600'}));
      store.sync();
      async.flushMicrotasks();
      expect(refused, 2);
      expect(store.retryAt, isNull);
      async.elapse(const Duration(minutes: 20));
      expect(relay.requests, hasLength(4));
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(5));
      expect(store.state.status, ActivityStatus.ready);
    });
  });

  test('a removed conversation takes its threads, held row or not, and a row '
      'the same page lists stays', () async {
    relay
      ..put(channelRow('general', at: 1))
      ..put(threadRow(hex('a'), 'general', at: 2))
      ..put(threadRow(hex('d'), 'gone', at: 3))
      ..put(channelRow('rejoined', at: 4))
      ..put(threadRow(hex('f'), 'rejoined', at: 5));
    final store = open();
    await store.sync();
    relay.queued.add(
      http.Response(
        jsonEncode({
          'rows': [
            channelRow('rejoined', at: 6),
            // A thread of a conversation this page also removes goes too;
            // one of a conversation it lists again stays.
            threadRow(hex('e'), 'gone', at: 7),
            threadRow(hex('9'), 'rejoined', at: 8),
          ],
          'removed': [
            // Its own row was never on this list, only a thread of it.
            {'kind': 'channel', 'id': 'gone'},
            {'kind': 'channel', 'id': 'rejoined'},
          ],
          'totals': null,
          'marker': '99.0',
        }),
        200,
      ),
    );

    await store.sync();

    expect(store.state.rows.keys, {
      'channel:general',
      'thread:${hex('a')}',
      'channel:rejoined',
      'thread:${hex('9')}',
    });
  });

  test('a since page that removes many conversations from a long list costs '
      'a pass over the rows, not one per conversation', () async {
    for (var i = 0; i < maxActivitySavedRows; i++) {
      relay.put(
        threadRow(i.toRadixString(16).padLeft(64, '0'), 'c${i % 100}', at: i),
      );
    }
    final store = open();
    await store.sync();
    expect(store.state.rows, hasLength(maxActivitySavedRows));
    relay.queued.add(
      http.Response(
        jsonEncode({
          'rows': [],
          'removed': [
            for (var i = 0; i < 5000; i++) {'kind': 'channel', 'id': 'x$i'},
            {'kind': 'channel', 'id': 'c0'},
          ],
          'marker': '99.0',
        }),
        200,
      ),
    );
    final clock = Stopwatch()..start();
    await store.sync();
    clock.stop();
    expect(store.state.rows, hasLength(maxActivitySavedRows - 100));
    // One per conversation was about 150 million row checks, seconds here.
    expect(clock.elapsed, lessThan(const Duration(milliseconds: 500)));
  });

  test('429 waits out Retry-After when it is longer than the backoff', () {
    fakeAsync((async) {
      relay
        ..put(channelRow('general', at: 1))
        ..queued.add(
          http.Response(
            '{"error":{"code":"rate_limited","request_id":"r1"}}',
            429,
            headers: {'retry-after': '30'},
          ),
        );
      final store = open();
      store.sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.empty);

      async.elapse(const Duration(seconds: 29));
      expect(relay.requests, hasLength(1));
      async.elapse(const Duration(seconds: 1));
      expect(relay.requests, hasLength(2));
      expect(store.state.status, ActivityStatus.ready);
    });
  });

  test('a 408 timeout retries by itself', () {
    fakeAsync((async) {
      relay
        ..put(channelRow('general', at: 1))
        ..queued.add(http.Response('', 408, headers: {'retry-after': '30'}));
      final store = open();
      store.sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.empty);

      async.elapse(const Duration(seconds: 30));
      expect(relay.requests, hasLength(2));
      expect(store.state.status, ActivityStatus.ready);
    });
  });

  test('backoff doubles per failure, with jitter, up to five minutes', () {
    fakeAsync((async) {
      final store = open(random: _TopRandom());
      final waits = <int>[];
      relay.queued.add(http.Response('', 503));
      store.sync();
      for (var i = 0; i < 11; i++) {
        async.flushMicrotasks();
        final wait = store.retryAt!.difference(clock.now());
        waits.add((wait.inMilliseconds / 1000).round());
        // Nothing goes early by itself.
        async.elapse(wait - const Duration(milliseconds: 1));
        expect(relay.requests, hasLength(i + 1));
        relay.queued.add(http.Response('', 503));
        async.elapse(const Duration(milliseconds: 1));
      }
      expect(waits, [1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300]);

      // A refusal ends the run of failures: the next one starts over.
      relay.queued.add(http.Response('', 403));
      async.elapse(store.retryAt!.difference(clock.now()));
      expect(store.retryAt, isNull);
      relay.queued.add(http.Response('', 503));
      store.sync();
      async.flushMicrotasks();
      expect(
        store.retryAt!.difference(clock.now()),
        const Duration(seconds: 1),
      );
    });
  });

  test('syncs asked before the read goes out share it; one asked while it '
      'runs gets one more', () async {
    relay.put(channelRow('general', at: 1));
    final gate = Completer<void>();
    final queries = <String>[];
    final store = ActivityStore(
      awaitCarryover: false,
      read: ({since, before}) async {
        queries.add(since == null ? 'page' : 'since');
        await gate.future;
        return client().activity(since: since, before: before);
      },
      write: client().readState,
      storage: storage,
      flags: flags,
    );
    addTearDown(store.dispose);
    final a = store.sync();
    final b = store.sync();
    await pumpEventQueue();
    expect(queries, ['page']);
    final c = store.sync();
    final d = store.sync();
    gate.complete();
    await Future.wait([a, b, c, d]);
    expect(queries, ['page', 'since']);

    // A listener that syncs on the first notification joins the read.
    final fresh = FakeBuzzV1Relay(pubkey: _keys.public)
      ..put(channelRow('general', at: 1));
    final freshClient = BuzzV1Client(
      relayOrigin: Uri.parse(_relayUrl),
      nsec: _keys.nsec,
      pubkey: _keys.public,
      http: RelayHttpQueryClient(client: fresh.client),
    );
    final cold = ActivityStore(
      awaitCarryover: false,
      read: freshClient.activity,
      write: freshClient.readState,
      storage: MemoryActivityStorage(),
      flags: flags,
    );
    addTearDown(cold.dispose);
    cold.addListener(() => unawaited(cold.sync()));
    await cold.sync();
    await pumpEventQueue();
    expect(fresh.requests.map((r) => r.url.query).first, 'limit=500');
    expect(
      fresh.requests.where((r) => r.url.query == 'limit=500'),
      hasLength(1),
    );
  });

  test(
    'a since read that finds nothing new leaves the state as it was',
    () async {
      relay.put(channelRow('general', at: 1));
      final store = open();
      await store.sync();
      final settled = store.state;
      var notified = 0;
      store.addListener(() => notified++);

      await store.sync();
      expect(notified, 0);
      expect(store.state, same(settled));

      relay.put(channelRow('random', at: 2));
      await store.sync();
      expect(notified, 1);
      expect(store.state.rows.keys, {'channel:general', 'channel:random'});
    },
  );

  test('a since read that repeats unchanged rows is not a change', () async {
    relay.repeatVersions = 100;
    relay.put(channelRow('general', at: 1));
    final store = open();
    await store.sync();
    final settled = store.state;
    final saves = storage.saves;
    var notified = 0;
    store.addListener(() => notified++);

    await store.sync();
    expect(relay.requests.last.url.query, startsWith('since='));
    expect(notified, 0);
    expect(store.state, same(settled));
    expect(storage.saves, saves);

    relay.put(channelRow('general', at: 2));
    await store.sync();
    expect(notified, 1);
    expect(store.state.rows['channel:general']!.at, 2);
  });
  test('a marker that moved with nothing new is saved once a run, then '
      'daily', () {
    fakeAsync((async) {
      String? savedMarker() => storage.saved?.marker;
      void queueEmpty(String marker) => relay.queued.add(
        http.Response(
          jsonEncode({'rows': [], 'removed': [], 'marker': marker}),
          200,
        ),
      );

      relay.put(channelRow('general', at: 1));
      open()
        ..sync()
        ..dispose();
      async.flushMicrotasks();
      storage.closed = false;

      // A restart: the first read of the run saves its marker.
      final store = open();
      queueEmpty('50.0');
      store.sync();
      async.flushMicrotasks();
      expect(savedMarker(), '50.0');

      queueEmpty('51.0');
      store.sync();
      async.flushMicrotasks();
      expect(savedMarker(), '50.0');

      async.elapse(const Duration(days: 1));
      queueEmpty('52.0');
      store.sync();
      async.flushMicrotasks();
      expect(savedMarker(), '52.0');
    });
  });

  test('a clock set back still saves a moved marker', () async {
    var now = DateTime.utc(2026, 12, 10);
    await withClock(Clock(() => now), () async {
      relay.put(channelRow('general', at: 1));
      final store = open();
      await store.sync();

      now = DateTime.utc(2026, 11, 1);
      relay.queued.add(
        http.Response(
          jsonEncode({'rows': [], 'removed': [], 'marker': '60.0'}),
          200,
        ),
      );
      await store.sync();

      expect(storage.saved!.marker, '60.0');
    });
  });

  test(
    'clear forgets the saved list, and a read in flight is dropped',
    () async {
      relay.put(channelRow('general', at: 1));
      late ActivityStore store;
      var clearOnRead = false;
      store = ActivityStore(
        awaitCarryover: false,
        read: ({since, before}) async {
          final page = await client().activity(since: since, before: before);
          if (clearOnRead) {
            clearOnRead = false;
            store.clear();
          }
          return page;
        },
        write: client().readState,
        storage: storage,
        flags: flags,
      );
      addTearDown(store.dispose);
      await store.sync();
      expect(storage.saved, isNotNull);

      clearOnRead = true;
      await store.sync();
      expect(store.state.rows, isEmpty);
      expect(store.state.status, ActivityStatus.empty);
      expect(storage.saved, isNull);

      // A page-one fill cleared midway stops paging.
      relay
        ..pageSize = 1
        ..put(channelRow('random', at: 2))
        ..put(channelRow('dm1', at: 3, kind: 'dm'))
        ..requests.clear();
      clearOnRead = true;
      await store.sync();
      expect(relay.requests, hasLength(1));
      expect(store.state.rows, isEmpty);
    },
  );

  test('a sync asked while the saved list loads, then cleared, reads '
      'nothing', () async {
    relay.put(channelRow('general', at: 1));
    final store = open();
    final reading = store.sync();
    store.clear();
    await reading;
    expect(relay.requests, isEmpty);
    expect(store.state.rows, isEmpty);
  });

  test('the one-time flags are kept apart from the list: an access change, a '
      'close and a lost list leave them', () async {
    storage = MemoryActivityStorage(SavedActivity(rows: [], marker: '1.0'));
    final older = open();
    await older.loaded;
    expect(
      [
        older.flagsKnown,
        older.carriedBefore,
        older.mutesMoved,
        older.carried,
        older.healed,
      ],
      [true, false, false, false, false],
    );

    relay.put(channelRow('general', at: 1));
    await older.sync();
    older.settleMutes();
    expect(flags.flags, const ActivityFlags(mutesMoved: true));
    older.settleCarryover();
    older.settleHeal();
    // Settled in this start: only the next start sees the carryover as done.
    expect(
      [older.carriedBefore, older.carried, older.healed],
      [false, true, true],
    );
    expect(flags.flags, _allFlags);

    // As when the relay goes dark: cleared and closed in one turn.
    older
      ..clear()
      ..dispose();
    await pumpEventQueue();
    expect(storage.saved, isNull);
    expect(flags.flags, _allFlags);

    // The caches directory lost the list; the flags stay.
    debugSimulateProcessRestart();
    storage = MemoryActivityStorage();
    final restarted = open();
    await restarted.loaded;
    expect(restarted.state.status, ActivityStatus.empty);
    expect(
      [restarted.mutesMoved, restarted.carriedBefore, restarted.healed],
      [true, true, true],
    );
  });

  test('the flags are known and saved before the saved list loads, whatever '
      'it holds', () async {
    debugSimulateProcessRestart();
    flags = MemoryActivityFlagStorage(const ActivityFlags(carried: true));
    storage = _SlowLoadStorage(null);
    final store = open();
    expect([store.carriedBefore, store.healed], [true, false]);
    store.settleHeal();
    expect(flags.flags, const ActivityFlags(carried: true, healed: true));
    (storage as _SlowLoadStorage).release();
    await store.loaded;
    expect(storage.saves, 0);
    expect(flags.flags, const ActivityFlags(carried: true, healed: true));
  });

  test('flags that can\'t be read are unknown, not a first start, and never '
      'saved over', () async {
    flags = MemoryActivityFlagStorage(null);
    final store = open();
    await store.loaded;
    expect(
      [store.flagsKnown, store.carriedBefore, store.carried, store.healed],
      [false, false, false, false],
    );
    // Never written over: what is saved may say the heal has run.
    store
      ..settleCarryover()
      ..settleHeal();
    expect(flags.saves, 0);
  });

  test('a trigger reads through a network or relay failure, never a wait the '
      'relay asked for', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1));
      final store = open();

      // A 5xx, then a dropped connection: the next trigger reads at once.
      relay.queued.add(http.Response('', 503));
      store.sync();
      async.flushMicrotasks();
      expect(store.retryAt, isNotNull);
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(2));
      expect(store.state.status, ActivityStatus.ready);

      relay.thrown.add(const SocketException('connection reset'));
      store.sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.stale);
      expect(store.retryAt, isNotNull);
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(4));
      expect(store.state.status, ActivityStatus.ready);
      // The read that got through ended the backoff: no timer reads again.
      async.elapse(const Duration(minutes: 10));
      expect(relay.requests, hasLength(4));

      // A 429 names a wait, and 503 with Retry-After does too.
      for (final status in [429, 503]) {
        final before = relay.requests.length;
        relay.queued.add(
          http.Response('', status, headers: {'retry-after': '30'}),
        );
        store.sync();
        async.flushMicrotasks();
        store.sync();
        async.flushMicrotasks();
        expect(relay.requests, hasLength(before + 1));
        async.elapse(const Duration(seconds: 29));
        expect(relay.requests, hasLength(before + 1));
        async.elapse(const Duration(seconds: 1));
        expect(relay.requests, hasLength(before + 2));
      }
    });
  });

  test('a list as long as the fill cap stops there, and an enormous '
      'Retry-After is clamped to an hour', () {
    fakeAsync((async) {
      relay.pageSize = 1;
      for (var i = 0; i < activityFillPages + 5; i++) {
        relay.put(channelRow('c$i', at: i));
      }
      final store = open();
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(activityFillPages));
      expect(store.state.rows, hasLength(activityFillPages));
      expect(store.state.status, ActivityStatus.ready);

      relay.queued.add(
        http.Response('', 429, headers: {'retry-after': '86400'}),
      );
      store.sync();
      async.flushMicrotasks();
      expect(store.retryAt!.difference(clock.now()), const Duration(hours: 1));
    });
  });

  test(
    'a read that lands after dispose writes and schedules nothing',
    () async {
      for (final status in [200, 503]) {
        storage = MemoryActivityStorage();
        relay = FakeBuzzV1Relay(pubkey: _keys.public)
          ..put(channelRow('general', at: 1, unread: true))
          ..hold = Completer<void>();
        if (status != 200) relay.queued.add(http.Response('', status));
        final store = open();
        final reading = store.sync();
        await pumpEventQueue();
        expect(relay.requests, hasLength(1));

        store.dispose();
        relay.hold!.complete();
        await reading;

        expect(storage.saved, isNull, reason: '$status');
        expect(store.retryAt, isNull, reason: '$status');
        expect(store.state.rows, isEmpty, reason: '$status');
      }
    },
  );

  group('read-state marks', () {
    ReadIntent mark(int n) => ReadIntent.markThrough('general', hex('$n'));

    /// The message ids each POST carried, in the order the relay got them.
    List<List<String>> posts() => [
      for (final request in relay.requests)
        if (request.method == 'POST')
          [
            for (final intent in (jsonDecode(request.body) as Map)['intents'])
              (intent as Map)['message_id'] as String,
          ],
    ];

    // Outcomes in the relay's tagged shape; a status the client doesn't know,
    // such as 'unknown', reads as unknown.
    http.Response answer(
      List<String> outcomes, {
      List<Object?> rows = const [],
    }) => http.Response(
      jsonEncode({
        'outcomes': [
          for (final status in outcomes) {'status': status},
        ],
        'rows': rows,
      }),
      200,
    );

    test('wait for a list read and every gate, then go one request at a time, '
        'in order', () async {
      relay.put(channelRow('general', at: 1, unread: true));
      final nipRs = ValueNotifier(false);
      addTearDown(nipRs.dispose);

      // NIP-RS settled but no list read has answered this start: held.
      final restarted = open(gates: [ValueNotifier(true)]);
      final held = restarted.send([mark(9)]);
      await pumpEventQueue();
      expect(posts(), isEmpty);
      expect(restarted.marksPending, isTrue);
      restarted.dispose();
      expect(await held, [IntentOutcome.unknown]);

      // A list read has answered, NIP-RS has not: held, in order.
      final store = open(gates: [nipRs]);
      final first = store.send([mark(1)]);
      final second = store.send([
        mark(2),
        ReadIntent.markRead('general', hex('3')),
      ]);
      await store.sync();
      await pumpEventQueue();
      expect(posts(), isEmpty);
      expect(store.marksPending, isTrue);

      // Open: the first job's request is in flight, and nothing else is.
      relay.hold = Completer<void>();
      nipRs.value = true;
      await pumpEventQueue();
      expect(posts(), [
        [hex('1')],
      ]);
      relay.hold!.complete();

      expect(await first, [IntentOutcome.applied]);
      expect(await second, [IntentOutcome.applied, IntentOutcome.applied]);
      expect(posts(), [
        [hex('1')],
        [hex('2'), hex('3')],
      ]);
      expect(store.marksPending, isFalse);
    });

    test('go out at most 100 to a request', () async {
      relay.put(channelRow('general', at: 1));
      final store = open();
      await store.sync();

      final outcomes = await store.send([
        for (var i = 0; i < 250; i++)
          ReadIntent.markRead('general', hex('a'), rootId: hex('${i % 10}')),
      ]);

      expect(outcomes, hasLength(250));
      expect(outcomes, everyElement(IntentOutcome.applied));
      expect([for (final post in posts()) post.length], [100, 100, 50]);
    });

    test('an unknown outcome is sent again, alone and unchanged, before any '
        'later mark; the rest are final', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();
        var notified = 0;
        store.addListener(() => notified++);
        final read = channelRow('general', at: 1);

        List<IntentOutcome>? first, later, finals;
        relay.queued.add(answer(['applied', 'unknown'], rows: [read]));
        store.send([mark(1), mark(2)]).then((o) => first = o);
        store.send([mark(3)]).then((o) => later = o);
        async.flushMicrotasks();
        expect(posts(), [
          [hex('1'), hex('2')],
        ]);
        // The relay's row for the applied target replaced the held one.
        expect(store.state.rows['channel:general']!.unread, isFalse);
        expect(notified, 1);
        expect(store.marksPending, isTrue);

        // The resend waits out the backoff, then a Retry-After.
        relay.queued.add(
          http.Response('', 429, headers: {'retry-after': '30'}),
        );
        async.elapse(const Duration(seconds: 1));
        expect(posts(), hasLength(2));
        async.elapse(const Duration(seconds: 29, milliseconds: 999));
        expect(posts(), hasLength(2));
        async.elapse(const Duration(milliseconds: 1));
        expect(posts(), [
          [hex('1'), hex('2')],
          [hex('2')],
          [hex('2')],
          [hex('3')],
        ]);
        expect(first, [IntentOutcome.applied, IntentOutcome.applied]);
        expect(later, [IntentOutcome.applied]);
        expect(store.marksPending, isFalse);

        // Applied, blocked and invalid are final, and an echo of a row
        // already held changes nothing.
        relay.queued.add(
          answer(['blocked', 'invalid', 'applied'], rows: [read]),
        );
        store.send([mark(4), mark(5), mark(6)]).then((o) => finals = o);
        async.elapse(const Duration(minutes: 1));
        expect(finals, [
          IntentOutcome.blocked,
          IntentOutcome.invalid,
          IntentOutcome.applied,
        ]);
        expect(posts().skip(4), [
          [hex('4'), hex('5'), hex('6')],
        ]);
        expect(notified, 1);

        // A later mark that doesn't commute with an unknown one in its
        // scope waits until that one is known; one in another scope goes
        // with it. The resent unread lands before the read, never after.
        List<IntentOutcome>? crossed;
        relay.queued.add(answer(['unknown', 'applied']));
        store
            .send([
              ReadIntent.markUnread('general', messageId: hex('7')),
              ReadIntent.markThrough('random', hex('8')),
              mark(9),
            ])
            .then((o) => crossed = o);
        async.elapse(const Duration(minutes: 1));
        expect(crossed, everyElement(IntentOutcome.applied));
        expect(posts().skip(5), [
          [hex('7'), hex('8')],
          [hex('7')],
          [hex('9')],
        ]);

        // A conversation-wide intent shares a scope with its threads; two
        // threads share none, and reads in one scope go together.
        List<String> sentSince(int from) => [
          for (final request in relay.requests.skip(from))
            if (request.method == 'POST')
              [
                for (final intent
                    in (jsonDecode(request.body) as Map)['intents'] as List)
                  '${(intent as Map)['type']} '
                      '${intent['message_id'] ?? intent['state']}',
              ].join(', '),
        ];
        final before = relay.requests.length;
        List<IntentOutcome>? scoped;
        relay.queued.add(answer(['unknown', 'applied', 'applied', 'applied']));
        store
            .send([
              ReadIntent.setState('general', muted: true),
              ReadIntent.markRead('general', hex('10'), rootId: hex('a')),
              ReadIntent.markUnread(
                'random',
                rootId: hex('b'),
                messageId: hex('11'),
              ),
              ReadIntent.markThrough('random', hex('12'), rootId: hex('c')),
              ReadIntent.markThrough('random', hex('13'), rootId: hex('c')),
            ])
            .then((o) => scoped = o);
        async.elapse(const Duration(minutes: 1));
        expect(scoped, everyElement(IntentOutcome.applied));
        expect(sentSince(before), [
          'set_state muted, mark_unread ${hex('11')}, '
              'mark_through ${hex('12')}, mark_through ${hex('13')}',
          'set_state muted',
          'mark_read ${hex('10')}',
        ]);
      });
    });

    test('a dropped connection is retried for as long as it takes; an '
        'answer that never names a mark is given up on, and the next goes', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();

        List<IntentOutcome>? dropped, stuck, after;
        relay.thrown.addAll(
          List.filled(5, const SocketException('connection reset')),
        );
        store.send([mark(1)]).then((o) => dropped = o);
        async.elapse(const Duration(minutes: 1));
        expect(dropped, [IntentOutcome.applied]);
        expect(posts(), hasLength(6));

        for (var i = 0; i < 4; i++) {
          relay.queued.add(answer(['unknown']));
        }
        store.send([mark(2)]).then((o) => stuck = o);
        store.send([mark(3)]).then((o) => after = o);
        async.elapse(const Duration(minutes: 1));
        expect(stuck, [IntentOutcome.unknown]);
        expect(after, [IntentOutcome.applied]);
        expect(posts().skip(6), [
          [hex('2')],
          [hex('2')],
          [hex('2')],
          [hex('2')],
          [hex('3')],
        ]);
        expect(store.marksPending, isFalse);
      });
    });

    test('a gate that closes mid-job holds the rest, and the job resumes '
        'where it stopped', () async {
      relay.put(channelRow('general', at: 1));
      final gate = ValueNotifier(true);
      addTearDown(gate.dispose);
      final store = open(gates: [gate]);
      await store.sync();

      relay.hold = Completer<void>();
      final sent = store.send([
        for (var i = 0; i < 150; i++) ReadIntent.markRead('general', hex('a')),
      ]);
      await pumpEventQueue();
      expect(posts(), hasLength(1));
      gate.value = false;
      relay.hold!.complete();
      await pumpEventQueue();
      expect([for (final post in posts()) post.length], [100]);
      expect(store.marksPending, isTrue);

      gate.value = true;
      expect(await sent, everyElement(IntentOutcome.applied));
      expect([for (final post in posts()) post.length], [100, 50]);
    });

    test('a resend waits for a gate that closed meanwhile', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final gate = ValueNotifier(true);
        final store = open(gates: [gate], random: _TopRandom());
        store.sync();
        async.flushMicrotasks();

        List<IntentOutcome>? outcomes;
        relay.queued.add(answer(['unknown']));
        store.send([mark(1)]).then((o) => outcomes = o);
        async.flushMicrotasks();
        gate.value = false;
        async.elapse(const Duration(minutes: 1));
        expect(posts(), hasLength(1));
        expect(outcomes, isNull);

        gate.value = true;
        async.flushMicrotasks();
        expect(outcomes, [IntentOutcome.applied]);
        expect(posts(), [
          [hex('1')],
          [hex('1')],
        ]);
        gate.dispose();
      });
    });

    test('a trigger cuts short a write backoff of ours, never one the relay '
        'asked for', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();

        for (final (status, headers, woken) in [
          (503, <String, String>{}, true),
          (429, {'retry-after': '30'}, false),
        ]) {
          final before = posts().length;
          relay.queued.add(http.Response('', status, headers: headers));
          store.send([mark(1)]);
          async.flushMicrotasks();
          expect(posts(), hasLength(before + 1), reason: '$status');
          store.sync();
          async.flushMicrotasks();
          expect(posts(), hasLength(before + (woken ? 2 : 1)));
          async.elapse(const Duration(seconds: 30));
          expect(posts(), hasLength(before + 2), reason: '$status');
        }
      });
    });

    test('a refused write asks the store and pauses until the next trigger, '
        'without giving up', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        var refused = 0;
        final store = open(onRefused: () => refused++);
        store.sync();
        async.flushMicrotasks();

        List<IntentOutcome>? outcomes;
        relay.queued.add(http.Response('', 403));
        store.send([mark(1)]).then((o) => outcomes = o);
        async.elapse(const Duration(minutes: 10));
        expect(refused, 1);
        expect(posts(), hasLength(1));
        expect(outcomes, isNull);
        expect(store.marksPending, isTrue);

        // A mark asked for meanwhile waits too.
        List<IntentOutcome>? later;
        store.send([mark(2)]).then((o) => later = o);
        async.flushMicrotasks();
        expect(posts(), hasLength(1));

        store.sync();
        async.flushMicrotasks();
        expect(outcomes, [IntentOutcome.applied]);
        expect(later, [IntentOutcome.applied]);
        expect(posts(), [
          [hex('1')],
          [hex('1')],
          [hex('2')],
        ]);
        expect(refused, 1);
      });
    });

    test('a refusal settles only what the refused read covered: a write '
        'applied while it was out reads once discovery confirms access, and '
        'not before', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final activity = client().activity;
        Completer<void>? refuse;
        var refused = 0;
        final store = open(
          onRefused: () => refused++,
          read: ({since, before}) async {
            if (refuse case final gate?) {
              refuse = null;
              await gate.future;
              throw const BuzzV1Exception(403, code: 'forbidden');
            }
            return activity(since: since, before: before);
          },
        );
        store.sync();
        async.flushMicrotasks();
        List<String> reads() => [
          for (final r in relay.requests)
            if (r.method == 'GET') r.url.query,
        ];
        final before = reads().length;
        final marker = relay.marker;

        // A read goes out; a write applies meanwhile; then the read is
        // refused.
        final gate = refuse = Completer<void>();
        store.sync();
        async.flushMicrotasks();
        List<IntentOutcome>? outcomes;
        store.send([mark(1)]).then((o) => outcomes = o);
        async.flushMicrotasks();
        expect(outcomes, [IntentOutcome.applied]);
        gate.complete();
        async.flushMicrotasks();
        expect(refused, 1);

        // Nothing asks the relay again before discovery answers.
        async.elapse(const Duration(minutes: 10));
        expect(reads().skip(before), isEmpty);

        store.accessConfirmed();
        async.flushMicrotasks();
        expect(reads().skip(before), ['since=$marker']);
        store.accessConfirmed();
        async.flushMicrotasks();
        expect(reads().skip(before), hasLength(1));

        // An access change forgets the wait for discovery with the list.
        refuse = Completer<void>()..complete();
        store.sync();
        async.flushMicrotasks();
        expect(store.awaitingAccess, isTrue);
        store.clear();
        expect(store.awaitingAccess, isFalse);
      });
    });

    test('access confirmed without a pump reads nothing, even past a retry '
        'that was armed, until a write applies', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final activity = client().activity;
        Object? failure;
        Completer<void>? refuse;
        final store = open(
          random: _TopRandom(),
          read: ({since, before}) async {
            if (failure case final error?) {
              failure = null;
              throw error;
            }
            if (refuse case final gate?) {
              refuse = null;
              await gate.future;
              throw const BuzzV1Exception(403, code: 'forbidden');
            }
            return activity(since: since, before: before);
          },
        );
        store.sync();
        async.flushMicrotasks();
        int gets() => relay.requests.where((r) => r.method == 'GET').length;

        // A read fails and arms its retry.
        failure = const SocketException('offline');
        store.sync();
        async.flushMicrotasks();
        expect(store.retryAt, isNotNull);

        // A trigger reads at once; a write applies while it is out; then the
        // read is refused, so the write's follow-up is still owed.
        final gate = refuse = Completer<void>();
        store.sync();
        async.flushMicrotasks();
        List<IntentOutcome>? first;
        store.send([mark(1)]).then((o) => first = o);
        async.flushMicrotasks();
        expect(first, [IntentOutcome.applied]);
        gate.complete();
        async.flushMicrotasks();
        expect(store.awaitingAccess, isTrue);
        final before = gets();

        // Confirmed during a resume, as the provider does.
        store
          ..pause()
          ..unpause()
          ..accessConfirmed(pump: false);
        expect(store.awaitingAccess, isFalse);
        async.elapse(const Duration(minutes: 10));
        expect(gets(), before);

        // A write that applies now reads the follow-up.
        List<IntentOutcome>? second;
        store.send([mark(2)]).then((o) => second = o);
        async.flushMicrotasks();
        expect(second, [IntentOutcome.applied]);
        expect(gets(), before + 1);
      });
    });

    test('a malformed page with a write applied while it was out reads once '
        'more; a second with nothing newer owed stops', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final activity = client().activity;
        Completer<void>? slow;
        var malformed = 0;
        var calls = 0;
        final store = open(
          read: ({since, before}) async {
            calls++;
            if (slow case final gate?) {
              slow = null;
              await gate.future;
            }
            if (malformed > 0) {
              malformed--;
              throw const FormatException('rows');
            }
            return activity(since: since, before: before);
          },
        );
        store.sync();
        async.flushMicrotasks();
        expect(calls, 1);

        malformed = 2;
        final gate = slow = Completer<void>();
        store.sync();
        async.flushMicrotasks();
        store.send([mark(1)]);
        async.flushMicrotasks();
        gate.complete();
        async.flushMicrotasks();
        expect(calls, 3);
        expect(store.state.status, ActivityStatus.stale);
        async.elapse(const Duration(minutes: 10));
        expect(calls, 3);
      });
    });

    test(
      'a mark sent without refresh asks for no read; refresh reads once',
      () {
        fakeAsync((async) {
          relay.put(channelRow('general', at: 1, unread: true));
          final store = open();
          store.sync();
          async.flushMicrotasks();
          int gets() => relay.requests.where((r) => r.method == 'GET').length;
          final before = gets();

          List<IntentOutcome>? outcomes;
          store.send([mark(1)], refresh: false).then((o) => outcomes = o);
          async.elapse(const Duration(minutes: 1));
          expect(outcomes, [IntentOutcome.applied]);
          expect(gets(), before);

          store.refresh();
          async.flushMicrotasks();
          expect(gets(), before + 1);
          expect(relay.requests.last.url.queryParameters.keys, ['since']);
          expect(store.refreshOwed, isFalse);

          // Asked while paused, it stays owed until the resume reads.
          store
            ..pause()
            ..refresh();
          async.flushMicrotasks();
          expect(gets(), before + 1);
          expect(store.refreshOwed, isTrue);
          store
            ..unpause()
            ..sync();
          async.flushMicrotasks();
          expect(gets(), before + 2);
          expect(store.refreshOwed, isFalse);
        });
      },
    );

    test('a store callback that throws neither strands the head job nor '
        'sends settled marks again', () async {
      relay.put(channelRow('general', at: 1, unread: true));
      final storage = _SaveFailingStorage();
      final store = ActivityStore(
        read: client().activity,
        write: client().readState,
        storage: storage,
        awaitCarryover: false,
        flags: flags,
      );
      addTearDown(store.dispose);
      await store.sync();

      // Saving the echoed row throws.
      storage.failSaves = true;
      relay.queued.add(
        answer(['applied'], rows: [channelRow('general', at: 1)]),
      );
      expect(await store.send([mark(1)]), [IntentOutcome.applied]);
      expect(await store.send([mark(2)]), [IntentOutcome.applied]);
      expect(posts(), [
        [hex('1')],
        [hex('2')],
      ]);
      expect(store.marksPending, isFalse);
    });

    test('a mark held behind an unknown one in its scope stays held across '
        'a gate pause', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final gate = ValueNotifier(true);
        final store = open(gates: [gate], random: _TopRandom());
        store.sync();
        async.flushMicrotasks();

        List<IntentOutcome>? outcomes;
        relay.queued.add(answer(['unknown', 'applied']));
        store
            .send([
              ReadIntent.markUnread('general', messageId: hex('1')),
              ReadIntent.markRead('general', hex('2')),
              ReadIntent.markThrough('random', hex('3')),
            ])
            .then((o) => outcomes = o);
        async.flushMicrotasks();
        gate.value = false;
        async.elapse(const Duration(minutes: 1));
        gate.value = true;
        async.elapse(const Duration(minutes: 1));
        expect(outcomes, everyElement(IntentOutcome.applied));
        expect(posts(), [
          [hex('1'), hex('3')],
          [hex('1')],
          [hex('2')],
        ]);
        gate.dispose();
      });
    });

    test('a response that settles any mark starts the resends again, so a '
        'batch the relay commits a prefix of keeps going', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();

        for (var left = 5; left > 0; left--) {
          relay.queuedWrites.add(
            answer(['applied', for (var i = 1; i < left; i++) 'unknown']),
          );
        }
        List<IntentOutcome>? outcomes;
        store
            .send([
              for (var i = 0; i < 5; i++)
                ReadIntent.markThrough('c$i', hex('$i')),
            ])
            .then((o) => outcomes = o);
        async.elapse(const Duration(minutes: 5));
        expect(outcomes, everyElement(IntentOutcome.applied));
        expect([for (final post in posts()) post.length], [5, 4, 3, 2, 1]);
      });
    });

    test('a later mark backing off never holds back the read owed for one '
        'applied', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();
        int gets() => relay.requests.where((r) => r.method == 'GET').length;
        final before = gets();

        relay.queuedWrites.addAll([
          answer(['applied']),
          for (var i = 0; i < 5; i++) http.Response('', 503),
        ]);
        store.send([mark(1)]);
        store.send([ReadIntent.markThrough('random', hex('2'))]);
        async.elapse(const Duration(seconds: 1));
        expect(store.marksPending, isTrue);
        expect(gets(), before + 1);
      });
    });

    test('an echo older than a list read applied while its write was out is '
        'not applied', () async {
      relay.put(channelRow('general', at: 1, unread: true));
      final posting = Completer<void>();
      final store = ActivityStore(
        awaitCarryover: false,
        read: client().activity,
        write: (intents) async {
          await posting.future;
          return client().readState(intents);
        },
        storage: storage,
        flags: flags,
      );
      addTearDown(store.dispose);
      await store.sync();

      final sent = store.send([mark(1)]);
      await pumpEventQueue();
      // Another device marks it unread again while the write is out.
      relay.put(channelRow('general', at: 2, unread: true));
      await store.sync();
      expect(store.state.rows['channel:general']!.at, 2);

      relay.queued.add(
        answer(['applied'], rows: [channelRow('general', at: 1)]),
      );
      posting.complete();
      expect(await sent, [IntentOutcome.applied]);
      await pumpEventQueue();
      expect(store.state.rows['channel:general']!.at, 2);
      expect(store.state.rows['channel:general']!.unread, isTrue);
    });

    test(
      'an echo is held, not saved; the saved marker predates the write',
      () async {
        relay.put(channelRow('general', at: 1, unread: true));
        final store = open();
        await store.sync();
        final saves = storage.saves;

        relay.queued.add(
          answer(['applied'], rows: [channelRow('general', at: 1)]),
        );
        expect(await store.send([mark(1)]), [IntentOutcome.applied]);
        await pumpEventQueue();
        expect(store.state.rows['channel:general']!.unread, isFalse);
        expect(storage.saves, saves);
      },
    );

    test('marks sent while paused are held, with no request, until '
        'unpause', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final store = open();
        store.sync();
        async.flushMicrotasks();
        store.pause();

        List<IntentOutcome>? outcomes;
        store.send([mark(1)]).then((o) => outcomes = o);
        async.elapse(const Duration(minutes: 10));
        expect(posts(), isEmpty);
        expect(outcomes, isNull);

        store.unpause();
        async.flushMicrotasks();
        expect(posts(), hasLength(1));
        expect(outcomes, [IntentOutcome.applied]);
      });
    });

    test('a mark dropped unsent at a pause goes out at once on unpause, '
        'with no backoff', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final send = client().readState;
        late final ActivityStore store;
        Completer<void>? headers;
        store = open(
          // A hosted client waits for sign-in headers, then sends only if
          // the store is not paused.
          write: (intents) async {
            if (headers case final gate?) await gate.future;
            if (store.paused) throw HostedRequestExpired();
            return send(intents);
          },
        );
        store.sync();
        async.flushMicrotasks();

        headers = Completer();
        List<IntentOutcome>? outcomes;
        store.send([mark(1)]).then((o) => outcomes = o);
        async.flushMicrotasks();
        store.pause();
        headers.complete();
        headers = null;
        async.flushMicrotasks();
        expect(posts(), isEmpty);
        expect(outcomes, isNull);

        store.unpause();
        async.flushMicrotasks();
        expect(posts(), hasLength(1));
        expect(outcomes, [IntentOutcome.applied]);
      });
    });

    http.Response slowDown([int seconds = 60]) => http.Response(
      '{"error":{"code":"rate_limited","request_id":"r1"}}',
      429,
      headers: {'retry-after': '$seconds'},
    );

    List<String> gets(Iterable<http.Request> requests) => [
      for (final request in requests)
        if (request.method == 'GET') request.url.query,
    ];

    test('a read out when a write is told to wait sends no page inside the '
        'wait: not page one after a reset, nor the pages after it', () {
      fakeAsync((async) {
        relay
          ..pageSize = 1
          ..put(channelRow('general', at: 2, unread: true))
          ..put(channelRow('random', at: 1));
        final activity = client().activity;
        Completer<void>? hold;
        final store = open(
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();
        expect(store.state.rows, hasLength(2));

        // The marker has expired: the read out answers `reset`, and a
        // write is told to wait a minute meanwhile.
        relay.expired.add(relay.marker);
        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        final sent = relay.requests.length;
        relay.queuedWrites.add(slowDown());
        store.send([mark(1)]);
        async.flushMicrotasks();
        hold.complete();
        hold = null;
        async.elapse(const Duration(seconds: 59));
        expect(gets(relay.requests.skip(sent)), isEmpty);

        async.elapse(const Duration(seconds: 2));
        // Page one, not the expired marker again.
        expect(gets(relay.requests.skip(sent)), [
          'limit=500',
          'limit=500&before=1',
        ]);
        expect(store.state.status, ActivityStatus.ready);
      });
    });

    test('a fill out when a write is told to wait keeps its place and pages '
        'on once the wait is over', () {
      fakeAsync((async) {
        relay
          ..pageSize = 1
          ..put(channelRow('general', at: 3, unread: true))
          ..put(channelRow('random', at: 2))
          ..put(channelRow('dm1', at: 1, kind: 'dm'));
        final activity = client().activity;
        Completer<void>? hold;
        var pages = 0;
        final store = open(
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            // Page two of the second fill is slow.
            if (before != null && ++pages == 3) {
              hold = Completer();
              await hold!.future;
            }
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();
        relay.expired.add(relay.marker);
        store.sync();
        async.flushMicrotasks();
        final sent = relay.requests.length;
        // The write is told to wait, then never names the mark again: only
        // the held fill itself is owed a read once the wait is over.
        relay.queuedWrites.addAll([
          slowDown(),
          for (var i = 0; i < 4; i++) answer(['unknown']),
        ]);
        store.send([mark(1)]);
        async.flushMicrotasks();
        hold!.complete();
        async.elapse(const Duration(seconds: 59));
        expect(gets(relay.requests.skip(sent)), isEmpty);

        async.elapse(const Duration(seconds: 2));
        // The fill goes on at its cursor rather than at page one.
        expect(
          gets(relay.requests.skip(sent)).first,
          startsWith('limit=500&before='),
        );
        expect(store.state.status, ActivityStatus.ready);
        expect(store.state.rows, hasLength(3));
      });
    });

    test('a read asked again while one is out waits out a wait a write was '
        'told meanwhile', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final activity = client().activity;
        Completer<void>? hold;
        final store = open(
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();

        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        store.sync();
        final sent = relay.requests.length;
        relay.queuedWrites.add(slowDown());
        store.send([mark(1)]);
        async.flushMicrotasks();
        hold.complete();
        hold = null;
        async.elapse(const Duration(seconds: 59));
        expect(gets(relay.requests.skip(sent)), isEmpty);

        async.elapse(const Duration(seconds: 2));
        expect(gets(relay.requests.skip(sent)), isNotEmpty);
      });
    });

    test('a mark applied while a trigger read replaces a waiting retry still '
        'gets its read after', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final activity = client().activity;
        Completer<void>? hold;
        final store = open(
          random: _TopRandom(),
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();
        // A read fails; its retry waits a second.
        relay.queued.add(http.Response('', 503));
        store.sync();
        async.flushMicrotasks();
        expect(store.retryAt, isNotNull);

        // A trigger reads at once, and its page still has the row unread
        // when a mark applies.
        relay.put(channelRow('general', at: 1, unread: true));
        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        relay.queuedWrites.add(
          answer(['applied'], rows: [channelRow('general', at: 1)]),
        );
        store.send([mark(1)]);
        async.flushMicrotasks();
        final sent = relay.requests.length;
        relay.put(channelRow('general', at: 1));
        hold.complete();
        hold = null;
        async.flushMicrotasks();
        expect(gets(relay.requests.skip(sent)), hasLength(1));
        expect(store.state.rows['channel:general']!.unread, isFalse);
      });
    });

    test('a read asked for inside a write\'s wait runs once it is over, '
        'though a read out meanwhile succeeds', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final activity = client().activity;
        Completer<void>? hold;
        final store = open(
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();

        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        // The write is told to wait, then never names the mark again: no
        // applied mark asks for a read of its own.
        relay.queuedWrites.addAll([
          slowDown(),
          for (var i = 0; i < 4; i++) answer(['unknown']),
        ]);
        store.send([mark(1)]);
        async.flushMicrotasks();
        store.sync();
        hold.complete();
        hold = null;
        async.flushMicrotasks();
        final sent = relay.requests.length;
        async.elapse(const Duration(seconds: 61));
        expect(gets(relay.requests.skip(sent)), hasLength(1));
      });
    });

    test('a read a mark owes, held by a wait the relay asks for while a '
        'read is out, runs once the wait is over', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final activity = client().activity;
        Completer<void>? hold;
        final store = open(
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();

        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        // The first mark applies; the next is told to wait, so the read the
        // first one owes is asked for, then held by that wait.
        relay.queuedWrites.addAll([
          answer(['applied']),
          slowDown(),
          for (var i = 0; i < 4; i++) answer(['unknown']),
        ]);
        store.send([mark(1)]);
        async.flushMicrotasks();
        store.send([mark(2)]);
        async.flushMicrotasks();
        final sent = relay.requests.length;
        hold.complete();
        hold = null;
        async.flushMicrotasks();
        expect(gets(relay.requests.skip(sent)), isEmpty);
        async.elapse(const Duration(seconds: 59));
        expect(gets(relay.requests.skip(sent)), isEmpty);
        async.elapse(const Duration(seconds: 2));
        expect(gets(relay.requests.skip(sent)), hasLength(1));
      });
    });

    test('a fill a pause stopped, resumed by a mark applied after it, reads '
        'since once it installs: its page one predates the mark', () {
      fakeAsync((async) {
        relay
          ..pageSize = 1
          ..put(channelRow('general', at: 3, unread: true))
          ..put(channelRow('random', at: 2))
          ..put(channelRow('dm1', at: 1, kind: 'dm'));
        final activity = client().activity;
        late final ActivityStore store;
        var pauseOnce = false;
        store = open(
          read: ({since, before}) {
            final page = activity(since: since, before: before);
            // The app leaves while page two is on its way.
            if (before != null && pauseOnce) {
              pauseOnce = false;
              store.pause();
            }
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();
        expect(store.state.rows, hasLength(3));

        // The marker has expired: page one runs again, then the app leaves.
        relay.expired.add(relay.marker);
        pauseOnce = true;
        store.sync();
        async.flushMicrotasks();
        final sent = relay.requests.length;

        // Back, the mark applies before any sync: the read it owes resumes
        // the fill, whose page one still has general unread.
        relay
          ..expired.clear()
          ..queuedWrites.add(answer(['applied']))
          ..put(channelRow('general', at: 4));
        store
          ..unpause()
          ..send([mark(1)]);
        async.flushMicrotasks();
        expect(posts(), hasLength(1));
        expect(gets(relay.requests.skip(sent)), [
          'limit=500&before=2',
          'since=4.0',
        ]);
        expect(store.state.status, ActivityStatus.ready);
        expect(store.state.rows['channel:general']!.unread, isFalse);
      });
    });

    test('a read owed by a mark applied while a read is out, then paused, '
        'runs once, on the resume\'s sync', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final activity = client().activity;
        Completer<void>? hold;
        final store = open(
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();

        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        store.send([mark(1)]);
        async.flushMicrotasks();
        expect(posts(), hasLength(1));
        store.pause();
        hold.complete();
        hold = null;
        async.flushMicrotasks();
        final sent = relay.requests.length;
        async.elapse(const Duration(minutes: 10));
        expect(relay.requests, hasLength(sent));

        // Unpausing reads nothing itself; the resume's sync reads once.
        store.unpause();
        async.flushMicrotasks();
        expect(gets(relay.requests.skip(sent)), isEmpty);
        store.sync();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 10));
        expect(gets(relay.requests.skip(sent)), hasLength(1));
      });
    });

    test('a read owed by a mark that a pause stops unsent runs once, on the '
        'resume\'s sync', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final activity = client().activity;
        Completer<void>? hold;
        var reads = 0;
        late final ActivityStore store;
        store = open(
          read: ({since, before}) async {
            // The read the mark owes is still waiting for sign-in headers
            // when the app leaves.
            if (++reads == 3) {
              store.pause();
              throw HostedRequestExpired();
            }
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();

        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        store.send([mark(1)]);
        async.flushMicrotasks();
        hold.complete();
        hold = null;
        async.flushMicrotasks();
        expect(reads, 3);
        final sent = relay.requests.length;

        store
          ..unpause()
          ..sync();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 10));
        expect(gets(relay.requests.skip(sent)), hasLength(1));
      });
    });

    test('a bare 429 on a read holds a trigger until its backoff is over', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();
        relay.queued.add(
          http.Response(
            '{"error":{"code":"rate_limited","request_id":"r1"}}',
            429,
          ),
        );
        store.sync();
        async.flushMicrotasks();
        final sent = relay.requests.length;

        store.sync();
        async.flushMicrotasks();
        expect(relay.requests, hasLength(sent));
        async.elapse(const Duration(seconds: 1));
        expect(relay.requests, hasLength(sent + 1));
      });
    });

    test('a gate that closes and opens again doesn\'t resend a refused '
        'write; the next trigger does', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final gate = ValueNotifier(true);
        addTearDown(gate.dispose);
        final store = open(gates: [gate]);
        store.sync();
        async.flushMicrotasks();
        relay.queued.add(http.Response('', 403));
        store.send([mark(1)]);
        async.flushMicrotasks();
        expect(posts(), hasLength(1));

        gate.value = false;
        gate.value = true;
        async.elapse(const Duration(minutes: 10));
        expect(posts(), hasLength(1));

        store.sync();
        async.flushMicrotasks();
        expect(posts(), hasLength(2));
      });
    });

    test('giving up on one intent starts the next one\'s resends and backoff '
        'afresh', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();
        relay.queuedWrites.addAll([
          for (var i = 0; i < 4; i++) answer(['unknown']),
          answer(['unknown']),
          answer(['applied']),
        ]);
        List<IntentOutcome>? outcomes;
        store
            .send([
              ReadIntent.markUnread('general', messageId: hex('7')),
              mark(3),
            ])
            .then((o) => outcomes = o);
        // The first is given up on after 1 + 2 + 4 s of backoff; the next
        // waits 1 s before its resend, not the 16 s the first had reached.
        async.elapse(const Duration(seconds: 9));
        expect(outcomes, [IntentOutcome.unknown, IntentOutcome.applied]);
      });
    });

    test('an intent that becomes sendable part way through a retry gets '
        'its own resends', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();
        // The unread settles at once and frees the later mark of general,
        // which joins the resends of the random mark: that one is given up
        // on after three, the general mark after its own three.
        relay.queuedWrites.addAll([
          answer(['unknown', 'applied']),
          for (var i = 0; i < 3; i++) answer(['unknown', 'unknown']),
          answer(['applied']),
        ]);
        List<IntentOutcome>? outcomes;
        store
            .send([
              ReadIntent.markThrough('random', hex('1')),
              ReadIntent.markUnread('general', messageId: hex('7')),
              mark(3),
            ])
            .then((o) => outcomes = o);
        async.elapse(const Duration(minutes: 2));
        expect(posts(), [
          [hex('1'), hex('7')],
          for (var i = 0; i < 3; i++) [hex('1'), hex('3')],
          [hex('3')],
        ]);
        expect(outcomes, [
          IntentOutcome.unknown,
          IntentOutcome.applied,
          IntentOutcome.applied,
        ]);
      });
    });

    test('an unsettled carry holds a later mark of another conversation: '
        'carryover closes for the account at the first applied mark', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open();
        store.sync();
        async.flushMicrotasks();
        store.send([
          const ReadIntent.carryUnread('general'),
          ReadIntent.markThrough('random', hex('1')),
        ]);
        async.flushMicrotasks();
        final bodies = [
          for (final request in relay.requests)
            if (request.method == 'POST')
              [
                for (final intent
                    in (jsonDecode(request.body) as Map)['intents'] as List)
                  (intent as Map)['type'],
              ],
        ];
        expect(bodies, hasLength(2));
        expect(bodies.first, hasLength(1));
      });
    });

    test('an echo that lands while a list read is out survives that read', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final activity = client().activity;
        Completer<void>? hold;
        final store = open(
          read: ({since, before}) async {
            final page = activity(since: since, before: before);
            if (hold case final gate?) await gate.future;
            return page;
          },
        );
        store.sync();
        async.flushMicrotasks();

        // The read out brings another change, so its result is published.
        relay.put(channelRow('random', at: 2));
        hold = Completer();
        store.sync();
        async.flushMicrotasks();
        relay.queued.add(
          answer(['applied'], rows: [channelRow('general', at: 1)]),
        );
        store.send([mark(1)]);
        async.flushMicrotasks();
        expect(store.state.rows['channel:general']!.unread, isFalse);

        hold.complete();
        hold = null;
        async.flushMicrotasks();
        expect(store.state.rows.keys, contains('channel:random'));
        expect(store.state.rows['channel:general']!.unread, isFalse);
      });
    });

    test('a pause and resume leave a refused write paused until the next '
        'trigger', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        final store = open();
        store.sync();
        async.flushMicrotasks();
        relay.queued.add(http.Response('', 403));
        store.send([mark(1)]);
        async.flushMicrotasks();
        expect(posts(), hasLength(1));

        store
          ..pause()
          ..unpause();
        async.elapse(const Duration(minutes: 10));
        expect(posts(), hasLength(1));

        store.sync();
        async.flushMicrotasks();
        expect(posts(), hasLength(2));
      });
    });

    test('the read owed after a write that lands while paused runs once, on '
        'the resume\'s sync', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1, unread: true));
        late final ActivityStore store;
        final writer = client().readState;
        store = ActivityStore(
          awaitCarryover: false,
          read: client().activity,
          write: (intents) {
            final sent = writer(intents);
            // The app leaves while the write is out.
            store.pause();
            return sent;
          },
          storage: storage,
          flags: flags,
        );
        addTearDown(store.dispose);
        store.sync();
        async.flushMicrotasks();
        final reads = relay.requests.where((r) => r.method == 'GET').length;

        store.send([mark(1)]);
        async.elapse(const Duration(minutes: 10));
        expect(
          relay.requests.where((r) => r.method == 'GET'),
          hasLength(reads),
        );

        store
          ..unpause()
          ..sync();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 10));
        expect(
          relay.requests.where((r) => r.method == 'GET'),
          hasLength(reads + 1),
        );
      });
    });

    test('an echoed row goes into the next save, though the read after it '
        'finds it unchanged', () async {
      relay
        ..repeatVersions = 100
        ..put(channelRow('general', at: 1, unread: true));
      final store = open();
      await store.sync();
      final before = store.state;

      // The relay applies the mark. The read owed after it finds the row as
      // the echo left it; only the totals changed.
      relay
        ..put(channelRow('general', at: 1))
        ..queued.add(answer(['applied'], rows: [channelRow('general', at: 1)]));
      expect(await store.send([mark(1)]), [IntentOutcome.applied]);
      await pumpEventQueue();
      expect(store.state.rows['channel:general']!.unread, isFalse);
      // The rows already published never change.
      expect(before.rows['channel:general']!.unread, isTrue);

      final saved = storage.changes.last!;
      expect(saved.upserts.map((row) => row.key), ['channel:general']);
      expect(saved.upserts.single.unread, isFalse);
    });

    test(
      'marks applied over several requests are followed by one list read',
      () async {
        relay.put(channelRow('general', at: 1));
        final store = open();
        await store.sync();
        final reads = relay.requests.where((r) => r.method == 'GET').length;

        await store.send([
          for (var i = 0; i < 250; i++) ReadIntent.markThrough('c$i', hex('a')),
        ]);
        await pumpEventQueue();
        expect(posts(), hasLength(3));
        expect(
          relay.requests.where((r) => r.method == 'GET'),
          hasLength(reads + 1),
        );
      },
    );

    test('a read retry neither wakes nor unpauses a refused write', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        var readFails = false;
        final store = ActivityStore(
          awaitCarryover: false,
          read: ({since, before}) async {
            if (readFails) throw const SocketException('offline');
            return client().activity(since: since, before: before);
          },
          write: client().readState,
          storage: storage,
          flags: flags,
          random: _TopRandom(),
        );
        addTearDown(store.dispose);
        store.sync();
        async.flushMicrotasks();

        relay.queued.add(http.Response('', 403));
        store.send([mark(1)]);
        async.flushMicrotasks();
        expect(posts(), hasLength(1));

        // A trigger sends again and is refused again; its read fails.
        readFails = true;
        relay.queued.add(http.Response('', 403));
        store.sync();
        async.flushMicrotasks();
        expect(posts(), hasLength(2));
        expect(store.retryAt, isNotNull);

        // The read's own retries, failing or not, leave the marks paused.
        async.elapse(const Duration(seconds: 1));
        readFails = false;
        async.elapse(const Duration(minutes: 10));
        expect(posts(), hasLength(2));
        expect(store.marksPending, isTrue);
      });
    });

    test('a wait the relay asked of a read holds writes, and one asked of a '
        'write holds reads', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();
        int gets() => relay.requests.where((r) => r.method == 'GET').length;

        relay.queued.add(
          http.Response('', 429, headers: {'retry-after': '30'}),
        );
        store.sync();
        async.flushMicrotasks();
        store.send([mark(1)]);
        async.elapse(const Duration(seconds: 29));
        expect(posts(), isEmpty);
        async.elapse(const Duration(seconds: 2));
        expect(posts(), hasLength(1));

        async.elapse(const Duration(minutes: 1));
        relay.queued.add(
          http.Response('', 429, headers: {'retry-after': '30'}),
        );
        store.send([mark(2)]);
        async.flushMicrotasks();
        final before = gets();
        store.sync();
        async.elapse(const Duration(seconds: 29));
        expect(gets(), before);
        async.elapse(const Duration(seconds: 2));
        expect(gets(), greaterThan(before));
      });
    });

    test('only a Retry-After holds the other side: a write backing off on '
        'its own leaves a trigger free to read', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        store.sync();
        async.flushMicrotasks();
        int gets() => relay.requests.where((r) => r.method == 'GET').length;

        relay.queuedWrites.addAll([
          for (var i = 0; i < 3; i++) http.Response('', 503),
          http.Response('', 429),
        ]);
        store.send([mark(1)]);
        async.elapse(const Duration(seconds: 8));
        expect(posts(), hasLength(4));
        final before = gets();
        store.sync();
        async.flushMicrotasks();
        expect(gets(), before + 1);
      });
    });

    test('a read a trigger starts during a backoff replaces the retry', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final store = open(random: _TopRandom());
        relay.queued.add(http.Response('', 503));
        store.sync();
        async.flushMicrotasks();
        expect(store.retryAt, isNotNull);
        int gets() => relay.requests.where((r) => r.method == 'GET').length;
        final before = gets();

        relay.hold = Completer<void>();
        store.sync();
        async.elapse(const Duration(seconds: 5));
        relay.hold!.complete();
        relay.hold = null;
        async.elapse(const Duration(minutes: 1));
        expect(gets(), before + 1);
      });
    });

    test('a job paused by a gate that opens again at once goes on', () async {
      relay.put(channelRow('general', at: 1));
      final gate = _BlinkingGate();
      final store = open(gates: [gate]);
      await store.sync();

      // Closed for just the job's own check, as when the gate flips back
      // before the queue looks again.
      gate.closedOnRead = gate.reads + 2;
      final sent = store.send([mark(1)]);
      await pumpEventQueue();
      expect(await sent, [IntentOutcome.applied]);
    });

    test('a response landing after clear applies no rows', () async {
      relay.put(channelRow('general', at: 1, unread: true));
      final store = open();
      await store.sync();

      relay.hold = Completer<void>();
      relay.queued.add(
        answer(['applied'], rows: [channelRow('general', at: 1)]),
      );
      final sent = store.send([mark(1)]);
      await pumpEventQueue();
      store.clear();
      relay.hold!.complete();

      expect(await sent, [IntentOutcome.unknown]);
      await pumpEventQueue();
      expect(store.state.rows, isEmpty);
      expect(storage.saved, isNull);
      expect(posts(), hasLength(1));
    });

    test('nothing is sent after clear or dispose, and held marks complete as '
        'unknown', () async {
      relay.put(channelRow('general', at: 1));
      final gate = ValueNotifier(false);
      addTearDown(gate.dispose);
      final store = open(gates: [gate]);
      await store.sync();

      // Access changed: held marks go, and no list read has answered yet.
      final cleared = store.send([mark(1)]);
      store.clear();
      expect(await cleared, [IntentOutcome.unknown]);
      expect(store.marksPending, isFalse);
      gate.value = true;
      final held = store.send([mark(2)]);
      await pumpEventQueue();
      expect(posts(), isEmpty);
      await store.sync();
      expect(await held, [IntentOutcome.applied]);
      await pumpEventQueue();

      // Closed with one in flight and one behind it.
      relay.hold = Completer<void>();
      final inFlight = store.send([mark(3)]);
      final behind = store.send([mark(4)]);
      await pumpEventQueue();
      expect(posts(), hasLength(2));
      store.dispose();
      relay.hold!.complete();
      expect(await inFlight, [IntentOutcome.unknown]);
      expect(await behind, [IntentOutcome.unknown]);
      expect(await store.send([mark(5)]), [IntentOutcome.unknown]);
      await pumpEventQueue();
      expect(posts(), hasLength(2));
    });
  });

  test('a transient failure part way through a fill resumes at the page '
      'that failed, keeping the pages already read', () {
    fakeAsync((async) {
      relay
        ..pageSize = 1
        ..put(channelRow('general', at: 3))
        ..put(channelRow('random', at: 2))
        ..put(channelRow('dm1', at: 1, kind: 'dm'));
      final store = open(random: _TopRandom());
      relay.failAfter(1, http.Response('', 503));
      store.sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.empty);
      expect(relay.requests.map((r) => r.url.query), [
        'limit=500',
        'limit=500&before=1',
      ]);

      async.elapse(store.retryAt!.difference(clock.now()));
      expect(relay.requests.map((r) => r.url.query).skip(2), [
        'limit=500&before=1',
        'limit=500&before=2',
      ]);
      expect(store.state.status, ActivityStatus.ready);
      expect(store.state.rows.keys, {
        'channel:general',
        'channel:random',
        'dm:dm1',
      });
    });
  });

  test('a fill stopped more than ten minutes ago starts over from page '
      'one', () {
    fakeAsync((async) {
      // The device clock moves on while the retry's timer waits, as when
      // the app sat suspended.
      var now = DateTime.utc(2026, 12, 14);
      withClock(Clock(() => now), () {
        relay
          ..pageSize = 1
          ..put(channelRow('general', at: 2))
          ..put(channelRow('random', at: 1));
        final store = open(random: _TopRandom());
        relay.failAfter(1, http.Response('', 503));
        store.sync();
        async.flushMicrotasks();
        relay.requests.clear();
        now = now.add(const Duration(minutes: 11));
        async.elapse(const Duration(seconds: 1));
        expect(relay.requests.first.url.query, 'limit=500');
        expect(store.state.rows, hasLength(2));
      });
    });
  });

  test('a resumed page the relay refuses for good starts over from page one '
      'in the same read', () {
    fakeAsync((async) {
      relay
        ..pageSize = 1
        ..put(channelRow('general', at: 2))
        ..put(channelRow('random', at: 1));
      final store = open(random: _TopRandom());
      relay.failAfter(1, http.Response('', 503));
      store.sync();
      async.flushMicrotasks();
      relay
        ..requests.clear()
        ..failAfter(0, http.Response('', 400));
      async.elapse(store.retryAt!.difference(clock.now()));
      expect(relay.requests.map((r) => r.url.query), [
        'limit=500&before=1',
        'limit=500',
        'limit=500&before=1',
      ]);
      expect(store.state.status, ActivityStatus.ready);
      expect(store.state.rows, hasLength(2));
    });
  });

  test('a resumed page refused for another reason fails without starting '
      'over', () {
    fakeAsync((async) {
      relay
        ..pageSize = 1
        ..put(channelRow('general', at: 2))
        ..put(channelRow('random', at: 1));
      final store = open(random: _TopRandom());
      relay.failAfter(1, http.Response('', 503));
      store.sync();
      async.flushMicrotasks();
      relay
        ..requests.clear()
        ..failAfter(0, http.Response('', 401));
      async.elapse(store.retryAt!.difference(clock.now()));
      expect(relay.requests.map((r) => r.url.query), ['limit=500&before=1']);
    });
  });

  test('a cleared store forgets a fill stopped part way', () {
    fakeAsync((async) {
      relay
        ..pageSize = 1
        ..put(channelRow('general', at: 2))
        ..put(channelRow('random', at: 1));
      final store = open();
      relay.failAfter(1, http.Response('', 503));
      store.sync();
      async.flushMicrotasks();
      store.clear();
      relay.requests.clear();
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests.first.url.query, 'limit=500');
    });
  });

  test('an account signed out or denied waits for the next trigger; sign-in '
      'that could not reach its server retries by itself', () {
    fakeAsync((async) {
      Object failure = AccountFailure.signedOut;
      var reads = 0;
      final store = ActivityStore(
        awaitCarryover: false,
        read: ({since, before}) async {
          reads++;
          throw failure;
        },
        write: client().readState,
        storage: storage,
        flags: flags,
      );
      addTearDown(store.dispose);
      for (final terminal in [
        AccountFailure.signedOut,
        AccountFailure.denied,
      ]) {
        failure = terminal;
        reads = 0;
        store.sync();
        async.flushMicrotasks();
        expect(store.retryAt, isNull, reason: '$terminal');
        async.elapse(const Duration(hours: 1));
        expect(reads, 1, reason: '$terminal');
      }

      failure = AccountFailure.unavailable;
      reads = 0;
      store.sync();
      async.flushMicrotasks();
      expect(store.retryAt, isNotNull);
      async.elapse(const Duration(minutes: 1));
      expect(reads, greaterThan(1));
    });
  });

  test('a pause drops a waiting retry and stops sync; after unpause the next '
      'sync reads at once', () {
    fakeAsync((async) {
      relay
        ..put(channelRow('general', at: 1))
        ..queued.add(http.Response('', 503));
      final store = open();
      store.sync();
      async.flushMicrotasks();
      expect(store.retryAt, isNotNull);

      store.pause();
      expect(async.pendingTimers, isEmpty);
      var notified = 0;
      store.addListener(() => notified++);
      async.elapse(const Duration(minutes: 10));
      store.sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(1));
      expect(notified, 0);

      store
        ..unpause()
        ..sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(2));
      expect(store.state.status, ActivityStatus.ready);
    });
  });

  test('a fill in flight when the store pauses asks for no further page, '
      'and resumes at its cursor after unpause', () {
    fakeAsync((async) {
      relay
        ..pageSize = 1
        ..put(channelRow('general', at: 3))
        ..put(channelRow('random', at: 2))
        ..put(channelRow('dm1', at: 1, kind: 'dm'));
      final activity = client().activity;
      late final ActivityStore store;
      var pauseOnce = true;
      store = open(
        read: ({since, before}) {
          final page = activity(since: since, before: before);
          // The app leaves while page two is on its way.
          if (before != null && pauseOnce) {
            pauseOnce = false;
            store.pause();
          }
          return page;
        },
      );
      store.sync();
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 5));
      expect(relay.requests.map((r) => r.url.query), [
        'limit=500',
        'limit=500&before=1',
      ]);
      // Pages already read wait for the resume: the list still loads.
      expect(store.state.status, ActivityStatus.loading);
      expect(store.retryAt, isNull);

      store
        ..unpause()
        ..sync();
      async.flushMicrotasks();
      // The resumed fill covers only what its page one did, from before the
      // app left; the resume's sync is owed a since read from its marker.
      expect(relay.requests.map((r) => r.url.query).skip(2), [
        'limit=500&before=2',
        'since=4.0',
      ]);
      expect(store.state.status, ActivityStatus.ready);
      expect(store.state.rows, hasLength(3));
    });
  });

  test('a read that fails after the store pauses arms no retry', () {
    fakeAsync((async) {
      relay.queued.add(http.Response('', 503));
      final activity = client().activity;
      late final ActivityStore store;
      store = open(
        read: ({since, before}) {
          final page = activity(since: since, before: before);
          store.pause();
          return page;
        },
      );
      store.sync();
      async.flushMicrotasks();
      expect(async.pendingTimers, isEmpty);
      async.elapse(const Duration(minutes: 10));
      expect(relay.requests, hasLength(1));

      // Its wait has passed by the resume: the next sync reads.
      store
        ..unpause()
        ..sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(2));
    });
  });

  test('a hosted request dropped unsent at pause counts as paused: the list '
      'keeps its status and reads again on unpause, with no backoff', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1));
      final activity = client().activity;
      var expire = true;
      late final ActivityStore store;
      store = open(
        read: ({since, before}) async {
          if (expire) {
            expire = false;
            store.pause();
            throw HostedRequestExpired();
          }
          return activity(since: since, before: before);
        },
      );
      var notified = 0;
      store
        ..addListener(() => notified++)
        ..sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.loading);
      expect(store.retryAt, isNull);
      expect(async.pendingTimers, isEmpty);

      store
        ..unpause()
        ..sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.ready);
      expect(store.state.rows.keys, ['channel:general']);
      expect(notified, greaterThan(0));
    });
  });

  test('the relay\'s Retry-After still holds after a pause and resume', () {
    fakeAsync((async) {
      relay
        ..put(channelRow('general', at: 1))
        ..queued.add(
          http.Response(
            '{"error":{"code":"rate_limited","request_id":"r1"}}',
            429,
            headers: {'retry-after': '3600'},
          ),
        );
      final store = open();
      store.sync();
      async.flushMicrotasks();
      store
        ..pause()
        ..unpause()
        ..sync();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(1));

      async.elapse(const Duration(minutes: 59));
      expect(relay.requests, hasLength(1));
      async.elapse(const Duration(minutes: 1));
      expect(relay.requests, hasLength(2));
      expect(store.state.status, ActivityStatus.ready);
    });
  });

  test('a since read hands the storage only the rows it changed, and one '
      'that changes nothing hands it none', () {
    fakeAsync((async) {
      relay
        ..repeatVersions = 100
        ..put(channelRow('general', at: 1))
        ..put(channelRow('random', at: 1))
        ..put(threadRow(hex('a'), 'random', at: 1))
        ..put(channelRow('dm1', at: 1, kind: 'dm'));
      final store = open();
      store.sync();
      async.flushMicrotasks();
      // A fill replaces the whole list.
      expect(storage.changes, [null]);

      relay
        ..put(channelRow('general', at: 2))
        ..remove('channel', 'random')
        ..remove('thread', hex('a'));
      store.sync();
      async.flushMicrotasks();
      final changes = storage.changes.last!;
      expect(changes.upserts.map((row) => row.key), ['channel:general']);
      expect(
        changes.removed,
        unorderedEquals(['channel:random', 'thread:${hex('a')}']),
      );
      expect(
        storage.saved!.rows.map((row) => row.key),
        unorderedEquals(['channel:general', 'dm:dm1']),
      );

      // Nothing new, but the marker is due a save a day later.
      async.elapse(const Duration(days: 1));
      final settled = store.state;
      store.sync();
      async.flushMicrotasks();
      expect(store.state, same(settled));
      expect(storage.changes.last, same(ActivityChanges.none));
    });
  });

  test('a since page whose only rows its own removals drop again changes '
      'nothing', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1));
      final store = open();
      store.sync();
      async.flushMicrotasks();
      final settled = store.state;
      final saves = storage.saves;
      // A thread of a conversation the same page removes, never held.
      relay.queued.add(
        http.Response(
          jsonEncode({
            'rows': [threadRow(hex('a'), 'random', at: 1)],
            'removed': [
              {'kind': 'channel', 'id': 'random'},
            ],
            'marker': '9.0',
          }),
          200,
        ),
      );
      store.sync();
      async.flushMicrotasks();
      expect(store.state, same(settled));
      expect(storage.saves, saves);
    });
  });

  test('a saved list that fails to load means page one', () async {
    final store = ActivityStore(
      awaitCarryover: false,
      read: client().activity,
      write: client().readState,
      storage: _FailingStorage(),
      flags: flags,
    );
    addTearDown(store.dispose);
    relay.put(channelRow('general', at: 1));
    await store.sync();
    expect(relay.requests.single.url.query, 'limit=500');
    expect(store.state.status, ActivityStatus.ready);
  });

  test('clear while the saved list loads keeps it from showing', () async {
    storage.saved = SavedActivity(
      rows: [parseActivityRow(channelRow('general', at: 1))!],
      marker: '1.0',
    );
    final store = open();
    store.clear();
    await store.loaded;
    expect(store.state.rows, isEmpty);
    expect(store.state.status, ActivityStatus.empty);
  });

  test('dispose closes the storage', () {
    open().dispose();
    expect(storage.closed, isTrue);
  });
}

class _FailingStorage extends MemoryActivityStorage {
  @override
  Future<SavedActivity?> load() async => throw StateError('disk');
}

/// Open, except for the one read numbered [closedOnRead].
class _BlinkingGate extends ChangeNotifier implements ValueListenable<bool> {
  int reads = 0;
  int? closedOnRead;

  @override
  bool get value => ++reads != closedOnRead;
}

/// Jitter at its top, so each wait is the whole backoff.
class _TopRandom implements math.Random {
  @override
  double nextDouble() => 1 - 1e-9;

  @override
  bool nextBool() => true;

  @override
  int nextInt(int max) => max - 1;
}

/// A saved list whose saves fail on demand.
class _SaveFailingStorage extends MemoryActivityStorage {
  bool failSaves = false;

  @override
  void save(SavedActivity value, {ActivityChanges? changes}) {
    if (failSaves) throw StateError('disk full');
    super.save(value, changes: changes);
  }
}

/// A saved list whose load waits for [release], as a slow disk does.
class _SlowLoadStorage extends MemoryActivityStorage {
  _SlowLoadStorage(super.saved) : _held = saved;

  final SavedActivity? _held;
  final _gate = Completer<void>();

  void release() => _gate.complete();

  @override
  Future<SavedActivity?> load() async {
    await _gate.future;
    return closed ? null : _held;
  }
}

const _allFlags = ActivityFlags(mutesMoved: true, carried: true, healed: true);
