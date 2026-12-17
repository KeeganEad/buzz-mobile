part of 'channels_provider.dart';

/// Read-your-writes for this client's own joins.
///
/// The relay confirms a join on its writer pool before its read replicas see
/// the new roster. A list read from a replica that still lacks it would
/// install a nonmember snapshot and take the composer away again, so while a
/// confirmed join is missing from a replica read, the read is repeated
/// against the writer pool, whose answer is authoritative either way.
extension ChannelsNotifierJoins on ChannelsNotifier {
  /// Records [channelId] as a join the writer pool has confirmed for this
  /// user, then reads the list again (from the writer pool while replicas
  /// lack the join).
  ///
  /// Returns whether the new list has the channel as a member. Read failures
  /// propagate; the join stays recorded, so a later read still shows it.
  Future<bool> installConfirmedJoin(String channelId) async {
    _confirmedJoins.add(channelId);
    // A rebuild retires a read in flight, and a read that starts it retires
    // itself once. Retry past both; a further retirement propagates like any
    // other read failure.
    for (var attempt = 1; ; attempt++) {
      try {
        final channels = await fetchFresh();
        return channels.any(
          (channel) => channel.id == channelId && channel.isMember,
        );
      } on StaleChannelRefresh {
        if (attempt == 3) rethrow;
      }
    }
  }

  /// Records [channelId] as a membership this client itself ended (a
  /// confirmed leave or delete), so the next list read doesn't treat its
  /// absence as a loss that needs a writer read. The saved-page purge has
  /// already been recorded.
  void noteConfirmedRemoval(String channelId) {
    _confirmedJoins.remove(channelId);
    _confirmedRemovals.add(channelId);
  }

  void _forgetConfirmedMemberships() {
    _confirmedJoins.clear();
    _confirmedRemovals.clear();
  }

  /// Whether the relay advertises NIP-MA. A NIP-11 document that can't be
  /// read counts as not.
  Future<bool> _supportsMembershipAuthority() async {
    // Listened to for the read, so the autoDispose provider isn't disposed
    // while its answer is awaited.
    final subscription = _lifecycleRef.listen(
      relayMembershipAuthoritySupportProvider,
      (_, _) {},
    );
    try {
      return await _lifecycleRef.read(
        relayMembershipAuthoritySupportProvider.future,
      );
    } catch (_) {
      return false;
    } finally {
      subscription.close();
    }
  }

  /// The current user's kind:39002 rosters for a list read: for each channel
  /// whose lists name the user, the one that counts ([pickMemberLists]).
  ///
  /// A writer-pool answer also settles each recorded join: one it lacks was
  /// removed since, so it is forgotten rather than hidden. A replica answer
  /// that has every recorded join shows the replicas caught up.
  Future<List<NostrEvent>> _readMemberships(
    _ChannelRefreshFence fence,
    RelaySessionNotifier session,
    String pubkey,
  ) async {
    final scope = _lifecycleRef.read(savedMessageScopeProvider);
    final removedHere = {..._confirmedRemovals};
    _confirmedRemovals.clear();
    final previouslyJoined = <String>{
      if (scope != null && _hasLoaded)
        for (final channel in _listState.value ?? const <Channel>[])
          if (channel.isMember) channel.id,
      if (scope != null)
        for (final entry in _memberSnapshotsByChannelId.entries)
          if (entry.value.any((member) => member.pubkey == pubkey)) entry.key,
    }..removeAll(removedHere);
    Future<List<NostrEvent>> read(bool strong) async {
      final named = await _fenced(
        fence,
        _fetchChannelMemberships(session, pubkey, strong: strong),
      );
      final picked = pickMemberLists(named);
      // The `#p` read returns only lists that name this user. A channel
      // whose list for them carries a `membership_authority` tag is one a
      // newer list may have replaced without them (a new authority's first
      // list, after a handoff or an owner's upgrade), while the older list
      // that still names them is served. Ask for every list of just those
      // channels. Ordinary channels, and relays without NIP-MA, cost nothing.
      final handed = {
        for (final list in picked)
          if (list.getTagValue('membership_authority') != null)
            ?list.getTagValue('d'),
      };
      if (handed.isEmpty || !await _supportsMembershipAuthority()) {
        return picked;
      }
      final all = await _fenced(
        fence,
        _fetchMemberLists(session, handed, strong: strong),
      );
      // Only the channels read again can have a newer list that leaves the
      // user out; every other pick came from the `#p` read and names them.
      // Those lists are scanned for the user without parsing them, pausing
      // like the roster read every [debugRosterSlice] tags, so an authority
      // channel with a large roster doesn't hold the UI isolate.
      var scanned = 0;
      final kept = <NostrEvent>[];
      for (final list in pickMemberLists([...named, ...all])) {
        if (!handed.contains(list.getTagValue('d'))) {
          kept.add(list);
          continue;
        }
        for (final tag in list.tags) {
          if (++scanned % debugRosterSlice == 0) {
            await _fenced(fence, debugRosterPause());
          }
          if (tag.length >= 2 && tag[0] == 'p' && tag[1] == pubkey) {
            kept.add(list);
            break;
          }
        }
      }
      return kept;
    }

    Set<String> ids(List<NostrEvent> rosters) => rosters
        .map((event) => event.getTagValue('d'))
        .whereType<String>()
        .toSet();

    final memberships = await read(false);
    final listed = ids(memberships);
    if (listed.containsAll(_confirmedJoins) &&
        listed.containsAll(previouslyJoined)) {
      _confirmedJoins.clear();
      return memberships;
    }
    // A stale replica can omit a recent join or recovery. Only a writer read
    // can turn the disappearance of a known membership into a disk purge.
    final fromWriter = await read(true);
    final confirmed = ids(fromWriter);
    _confirmedJoins.retainAll(confirmed);
    fence.ensureCurrent();
    if (scope != null &&
        scope == _lifecycleRef.read(savedMessageScopeProvider)) {
      final removed = previouslyJoined.difference(confirmed);
      if (removed.isNotEmpty) {
        final cache = _lifecycleRef.read(savedMessageStoreProvider);
        final purges = [
          for (final channelId in removed)
            cache.removeChannel(scope, channelId),
        ];
        for (final channelId in removed) {
          invalidateSavedMessagePreviews(_lifecycleRef, channelId);
        }
        // Keep the old membership on disk until its cache purge runs.
        await _fenced(fence, Future.wait(purges));
      }
    }
    return fromWriter;
  }
}

/// Every kind:39002 list the relay holds for [channelIds], authorless, with
/// room for [kMemberListReadLimit] lists per channel; at most
/// [_memberListChannelsPerRead] channels to a query.
Future<List<NostrEvent>> _fetchMemberLists(
  RelaySessionNotifier session,
  Set<String> channelIds, {
  required bool strong,
}) async {
  final ids = channelIds.toList();
  final reads = [
    for (var start = 0; start < ids.length; start += _memberListChannelsPerRead)
      session.queryRelay([
        NostrFilter(
          kinds: const [39002],
          tags: {
            '#d': ids.sublist(
              start,
              min(start + _memberListChannelsPerRead, ids.length),
            ),
          },
          limit:
              kMemberListReadLimit *
              min(_memberListChannelsPerRead, ids.length - start),
          extensions: {if (strong) 'consistency': 'strong'},
        ),
      ]),
  ];
  return [for (final events in await Future.wait(reads)) ...events];
}

const _memberListChannelsPerRead = 100;
