import '../hosted/known_community_sync.dart';
import '../hosted/known_community_sync_provider.dart';
import '../hosted/builderlab_account.dart';
import '../hosted/hosted_relay_auth.dart';

import 'dart:async';
import 'dart:developer' as developer;
import 'dart:math';

import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../auth/auth_provider.dart';
import '../channels/channel_list_snapshot.dart';
import '../channels/saved_message_store.dart';
import '../diagnostics/diagnostic_reporter.dart';
import '../home/home_feed_snapshot_storage.dart';
import '../profile/profile_snapshot.dart';
import '../outbox/text_outbox_store.dart';
import '../push/dev_push_lease.dart';
import '../push/foreground_shown_recorder.dart';
import '../push/ios_push_lifecycle.dart';
import '../push/push_bridge.dart';
import '../push/push_lease_revocation_outbox.dart';
import '../push/push_subscription.dart';
import '../push/shown_message_store.dart';
import '../relay/media_disk_cache.dart';
import '../relay/nostr_models.dart';
import '../relay/relay_session.dart';
import '../relay/signed_event_relay.dart';
import '../relay/relay_provider.dart'
    show RelayConfig, pubkeyFromNsec, relayConfigProvider;
import 'community.dart';
import 'community_storage.dart';

part 'community_provider/push_lease.dart';
part 'community_provider/push_toggle.dart';

final class CommunityTransitionCoordinator {
  final Map<Object, Future<void> Function()> _callbacks = {};
  Future<void>? _inFlight;
  Future<void> _operationTail = Future.value();

  void Function() register(Future<void> Function() callback) {
    final owner = Object();
    _callbacks[owner] = callback;
    return () => _callbacks.remove(owner);
  }

