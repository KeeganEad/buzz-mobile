import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:math' as math;

import 'package:clock/clock.dart';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_buzz_v1_relay.dart';

// A BIP-340 test vector key, not anyone's account.
final _keys = nostr.Keys(
  'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
);
const _relayUrl = 'https://relay.example.org';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBuzzV1Relay relay;
  late SharedPreferences prefs;
  final key = activityStorageKey(_keys.public, _relayUrl);

  setUp(() async {
    debugSimulateProcessRestart();
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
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
  }) {
    final store = ActivityStore(
      read: client().activity,
      write: client().readState,
      storage: PrefsActivityStorage(prefs, key),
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
      // Saved with no message text, under one key per person and relay.
      final saved = prefs.getString(key)!;
      expect(saved, isNot(contains('hello')));
      expect(jsonDecode(saved)['marker'], relay.marker);
      first.dispose();

      final markerAtClose = relay.marker;
      relay
        ..put(channelRow('random', at: 40, unread: true))
        ..remove('channel', 'general');
      final second = open();
      // The saved list shows before any request.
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

  test('a list too large to save is not saved; the next start reads page '
      'one', () async {
    for (var i = 0; i < 5; i++) {
      relay.put(channelRow('c$i', at: i));
    }
    final store = ActivityStore(
      read: client().activity,
      write: client().readState,
      storage: PrefsActivityStorage(prefs, key, maxBytes: 1000),
    );
    addTearDown(store.dispose);
    await store.sync();

    expect(store.state.rows, hasLength(5));
    expect(prefs.getString(key), isNull);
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

  test(
    'concurrent syncs share one read, plus one more when asked meanwhile',
    () async {
      relay.put(channelRow('general', at: 1));
      final store = open();
      final a = store.sync();
      final b = store.sync();
      final c = store.sync();
      await Future.wait([a, b, c]);
      expect(relay.requests.map((r) => r.url.query), [
        'limit=500',
        'since=${relay.marker}',
      ]);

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
        read: freshClient.activity,
        write: freshClient.readState,
        storage: PrefsActivityStorage(prefs, 'other'),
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
    },
  );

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
    final saved = prefs.getString(key);
    var notified = 0;
    store.addListener(() => notified++);

    await store.sync();
    expect(relay.requests.last.url.query, startsWith('since='));
    expect(notified, 0);
    expect(store.state, same(settled));
    expect(prefs.getString(key), saved);

    relay.put(channelRow('general', at: 2));
    await store.sync();
    expect(notified, 1);
    expect(store.state.rows['channel:general']!.at, 2);
  });
  test('a marker that moved with nothing new is saved once a run, then '
      'daily', () {
    fakeAsync((async) {
      String? savedMarker() =>
          (jsonDecode(prefs.getString(key)!) as Map)['marker'] as String?;
      void queueEmpty(String marker) => relay.queued.add(
        http.Response(
          jsonEncode({'rows': [], 'removed': [], 'marker': marker}),
          200,
        ),
      );

      relay.put(channelRow('general', at: 1));
      open().sync();
      async.flushMicrotasks();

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

      final saved = jsonDecode(prefs.getString(key)!) as Map;
      expect(saved['marker'], '60.0');
    });
  });

  test(
    'clear forgets the saved list, and a read in flight is dropped',
    () async {
      relay.put(channelRow('general', at: 1));
      final store = open();
      await store.sync();
      expect(prefs.getString(key), isNotNull);

      final reading = store.sync();
      store.clear();
      await reading;

      expect(store.state.rows, isEmpty);
      expect(store.state.status, ActivityStatus.empty);
      expect(prefs.getString(key), isNull);

      // A page-one fill cleared midway stops paging.
      relay
        ..pageSize = 1
        ..put(channelRow('random', at: 2))
        ..put(channelRow('dm1', at: 3, kind: 'dm'))
        ..requests.clear();
      final filling = store.sync();
      store.clear();
      await filling;
      expect(relay.requests, hasLength(1));
      expect(store.state.rows, isEmpty);
    },
  );

  test('an unreadable or older saved list means page one', () async {
    for (final saved in ['not json', '{"v":0,"marker":"1.0","rows":[]}']) {
      await prefs.setString(key, saved);
      final store = open();
      expect(store.state.status, ActivityStatus.empty);
    }
  });

  test('the mutes, carryover and heal flags load unset from an older record, '
      'are kept '
      'through an access change and a list too large to save, and go with the '
      'record when the community is removed', () async {
    Object? saved() => jsonDecode(prefs.getString(key)!);
    await prefs.setString(
      key,
      jsonEncode({'v': 1, 'marker': '1.0', 'rows': [], 'totals': null}),
    );
    final older = open();
    expect(older.state.status, ActivityStatus.ready);
    expect(
      [older.carriedBefore, older.mutesMoved, older.carried, older.healed],
      [false, false, false, false],
    );

    relay.put(channelRow('general', at: 1));
    await older.sync();
    older.settleMutes();
    expect(saved(), containsPair('mutesMoved', true));
    older.settleCarryover();
    older.settleHeal();
    // Settled in this start: only the next start sees the carryover as done.
    expect(
      [older.carriedBefore, older.carried, older.healed],
      [false, true, true],
    );
    expect(saved(), containsPair('marker', relay.marker));
    expect(saved(), containsPair('healed', true));

    older.clear();
    expect(saved(), {
      'v': 1,
      'mutesMoved': true,
      'carried': true,
      'healed': true,
    });
    debugSimulateProcessRestart();
    final restarted = open();
    expect(restarted.state.status, ActivityStatus.empty);
    expect(
      [restarted.mutesMoved, restarted.carriedBefore, restarted.healed],
      [true, true, true],
    );

    for (var i = 0; i < 5; i++) {
      relay.put(channelRow('c$i', at: i));
    }
    final large = ActivityStore(
      read: client().activity,
      write: client().readState,
      storage: PrefsActivityStorage(prefs, key, maxBytes: 1000),
    );
    addTearDown(large.dispose);
    await large.sync();
    expect(large.state.rows, hasLength(6));
    expect(saved(), {
      'v': 1,
      'mutesMoved': true,
      'carried': true,
      'healed': true,
    });

    // Removing the community or account is what runs them again.
    await removeOrphanActivityLists(prefs, {});
    expect(prefs.getString(key), isNull);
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
        SharedPreferences.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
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

        expect(prefs.getString(key), isNull, reason: '$status');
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

        // An unknown mark whose target a later one settled stays unknown:
        // sending it again would undo that one. Another target is resent.
        List<IntentOutcome>? crossed;
        relay.queued.add(answer(['unknown', 'unknown', 'applied']));
        store
            .send([
              ReadIntent.markUnread('general', messageId: hex('7')),
              ReadIntent.markThrough('random', hex('8')),
              mark(9),
            ])
            .then((o) => crossed = o);
        async.elapse(const Duration(minutes: 1));
        expect(crossed, [
          IntentOutcome.unknown,
          IntentOutcome.applied,
          IntentOutcome.applied,
        ]);
        expect(posts().skip(5), [
          [hex('7'), hex('8'), hex('9')],
          [hex('8')],
        ]);

        // Only a later intent of a kind that would be undone counts: a mark
        // leaves an unknown mute to resend, and a single read leaves an
        // unknown mark. A later mute still settles an earlier one.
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
        final kinds = <List<IntentOutcome>>[];
        for (final job in [
          [ReadIntent.setState('general', muted: true), mark(10)],
          [mark(11), ReadIntent.markRead('general', hex('12'))],
          [
            ReadIntent.setState('general', muted: true),
            ReadIntent.setState('general', muted: false),
          ],
        ]) {
          relay.queued.add(answer(['unknown', 'applied']));
          store.send(job).then(kinds.add);
          async.elapse(const Duration(minutes: 1));
        }
        expect(sentSince(before), [
          'set_state muted, mark_through ${hex('10')}',
          'set_state muted',
          'mark_through ${hex('11')}, mark_read ${hex('12')}',
          'mark_through ${hex('11')}',
          'set_state muted, set_state default',
        ]);
        expect(kinds, [
          [IntentOutcome.applied, IntentOutcome.applied],
          [IntentOutcome.applied, IntentOutcome.applied],
          [IntentOutcome.unknown, IntentOutcome.applied],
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

    test('a store callback that throws neither strands the head job nor '
        'sends settled marks again', () async {
      relay.put(channelRow('general', at: 1, unread: true));
      final storage = _FailingStorage(PrefsActivityStorage(prefs, key));
      final store = ActivityStore(
        read: client().activity,
        write: client().readState,
        storage: storage,
        awaitCarryover: false,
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
      expect(prefs.getString(key), isNull);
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
class _FailingStorage implements ActivityStorage {
  _FailingStorage(this._inner);

  final ActivityStorage _inner;
  bool failSaves = false;

  @override
  Object? load() => _inner.load();

  @override
  void save(Object value) {
    if (failSaves) throw StateError('disk full');
    _inner.save(value);
  }

  @override
  String get scope => _inner.scope;

  @override
  void clear() => _inner.clear();
}
