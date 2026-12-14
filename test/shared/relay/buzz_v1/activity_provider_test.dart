import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:buzz/features/activity/inbox_local_state_provider.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_carryover.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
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

  setUp(() async {
    // Each test's carryover settles at once; a later one starts afresh.
    debugSimulateProcessRestart();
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
        buzzV1DiscoveryProvider.overrideWithValue((origin) async {
          discovered.add(origin);
          // The answer is the relay's as of this call, however long it takes.
          final answer = advertised;
          await discoveryHold?.future;
          if (answer is Exception) throw answer;
          return answer! as bool;
        }),
        hostedHttpClientFactoryProvider.overrideWithValue(({
          HttpTraffic traffic = HttpTraffic.api,
        }) {
          transports++;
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
    expect(prefs.getKeys(), isEmpty);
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

  test('discovery reads NIP-11 through the hosted relay client', () async {
    final seen = <http.BaseRequest>[];
    final container = ProviderContainer(
      overrides: [
        hostedHttpClientFactoryProvider.overrideWithValue(({
          HttpTraffic traffic = HttpTraffic.api,
        }) {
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
    expect(await discover(Uri.parse('https://relay.example.org')), isTrue);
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
      await prefs.setString(
        key,
        jsonEncode({'v': 1, 'carried': true, 'healed': false}),
      );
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
        expect(jsonDecode(prefs.getString(key)!), containsPair('healed', true));
      });
    },
  );

  test('the heal follows NIP-RS live: while it reloads, the heal waits', () {
    final key = activityStorageKey(_keys.public, 'https://relay.example.org');
    prefs.setString(key, jsonEncode({'v': 1, 'carried': true}));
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
  });

  test('a refusal of the list read asks discovery again, and a relay that '
      'dropped buzz_v1 goes dark', () {
    fakeAsync((async) {
      final container = start();
      async.flushMicrotasks();
      final listKey = activityStorageKey(
        _keys.public,
        'https://relay.example.org',
      );
      expect(prefs.getString(listKey), isNotNull);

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
      expect(prefs.getString(listKey), isNull);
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

  test('another relay gets its own discovery and saved list', () async {
    final container = start();
    await pumpEventQueue();
    final first = activityStorageKey(_keys.public, 'https://relay.example.org');
    expect(prefs.getString(first), isNotNull);

    config.switchTo('https://other.example.org');
    container.read(buzzV1ActivityProvider);
    await pumpEventQueue();

    expect(discovered.last, Uri.parse('https://other.example.org'));
    expect(
      prefs.getString(
        activityStorageKey(_keys.public, 'https://other.example.org'),
      ),
      isNotNull,
    );
    // The first relay's list stays for when the person switches back.
    expect(prefs.getString(first), isNotNull);

    // Another account on the first relay never sees the first one's list.
    final other = nostr.Keys.generate();
    config.switchTo('https://relay.example.org', nsec: other.nsec);
    container.read(buzzV1ActivityProvider);
    await pumpEventQueue();
    expect(container.read(buzzV1ActivityProvider)!.rows, isEmpty);
    expect(
      prefs.getString(
        activityStorageKey(other.public, 'https://relay.example.org'),
      ),
      isNull,
    );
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

/// Read state with only the reads this device made, as the heal asks.
class _ReadState extends ReadStateNotifier {
  _ReadState(this._reads);

  final Map<String, int> Function() _reads;

  @override
  ReadStateState build() => const ReadStateState.inert();

  @override
  Map<String, int> get ownContexts => _reads();

  @override
  bool hasHandMarkedUnread(String channelId, {String? threadRootId}) => false;
}

class _Lifecycle extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;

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
