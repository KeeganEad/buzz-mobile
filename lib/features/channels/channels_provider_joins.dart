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

  /// Whether the published list left [channelId]'s membership unchecked: it
  /// may be joined, and the list read is retried. Until then, its absence
  /// from the list doesn't mean it is gone.
  bool isMembershipUnchecked(String channelId) =>
      _publishedUnchecked.contains(channelId);

  void _forgetConfirmedMemberships() {
    _publishedUnchecked = const {};
    _confirmedJoins.clear();
    _confirmedRemovals.clear();
    _replacedMemberLists.clear();
  }

  /// Gives each channel whose membership check failed the roster and count
  /// it had, not the possibly older `#p` list it was listed by. With no roster
  /// before (a cold start restores rows, not rosters) it gets none; its count
  /// comes from its previous row either way.
  void _keepUnconfirmedRosters(_Rosters rosters) {
    if (_unconfirmedMemberships.isEmpty) return;
    final previousRows = {
      for (final channel in _listState.value ?? const <Channel>[])
        channel.id: channel,
    };
    for (final channelId in _unconfirmedMemberships) {
      final members = _memberSnapshotsByChannelId[channelId];
      if (members == null) {
        rosters.members.remove(channelId);
      } else {
        rosters.members[channelId] = members;
      }
      final previous = previousRows[channelId];
      if (previous == null) {
        rosters.memberCounts.remove(channelId);
      } else {
        rosters.memberCounts[channelId] = previous.memberCount;
      }
    }
  }

  /// Keeps the row a channel whose membership check failed had, when this
  /// read brought no metadata for it, so it is neither dropped nor forgotten
  /// by the saved list.
  void _keepUnconfirmedRows(List<Channel> channels) {
    final listed = {for (final channel in channels) channel.id};
    for (final channel in _listState.value ?? const <Channel>[]) {
      if (_unconfirmedMemberships.contains(channel.id) &&
          !listed.contains(channel.id)) {
        channels.add(channel);
      }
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
    // The `#p` read returns only lists that name this user, so a newer list
    // that leaves them out can hide behind an older one that doesn't: an
    // owner's upgrade list or a handoff list stays served after the next
    // authority publishes. [checkMembership] decides each channel: joined,
    // removed or unconfirmed. Ordinary channels cost nothing more, and their
    // rosters are never scanned here.
    //
    // A successful check that finds a `#p` list replaced remembers it for
    // this account, relay and channel, so replica reads don't ask again and
    // hold up the others; the writer read asks again before any purge. An
    // unconfirmed channel keeps what this list knew before (listed if it was
    // joined or its join was just confirmed), nothing is purged on its
    // account, and the read is incomplete, so it is retried.
    _uncheckedMemberships.clear();
    Future<List<NostrEvent>> read(bool strong) async {
      _unconfirmedMemberships.clear();
      _uncheckedMemberships.clear();
      final checks = await checkMembership(
        await _fenced(
          fence,
          _fetchChannelMemberships(session, pubkey, strong: strong),
        ),
        pubkey,
        fetchNewest: (ids) =>
            _fetchNewestMemberLists(session, fence, ids, strong: strong),
        budget: TagBudget(
          slice: debugRosterSlice,
          pause: () => _fenced(fence, debugRosterPause()),
        ),
        lost: strong ? const {} : {..._replacedMemberLists.values},
      );
      final memberships = <NostrEvent>[];
      for (final MapEntry(key: channelId, value: check) in checks.entries) {
        switch (check.membership) {
          case Membership.joined:
            _replacedMemberLists.remove(channelId);
            memberships.add(check.winner);
          case Membership.removed:
            _replacedMemberLists[channelId] = check.candidate.id;
          case Membership.unconfirmed:
            _uncheckedMemberships.add(channelId);
            if (previouslyJoined.contains(channelId) ||
                _confirmedJoins.contains(channelId)) {
              // Listed so its metadata is read, but published with the roster
              // and row it had ([_keepUnconfirmedRosters], [_keepUnconfirmedRows]).
              _unconfirmedMemberships.add(channelId);
              memberships.add(check.candidate);
            }
        }
      }
      return memberships;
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

/// Each of [channelIds]' newest kind:39002, whoever signed it, read by `d`
/// ([readNewestMemberLists]).
///
/// Each request checks [fence] before it is sent and its answer after, so a
/// retired refresh sends nothing more.
///
/// A request that fails while the refresh is current (a timeout) leaves its
/// channels as they were instead of failing the refresh.
Future<NewestMemberLists> _fetchNewestMemberLists(
  RelaySessionNotifier session,
  _ChannelRefreshFence fence,
  Set<String> channelIds, {
  required bool strong,
}) => readNewestMemberLists(channelIds, (filters) async {
  fence.ensureCurrent();
  try {
    return await _fenced(fence, session.queryRelay(filters));
  } on StaleChannelRefresh {
    rethrow;
  } catch (error) {
    debugPrint('[ChannelsNotifier] newest member list read failed: $error');
    return null;
  }
}, strong: strong);
