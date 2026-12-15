import 'dart:convert';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/push/ios_push_lifecycle.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _origin = 'wss://relay.example.org';
final _member = 'a' * 64;
final _explicitId = 'b' * 32;
final _fallbackId = 'c' * 32;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final denied = throwsA(isA<IosPushLifecycleException>());

  test(
    'first load adopts every healthy saved address, including hidden ones',
    () async {
      final native = _Native(adoptLegacy: true);
      final store = _Store();
      final lifecycle = IosPushLifecycle(coordinator: native, store: store);
      final cases = [
        _community('explicit', installationId: _explicitId),
        _community('fallback'),
        _community(
          'hidden',
          installationId: 'd' * 32,
        ).copyWith(accountSyncRemoved: true, pushNotificationsEnabled: false),
      ];
      final prepared = await lifecycle.prepareAll(cases);
      expect(store.writes, 1);
      for (var index = 0; index < cases.length; index++) {
        final before = cases[index];
        final after = prepared[index];
        expect(
          after.pushLeaseInstallationId,
          before.pushLeaseInstallationId ?? _fallbackId,
        );
        expect(after.pushLifecycleEpoch, 'epoch-1');
        expect(
          after.pushSubscriptionState.toJson(),
          before.pushSubscriptionState.toJson(),
        );
        expect(after.pushNotificationsEnabled, before.pushNotificationsEnabled);
        expect(after.accountSyncRemoved, before.accountSyncRemoved);
        await lifecycle.authorizeCommunity(after);
        await lifecycle.authorizeAddress(
          _member,
          'https://relay.example.org:443/',
          after.pushLeaseInstallationId!,
          expectedEpoch: after.pushLifecycleEpoch,
        );
      }
      final callsBeforeRemoval = native.calls;
      for (final after in prepared) {
        final reloaded = Community.fromJson(after.toJson());
        final snapshot = await lifecycle.removalSnapshot(reloaded);
        expect(snapshot.pushLifecycleEpoch, 'epoch-1');
        expect(snapshot.pushLeaseInstallationId, after.pushLeaseInstallationId);
        expect(
          snapshot.pushSubscriptionState.toJson(),
          after.pushSubscriptionState.toJson(),
        );
        for (final mismatch in [
          Community.fromJson({...reloaded.toJson(), 'id': 'missing'}),
          reloaded.copyWith(pubkey: 'e' * 64),
          reloaded.copyWith(relayUrl: 'wss://other.example.org'),
          reloaded.copyWith(pushLeaseInstallationId: 'e' * 32),
        ]) {
          expect(await lifecycle.removalSnapshot(mismatch), same(mismatch));
        }
      }
      expect(native.calls, callsBeforeRemoval);
      expect(store.writes, 1);
      expect(await lifecycle.quarantined(), isEmpty);
      expect(
        (jsonDecode(store.value!) as Map)['records'].values.map(
          (dynamic value) => value['provenance'],
        ),
        everyElement('legacy-grandfathered'),
      );

      // Portable fields never override the overlay, even on a subsequent load.
      final restored = await lifecycle.prepare(
        cases.first.copyWith(
          pushLeaseInstallationId: 'e' * 32,
          pushSubscriptionState: const BuzzPushLeaseSubscriptionState.desired(),
        ),
      );
      expect(restored.pushLeaseInstallationId, _explicitId);
      expect(restored.pushSubscriptionState.acceptedGeneration, 7);
      // Missing records after the first atomic load cannot adopt portable state.
      final late = await lifecycle.prepare(
        _community('late', installationId: _explicitId),
      );
      expect(late.pushLeaseInstallationId, isNot(_explicitId));
      expect(late.pushSubscriptionState.accepted, isNull);
      expect(late.pushSubscriptionState.generationCursor, isNull);
      expect(late.pushSubscriptionState.desired, isNotEmpty);
    },
  );

  test(
    'adoption quarantines all pre-format cleanup without deleting evidence',
    () async {
      final native = _Native(adoptLegacy: true);
      final lifecycle = IosPushLifecycle(coordinator: native, store: _Store());
      final baseline = _community('pending', installationId: _explicitId);
      final pending = baseline.copyWith(
        pushSubscriptionState: baseline.pushSubscriptionState
            .withPendingTombstone(10),
        pushNotificationsEnabled: false,
      );
      final cursorOnly = _community('cursor-only').copyWith(
        pushNotificationsEnabled: false,
        pushSubscriptionState: baseline.pushSubscriptionState
            .withReservedGeneration(10),
      );
      final prepared = await lifecycle.prepareAll([pending, cursorOnly]);
      final quarantine = await lifecycle.quarantined();
      expect(quarantine, hasLength(2));
      expect(quarantine.first.state.pendingTombstoneGeneration, 10);
      expect(quarantine.last.state.generationCursor, 10);
      for (final community in prepared) {
        final reloaded = Community.fromJson(community.toJson());
        expect(await lifecycle.removalSnapshot(reloaded), same(reloaded));
        await expectLater(lifecycle.authorizeCommunity(community), denied);
        await expectLater(
          lifecycle.update(
            community,
            const BuzzPushLeaseSubscriptionState.desired(),
          ),
          denied,
        );
        await expectLater(
          lifecycle.authorizeAddress(
            _member,
            _origin,
            community.pushLeaseInstallationId!,
            expectedEpoch: 'epoch-1',
          ),
          denied,
        );
      }

      // A native fallback is not invented when the native grant is unavailable.
      final noFallback = IosPushLifecycle(
        coordinator: _Native(adoptLegacy: true, installationIds: {}),
        store: _Store(),
      );
      final fresh = await noFallback.prepare(_community('no-native-id'));
      expect(fresh.pushLeaseInstallationId, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(fresh.pushSubscriptionState.acceptedGeneration, isNull);
      expect(fresh.pushSubscriptionState.desired, isNotEmpty);
    },
  );

  test(
    'key loss resets authority, while copied outboxes never gain an epoch',
    () async {
      final native = _Native(adoptLegacy: true);
      final store = _Store();
      final lifecycle = IosPushLifecycle(coordinator: native, store: store);
      final portable = _community(
        'saved',
        installationId: _explicitId,
      ).copyWith(pushNotificationsEnabled: false);
      final original = await lifecycle.prepare(portable);
      final hidden = await lifecycle.prepare(_community('hidden-during-loss'));
      final hiddenDesired = buildDesiredBuzzPushSubscriptions(
        myPubkey: _member,
        channelIds: ['12345678-1234-1234-1234-123456789abc'],
      );
      await lifecycle.update(
        hidden,
        hidden.pushSubscriptionState.withDesired(hiddenDesired),
      );
      final updated = await lifecycle.update(
        original,
        original.pushSubscriptionState.withReservedGeneration(11),
      );
      expect(updated.pushSubscriptionState.generationCursor, 11);
      await lifecycle.authorizeAddress(
        _member,
        _origin,
        _explicitId,
        expectedEpoch: 'epoch-1',
      );
      for (final epoch in <String?>[null, 'copied-epoch']) {
        await expectLater(
          lifecycle.authorizeAddress(
            _member,
            _origin,
            _explicitId,
            expectedEpoch: epoch,
          ),
          denied,
        );
      }
      for (final address in [
        ('d' * 64, _origin, _explicitId),
        (_member, 'wss://other.example.org', _explicitId),
        (_member, _origin, 'd' * 32),
      ]) {
        await expectLater(
          lifecycle.authorizeAddress(
            address.$1,
            address.$2,
            address.$3,
            expectedEpoch: 'epoch-1',
          ),
          denied,
        );
      }
      await expectLater(lifecycle.authorizeCommunity(portable), denied);

      native.state = IosPushLifecycleState(
        epoch: 'epoch-2',
        adoptLegacy: false,
      );
      await expectLater(lifecycle.authorizeCommunity(updated), denied);
      await expectLater(
        lifecycle.update(updated, updated.pushSubscriptionState),
        denied,
      );
      final fresh = await lifecycle.prepare(portable);
      expect(fresh.pushLeaseInstallationId, isNot(_explicitId));
      expect(fresh.pushLifecycleEpoch, 'epoch-2');
      expect(fresh.pushNotificationsEnabled, isFalse);
      expect(fresh.pushSubscriptionState.toJson(), {
        'authority': 'desired',
        'desired': portable.pushSubscriptionState.desired
            .map((value) => value.toJson())
            .toList(),
      });
      await lifecycle.authorizeCommunity(fresh);
      final hiddenAfterLoss = await lifecycle.prepare(
        _community('hidden-during-loss'),
      );
      expect(
        hiddenAfterLoss.pushSubscriptionState.desired.map(
          (value) => value.toJson(),
        ),
        hiddenDesired.map((value) => value.toJson()),
      );
      expect(hiddenAfterLoss.pushSubscriptionState.acceptedGeneration, isNull);
      expect(
        hiddenAfterLoss.pushLeaseInstallationId,
        isNot(hidden.pushLeaseInstallationId),
      );
      await expectLater(
        lifecycle.authorizeAddress(
          _member,
          _origin,
          _explicitId,
          expectedEpoch: 'epoch-1',
        ),
        denied,
      );
      // Restart/copy of portable JSON drops the runtime epoch, not the overlay ID.
      final restarted = IosPushLifecycle(coordinator: native, store: store);
      final reloaded = await restarted.prepare(
        Community.fromJson(fresh.toJson()),
      );
      expect(reloaded.pushLeaseInstallationId, fresh.pushLeaseInstallationId);
      // A record evicted from an existing document is fresh, never readopted.
      final raw = jsonDecode(store.value!) as Map<String, dynamic>;
      raw['records'] = <String, dynamic>{};
      store.value = jsonEncode(raw);
      final missing = await restarted.prepare(original);
      expect(missing.pushLeaseInstallationId, isNot(_explicitId));
      expect(missing.pushSubscriptionState.acceptedGeneration, isNull);
    },
  );

  test(
    'failed or ambiguous persistence never exposes authority and retries retain committed IDs',
    () async {
      for (final failure in [
        'before-write',
        'after-write',
        'readback',
        'discard',
      ]) {
        final native = _Native();
        final store = _Store()..failure = failure;
        final lifecycle = IosPushLifecycle(coordinator: native, store: store);
        final community = _community('crash', installationId: _explicitId);
        await expectLater(lifecycle.prepare(community), throwsA(anything));
        final committed = store.value;
        store.failure = null;
        final retried = await lifecycle.prepare(community);
        expect(retried.pushLeaseInstallationId, isNot(_explicitId));
        if (committed != null) {
          final raw = jsonDecode(committed) as Map<String, dynamic>;
          expect(
            retried.pushLeaseInstallationId,
            raw['records'].values.single['installationId'],
          );
        }
        await lifecycle.authorizeCommunity(retried);
        // A failure in a later operation does not poison the serial queue.
        store.failReads = true;
        await expectLater(
          lifecycle.authorizeCommunity(retried),
          throwsStateError,
        );
        store.failReads = false;
        await lifecycle.authorizeCommunity(retried);
      }
    },
  );

  test(
    'native/storage errors fail closed without rotation; every operation resolves again',
    () async {
      final native = _Native();
      final store = _Store();
      final lifecycle = IosPushLifecycle(coordinator: native, store: store);
      final results = await Future.wait(
        List.generate(4, (_) => lifecycle.prepare(_community('same'))),
      );
      expect(
        results.map((value) => value.pushLeaseInstallationId).toSet(),
        hasLength(1),
      );
      expect(store.writes, 1);
      final prepared = results.first;
      final saved = store.value;
      native.error = PlatformException(code: 'transient');
      for (final operation in <Future<Object?> Function()>[
        lifecycle.resolve,
        () => lifecycle.prepare(prepared),
        () => lifecycle.update(prepared, prepared.pushSubscriptionState),
        () => lifecycle.authorizeCommunity(prepared),
        () => lifecycle.authorizeAddress(
          _member,
          _origin,
          prepared.pushLeaseInstallationId!,
          expectedEpoch: 'epoch-1',
        ),
        lifecycle.quarantined,
      ]) {
        final before = native.calls;
        await expectLater(operation(), throwsA(isA<PlatformException>()));
        expect(native.calls, before + 1);
        expect(store.value, saved);
      }
      native.error = null;
      expect((await lifecycle.resolve()).epoch, 'epoch-1');
      await lifecycle.authorizeCommunity(prepared);
      store.value = '{broken';
      await expectLater(lifecycle.prepare(prepared), throwsFormatException);
      expect(store.value, '{broken');
      store.value = saved;
      await lifecycle.authorizeCommunity(prepared);
    },
  );

  test(
    'method channel returns an immutable native snapshot and propagates errors',
    () async {
      const channel = MethodChannel('buzz/push');
      const coordinator = MethodChannelIosPushLifecycleCoordinator();
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            expect(call.method, 'resolvePushLifecycle');
            calls++;
            return {
              'epoch': 'native-epoch',
              'adoptLegacy': true,
              'installationIds': {_origin: _fallbackId},
            };
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final snapshot = await coordinator.resolve();
      expect(snapshot.epoch, 'native-epoch');
      expect(
        () => snapshot.installationIds[_origin] = _explicitId,
        throwsUnsupportedError,
      );
      expect((await coordinator.resolve()).epoch, snapshot.epoch);
      expect(calls, 2);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (_) async => {'epoch': 'native-epoch'},
          );
      await expectLater(coordinator.resolve(), throwsFormatException);
    },
  );
}

