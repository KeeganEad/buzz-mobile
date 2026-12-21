part of 'community_provider_test.dart';

extension _PushCases on _CommunityTests {
  void registerPushCases() {
    test(
      'push notifications default on and opt-out survives restart',
      () async {
        final community = Community.create(
          name: 'Test',
          relayUrl: 'https://test.example.com',
        );
        await communityStorage.save(community);
        container = createContainer();
        await container.read(communityListProvider.future);
        expect(
          (await container.read(
            communityListProvider.future,
          )).single.pushNotificationsEnabled,
          isTrue,
        );

        await container
            .read(communityListProvider.notifier)
            .setPushNotificationsEnabled(community.id, false);
        container.dispose();
        container = createContainer();

        expect(
          (await container.read(
            communityListProvider.future,
          )).single.pushNotificationsEnabled,
          isFalse,
        );
      },
    );

    test(
      'lease retry reserves beyond a locally unaccepted generation',
      () async {
        final subscription = BuzzPushSubscription(
          filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
          notificationClass: 'default',
        );
        final subscriptionState = BuzzPushLeaseSubscriptionState.desired(
          desired: [subscription],
        ).withAccepted(subscriptions: [subscription], generation: 4);
        final community =
            Community.create(
              name: 'Test',
              relayUrl: 'https://test.example.com',
            ).copyWith(
              pushNotificationsEnabled: true,
              pushSubscriptionState: subscriptionState,
            );
        await communityStorage.save(community);
        container = createContainer();
        await container.read(communityListProvider.future);
        final notifier = container.read(communityListProvider.notifier);

        expect(await notifier.reservePushLeaseGeneration(community.id), 5);
        expect(await notifier.reservePushLeaseGeneration(community.id), 6);
        final stored = (await communityStorage.loadAll()).single;
        expect(stored.pushSubscriptionState.acceptedGeneration, 4);
        expect(stored.pushSubscriptionState.generationCursor, 6);
      },
    );

    test('older lease success cannot regress accepted generation', () async {
      final subscription = BuzzPushSubscription(
        filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
        notificationClass: 'default',
      );
      final community =
          Community.create(
            name: 'Test',
            relayUrl: 'https://test.example.com',
          ).copyWith(
            pushNotificationsEnabled: true,
            pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
              desired: [subscription],
            ).withAccepted(subscriptions: [subscription], generation: 6),
          );
      await communityStorage.save(community);
      container = createContainer();
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      expect(
        await notifier.markPushLeaseAccepted(
          community.id,
          subscriptions: const [],
          generation: 5,
        ),
        isFalse,
      );

      final stored = (await communityStorage.loadAll()).single;
      expect(stored.pushSubscriptionState.acceptedGeneration, 6);
      expect(
        stored.pushSubscriptionState.accepted!.single.toJson(),
        subscription.toJson(),
      );
    });

