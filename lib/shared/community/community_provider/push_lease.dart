part of '../community_provider.dart';

typedef CommunitySnapshotWriter =
    Future<void> Function(List<Community> communities);

/// Exports persisted communities to the notification service extension.
final communitySnapshotWriterProvider = Provider<CommunitySnapshotWriter>((
  ref,
) {
  return registerBuzzPushCommunitySnapshot;
});

final _communitySnapshotSyncProvider = Provider<_CommunitySnapshotSync>((ref) {
  return _CommunitySnapshotSync(ref.read(communitySnapshotWriterProvider));
});

/// Publishes a community's inactive push lease. With a [deadline], the
/// attempt fails once it passes, and an EVENT not yet sent by then never is.
/// Implementations must also call [checkCurrent] after asynchronous work and
/// immediately before publication; an expired caller must not publish later.
typedef CommunityPushLeaseDeactivator =
    Future<void> Function(
      Community community, {
      int? generation,
      DateTime? deadline,
      void Function()? checkCurrent,
    });

final communityPushLeaseDeactivatorProvider =
    Provider<CommunityPushLeaseDeactivator>((ref) {
      return (community, {generation, deadline, checkCurrent}) =>
          _deactivateCommunityPushLease(
            community,
            generation: generation,
            deadline: deadline,
            checkCurrent: checkCurrent,
            relayAuth: ref.read(hostedRelayAuthProvider),
            diagnostics: ref.read(diagnosticReporterProvider),
          );
    });

/// Reads the push lease the active community's relay holds for this
/// installation, or null when it holds none. Throws when the relay doesn't
/// answer, or when the active community changes while the read is out.
typedef CommunityPushLeaseReader =
    Future<BuzzPushLeaseState?> Function(Community community);

final communityPushLeaseReaderProvider = Provider<CommunityPushLeaseReader>((
  ref,
) {
  return (community) => readCommunityPushLease(
    community,
    query: ref.read(relaySessionProvider.notifier).queryRelay,
    currentRelay: () => ref.read(relayConfigProvider),
  );
});

typedef CommunityPushLeaseRevocationEnqueuer =
    Future<bool> Function(Community community);

final communityPushLeaseRevocationEnqueuerProvider =
    Provider<CommunityPushLeaseRevocationEnqueuer>((ref) {
      return ref.watch(buzzPushLeaseRevocationOutboxProvider).enqueueCommunity;
    });

typedef CommunityPushLeaseRevocationTrigger = Future<void> Function();

final communityPushLeaseRevocationTriggerProvider =
    Provider<CommunityPushLeaseRevocationTrigger>((ref) {
      return ref.watch(buzzPushLeaseRevocationOutboxProvider).trigger;
    });

/// The relay key, member and installation a community's push lease is for.
typedef _PushLeaseTarget = ({
  BuzzPushLeaseDescriptor descriptor,
  String nsec,
  String memberPubkey,
  String installationId,
});

bool get _usesIosPushLifecycle => defaultTargetPlatform == TargetPlatform.iOS;

Future<void> _authorizePushCommunity(
  Community community, {
  void Function()? checkCurrent,
}) async {
  checkCurrent?.call();
  if (_usesIosPushLifecycle) {
    await iosPushLifecycle.authorizeCommunity(
      community,
      checkCurrent: checkCurrent,
    );
    checkCurrent?.call();
  }
}

bool _samePushAddress(Community a, Community b) =>
    a.id == b.id &&
    a.nsec == b.nsec &&
    a.pubkey == b.pubkey &&
    canonicalBuzzPushRelayOrigin(a.relayUrl) ==
        canonicalBuzzPushRelayOrigin(b.relayUrl) &&
    a.pushLifecycleEpoch == b.pushLifecycleEpoch &&
    a.pushLeaseInstallationId == b.pushLeaseInstallationId;

