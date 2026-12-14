import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';

import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:fake_async/fake_async.dart';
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

  ActivityStore open({math.Random? random}) {
    final store = ActivityStore(
      read: client().activity,
      storage: PrefsActivityStorage(prefs, key),
      random: random,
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
      final store = open();
      store.sync();
      async.flushMicrotasks();
      expect(store.state.status, ActivityStatus.ready);

      relay.queued.add(http.Response('{"rows":[{"kind":"channel"}]}', 200));
      store.sync();
      async.flushMicrotasks();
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
        // Nothing goes early: a sync asked for during the wait is a no-op.
        store.sync();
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
      final cold = ActivityStore(
        read: BuzzV1Client(
          relayOrigin: Uri.parse(_relayUrl),
          nsec: _keys.nsec,
          pubkey: _keys.public,
          http: RelayHttpQueryClient(client: fresh.client),
        ).activity,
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
