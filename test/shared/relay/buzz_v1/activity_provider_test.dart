import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:buzz/features/activity/inbox_local_state_provider.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_carryover.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart' show savedPrefsProvider;
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_buzz_v1_relay.dart';

// A BIP-340 test vector key, not anyone's account.
final _keys = nostr.Keys(
  'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBuzzV1Relay relay;
  late Map<String, SavedActivity> saved;
  late SharedPreferences prefs;
  late _Lifecycle lifecycle;
  late _Session session;
  late _Config config;
  late _Settled settled;
  late _CarrySource carry;
  late Map<String, int> ownReads;
  late List<Uri> discovered;
  late int transports;
  late bool failNextTransport;
  Object? advertised;
  Completer<void>? discoveryHold;
  bool Function()? lastCanSend;
  bool Function()? discoveryCanSend;

  setUp(() async {
    // Each test's carryover settles at once; a later one starts afresh.
    debugSimulateProcessRestart();
    saved = {};
    // Only the Inbox's marks are kept here, which the heal reads.
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    relay = FakeBuzzV1Relay(pubkey: _keys.public)
      ..put(channelRow('general', at: 1, unread: true));
    lifecycle = _Lifecycle();
    session = _Session();
    config = _Config(_keys.nsec);
    settled = _Settled();
    carry = _CarrySource();
    ownReads = {};
    discovered = [];
    transports = 0;
    failNextTransport = false;
    advertised = true;
    discoveryHold = null;
    addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
  });

  ProviderContainer start({bool enabled = true}) {
    BuzzV1ActivitySwitch.debugEnabledOverride = enabled;
    final container = ProviderContainer(
      overrides: [
        buzzV1ActivityStorageProvider.overrideWithValue(
          (key) => _SharedStorage(saved, key),
        ),
        savedPrefsProvider.overrideWithValue(prefs),
        relayConfigProvider.overrideWith(() => config),
        appLifecycleProvider.overrideWith(() => lifecycle),
        relaySessionProvider.overrideWith(() => session),
        nipRsSettledProvider.overrideWith((ref) => ref.watch(_settledProvider)),
        _settledProvider.overrideWith(() => settled),
        readStateProvider.overrideWith(() => _ReadState(() => ownReads)),
        buzzV1CarrySourceProvider.overrideWithValue(carry),
        buzzV1CarryChangesProvider.overrideWith((ref) => null),
        buzzV1RandomProvider.overrideWithValue(_TopRandom()),
        buzzV1DiscoveryProvider.overrideWithValue((origin, {canSend}) async {
          discovered.add(origin);
          discoveryCanSend = canSend;
          // The answer is the relay's as of this call, however long it takes.
          final answer = advertised;
          await discoveryHold?.future;
          if (answer is bool) return answer;
          throw answer!;
        }),
        hostedHttpClientFactoryProvider.overrideWithValue(({
          HttpTraffic traffic = HttpTraffic.api,
          bool Function()? canSend,
        }) {
          transports++;
          lastCanSend = canSend;
          if (failNextTransport) {
            failNextTransport = false;
            throw StateError('no transport');
          }
          return relay.client;
        }),
      ],
    );
    addTearDown(container.dispose);
    // Held as the app root holds them.
    container
      ..listen(appLifecycleProvider, (_, _) {})
      ..listen(relaySessionProvider, (_, _) {})
      ..listen(buzzV1ActivityProvider, (_, _) {});
    return container;
  }

  List<String> queries() => [for (final r in relay.requests) r.url.query];

  test('built without the switch it sends nothing, ever', () async {
    final container = start(enabled: false);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    lifecycle.set(AppLifecycleState.resumed);
    session.set(SessionStatus.reconnecting);
    session.set(SessionStatus.connected);
    await container.read(buzzV1ActivityProvider.notifier).syncActivity();
    await pumpEventQueue();

    expect(container.read(buzzV1ActivityProvider), isNull);
    expect(discovered, isEmpty);
    expect(transports, 0);
    expect(relay.requests, isEmpty);
    expect(saved, isEmpty);
  });

  test('the relay client sends only while the store is not paused, so a '
      'request waiting on sign-in when the app leaves is dropped', () async {
    start();
    await pumpEventQueue();
    final canSend = lastCanSend!;
    expect(canSend(), isTrue);
    lifecycle.set(AppLifecycleState.paused);
    expect(canSend(), isFalse);
    lifecycle.set(AppLifecycleState.resumed);
    expect(canSend(), isTrue);
  });

  test('the relay client holds a request waiting on sign-in while a wait the '
      'relay asked for runs', () {
    fakeAsync((async) {
      final container = start();
      settled.set(true);
      async.flushMicrotasks();
      final canSend = lastCanSend!;
      relay.queuedWrites.add(
        http.Response(
          '{"error":{"code":"rate_limited","request_id":"r1"}}',
          429,
          headers: {'retry-after': '60'},
        ),
      );
      container.read(buzzV1ActivityProvider.notifier).sendReadState([
        ReadIntent.markThrough('general', hex('1')),
      ]);
      async.flushMicrotasks();
      expect(canSend(), isFalse);
      async.elapse(const Duration(seconds: 61));
      expect(canSend(), isTrue);
    });
  });

  test('a relay without buzz_v1 gets only its NIP-11 read', () async {
    advertised = false;
    final container = start();
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    lifecycle.set(AppLifecycleState.resumed);
    await container.read(buzzV1ActivityProvider.notifier).syncActivity();
    await pumpEventQueue();

    expect(discovered, [Uri.parse('https://relay.example.org')]);
    expect(container.read(buzzV1ActivityProvider), isNull);
    expect(transports, 0);
    expect(relay.requests, isEmpty);
  });

  test('start fills the list; resume and syncActivity read since', () async {
    final container = start();
    await pumpEventQueue();

    final state = container.read(buzzV1ActivityProvider)!;
    expect(state.status, ActivityStatus.ready);
    expect(state.rows.keys, {'channel:general'});
    expect(queries(), ['limit=500']);

    // Control Center or a system alert never left the foreground.
    lifecycle.set(AppLifecycleState.inactive);
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(queries(), hasLength(1));

    lifecycle.set(AppLifecycleState.paused);
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    relay.put(channelRow('random', at: 2));
    await container.read(buzzV1ActivityProvider.notifier).syncActivity();

    expect(queries(), hasLength(3));
    expect(queries().skip(1), everyElement(startsWith('since=')));
    expect(
      container.read(buzzV1ActivityProvider)!.rows.keys,
      containsAll(['channel:general', 'channel:random']),
    );
    expect(discovered, hasLength(1));
  });

  test('a reconnect reads since after a random wait of up to 10 s', () {
    fakeAsync((async) {
      start();
      async.flushMicrotasks();
      expect(queries(), ['limit=500']);

      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      expect(queries(), hasLength(1));

      // The wait is drawn up to 10 s; here at its top.
      async.elapse(const Duration(milliseconds: 9999));
      expect(queries(), hasLength(1));
      async.elapse(const Duration(milliseconds: 1));
      expect(queries(), hasLength(2));
      expect(queries().last, startsWith('since='));
    });
  });

  test('discovery that failed offline runs again on the first connect', () {
    fakeAsync((async) {
      session.status = SessionStatus.connecting;
      advertised = Exception('offline');
      start();
      async.flushMicrotasks();
      expect(discovered, hasLength(1));
      expect(relay.requests, isEmpty);

      advertised = true;
      session.set(SessionStatus.connected);
      async.flushMicrotasks();

      expect(discovered, hasLength(2));
      expect(queries(), ['limit=500']);
    });
  });

  test('discovery that failed while connected runs again by itself', () {
    fakeAsync((async) {
      advertised = Exception('timeout');
      start();
      async.flushMicrotasks();
      expect(discovered, hasLength(1));

      // 5 s, plus the top of its quarter of jitter.
      async.elapse(const Duration(milliseconds: 6249));
      expect(discovered, hasLength(1));
      async.elapse(const Duration(milliseconds: 1));
      expect(discovered, hasLength(2));
      // Still failing: the next wait doubles.
      async.elapse(const Duration(milliseconds: 12499));
      expect(discovered, hasLength(2));
      advertised = true;
      async.elapse(const Duration(milliseconds: 1));
      expect(discovered, hasLength(3));
      expect(queries(), ['limit=500']);
    });
  });

  test('discovery reads NIP-11 through the hosted relay client, which checks '
      'canSend as the request goes out', () async {
    final seen = <http.BaseRequest>[];
    bool Function()? given;
    final container = ProviderContainer(
      overrides: [
        hostedHttpClientFactoryProvider.overrideWithValue(({
          HttpTraffic traffic = HttpTraffic.api,
          bool Function()? canSend,
        }) {
          given = canSend;
          return MockClient((request) async {
            seen.add(request);
            return http.Response(
              jsonEncode({
                'buzz_v1': {'version': 2, 'base_path': '/buzz/v1'},
              }),
              200,
            );
          });
        }),
      ],
    );
    addTearDown(container.dispose);

    final discover = container.read(buzzV1DiscoveryProvider);
    bool sending() => true;
    expect(
      await discover(Uri.parse('https://relay.example.org'), canSend: sending),
      isTrue,
    );
    expect(given, same(sending));
    expect(seen.single.url, Uri.parse('https://relay.example.org/'));
    expect(seen.single.headers['Accept'], 'application/nostr+json');
  });

  test('a relay that lacked buzz_v1 is asked again after it reconnects', () {
    fakeAsync((async) {
      advertised = false;
      start();
      async.flushMicrotasks();
      expect(discovered, hasLength(1));

      advertised = true;
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));

      expect(discovered, hasLength(2));
      expect(queries(), ['limit=500']);
    });
  });

  test(
    'a relay address that is not http(s) leaves relay unreads off',
    () async {
      final container = start();
      await pumpEventQueue();
      relay.requests.clear();
      discovered.clear();

      config.switchTo('ftp://relay.example.org');
      expect(container.read(buzzV1ActivityProvider), isNull);
      await container.read(buzzV1ActivityProvider.notifier).syncActivity();
      await pumpEventQueue();
      expect(discovered, isEmpty);
      expect(relay.requests, isEmpty);
    },
  );

  test('a store that failed to open opens on the next trigger', () async {
    failNextTransport = true;
    final container = start();
    await pumpEventQueue();
    expect(container.read(buzzV1ActivityProvider), isNull);
    expect(relay.requests, isEmpty);

    await container.read(buzzV1ActivityProvider.notifier).syncActivity();
    await pumpEventQueue();
    expect(
      container.read(buzzV1ActivityProvider)!.status,
      ActivityStatus.ready,
    );
    expect(queries(), ['limit=500']);
  });

  test('marks wait for NIP-RS to settle, then go to the relay', () async {
    final container = start();
    await pumpEventQueue();
    final notifier = container.read(buzzV1ActivityProvider.notifier);

    final sent = notifier.sendReadState([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();
    expect(relay.requests.where((r) => r.method == 'POST'), isEmpty);

    settled.set(true);
    expect(await sent, [IntentOutcome.applied]);
    expect(relay.intents, hasLength(1));
  });

  test(
    'the heal runs from the binding once the list answered and NIP-RS '
    'settled, from this device\'s own reads and not past its Inbox marks',
    () async {
      final key = activityStorageKey(_keys.public, 'https://relay.example.org');
      // Kept in preferences, as an earlier start that carried left them.
      final steps = 'buzz-v1-activity-steps.v1:$key';
      await prefs.setStringList(steps, ['carried']);
      relay
        ..put(channelRow('news', at: 1, unread: true))
        ..put(channelRow('held', at: 1, unread: true))
        ..put(channelRow('unread-elsewhere', at: 1, unread: true))
        ..put({
          ...threadRow(hex('a'), 'general', at: 1, unread: true),
          'preview': {'id': hex('e'), 'pubkey': hex('b'), 'created_at': 1},
        });
      ownReads = {
        'general': 5,
        'news': 5,
        'held': 5,
        threadContextKey(hex('a')): 5,
      };
      fakeAsync((async) {
        final container = start();
        async.flushMicrotasks();
        final inbox = container.read(inboxLocalStateProvider.notifier)
          ..markUnread(['item'], baseline: 0, scope: 'held');
        // A thread's Inbox mark is on its thread scope, not its channel's.
        inbox.markUnread(
          ['reply'],
          baseline: 0,
          scope: threadContextKey(hex('a')),
        );
        async.elapse(const Duration(seconds: 20));
        expect(relay.intents, isEmpty, reason: 'NIP-RS has not settled');

        settled.set(true);
        async.flushMicrotasks();
        // Settling is a trigger; the jitter (here at its top) comes first.
        async.elapse(const Duration(seconds: 9));
        expect(relay.intents, isEmpty);
        async.elapse(const Duration(seconds: 1));
        expect(relay.intents.map((i) => (i as Map)['target']), [
          {'channel_id': 'general'},
          {'channel_id': 'news'},
        ]);
        expect(prefs.getStringList(steps), ['carried', 'healed']);
      });
    },
  );

  test(
    'the heal follows NIP-RS live: while it reloads, the heal waits',
    () async {
      final key = activityStorageKey(_keys.public, 'https://relay.example.org');
      await prefs.setStringList('buzz-v1-activity-steps.v1:$key', ['carried']);
      relay.put(channelRow('news', at: 1, unread: true));
      ownReads = {'news': 5};
      fakeAsync((async) {
        start();
        // The list answers first.
        async.elapse(const Duration(seconds: 20));
        // Settled for a moment (a tick, so the provider passes it on), then
        // reloading before the heal's jitter is up.
        settled.set(true);
        async.elapse(const Duration(milliseconds: 1));
        settled.set(false);
        async.elapse(const Duration(seconds: 20));
        expect(relay.intents, isEmpty, reason: 'NIP-RS is reloading');

        settled.set(true);
        async.elapse(const Duration(seconds: 10));
        expect(relay.intents.map((i) => (i as Map)['target']), [
          {'channel_id': 'news'},
        ]);
      });
    },
  );

  test('a refusal of the list read asks discovery again, and a relay that '
      'dropped buzz_v1 goes dark', () {
    fakeAsync((async) {
      final container = start();
      async.flushMicrotasks();
      final listKey = activityStorageKey(
        _keys.public,
        'https://relay.example.org',
      );
      expect(saved[listKey], isNotNull);

      void foreground() {
        lifecycle.set(AppLifecycleState.paused);
        lifecycle.set(AppLifecycleState.resumed);
        async.flushMicrotasks();
      }

      // Still advertised: the list stays, stale, for the next read.
      relay.queued.add(http.Response('', 403));
      foreground();
      expect(discovered, hasLength(2));
      expect(
        container.read(buzzV1ActivityProvider)!.status,
        ActivityStatus.stale,
      );

      // A discovery that can't answer is asked again by the next trigger.
      advertised = Exception('offline');
      relay.queued.add(http.Response('', 403));
      foreground();
      expect(discovered, hasLength(3));
      advertised = false;
      foreground();
      expect(discovered, hasLength(4));

      // No longer advertised: nothing stale lingers, and nothing is read.
      expect(container.read(buzzV1ActivityProvider), isNull);
      expect(saved[listKey], isNull);
      final requests = relay.requests.length;
      foreground();
      expect(relay.requests, hasLength(requests));
      List<IntentOutcome>? outcomes;
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((value) => outcomes = value);
      async.flushMicrotasks();
      expect(outcomes, [IntentOutcome.unknown]);

      // It may come back at the next reconnect.
      advertised = true;
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(container.read(buzzV1ActivityProvider)!.rows.keys, {
        'channel:general',
      });
    });
  });

  test('once NIP-RS has settled, a later failed read does not hold marks '
      'again', () async {
    final container = start();
    await pumpEventQueue();
    final notifier = container.read(buzzV1ActivityProvider.notifier);
    settled.set(true);
    await pumpEventQueue();
    expect(
      await notifier.sendReadState([
        ReadIntent.markThrough('general', hex('1')),
      ]),
      [IntentOutcome.applied],
    );

    settled.set(false);
    await pumpEventQueue();
    expect(
      await notifier.sendReadState([ReadIntent.markThrough('news', hex('2'))]),
      [IntentOutcome.applied],
    );
    expect(relay.intents, hasLength(2));
  });

  test('the carryover follows NIP-RS live: while it reloads, nothing is '
      'carried from what it shows', () async {
    carry.mutes = null;
    final container = start();
    await pumpEventQueue();
    final notifier = container.read(buzzV1ActivityProvider.notifier);
    settled.set(true);
    await pumpEventQueue();
    settled.set(false);
    await pumpEventQueue();

    carry
      ..mutes = {}
      ..carryInputs = const CarryInputs(
        contexts: {},
        overridden: {},
        channels: [CarryChannel(id: 'general', dm: false, rowUnread: true)],
      );
    await notifier.syncActivity();
    await pumpEventQueue();
    expect(relay.intents, isEmpty, reason: 'NIP-RS is reloading');

    carry.carryInputs = const CarryInputs(
      contexts: {'general': 5},
      overridden: {},
      channels: [CarryChannel(id: 'general', dm: false, rowUnread: true)],
    );
    settled.set(true);
    await pumpEventQueue();
    expect(relay.intents, [
      {
        'type': 'carry_unread',
        'target': {'channel_id': 'general'},
      },
    ]);
  });

  test(
    'a write that applies while a refused read is out is read once '
    'discovery says the relay still offers buzz_v1, and not before',
    () async {
      final container = start();
      settled.set(true);
      await pumpEventQueue();
      int gets() => relay.requests.where((r) => r.method == 'GET').length;

      // The resume's read is out, and refused; a mark applies meanwhile.
      relay
        ..hold = Completer<void>()
        ..queued.add(http.Response('', 403));
      discoveryHold = Completer<void>();
      lifecycle.set(AppLifecycleState.paused);
      await pumpEventQueue();
      lifecycle.set(AppLifecycleState.resumed);
      await pumpEventQueue();
      final sent = container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))]);
      await pumpEventQueue();
      final before = gets();
      relay.hold!.complete();
      relay.hold = null;
      expect(await sent, [IntentOutcome.applied]);
      await pumpEventQueue();
      expect(discovered, hasLength(2));
      expect(gets(), before);

      discoveryHold!.complete();
      discoveryHold = null;
      await pumpEventQueue();
      expect(gets(), before + 1);
      expect(queries().last, startsWith('since='));
    },
  );

  test('a recheck that answers while the app resumes, still disconnected, '
      'leaves the read to the resume: one read, not two', () async {
    final container = start();
    settled.set(true);
    await pumpEventQueue();
    int gets() => relay.requests.where((r) => r.method == 'GET').length;

    relay
      ..hold = Completer<void>()
      ..queued.add(http.Response('', 403));
    discoveryHold = Completer<void>();
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    final sent = container.read(buzzV1ActivityProvider.notifier).sendReadState([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();
    relay.hold!.complete();
    relay.hold = null;
    expect(await sent, [IntentOutcome.applied]);
    await pumpEventQueue();
    expect(discovered, hasLength(2));

    // The app leaves and comes back while the session is down; discovery
    // answers before it reconnects.
    session.set(SessionStatus.reconnecting);
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    final before = gets();
    discoveryHold!.complete();
    discoveryHold = null;
    await pumpEventQueue();
    expect(gets(), before);

    session.set(SessionStatus.connected);
    await pumpEventQueue();
    expect(gets(), before + 1);
  });

  for (final markFirst in [false, true]) {
    final order = markFirst ? 'just before' : 'after';
    test('a mark applied $order a recheck answers during a resume reads its '
        'own follow-up, before the session reconnects', () async {
      final container = start();
      settled.set(true);
      await pumpEventQueue();
      final notifier = container.read(buzzV1ActivityProvider.notifier);
      int gets() => relay.requests.where((r) => r.method == 'GET').length;
      Future<void> mark() async {
        expect(
          await notifier.sendReadState([
            ReadIntent.markThrough('general', hex('1')),
          ]),
          [IntentOutcome.applied],
        );
        await pumpEventQueue();
      }

      // The list read is refused; the recheck spans a background and
      // answers after the resume, before the session reconnects.
      relay.queued.add(http.Response('', 403));
      discoveryHold = Completer<void>();
      await notifier.syncActivity();
      await pumpEventQueue();
      expect(discovered, hasLength(2));
      session.set(SessionStatus.reconnecting);
      lifecycle.set(AppLifecycleState.paused);
      await pumpEventQueue();
      lifecycle.set(AppLifecycleState.resumed);
      await pumpEventQueue();
      final before = gets();
      if (markFirst) {
        // Its follow-up waits on the recheck.
        await mark();
        expect(gets(), before);
      }
      discoveryHold!.complete();
      discoveryHold = null;
      await pumpEventQueue();
      if (!markFirst) {
        // A resume with no new mark reads nothing until it reconnects.
        expect(gets(), before);
        await mark();
      }
      expect(gets(), before + 1);

      session.set(SessionStatus.connected);
      await pumpEventQueue();
      expect(gets(), before + 2);
    });
  }

  test('a mark made after a resume that waits on a discovery started before '
      'the app left discovers again when it fails in transit', () async {
    advertised = Exception('offline');
    discoveryHold = Completer<void>();
    final container = start();
    settled.set(true);
    await pumpEventQueue();
    lifecycle
      ..set(AppLifecycleState.paused)
      ..set(AppLifecycleState.resumed);
    await pumpEventQueue();
    final sent = container.read(buzzV1ActivityProvider.notifier).sendReadState([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();
    advertised = true;
    discoveryHold!.complete();
    discoveryHold = null;
    expect(await sent, [IntentOutcome.applied]);
    expect(discovered, hasLength(2));
  });

  for (final (status, inBackground) in [
    (403, false),
    (503, false),
    (403, true),
  ]) {
    final when = inBackground ? 'in the background' : 'after the resume';
    test('a relay answer $status to a discovery that spans a leave, landing '
        '$when, is ${inBackground ? 'asked again at the resume, with the marks '
                  'waiting on it' : 'shared by the marks waiting on it: one '
                  'NIP-11 read'}', () async {
      advertised = Nip11StatusException(
        status,
        Uri.parse('https://relay.example.org'),
      );
      discoveryHold = Completer<void>();
      final container = start();
      settled.set(true);
      await pumpEventQueue();
      final sent = container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))]);
      await pumpEventQueue();
      lifecycle.set(AppLifecycleState.paused);
      await pumpEventQueue();
      if (inBackground) {
        discoveryHold!.complete();
        discoveryHold = null;
        await pumpEventQueue();
        // The resume discovers again, and this time the relay offers it.
        advertised = true;
      }
      lifecycle.set(AppLifecycleState.resumed);
      await pumpEventQueue();
      if (!inBackground) {
        discoveryHold!.complete();
        discoveryHold = null;
      }
      expect(await sent, [
        inBackground ? IntentOutcome.applied : IntentOutcome.unknown,
      ]);
      await pumpEventQueue();
      expect(discovered, hasLength(inBackground ? 2 : 1));
    });
  }

  test('a refusal that lands in the background, with a write applied while '
      'it was out, is read once at the resume', () async {
    final container = start();
    settled.set(true);
    await pumpEventQueue();
    int gets() => relay.requests.where((r) => r.method == 'GET').length;

    // A read and a mark are out when the app leaves; the read is refused,
    // the mark applies.
    relay
      ..hold = Completer<void>()
      ..queued.add(http.Response('', 403));
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    final sent = container.read(buzzV1ActivityProvider.notifier).sendReadState([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    relay.hold!.complete();
    relay.hold = null;
    expect(await sent, [IntentOutcome.applied]);
    await pumpEventQueue();
    expect(discovered, hasLength(1));

    final before = gets();
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(discovered, hasLength(2));
    expect(gets(), before + 1);
  });

  test('marks held when the relay goes dark complete as unknown', () async {
    final container = start();
    await pumpEventQueue();
    final sent = container.read(buzzV1ActivityProvider.notifier).sendReadState([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();

    advertised = false;
    relay.queued.add(http.Response('', 403));
    lifecycle.set(AppLifecycleState.paused);
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();

    expect(container.read(buzzV1ActivityProvider), isNull);
    expect(await sent, [IntentOutcome.unknown]);
    settled.set(true);
    await pumpEventQueue();
    expect(relay.requests.where((r) => r.method == 'POST'), isEmpty);
  });

  test('a refusal that lands while discovery runs is asked about again, '
      'not answered by a result that predates it', () async {
    final container = start();
    await pumpEventQueue();

    // The first discovery answers "gone", but slowly.
    advertised = false;
    discoveryHold = Completer<void>();
    relay.queued.add(http.Response('', 403));
    lifecycle.set(AppLifecycleState.paused);
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(discovered, hasLength(2));

    // Meanwhile another read is refused, and the relay is back.
    advertised = true;
    relay.queued.add(http.Response('', 403));
    lifecycle.set(AppLifecycleState.paused);
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    discoveryHold!.complete();
    await pumpEventQueue();

    expect(discovered, hasLength(3));
    expect(
      container.read(buzzV1ActivityProvider)!.status,
      ActivityStatus.stale,
    );
  });

  test('a refusal that lands while discovery runs is asked about at the '
      'resume when the app leaves before the answer', () async {
    final container = start();
    await pumpEventQueue();

    discoveryHold = Completer<void>();
    relay.queued.add(http.Response('', 403));
    lifecycle
      ..set(AppLifecycleState.paused)
      ..set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(discovered, hasLength(2));

    // Another read is refused meanwhile, then the app leaves.
    relay.queued.add(http.Response('', 403));
    lifecycle
      ..set(AppLifecycleState.paused)
      ..set(AppLifecycleState.resumed);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    discoveryHold!.complete();
    discoveryHold = null;
    await pumpEventQueue();
    expect(discovered, hasLength(2));

    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(discovered, hasLength(3));
    expect(
      container.read(buzzV1ActivityProvider)!.status,
      ActivityStatus.ready,
    );
  });

  test('another relay gets its own discovery and saved list', () async {
    final container = start();
    await pumpEventQueue();
    final first = activityStorageKey(_keys.public, 'https://relay.example.org');
    expect(saved[first], isNotNull);

    config.switchTo('https://other.example.org');
    container.read(buzzV1ActivityProvider);
    await pumpEventQueue();

    expect(discovered.last, Uri.parse('https://other.example.org'));
    expect(
      saved[activityStorageKey(_keys.public, 'https://other.example.org')],
      isNotNull,
    );
    // The first relay's list stays for when the person switches back.
    expect(saved[first], isNotNull);

    // Another account on the first relay never sees the first one's list.
    final other = nostr.Keys.generate();
    config.switchTo('https://relay.example.org', nsec: other.nsec);
    container.read(buzzV1ActivityProvider);
    await pumpEventQueue();
    expect(container.read(buzzV1ActivityProvider)!.rows, isEmpty);
    expect(
      saved[activityStorageKey(other.public, 'https://relay.example.org')],
      isNull,
    );
  });

  test('a resume after the session dropped reads once, when it reconnects, '
      'without the reconnect wait', () {
    fakeAsync((async) {
      start();
      async.flushMicrotasks();
      expect(queries(), ['limit=500']);

      // Past the background grace the session closes.
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      async.elapse(const Duration(minutes: 1));
      lifecycle.set(AppLifecycleState.resumed);
      session.set(SessionStatus.reconnecting);
      async.flushMicrotasks();
      expect(queries(), hasLength(1));

      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      expect(queries(), hasLength(2));
      async.elapse(const Duration(seconds: 10));
      expect(queries(), hasLength(2));
      expect(queries().last, startsWith('since='));
    });
  });

  test('a resume with the session still connected reads once', () {
    fakeAsync((async) {
      start();
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.paused);
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(queries(), hasLength(2));
      async.elapse(const Duration(seconds: 10));
      expect(queries(), hasLength(2));
    });
  });

  test('a reconnect wait still running when the app backgrounds reads '
      'nothing', () {
    fakeAsync((async) {
      start();
      async.flushMicrotasks();
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.paused);
      async.elapse(const Duration(seconds: 10));
      expect(queries(), hasLength(1));
    });
  });

  test('a relay that refuses its NIP-11 document for good is not asked again '
      'until it reconnects', () {
    fakeAsync((async) {
      advertised = Nip11StatusException(
        404,
        Uri.parse('https://relay.example.org/'),
      );
      final container = start();
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 30));
      container.read(buzzV1ActivityProvider.notifier).syncActivity();
      async.flushMicrotasks();
      expect(discovered, hasLength(1));

      advertised = true;
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(discovered, hasLength(2));
      expect(queries(), ['limit=500']);
    });
  });

  test('a relay that refuses its NIP-11 document to this account waits for '
      'the next trigger, not a reconnect', () {
    fakeAsync((async) {
      advertised = Nip11StatusException(
        401,
        Uri.parse('https://relay.example.org/'),
      );
      final container = start();
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 30));
      expect(discovered, hasLength(1));

      advertised = true;
      container.read(buzzV1ActivityProvider.notifier).syncActivity();
      async.flushMicrotasks();
      expect(discovered, hasLength(2));
      expect(queries(), ['limit=500']);
    });
  });

  test('a connection made in the background reads nothing until the '
      'resume', () {
    fakeAsync((async) {
      start();
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(queries(), hasLength(1));

      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(queries(), hasLength(2));
    });
  });

  test('a first connection made in the background waits for the '
      'resume', () {
    fakeAsync((async) {
      session.status = SessionStatus.disconnected;
      advertised = AccountFailure.signedOut;
      start();
      async.flushMicrotasks();
      expect(discovered, hasLength(1));

      advertised = true;
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(discovered, hasLength(1));

      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(discovered, hasLength(2));
      expect(queries(), ['limit=500']);
    });
  });

  test('a relay whose NIP-11 document is gone when a refusal asks again '
      'goes dark', () {
    fakeAsync((async) {
      final container = start();
      async.flushMicrotasks();
      expect(container.read(buzzV1ActivityProvider), isNotNull);

      advertised = Nip11StatusException(
        404,
        Uri.parse('https://relay.example.org/'),
      );
      relay.queued.add(http.Response('', 403));
      container.read(buzzV1ActivityProvider.notifier).syncActivity();
      async.flushMicrotasks();
      expect(discovered, hasLength(2));
      expect(container.read(buzzV1ActivityProvider), isNull);
    });
  });

  test('marks that open the store start its first list read', () {
    fakeAsync((async) {
      // The store failed to open at start, so nothing has read.
      failNextTransport = true;
      final container = start();
      settled.set(true);
      async.flushMicrotasks();
      expect(relay.requests, isEmpty);

      List<IntentOutcome>? outcomes;
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((o) => outcomes = o);
      async.flushMicrotasks();
      expect(queries().first, 'limit=500');
      expect(outcomes, [IntentOutcome.applied]);
    });
  });

  test('marks sent while the store is still opening share its first read', () {
    fakeAsync((async) {
      discoveryHold = Completer();
      final container = start();
      settled.set(true);
      async.flushMicrotasks();

      List<IntentOutcome>? outcomes;
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((o) => outcomes = o);
      async.flushMicrotasks();
      discoveryHold!.complete();
      async.flushMicrotasks();
      // The read the start asked for, the mark, and the read it owes.
      expect(queries(), ['limit=500', '', startsWith('since=')]);
      expect(outcomes, [IntentOutcome.applied]);
    });
  });

  test('marks sent in the background are held, with no request, until the '
      'resume', () {
    fakeAsync((async) {
      lifecycle.initial = AppLifecycleState.paused;
      final container = start();
      settled.set(true);
      async.flushMicrotasks();

      List<IntentOutcome>? outcomes;
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((o) => outcomes = o);
      async.elapse(const Duration(minutes: 10));
      expect(relay.requests, isEmpty);
      // Not even NIP-11: discovery waits for the foreground too.
      expect(discovered, isEmpty);
      expect(outcomes, isNull);

      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(discovered, hasLength(1));
      expect(queries().first, 'limit=500');
      expect(outcomes, [IntentOutcome.applied]);
    });
  });

  test('a mark whose discovery the app leaves before it answers is held '
      'until the resume', () async {
    final container = start();
    settled.set(true);
    // The first discovery is still out when the app leaves, and is dropped
    // unsent, as the hosted client drops one waiting on sign-in.
    discoveryHold = Completer<void>();
    advertised = HostedRequestExpired();
    await pumpEventQueue();
    List<IntentOutcome>? outcomes;
    unawaited(
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((o) => outcomes = o),
    );
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    discoveryHold!.complete();
    discoveryHold = null;
    await pumpEventQueue();
    expect(outcomes, isNull);
    expect(discovered, hasLength(1));

    advertised = true;
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(outcomes, [IntentOutcome.applied]);
  });

  test('a store opened by a discovery that answers after the app left sends '
      'and reads nothing until the resume', () async {
    // The start's discovery fails, so the mark's own call discovers again.
    advertised = Nip11StatusException(
      503,
      Uri.parse('https://relay.example.org'),
    );
    final container = start();
    settled.set(true);
    await pumpEventQueue();
    advertised = true;
    discoveryHold = Completer<void>();
    List<IntentOutcome>? outcomes;
    unawaited(
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((o) => outcomes = o),
    );
    await pumpEventQueue();
    expect(discovered, hasLength(2));
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    // Discovery says the relay offers `buzz_v1`: the store opens, paused.
    discoveryHold!.complete();
    discoveryHold = null;
    await pumpEventQueue();
    expect(relay.requests, isEmpty);
    expect(outcomes, isNull);

    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(outcomes, [IntentOutcome.applied]);
  });

  test('marks go to the relay in the order they were made, even when the '
      'first one\'s discovery is dropped by a background move', () async {
    final container = start();
    settled.set(true);
    discoveryHold = Completer<void>();
    advertised = HostedRequestExpired();
    await pumpEventQueue();
    final notifier = container.read(buzzV1ActivityProvider.notifier);
    // A is made while discovery is out; B once the app has left.
    final first = notifier.sendReadState([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    final second = notifier.sendReadState([
      ReadIntent.markThrough('general', hex('2')),
    ]);
    await pumpEventQueue();
    discoveryHold!.complete();
    discoveryHold = null;
    await pumpEventQueue();
    expect(relay.intents, isEmpty);

    advertised = true;
    lifecycle.set(AppLifecycleState.resumed);
    expect(await first, [IntentOutcome.applied]);
    expect(await second, [IntentOutcome.applied]);
    expect(
      [for (final i in relay.intents) (i as Map)['message_id']],
      [hex('1'), hex('2')],
    );
  });

  test('marks already waiting when a foreground discovery fails share its '
      'outcome; a mark made after it discovers again', () async {
    final container = start();
    discoveryHold = Completer<void>();
    advertised = Nip11StatusException(
      503,
      Uri.parse('https://relay.example.org'),
    );
    await pumpEventQueue();
    expect(discovered, hasLength(1));
    final notifier = container.read(buzzV1ActivityProvider.notifier);
    final waiting = [
      for (var i = 1; i <= 3; i++)
        notifier.sendReadState([ReadIntent.markThrough('general', hex('$i'))]),
    ];
    await pumpEventQueue();
    discoveryHold!.complete();
    discoveryHold = null;
    for (final sent in waiting) {
      expect(await sent, [IntentOutcome.unknown]);
    }
    expect(discovered, hasLength(1));

    advertised = true;
    final later = notifier.sendReadState([
      ReadIntent.markThrough('general', hex('4')),
    ]);
    settled.set(true);
    expect(await later, [IntentOutcome.applied]);
    expect(discovered, hasLength(2));
  });

  test(
    'marks waiting on a discovery the app left and came back from '
    'discover again when it fails in transit, rather than share its outcome',
    () async {
      final container = start();
      discoveryHold = Completer<void>();
      advertised = Exception('offline');
      await pumpEventQueue();
      final notifier = container.read(buzzV1ActivityProvider.notifier);
      final waiting = [
        for (var i = 1; i <= 2; i++)
          notifier.sendReadState([
            ReadIntent.markThrough('general', hex('$i')),
          ]),
      ];
      await pumpEventQueue();
      lifecycle
        ..set(AppLifecycleState.paused)
        ..set(AppLifecycleState.resumed);
      await pumpEventQueue();
      advertised = true;
      discoveryHold!.complete();
      discoveryHold = null;
      settled.set(true);
      for (final sent in waiting) {
        expect(await sent, [IntentOutcome.applied]);
      }
      expect(discovered, hasLength(2));
    },
  );

  test('a mark sends what it was given, even if the caller then reuses its '
      'list', () async {
    final container = start();
    settled.set(true);
    discoveryHold = Completer<void>();
    await pumpEventQueue();
    final intents = [ReadIntent.markThrough('general', hex('1'))];
    final sent = container
        .read(buzzV1ActivityProvider.notifier)
        .sendReadState(intents);
    intents.clear();
    discoveryHold!.complete();
    discoveryHold = null;
    expect(await sent, [IntentOutcome.applied]);
    expect(relay.intents, hasLength(1));
  });

  test('a mark waiting in the background for discovery completes as unknown '
      'as soon as discovery finds the relay offers nothing', () async {
    final container = start();
    discoveryHold = Completer<void>();
    advertised = false;
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    List<IntentOutcome>? outcomes;
    unawaited(
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((o) => outcomes = o),
    );
    await pumpEventQueue();
    discoveryHold!.complete();
    discoveryHold = null;
    await pumpEventQueue();
    expect(outcomes, [IntentOutcome.unknown]);
  });

  test('a mark waiting in the background for discovery completes as unknown '
      'as soon as discovery finds no NIP-11 document', () async {
    final container = start();
    discoveryHold = Completer<void>();
    advertised = Nip11StatusException(
      404,
      Uri.parse('https://relay.example.org'),
    );
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    await pumpEventQueue();
    List<IntentOutcome>? outcomes;
    unawaited(
      container
          .read(buzzV1ActivityProvider.notifier)
          .sendReadState([ReadIntent.markThrough('general', hex('1'))])
          .then((o) => outcomes = o),
    );
    await pumpEventQueue();
    discoveryHold!.complete();
    discoveryHold = null;
    await pumpEventQueue();
    expect(outcomes, [IntentOutcome.unknown]);
  });

  test('a mark held in the background for discovery completes as unknown '
      'when the provider goes', () async {
    lifecycle.initial = AppLifecycleState.paused;
    final container = start();
    await pumpEventQueue();
    final sent = container.read(buzzV1ActivityProvider.notifier).sendReadState([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();
    container.dispose();
    expect(await sent, [IntentOutcome.unknown]);
    expect(discovered, isEmpty);
  });

  test('a refusal that lands after the app backgrounds asks discovery again '
      'only at the resume', () async {
    final container = start();
    await pumpEventQueue();
    expect(discovered, hasLength(1));

    // The resume's read is out when the app leaves again, then refused.
    relay
      ..hold = Completer<void>()
      ..queued.add(http.Response('', 403));
    lifecycle
      ..set(AppLifecycleState.paused)
      ..set(AppLifecycleState.resumed);
    await pumpEventQueue();
    lifecycle.set(AppLifecycleState.paused);
    relay.hold!.complete();
    relay.hold = null;
    await pumpEventQueue();
    expect(
      container.read(buzzV1ActivityProvider)!.status,
      ActivityStatus.stale,
    );
    expect(discovered, hasLength(1));

    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(discovered, hasLength(2));
    expect(
      container.read(buzzV1ActivityProvider)!.status,
      ActivityStatus.ready,
    );
  });

  test('an app started in the background reads nothing until it comes to '
      'the foreground', () {
    fakeAsync((async) {
      lifecycle.initial = AppLifecycleState.paused;
      start();
      async.elapse(const Duration(minutes: 1));
      expect(discovered, isEmpty);

      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(discovered, hasLength(1));
      expect(queries(), ['limit=500']);
    });
  });

  test('a discovery retry waiting when the app backgrounds runs on the '
      'resume instead', () {
    fakeAsync((async) {
      advertised = Nip11StatusException(
        503,
        Uri.parse('https://relay.example.org/'),
      );
      start();
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.paused);
      async.elapse(const Duration(minutes: 10));
      expect(discovered, hasLength(1));

      advertised = true;
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(discovered, hasLength(2));
    });
  });

  test('a discovery still waiting to go out when the app backgrounds is held '
      'back, and may go again on the resume', () {
    fakeAsync((async) {
      discoveryHold = Completer();
      start();
      async.flushMicrotasks();
      final canSend = discoveryCanSend!;
      expect(canSend(), isTrue);
      lifecycle.set(AppLifecycleState.paused);
      expect(canSend(), isFalse);
      lifecycle.set(AppLifecycleState.resumed);
      expect(canSend(), isTrue);
    });
  });

  test('a discovery that answers after the app backgrounds starts no read '
      'until the resume', () {
    fakeAsync((async) {
      discoveryHold = Completer();
      start();
      async.flushMicrotasks();
      expect(discovered, hasLength(1));
      lifecycle.set(AppLifecycleState.paused);
      discoveryHold!.complete();
      async.elapse(const Duration(minutes: 10));
      expect(relay.requests, isEmpty);

      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(queries(), ['limit=500']);
    });
  });

  test('a discovery that fails after the app backgrounds is not retried '
      'until the resume', () {
    fakeAsync((async) {
      discoveryHold = Completer();
      advertised = Nip11StatusException(
        503,
        Uri.parse('https://relay.example.org/'),
      );
      start();
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.paused);
      discoveryHold!.complete();
      async.flushMicrotasks();
      // No retry waits to run.
      expect(async.pendingTimers, isEmpty);
      async.elapse(const Duration(minutes: 10));
      expect(discovered, hasLength(1));

      discoveryHold = null;
      advertised = true;
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(discovered, hasLength(2));
    });
  });

  test('the store\'s retry is dropped in the background; the resume reads '
      'once', () {
    fakeAsync((async) {
      relay.queued.add(http.Response('', 503));
      start();
      async.flushMicrotasks();
      expect(relay.requests, hasLength(1));
      lifecycle.set(AppLifecycleState.paused);
      async.elapse(const Duration(minutes: 10));
      expect(relay.requests, hasLength(1));

      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(relay.requests, hasLength(2));
    });
  });

  test('a NIP-11 document that isn\'t JSON waits for the next trigger', () {
    fakeAsync((async) {
      advertised = const FormatException('not JSON');
      start();
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 30));
      expect(discovered, hasLength(1));
    });
  });

  test('a NIP-11 status that may clear by itself is asked again by '
      'itself', () {
    fakeAsync((async) {
      advertised = Nip11StatusException(
        503,
        Uri.parse('https://relay.example.org/'),
      );
      start();
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 6250));
      expect(discovered, hasLength(2));
    });
  });

  test('discovery for an account signed out waits for the next trigger', () {
    fakeAsync((async) {
      advertised = AccountFailure.signedOut;
      final container = start();
      async.flushMicrotasks();
      async.elapse(const Duration(minutes: 30));
      expect(discovered, hasLength(1));

      advertised = true;
      container.read(buzzV1ActivityProvider.notifier).syncActivity();
      async.flushMicrotasks();
      expect(discovered, hasLength(2));
      expect(queries(), ['limit=500']);
    });
  });
}

