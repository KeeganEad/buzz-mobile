part of 'channels_provider.dart';

extension _HomeRootRecovery on ChannelsNotifier {
  Future<void> _recoverHomeThreadRoots(
    RelaySessionNotifier session,
    Map<String, Channel> channelById,
    String myPk,
    _ChannelRefreshFence fence,
    int subscriptionGeneration,
  ) async {
    if (!_lifecycleRef.mounted ||
        _isCatchUpRetired(fence, subscriptionGeneration)) {
      return;
    }
    if (!fence.forBackgroundRun) {
      _homeRoots.retry.cancelPending();
      // The ordinary list read can finish before this detached lookup.
      // Its retries enter here too.
      _ordinaryListReads++;
    }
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
      unawaited(
        _recoverHomeThreadRoots(
          session,
          channelById,
          myPk,
          fence,
          subscriptionGeneration,
        ),
      );
    }

    try {
      final reads = _lifecycleRef.read(readStateProvider);
      final now = currentUnixSeconds();
      final missingRoots = <String, Map<String, List<NostrEvent>>>{};
      for (final id in channelById.keys) {
        final pending = _homeRoots.pending[id];
        if (pending == null) continue;
        final readAt = reads.effectiveTimestamp(id, now: now) ?? 0;
        pending.removeWhere((_, event) => event.createdAt <= readAt);
        if (pending.isEmpty) {
          _homeRoots.pending.remove(id);
          continue;
        }
        final byRoot = missingRoots[id] = {};
        for (final event in pending.values) {
          byRoot
              .putIfAbsent(event.threadReference.rootId!, () => [])
              .add(event);
        }
      }
      // A relay caps each filter at 1,000. Keep at most one filter per
      // channel in each round so a failed filter never credits its siblings.
      final remaining = {
        for (final entry in missingRoots.entries)
          entry.key: entry.value.keys.toList(),
      };
      while (remaining.isNotEmpty) {
        final batch = <String, Set<String>>{};
        final filters = <NostrFilter>[];
        // The relay limits the entire JSON array to 1 MiB, separately
        // from its per-filter event cap. Include brackets and separators.
        var bytes = 2;
        for (final entry in remaining.entries) {
          final ids = entry.value.take(_unreadCatchUpLimit).toList();
          final filter = NostrFilter(
            kinds: EventKind.channelMessageEventKinds,
            authors: [myPk],
            ids: ids,
            tags: {
              '#h': [entry.key],
            },
            limit: ids.length,
          );
          bytes +=
              utf8.encode(jsonEncode(filter.toJson())).length +
              (filters.isEmpty ? 0 : 1);
          if (bytes >= 1 << 20) break;
          batch[entry.key] = ids.toSet();
          filters.add(filter);
          if (filters.length == kMaxExplicitChannelValues) break;
        }
        if (filters.isEmpty) break;
        final failed = <String>{};
        final roots = await _fetchChannelHistoryBatch(
          session,
          filters,
          operation: 'thread root lookup',
          fence: fence,
          failedChannelIds: failed,
        );
        if (!_lifecycleRef.mounted ||
            _isCatchUpRetired(fence, subscriptionGeneration)) {
          return;
        }
        if (roots == null) {
          // Leave failed replies pending, but let unrelated requests finish.
          for (final id in batch.keys) {
            remaining.remove(id);
          }
          continue;
        }
        for (final entry in batch.entries) {
          final ids = remaining[entry.key]!;
          ids.removeRange(0, entry.value.length);
          if (ids.isEmpty || failed.contains(entry.key)) {
            remaining.remove(entry.key);
          }
        }
        final completed = <NostrEvent>[];
        for (final MapEntry(key: id, value: ids) in batch.entries) {
          if (failed.contains(id)) continue;
          final pending = _homeRoots.pending[id];
          if (pending == null) continue;
          for (final root in ids) {
            _homeRoots.resolved.add((id, root));
            for (final reply in missingRoots[id]![root]!) {
              if (pending.remove(reply.id) != null) completed.add(reply);
            }
          }
          if (pending.isEmpty) _homeRoots.pending.remove(id);
        }
        var recoveredInterest = false;
        for (final root in roots) {
          if (!failed.contains(root.channelId) &&
              root.pubkey.toLowerCase() == myPk.toLowerCase() &&
              batch[root.channelId]?.contains(root.id) == true &&
              _addSelfThreadInterest(root)) {
            recoveredInterest = true;
          }
        }
        if (recoveredInterest) _writeThreadInterestStores(myPk);
        final changed = _recordRecoveredReplies(
          completed,
          channelById,
          myPk,
          fence,
        );
        if (changed &&
            fence.forBackgroundRun &&
            !await _saveGrantSnapshot(fence)) {
          fence.historyComplete = false;
        }
      }
    } catch (error) {
      debugPrint('[ChannelsNotifier] Home thread lookup failed: $error');
    } finally {
      if (!fence.forBackgroundRun) _ordinaryListReads--;
      if (!fence.forBackgroundRun &&
          _lifecycleRef.mounted &&
          !_isCatchUpRetired(fence, subscriptionGeneration)) {
        if (_homeRoots.pending.isEmpty) {
          _homeRoots.retry.cancel();
        } else {
          _homeRoots.retry.schedule(retryRoots);
        }
      }
    }
  }

  void _queueHomeReplies(
    List<NostrEvent> events,
    Map<String, Channel> channelById,
    Map<String, int?> readAtByChannel,
    String myPk,
    Set<String> deleted,
  ) {
    // A new device may receive the reply long after the viewer's original
    // post has fallen outside this unread window. Enrich those replies after
    // ordinary badge updates, independently of catch-up readiness.
    for (final id in channelById.keys) {
      final pending = _homeRoots.pending[id];
      if (pending == null) continue;
      pending.removeWhere(
        (key, _) =>
            deleted.contains(key) ||
            _unscopedUnreadDeletedIds.contains(key) ||
            _unreadDeletedIdsByChannel[id]?.contains(key) == true,
      );
      if (pending.isEmpty) _homeRoots.pending.remove(id);
    }

    // Most of a window is top-level posts, which have no root to recover.
    // The checks below are independent, so they run cheapest first, and the
    // window's IDs are collected only once a reply needs them.
    final me = myPk.toLowerCase();
    late final windowIds = {for (final event in events) event.id};
    late final quiet = _lifecycleRef.read(quietAgentMessagesProvider);
    for (final event in events) {
      final root = event.threadReference.rootId;
      if (root == null ||
          deleted.contains(event.id) ||
          _unscopedUnreadDeletedIds.contains(event.id) ||
          _unreadDeletedIdsByChannel[event.channelId]?.contains(event.id) ==
              true) {
        continue;
      }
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
      _homeRoots.pending.putIfAbsent(channel, () => {})[event.id] = event;
    }
  }

  bool _recordRecoveredReplies(
    List<NostrEvent> candidates,
    Map<String, Channel> channelById,
    String myPk,
    _ChannelRefreshFence fence,
  ) {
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
          _unreadDeletedIdsByChannel[channel.id]?.contains(event.id) == true ||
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
        loadSender: !fence.forBackgroundRun,
      ).recorded) {
        changed[channel.id] = max(changed[channel.id] ?? 0, event.createdAt);
      }
    }
    if (changed.isNotEmpty) _publishUnreadCatchUp(changed);
    return changed.isNotEmpty;
  }
}
