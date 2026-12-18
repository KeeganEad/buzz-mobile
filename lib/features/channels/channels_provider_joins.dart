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
    _replacedMemberLists.clear();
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
    // authority publishes. [confirmMemberLists] checks just those channels'
    // newest list by `d`; ordinary channels cost nothing more, and their
    // rosters are never scanned here.
    //
    // A replica read skips a `#p` list the writer already found replaced for
    // this account, relay and channel, so it doesn't hold up the others; the
    // writer read checks every one again before anything is purged.
    Future<List<NostrEvent>> read(bool strong) async => confirmMemberLists(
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
      knownReplaced: {..._replacedMemberLists.values},
      recheckKnown: strong,
      // Only the writer's answer changes the memo, both ways: a replica's
      // newer list could be one the writer doesn't have yet, and a lagging
      // replica's older list mustn't undo a removal the writer confirmed.
      onReplaced: strong
          ? (channelId, listId) => _replacedMemberLists[channelId] = listId
          : null,
      onKept: strong ? _replacedMemberLists.remove : null,
    );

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