final _settledProvider = NotifierProvider<_Settled, bool>(_Settled.new);

/// The channel list, mutes and NIP-RS as the carryover reads them: by
/// default nothing muted and nothing stored, so the carryover settles as
/// soon as it may run.
class _CarrySource implements CarryoverSource {
  Set<String>? mutes = {};
  @override
  bool confirmed = true;
  @override
  bool evidenceReady = true;
  CarryInputs carryInputs = const CarryInputs(
    contexts: {},
    overridden: {},
    channels: [],
  );

  @override
  Set<String>? muted() => mutes;

  @override
  CarryInputs inputs() => carryInputs;
}

/// NIP-RS as settled or not, set by the test.
class _Settled extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool next) => state = next;
}

/// One saved list per key that outlives each store, as the file does.
class _SharedStorage implements ActivityStorage {
  _SharedStorage(this._saved, this._key);

  final Map<String, SavedActivity> _saved;
  final String _key;
  bool _closed = false;

  @override
  Future<SavedActivity?> load() async => _closed ? null : _saved[_key];

  @override
  void save(SavedActivity saved, {ActivityChanges? changes}) {
    if (!_closed) _saved[_key] = saved;
  }

  @override
  void clear() {
    if (!_closed) _saved.remove(_key);
  }

  @override
  void close() => _closed = true;
}