Future<_PushLeaseTarget> _pushLeaseTarget(
  Community community, {
  DateTime? deadline,
  void Function()? checkCurrent,
}) async {
  await _authorizePushCommunity(community, checkCurrent: checkCurrent);
  checkCurrent?.call();
  final nsec = community.nsec;
  if (nsec == null || nsec.isEmpty) {
    throw StateError('Push lease requires community signing key.');
  }
  final decoded = nostr.Nip19.decode(payload: nsec);
  final memberPubkey = community.pubkey ?? derivePublicKeyHex(decoded.data);
  final descriptor = await fetchBuzzPushLeaseDescriptor(
    canonicalBuzzPushRelayHttpUrl(community.relayUrl),
    timeout: _within(deadline, const Duration(seconds: 8)),
  );
  await _authorizePushCommunity(community, checkCurrent: checkCurrent);
  checkCurrent?.call();
  _checkDeadline(deadline);
  // A gateway change leaves no grant for the relay, but the lease the relay
  // holds is still addressed by the id the community saved.
  var installationId = community.pushLeaseInstallationId;
  if (installationId == null) {
    final matchingGrant = (await readBuzzPushEndpointGrants())
        .where(
          (grant) =>
              grant.relayOrigin ==
              canonicalBuzzPushRelayOrigin(community.relayUrl),
        )
        .firstOrNull;
    await _authorizePushCommunity(community, checkCurrent: checkCurrent);
    checkCurrent?.call();
    _checkDeadline(deadline);
    if (matchingGrant == null) {
      throw StateError('No endpoint grant exists for the push lease.');
    }
    installationId = matchingGrant.installationId;
  }
  return (
    descriptor: descriptor,
    nsec: nsec,
    memberPubkey: memberPubkey,
    installationId: installationId,
  );
}

/// [limit], or less when [deadline] comes sooner.
Duration _within(DateTime? deadline, Duration limit) {
  if (deadline == null) return limit;
  final remaining = deadline.difference(DateTime.now());
  if (remaining.isNegative) return Duration.zero;
  return remaining < limit ? remaining : limit;
}

void _checkDeadline(DateTime? deadline) {
  if (deadline != null && !DateTime.now().isBefore(deadline)) {
    throw TimeoutException('The push opt-out ran out of time');
  }
}

/// Reads [community]'s push lease through [query], which sends to whichever
/// relay [currentRelay] names when it runs. Throws when that relay or key is
/// no longer [community]'s: a switch while the read waits would otherwise
/// settle one community from another's relay.
@visibleForTesting
Future<BuzzPushLeaseState?> readCommunityPushLease(
  Community community, {
  required Future<List<NostrEvent>> Function(List<NostrFilter> filters) query,
  required RelayConfig Function() currentRelay,
}) async {
  final expected = RelayConfig(baseUrl: community.relayUrl).baseUrl;
  void checkStillCurrent() {
    final relay = currentRelay();
    if (relay.baseUrl != expected || relay.nsec != community.nsec) {
      throw StateError('The active community changed during the lease read.');
    }
  }

  final target = await _pushLeaseTarget(community);
  await _authorizePushCommunity(community);
  checkStillCurrent();
  final events = await query([
    NostrFilter(
      kinds: const [buzzPushLeaseKind],
      authors: [target.memberPubkey],
      tags: {
        '#d': [target.installationId],
      },
      limit: 1,
      // A replica can lag the write that replaced the lease.
      extensions: const {'consistency': 'strong'},
    ),
  ]);
  await _authorizePushCommunity(community);
  checkStillCurrent();
  final event = events.firstOrNull;
  if (event == null) return null;
  return decryptBuzzPushLease(
    event: event,
    descriptor: target.descriptor,
    nsec: target.nsec,
  );
}

