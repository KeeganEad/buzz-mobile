import 'dart:io';
import 'package:buzz/shared/relay/buzz_v1/activity_mute_edits.dart';
import 'package:buzz/shared/outbox/text_outbox_store.dart'
    show outboxDirectoryLookupProvider;
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:buzz/features/age_gate/age_signal_provider.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/read_state/thread_follows_format.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_carryover.dart';
import 'package:buzz/shared/theme/theme_provider.dart' show savedPrefsProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/legacy.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'fake_buzz_v1_relay.dart';

part 'activity_provider_fixtures.dart';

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
  late bool followSync;
  late bool signalListed;
  late String signalAuthor;

  /// When set, discovery answers only once it completes.
  Completer<void>? holdDiscovery;

  /// When set, the next `/me/activity` GET waits for it before answering.
  Completer<void>? holdActivity;
  bool Function()? lastCanSend;
  bool Function()? discoveryCanSend;

  late SharedPreferences prefs;
  late Directory root;
  late TestCarrySource carry;
  setUp(() async {
    root = Directory.systemTemp.createTempSync('activity-edits-');
    addTearDown(() => root.deleteSync(recursive: true));
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    carry = TestCarrySource();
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
    followSync = false;
    signalListed = false;
    signalAuthor = hex('2');
    holdDiscovery = null;
    holdActivity = null;
    addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
  });

  late TestSettled settled;
  late _Members members;
  final other = nostr.Keys.generate();
  late void Function() stopWatching;
  ProviderContainer start({
    Future<Directory?> Function()? lookup,
    bool enabled = true,
    bool carryState = false,
    HostedRelayAuth? auth,
    _Follows? readState,
  }) {
    settled = TestSettled();
    BuzzV1ActivitySwitch.debugEnabledOverride = enabled;
    final container = ProviderContainer(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        outboxDirectoryLookupProvider.overrideWithValue(
          lookup ?? () async => root,
        ),
        buzzV1CarrySourceProvider.overrideWithValue(carry),
        buzzV1CarryChangesProvider.overrideWith((ref) => null),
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
        readStateProvider.overrideWith(() => readState ?? _Follows()),
        memberChannelsProvider.overrideWith(_MemberChannels.new),
        buzzV1RandomProvider.overrideWithValue(_TopRandom()),
        buzzV1DiscoveryProvider.overrideWithValue((origin, {canSend}) async {
          discovered.add(origin);
          discoveryCanSend = canSend;
          if (holdDiscovery case final hold?) await hold.future;
          final answer = advertised;
          if (answer is bool) {
            return (
              activity: answer,
              carryState: carryState,
              followSync: followSync,
              signalAuthor: signalListed ? signalAuthor : null,
            );
          }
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
          return _HoldActivityClient(relay.client, () {
            final hold = holdActivity;
            holdActivity = null;
            return hold;
          });
        }),
      ],
    );
    addTearDown(container.dispose);
    // Held as the app root holds them.
    container
      ..listen(appLifecycleProvider, (_, _) {})
      ..listen(relaySessionProvider, (_, _) {});
    stopWatching = container.listen(buzzV1ActivityProvider, (_, _) {}).close;
    container.read(_settledProvider);
    return container;
  }

  List<String> queries() => [for (final r in relay.requests) r.url.query];

  test(
    'a temporary directory lookup failure retries in place before dispatch',
    () {
      fakeAsync((clock) {
        carry.carryInputs = const CarryInputs(
          contexts: {'general': 5},
          overridden: {},
          channels: [CarryChannel(id: 'general', dm: false, rowUnread: true)],
        );
        var attempts = 0;
        final container = start(
          lookup: () async {
            if (++attempts == 1) {
              throw StateError('Temporary directory failure');
            }
            return root;
          },
        );
        final key = activityStorageKey(
          _keys.public,
          'https://relay.example.org',
        );
        final writer = container.read(activityMuteEditsProvider(key));
        // A thread read survives a carry on its parent channel.
        final action = ReadIntent.markThrough(
          'general',
          'a' * 64,
          rootId: 'c' * 64,
        );
        container.read(buzzV1ActivityProvider.notifier).recordMarks([action]);
        clock.flushMicrotasks();
        expect(relay.intents, isEmpty);
        settled.set(true);
        clock.elapse(const Duration(seconds: 30));
        expect(attempts, 2);
        expect(relay.intents, [
          const ReadIntent.carryUnread('general').toWire(),
          action.toWire(),
        ]);
        expect(writer.hasWork, isFalse);
      });
    },
  );

  test(
    'early tap with unreadable saved flags leaves only earlier work',
    () async {
      final key = activityStorageKey(_keys.public, 'https://relay.example.org');
      await prefs.setStringList('buzz-v1-activity-steps.v1:$key', [
        'migration.v1:{',
      ]);
      holdDiscovery = Completer<void>();
      final container = start(carryState: true);
      await pumpEventQueue();
      final edits = container.read(activityMuteEditsProvider(key));
      edits.record('previous', false);
      await edits.flush();
      container.read(channelMutesProvider.notifier).muteChannel('general');
      await edits.flush();
      holdDiscovery!.complete();
      await pumpEventQueue();
      await edits.flush();
      final restored = ActivityMuteEdits(prefs, key, () async => root);
      expect((await restored.savedBatch()).map((e) => e.channelId), [
        'previous',
      ]);
    },
  );

  for (final reason in ['restricted', 'removed', 'unreadable']) {
    test('mute stays local when the account is $reason', () async {
      final key = activityStorageKey(_keys.public, 'https://relay.example.org');
      if (reason == 'unreadable') {
        await prefs.setStringList('buzz-v1-activity-steps.v1:$key', [
          'migration.v1:{',
        ]);
      }
      final container = start();
      await pumpEventQueue();
      if (reason == 'restricted') {
        await container.read(ageSignalProvider.notifier).request();
      }
      if (reason == 'removed') members.leave();
      container.read(channelMutesProvider.notifier).muteChannel('general');
      expect(
        await container.read(activityMuteEditsProvider(key)).savedBatch(),
        isEmpty,
      );
    });
  }

  for (final absence in [false, 404, 410]) {
    for (final pending in [false, true]) {
      test(
        'mute stays local on upgrade (absence $absence, pending $pending)',
        () async {
          advertised = absence is int
              ? Nip11StatusException(
                  absence,
                  Uri.parse('https://relay.example.org'),
                )
              : false;
          if (pending) holdDiscovery = Completer<void>();
          final container = start(carryState: true);
          await pumpEventQueue();
          expect(discovered, isNotEmpty);
          container.read(channelMutesProvider.notifier).muteChannel('general');
          final key = activityStorageKey(
            _keys.public,
            'https://relay.example.org',
          );
          final edits = container.read(activityMuteEditsProvider(key));
          await edits.flush();
          holdDiscovery?.complete();
          await pumpEventQueue();
          carry.mutes = {};
          advertised = true;
          settled.set(true);
          container.invalidate(buzzV1ActivityProvider);
          await pumpEventQueue();
          expect(discovered.length, greaterThan(1));
          expect(relay.intents, isEmpty);
          expect(await edits.savedBatch(), isEmpty);
        },
      );
    }
  }
  test(
    'a temporary discovery failure keeps a tap for the next successful check',
    () async {
      advertised = Nip11StatusException(
        503,
        Uri.parse('https://relay.example.org'),
      );
      holdDiscovery = Completer<void>();
      final container = start(carryState: true);
      await pumpEventQueue();
      container.read(channelMutesProvider.notifier).muteChannel('general');
      final key = activityStorageKey(_keys.public, 'https://relay.example.org');
      final edits = container.read(activityMuteEditsProvider(key));
      holdDiscovery!.complete();
      await pumpEventQueue();
      expect(await edits.savedBatch(), isEmpty);
      expect(edits.hasWork, isTrue);
      advertised = true;
      container.invalidate(buzzV1ActivityProvider);
      await pumpEventQueue();
      expect(
        (await edits.savedBatch()).single.toWire(),
        const ReadIntent.setState('general', muted: true).toWire(),
      );
    },
  );

  test('a known unsupported relay does not collect read marks', () async {
    advertised = false;
    final container = start();
    container.read(buzzV1ActivityProvider.notifier).recordMarks([
      ReadIntent.markUnread('pending'),
    ]);
    await pumpEventQueue();
    expect(discovered, isNotEmpty);
    final key = activityStorageKey(_keys.public, 'https://relay.example.org');
    final edits = container.read(activityMuteEditsProvider(key));
    expect((await edits.savedBatch()).single.channelId, 'pending');
    final notifier = container.read(buzzV1ActivityProvider.notifier);
    for (var i = 0; i < 200; i++) {
      notifier.recordMarks([ReadIntent.markThrough('channel$i', 'a' * 64)]);
    }
    await pumpEventQueue();
    expect((await edits.savedBatch()).single.channelId, 'pending');
    expect(relay.intents, isEmpty);
  });

  test(
    'discovery protects only the import, not an early explicit mute',
    () async {
      carry.mutes = {'general'};
      final container = start(carryState: true);
      container.read(buzzV1ActivityProvider);
      final key = activityStorageKey(_keys.public, 'https://relay.example.org');
      final edits = container.read(activityMuteEditsProvider(key));
      container.read(channelMutesProvider.notifier).muteChannel('general');
      await edits.flush();
      expect(relay.intents, isEmpty);
      settled.set(true);
      await pumpEventQueue();
      expect(relay.intents, [
        const ReadIntent.carryState('general', muted: true).toWire(),
        const ReadIntent.setState('general', muted: true).toWire(),
      ]);
    },
  );

  test('the carryover follows NIP-RS live: while it reloads, nothing is '
      'carried from what it shows', () async {
    carry.mutes = null;
    final container = start();
    final read = ReadIntent.markThrough('general', 'a' * 64);
    container.read(buzzV1ActivityProvider.notifier).recordMarks([read]);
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
    ], reason: 'The earlier read must not clear the newly carried unread');

    final before = relay.requests.length;
    session.set(SessionStatus.reconnecting);
    final next = ReadIntent.markThrough('general', 'b' * 64);
    notifier.recordMarks([next]);
    await notifier.flushMarks();
    expect(relay.requests.length, before);
    session.set(SessionStatus.connected);
    await pumpEventQueue();
    expect(
      relay.intents.last,
      next.toWire(),
      reason: 'Offline admission should not start a failed POST backoff',
    );
    expect(relay.requests.skip(before).map((r) => r.method), ['POST']);
  });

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
      holdDiscovery!.complete();
      a.flushMicrotasks();
      expect(c.read(buzzV1ActivityProvider)?.status, ActivityStatus.ready);
      expect(relay.requests.last.url.queryParameters, contains('since'));
    });
  });

  test('a missing transfer route retries the list only once', () {
    fakeAsync((a) {
      final c = start();
      settled.set(true);
      a.flushMicrotasks();
      final reader = c.read(buzzV1ActivityProvider.notifier);
      relay.queued.addAll([http.Response('', 410), http.Response('', 404)]);
      reader.transferUnreads(one);
      a.elapse(const Duration(hours: 1));
      expect(relay.requests.map((r) => r.method), ['GET', 'POST', 'GET']);
      expect(c.read(buzzV1ActivityProvider), isNull);
      reader.syncActivity();
      a.flushMicrotasks();
      expect(c.read(buzzV1ActivityProvider)?.status, ActivityStatus.ready);

      // A successful read restores one retry for a later missing route.
      final before = relay.requests.length;
      relay.queued.add(http.Response('', 404));
      reader.syncActivity();
      a.flushMicrotasks();
      expect(c.read(buzzV1ActivityProvider)?.status, ActivityStatus.ready);
      expect(relay.requests.length, before + 2);
    });
  });

  test('a refused list stays hidden across a community switch until read', () {
    fakeAsync((a) {
      final c = start();
      settled.set(true);
      a.flushMicrotasks();
      relay.queued.add(http.Response('', 403));
      c.read(buzzV1ActivityProvider.notifier).transferUnreads(one);
      a.flushMicrotasks();
      expect(c.read(buzzV1ActivityProvider), isNull);
      config.switchTo('https://other.example.org');
      c.read(buzzV1ActivityProvider);
      a.flushMicrotasks();
      expect(c.read(buzzV1ActivityProvider)?.status, ActivityStatus.ready);

      final visible = <ActivityStatus>[];
      c.listen(buzzV1ActivityProvider, (_, next) {
        if (next != null) visible.add(next.status);
      });
      relay.queued.add(http.Response('', 503));
      config.switchTo('https://relay.example.org');
      c.read(buzzV1ActivityProvider);
      a.flushMicrotasks();
      expect(visible, isEmpty);
      a.elapse(const Duration(minutes: 1));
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

  test('a saved edit outlives mute list loss during credentials', () {
    fakeAsync((clock) {
      final auth = _DelayedAuth();
      addTearDown(() {
        auth.dispose();
        auth.account.dispose();
      });
      relay.put(channelRow('quiet', at: 1));
      carry.mutes = {'quiet'};
      final container = start(auth: auth);
      settled.set(true);
      clock.elapse(const Duration(seconds: 1));
      final notifier = container.read(buzzV1ActivityProvider.notifier);
      final held = auth.hold = Completer<void>();
      final mark = ReadIntent.markUnread('general');
      notifier.recordMarks([mark]);
      clock.flushMicrotasks();
      expect(auth.waiting, isTrue);
      carry.mutes = null;
      auth.hold = null;
      held.complete();
      clock.flushMicrotasks();
      expect(relay.intents, [mark.toWire()]);
    });
  });

  for (final mode in [
    'import',
    'replacement',
    'expired',
    'unread',
    'deferred',
  ]) {
    test('mute trust checked after credentials ($mode)', () {
      fakeAsync((clock) {
        final auth = _DelayedAuth();
        addTearDown(() {
          auth.dispose();
          auth.account.dispose();
        });
        carry.mutes = null;
        carry.carryInputs = const CarryInputs(
          contexts: {'general': 5},
          overridden: {},
          channels: [CarryChannel(id: 'general', dm: false, rowUnread: true)],
        );
        relay.put(channelRow('quiet', at: 1));
        start(auth: auth, carryState: mode != 'deferred');
        settled.set(true);
        clock.elapse(const Duration(milliseconds: 50));
        expect(relay.requests, isNotEmpty);
        final held = auth.hold = Completer<void>();
        carry.mutes = switch (mode) {
          'unread' => <String>{},
          'deferred' => {'quiet'},
          _ => {'general'},
        };
        settled.set(false);
        clock.elapse(const Duration(milliseconds: 50));
        settled.set(true);
        clock.elapse(const Duration(milliseconds: 50));
        expect(auth.waiting, isTrue);
        carry.mutes = null;
        if (mode == 'expired') clock.elapse(const Duration(seconds: 16));
        if (mode == 'replacement') carry.mutes = {};
        auth.hold = null;
        held.complete();
        clock.elapse(const Duration(milliseconds: 50));
        expect(
          relay.intents.where((i) => (i as Map)['type'] == 'carry_state'),
          isEmpty,
        );
        if (mode == 'unread') {
          // The protected mute step finished before the plan was saved.
          expect(relay.intents, [
            const ReadIntent.carryUnread('general').toWire(),
          ]);
        } else if (mode != 'replacement') {
          clock.elapse(const Duration(seconds: 30));
          expect(relay.intents, isEmpty);
        }
        carry.mutes = {};
        settled.set(false);
        clock.elapse(const Duration(milliseconds: 50));
        settled.set(true);
        clock.elapse(const Duration(minutes: 1));
        expect(relay.intents, [
          const ReadIntent.carryUnread('general').toWire(),
        ]);
      });
    });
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

  test('a relay that syncs follows is read after the list, its follows show, '
      'and one made on another device is sent to it', () async {
    const channel = 'a5f83450-f4a9-41a6-8190-73d99d534a8e';
    followSync = true;
    relay.follow(channel, hex('1'), 'followed', 60);
    final container = start(readState: _Follows());
    await pumpEventQueue();
    expect(relay.requests.map((r) => r.url.path), [
      '/buzz/v1/me/activity',
      '/buzz/v1/me/follows',
    ]);
    final read = container.read(relayThreadFollowsProvider);
    expect(read[threadFollowKey(channel, hex('1'))]?.at, 60);

    final readState = container.read(readStateProvider.notifier) as _Follows;
    final choice = {
      threadFollowKey(channel, hex('1')): (follow: false, at: 70),
    };
    // Not before it is saved here: a failed save undoes it.
    readState.choose(choice, saving: true);
    await container.read(buzzV1ActivityProvider.notifier).syncActivity();
    await pumpEventQueue();
    expect(relay.intents, isEmpty);
    readState.choose(choice);
    await pumpEventQueue();
    expect(relay.followOf(hex('1'))!['follow'], 'unfollowed');

    // Another community without follow sync starts empty and disposes the
    // membership watcher.
    followSync = false;
    config.switchTo('https://other.example.org');
    await pumpEventQueue();
    expect(container.read(relayThreadFollowsProvider), isEmpty);
    expect(container.exists(memberChannelsProvider), isFalse);
  });

  test('follow sync shares Retry-After both ways with transfers, runs while '
      'transfer is ineligible, checks follows after transfer, and retires '
      'when 404 rediscovery drops follow support', () {
    fakeAsync((async) {
      const channel = 'a5f83450-f4a9-41a6-8190-73d99d534a8e';
      final auth = _DelayedAuth();
      addTearDown(() {
        auth.dispose();
        auth.account.dispose();
      });
      followSync = true;
      final container = start(auth: auth, readState: _Follows());
      final reader = container.read(buzzV1ActivityProvider.notifier);
      final readState = container.read(readStateProvider.notifier) as _Follows;
      async.flushMicrotasks();

      // 1. Follow works while transfer is ineligible (settled == false).
      readState.choose({
        threadFollowKey(channel, hex('1')): (follow: true, at: 65),
      });
      async.flushMicrotasks();
      expect(relay.followOf(hex('1'))?['follow'], 'followed');

      // 2. The transfer refresh lacks a covered range, so check follows.
      settled.set(true);
      int followReads() => relay.requests
          .where((r) => r.url.path == '/buzz/v1/me/follows')
          .length;
      final readsBeforeTransfer = followReads();
      reader.transferUnreads(one);
      async.flushMicrotasks();
      expect(followReads(), readsBeforeTransfer + 1);

      // 3. Transfer 429 Retry-After defers a follow tap until the shared
      // deadline expires, then retries and sends it.
      relay.queued.add(http.Response('', 429, headers: {'retry-after': '30'}));
      reader.transferUnreads(one);
      async.flushMicrotasks();
      final reqsAt429 = relay.requests.length;
      readState.choose({
        threadFollowKey(channel, hex('2')): (follow: true, at: 70),
      });
      async.elapse(const Duration(seconds: 29));
      expect(relay.requests, hasLength(reqsAt429));
      async.elapse(const Duration(seconds: 2));
      expect(relay.followOf(hex('2'))?['follow'], 'followed');

      // 4. Follow 429 Retry-After blocks transferUnreads for the same wait.
      relay.queued.add(http.Response('', 429, headers: {'retry-after': '30'}));
      readState.choose({
        threadFollowKey(channel, hex('3')): (follow: true, at: 75),
      });
      async.flushMicrotasks();
      final reqsAfterFollow429 = relay.requests.length;
      reader.transferUnreads(one);
      async.elapse(const Duration(seconds: 29));
      expect(relay.requests, hasLength(reqsAfterFollow429));

      // 5. 404 refusal with rediscovery dropping followSync retires the follow
      // client and membership watcher; later taps send nothing.
      async.elapse(const Duration(seconds: 2));
      expect(container.read(relayThreadFollowsProvider), isNotEmpty);
      followSync = false;
      relay.queued.add(http.Response('', 404));
      reader.syncActivity();
      async.elapse(const Duration(milliseconds: 1));
      expect(container.exists(memberChannelsProvider), isFalse);
      expect(container.read(relayThreadFollowsProvider), isEmpty);
      final reqsAfterRetire = relay.requests.length;
      readState.choose({
        threadFollowKey(channel, hex('4')): (follow: true, at: 80),
      });
      async.flushMicrotasks();
      expect(relay.requests, hasLength(reqsAfterRetire));
    });
  });

  const room = 'a5f83450-f4a9-41a6-8190-73d99d534a8e';
  int followReads() =>
      relay.requests.where((r) => r.url.path.endsWith('/follows')).length;
  void reconnect() {
    session.set(SessionStatus.reconnecting);
    session.set(SessionStatus.connected);
  }

  test('connected Mark unread survives rediscovery after no Activity', () {
    fakeAsync((clock) {
      final container = start();
      settled.set(true);
      clock.flushMicrotasks();
      advertised = false;
      reconnect();
      clock.elapse(const Duration(seconds: 11));
      expect(discovered, hasLength(2));

      holdDiscovery = Completer<void>();
      reconnect();
      clock.elapse(const Duration(seconds: 11));
      expect(discovered, hasLength(3));
      final notifier = container.read(buzzV1ActivityProvider.notifier);
      final mark = ReadIntent.markUnread('general');
      notifier.recordMarks([mark]);
      clock.flushMicrotasks();
      expect(relay.intents, isEmpty);
      advertised = true;
      holdDiscovery!.complete();
      clock.elapse(const Duration(seconds: 20));
      expect(relay.intents, [mark.toWire()]);
    });
  });

  test('unfinished transfer rechecks support before reconnect jitter', () {
    fakeAsync((clock) {
      start();
      clock.flushMicrotasks();
      reconnect();
      clock.flushMicrotasks();
      expect(discovered, hasLength(2));
    });
  });

  test(
    'a stale positive answer cannot admit offline reads after no Activity',
    () {
      fakeAsync((clock) {
        advertised = false;
        final container = start();
        clock.flushMicrotasks();
        holdDiscovery = Completer<void>();
        reconnect();
        clock.elapse(const Duration(seconds: 11));
        expect(discovered, hasLength(2));
        session.set(SessionStatus.reconnecting);
        final notifier = container.read(buzzV1ActivityProvider.notifier);
        final mark = ReadIntent.markThrough('general', 'a' * 64);
        notifier.recordMarks([mark]);
        advertised = true;
        holdDiscovery!.complete();
        holdDiscovery = null;
        clock.flushMicrotasks();
        notifier.recordAutomaticMarks([mark]);
        final key = activityStorageKey(
          _keys.public,
          'https://relay.example.org',
        );
        expect(container.read(activityMuteEditsProvider(key)).hasWork, isFalse);
        settled.set(true);
        session.set(SessionStatus.connected);
        clock.elapse(const Duration(seconds: 15));
        expect(container.read(buzzV1ActivityProvider), isNotNull);
        expect(relay.intents, isEmpty);
      });
    },
  );

  for (final missing in [404, 410]) {
    test(
      'follows alone lose support ($missing) and return with the same list',
      () {
        fakeAsync((async) {
          followSync = true;
          relay.follow(room, hex('1'), 'unfollowed', 60);
          final container = start();
          async.flushMicrotasks();
          expect(container.read(relayThreadFollowsProvider), isNotEmpty);
          followSync = false;
          relay.failAfter(1, http.Response('', missing));
          container.read(buzzV1ActivityProvider.notifier).syncActivity();
          async.flushMicrotasks();
          expect(discovered, hasLength(2));
          expect(container.read(relayThreadFollowsProvider), isEmpty);
          expect(container.read(buzzV1ActivityProvider), isNotNull);
          followSync = true;
          reconnect();
          async.elapse(const Duration(seconds: 11));
          expect(
            container
                .read(relayThreadFollowsProvider)[threadFollowKey(
                  room,
                  hex('1'),
                )]
                ?.follow,
            RelayFollowState.unfollowed,
          );
          (container.read(readStateProvider.notifier) as _Follows).choose({
            threadFollowKey(room, hex('2')): (follow: true, at: 80),
          });
          async.flushMicrotasks();
          expect(relay.followOf(hex('2'))?['follow'], 'followed');
        });
      },
    );
  }

  for (final path in ['startup', 'second reconnect', 'background']) {
    test('a stale discovery cannot discard Unmute ($path)', () {
      fakeAsync((clock) {
        final startup = path == 'startup';
        final background = path == 'background';
        if (startup) holdDiscovery = Completer<void>();
        followSync = true;
        final container = start();
        settled.set(true);
        clock.flushMicrotasks();
        if (!startup) {
          followSync = false;
          relay.failAfter(1, http.Response('', 404));
          container.read(buzzV1ActivityProvider.notifier).syncActivity();
          clock.flushMicrotasks();
          expect(discovered, hasLength(2));
          holdDiscovery = Completer<void>();
          reconnect();
          clock.elapse(const Duration(seconds: 11));
        }
        expect(discovered, hasLength(startup ? 1 : 3));
        reconnect();
        clock.flushMicrotasks();
        container.read(channelMutesProvider.notifier).unmuteChannel('general');
        clock.flushMicrotasks();
        final key = activityStorageKey(
          _keys.public,
          'https://relay.example.org',
        );
        final edits = container.read(activityMuteEditsProvider(key));
        expect(edits.hasWork, isTrue);

        // The old connection answers before the new check can start.
        if (background) lifecycle.set(AppLifecycleState.paused);
        advertised = background
            ? Nip11StatusException(404, Uri.parse('https://relay.example.org'))
            : false;
        holdDiscovery!.complete();
        holdDiscovery = null;
        clock.flushMicrotasks();
        expect(edits.hasWork, isTrue);
        expect(relay.intents, isEmpty);

        advertised = true;
        followSync = true;
        if (background) lifecycle.set(AppLifecycleState.resumed);
        clock.elapse(const Duration(seconds: 10));
        expect(discovered, hasLength(startup ? 2 : 4));
        // Pending edits retry at 2, 6 and 14 seconds with the maximum jitter.
        clock.elapse(const Duration(seconds: 4));
        expect(relay.intents, [
          const ReadIntent.setState('general', muted: false).toWire(),
        ]);
        expect(edits.hasWork, isFalse);
      });
    });
  }

  for (final pending in [false, true]) {
    test(
      'background during reconnect keeps forced follows (signal wait $pending)',
      () {
        fakeAsync((async) {
          followSync = true;
          signalListed = pending;
          final container = start();
          async.flushMicrotasks();
          expect(followReads(), 1);
          if (pending) lifecycle.set(AppLifecycleState.paused);
          session.set(SessionStatus.reconnecting);
          if (pending) lifecycle.set(AppLifecycleState.resumed);
          session.set(SessionStatus.connected);
          async.elapse(const Duration(milliseconds: 200));
          expect(followReads(), 1);
          lifecycle.set(AppLifecycleState.paused);
          async.flushMicrotasks();
          relay.follow(room, hex('1'), 'unfollowed', 60);
          relay.queued.add(_delta(0, 1, changed: true));
          lifecycle.set(AppLifecycleState.resumed);
          async.elapse(const Duration(seconds: 12));
          expect(followReads(), 2);
          expect(
            container.read(relayThreadFollowsProvider),
            contains(threadFollowKey(room, hex('1'))),
          );
        });
      },
    );
  }

  test('a reconnect during an earlier follow GET takes one fresh pass', () {
    fakeAsync((async) {
      followSync = true;
      final first = Completer<http.Response>();
      relay.queued.addAll([
        http.Response(
          jsonEncode({
            'rows': [],
            'totals': {
              'channel': 0,
              'dm': 0,
              'solo': 0,
              'thread': 0,
              'mention': 0,
            },
            'marker': '1.0',
          }),
          200,
        ),
        first.future,
      ]);
      final container = start();
      async.flushMicrotasks();
      expect(followReads(), 1);
      relay.follow(room, hex('1'), 'unfollowed', 60);
      reconnect();
      async.elapse(const Duration(seconds: 11));
      first.complete(
        http.Response(
          '{"follows":[],"next":0,"more":false,"reset":false}',
          200,
        ),
      );
      async.flushMicrotasks();
      expect(followReads(), 2);
      expect(
        container.read(relayThreadFollowsProvider),
        contains(threadFollowKey(room, hex('1'))),
      );
    });
  });

  for (final duringReady in [false, true]) {
    for (final reset in [true, false]) {
      test(
        'signal without a follow range picks up a remote mute (reset $reset, ready $duringReady)',
        () {
          fakeAsync((async) {
            followSync = true;
            signalListed = true;
            final container = start();
            async.flushMicrotasks();
            expect(followReads(), 1);
            relay.follow(room, hex('1'), 'unfollowed', 60);
            final before = relay.requests.length;
            if (duringReady) {
              session.follows.last.onStatus(RelaySubscriptionStatus.ready);
              async.elapse(const Duration(seconds: 9));
            }
            if (reset) relay.expired.add(relay.marker);
            session.signal();
            async.elapse(const Duration(seconds: 3));
            final pages = relay.requests
                .skip(before)
                .where((r) => r.url.path.endsWith('/activity'));
            expect(pages.first.url.queryParameters, contains('since'));
            expect(pages, hasLength(reset ? 2 : 1));
            if (reset) {
              expect(pages.last.url.queryParameters, isNot(contains('since')));
            }
            expect(followReads(), 2);
            final choices = container.read(relayThreadFollowsProvider);
            expect(
              choices[threadFollowKey(room, hex('1'))]?.follow,
              RelayFollowState.unfollowed,
            );
          });
        },
      );
    }
  }
  test('signal reads consume covered ranges and fetch changes and gaps', () {
    fakeAsync((async) {
      followSync = true;
      signalListed = true;
      final container = start();
      async.flushMicrotasks();
      for (var i = 0; i < 5; i++) {
        relay.queued.add(_delta(i, i + 1, changed: false));
        session.signal();
        async.elapse(const Duration(seconds: 3));
        relay.queued.add(_delta(i + 1, i + 1, changed: false));
        reconnect();
        async.elapse(const Duration(seconds: 11));
        expect(followReads(), 1);
      }
      relay.follow(room, hex('1'), 'unfollowed', 60);
      relay.queued.add(_delta(5, 6, changed: true));
      session.signal();
      async.elapse(const Duration(seconds: 3));
      expect(
        container.read(relayThreadFollowsProvider),
        contains(threadFollowKey(room, hex('1'))),
      );
      final before = followReads();
      relay.queued.add(_delta(3, 4, changed: false));
      session.signal();
      async.elapse(const Duration(seconds: 3));
      expect(followReads(), before + 1);
    });
  });
  test('first follows read waits for confirmed membership', () async {
    followSync = true;
    final container = start();
    container.read(memberOf.notifier).state = null;
    await pumpEventQueue();
    expect(relay.requests.single.url.path, '/buzz/v1/me/activity');
    container.read(memberOf.notifier).state = {'new': false};
    await pumpEventQueue();
    expect(relay.requests.map((r) => r.url.path), [
      '/buzz/v1/me/activity',
      '/buzz/v1/me/follows',
    ]);
  });

  test(
    'unchanged ranges advance the completed cursor but never bridge a gap',
    () async {
      followSync = true;
      final container = start();
      await pumpEventQueue();
      final reader = container.read(buzzV1ActivityProvider.notifier);
      Future<void> delta(int after, int next, {bool changed = false}) async {
        relay.queued.add(_delta(after, next, changed: changed));
        await reader.syncActivity();
        await pumpEventQueue();
      }

      List<String?> cursors() => [
        for (final request in relay.requests)
          if (request.url.path.endsWith('/follows'))
            request.url.queryParameters['after'],
      ];
      await delta(0, 4);
      await delta(3, 4);
      expect(cursors(), ['0']);
      // The fake relay resets unknown cursors, then serves page zero.
      await delta(5, 6);
      expect(cursors(), ['0', '4', '0']);
      await delta(0, 1, changed: true);
      expect(cursors(), ['0', '4', '0', '0']);
    },
  );

  for (final scenario in [
    'overlap',
    'retry',
    'resume during read',
    'resume after failure',
  ]) {
    test('a reconnect keeps its follow read through $scenario', () {
      fakeAsync((async) {
        followSync = true;
        final container = start();
        final reader = container.read(buzzV1ActivityProvider.notifier);
        async.flushMicrotasks();
        relay.requests.clear();
        final first = Completer<http.Response>();
        relay.queued.add(first.future);
        reader.syncActivity();
        async.flushMicrotasks();
        expect(relay.requests.single.url.path, endsWith('/activity'));

        if (scenario == 'resume after failure') {
          first.complete(http.Response('', 503));
          async.flushMicrotasks();
        }
        const channel = 'a5f83450-f4a9-41a6-8190-73d99d534a8e';
        relay.follow(channel, hex('1'), 'followed', 60);
        if (scenario == 'retry') relay.queued.add(http.Response('', 503));
        relay.queued.add(_delta(0, 1, changed: true));
        if (scenario.startsWith('resume')) {
          lifecycle.set(AppLifecycleState.paused);
          async.elapse(Duration(seconds: first.isCompleted ? 30 : 2));
          lifecycle.set(AppLifecycleState.resumed);
        } else {
          reader.syncActivity();
        }
        async.flushMicrotasks();
        if (!first.isCompleted) first.complete(_delta(0, 0, changed: false));
        async.elapse(const Duration(seconds: 15));
        expect(
          container.read(relayThreadFollowsProvider),
          contains(threadFollowKey(channel, hex('1'))),
        );
        expect(
          relay.requests.where((r) => r.url.path.endsWith('/follows')),
          hasLength(1),
        );
      });
    });
  }

  test('follows are read on reconnect, join and an uncovered quick '
      'return to the app', () async {
    const channel = 'a5f83450-f4a9-41a6-8190-73d99d534a8e';
    followSync = true;
    final container = start(readState: _Follows());
    await pumpEventQueue();
    int reads() =>
        relay.requests.where((r) => r.url.path == '/buzz/v1/me/follows').length;
    expect(reads(), 1);
    lifecycle.set(AppLifecycleState.paused);
    lifecycle.set(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(reads(), 2);
    lifecycle.set(AppLifecycleState.paused);
    session.set(SessionStatus.reconnecting);
    lifecycle.set(AppLifecycleState.resumed);
    session.set(SessionStatus.connected);
    await pumpEventQueue();
    expect(reads(), 3);
    container.read(memberOf.notifier).state = {channel: false, 'new': false};
    await pumpEventQueue();
    expect(reads(), 4);
    // Also when the person was in none.
    container.read(memberOf.notifier).state = {};
    await pumpEventQueue();
    container.read(memberOf.notifier).state = {channel: false};
    await pumpEventQueue();
    expect(reads(), 5);
    // The channel list loading is not a join.
    container.read(memberOf.notifier).state = null;
    await pumpEventQueue();
    container.read(memberOf.notifier).state = {channel: false};
    await pumpEventQueue();
    expect(reads(), 5);
  });

  test('follows still refresh on foreground reconnect when signal EOSE resets '
      'jitter, on fallback skipped by a retry, and when a signal recovers a '
      'refused list', () {
    fakeAsync((async) {
      const channel = 'a5f83450-f4a9-41a6-8190-73d99d534a8e';
      followSync = true;
      signalListed = true;
      final container = start(readState: _Follows());
      final readState = container.read(readStateProvider.notifier) as _Follows;
      async.flushMicrotasks();
      int followReads() => relay.requests
          .where((r) => r.url.path == '/buzz/v1/me/follows')
          .length;
      expect(followReads(), 1);

      // Both readiness and signal reads have a covered unchanged range.
      relay.queued.add(_delta(0, 0, changed: false));
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.elapse(const Duration(seconds: 10));
      relay.queued.add(_delta(0, 0, changed: false));
      session.signal();
      async.elapse(const Duration(seconds: 2));
      expect(followReads(), 1);

      // Foreground reconnect owes a follows read even when EOSE resets jitter.
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 5));
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.elapse(const Duration(seconds: 10));
      expect(followReads(), 2);

      final checks = discovered.length;
      // A store retry during the 1 s resume-reconnect fallback skips the
      // duplicate list read but still refreshes follows.
      relay.queued.add(http.Response('', 503));
      session.signal();
      async.elapse(const Duration(seconds: 2));
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.resumed);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 2));
      expect(followReads(), 3);
      expect(discovered.length, checks + 1);
      relay.queued.add(_delta(0, 0, changed: false));
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.elapse(const Duration(seconds: 10));

      // A signal read that recovers a 403-hidden list marks follows owed so a
      // follow saved while refused is synced without waiting for reconnect.
      relay.queued.add(http.Response('', 403));
      session.signal();
      async.elapse(const Duration(seconds: 2));
      expect(container.read(buzzV1ActivityProvider), isNull);
      readState.choose({
        threadFollowKey(channel, hex('5')): (follow: true, at: 70),
      });
      async.flushMicrotasks();
      expect(relay.requests.where((r) => r.method == 'POST'), isEmpty);

      relay.queued.add(_delta(0, 0, changed: false));
      session.signal();
      async.elapse(const Duration(seconds: 2));
      // The covered range skips a follow read while still sending the
      // follow saved during the refusal.
      expect(followReads(), 3);
      expect(relay.requests.where((r) => r.method == 'POST'), hasLength(1));

      // A covered quick return skips follows. Exercise reconnect before a read
      // (interrupting a same-socket fallback) and during an in-flight resume
      // read sharing the same store.sync() future.
      relay.queued.add(_delta(0, 0, changed: false));
      lifecycle.set(AppLifecycleState.paused);
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(followReads(), 3);

      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 200));
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.elapse(const Duration(seconds: 10));
      expect(followReads(), 4);

      final inFlight = Completer<void>();
      holdActivity = inFlight;
      lifecycle.set(AppLifecycleState.paused);
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.elapse(const Duration(seconds: 10));
      inFlight.complete();
      async.flushMicrotasks();
      expect(followReads(), 5);

      // A foreground disconnect during the 1 s fallback leaves the fallback
      // running so HTTP still refreshes even if the socket stays down.
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      final beforeDrop = relay.requests
          .where((r) => r.url.path == '/buzz/v1/me/activity')
          .length;
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      session.set(SessionStatus.disconnected);
      async.elapse(const Duration(seconds: 1));
      expect(
        relay.requests
            .where((r) => r.url.path == '/buzz/v1/me/activity')
            .length,
        beforeDrop + 1,
      );
    });
  });

  test('a message in a channel does not count as a change of channels', () {
    final container = ProviderContainer(
      overrides: [channelsProvider.overrideWith(_Channels.new)],
    );
    addTearDown(container.dispose);
    var changes = 0;
    container.listen(memberChannelsProvider, (_, _) => changes++);
    final channels = container.read(channelsProvider.notifier) as _Channels;
    Channel channel(DateTime? lastMessageAt) => Channel(
      id: 'general',
      name: 'general',
      channelType: 'stream',
      visibility: 'open',
      description: '',
      createdBy: '',
      createdAt: DateTime(2026),
      memberCount: 1,
      isMember: true,
      lastMessageAt: lastMessageAt,
    );
    Map<String, bool>? firstSnapshot;
    for (final at in [null, DateTime(2026, 2), DateTime(2026, 3)]) {
      channels.set([channel(at)]);
      final current = container.read(memberChannelsProvider);
      expect(current, {'general': false});
      firstSnapshot ??= current;
      expect(identical(current, firstSnapshot), isTrue);
    }
    expect(changes, 1);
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
    expect(container.exists(memberChannelsProvider), isFalse);
    expect(transports, 0);
    expect(relay.requests, isEmpty);
  });

  test('start fills the list; resume and syncActivity read since', () async {
    final container = start();
    await pumpEventQueue();

    final state = container.read(buzzV1ActivityProvider)!;
    expect(state.status, ActivityStatus.ready);
    expect(state.rows.keys, {'channel:general'});
    expect(container.exists(memberChannelsProvider), isFalse);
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
      expect(discovered, hasLength(2));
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

  test('discovery retry waits for a fresh list even with saved Activity', () {
    fakeAsync((async) {
      saved[activityStorageKey(_keys.public, 'https://relay.example.org')] =
          SavedActivity(rows: const [], marker: '1.0');
      followSync = true;
      advertised = Exception('offline');
      start();
      async.flushMicrotasks();
      advertised = true;
      async.elapse(const Duration(seconds: 7));
      expect(relay.requests.map((r) => r.url.path), [
        '/buzz/v1/me/activity',
        '/buzz/v1/me/follows',
      ]);
    });
  });

  test('a read-state signal reads since once per burst, never in the '
      'background, and a new REQ reads once the relay has it', () {
    fakeAsync((async) {
      signalListed = true;
      final container = start();
      async.flushMicrotasks();
      expect(session.follows.single.filter.toJson(), {
        'kinds': [24260],
        '#p': [_keys.public],
        'limit': 0,
      });
      void ready() =>
          session.follows.single.onStatus(RelaySubscriptionStatus.ready);

      // The first read may predate the REQ.
      ready();
      async.elapse(const Duration(seconds: 10));
      expect(queries(), hasLength(2));

      session.signal();
      async.elapse(const Duration(seconds: 1));
      session.signal();
      expect(queries(), hasLength(2));
      async.elapse(const Duration(seconds: 1));
      expect(queries(), hasLength(3));
      expect(queries().last, startsWith('since='));
      session.signal();
      async.elapse(const Duration(seconds: 2));
      expect(queries(), hasLength(4));

      // A reconnect's wait starts over once the relay has the REQ again.
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 9));
      ready();
      async.elapse(const Duration(milliseconds: 9999));
      expect(queries(), hasLength(4));
      async.elapse(const Duration(milliseconds: 1));
      expect(queries(), hasLength(5));

      // A covering read started after a signal skips the timer's GET; a second
      // signal arriving after that read starts keeps one trailing read.
      session.signal();
      async.elapse(const Duration(milliseconds: 500));
      unawaited(container.read(buzzV1ActivityProvider.notifier).syncActivity());
      async.flushMicrotasks();
      expect(queries(), hasLength(6));
      async.elapse(const Duration(seconds: 2));
      expect(queries(), hasLength(6));

      session.signal();
      async.elapse(const Duration(milliseconds: 500));
      unawaited(container.read(buzzV1ActivityProvider.notifier).syncActivity());
      async.flushMicrotasks();
      expect(queries(), hasLength(7));
      session.signal();
      async.elapse(const Duration(seconds: 2));
      expect(queries(), hasLength(8));

      session.signal();
      lifecycle.set(AppLifecycleState.paused);
      session.signal();
      ready();
      async.elapse(const Duration(seconds: 30));
      expect(queries(), hasLength(8));

      // Signals arriving in the background do not arm timers that fire on
      // resume.
      session.signal();
      ready();
      lifecycle.set(AppLifecycleState.resumed);
      async.elapse(const Duration(seconds: 15));
      expect(queries(), hasLength(9));

      container.dispose();
      expect(session.unfollowed, 1);
    });
  });

  test('saved list startup and resume-reconnect combine at EOSE, with a short '
      'fallback and late-EOSE catch-up', () {
    fakeAsync((async) {
      signalListed = true;
      saved[activityStorageKey(
        _keys.public,
        'https://relay.example.org',
      )] = SavedActivity(
        rows: [parseActivityRow(channelRow('general', at: 1, unread: true))!],
        marker: '1.1',
      );
      final container = start();
      async.flushMicrotasks();
      // Cached rows are shown immediately without firing a pre-EOSE GET.
      expect(
        container.read(buzzV1ActivityProvider)?.status,
        ActivityStatus.ready,
      );
      expect(queries(), isEmpty);

      async.elapse(const Duration(milliseconds: 200));
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.flushMicrotasks();
      expect(queries(), hasLength(1));
      expect(queries().last, startsWith('since='));
      async.elapse(const Duration(seconds: 15));
      expect(queries(), hasLength(1));

      // Resume-reconnect also combines at EOSE into a single read.
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.resumed);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      expect(queries(), hasLength(1));
      async.elapse(const Duration(milliseconds: 200));
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.flushMicrotasks();
      expect(queries(), hasLength(2));
      async.elapse(const Duration(seconds: 15));
      expect(queries(), hasLength(2));

      // If EOSE misses the fallback, fallback reads and late EOSE still
      // schedules catch-up so nothing falls in the gap.
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      async.flushMicrotasks();
      lifecycle.set(AppLifecycleState.resumed);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 1));
      expect(queries(), hasLength(3));
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.elapse(const Duration(seconds: 10));
      expect(queries(), hasLength(4));
    });
  });

  test('background discovery skips subscribing, background disconnect detaches '
      'to avoid replay, and resume restores even if still connected', () {
    fakeAsync((async) {
      signalListed = true;
      holdDiscovery = Completer<void>();
      start();
      async.flushMicrotasks();

      lifecycle.set(AppLifecycleState.paused);
      holdDiscovery!.complete();
      async.flushMicrotasks();
      expect(session.follows, isEmpty);

      // Resume with the socket still connected restores the subscription.
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(session.follows, hasLength(1));
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      async.flushMicrotasks();

      // Background disconnect detaches so a background reconnect (e.g.
      // notification reply) neither replays nor re-subscribes.
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      async.flushMicrotasks();
      expect(session.unfollowed, 1);

      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      expect(session.follows, hasLength(1));

      // Resume while that socket stayed connected restores the subscription.
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(session.follows, hasLength(2));
    });
  });

  test('pending follow survives a short connected background switch and '
      'detaches immediately on background disconnect', () {
    fakeAsync((async) {
      signalListed = true;
      saved[activityStorageKey(
        _keys.public,
        'https://relay.example.org',
      )] = SavedActivity(
        rows: [parseActivityRow(channelRow('general', at: 1, unread: true))!],
        marker: '1.1',
      );
      final connectedFollow = Completer<void>();
      session.holdFollow = connectedFollow;
      start();
      async.flushMicrotasks();
      expect(session.follows, hasLength(1));
      expect(queries(), isEmpty);

      // Order 1: switch away while follow() is still awaiting EOSE on a
      // connected socket; EOSE arrives in the background without fetching.
      lifecycle.set(AppLifecycleState.paused);
      session.follows.last.onStatus(RelaySubscriptionStatus.ready);
      connectedFollow.complete();
      async.flushMicrotasks();
      expect(session.unfollowed, 0);
      expect(queries(), isEmpty);

      // Returning on the same socket keeps the subscription, reads right away
      // (no 1 s wait for an EOSE that already arrived), and hears later signals.
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(session.follows, hasLength(1));
      expect(queries(), hasLength(1));
      session.signal();
      async.elapse(const Duration(seconds: 2));
      expect(queries(), hasLength(2));

      // Order 2: background disconnect while a new follow() is still pending
      // cancels immediately at registration so a background connect cannot
      // replay it.
      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      async.flushMicrotasks();
      expect(session.unfollowed, 1);

      final pendingDisconnect = Completer<void>();
      session.holdFollow = pendingDisconnect;
      lifecycle.set(AppLifecycleState.resumed);
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      expect(session.follows, hasLength(2));

      lifecycle.set(AppLifecycleState.paused);
      session.set(SessionStatus.disconnected);
      async.flushMicrotasks();
      // Detached before the pending subscribeLive future settles.
      expect(session.unfollowed, 2);

      // A background connect (e.g. notification reply) does not resubscribe.
      session.set(SessionStatus.connected);
      async.flushMicrotasks();
      expect(session.follows, hasLength(2));

      pendingDisconnect.complete();
      async.flushMicrotasks();
      expect(session.unfollowed, 2);

      // Resuming on that socket restores the subscription cleanly.
      session.holdFollow = null;
      lifecycle.set(AppLifecycleState.resumed);
      async.flushMicrotasks();
      expect(session.follows, hasLength(3));
    });
  });

  test('rediscovery after 404 detaches the signal when buzz_v1 disappears, '
      'resumes on reconnect, and replaces a rotated signer', () {
    fakeAsync((async) {
      signalListed = true;
      final container = start();
      async.flushMicrotasks();
      expect(session.follows, hasLength(1));

      // Path 1: Activity returns 404, then NIP-11 omits buzz_v1.
      advertised = false;
      relay.queued.add(http.Response('', 404));
      unawaited(container.read(buzzV1ActivityProvider.notifier).syncActivity());
      async.flushMicrotasks();
      expect(session.unfollowed, 1);

      // Reconnecting while still absent does not re-subscribe.
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(session.follows, hasLength(1));

      // Once buzz_v1 returns on a later reconnect, signal resumes.
      advertised = true;
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(session.follows, hasLength(2));

      // Path 2: Activity returns 404, then NIP-11 returns 404.
      advertised = Nip11StatusException(
        404,
        Uri.parse('https://relay.example.org/'),
      );
      relay.queued.add(http.Response('', 404));
      unawaited(container.read(buzzV1ActivityProvider.notifier).syncActivity());
      async.flushMicrotasks();
      expect(session.unfollowed, 2);

      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(session.follows, hasLength(2));

      // Resumes again when the relay advertises buzz_v1 and signal.
      advertised = true;
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      async.elapse(const Duration(seconds: 10));
      expect(session.follows, hasLength(3));

      // Signer rotation on rediscovery replaces the subscription so the new
      // key is accepted and the old key is ignored.
      signalAuthor = hex('3');
      relay.queued.add(http.Response('', 404));
      unawaited(container.read(buzzV1ActivityProvider.notifier).syncActivity());
      async.flushMicrotasks();
      expect(session.unfollowed, 3);
      expect(session.follows, hasLength(4));

      final before = queries().length;
      session.signal(author: hex('2'));
      async.elapse(const Duration(seconds: 2));
      expect(queries(), hasLength(before));

      session.signal(author: hex('3'));
      async.elapse(const Duration(seconds: 2));
      expect(queries(), hasLength(before + 1));
    });
  });

  test('the read-state signal is asked for again after a session rebuild, not '
      'after a reconnect', () async {
    signalListed = true;
    final container = start();
    await pumpEventQueue();
    Future<void> reconnect() async {
      session.set(SessionStatus.reconnecting);
      session.set(SessionStatus.connected);
      await pumpEventQueue();
    }

    await reconnect();
    expect(session.follows, hasLength(1));
    session.owner = Object();
    await reconnect();
    expect(session.follows, hasLength(2));
    container.dispose();
    expect(session.unfollowed, 1);
  });

  test('a relay that does not list the read-state signal is not asked for '
      'it', () async {
    start();
    await pumpEventQueue();
    expect(session.follows, isEmpty);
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
        savedPrefsProvider.overrideWithValue(prefs),
        outboxDirectoryLookupProvider.overrideWithValue(() async => root),
        buzzV1CarrySourceProvider.overrideWithValue(carry),
        buzzV1CarryChangesProvider.overrideWith((ref) => null),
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
                'supported_extensions': [
                  'buzz-v1-carry-state',
                  'buzz-v1-follow-sync',
                  'buzz-v1-read-state-signal',
                ],
                'self': hex('2'),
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
      (
        activity: true,
        carryState: true,
        followSync: true,
        signalAuthor: hex('2'),
      ),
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

  for (final watched in [true, false]) {
    for (final restrict in [true, false]) {
      test(
        'old Activity closes immediately on ${restrict ? "restriction" : "switch"} (watched: $watched)',
        () {
          fakeAsync((clock) {
            signalListed = true;
            final container = start();
            clock.flushMicrotasks();
            final allowed = lastCanSend!;
            expect(allowed(), isTrue);
            expect(session.follows.single.filter.toJson()['#p'], [
              _keys.public,
            ]);
            final before = relay.requests.length;
            if (!watched) stopWatching();
            if (restrict) {
              unawaited(container.read(ageSignalProvider.notifier).request());
              clock.flushMicrotasks();
            } else {
              config.switchTo('https://other.example.org', nsec: other.nsec);
            }
            expect(allowed(), isFalse);
            session.owner = Object();
            reconnect();
            clock.elapse(const Duration(minutes: 1));
            for (final sub in session.follows.skip(1)) {
              expect(sub.filter.toJson()['#p'], [other.public]);
            }
            for (final request in relay.requests.skip(before)) {
              final token = request.headers['authorization']!.split(' ').last;
              final event =
                  jsonDecode(utf8.decode(base64.decode(token))) as Map;
              expect(event['pubkey'], other.public);
            }
          });
        },
      );
    }
  }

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

class TestCarrySource implements CarryoverSource {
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
  bool get storesNothing =>
      carryInputs.contexts.isEmpty && carryInputs.overridden.isEmpty;

  @override
  CarryInputs inputs() => carryInputs;
}
