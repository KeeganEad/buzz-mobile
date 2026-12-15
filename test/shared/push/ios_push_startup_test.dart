import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/community/community_storage.dart';
import 'package:buzz/shared/outbox/text_outbox_store.dart';
import 'package:buzz/shared/push/ios_push_lifecycle.dart';
import 'package:buzz/shared/push/push_bridge.dart';
import 'package:buzz/shared/push/push_lease_revocation_outbox.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../community/community_storage_test.dart';

const _channel = MethodChannel('buzz/push');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (membership, probeSucceeds) in [
    ('valid', false),
    ('valid', true),
    ('invalid', false),
    ('none', false),
  ]) {
    final description =
        '$membership membership startup does not wait for push '
        'continuity${probeSucceeds ? ' (late native success)' : ''}';
    test(description, () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final keys = nostr.Keys('1'.padLeft(64, '0'));
      final community =
          Community.create(
            name: 'Saved community',
            relayUrl: 'wss://relay.example.org',
            pubkey: keys.public,
            nsec: membership == 'invalid' ? 'unreadable' : keys.nsec,
          ).copyWith(
            pushLeaseInstallationId: 'b' * 32,
            pushSubscriptionState:
                const BuzzPushLeaseSubscriptionState.desired()
                    .withReservedGeneration(7),
          );
      final saved = membership == 'none' ? <Community>[] : [community];
      final secure = FakeSecureStorage();
      final storage = CommunityStorage(secure: secure);
      await storage.saveAll(saved);
      FlutterSecureStorage.setMockInitialValues({
        'buzz_communities': jsonEncode(saved.map((c) => c.toJson()).toList()),
      });

      // Neither the probe nor an operation queued behind it may complete
      // until all startup assertions have run.
      final native = Completer<Object?>();
      final entered = Completer<void>();
      final snapshots = <Map<Object?, Object?>>[];
      var nativeSigningKeys = <Object?, Object?>{};
      int? signedOutSnapshotCount;
      final authorityMethods = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'resolvePushLifecycle') {
          if (!entered.isCompleted) entered.complete();
          return native.future;
        }
        if (call.method == 'syncPushSnapshot') {
          final snapshot = Map<Object?, Object?>.from(call.arguments as Map);
          snapshots.add(snapshot);
          // Both native snapshot sections replace credentials. Model that
          // boundary so a late policy export cannot silently restore keys.
          nativeSigningKeys = Map<Object?, Object?>.from(
            snapshot['signingKeys'] as Map,
          );
          return null;
        }
        authorityMethods.add(call.method);
        return null;
      });
      final textOutbox = TextOutboxStore(directory: () async => null);
      final revocations = BuzzPushLeaseRevocationStorage(secure: secure);
      await revocations.replaceAll([
        BuzzPushLeaseRevocationRecord(
          relayUrl: 'https://relay.example.org',
          relayOrigin: 'wss://relay.example.org',
          memberPubkey: keys.public,
          nsec: keys.nsec,
          installationId: 'b' * 32,
          pushLifecycleEpoch: 'copied-epoch',
          generation: 8,
          expiresAt: 2000000000,
          attemptCount: 0,
          nextAttemptAt: 0,
        ),
      ]);
      var publications = 0;
      final cleanup = BuzzPushLeaseRevocationOutbox(
        storage: revocations,
        publisher: (_) async => publications++,
        now: () => DateTime.fromMillisecondsSinceEpoch(1000000000),
        reportError: (_, _) {},
        scheduleWake: (_, _) => () {},
      );
      final container = ProviderContainer(
        overrides: [
          communityStorageProvider.overrideWithValue(storage),
          textOutboxStoreProvider.overrideWithValue(textOutbox),
          buzzPushLeaseRevocationOutboxProvider.overrideWithValue(cleanup),
        ],
      );
      final background = <Future<void>>[];
      addTearDown(() async {
        // Release only for teardown. Check both late success and failure:
        // neither may re-export keys captured before membership removal.
        cleanup.dispose();
        if (probeSucceeds) {
          native.complete({
            'epoch': 'startup-epoch',
            'adoptLegacy': true,
            'installationIds': <String, String>{},
          });
        } else {
          native.completeError(PlatformException(code: 'keychain_unavailable'));
        }
        await Future<void>(() {});
        await Future.wait(background);
        await container.read(authProvider.future);
        await container.read(communityListProvider.future);
        await Future<void>(() {});
        if (signedOutSnapshotCount case final count?) {
          for (final snapshot in snapshots.skip(count)) {
            expect(
              snapshot['signingKeys'],
              isEmpty,
              reason: 'older exports must not restore removed signing keys',
            );
          }
          expect(nativeSigningKeys, isEmpty);
        }
        container.dispose();
        textOutbox.close();
        messenger.setMockMethodCallHandler(_channel, null);
        FlutterSecureStorage.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = null;
        pushCommunitySnapshotError.value = null;
        pushEndpointGrantError.value = null;
        pushLeaseCleanupError.value = null;
      });

      AuthState? auth;
      List<Community>? listed;
      unawaited(
        container.read(authProvider.future).then((value) => auth = value),
      );
      unawaited(
        container
            .read(communityListProvider.future)
            .then((value) => listed = value),
      );
      background.add(
        readBuzzPushEndpointGrants()
            .then<void>((_) {})
            .catchError((Object _) {}),
      );
      background.add(cleanup.start());
      await Future<void>(() {});

      expect(entered.isCompleted, isTrue);
      expect(native.isCompleted, isFalse);
      expect(
        auth?.status,
        membership == 'valid'
            ? AuthStatus.authenticated
            : AuthStatus.unauthenticated,
      );
      expect(auth?.community?.id, membership == 'valid' ? community.id : null);
      expect(listed, isNotNull);
      if (membership == 'valid') {
        expect(listed!.single.id, community.id);
        expect(listed!.single.pushLifecycleEpoch, isNull);
        expect(await storage.loadActiveId(), community.id);
      }
      expect(authorityMethods, isEmpty);
      expect(publications, 0);
      expect(snapshots, isNotEmpty);
      for (final snapshot in snapshots) {
        expect(snapshot['communities'] ?? const [], isEmpty);
        expect(snapshot['pushLifecycleEpoch'], isNull);
      }
      expect(
        snapshots.any(
          (snapshot) =>
              (snapshot['signingKeys'] as Map?)?[community.id] ==
              '1'.padLeft(64, '0'),
        ),
        membership == 'valid',
      );

      // A push-specific write can remain blocked without taking the portable
      // membership queue hostage, even for an object carrying a runtime epoch.
      background.add(
        storage
            .savePush(community.copyWith(pushLifecycleEpoch: 'copied-epoch'))
            .catchError((Object _) {}),
      );
      var savedOrdinaryEdit = false;
      unawaited(
        storage
            .save(
              community.copyWith(
                name: 'Renamed community',
                pushLifecycleEpoch: 'copied-epoch',
              ),
            )
            .then((_) => savedOrdinaryEdit = true),
      );
      await Future<void>(() {});
      expect(savedOrdinaryEdit, isTrue);
      expect((await storage.loadAll()).single.name, 'Renamed community');
      expect(
        (await storage.loadPersistedMemberships()).single.pushLifecycleEpoch,
        isNull,
      );
      if (membership == 'valid') {
        final joined = Community.create(
          name: 'Joined community',
          relayUrl: 'wss://joined.example.org',
          pubkey: keys.public,
          nsec: keys.nsec,
        );
        var authenticated = false;
        background.add(
          container
              .read(authProvider.notifier)
              .authenticateWithCommunity(joined)
              .then((_) => authenticated = true),
        );
        await Future<void>(() {});
        expect(authenticated, isTrue);
        expect(container.read(authProvider).value?.community?.id, joined.id);
        expect(
          (await container.read(
            communityListProvider.future,
          )).map((value) => value.id),
          containsAll([community.id, joined.id]),
        );

        expect(nativeSigningKeys, {
          community.id: '1'.padLeft(64, '0'),
          joined.id: '1'.padLeft(64, '0'),
        }, reason: 'joining must share keys before the probe completes');

        final notifier = container.read(communityListProvider.notifier);
        await notifier.switchCommunity(community.id);
        expect(await storage.loadActiveId(), community.id);
        var removed = false;
        background.add(
          notifier.removeCommunity(community.id).then((_) => removed = true),
        );
        await Future<void>(() {});
        expect(removed, isTrue);
        expect((await storage.loadAll()).single.id, joined.id);
        expect(await storage.loadActiveId(), joined.id);
        expect(
          (await container.read(authProvider.future)).community?.id,
          joined.id,
        );
        expect(
          (await container.read(communityListProvider.future)).single.id,
          joined.id,
        );
        expect(nativeSigningKeys, {
          joined.id: '1'.padLeft(64, '0'),
        }, reason: 'removal must delete native keys before probe release');
        final journal = await revocations.loadAll();
        expect(
          journal.any(
            (record) =>
                record.installationId == community.pushLeaseInstallationId &&
                record.pushLifecycleEpoch == null &&
                record.nsec == community.nsec,
          ),
          isTrue,
        );

        await notifier.removeCommunity(joined.id);
        await container.read(authProvider.future);
        await container.read(communityListProvider.future);
        await Future<void>(() {});
        signedOutSnapshotCount = snapshots.length;
        expect(await storage.loadAll(), isEmpty);
        expect(
          nativeSigningKeys,
          isEmpty,
          reason: 'sign-out must clear native keys before probe release',
        );
      }
      expect(publications, 0);
      expect(authorityMethods, isEmpty);
      expect(native.isCompleted, isFalse);
    });
  }

  test('push storage merges only into the still-current membership', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    FlutterSecureStorage.setMockInitialValues({});
    final storage = CommunityStorage();
    final keys = nostr.Keys('3'.padLeft(64, '0'));
    final replacementKeys = nostr.Keys('4'.padLeft(64, '0'));
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Completer<void>? entered;
    Completer<void>? release;
    final pending = <Future<void>>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      expect(call.method, 'resolvePushLifecycle');
      if (release case final barrier?) {
        entered!.complete();
        await barrier.future;
      }
      return {
        'epoch': 'storage-race-epoch',
        'adoptLegacy': true,
        'installationIds': <String, String>{},
      };
    });
    addTearDown(() async {
      if (release case final barrier? when !barrier.isCompleted) {
        barrier.complete();
      }
      await Future.wait(pending);
      messenger.setMockMethodCallHandler(_channel, null);
      FlutterSecureStorage.setMockInitialValues({});
      debugDefaultTargetPlatformOverride = null;
    });

    // Exercise the real singleton overlay and its real secure-storage boundary.
    // Only the external native resolve is suspended, never the membership queue.
    for (final edit in [
      'remove',
      'rename',
      'preference',
      'nsec',
      'pubkey',
      'relay',
      'choice',
    ]) {
      final community = Community.create(
        name: 'Saved community',
        relayUrl: 'wss://relay.example.org',
        pubkey: keys.public,
        nsec: keys.nsec,
      );
      final other = Community.create(
        name: 'Other community',
        relayUrl: 'wss://other.example.org',
        pubkey: keys.public,
        nsec: keys.nsec,
      );
      await storage.saveAll([community, other]);
      final prepared = await iosPushLifecycle.prepareAll(
        await storage.loadPersistedMemberships(),
      );
      final authorized = prepared.first;
      final updated = authorized.copyWith(
        pushNotificationsEnabled: edit != 'choice',
        pushSubscriptionState: authorized.pushSubscriptionState
            .withReservedGeneration(8),
      );
      entered = Completer<void>();
      release = Completer<void>();
      final write = storage.savePush(updated);
      final rejected = !{'rename', 'choice'}.contains(edit);
      final checked = rejected
          ? expectLater(write, throwsStateError, reason: edit)
          : write;
      pending.add(checked);
      await entered.future;
      expect(release.isCompleted, isFalse);

      // Ordinary edits and removal must finish before native work is released.
      await storage.save(other.copyWith(name: 'Other renamed'));
      switch (edit) {
        case 'remove':
          await storage.remove(community.id, accountSyncOwner: 'example-owner');
        case 'rename':
          await storage.save(
            community.copyWith(
              name: 'Renamed while native was suspended',
              relayUrl: 'https://RELAY.example.org:443/',
              accountSyncOwner: 'example-owner',
              accountSyncRevision: 'new-revision',
              sensitiveActionPolicy: SensitiveActionPolicy.enabled,
              starterSetupIncomplete: true,
            ),
          );
        case 'preference':
          await storage.save(
            community.copyWith(pushNotificationsEnabled: false),
          );
        case 'nsec':
          await storage.save(community.copyWith(nsec: replacementKeys.nsec));
        case 'pubkey':
          await storage.save(
            community.copyWith(pubkey: replacementKeys.public),
          );
        case 'relay':
          await storage.save(
            community.copyWith(relayUrl: 'wss://replacement.example.org'),
          );
        case 'choice':
          break;
      }
      final beforeRelease = await storage.loadForAccountSync();
      release.complete();
      await checked;
      release = null;
      final afterRelease = await storage.loadForAccountSync();
      if (rejected) {
        expect(
          afterRelease.map((c) => c.toJson()).toList(),
          beforeRelease.map((c) => c.toJson()).toList(),
          reason: edit,
        );
        if (edit == 'remove') {
          expect(await storage.keeps(community.id), isFalse);
          expect(afterRelease.any((c) => c.accountSyncRemoved), isTrue);
        }
      } else {
        final expected = beforeRelease.first.copyWith(
          pushNotificationsEnabled: updated.pushNotificationsEnabled,
          pushSubscriptionState: updated.pushSubscriptionState,
          pushLeaseInstallationId: authorized.pushLeaseInstallationId,
        );
        // Reload normalizes pending opt-out state for older portable readers.
        expect(
          afterRelease.first.toJson(),
          Community.fromJson(expected.toJson()).toJson(),
          reason: edit,
        );
        expect(afterRelease.last.toJson(), beforeRelease.last.toJson());
      }
    }
  });

  test(
    'first push mutation adopts hidden memberships before its expected record',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final keys = nostr.Keys('2'.padLeft(64, '0'));
      Community legacy(String name, String origin, String installationId) =>
          Community.create(
            name: name,
            relayUrl: origin,
            pubkey: keys.public,
            nsec: keys.nsec,
          ).copyWith(
            pushLeaseInstallationId: installationId,
            pushSubscriptionState:
                const BuzzPushLeaseSubscriptionState.desired()
                    .withReservedGeneration(7),
          );
      final visible = legacy('Visible', 'wss://visible.example.org', 'a' * 32);
      final hidden = legacy('Hidden', 'wss://hidden.example.org', 'b' * 32);
      final storage = CommunityStorage(
        secure: FakeSecureStorage(),
        visible: (community) => community.id == visible.id,
      );
      await storage.saveAll([visible, hidden]);
      FlutterSecureStorage.setMockInitialValues({});
      var epoch = 'original-epoch';
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        expect(call.method, 'resolvePushLifecycle');
        return {
          'epoch': epoch,
          'adoptLegacy': true,
          'installationIds': <String, String>{},
        };
      });
      final container = ProviderContainer(
        overrides: [
          communityStorageProvider.overrideWithValue(storage),
          communitySnapshotWriterProvider.overrideWithValue((_) async {}),
        ],
      );
      addTearDown(() {
        container.dispose();
        messenger.setMockMethodCallHandler(_channel, null);
        FlutterSecureStorage.setMockInitialValues({});
        debugDefaultTargetPlatformOverride = null;
      });
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);
      expect(
        await notifier.reservePushLeaseGeneration(
          visible.id,
          expected: visible,
        ),
        8,
      );
      final adoptedHidden = await iosPushLifecycle.prepare(hidden);
      expect(
        adoptedHidden.pushLeaseInstallationId,
        hidden.pushLeaseInstallationId,
      );
      expect(adoptedHidden.pushSubscriptionState.generationCursor, 7);
      expect(adoptedHidden.pushLifecycleEpoch, 'original-epoch');
      final fenced = container.read(communityListProvider).value!.single;
      expect(fenced.pushLeaseInstallationId, visible.pushLeaseInstallationId);
      expect(fenced.pushSubscriptionState.generationCursor, 8);

      // A runtime epoch is a fence, never an invitation to acquire new authority.
      epoch = 'replacement-epoch';
      await expectLater(
        notifier.reservePushLeaseGeneration(visible.id, expected: fenced),
        throwsA(isA<IosPushLifecycleException>()),
      );
      expect(
        container.read(communityListProvider).value!.single.pushLifecycleEpoch,
        'original-epoch',
      );
    },
  );
}
