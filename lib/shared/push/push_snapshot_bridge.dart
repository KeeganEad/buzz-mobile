part of 'push_bridge.dart';

// Native credential replacement is short and independent of lifecycle checks.
// Policy work has its own queue; a superseded export never writes its old keys
// (including from the failure/clear path after a suspended native probe).
final _pushSnapshotSync = _BuzzPushSnapshotSync();

Future<void> registerBuzzPushCommunitySnapshot(
  List<Community> communities, {
  void Function()? checkCurrent,
}) async {
  if (defaultTargetPlatform != TargetPlatform.iOS) return;
  await _pushSnapshotSync.write(
    List.unmodifiable(communities),
    checkCurrent: checkCurrent,
  );
}

class _BuzzPushSnapshotSync {
  int _revision = 0;

  // Producers that suspend before exporting must not promote their captured
  // memberships over an export that started while they were suspended.
  int get revision => _revision;

  final _credentials = SerialQueue();
  final _policies = SerialQueue();

  Future<void> write(
    List<Community> communities, {
    void Function()? checkCurrent,
  }) {
    checkCurrent?.call();
    final revision = ++_revision;
    final signingKeys = _signingKeys(communities);
    final credentials = _credentials.run(() async {
      checkCurrent?.call();
      await _channel.invokeMethod<void>('syncPushSnapshot', {
        'section': 'signingKeys',
        'signingKeys': signingKeys,
      });
      checkCurrent?.call();
    });
    final policy = _policies.run(() async {
      checkCurrent?.call();
      await credentials;
      checkCurrent?.call();
      if (revision != _revision) return;
      await _registerBuzzPushCommunityPolicies(
        communities,
        signingKeys,
        isCurrent: () => revision == _revision,
        checkCurrent: checkCurrent,
      );
    });
    // Observe credential failure immediately, even while older policy waits.
    // The returned operation still reports the failure to its caller.
    unawaited(credentials.catchError((Object _, StackTrace _) {}));
    return policy;
  }
}

Map<String, String> _signingKeys(List<Community> communities) {
  // Signing keys are portable membership credentials, not push authority.
  // Maintain them even when native continuity or the local overlay is locked.
  final signingKeys = <String, String>{};
  for (final community in communities) {
    final nsec = community.nsec;
    if (nsec == null || nsec.isEmpty) continue;
    try {
      final decoded = nostr.Nip19.decode(payload: nsec);
      if (decoded.prefix != nostr.Nip19Prefix.nsec ||
          decoded.data.length != 64) {
        continue;
      }
      signingKeys[community.id] = decoded.data;
    } catch (_) {
      // Native storage is fail-closed; malformed keys are never exported.
    }
  }

  return signingKeys;
}

Future<void> _registerBuzzPushCommunityPolicies(
  List<Community> communities,
  Map<String, String> signingKeys, {
  required bool Function() isCurrent,
  void Function()? checkCurrent,
}) async {
  bool exported(Community community) =>
      community.pushNotificationsEnabled ||
      community.pushSubscriptionState.pendingTombstoneGeneration != null;
  final List<BuzzPushCommunitySnapshot> snapshots;
  final String epoch;
  try {
    checkCurrent?.call();
    var prepared = communities;
    if (communities.any((community) => community.pushLifecycleEpoch == null)) {
      // First adoption must include hidden memberships too. Normal startup
      // already loads these, but direct snapshot callers must be safe as well.
      final persisted = await CommunityStorage().loadPersistedMemberships();
      checkCurrent?.call();
      final all = await iosPushLifecycle.prepareAll([
        ...persisted,
        ...communities,
      ], checkCurrent: checkCurrent);
      checkCurrent?.call();
      prepared = [
        for (var index = 0; index < communities.length; index++)
          communities[index].pushLifecycleEpoch == null
              ? all[persisted.length + index]
              : communities[index],
      ];
    }
    final authorized = <Community>[];
    for (final community in prepared) {
      try {
        await iosPushLifecycle.authorizeCommunity(
          community,
          checkCurrent: checkCurrent,
        );
        checkCurrent?.call();
        authorized.add(community);
      } on IosPushLifecycleQuarantined catch (error, stackTrace) {
        // Legacy cleanup cannot prove local ownership. Keep its credentials
        // and evidence, but do not suppress policies for healthy memberships.
        reportPushLeaseCleanupError(error, stackTrace);
      }
    }
    checkCurrent?.call();
    epoch = (await iosPushLifecycle.resolve()).epoch;
    checkCurrent?.call();
    if (prepared.any((community) => community.pushLifecycleEpoch != epoch)) {
      throw const IosPushLifecycleException(
        'Push lifecycle changed in flight.',
      );
    }
    // An unconfirmed opt-out stays in until the relay confirms it.
    snapshots = [
      for (final community in authorized)
        if (exported(community))
          BuzzPushCommunitySnapshot(
            id: community.id,
            name: community.name,
            relayUrl: community.relayUrl,
            pubkey: community.pubkey ?? pubkeyFromNsec(community.nsec),
            subscriptions: community.pushSubscriptionState.authoritative,
          ),
    ];
  } catch (error, stackTrace) {
    checkCurrent?.call();
    if (!isCurrent()) return;
    try {
      await _channel.invokeMethod<void>('syncPushSnapshot', {
        'section': 'communities',
        'communities': <Object?>[],
        'signingKeys': signingKeys,
      });
    } catch (_) {
      // Preserve the original authority failure, not a maintenance failure.
    }
    Error.throwWithStackTrace(error, stackTrace);
  }
  checkCurrent?.call();
  if (!isCurrent()) return;
  await _channel.invokeMethod<void>('syncPushSnapshot', {
    'section': 'communities',
    'communities': [for (final snapshot in snapshots) snapshot.toJson()],
    'signingKeys': signingKeys,
    'pushLifecycleEpoch': epoch,
  });
  checkCurrent?.call();
}