Future<void> _deactivateCommunityPushLease(
  Community community, {
  int? generation,
  DateTime? deadline,
  void Function()? checkCurrent,
  required HostedRelayAuth relayAuth,
  required DiagnosticReporter diagnostics,
}) async {
  final state = community.pushSubscriptionState;
  final acceptedGeneration = state.acceptedGeneration;
  if (acceptedGeneration == null && generation == null) {
    return;
  }
  final (
    :descriptor,
    :nsec,
    :memberPubkey,
    :installationId,
  ) = await _pushLeaseTarget(
    community,
    deadline: deadline,
    checkCurrent: checkCurrent,
  );
  checkCurrent?.call();
  final uri = Uri.parse(community.relayUrl);
  final httpScheme = switch (uri.scheme) {
    'wss' => 'https',
    'ws' => 'http',
    _ => uri.scheme,
  };
  final wsScheme = httpScheme == 'https' ? 'wss' : 'ws';
  final wsUrl = uri.replace(scheme: wsScheme).toString();
  // The community being removed may not be the active session, so ask for its
  // own assertion: a hosted relay refuses the socket upgrade without one.
  final relayConfig = RelayConfig(
    baseUrl: uri.replace(scheme: httpScheme).toString(),
    nsec: nsec,
  );
  // Skip over the one renewal generation that could already be in flight
  // when removal begins. Strict relay monotonicity then makes any stale
  // active publication lose to this tombstone.
  final tombstoneGeneration =
      generation ?? (state.generationCursor ?? acceptedGeneration!) + 2;
  await publishBuzzPushLeaseTombstone(
    descriptor: descriptor,
    installationId: installationId,
    generation: tombstoneGeneration,
    nsec: nsec,
    memberPubkey: memberPubkey,
    submit:
        ({required kind, required content, required tags, createdAt}) async {
          final headers = await relayAuth.headers(
            relayConfig,
            background: true,
            fresh: true,
          );
          await _authorizePushCommunity(community, checkCurrent: checkCurrent);
          checkCurrent?.call();
          _checkDeadline(deadline);
          return submitSignedEventOnce(
            wsUrl: wsUrl,
            headers: headers,
            nsec: nsec,
            kind: kind,
            content: content,
            tags: tags,
            createdAt: createdAt,
            deadline: deadline,
            mayPublish: () {
              try {
                checkCurrent?.call();
                _checkDeadline(deadline);
                return true;
              } catch (_) {
                return false;
              }
            },
            diagnostics: diagnostics,
          );
        },
  );
  checkCurrent?.call();
  _checkDeadline(deadline);
  pushLeaseCleanupError.value = null;
}

class _CommunitySnapshotSync {
  _CommunitySnapshotSync(this._writer);

  final CommunitySnapshotWriter _writer;
  String? _lastSuccessfulSnapshot;
  Future<void> _mutationTail = Future.value();

  Future<void> _serializeMutation(Future<void> Function() operation) {
    final result = _mutationTail.then((_) => operation());
    _mutationTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> write(
    List<Community> communities, {
    void Function()? checkCurrent,
  }) {
    checkCurrent?.call();
    // The native bridge independently orders credentials and policy. Do not
    // queue membership key maintenance behind its suspended lifecycle probe.
    // Custom writers retain the original serialized, deduplicated contract.
    if (_writer == registerBuzzPushCommunitySnapshot) {
      return registerBuzzPushCommunitySnapshot(
        communities,
        checkCurrent: checkCurrent,
      );
    }
    return _serializeMutation(() {
      checkCurrent?.call();
      return _write(communities, checkCurrent: checkCurrent);
    });
  }

  Future<void> _write(
    List<Community> communities, {
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    final effectiveCommunities = communities;
    final contentFingerprint = effectiveCommunities
        .map(
          (community) => [
            community.id,
            community.name,
            community.relayUrl,
            community.pubkey,
            community.nsec,
            community.pushNotificationsEnabled,
            community.pushLifecycleEpoch,
            community.pushLeaseInstallationId,
            buzzPushSubscriptionStateFingerprint(
              community.pushSubscriptionState,
            ),
          ].join('\u0000'),
        )
        .join('\u0001');
    if (contentFingerprint == _lastSuccessfulSnapshot) return;
    await _writer(effectiveCommunities);
    checkCurrent?.call();
    _lastSuccessfulSnapshot = contentFingerprint;
  }
}

Future<void> syncCommunitySnapshot(
  Ref ref,
  List<Community> communities, {
  void Function()? checkCurrent,
}) async {
  checkCurrent?.call();
  try {
    await ref
        .read(_communitySnapshotSyncProvider)
        .write(communities, checkCurrent: checkCurrent);
    checkCurrent?.call();
    pushCommunitySnapshotError.value = null;
  } catch (error, stackTrace) {
    checkCurrent?.call();
    reportPushCommunitySnapshotError(error, stackTrace);
  }
}

/// Schedules membership maintenance without making push export load-bearing.
Future<void> syncStoredCommunitySnapshot(Ref ref) async {
  unawaited(_syncStoredCommunitySnapshot(ref));
}

Future<void> _syncStoredCommunitySnapshot(Ref ref) async {
  try {
    final communities = await ref.read(communityStorageProvider).loadAll();
    await syncCommunitySnapshot(ref, communities);
  } catch (error, stackTrace) {
    reportPushCommunitySnapshotError(error, stackTrace);
  }
}
