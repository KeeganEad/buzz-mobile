import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';

import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart'
    show HostedRequestExpired;
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBuzzV1Relay relay;
  late MemoryActivityStorage storage;

  setUp(() {
    storage = MemoryActivityStorage();
    relay = FakeBuzzV1Relay(pubkey: _keys.public);
  });

  BuzzV1Client client() => BuzzV1Client(
    relayOrigin: Uri.parse(_relayUrl),
    nsec: _keys.nsec,
    pubkey: _keys.public,
    http: RelayHttpQueryClient(client: relay.client),
  );

  ActivityStore open({math.Random? random, ActivityRead? read}) {
    final store = ActivityStore(
      read: read ?? client().activity,
      storage: storage,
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

  for (final clear in [false, true]) {
    for (final resume in [false, true]) {
      test(
        'late reset after ${clear ? "clear" : "dispose"} stops before auth (resume: $resume)',
        () async {
          final started = Completer<void>();
          final response = Completer<ActivityPage>();
          var calls = 0;
          if (!resume) storage.saved = SavedActivity(rows: [], marker: '1.0');
          relay
            ..pageSize = 1
            ..put(channelRow('one', at: 1))
            ..put(channelRow('two', at: 2));
          late ActivityStore store;
          store = open(
            read: ({since, before}) {
              calls++;
              if (since == null) {
                if (before == null) store.pause();
                return client().activity(before: before);
              }
              if (!started.isCompleted) started.complete();
              return response.future;
            },
          );
          if (resume) {
            await store.sync();
            store.unpause();
          }
          final work = store.sync();
          await started.future;
          final prior = calls;
          if (clear) {
            store.clear();
          } else {
            store.dispose();
          }
          response.complete(
            const ActivityPage(rows: [], removed: [], reset: true),
          );
          await work;
          expect(calls, prior);
        },
      );
    }
  }

  test('page one needs both marker and totals before publication', () async {
    final store = open();
    for (final body in [
      '{"rows":[],"totals":{"channel":0,"dm":0,"solo":0,"thread":0,"mention":0}}',
      '{"rows":[],"marker":"2.0"}',
    ]) {
      relay.queued.add(http.Response(body, 200));
      await store.sync();
      expect(store.state.status, ActivityStatus.failed);
      expect(storage.saved, isNull);
    }
  });

  test(
    'a rejected saved marker refills once and keeps good rows until a complete page',
    () async {
      storage.saved = SavedActivity(
        rows: [parseActivityRow(channelRow('cached', at: 1))!],
        marker: '3.0',
      );
      final store = open();
      relay.queued.addAll([
        http.Response('{"error":{"code":"invalid_request"}}', 400),
        http.Response('{"rows":[],"marker":"2.0"}', 200),
      ]);
      await store.sync();
      expect(store.state.status, ActivityStatus.stale);
      expect(store.state.rows.keys, {'channel:cached'});
      expect(storage.saved!.marker, isEmpty);
      expect(relay.requests.map((r) => r.url.queryParameters['since']), [
        '3.0',
        null,
      ]);
      relay.put(channelRow('fresh', at: 2));
      await store.sync();
      expect(store.state.status, ActivityStatus.ready);
      expect(store.state.rows.keys, {'channel:fresh'});
      expect(storage.saved!.marker, relay.marker);
    },
  );

  test(
    'unusable marker on disk skips since and bounds recovery to one refill',
    () async {
      storage.saved = SavedActivity(rows: [], marker: '.');
      final store = open();
      await store.sync();
      expect(relay.requests.single.url.query, 'limit=500');
      for (final code in [400, 401, 403]) {
        relay.queued.add(http.Response('', code));
        await store.sync();
      }
      for (var i = 0; i < 2; i++) {
        relay.queued.add(
          http.Response('{"error":{"code":"invalid_request"}}', 400),
        );
        await store.sync();
      }
      expect(
        relay.requests.where((r) => r.url.query == 'limit=500'),
        hasLength(2),
      );
      expect(store.state.status, ActivityStatus.stale);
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

  test('eviction delegates ranking and breaks timestamp ties by key', () async {
    String threadId(int i) => i.toRadixString(16).padLeft(64, '0');
    for (var i = 0; i < maxActivitySavedRows; i++) {
      relay.put(threadRow(threadId(i), 'c', at: i == 3000 ? 2999 : i));
    }
    final store = open();
    await store.sync();
    // Overflow across multiple deltas discards the oldest rows.
    final previous = debugRunBuzzV1Decode;
    addTearDown(() => debugRunBuzzV1Decode = previous);
    var rankings = 0;
    debugRunBuzzV1Decode = <T>(T Function() work) async {
      if (T == List<String>) {
        rankings++;
        return previous(work);
      }
      return previous(work);
    };
    for (var i = 0; i < 6; i++) {
      for (var j = 0; j < 500; j++) {
        relay.put(channelRow('new-$i-$j', at: maxActivitySavedRows + i));
      }
      await store.sync();
    }
    expect(rankings, 1);
    expect(store.state.rows, hasLength(maxActivitySavedRows));
    expect(store.state.rows, contains('channel:new-5-499'));
    // The 3,000 new rows split the tie at the eviction cutoff.
    expect(store.state.rows, contains('thread:${threadId(2999)}'));
    expect(store.state.rows, isNot(contains('thread:${threadId(3000)}')));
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
            for (var i = 0; i < 999; i++) {'kind': 'channel', 'id': 'x$i'},
            {'kind': 'channel', 'id': 'c0'},
          ],
          'marker': relay.marker,
        }),
        200,
      ),
    );
    await store.sync();
    expect(store.state.rows, hasLength(maxActivitySavedRows - 100));
    // Overflow across multiple deltas discards the oldest rows.
    for (var i = 0; i < 6; i++) {
      for (var j = 0; j < 500; j++) {
        relay.put(channelRow('new-$i-$j', at: maxActivitySavedRows + i));
      }
      await store.sync();
    }
    expect(
      store.state.rows.length,
      lessThanOrEqualTo(maxActivitySavedRows * 1.25),
    );
    expect(store.state.rows, contains('channel:new-5-499'));
  });

  test(
    'a refused first read is distinguishable from an unloaded list',
    () async {
      relay.queued.add(http.Response('', 403));
      final store = open();
      await store.loaded;
      expect(store.state.status, ActivityStatus.empty);
      await store.sync();
      expect(store.state.status, ActivityStatus.failed);
      expect(store.retryAt, isNull);
      await store.sync();
      expect(store.state.status, ActivityStatus.ready);
    },
  );

  test('a late rate limit still protects the next read after refusal', () {
    fakeAsync((a) {
      final pending = Completer<ActivityPage>();
      var calls = 0;
      final store = open(
        read: ({since, before}) {
          if (++calls == 1) return pending.future;
          return client().activity();
        },
      );
      store.sync();
      a.flushMicrotasks();
      store.requestFailed(const BuzzV1Exception(403));
      pending.completeError(
        const BuzzV1Exception(429, retryAfter: Duration(seconds: 30)),
      );
      a.flushMicrotasks();
      store.sync();
      a.elapse(const Duration(seconds: 29));
      expect(calls, 1);
      a.elapse(const Duration(seconds: 1));
      expect(calls, 2);
    });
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
      expect(store.state.status, ActivityStatus.failed);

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
      expect(store.state.status, ActivityStatus.failed);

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

  test('syncs asked before the read goes out share it; one asked while it '
      'runs gets one more', () async {
    relay.put(channelRow('general', at: 1));
    final gate = Completer<void>();
    final queries = <String>[];
    final store = ActivityStore(
      read: ({since, before}) async {
        queries.add(since == null ? 'page' : 'since');
        await gate.future;
        return client().activity(since: since, before: before);
      },
      storage: storage,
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
    final cold = ActivityStore(
      read: BuzzV1Client(
        relayOrigin: Uri.parse(_relayUrl),
        nsec: _keys.nsec,
        pubkey: _keys.public,
        http: RelayHttpQueryClient(client: fresh.client),
      ).activity,
      storage: MemoryActivityStorage(),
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
      final initial = open();
      initial.sync();
      async.flushMicrotasks();
      initial.dispose();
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
        read: ({since, before}) async {
          final page = await client().activity(since: since, before: before);
          if (clearOnRead) {
            clearOnRead = false;
            store.clear();
          }
          return page;
        },
        storage: storage,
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
      expect(store.state.status, ActivityStatus.failed);
      expect(relay.requests.map((r) => r.url.query), [
        'limit=500',
        'limit=500&before=1',
      ]);

      relay.failAfter(2, http.Response('', 503));
      async.elapse(store.retryAt!.difference(clock.now()));
      expect(relay.requests.map((r) => r.url.query).skip(2), [
        'limit=500&before=1',
        'limit=500&before=2',
        'since=4.0',
      ]);
      expect(store.state.status, ActivityStatus.failed);
      expect(storage.saved, isNull);

      relay.remove('channel', 'random');
      async.elapse(store.retryAt!.difference(clock.now()));
      expect(relay.requests.skip(5).map((r) => r.url.query), ['since=4.0']);
      expect(storage.saved!.marker, relay.marker);
      expect(store.state.status, ActivityStatus.ready);
      expect(store.state.rows.keys, {'channel:general', 'dm:dm1'});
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
        read: ({since, before}) async {
          reads++;
          throw failure;
        },
        storage: storage,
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

      relay.put(channelRow('general', at: 5));
      store
        ..unpause()
        ..sync();
      async.flushMicrotasks();
      expect(relay.requests.map((r) => r.url.query).skip(2), [
        'limit=500&before=2',
        'since=4.0',
      ]);
      expect(store.state.status, ActivityStatus.ready);
      expect(store.state.rows['channel:general']!.at, 5);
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
      read: client().activity,
      storage: _FailingStorage(),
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

  test('disposing during the initial load prevents the first read', () async {
    final store = open();
    final work = store.sync();
    store.dispose();
    await work;
    expect(relay.requests, isEmpty);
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

/// Jitter at its top, so each wait is the whole backoff.
class _TopRandom implements math.Random {
  @override
  double nextDouble() => 1 - 1e-9;

  @override
  bool nextBool() => true;

  @override
  int nextInt(int max) => max - 1;
}
