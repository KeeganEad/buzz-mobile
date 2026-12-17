part of 'channels_provider.dart';

extension _HomeRootRecovery on ChannelsNotifier {
  Future<void> _recoverHomeThreadRoots(
    RelaySessionNotifier session,
    List<NostrEvent> events,
    Map<String, Channel> channelById,
    Map<String, int?> readAtByChannel,
    String myPk,
    _ChannelRefreshFence fence,
    int subscriptionGeneration,
  ) async {
    if (!_lifecycleRef.mounted ||
        _isCatchUpRetired(fence, subscriptionGeneration)) {
      return;
    }
    if (!fence.forBackgroundRun) _homeRoots.retry.cancelPending();
    void retryRoots() {
      if (!_lifecycleRef.mounted ||
          _isCatchUpRetired(fence, subscriptionGeneration)) {
        return;
      }
      if (!_lifecycleRef.read(appForegroundProvider) ||
          _lifecycleRef.read(relaySessionProvider).status !=
              SessionStatus.connected) {
        return;
      }
      final reads = _lifecycleRef.read(readStateProvider);
      unawaited(
        _recoverHomeThreadRoots(
          session,
          const [],
          channelById,
          {
            for (final id in channelById.keys)
              id: reads.effectiveTimestamp(id, now: currentUnixSeconds()),
          },
          myPk,
          fence,
          subscriptionGeneration,
        ),
      );
    }

    try {
      // A new device may receive the reply long after the viewer's original
      // post has fallen outside this unread window. Enrich those replies after
      // ordinary badge updates, independently of catch-up readiness.
      _homeRoots.pending.removeWhere(
        (_, event) =>
            !channelById.containsKey(event.channelId) ||
            event.createdAt <= (readAtByChannel[event.channelId] ?? 0),
      );
      final missingRoots = <String, Set<String>>{};
      // Most of a window is top-level posts, which have no root to recover.
      // The checks below are independent, so they run cheapest first, and the
      // window's IDs are collected only once a reply needs them.
      final me = myPk.toLowerCase();
      late final windowIds = {for (final event in events) event.id};
      late final quiet = _lifecycleRef.read(quietAgentMessagesProvider);
      for (final event in events) {
        final root = event.threadReference.rootId;
        if (root == null) continue;
        final channel = event.channelId;
        if (channel == null ||
            !channelById.containsKey(channel) ||
            event.createdAt <= (readAtByChannel[channel] ?? 0) ||
            !EventKind.channelMessageEventKinds.contains(event.kind) ||
            _authoredRootIds.contains(root) ||
            _participatedRootIds.contains(root) ||
            event.pubkey.toLowerCase() == me ||
            _isQuiet(event, channelById[channel], quiet) ||
            _homeRoots.resolved.contains((channel, root)) ||
            windowIds.contains(root)) {
          continue;
        }
        _homeRoots.pending[event.id] = event;
      }
      // A foreground catch-up will resolve these even if the reply is
      // already behind its cursor. Do not start detached grant requests.
      if (fence.forBackgroundRun) return;
      final candidates = _homeRoots.pending.values.toList();
      for (final event in candidates) {
        missingRoots
            .putIfAbsent(event.channelId!, () => {})
            .add(event.threadReference.rootId!);
      }
      var recoveredInterest = false;
      if (missingRoots.isNotEmpty) {
        final failed = <String>{};
        final roots = await _fetchChannelHistoryBatch(
          session,
          [
            for (final entry in missingRoots.entries)
              NostrFilter(
                kinds: EventKind.channelMessageEventKinds,
                authors: [myPk],
                ids: entry.value.toList(),
                tags: {
                  '#h': [entry.key],
                },
                limit: entry.value.length,
              ),
          ],
          operation: 'thread root lookup',
          fence: fence,
          failedChannelIds: failed,
        );
        if (!_lifecycleRef.mounted ||
            _isCatchUpRetired(fence, subscriptionGeneration)) {
          return;
        }

        if (roots == null) {
          _homeRoots.retry.schedule(retryRoots);
          return;
        }
        for (final event in candidates) {
          if (failed.contains(event.channelId)) continue;
          _homeRoots.resolved.add((
            event.channelId!,
            event.threadReference.rootId!,
          ));
          _homeRoots.pending.remove(event.id);
        }
        for (final root in roots) {
          if (root.pubkey.toLowerCase() == myPk.toLowerCase() &&
              missingRoots[root.channelId]?.contains(root.id) == true &&
              _addSelfThreadInterest(root)) {
            recoveredInterest = true;
          }
        }
      }

      if (_homeRoots.pending.isEmpty) {
        _homeRoots.retry.cancel();
      } else {
        _homeRoots.retry.schedule(retryRoots);
      }
      if (recoveredInterest) _writeThreadInterestStores(myPk);
      // An extension may have named a conversation, or an agent may have
      // become known, during the root lookup. The replies still pending then
      // weren't held, so nothing pruned them: classify them afresh.
      final recordQuiet = _lifecycleRef.read(quietAgentMessagesProvider);
      final changed = <String, int>{};
      // This pass is synchronous, so every reply is judged by the same read
      // state, follow choices and mutes. Each is read at most once, and only
      // if a reply gets that far: a provider read per reply blocks frames on
      // a large window.
      late final reads = _lifecycleRef.read(readStateProvider);
      late final follows = _lifecycleRef.read(threadFollowsProvider);
      late final mutedChannelIds = _mutedChannelIds();
      for (final event in candidates) {
        final channel = channelById[event.channelId];
        final root = event.threadReference.rootId;
        if (channel == null ||
            missingRoots[channel.id]?.contains(root) != true ||
            !_authoredRootIds.contains(root) ||
            event.pubkey == myPk ||
            _isQuiet(event, channel, recordQuiet) ||
            event.createdAt <=
                (reads.effectiveTimestamp(
                      channel.id,
                      now: currentUnixSeconds(),
                    ) ??
                    0) ||
            _unscopedUnreadDeletedIds.contains(event.id) ||
            _unreadDeletedIdsByChannel[channel.id]?.contains(event.id) ==
                true ||
            !shouldNotifyForEvent(
              event,
              myPk,
              participatedRootIds: _participatedRootIds,
              followedRootIds: follows.followedRootIds,
              authoredRootIds: _authoredRootIds,
              mutedRootIds: _unfollowedRootIdsIn(
                channel.isDm,
                mutedChannelIds.contains(channel.id),
                follows.unfollowedRootIds,
              ),
              mutedChannelIds: mutedChannelIds,
              channelId: channel.id,
            )) {
          continue;
        }
        // Broadcast replies can already be recorded as ordinary unread.
        _observedUnreadEventsByChannel[channel.id]?.remove(event.id);
        if (_recordUnreadEvent(
          channel,
          event,
          myPk,
          quiet: recordQuiet,
        ).recorded) {
          changed[channel.id] = max(changed[channel.id] ?? 0, event.createdAt);
        }
      }
      if (changed.isNotEmpty) _publishUnreadCatchUp(changed);
    } catch (error) {
      if (_lifecycleRef.mounted &&
          !_isCatchUpRetired(fence, subscriptionGeneration)) {
        _homeRoots.retry.schedule(retryRoots);
      }
      debugPrint('[ChannelsNotifier] Home thread lookup failed: $error');
    }
  }
}