    test('lease success cannot accept stale desired subscriptions', () async {
      final original = BuzzPushSubscription(
        filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
        notificationClass: 'default',
      );
      final replacement = BuzzPushSubscription(
        filter: BuzzPushFilter(kinds: const [9], pTags: ['b' * 64]),
        notificationClass: 'default',
      );
      final community =
          Community.create(
            name: 'Test',
            relayUrl: 'https://test.example.com',
          ).copyWith(
            pushNotificationsEnabled: true,
            pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
              desired: [original],
            ),
          );
      await communityStorage.save(community);
      container = createContainer();
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      final generation = await notifier.reservePushLeaseGeneration(
        community.id,
      );
      await notifier.updateDesiredPushSubscriptions(community.id, [
        replacement,
      ]);

      expect(
        await notifier.markPushLeaseAccepted(
          community.id,
          subscriptions: [original],
          generation: generation,
        ),
        isFalse,
      );

      final stored = (await communityStorage.loadAll()).single;
      expect(stored.pushSubscriptionState.accepted, isNull);
      expect(
        stored.pushSubscriptionState.desired.single.toJson(),
        replacement.toJson(),
      );
    });

    test('opt-out tombstones an in-flight first publication', () async {
      final subscription = BuzzPushSubscription(
        filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
        notificationClass: 'default',
      );
      final community =
          Community.create(
            name: 'Test',
            relayUrl: 'https://test.example.com',
          ).copyWith(
            pushNotificationsEnabled: true,
            pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
              desired: [subscription],
            ),
          );
      await communityStorage.save(community);
      container = createContainer();
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      expect(await notifier.reservePushLeaseGeneration(community.id), 1);
      await notifier.setPushNotificationsEnabled(community.id, false);
      await notifier.markPushLeaseAccepted(
        community.id,
        subscriptions: [subscription],
        generation: 1,
      );

      final stored = (await communityStorage.loadAll()).single;
      expect(stored.pushNotificationsEnabled, isFalse);
      expect(stored.pushSubscriptionState.acceptedGeneration, 2);
      expect(stored.pushSubscriptionState.generationCursor, 2);
      expect(stored.pushSubscriptionState.pendingTombstoneGeneration, isNull);
      expect(deactivationGenerations, [2]);
    });

    test('opt-out persists first and publishes a higher tombstone', () async {
      final subscription = BuzzPushSubscription(
        filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
        notificationClass: 'default',
      );
      final community =
          Community.create(
            name: 'Test',
            relayUrl: 'https://test.example.com',
          ).copyWith(
            pushNotificationsEnabled: true,
            pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
              desired: [subscription],
            ).withAccepted(subscriptions: [subscription], generation: 7),
          );
      await communityStorage.save(community);
      container = createContainer();
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      await notifier.setPushNotificationsEnabled(community.id, false);

      final stored = (await communityStorage.loadAll()).single;
      expect(stored.pushNotificationsEnabled, isFalse);
      expect(stored.pushSubscriptionState.generationCursor, 8);
      expect(stored.pushSubscriptionState.acceptedGeneration, 8);
      expect(stored.pushSubscriptionState.pendingTombstoneGeneration, isNull);
      expect(deactivatedCommunityIds, [community.id]);
      expect(deactivationGenerations, [8]);

      container.dispose();
      container = createContainer();
      expect(
        (await container.read(
          communityListProvider.future,
        )).single.pushNotificationsEnabled,
        isFalse,
      );
    });

    test('turning Android push back on restarts its shown-message record '
        'before the switch is saved', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final directory = Directory.systemTemp.createTempSync('shown-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final store = DirectoryShownMessageStore(directory);
      final community = Community.create(
        name: 'Test',
        relayUrl: 'https://test.example.com',
      ).copyWith(pushNotificationsEnabled: true);
      await communityStorage.save(community);
      // Enrolled long ago, on a whole second as the record keeps it, and no
      // message shown since.
      final enrolled = DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1000 - 3 * 86400000,
        isUtc: true,
      );
      await store.recordBaseline(community.id, enrolled);
      final savedWhenOpened = <bool>[];
      container = createContainer(
        overrides: [
          shownMessageStoreOpenerProvider.overrideWithValue(() async {
            savedWhenOpened.add(
              (await communityStorage.loadAll())
                  .single
                  .pushNotificationsEnabled,
            );
            return store;
          }),
        ],
      );
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      await notifier.setPushNotificationsEnabled(community.id, false);
      expect((await store.newestShown(community.id))?.at, enrolled);
      final turnedOn = DateTime.now().toUtc().subtract(
        const Duration(seconds: 1),
      );
      await notifier.setPushNotificationsEnabled(community.id, true);

      expect(savedWhenOpened, [false]);
      final newest = (await store.newestShown(community.id))!;
      expect(newest.at.isBefore(turnedOn), isFalse);
      expect(newest.baseline, isTrue);
      expect(
        (await communityStorage.loadAll()).single.pushNotificationsEnabled,
        isTrue,
      );
    });

    test(
      'a refused opt-out restores push, and Retry after restart uses a newer generation',
      () async {
        var failTombstone = true;
        deactivator = (community, {generation, deadline}) async {
          deactivatedCommunityIds.add(community.id);
          deactivationGenerations.add(generation);
          if (failTombstone) {
            throw StateError('injected tombstone failure');
          }
        };
        final subscription = BuzzPushSubscription(
          filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
          notificationClass: 'default',
        );
        final community =
            Community.create(
              name: 'Test',
              relayUrl: 'https://test.example.com',
            ).copyWith(
              pushNotificationsEnabled: true,
              pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
                desired: [subscription],
              ).withAccepted(subscriptions: [subscription], generation: 7),
            );
        await communityStorage.save(community);
        container = createContainer();
        await container.read(communityListProvider.future);

        await container
            .read(communityListProvider.notifier)
            .setPushNotificationsEnabled(community.id, false);

        // The relay never stored it, so the confirmed lease is restored and
        // the spent generation stays burned.
        var stored = (await communityStorage.loadAll()).single;
        expect(stored.pushNotificationsEnabled, isTrue);
        expect(stored.pushSubscriptionState.acceptedGeneration, 7);
        expect(stored.pushSubscriptionState.generationCursor, 8);
        expect(stored.pushSubscriptionState.pendingTombstoneGeneration, isNull);
        expect(deactivationGenerations, [8]);

        container.dispose();
        failTombstone = false;
        container = createContainer();
        await container.read(communityListProvider.future);
        await container
            .read(communityListProvider.notifier)
            .retryPushOptOut(community.id);

        stored = (await communityStorage.loadAll()).single;
        expect(stored.pushNotificationsEnabled, isFalse);
        expect(stored.pushSubscriptionState.acceptedGeneration, 9);
        expect(stored.pushSubscriptionState.generationCursor, 9);
        expect(stored.pushSubscriptionState.pendingTombstoneGeneration, isNull);
        expect(deactivationGenerations, [8, 9]);
      },
    );

    test(
      'a refused opt-out with no confirmed lease stays off and guarded',
      () async {
        Object failure = StateError('injected refusal');
        deactivator = (community, {generation, deadline}) async {
          deactivationGenerations.add(generation);
          throw failure;
        };
        final subscription = BuzzPushSubscription(
          filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
          notificationClass: 'default',
        );
        // Turned back on after an earlier opt-out, but the relay never
        // confirmed the new lease: the confirmed setting is off.
        final community =
            Community.create(
              name: 'Test',
              relayUrl: 'https://test.example.com',
            ).copyWith(
              pushNotificationsEnabled: true,
              pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
                desired: [subscription],
                generationCursor: 8,
              ),
            );
        await communityStorage.save(community);
        final leaseRead = Completer<BuzzPushLeaseState?>();
        container = createContainer(
          overrides: [
            communityPushLeaseReaderProvider.overrideWithValue(
              (_) => leaseRead.future,
            ),
          ],
        );
        await container.read(communityListProvider.future);

        await container
            .read(communityListProvider.notifier)
            .setPushNotificationsEnabled(community.id, false);

        final stored = (await communityStorage.loadAll()).single;
        expect(stored.pushNotificationsEnabled, isFalse);
        expect(stored.pushSubscriptionState.pendingTombstoneGeneration, 9);
        expect(deactivationGenerations, [9]);
        expect(
          container.read(pushOptOutStatusProvider)[community.id],
          PushOptOutStatus.failed,
        );

        // A lease read starts, then a Retry publishes generation 10 and its
        // answer is lost. The read predates that tombstone, so its answer
        // (still active) can't settle it: push stays off and guarded.
        final notifier = container.read(communityListProvider.notifier);
        final reconcile = notifier.reconcilePushOptOut(community.id);
        failure = SignedEventUnacknowledged(TimeoutException('no OK'));
        await notifier.retryPushOptOut(community.id);
        leaseRead.complete((active: true, generation: 8));
        await reconcile;
        final retried = (await communityStorage.loadAll()).single;
        expect(retried.pushNotificationsEnabled, isFalse);
        expect(retried.pushSubscriptionState.pendingTombstoneGeneration, 10);
        expect(deactivationGenerations, [9, 10]);
        expect(
          container.read(pushOptOutStatusProvider)[community.id],
          PushOptOutStatus.failed,
        );
      },
    );

    test(
      'a Retry that fails before sending keeps an opt-out whose OK was lost',
      () async {
        Object failure = SignedEventUnacknowledged(TimeoutException('no OK'));
        deactivator = (community, {generation, deadline}) async {
          deactivationGenerations.add(generation);
          throw failure;
        };
        final subscription = BuzzPushSubscription(
          filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
          notificationClass: 'default',
        );
        final community =
            Community.create(
              name: 'Test',
              relayUrl: 'https://test.example.com',
            ).copyWith(
              pushNotificationsEnabled: true,
              pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
                desired: [subscription],
              ).withAccepted(subscriptions: [subscription], generation: 7),
            );
        await communityStorage.save(community);
        container = createContainer();
        await container.read(communityListProvider.future);
        final notifier = container.read(communityListProvider.notifier);

        // The relay may hold generation 8: its OK never came back.
        await notifier.setPushNotificationsEnabled(community.id, false);
        expect(
          (await communityStorage.loadAll())
              .single
              .pushSubscriptionState
              .pendingTombstoneGeneration,
          8,
        );

        // Still offline, the Retry fails before sending anything. Push must
        // stay off: turning it back on would let the next sync publish an
        // active lease over the opt-out the relay may already hold.
        failure = StateError('offline');
        await notifier.retryPushOptOut(community.id);

        final stored = (await communityStorage.loadAll()).single;
        expect(stored.pushNotificationsEnabled, isFalse);
        expect(stored.pushSubscriptionState.pendingTombstoneGeneration, 9);
        expect(deactivationGenerations, [8, 9]);
        expect(
          container.read(pushOptOutStatusProvider)[community.id],
          PushOptOutStatus.failed,
        );
      },
    );

    test(
      'a failed save after the relay accepts an opt-out keeps it pending',
      () async {
        final storage = _FailingSaveStorage(fakeSecure);
        communityStorage = storage;
        deactivator = (community, {generation, deadline}) async {
          deactivationGenerations.add(generation);
          // The relay answered OK; recording that locally is what fails.
          storage.failNextSave = true;
        };
        final subscription = BuzzPushSubscription(
          filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
          notificationClass: 'default',
        );
        final community =
            Community.create(
              name: 'Test',
              relayUrl: 'https://test.example.com',
            ).copyWith(
              pushNotificationsEnabled: true,
              pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
                desired: [subscription],
              ).withAccepted(subscriptions: [subscription], generation: 7),
            );
        await communityStorage.save(community);
        container = createContainer();
        await container.read(communityListProvider.future);

        await container
            .read(communityListProvider.notifier)
            .setPushNotificationsEnabled(community.id, false);

        final stored = (await communityStorage.loadAll()).single;
        expect(stored.pushNotificationsEnabled, isFalse);
        expect(stored.pushSubscriptionState.pendingTombstoneGeneration, 8);
        expect(stored.pushSubscriptionState.acceptedGeneration, 7);
        expect(deactivationGenerations, [8]);
        expect(
          container.read(pushOptOutStatusProvider)[community.id],
          PushOptOutStatus.failed,
        );
      },
    );

    test(
      'opt-out after a gateway change still tombstones with the saved lease id',
      () async {
        // The test binding answers every HttpClient request with a 400, but
        // this test runs a real local relay.
        final overrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = overrides);
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final origin = 'ws://127.0.0.1:${server.port}';
        final tombstones = <Map<String, dynamic>>[];
        server.listen((request) async {
          if (WebSocketTransformer.isUpgradeRequest(request)) {
            final socket = await WebSocketTransformer.upgrade(request);
            socket.add(jsonEncode(['AUTH', 'challenge']));
            socket.listen((message) {
              final frame = jsonDecode(message as String) as List<dynamic>;
              final event = frame[1] as Map<String, dynamic>;
              if (frame.first == 'EVENT') tombstones.add(event);
              socket.add(jsonEncode(['OK', event['id'], true, '']));
            });
            return;
          }
          request.response
            ..headers.contentType = ContentType('application', 'nostr+json')
            ..write(jsonEncode(_descriptorJson(origin)))
            ..close();
        });

        // The phone enrolled with one gateway, then the app was built for
        // another: that gateway's state reads empty, so no grant names the
        // relay, but the community remembers its lease's installation id.
        final store = _MemoryStore();
        final keystore = FakeAndroidKeystore();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final oldAuthority = AndroidPushAuthority(
          keystore: keystore,
          gateway: fakeGatewayClient(FakePushGateway(nowSeconds: () => now)),
          store: store,
          sleep: (_) async {},
        );
        await oldAuthority.enroll(
          relayOrigin: origin,
          relayPubkey: '2' * 64,
          endpoint: 'token-1',
          stillWanted: () => true,
          desiredRelays: () => {origin},
        );
        debugAndroidPushAuthority = AndroidPushAuthority(
          keystore: keystore,
          gateway: fakeGatewayClient(
            FakePushGateway(nowSeconds: () => now),
            baseUrl: 'https://other-push.example',
          ),
          store: store,
          sleep: (_) async {},
        );
        addTearDown(() => debugAndroidPushAuthority = null);
        expect(await readBuzzPushEndpointGrants(), isEmpty);

        final keys = nostr.Keys.generate();
        final subscription = BuzzPushSubscription(
          filter: BuzzPushFilter(kinds: const [9], pTags: ['a' * 64]),
          notificationClass: 'default',
        );
        final community =
            Community.create(
              name: 'Test',
              relayUrl: 'http://127.0.0.1:${server.port}',
              nsec: keys.nsec,
            ).copyWith(
              pushNotificationsEnabled: true,
              pushLeaseInstallationId: 'd' * 32,
              pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
                desired: [subscription],
              ).withAccepted(subscriptions: [subscription], generation: 7),
            );
        // The real deactivator, unlike the injected one createContainer uses.
        await communityStorage.save(community);
        container = ProviderContainer(
          overrides: [
            communityStorageProvider.overrideWithValue(communityStorage),
            communitySnapshotWriterProvider.overrideWithValue(
              (communities) async {},
            ),
            communityPushLeaseRevocationEnqueuerProvider.overrideWithValue(
              (community) async => true,
            ),
            communityPushLeaseRevocationTriggerProvider.overrideWithValue(
              () async {},
            ),
          ],
        );
        await container.read(communityListProvider.future);
        final notifier = container.read(communityListProvider.notifier);

        await notifier.setPushNotificationsEnabled(community.id, false);

        final stored = (await communityStorage.loadAll()).single;
        expect(stored.pushSubscriptionState.pendingTombstoneGeneration, isNull);
        final tombstone = tombstones.single;
        expect(
          (tombstone['tags'] as List).any(
            (tag) => (tag as List).contains('d' * 32),
          ),
          isTrue,
        );
      },
    );
  }
}

class _MemoryStore implements AndroidPushStateStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String? next) async => value = next;
}

Map<String, dynamic> _descriptorJson(String origin) => {
  'supported_extensions': ['nip-er', 'buzz-push-v1'],
  'push': {
    'origin': origin,
    'keys': [
      {
        'id': 'relay-v1',
        'pubkey': nostr.Keys('2' * 64).public,
        'current': true,
      },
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

class _FailingSaveStorage extends CommunityStorage {
  _FailingSaveStorage(FlutterSecureStorage secure) : super(secure: secure);

  bool failNextSave = false;

  @override
  Future<void> save(Community community) {
    if (failNextSave) {
      failNextSave = false;
      throw StateError('keychain write failed');
    }
    return super.save(community);
  }
}
