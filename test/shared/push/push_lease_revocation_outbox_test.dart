import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/community/community_storage.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/push/push_bridge.dart';
import 'package:buzz/shared/push/ios_push_lifecycle.dart';
import 'package:buzz/shared/push/push_lease_revocation_outbox.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:buzz/shared/relay/relay_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import '../../helpers/hosted_journey_fixture.dart';
import '../../helpers/strict_nip_fi_relay.dart';
import '../community/community_storage_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSecureStorage secure;
  late BuzzPushLeaseRevocationStorage storage;
  late _Clock clock;
  late _WakeScheduler scheduler;
  late nostr.Keys keys;
  setUp(() {
    secure = FakeSecureStorage();
    storage = BuzzPushLeaseRevocationStorage(secure: secure);
    clock = _Clock(1_000_000);
    scheduler = _WakeScheduler();
    keys = nostr.Keys.generate();
  });
  test(
    'record schema preserves optional epoch and legacy unknown expiry',
    () async {
      final legacy = _record(keys: keys, clock: clock).toJson()
        ..['expiresAt'] = null;
      final record = BuzzPushLeaseRevocationRecord.fromJson(legacy);
      expect(record.expiresAt, isNull);
      expect(record.pushLifecycleEpoch, isNull);
      expect(record.toJson(), isNot(contains('pushLifecycleEpoch')));
      final current = BuzzPushLeaseRevocationRecord.fromJson({
        ...legacy,
        'pushLifecycleEpoch': 'epoch-1',
      }).copyWith(generation: 8, attemptCount: 1);
      expect(current.toJson()['pushLifecycleEpoch'], 'epoch-1');
      for (final invalid in [
        {...legacy, 'unknown': 1},
        {...legacy}..remove('expiresAt'),
        {...legacy, 'pushLifecycleEpoch': null},
        {...legacy, 'pushLifecycleEpoch': ''},
        {...legacy, 'pushLifecycleEpoch': 3},
      ]) {
        expect(
          () => BuzzPushLeaseRevocationRecord.fromJson(invalid),
          throwsFormatException,
        );
      }
      await secure.write(
        key: 'buzz_push_lease_revocations_v1',
        value: jsonEncode([legacy]),
      );
      expect((await storage.loadAll()).single.expiresAt, isNull);
    },
  );
  test(
    'iOS storage migration validates all input and preserves interrupted imports',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final old = _record(keys: keys, clock: clock).toJson()
        ..['expiresAt'] = null;
      const oldKey = 'buzz_push_lease_revocations_v1';
      final tracking = _MigrationSecureStorage();
      final migrated = BuzzPushLeaseRevocationStorage(secure: tracking);
      await tracking.write(key: oldKey, value: jsonEncode([old]));
      final records = await migrated.loadAll();
      expect(records.single.expiresAt, isNull);
      tracking.failDelete = true;
      await expectLater(
        migrated.replaceAll([records.single.copyWith(generation: 8)]),
        throwsStateError,
      );
      expect(await tracking.read(key: oldKey), isNotNull);
      expect((await migrated.loadAll()).single.generation, 8);
      expect(tracking.deviceOptions, isNotEmpty);
      for (final options in tracking.deviceOptions) {
        expect(
          options?.accessibility,
          KeychainAccessibility.first_unlock_this_device,
        );
        expect(options?.synchronizable, isFalse);
      }
      tracking.failDelete = false;
      await migrated.replaceAll(await migrated.loadAll());
      expect(await tracking.read(key: oldKey), isNull);
      expect((await migrated.loadAll()).single.expiresAt, isNull);
      await tracking.write(
        key: oldKey,
        value: jsonEncode([
          {...old, 'extra': true},
        ]),
      );
      await expectLater(migrated.loadAll(), throwsFormatException);
      expect(await tracking.read(key: oldKey), isNotNull);
    },
  );
  testWidgets(
    'iOS copied and pre-format queues are evidence, not authority or timers',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final native = _NativeLifecycle();
      final overlay = _LifecycleStore();
      final lifecycle = IosPushLifecycle(coordinator: native, store: overlay);
      final community = _community(keys);
      final prepared = await lifecycle.prepare(community);
      final old = _record(
        keys: keys,
        clock: clock,
        installationId: prepared.pushLeaseInstallationId!,
        pushLifecycleEpoch: 'copied-epoch',
      );
      final legacy = {...old.toJson()}
        ..remove('pushLifecycleEpoch')
        ..['expiresAt'] = null;
      await secure.write(
        key: 'buzz_push_lease_revocations_v1',
        value: jsonEncode([
          legacy,
          old.copyWith(expiresAt: clock.seconds).toJson(),
        ]),
      );
      var calls = 0;
      final outbox = BuzzPushLeaseRevocationOutbox(
        storage: storage,
        publisher: (_) async => calls++,
        lifecycle: lifecycle,
        now: clock.call,
        scheduleWake: scheduler.schedule,
      );
      addTearDown(outbox.dispose);
      addTearDown(() => pushLeaseCleanupError.value = null);
      await outbox.start();
      await outbox.trigger();
      final evidence = await storage.loadAll();
      expect(calls, 0);
      expect(evidence, hasLength(2));
      expect(evidence.every((record) => record.attemptCount == 0), isTrue);
      expect(scheduler._wakes, isEmpty);
      expect(pushLeaseCleanupError.value, contains('epoch'));
      final emptyOverlay = _LifecycleStore();
      final queueOnly = BuzzPushLeaseRevocationOutbox(
        storage: storage,
        publisher: (_) async => calls++,
        lifecycle: IosPushLifecycle(coordinator: native, store: emptyOverlay),
        now: clock.call,
        scheduleWake: scheduler.schedule,
      );
      addTearDown(queueOnly.dispose);
      await queueOnly.enqueue(
        _record(keys: keys, clock: clock, pushLifecycleEpoch: native.epoch),
      );
      await queueOnly.start();
      expect(calls, 0);
      expect(emptyOverlay.value, isNull);
      expect(await storage.loadAll(), hasLength(3));
      expect(scheduler._wakes, isEmpty);
      // A local append must not reopen earlier quarantine, even on I/O failure.
      native.failure = StateError('native temporarily unavailable');
      await queueOnly.trigger();
      await queueOnly.enqueue(
        _record(keys: keys, clock: clock, installationId: '1' * 32),
      );
      await tester.pump();
      final resolutions = native.resolutions;
      expect(scheduler._wakes, hasLength(1));
      scheduler._wakes.single.fire();
      await tester.pump();
      expect(native.resolutions, resolutions + 1);
      expect(scheduler._wakes, hasLength(1));
      expect(await storage.loadAll(), hasLength(4));
      expect(calls, 0);
      await queueOnly.trigger();
      expect(native.resolutions, resolutions + 5);
      await tester.pump();
      expect(scheduler._wakes, hasLength(1));
      debugDefaultTargetPlatformOverride = null;
    },
  );
  test(
    'iOS inactive sibling removal after membership reload survives retries and keeps quarantine',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final native = _NativeLifecycle();
      final lifecycle = IosPushLifecycle(
        coordinator: native,
        store: _LifecycleStore(),
      );
      final memberships = CommunityStorage(secure: secure);
      final desired = buildDesiredBuzzPushSubscriptions(myPubkey: keys.public);
      final active = _community(nostr.Keys.generate());
      var owned = (await lifecycle.prepareAll([active, _community(keys)])).last;
      owned = await lifecycle.update(
        owned,
        owned.pushSubscriptionState
            .withDesired(desired)
            .withAccepted(subscriptions: desired, generation: 4),
      );
      await memberships.saveAll([active, owned]);
      await memberships.saveActiveId(active.id);
      final reloaded = (await memberships.loadAll()).last;
      expect(reloaded.pushLifecycleEpoch, isNull);
      expect(await memberships.loadActiveId(), isNot(reloaded.id));
      final published = <BuzzPushLeaseRevocationRecord>[];
      var offline = true;
      BuzzPushLeaseRevocationOutbox create() => BuzzPushLeaseRevocationOutbox(
        storage: storage,
        lifecycle: lifecycle,
        publisher: (record) async {
          published.add(record);
          if (offline) throw StateError('offline');
        },
        now: clock.call,
        jitter: () => 0,
        reportError: (_, _) {},
        scheduleWake: scheduler.schedule,
      );
      final first = create();
      await first.enqueue(
        _record(
          keys: keys,
          clock: clock,
          installationId: owned.pushLeaseInstallationId!,
        ),
      );
      expect(
        await first.enqueueCommunity(
          reloaded,
          readGrants: () async => fail('iOS enqueue must not read grants'),
        ),
        isTrue,
      );
      await memberships.remove(reloaded.id);
      expect((await memberships.loadAll()).single.id, active.id);
      await first.trigger();
      first.dispose();
      expect(published.single.generation, 6);
      expect(published.single.pushLifecycleEpoch, native.epoch);
      final reserved = (await storage.loadAll()).singleWhere(
        (r) => r.pushLifecycleEpoch != null,
      );
      expect(reserved.generation, 7);
      expect(reserved.attemptCount, 1);
      expect(reserved.expiresAt, isNull);
      expect(reserved.nextAttemptAt, clock.seconds + 15);
      final restarted = create();
      addTearDown(restarted.dispose);
      await restarted.trigger();
      expect(published, hasLength(1));
      clock.seconds = reserved.nextAttemptAt;
      offline = false;
      await restarted.trigger();
      expect(published.last.generation, 7);
      expect(published.last.pushLifecycleEpoch, native.epoch);
      expect((await storage.loadAll()).single.pushLifecycleEpoch, isNull);
      native.epoch = 'replacement';
      expect(await restarted.enqueueCommunity(reloaded), isTrue);
      await restarted.trigger();
      expect(published, hasLength(2));
      expect(await storage.loadAll(), hasLength(2));
    },
  );
  test(
    'iOS enqueue stays local with held native resolution and never adopts',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final native = _NativeLifecycle();
      final overlay = _LifecycleStore();
      final lifecycle = IosPushLifecycle(coordinator: native, store: overlay);
      var owned = await lifecycle.prepare(_community(keys));
      owned = await lifecycle.update(
        owned,
        owned.pushSubscriptionState.withReservedGeneration(4),
      );
      final overlayBefore = overlay.value;
      var calls = 0;
      final outbox = BuzzPushLeaseRevocationOutbox(
        storage: storage,
        lifecycle: lifecycle,
        publisher: (_) async => calls++,
        now: clock.call,
        reportError: (_, _) {},
        scheduleWake: scheduler.schedule,
      );
      addTearDown(outbox.dispose);
      await outbox.enqueueCommunity(owned);
      final held = Completer<IosPushLifecycleState>();
      native.held = held;
      native.started = Completer<void>();
      final draining = outbox.start();
      await native.started!.future;
      final resolutions = native.resolutions;
      final newer = owned.copyWith(
        pushSubscriptionState: owned.pushSubscriptionState
            .withReservedGeneration(8),
      );
      expect(
        await outbox
            .enqueueCommunity(
              newer,
              readGrants: () async =>
                  fail('must not read or enroll native grants'),
            )
            .timeout(const Duration(seconds: 2)),
        isTrue,
      );
      await outbox.enqueueCommunity(Community.fromJson(owned.toJson()));
      expect((await storage.loadAll()).single.generation, 10);
      expect((await storage.loadAll()).single.pushLifecycleEpoch, native.epoch);
      expect(native.resolutions, resolutions);
      expect(scheduler._wakes, isEmpty);
      expect(overlay.value, overlayBefore);
      held.complete(
        IosPushLifecycleState(epoch: 'replacement', adoptLegacy: true),
      );
      await draining;
      expect(calls, 0);
      expect(scheduler._wakes, isEmpty);
      expect((await storage.loadAll()).single.attemptCount, 0);
      expect(overlay.value, overlayBefore);
      native.held = null;
      native.started = null;
      native.adoptLegacy = true;
      final emptyOverlay = _LifecycleStore();
      final errors = <Object>[];
      final queueOnly = BuzzPushLeaseRevocationOutbox(
        storage: storage,
        lifecycle: IosPushLifecycle(coordinator: native, store: emptyOverlay),
        publisher: (_) async => calls++,
        now: clock.call,
        reportError: (error, _) => errors.add(error),
        scheduleWake: scheduler.schedule,
      );
      addTearDown(queueOnly.dispose);
      final portable = Community.fromJson(newer.toJson());
      expect(await queueOnly.enqueueCommunity(portable), isTrue);
      final unaddressed = Community(
        id: 'legacy',
        name: 'Legacy',
        relayUrl: portable.relayUrl,
        pubkey: keys.public,
        nsec: keys.nsec,
        addedAt: portable.addedAt,
        pushNotificationsEnabled: true,
        pushSubscriptionState: portable.pushSubscriptionState,
      );
      expect(await queueOnly.enqueueCommunity(unaddressed), isFalse);
      expect(errors.single.toString(), contains('uncertain'));
      final before = jsonEncode([
        for (final r in await storage.loadAll()) r.toJson(),
      ]);
      await queueOnly.trigger();
      expect(
        jsonEncode([for (final r in await storage.loadAll()) r.toJson()]),
        before,
      );
      expect(calls, 0);
      expect(emptyOverlay.value, isNull);
    },
  );
  test(
    'iOS rechecks authority after reservation before an injected publisher',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final native = _NativeLifecycle();
      final lifecycle = IosPushLifecycle(
        coordinator: native,
        store: _LifecycleStore(),
      );
      var owned = await lifecycle.prepare(_community(keys));
      owned = await lifecycle.update(
        owned,
        owned.pushSubscriptionState.withReservedGeneration(4),
      );
      var calls = 0;
      final hooked = _HookedRevocationStorage(secure: secure);
      final raced = BuzzPushLeaseRevocationOutbox(
        storage: hooked,
        lifecycle: lifecycle,
        publisher: (_) async => calls++,
        now: clock.call,
        reportError: (_, _) {},
        scheduleWake: scheduler.schedule,
      );
      addTearDown(raced.dispose);
      await raced.enqueueCommunity(owned);
      hooked.afterWrite = () => native.epoch = 'replacement';
      await raced.start();
      expect(calls, 0);
      expect(scheduler._wakes, isEmpty);
      final pending = (await storage.loadAll()).single;
      expect(pending.attemptCount, 1);
      expect(pending.pushLifecycleEpoch, 'epoch-1');
    },
  );
  test(
    'iOS production publisher rechecks exact authority after hosted auth',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final native = _NativeLifecycle();
      final lifecycle = IosPushLifecycle(
        coordinator: native,
        store: _LifecycleStore(),
      );
      final relay = StrictNipFiRelay();
      var discoveries = 0;
      final server = await relay.serve((origin) {
        discoveries++;
        return _descriptorJson(origin, nostr.Keys.generate().public);
      });
      addTearDown(() => server.close(force: true));
      final origin = 'ws://127.0.0.1:${server.port}';
      relay.issue(
        'hosted-token',
        relayUrl: origin,
        expiresAt: clock.seconds + 10_000_000_000,
      );
      final owned = await lifecycle.prepare(
        _community(keys).copyWith(relayUrl: origin),
      );
      final record = BuzzPushLeaseRevocationRecord(
        relayUrl: 'http://127.0.0.1:${server.port}',
        relayOrigin: origin,
        memberPubkey: keys.public,
        nsec: keys.nsec,
        installationId: owned.pushLeaseInstallationId!,
        pushLifecycleEpoch: owned.pushLifecycleEpoch,
        generation: 7,
        expiresAt: null,
        attemptCount: 0,
        nextAttemptAt: 0,
      );
      final auth = _AssertingRelayAuth();
      addTearDown(auth.dispose);
      FlutterSecureStorage.setMockInitialValues({});
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('buzz/push'),
        (_) async => {
          'epoch': 'native-current',
          'adoptLegacy': false,
          'installationIds': <String, String>{},
        },
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          const MethodChannel('buzz/push'),
          null,
        ),
      );
      await expectLater(
        publishBuzzPushLeaseRevocation(record, relayAuth: auth),
        throwsA(isA<IosPushLifecycleException>()),
      );
      expect(discoveries, 0);
      auth.beforeHeadersReturn = () async => native.epoch = 'replacement';
      await expectLater(
        publishBuzzPushLeaseRevocation(
          record,
          relayAuth: auth,
          lifecycle: lifecycle,
        ),
        throwsA(isA<IosPushLifecycleException>()),
      );
      expect(discoveries, 1);
      expect(auth.configs, hasLength(1));
      expect(relay.upgrades, isEmpty);
      native.epoch = 'epoch-1';
      auth.beforeHeadersReturn = null;
      await publishBuzzPushLeaseRevocation(
        record,
        relayAuth: auth,
        lifecycle: lifecycle,
      );
      expect(relay.upgrades, hasLength(1));
    },
  );
  test(
    'revocation and tombstone sockets carry the hosted relay assertion',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final relay = StrictNipFiRelay();
      final server = await relay.serve(
        (origin) => _descriptorJson(origin, nostr.Keys.generate().public),
      );
      addTearDown(() => server.close(force: true));
      final origin = 'ws://127.0.0.1:${server.port}';
      final upgrades = relay.upgrades;
      relay.issue(
        'hosted-token',
        relayUrl: origin,
        expiresAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
      );
      final auth = _AssertingRelayAuth();
      addTearDown(auth.dispose);
      await publishBuzzPushLeaseRevocation(
        BuzzPushLeaseRevocationRecord(
          relayUrl: 'http://127.0.0.1:${server.port}',
          relayOrigin: origin,
          memberPubkey: keys.public,
          nsec: keys.nsec,
          installationId: 'c' * 32,
          generation: 7,
          expiresAt: null,
          attemptCount: 0,
          nextAttemptAt: 0,
        ),
        relayAuth: auth,
      );
      expect(
        upgrades.single.value('nostr-federated-identity'),
        'Bearer hosted-token',
      );
      expect(auth.configs.single.baseUrl, 'http://127.0.0.1:${server.port}');
      expect(auth.configs.single.nsec, keys.nsec);
      expect(auth.backgrounds.single, isTrue);
      expect(auth.freshes.single, isTrue);
      _mockEndpointGrant(origin);
      final container = ProviderContainer(
        overrides: [hostedRelayAuthProvider.overrideWithValue(auth)],
      );
      addTearDown(container.dispose);
      await container.read(communityPushLeaseDeactivatorProvider)(
        await iosPushLifecycle.prepare(
          _community(keys).copyWith(relayUrl: origin),
        ),
        generation: 9,
      );
      expect(upgrades, hasLength(2));
      expect(
        upgrades.last.value('nostr-federated-identity'),
        'Bearer hosted-token',
      );
      expect(auth.configs.last.baseUrl, 'http://127.0.0.1:${server.port}');
      expect(auth.configs.last.nsec, keys.nsec);
      expect(auth.backgrounds.last, isTrue);
    },
  );
  test(
    'tombstone gets its own assertion from an enforcing relay\'s issuer',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final f = HostedJourneyFixture()..organizationBound = keys.public;
      final server = await f.relay.serve(
        (origin) => _descriptorJson(origin, nostr.Keys.generate().public),
      );
      addTearDown(() => server.close(force: true));
      final origin = 'ws://127.0.0.1:${server.port}';
      await f.signInOrganization();
      final organization = BuilderlabAccountClient(
        accountOrigin: HostedJourneyFixture.organizationOrigin,
        httpClient: f.organizationClient(),
      );
      addTearDown(organization.dispose);
      final auth = HostedRelayAuth(
        BuilderlabAccountClient(),
        organization: organization,
        organizationRelay: (relay) => relay.host == '127.0.0.1',
        enabled: true,
      );
      addTearDown(auth.dispose);
      _mockEndpointGrant(origin);
      final container = ProviderContainer(
        overrides: [hostedRelayAuthProvider.overrideWithValue(auth)],
      );
      addTearDown(container.dispose);
      await container.read(communityPushLeaseDeactivatorProvider)(
        await iosPushLifecycle.prepare(
          _community(keys).copyWith(relayUrl: origin),
        ),
        generation: 9,
      );
      expect(f.relay.upgrades, hasLength(1));
      expect(f.relay.refusals, isEmpty);
    },
  );
  test('a tombstone refusal reports only while its community or no one is '
      'the member reports name', () async {
    // the outbox still publishes the removed community's tombstone.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'ws://127.0.0.1:${server.port}';
    server.listen((request) async {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.add(jsonEncode(['AUTH', 'challenge']));
        socket.listen((message) {
          final frame = jsonDecode(message as String) as List<dynamic>;
          final event = frame[1] as Map<String, dynamic>;
          final accepted = frame.first == 'AUTH';
          socket.add(
            jsonEncode([
              'OK',
              event['id'],
              accepted,
              accepted ? '' : 'invalid: bad signature',
            ]),
          );
        });
        return;
      }
      request.response
        ..headers.contentType = ContentType('application', 'nostr+json')
        ..write(
          jsonEncode(_descriptorJson(origin, nostr.Keys.generate().public)),
        )
        ..close();
    });
    final auth = _AssertingRelayAuth();
    addTearDown(auth.dispose);
    final record = BuzzPushLeaseRevocationRecord(
      relayUrl: 'http://127.0.0.1:${server.port}',
      relayOrigin: origin,
      memberPubkey: keys.public,
      nsec: keys.nsec,
      installationId: 'c' * 32,
      generation: 7,
      expiresAt: null,
      attemptCount: 0,
      nextAttemptAt: 0,
    );
    final diagnostics = _RecordingDiagnostics()
      ..setMember(nostr.Keys.generate().public);
    await expectLater(
      publishBuzzPushLeaseRevocation(
        record,
        relayAuth: auth,
        diagnostics: diagnostics,
      ),
      throwsA(anything),
    );
    expect(diagnostics.operations, isEmpty);
    diagnostics.setMember(keys.public);
    await expectLater(
      publishBuzzPushLeaseRevocation(
        record,
        relayAuth: auth,
        diagnostics: diagnostics,
      ),
      throwsA(anything),
    );
    expect(diagnostics.operations, [DiagnosticOperation.relayRejection]);
    // With no member set, as after the last community is removed, the report
    // carries the install identifier.
    diagnostics.setMember(null);
    await expectLater(
      publishBuzzPushLeaseRevocation(
        record,
        relayAuth: auth,
        diagnostics: diagnostics,
      ),
      throwsA(anything),
    );
    expect(diagnostics.operations, [
      DiagnosticOperation.relayRejection,
      DiagnosticOperation.relayRejection,
    ]);
  });
  test('a relay origin drops only its scheme\'s default port', () {
    for (final (url, origin) in [
      ('wss://relay.example:443', 'wss://relay.example'),
      ('ws://relay.example:80', 'ws://relay.example'),
      ('wss://relay.example:8443', 'wss://relay.example:8443'),
    ]) {
      expect(canonicalBuzzPushRelayOrigin(url), origin);
    }
  });
  test('community removal journals one precise lease address', () async {
    final outbox = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async {},
    );
    final community = _community(keys).copyWith(
      pushSubscriptionState: const BuzzPushLeaseSubscriptionState.desired()
          .withReservedGeneration(4),
    );
    final grant = _grant(expiresAt: clock.seconds + 3600);
    await outbox.enqueueCommunity(community, readGrants: () async => [grant]);
    await outbox.enqueueCommunity(community, readGrants: () async => [grant]);
    final records = await storage.loadAll();
    expect(records, hasLength(1));
    expect(
      records.single.leaseAddress,
      '${keys.public}|wss://relay.example|${community.pushLeaseInstallationId}',
    );
    expect(records.single.generation, 6);
    expect(records.single.expiresAt, grant.expiresAt);
    expect(records.single.relayUrl, 'https://relay.example/');
  });
  test('removal without a grant retains cleanup through restart', () async {
    final community = _community(keys).copyWith(
      pushSubscriptionState: const BuzzPushLeaseSubscriptionState.desired()
          .withReservedGeneration(4),
    );
    final first = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async => throw StateError('offline'),
    );
    expect(
      await first.enqueueCommunity(community, readGrants: () async => []),
      isTrue,
    );
    await first.trigger();
    first.dispose();
    final pending = (await storage.loadAll()).single;
    expect(pending.installationId, community.pushLeaseInstallationId);
    expect(pending.expiresAt, isNull);
    clock.seconds = pending.nextAttemptAt;
    final published = <BuzzPushLeaseRevocationRecord>[];
    final restarted = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (record) async => published.add(record),
    );
    await restarted.trigger();
    expect(published.single.installationId, community.pushLeaseInstallationId);
    expect(published.single.generation, 7);
    expect(await storage.loadAll(), isEmpty);
    restarted.dispose();
  });
  test('legacy community revokes its grant-addressed lease', () async {
    final outbox = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async {},
    );
    final community = Community(
      id: 'legacy',
      name: 'Legacy',
      relayUrl: 'wss://relay.example',
      pubkey: keys.public,
      nsec: keys.nsec,
      pushNotificationsEnabled: true,
      pushSubscriptionState: const BuzzPushLeaseSubscriptionState.desired()
          .withReservedGeneration(4),
      addedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );
    final grant = _grant(expiresAt: clock.seconds + 3600);
    await outbox.enqueueCommunity(community, readGrants: () async => [grant]);
    expect(
      (await storage.loadAll()).single.leaseAddress,
      '${keys.public}|wss://relay.example|${grant.installationId}',
    );
  });
  test('concurrent reconnect and resume triggers share one attempt', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    var calls = 0;
    final outbox = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async {
        calls += 1;
        if (!started.isCompleted) started.complete();
        await release.future;
      },
    );
    await outbox.enqueue(_record(keys: keys, clock: clock));
    final startup = outbox.start();
    await started.future;
    final reconnect = outbox.trigger();
    final resume = outbox.trigger();
    expect(calls, 1);
    expect(identical(reconnect, resume), isTrue);
    release.complete();
    await Future.wait([startup, reconnect, resume]);
    expect(calls, 1);
    expect(await storage.loadAll(), isEmpty);
  });
  test('failure reserves durable backoff and restart waits for it', () async {
    var failedCalls = 0;
    final first = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async {
        failedCalls += 1;
        throw StateError('offline');
      },
    );
    await first.enqueue(_record(keys: keys, clock: clock));
    await first.trigger();
    final pending = (await storage.loadAll()).single;
    expect(failedCalls, 1);
    expect(pending.attemptCount, 1);
    expect(pending.generation, 8);
    expect(pending.nextAttemptAt, clock.seconds + 15);
    var restartedCalls = 0;
    final restarted = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async => restartedCalls += 1,
    );
    await restarted.start();
    await restarted.trigger();
    await restarted.trigger();
    expect(restartedCalls, 0);
    clock.seconds = pending.nextAttemptAt;
    await restarted.trigger();
    expect(restartedCalls, 1);
    expect(await storage.loadAll(), isEmpty);
  });
  test('repeated failed restarts cannot create a retry storm', () async {
    await storage.replaceAll([_record(keys: keys, clock: clock)]);
    var calls = 0;
    for (var restart = 0; restart < 4; restart += 1) {
      final outbox = _outbox(
        storage: storage,
        clock: clock,
        scheduler: scheduler,
        publisher: (_) async {
          calls += 1;
          throw StateError('offline');
        },
      );
      await outbox.start();
      await Future.wait([outbox.trigger(), outbox.trigger(), outbox.trigger()]);
      outbox.dispose();
    }
    expect(calls, 1);
    final pending = (await storage.loadAll()).single;
    expect(pending.attemptCount, 1);
    expect(pending.nextAttemptAt, greaterThan(clock.seconds));
  });
  test('retry delay grows exponentially and remains bounded', () async {
    await storage.replaceAll([
      _record(
        keys: keys,
        clock: clock,
      ).copyWith(expiresAt: clock.seconds + 10_000_000),
    ]);
    final outbox = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async => throw StateError('offline'),
    );
    final delays = <int>[];
    for (var attempt = 0; attempt < 14; attempt += 1) {
      await outbox.trigger();
      final pending = (await storage.loadAll()).single;
      delays.add(pending.nextAttemptAt - clock.seconds);
      clock.seconds = pending.nextAttemptAt;
    }
    expect(delays.take(4), [15, 30, 60, 120]);
    expect(delays.every((delay) => delay <= 6 * 60 * 60), isTrue);
    expect(delays.last, 3 * 60 * 60);
  });
  test('expired lease is erased without a relay attempt', () async {
    final expired = _record(
      keys: keys,
      clock: clock,
    ).copyWith(expiresAt: clock.seconds);
    await storage.replaceAll([expired]);
    var calls = 0;
    final outbox = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async => calls += 1,
    );
    await outbox.start();
    expect(calls, 0);
    expect(await storage.loadAll(), isEmpty);
  });
  test('different records are globally serialized', () async {
    final firstStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    var inFlight = 0;
    var maximumInFlight = 0;
    var calls = 0;
    final outbox = _outbox(
      storage: storage,
      clock: clock,
      scheduler: scheduler,
      publisher: (_) async {
        calls += 1;
        inFlight += 1;
        maximumInFlight = inFlight > maximumInFlight
            ? inFlight
            : maximumInFlight;
        if (calls == 1) {
          firstStarted.complete();
          await releaseFirst.future;
        }
        inFlight -= 1;
      },
    );
    await outbox.enqueue(_record(keys: keys, clock: clock));
    final otherKeys = nostr.Keys.generate();
    await outbox.enqueue(
      _record(keys: otherKeys, clock: clock, installationId: '1' * 32),
    );
    final draining = outbox.trigger();
    await firstStarted.future;
    expect(calls, 1);
    releaseFirst.complete();
    await draining;
    expect(calls, 2);
    expect(maximumInFlight, 1);
    expect(await storage.loadAll(), isEmpty);
  });
}