/// Read state with only the reads this device made, as the heal asks.
class _ReadState extends ReadStateNotifier {
  _ReadState(this._reads);

  final Map<String, int> Function() _reads;

  @override
  ReadStateState build() => const ReadStateState.inert();

  @override
  Map<String, int> get ownContexts => _reads();

  @override
  HandMarkedUnread handMarkedUnread() =>
      const HandMarkedUnread(channels: {}, threads: {});
}

class _Lifecycle extends AppLifecycleNotifier {
  AppLifecycleState initial = AppLifecycleState.resumed;

  @override
  AppLifecycleState build() => initial;

  void set(AppLifecycleState next) => state = next;
}

class _Session extends RelaySessionNotifier {
  SessionStatus status = SessionStatus.connected;

  @override
  SessionState build() => SessionState(status: status);

  void set(SessionStatus next) => state = SessionState(status: next);
}

class _Config extends RelayConfigNotifier {
  _Config(this.nsec);

  final String nsec;

  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example.org', nsec: nsec);

  void switchTo(String baseUrl, {String? nsec}) =>
      state = RelayConfig(baseUrl: baseUrl, nsec: nsec ?? this.nsec);
}

/// Jitter at its top: the longest reconnect wait.
class _TopRandom implements math.Random {
  @override
  double nextDouble() => 1 - 1e-9;

  @override
  bool nextBool() => true;

  @override
  int nextInt(int max) => max - 1;
}