Community _community(String id, {String? installationId}) {
  final desired = buildDesiredBuzzPushSubscriptions(myPubkey: _member);
  return Community(
    id: id,
    name: 'Example',
    relayUrl: 'https://relay.example.org:443/',
    pubkey: _member,
    pushLeaseInstallationId: installationId,
    pushSubscriptionState: BuzzPushLeaseSubscriptionState.accepted(
      desired: desired,
      acceptedSubscriptions: desired,
      acceptedGeneration: 7,
      generationCursor: 7,
    ),
    addedAt: DateTime.utc(2026),
  );
}

class _Native implements IosPushLifecycleCoordinator {
  _Native({bool adoptLegacy = false, Map<String, String>? installationIds})
    : state = IosPushLifecycleState(
        epoch: 'epoch-1',
        adoptLegacy: adoptLegacy,
        installationIds: installationIds ?? {_origin: _fallbackId},
      );

  IosPushLifecycleState state;
  Object? error;
  var calls = 0;

  @override
  Future<IosPushLifecycleState> resolve() async {
    calls++;
    if (error case final Object failure) throw failure;
    return state;
  }
}

class _Store implements IosPushLifecycleStore {
  String? value;
  String? failure;
  var writes = 0;
  var failReads = false;
  var _readbackFails = false;

  @override
  Future<String?> read() async {
    if (failReads || _readbackFails) {
      _readbackFails = false;
      throw StateError('Storage unavailable');
    }
    return value;
  }

  @override
  Future<void> write(String next) async {
    writes++;
    if (failure == 'before-write') throw StateError('Disk full');
    if (failure == 'discard') return;
    value = next;
    if (failure == 'after-write') throw StateError('Lost completion');
    if (failure == 'readback') _readbackFails = true;
  }
}