BuzzPushLeaseRevocationOutbox _outbox({
  required BuzzPushLeaseRevocationStorage storage,
  required _Clock clock,
  required _WakeScheduler scheduler,
  required BuzzPushLeaseRevocationPublisher publisher,
}) => BuzzPushLeaseRevocationOutbox(
  storage: storage,
  publisher: publisher,
  now: clock.call,
  jitter: () => 0,
  reportError: (_, _) {},
  scheduleWake: scheduler.schedule,
);
BuzzPushLeaseRevocationRecord _record({
  required nostr.Keys keys,
  required _Clock clock,
  String installationId = '00000000000000000000000000000000',
  String? pushLifecycleEpoch,
}) => BuzzPushLeaseRevocationRecord(
  relayUrl: 'https://relay.example',
  relayOrigin: 'wss://relay.example',
  memberPubkey: keys.public,
  nsec: keys.nsec,
  installationId: installationId,
  pushLifecycleEpoch: pushLifecycleEpoch,
  generation: 7,
  expiresAt: clock.seconds + 3600,
  attemptCount: 0,
  nextAttemptAt: clock.seconds,
);
BuzzPushEndpointGrant _grant({required int expiresAt}) => BuzzPushEndpointGrant(
  relayOrigin: 'wss://relay.example',
  relayPubkey: 'a' * 64,
  installationId: '0' * 32,
  endpointGrant: 'opaque',
  endpointHash: 'b' * 64,
  endpointEpoch: 1,
  generation: 1,
  expiresAt: expiresAt,
);

