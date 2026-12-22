import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:buzz/features/age_gate/age_signal_provider.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'fake_buzz_v1_relay.dart';

// A BIP-340 test vector key, not anyone's account.
final _keys = nostr.Keys(
  'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBuzzV1Relay relay;
  late Map<String, SavedActivity> saved;
  late _Lifecycle lifecycle;
  late _Session session;
  late _Config config;
  late List<Uri> discovered;
  late int transports;
  late bool failNextTransport;
  Object? advertised;

  /// When set, discovery answers only once it completes.
  Completer<void>? holdDiscovery;
  bool Function()? lastCanSend;
  bool Function()? discoveryCanSend;

  setUp(() {
    saved = {};
    relay = FakeBuzzV1Relay(pubkey: _keys.public)
      ..put(channelRow('general', at: 1, unread: true));
    lifecycle = _Lifecycle();
    session = _Session();
    config = _Config(_keys.nsec);
    discovered = [];
    transports = 0;
    failNextTransport = false;
    advertised = true;
    holdDiscovery = null;
    addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
  });

  late TestSettled settled;
  late _Members members;
  final other = nostr.Keys.generate();
  ProviderContainer start({bool enabled = true, HostedRelayAuth? auth}) {
    settled = TestSettled();
    BuzzV1ActivitySwitch.debugEnabledOverride = enabled;
    final container = ProviderContainer(
      overrides: [
        ageSignalProvider.overrideWith(
          () => AgeSignalNotifier(
            requestSignal: () async => {'status': 'signal', 'ageUpper': 16},
          ),
        ),
        ageRestrictedNotificationPurgerProvider.overrideWithValue(() async {}),
        buzzV1ActivityStorageProvider.overrideWithValue(
          (key) => _SharedStorage(saved, key),
        ),
        communityListProvider.overrideWith(
          () => members = _Members(other.nsec),
        ),
        nipRsSettledProvider.overrideWith((ref) => ref.watch(_settledProvider)),
        _settledProvider.overrideWith(() => settled),
        relayConfigProvider.overrideWith(() => config),
        appLifecycleProvider.overrideWith(() => lifecycle),
        relaySessionProvider.overrideWith(() => session),
        buzzV1RandomProvider.overrideWithValue(_TopRandom()),
        buzzV1DiscoveryProvider.overrideWithValue((origin, {canSend}) async {
          discovered.add(origin);
          discoveryCanSend = canSend;
          if (holdDiscovery case final hold?) await hold.future;
          final answer = advertised;
          if (answer is bool) return answer;
          throw answer!;
        }),
        hostedHttpClientFactoryProvider.overrideWithValue(({
          HttpTraffic traffic = HttpTraffic.api,
          bool Function()? canSend,
          bool Function()? canPost,
        }) {
          transports++;
          lastCanSend = canSend;
          if (failNextTransport) {
            failNextTransport = false;
            throw StateError('no transport');
          }
          if (auth != null) {
            return HostedRelayHttpClient(
              auth,
              RelayConfig(
                baseUrl: 'https://relay.example.org',
                nsec: _keys.nsec,
              ),
              inner: relay.client,
              canSend: canSend,
              canPost: canPost,
            );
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
    container.read(_settledProvider);
    return container;
  }

  List<String> queries() => [for (final r in relay.requests) r.url.query];

  test(
    'committed leave blocks dispatch while the active config is stale',
    () async {
      final container = start();
      await pumpEventQueue();
      final allowed = lastCanSend!;
      expect(allowed(), isTrue);
      members.leave();
      expect(allowed(), isFalse);
      expect(container.read(buzzV1ActivityProvider), isNull);
    },
  );

  const one = [ReadIntent.carryUnread('general')];
  test('refusal hides the list until a fresh delta even during discovery', () {
    fakeAsync((a) {
      final c = start();
      settled.set(true);
      a.flushMicrotasks();
      final reader = c.read(buzzV1ActivityProvider.notifier);
      relay.queued.add(http.Response('bad', 200));
      reader.transferUnreads(one);
      a.flushMicrotasks();
      expect(c.read(buzzV1ActivityProvider), isNotNull);
      holdDiscovery = Completer();
      relay.queued.add(http.Response('', 404));
      reader.syncActivity();
      a.flushMicrotasks();
      expect(saved, isNotEmpty);
      expect(c.read(buzzV1ActivityProvider), isNull);
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      holdDiscovery!.complete();
      a.elapse(const Duration(seconds: 11));
      expect(c.read(buzzV1ActivityProvider)?.status, ActivityStatus.ready);
      expect(relay.requests.last.url.queryParameters, contains('since'));
    });
  });

  test('a transfer wait expires without starting a list read', () {
    fakeAsync((a) {
      final c = start();
      settled.set(true);
      a.flushMicrotasks();
      relay.queued.add(http.Response('', 429, headers: {'retry-after': '30'}));
      final reader = c.read(buzzV1ActivityProvider.notifier);
      reader.transferUnreads(one);
      a.flushMicrotasks();
      final before = relay.requests.length;
      a.elapse(const Duration(seconds: 31));
      reader.transferUnreads(one);
      a.flushMicrotasks();
      expect(relay.requests[before].method, 'POST');
    });
  });

  for (final post in [true, false]) {
    test(
      'share Retry-After across reads and transfers (POST first: $post)',
      () {
        fakeAsync((a) {
          final c = start();
          settled.set(true);
          a.flushMicrotasks();
          final reader = c.read(buzzV1ActivityProvider.notifier);
          relay.queued.add(
            http.Response('', 429, headers: {'retry-after': '30'}),
          );
          if (post) {
            reader.transferUnreads(one);
          } else {
            reader.syncActivity();
          }
          a.flushMicrotasks();
          final before = relay.requests.length;
          reader.syncActivity();
          reader.transferUnreads(one);
          a.elapse(const Duration(seconds: 29));
          expect(relay.requests, hasLength(before));
          a.elapse(const Duration(seconds: 1));
          reader.transferUnreads(one);
          a.flushMicrotasks();
          expect(relay.intents, hasLength(1));
        });
      },
    );
  }

  for (final timeout in [false, true]) {
    test('recheck transfer after sign-in (expired: $timeout)', () {
      fakeAsync((async) {
        final auth = _DelayedAuth();
        addTearDown(() {
          auth.dispose();
          auth.account.dispose();
        });
        final container = start(auth: auth);
        settled.set(true);
        async.flushMicrotasks();
        final held = auth.hold = Completer<void>();
        final activity = container.read(buzzV1ActivityProvider.notifier);
        activity.transferUnreads([const ReadIntent.carryUnread('general')]);
        async.flushMicrotasks();
        expect(auth.waiting, isTrue);
        if (timeout) {
          async.elapse(const Duration(seconds: 15));
        } else {
          settled.set(false);
        }
        auth.hold = null;
        held.complete();
        async.flushMicrotasks();
        expect(relay.intents, isEmpty);
        settled.set(true);
        activity.transferUnreads(one);
        async.flushMicrotasks();
        expect(relay.intents, hasLength(1));
      });
    });
  }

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

  test('a request retried during reconnect covers the jittered read', () {
    fakeAsync((async) {
      relay.queued.add(http.Response('', 503));
      start();
      async.flushMicrotasks();
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 11));
      expect(queries(), ['limit=500', 'limit=500']);
    });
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
          bool Function()? canPost,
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

    config.switchTo('https://relay.example.org', nsec: other.nsec);
    container.read(buzzV1ActivityProvider);
    await pumpEventQueue();
    expect(container.read(buzzV1ActivityProvider), isNull);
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

  test('a restriction retires discovery before a read can start', () async {
    holdDiscovery = Completer();
    final container = start();
    await container.pump();
    final canSend = discoveryCanSend!;
    await container.read(ageSignalProvider.notifier).request();
    await container.pump();
    expect(canSend(), isFalse);
    holdDiscovery!.complete();
    await container.pump();
    expect(transports, 0);
  });

  test('a discovery still waiting to go out when the app backgrounds is held '
      'back, and may go again on the resume', () {
    fakeAsync((async) {
      holdDiscovery = Completer();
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
      holdDiscovery = Completer();
      start();
      async.flushMicrotasks();
      expect(discovered, hasLength(1));
      lifecycle.set(AppLifecycleState.paused);
      holdDiscovery!.complete();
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
      holdDiscovery = Completer();
      advertised = Nip11StatusException(
        503,
        Uri.parse('https://relay.example.org/'),
      );
      start();
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.paused);
      holdDiscovery!.complete();
      async.flushMicrotasks();
      // No retry waits to run.
      expect(async.pendingTimers, isEmpty);
      async.elapse(const Duration(minutes: 10));
      expect(discovered, hasLength(1));

      holdDiscovery = null;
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

class _Members extends CommunityListNotifier {
  _Members(this.other);
  final String other;
  @override
  Future<List<Community>> build() => SynchronousFuture([
    for (final host in ['relay', 'other'])
      for (final key in [_keys.nsec, other])
        Community.create(
          name: host,
          relayUrl: 'https://$host.example.org',
          nsec: key,
        ),
  ]);
  void leave() => state = const AsyncData([]);
}

final _settledProvider = NotifierProvider<TestSettled, bool>(TestSettled.new);

/// NIP-RS as settled or not, set by the test.
class TestSettled extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool next) => state = next;
}

class _DelayedAuth extends HostedRelayAuth {
  _DelayedAuth() : super(BuilderlabAccountClient());
  Completer<void>? hold;
  bool waiting = false;

  @override
  bool protects(RelayConfig config) => true;

  @override
  Future<Map<String, String>> headers(
    RelayConfig config, {
    bool Function()? isCurrentSocket,
    bool background = false,
    bool fresh = false,
  }) async {
    waiting = hold != null;
    await hold?.future;
    return {};
  }
}