  /// Runs a complete community mutation after every earlier mutation finishes.
  ///
  /// Queue credential/active-community edits too; sharing cleanup is not enough.
  Future<void> runExclusive(Future<void> Function() operation) {
    final result = _operationTail.then((_) => operation());
    _operationTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> run() {
    final inFlight = _inFlight;
    if (inFlight != null) return inFlight;

    final run = _runCallbacks();
    _inFlight = run;
    run.whenComplete(() {
      if (identical(_inFlight, run)) _inFlight = null;
    });
    return run;
  }

  Future<void> _runCallbacks() async {
    await Future.wait(
      _callbacks.values.map((callback) async {
        try {
          await callback();
        } catch (error, stackTrace) {
          developer.log(
            'Community transition cleanup failed',
            name: 'buzz.community',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }),
    );
  }
}

final communityTransitionProvider = Provider<CommunityTransitionCoordinator>(
  (ref) => CommunityTransitionCoordinator(),
);

final communityStorageProvider = Provider<CommunityStorage>((ref) {
  return CommunityStorage(diagnostics: ref.read(diagnosticReporterProvider));
});

/// How long an opt-out may stay pending, counted from the tap, before it
/// fails (docs/mobile-push-suppression.md, rule 29).
const pushOptOutTimeout = Duration(seconds: 10);

/// Where an opt-out started in this app run stands.
enum PushOptOutStatus {
  /// Its tombstone is being published. Settings shows it pending.
  turningOff,

  /// It failed or went unconfirmed. Settings shows the relay's last confirmed
  /// setting and warns that notifications may continue.
  failed,
}

/// The opt-out status of each community, by id. A community with none either
/// has no opt-out under way, or has one left unconfirmed by an earlier run.
class PushOptOutStatusNotifier extends Notifier<Map<String, PushOptOutStatus>> {
  @override
  Map<String, PushOptOutStatus> build() => const {};

  bool isTurningOff(String id) => state[id] == PushOptOutStatus.turningOff;

  void set(String id, PushOptOutStatus status) =>
      state = {...state, id: status};

  void clear(String id) {
    if (!state.containsKey(id)) return;
    state = {...state}..remove(id);
  }
}

final pushOptOutStatusProvider =
    NotifierProvider<PushOptOutStatusNotifier, Map<String, PushOptOutStatus>>(
      PushOptOutStatusNotifier.new,
    );

class CommunityListNotifier extends AsyncNotifier<List<Community>> {
  Future<void> _pushMutationTail = Future.value();
  final Map<String, _PushToggleAttempt> _pushToggleAttempts = {};

  Future<T> _serializePushMutation<T>(
    Future<T> Function() operation, {
    void Function()? checkCurrent,
  }) {
    final result = _pushMutationTail.then((_) {
      checkCurrent?.call();
      return operation();
    });
    _pushMutationTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  @override
  Future<List<Community>> build() async {
    ref.onDispose(() {
      for (final attempt in _pushToggleAttempts.values) {
        attempt.cancel();
      }
      // Keep ownership until each bounded caller settles its independent
      // status. Clearing here strands surviving Settings in turningOff.
    });
    final storage = ref.read(communityStorageProvider);
    final communities = await storage.loadAll();
    unawaited(_removeOrphanChannelListSnapshots(communities));
    unawaited(_removeOrphanMediaCaches(fallback: communities));
    unawaited(syncCommunitySnapshot(ref, communities));
    return communities;
  }

  /// Removes a saved identity without letting awaited cleanup change the account
  /// that confirmed its remote edit. An explicit null confirmation is local-only.
  Future<void> removeCommunity(
    String id, {
    String? confirmedSubject,
    bool accountConfirmed = false,
  }) async {
    final account = ref.read(builderlabAccountProvider);
    final sync = ref.read(knownCommunitySyncProvider);
    final subject = sync == null
        ? null
        : accountConfirmed
        ? confirmedSubject
        : await account.localEditSubject();
    return ref.read(communityTransitionProvider).runExclusive(() async {
      var revocationJournaled = false;
      final storage = ref.read(communityStorageProvider);
      final activeId = await storage.loadActiveId();
      if (activeId == id) {
        await ref.read(communityTransitionProvider).run();
      }
      final current = state.value ?? await storage.loadAll();
      final removedIndex = current.indexWhere(
        (community) => community.id == id,
      );
      if (sync != null && await account.localEditSubject() != subject) {
        throw AccountFailure.differentAccount;
      }
      if (removedIndex >= 0) {
        await _removeChannelListSnapshot(current[removedIndex]);
        // Persist every remote-cleanup dependency before erasing credentials.
        // iOS cleanup uncertainty must not prevent ordinary local removal;
        // its outbox retains unverified authority without native enrollment.
        // Other platforms still require durable cleanup before deleting keys.
        try {
          revocationJournaled = await ref.read(
            communityPushLeaseRevocationEnqueuerProvider,
          )(current[removedIndex]);
        } catch (error, stackTrace) {
          if (!_usesIosPushLifecycle) rethrow;
          reportPushLeaseCleanupError(error, stackTrace);
        }
      }
      // A durable revocation commits this removal to its confirmed account.
      // Finish local deletion even if the account changed during journaling;
      // aborting now would leave a saved community with a revoked push lease.
      if (!revocationJournaled &&
          sync != null &&
          await account.localEditSubject() != subject) {
        throw AccountFailure.differentAccount;
      }
      final updatedList = current.where((w) => w.id != id).toList();
      final outbox = ref.read(textOutboxStoreProvider);
      outbox.beginRemoval(id);
      try {
        await storage.remove(
          id,
          accountSyncOwner: subject == null
              ? null
              : '${account.accountOrigin.origin}\n$subject',
        );
        state = AsyncData(updatedList);
        try {
          await outbox.removeCommunity(id);
        } catch (error) {
          // Membership is already gone. Startup retries orphan deletion before
          // the outbox can replay under another identity.
          developer.log(
            'Message outbox cleanup failed: ${error.runtimeType}',
            name: 'buzz.community',
          );
        }
      } finally {
        outbox.endRemoval(id);
      }
      ref.read(knownCommunitySyncProvider)?.trigger();

      await _removeOrphanChannelListSnapshots(updatedList);
      unawaited(syncCommunitySnapshot(ref, updatedList));

      // If we removed the active community, switch to another or sign out.
      if (activeId == id) {
        final remaining = state.value ?? [];
        if (remaining.isNotEmpty) {
          await storage.saveActiveId(remaining.first.id);
          _reportAs(remaining.first);
          // Reassign list state so activeCommunityProvider picks up the new ID.
          state = AsyncData([...remaining]);
          ref.invalidate(authProvider);
        } else {
          await storage.clearActiveId();
          _reportAs(null);
          // Invalidate auth so it re-evaluates against the now-empty storage
          // and transitions to unauthenticated.
          ref.invalidate(authProvider);
        }
      }
      // Deleting up to a full cache can take a while; never hold the removal
      // on it. The launch sweep retries a failure.
      unawaited(_removeOrphanMediaCaches());
      if (revocationJournaled) {
        unawaited(
          ref.read(communityPushLeaseRevocationTriggerProvider)().catchError((
            Object error,
            StackTrace stackTrace,
          ) {
            reportPushLeaseCleanupError(error, stackTrace);
          }),
        );
      }
    });
  }

  String? _channelSnapshotPubkey(Community community) =>
      pubkeyFromNsec(community.nsec?.trim()) ?? community.pubkey;

  Future<void> _removeChannelListSnapshot(Community community) async {
    final snapshots = ref.read(channelListSnapshotStorageProvider);
    final profiles = ref.read(profileSnapshotStorageProvider);
    final home = ref.read(homeFeedSnapshotStorageProvider);
    final pubkey = _channelSnapshotPubkey(community);
    if (pubkey == null) return;
    try {
      // Retire writers before the revocation journal or credential changes.
      // A disposable cache must never prevent local sign-out.
      await Future.wait([
        ?snapshots?.remove(pubkey, community.relayUrl),
        ?profiles?.remove(pubkey, community.relayUrl),
        ?home?.remove(pubkey, community.relayUrl),
        ref.read(savedMessageStoreProvider).removeScope((
          communityId: community.id,
          pubkey: pubkey,
        )),
      ]);
    } catch (error, stackTrace) {
      developer.log(
        'Channel snapshot deletion failed; orphan cleanup will retry',
        name: 'buzz.community',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _removeOrphanChannelListSnapshots(
    List<Community> communities,
  ) async {
    final snapshots = ref.read(channelListSnapshotStorageProvider);
    final profiles = ref.read(profileSnapshotStorageProvider);
    final home = ref.read(homeFeedSnapshotStorageProvider);
    final scopes = [
      for (final community in communities)
        if (_channelSnapshotPubkey(community) case final pubkey?)
          (pubkey: pubkey, relay: community.relayUrl),
    ];
    await Future.wait([
      ?snapshots?.removeOrphans({
        for (final scope in scopes)
          ChannelListSnapshotStorage.key(scope.pubkey, scope.relay),
      }),
      ?profiles?.removeOrphans({
        for (final scope in scopes)
          ProfileSnapshotStorage.key(scope.pubkey, scope.relay),
      }),
      ?home?.removeOrphans({
        for (final scope in scopes)
          HomeFeedSnapshotStorage.key(scope.pubkey, scope.relay),
      }),
      ref.read(savedMessageStoreProvider).removeOrphans({
        for (final community in communities)
          if (_channelSnapshotPubkey(community) case final pubkey?)
            (communityId: community.id, pubkey: pubkey),
      }),
    ]);
  }

  /// Deletes the image caches and saved channel directories of communities no
  /// longer in the list. A failure, or a write that lands after the delete, is
  /// swept on the next launch.
  ///
  /// Sweeps run one at a time, each keeping what the community list holds
  /// when it starts, so an older sweep can never delete a newer community's
  /// cache. [fallback] stands in for the list while it is still loading.
  Future<void> _removeOrphanMediaCaches({List<Community>? fallback}) =>
      _mediaSweep = _mediaSweep.then((_) => _sweepMediaCaches(fallback));

  Future<void> _mediaSweep = Future.value();

  Future<void> _sweepMediaCaches(List<Community>? fallback) async {
    try {
      final root = await ref.read(mediaCacheRootProvider.future);
      if (root == null) return;
      List<Community>? current() =>
          state.isLoading ? fallback ?? state.value : state.value;
      var communities = current();
      if (communities == null) return;
      Set<String> retained() {
        // A list briefly unavailable mid-sweep keeps the last one seen.
        communities = current() ?? communities;
        return {
          for (final community in communities!)
            if (_channelSnapshotPubkey(community) != null) community.id,
        };
      }

      await MediaDiskCache.removeOrphans(root, retained);
    } catch (error, stackTrace) {
      developer.log(
        'Media cache deletion failed; the next launch will retry',
        name: 'buzz.community',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Names [community]'s member on reports from now on. The providers that
  /// derive the member from the active community settle a frame later, and a
  /// report raised in between would name the previous member.
  void _reportAs(Community? community) => ref
      .read(diagnosticReporterProvider)
      .setMember(pubkeyFromNsec(community?.nsec));

  Future<void> switchCommunity(String id) {
    return ref.read(communityTransitionProvider).runExclusive(() async {
      final storage = ref.read(communityStorageProvider);
      final activeId = await storage.loadActiveId();
      if (activeId == id) return;
      // From storage: while the list reloads (after sign-in, say), state can
      // still hold the previous list. Read before anything changes, so a
      // failed read leaves the switch to retry.
      final target = (await storage.loadAll())
          .where((c) => c.id == id)
          .firstOrNull;
      await ref.read(communityTransitionProvider).run();
      await storage.saveActiveId(id);
      _reportAs(target);
      // Reassign list state to trigger activeCommunityProvider (which watches
      // communityListProvider.future) to rebuild and pick up the new active ID.
      // We can't use ref.invalidate(activeCommunityProvider) here because that
      // creates a circular dependency — activeCommunityProvider watches us.
      state = AsyncData([...state.value ?? []]);
      // Invalidate auth so AuthState.community reflects the new active community.
      ref.invalidate(authProvider);
    });
  }

  /// Refresh only push fields; portable records cannot confer iOS authority.
  Future<List<Community>> _preparePushCommunities(
    String id, {
    Community? expected,
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    final current =
        state.value ?? await ref.read(communityStorageProvider).loadAll();
    checkCurrent?.call();
    final index = current.indexWhere((community) => community.id == id);
    if (index < 0) return current;
    if (!_usesIosPushLifecycle) {
      if (state.value == null) state = AsyncData(current);
      return current;
    }
    if (expected != null) {
      if (expected.id != id) throw StateError('The push community changed.');
      // An already-fenced operation must never acquire a replacement epoch.
      if (expected.pushLifecycleEpoch != null) {
        await _authorizePushCommunity(expected, checkCurrent: checkCurrent);
        checkCurrent?.call();
      }
    }
    final stored = await ref
        .read(communityStorageProvider)
        .loadPersistedMemberships();
    checkCurrent?.call();
    final preparedAll = await iosPushLifecycle.prepareAll([
      ...stored,
      ...current,
      ?expected,
    ], checkCurrent: checkCurrent);
    checkCurrent?.call();
    final prepared = preparedAll[stored.length + index];
    if (expected != null) {
      // First adoption must see hidden memberships too, before any individual
      // expected snapshot can create the lifecycle document.
      if (expected.pushLifecycleEpoch == null) expected = preparedAll.last;
      await _authorizePushCommunity(expected, checkCurrent: checkCurrent);
      checkCurrent?.call();
      if (!_samePushAddress(expected, prepared)) {
        throw StateError('The push installation changed during the operation.');
      }
    }
    final latest = state.value ?? current;
    final latestIndex = latest.indexWhere((community) => community.id == id);
    if (latestIndex < 0 ||
        !_samePushAddress(latest[latestIndex], current[index])) {
      throw StateError('The push community changed during preparation.');
    }
    final refreshed = latest[latestIndex].copyWith(
      pushLifecycleEpoch: prepared.pushLifecycleEpoch,
      pushLeaseInstallationId: prepared.pushLeaseInstallationId,
      pushSubscriptionState: prepared.pushSubscriptionState,
    );
    final updated = [...latest]..[latestIndex] = refreshed;
    checkCurrent?.call();
    state = AsyncData(updated);
    await _checkPushCommunity(refreshed, checkCurrent: checkCurrent);
    checkCurrent?.call();
    return state.value!;
  }

  Future<void> _checkPushCommunity(
    Community expected, {
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    await _authorizePushCommunity(expected, checkCurrent: checkCurrent);
    checkCurrent?.call();
    final current = state.value?.where((c) => c.id == expected.id).firstOrNull;
    if (current == null || !_samePushAddress(current, expected)) {
      throw StateError('The push community changed during the operation.');
    }
  }

  Future<void> _savePushCommunity(
    Community updated, {
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    await _checkPushCommunity(updated, checkCurrent: checkCurrent);
    checkCurrent?.call();
    await ref
        .read(communityStorageProvider)
        .savePush(updated, checkCurrent: checkCurrent);
    checkCurrent?.call();
    await _checkPushCommunity(updated, checkCurrent: checkCurrent);
    checkCurrent?.call();
    final current = state.value!;
    final index = current.indexWhere((community) => community.id == updated.id);
    final updatedList = [...current]..[index] = updated;
    state = AsyncData(updatedList);
    await syncCommunitySnapshot(ref, updatedList, checkCurrent: checkCurrent);
    checkCurrent?.call();
    await _checkPushCommunity(updated, checkCurrent: checkCurrent);
    checkCurrent?.call();
  }

  Future<void> updateDesiredPushSubscriptions(
    String id,
    List<BuzzPushSubscription> desired,
  ) => _serializePushMutation(() async {
    final current = await _preparePushCommunities(id);
    final index = current.indexWhere((community) => community.id == id);
    if (index < 0) return;

    final community = current[index];
    if (buzzPushSubscriptionsFingerprint(
          community.pushSubscriptionState.desired,
        ) ==
        buzzPushSubscriptionsFingerprint(desired)) {
      return;
    }
    final updated = community.copyWith(
      pushSubscriptionState: community.pushSubscriptionState.withDesired(
        desired,
      ),
    );
    await _savePushCommunity(updated);
  });

  Future<int> reservePushLeaseGeneration(String id, {Community? expected}) {
    return _serializePushMutation(() async {
      final current = await _preparePushCommunities(id, expected: expected);
      final index = current.indexWhere((community) => community.id == id);
      if (index < 0) throw StateError('Push community is unavailable.');

      final community = current[index];
      if (!community.pushNotificationsEnabled) {
        throw StateError('Push notifications are disabled.');
      }
      final cursor =
          community.pushSubscriptionState.generationCursor ??
          community.pushSubscriptionState.acceptedGeneration ??
          0;
      final generation = cursor + 1;
      final updated = community.copyWith(
        pushSubscriptionState: community.pushSubscriptionState
            .withReservedGeneration(generation),
      );
      await _savePushCommunity(updated);
      return generation;
    });
  }

  Future<bool> markPushLeaseAccepted(
    String id, {
    required List<BuzzPushSubscription> subscriptions,
    required int generation,
    Community? expected,
  }) => _serializePushMutation(() async {
    final current = await _preparePushCommunities(id, expected: expected);
    final index = current.indexWhere((community) => community.id == id);
    if (index < 0) return false;

    final community = current[index];
    final acceptedGeneration =
        community.pushSubscriptionState.acceptedGeneration ?? 0;
    final generationCursor =
        community.pushSubscriptionState.generationCursor ?? 0;
    if (generation < max(acceptedGeneration, generationCursor)) return false;
    if (buzzPushSubscriptionsFingerprint(
          community.pushSubscriptionState.desired,
        ) !=
        buzzPushSubscriptionsFingerprint(subscriptions)) {
      return false;
    }
    final updated = community.copyWith(
      pushSubscriptionState: community.pushSubscriptionState.withAccepted(
        subscriptions: subscriptions,
        generation: generation,
      ),
    );
    await _savePushCommunity(updated);
    return true;
  });

  Future<void> setPushNotificationsEnabled(String id, bool enabled) async {
    if (!enabled) return _runPushOptOut(id, retry: false);
    _pushToggleAttempts.remove(id)?.cancel();
    ref.read(pushOptOutStatusProvider.notifier).clear(id);
    await _setPushNotificationsEnabled(id, enabled: true);
  }

  /// One budget covers queueing, native preparation, persistence, snapshot,
  /// relay acknowledgement and the final accepted-state save. Timeout fences
  /// the continuation; it does not merely stop awaiting it.
  Future<void> _runPushOptOut(String id, {required bool retry}) async {
    final statuses = ref.read(pushOptOutStatusProvider.notifier);
    if (statuses.isTurningOff(id)) return;
    final attempt = _PushToggleAttempt();
    _pushToggleAttempts.remove(id)?.cancel();
    _pushToggleAttempts[id] = attempt;
    statuses.set(id, PushOptOutStatus.turningOff);
    Future<void> run() async {
      final before = state.value?.where((c) => c.id == id).firstOrNull;
      final advanceGeneration =
          retry &&
          before != null &&
          !before.pushNotificationsEnabled &&
          before.pushSubscriptionState.pendingTombstoneGeneration != null;
      final pending = await _setPushNotificationsEnabled(
        id,
        enabled: false,
        checkCurrent: attempt.check,
      );
      attempt.check();
      if (pending == null) {
        statuses.clear(id);
        return;
      }
      await _publishOptOut(
        id,
        expected: pending,
        deadline: attempt.deadline,
        advanceGeneration: advanceGeneration,
        checkCurrent: attempt.check,
      );
    }

    try {
      await run().timeout(
        pushOptOutTimeout,
        onTimeout: () {
          attempt.cancel();
          throw TimeoutException('The push opt-out ran out of time');
        },
      );
    } catch (error, stackTrace) {
      if (identical(_pushToggleAttempts[id], attempt)) {
        reportPushLeaseCleanupError(error, stackTrace);
        statuses.set(id, PushOptOutStatus.failed);
      }
    } finally {
      attempt.cancel();
      if (identical(_pushToggleAttempts[id], attempt)) {
        _pushToggleAttempts.remove(id);
      }
    }
  }

  /// Saves the switch and returns the pending opt-out's fenced community.
  Future<Community?> _setPushNotificationsEnabled(
    String id, {
    required bool enabled,
    void Function()? checkCurrent,
  }) async {
    Community? pendingCommunity;
    await _serializePushMutation(() async {
      final current = await _preparePushCommunities(
        id,
        checkCurrent: checkCurrent,
      );
      checkCurrent?.call();
      final index = current.indexWhere((community) => community.id == id);
      if (index < 0) return;

      final community = current[index];
      if (community.pushNotificationsEnabled == enabled) {
        if (!enabled &&
            community.pushSubscriptionState.pendingTombstoneGeneration !=
                null) {
          pendingCommunity = community;
        }
        return;
      }
      var pushState = community.pushSubscriptionState;
      if (!enabled &&
          (pushState.acceptedGeneration != null ||
              pushState.generationCursor != null)) {
        final cursor =
            pushState.generationCursor ?? pushState.acceptedGeneration ?? 0;
        pushState = pushState.withPendingTombstone(cursor + 1);
      }
      if (enabled) {
        // Before the switch is saved, so no publication can start from the
        // old record: the first wake would reach back into the time push was
        // off and notify for messages sent then.
        await recordAndroidPushBaseline(
          ref.read(shownMessageStoreOpenerProvider),
          id,
          restart: true,
        );
      }
      final updated = community.copyWith(
        pushNotificationsEnabled: enabled,
        pushSubscriptionState: pushState,
      );
      await _savePushCommunity(updated, checkCurrent: checkCurrent);
      checkCurrent?.call();
      if (!enabled && pushState.pendingTombstoneGeneration != null) {
        pendingCommunity = updated;
      }
    }, checkCurrent: checkCurrent);
    checkCurrent?.call();
    return pendingCommunity;
  }

  /// Makes one explicit attempt to finish a failed opt-out, for the user's
  /// Retry. Nothing retries an opt-out on its own.
  Future<void> retryPushOptOut(String id) => _runPushOptOut(id, retry: true);

  /// Publishes the saved opt-out tombstone and records how it ended. A
  /// failure is never retried automatically.
  Future<void> _publishOptOut(
    String id, {
    required Community expected,
    required DateTime deadline,
    required bool advanceGeneration,
    void Function()? checkCurrent,
  }) async {
    final statuses = ref.read(pushOptOutStatusProvider.notifier);
    final int? accepted;
    try {
      accepted = await _publishPendingTombstone(
        id,
        expected: expected,
        deadline: deadline,
        advanceGeneration: advanceGeneration,
        checkCurrent: checkCurrent,
      );
      checkCurrent?.call();
    } catch (error, stackTrace) {
      checkCurrent?.call();
      reportPushLeaseCleanupError(error, stackTrace);
      try {
        await _settleFailedOptOut(
          id,
          expected: expected,
          // A Retry only runs on an opt-out an earlier attempt left pending,
          // which that attempt's relay may hold. Its own failure, even before
          // sending, can't show the relay never received an opt-out.
          maybeReceived:
              advanceGeneration || error is SignedEventUnacknowledged,
          checkCurrent: checkCurrent,
        );
      } catch (settleError, settleStack) {
        reportPushLeaseCleanupError(settleError, settleStack);
      } finally {
        checkCurrent?.call();
        statuses.set(id, PushOptOutStatus.failed);
      }
      return;
    }
    if (accepted != null) {
      try {
        await _markPushLeaseTombstoneAccepted(
          id,
          accepted,
          expected: expected,
          checkCurrent: checkCurrent,
        );
        checkCurrent?.call();
      } catch (error, stackTrace) {
        checkCurrent?.call();
        // The relay accepted the tombstone; only recording that failed. The
        // opt-out stays pending, never reversed, until a lease read settles it.
        reportPushLeaseCleanupError(error, stackTrace);
        statuses.set(id, PushOptOutStatus.failed);
        return;
      }
    }
    checkCurrent?.call();
    pushLeaseCleanupError.value = null;
    statuses.clear(id);
  }

  /// Publishes a durably journaled opt-out tombstone. Returns the generation
  /// the relay accepted, which the caller records, or null when no opt-out
  /// was pending.
  ///
  /// Retrying reserves a higher generation before I/O, even after ambiguity.
  Future<int?> _publishPendingTombstone(
    String id, {
    required Community expected,
    required DateTime deadline,
    required bool advanceGeneration,
    void Function()? checkCurrent,
  }) async {
    Community? pendingCommunity;
    int? pendingGeneration;
    await _serializePushMutation(() async {
      final current = await _preparePushCommunities(
        id,
        expected: expected,
        checkCurrent: checkCurrent,
      );
      checkCurrent?.call();
      final index = current.indexWhere((community) => community.id == id);
      if (index < 0) return;
      final community = current[index];
      var pushState = community.pushSubscriptionState;
      final pending = pushState.pendingTombstoneGeneration;
      if (community.pushNotificationsEnabled || pending == null) return;
      if (advanceGeneration) {
        final cursor = pushState.generationCursor ?? pending;
        pushState = pushState.withPendingTombstone(cursor + 1);
      }
      final updated = community.copyWith(pushSubscriptionState: pushState);
      if (!identical(pushState, community.pushSubscriptionState)) {
        await _savePushCommunity(updated, checkCurrent: checkCurrent);
        checkCurrent?.call();
      }
      pendingCommunity = updated;
      pendingGeneration = pushState.pendingTombstoneGeneration;
    }, checkCurrent: checkCurrent);
    checkCurrent?.call();
    final community = pendingCommunity;
    final generation = pendingGeneration;
    if (community == null || generation == null) return null;
    // The tap-to-result timeout cannot know whether the relay saw this;
    // a timed-out attempt keeps its pending guard until reconciliation.
    await _checkPushCommunity(community, checkCurrent: checkCurrent);
    checkCurrent?.call();
    await ref.read(communityPushLeaseDeactivatorProvider)(
      community,
      generation: generation,
      deadline: deadline,
      checkCurrent: checkCurrent,
    );
    await _checkPushCommunity(community, checkCurrent: checkCurrent);
    checkCurrent?.call();
    return generation;
  }

  /// Restore a confirmed active lease only if the failed opt-out was never sent.
  /// Ambiguous attempts stay pending until [reconcilePushOptOut] reads the relay.
  Future<void> _settleFailedOptOut(
    String id, {
    required Community expected,
    required bool maybeReceived,
    void Function()? checkCurrent,
  }) => _serializePushMutation(() async {
    if (maybeReceived) return;
    final current = await _preparePushCommunities(
      id,
      expected: expected,
      checkCurrent: checkCurrent,
    );
    checkCurrent?.call();
    final index = current.indexWhere((community) => community.id == id);
    if (index < 0) return;
    final community = current[index];
    final pushState = community.pushSubscriptionState;
    if (community.pushNotificationsEnabled ||
        pushState.pendingTombstoneGeneration == null ||
        pushState.accepted == null) {
      return;
    }
    final updated = community.copyWith(
      pushNotificationsEnabled: true,
      pushSubscriptionState: pushState.withoutPendingTombstone(),
    );
    await _savePushCommunity(updated, checkCurrent: checkCurrent);
    checkCurrent?.call();
  }, checkCurrent: checkCurrent);

  Future<void> _markPushLeaseTombstoneAccepted(
    String id,
    int generation, {
    required Community expected,
    void Function()? checkCurrent,
  }) => _serializePushMutation(() async {
    final current = await _preparePushCommunities(
      id,
      expected: expected,
      checkCurrent: checkCurrent,
    );
    checkCurrent?.call();
    final index = current.indexWhere((community) => community.id == id);
    if (index < 0) return;
    final community = current[index];
    final updatedState = community.pushSubscriptionState.withAcceptedTombstone(
      generation,
    );
    if (identical(updatedState, community.pushSubscriptionState)) return;
    final updated = community.copyWith(pushSubscriptionState: updatedState);
    await _savePushCommunity(updated, checkCurrent: checkCurrent);
    checkCurrent?.call();
  }, checkCurrent: checkCurrent);

  /// Settles an unconfirmed opt-out from the lease the relay actually holds,
  /// on the next successful sync. An inactive lease, or none, confirms push
  /// is off. An active one turns push back on and keeps the warning. Throws
  /// when the relay doesn't answer, leaving the opt-out unconfirmed until the
  /// next read.
  Future<void> reconcilePushOptOut(String id) async {
    final statuses = ref.read(pushOptOutStatusProvider.notifier);
    bool unsettled(Community? community) =>
        community != null &&
        !community.pushNotificationsEnabled &&
        community.pushSubscriptionState.pendingTombstoneGeneration != null;
    if (statuses.isTurningOff(id)) return;
    final prepared = await _serializePushMutation(
      () => _preparePushCommunities(id),
    );
    final community = prepared
        .where((community) => community.id == id)
        .firstOrNull;
    if (statuses.isTurningOff(id) || !unsettled(community)) return;
    final generation =
        community!.pushSubscriptionState.pendingTombstoneGeneration;
    final lease = await ref.read(communityPushLeaseReaderProvider)(community);
    await _checkPushCommunity(community);
    final active = lease?.active ?? false;
    final settled = await _serializePushMutation(() async {
      // A Retry may have started while the read was out. Even once it has
      // ended, the read predates its tombstone, so it can't settle it.
      if (statuses.isTurningOff(id)) return false;
      final current = await _preparePushCommunities(id, expected: community);
      final index = current.indexWhere((community) => community.id == id);
      if (index < 0 || !unsettled(current[index])) return false;
      if (current[index].pushSubscriptionState.pendingTombstoneGeneration !=
          generation) {
        return false;
      }
      final latest = current[index];
      final pushState = latest.pushSubscriptionState;
      final updated = active
          ? latest.copyWith(
              pushNotificationsEnabled: true,
              pushSubscriptionState: pushState.withoutPendingTombstone(),
            )
          : latest.copyWith(
              pushSubscriptionState: pushState.withAcceptedTombstone(
                pushState.pendingTombstoneGeneration!,
              ),
            );
      await _savePushCommunity(updated);
      return true;
    });
    if (!settled) return;
    if (active) {
      statuses.set(id, PushOptOutStatus.failed);
    } else {
      statuses.clear(id);
    }
  }
}

final communityListProvider =
    AsyncNotifierProvider<CommunityListNotifier, List<Community>>(
      CommunityListNotifier.new,
    );

/// The currently active community, derived from the stored active ID and
/// the community list.
final activeCommunityProvider = FutureProvider<Community?>((ref) async {
  final communities = await ref.watch(communityListProvider.future);
  final storage = ref.read(communityStorageProvider);
  final activeId = await storage.loadActiveId();

  if (communities.isEmpty) return null;

  // This projection can outlive the list it captured above. Never persist a
  // fallback here: a newer authentication may already have selected a community
  // absent from that list. Authentication owns durable active-ID repair.
  return communities.firstWhere(
    (community) => community.id == activeId,
    orElse: () => communities.first,
  );
});