class _RecordingDiagnostics extends NoopDiagnosticReporter {
  final operations = <DiagnosticOperation>[];
  String? _member;
  @override
  String? get member => _member;
  @override
  void setMember(String? pubkey) => _member = pubkey;
  @override
  void reportError(
    Object error,
    StackTrace? stackTrace, {
    required DiagnosticOperation operation,
  }) => operations.add(operation);
}

class _Clock {
  _Clock(this.seconds);
  int seconds;
  DateTime call() => DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
}

class _WakeScheduler {
  final List<_ScheduledWake> _wakes = [];
  void Function() schedule(Duration delay, void Function() callback) {
    final wake = _ScheduledWake(callback);
    _wakes.add(wake);
    return () => wake.cancelled = true;
  }
}

class _ScheduledWake {
  _ScheduledWake(this.callback);
  final void Function() callback;
  bool cancelled = false;
  void fire() {
    if (cancelled) throw StateError('Cannot fire a cancelled wake.');
    cancelled = true;
    callback();
  }
}

/// An iOS installation holding one push grant on [origin]'s relay.
void _mockEndpointGrant(String origin) {
  debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(const MethodChannel('buzz/push'), (
    call,
  ) async {
    if (call.method == 'resolvePushLifecycle') {
      return {
        'epoch': 'native-test-epoch',
        'adoptLegacy': true,
        'installationIds': {origin: 'c' * 32},
      };
    }
    expect(call.method, 'endpointGrants');
    return [
      {
        'relayOrigin': origin,
        'relayPubkey': 'a' * 64,
        'installationId': 'c' * 32,
        'endpointGrant': 'grant',
        'endpointHash': 'b' * 64,
        'endpointEpoch': 1,
        'generation': 1,
        'expiresAt': 1752624000,
      },
    ];
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(
      const MethodChannel('buzz/push'),
      null,
    ),
  );
}

class _AssertingRelayAuth extends HostedRelayAuth {
  _AssertingRelayAuth() : super(BuilderlabAccountClient(), enabled: false);
  Future<void> Function()? beforeHeadersReturn;
  final configs = <RelayConfig>[];
  final backgrounds = <bool>[];
  final freshes = <bool>[];
  @override
  Future<Map<String, String>> headers(
    RelayConfig config, {
    bool background = false,
    bool fresh = false,
  }) async {
    configs.add(config);
    backgrounds.add(background);
    freshes.add(fresh);
    await beforeHeadersReturn?.call();
    return {'Nostr-Federated-Identity': 'Bearer hosted-token'};
  }
}

Map<String, dynamic> _descriptorJson(String origin, String relayPubkey) => {
  'supported_extensions': ['nip-er', 'buzz-push-v1'],
  'push': {
    'origin': origin,
    'keys': [
      {'id': 'relay-v1', 'pubkey': relayPubkey, 'current': true},
    ],
    'push_kinds': [9, 40002, 45001, 45003],
    'h_grammar': 'uuid-lowercase',
    'class_support': {
      'apns': ['default'],
    },
    'limitation': {
      'max_lease_ttl': 2592000,
      'max_leases_per_pubkey': 16,
      'max_subscriptions_per_lease': 16,
      'max_kinds': 16,
      'max_authors': 20,
      'max_h': 50,
      'max_tag_values': 20,
      'max_ignore': 8,
      'max_content_len': 65536,
      'max_plaintext_len': 32768,
      'max_endpoint_len': 4096,
      'max_string_len': 512,
    },
  },
};
Community _community(nostr.Keys keys) => Community.create(
  name: 'Test',
  relayUrl: 'wss://relay.example',
  nsec: keys.nsec,
).copyWith(pubkey: keys.public, pushNotificationsEnabled: true);

class _NativeLifecycle implements IosPushLifecycleCoordinator {
  String epoch = 'epoch-1';
  bool adoptLegacy = false;
  int resolutions = 0;
  Object? failure;
  Completer<IosPushLifecycleState>? held;
  Completer<void>? started;
  @override
  Future<IosPushLifecycleState> resolve() async {
    resolutions++;
    if (failure case final error?) throw error;
    if (started case final signal? when !signal.isCompleted) signal.complete();
    return held?.future ??
        IosPushLifecycleState(epoch: epoch, adoptLegacy: adoptLegacy);
  }
}

class _LifecycleStore implements IosPushLifecycleStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String value) async => this.value = value;
}

class _HookedRevocationStorage extends BuzzPushLeaseRevocationStorage {
  _HookedRevocationStorage({required super.secure});
  void Function()? afterWrite;
  @override
  Future<void> replaceAll(
    Iterable<BuzzPushLeaseRevocationRecord> records,
  ) async {
    await super.replaceAll(records);
    afterWrite?.call();
  }
}

class _MigrationSecureStorage extends FakeSecureStorage {
  bool failDelete = false;
  final deviceOptions = <AppleOptions?>[];
  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (key == 'buzz_ios_push_lease_revocations_v1') {
      deviceOptions.add(iOptions);
    }
    await super.write(key: key, value: value, iOptions: iOptions);
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failDelete && key == 'buzz_push_lease_revocations_v1') {
      throw StateError('interrupted import');
    }
    await super.delete(key: key, iOptions: iOptions);
  }
}
