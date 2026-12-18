part of 'channels_provider.dart';

const _backgroundChannelsPerRequest = 16;

// Channels per gap-head deletion filter: half the relay's per-request `#h`
// cap, so two such filters fit in one request.
const _headDeletionChannels = kMaxExplicitChannelValues ~/ 2;

final unreadHistoryIncompleteProvider = Provider<bool>(
  (ref) => ref.watch(_historyStatusProvider),
);

final _historyStatusProvider = NotifierProvider<_HistoryStatus, bool>(
  _HistoryStatus.new,
);

class _HistoryStatus extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(myPubkeyProvider);
    ref.watch(relayConfigProvider);
    return false;
  }

  void setIncomplete(bool value) => state = value;
}

typedef _UnreadWindow = ({
  int generation,
  int sentAt,
  int baseline,
  bool muted,
});

/// A later read can extend the saved page when it starts no later than
/// `joinThrough`. It must cover clock skew and any skipped post whose gap
/// hasn't been recorded on disk.
typedef _CatchUpCoverage = ({int from, int joinThrough});

// Overlapping reads can share the same timestamp. Order their confirmations
// by issue sequence, independently of when the store completes each one.
class _PageRead {
  _PageRead(this.coverage);
  _CatchUpCoverage? coverage;
  int issued = 0;
  int confirmed = 0;
}

final _catchUpCoverageProvider = Provider<Map<String, _PageRead>>((ref) {
  ref.watch(myPubkeyProvider);
  ref.watch(relayConfigProvider);
  ref.watch(savedMessageScopeProvider);
  return {};
});

class _HomeThreadRoots {
  final resolved = <(String, String)>{};
  // Channel -> reply id -> reply. Unread admission may still depend on
  // who wrote the original post, so the badge alone cannot reconstruct it.
  final pending = <String, Map<String, NostrEvent>>{};
  final retry = _Backoff();
  void clear() {
    resolved.clear();
    pending.clear();
    retry.cancel();
  }
}

extension _UnreadCatchUp on ChannelsNotifier {
  /// A muted channel doesn't count another author's live post, so no window
  /// covers it: drop the current one, and fail any catch-up already out. A
  /// post already counted, addressed or replayed, is covered either way.
  void _noteMutedSkip(
    NostrEvent event,
    String id,
    String? myPk,
    Set<String> mutedChannelIds,
  ) {
    if (!mutedChannelIds.contains(id) ||
        !EventKind.channelMessageEventKinds.contains(event.kind) ||
        event.pubkey.toLowerCase() == myPk?.toLowerCase() ||
        _observedUnreadEventsByChannel[id]?.containsKey(event.id) == true) {
      return;
    }
    _completeWindows.remove(id);
    _mutedSkips.update(id, (count) => count + 1, ifAbsent: () => 1);
  }

  /// The window covers the mute state and read time it was requested with.
  /// An unmute or an earlier read time since then can expose older posts the
  /// window never fetched.
  bool _windowStillCovers(String id) {
    final window = _completeWindows[id];
    if (window == null ||
        _settledUnreadGeneration != _subscriptionVersion ||
        window.generation != _subscriptionVersion ||
        window.muted != _mutedChannelIds().contains(id)) {
      return false;
    }
    final readAt = _lifecycleRef
        .read(readStateProvider)
        .effectiveTimestamp(id, now: currentUnixSeconds());
    return window.baseline <= (readAt ?? -1) + 1;
  }

  /// Writes what this catch-up read into the saved channel pages it extends,
  /// so a channel opened after a reconnect shows its newest messages before
  /// its relay history loads.
  ///
  /// A channel's read counts only when it is whole: its filters did not fail
  /// and neither hit [_unreadCatchUpLimit]. It starts a run of such reads, or
  /// continues the previous run when it began early enough to cover whatever
  /// the relay stored since that read was sent. A read with new messages
  /// continues the run only once its page holds them. The store then merges
  /// a read into the page of its channel only if the run reaches back to the
  /// page's newest message; with a gap the page stays as saved. [deletedIds]
  /// never reach a page, which already drops the targets of deletions it
  /// observes.
  Future<void> _extendSavedPages(
    List<NostrEvent> events,
    Map<String, Channel> channelById,
    Map<String, int> sinceByChannel,
    Set<String> failedChannelIds,
    int sentAt,
    SavedMessageScope? scopeAtStart,
    Set<String> deletedIds,
    _ChannelRefreshFence fence, {
    required void Function(String, PageMerge) onPage,
  }) async {
    // The identity the response belongs to, not whichever is active now.
    final scope = _lifecycleRef.read(savedMessageScopeProvider);
    if (scope == null || scope != scopeAtStart) {
      for (final id in channelById.keys) {
        onPage(id, PageMerge.ineligible);
      }
      return;
    }
    final coverage = _lifecycleRef.read(_catchUpCoverageProvider);

    final messages = <String, List<NostrEvent>>{};
    final deletionCounts = <String, int>{};
    for (final event in events) {
      final channelId = event.channelId;
      if (channelId == null || !channelById.containsKey(channelId)) continue;
      if (EventKind.channelMessageEventKinds.contains(event.kind)) {
        messages.putIfAbsent(channelId, () => []).add(event);
      } else if (event.kind == EventKind.deletion ||
          event.kind == EventKind.nip29DeleteEvent) {
        deletionCounts.update(channelId, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final windows = <String, SavedCatchUpWindow>{};
    final pending = <String, (_PageRead, int)>{};
    final overlap = sentAt - relayCrossDeviceSkewSeconds;
    for (final channelId in channelById.keys) {
      final window = messages[channelId] ?? const <NostrEvent>[];
      // A skipped or failed read did not move the cursor.
      if (failedChannelIds.contains(channelId)) continue;
      final previous = coverage[channelId]?.coverage;
      if (window.length >= _unreadCatchUpLimit ||
          (deletionCounts[channelId] ?? 0) >= _unreadCatchUpLimit) {
        coverage.remove(channelId);
        onPage(channelId, PageMerge.ineligible);
        continue;
      }
      final since = sinceByChannel[channelId]!;
      final from = previous != null && since <= previous.joinThrough
          ? min(previous.from, since)
          : since;
      final fresh = [
        for (final event in window)
          if (!deletedIds.contains(event.id) &&
              !_unscopedUnreadDeletedIds.contains(event.id) &&
              _unreadDeletedIdsByChannel[channelId]?.contains(event.id) != true)
            event,
      ];
      if (fresh.isEmpty) {
        coverage[channelId] = _PageRead((from: from, joinThrough: overlap));
        onPage(channelId, PageMerge.ineligible);
      } else {
        // Confirm only as far as the page accounts for every post. A skipped
        // edit that has no gap on disk must fall within the next read.
        // Ordinary reads advance immediately. Break their chain until the
        // page is confirmed, so a concurrent read cannot bridge a gap.
        final read = coverage.putIfAbsent(channelId, () => _PageRead(null));
        if (!fence.forBackgroundRun) read.coverage = null;
        windows[channelId] = (coveredFrom: from, events: fresh);
        pending[channelId] = (read, ++read.issued);
      }
    }
    if (windows.isEmpty) return;
    // A detached ordinary check still owns the cursor used by a grant.
    // Count it without making the foreground wait for disk.
    if (!fence.forBackgroundRun) _ordinaryListReads++;
    try {
      await _lifecycleRef
          .read(savedMessageStoreProvider)
          .mergeCatchUp(
            scope,
            windows,
            active: fence.forBackgroundRun ? () => fence.isCurrent : null,
            onPage: (id, result, firstSkipped) {
              final (read, sequence) = pending[id]!;
              if (!_lifecycleRef.mounted ||
                  !identical(coverage[id], read) ||
                  (fence.forBackgroundRun && !fence.isCurrent)) {
                return;
              }
              if ((result == PageMerge.saved || firstSkipped != null) &&
                  sequence > read.confirmed) {
                read.confirmed = sequence;
                read.coverage = (
                  from: windows[id]!.coveredFrom,
                  joinThrough: firstSkipped == null
                      ? overlap
                      : min(overlap, firstSkipped),
                );
              } else if (fence.forBackgroundRun &&
                  result == PageMerge.ineligible) {
                coverage.remove(id);
              }
              onPage(id, result);
            },
          );
    } finally {
      if (!fence.forBackgroundRun) _ordinaryListReads--;
    }
  }

  void _notifyUnreadReadinessChanged() {
    final previous = _unreadReadinessChanged;
    _unreadReadinessChanged = Completer<void>();
    previous.complete();
  }

  /// Backfills unread badges for the channels this refresh just installed.
  ///
  /// Runs detached from the refresh that starts it, so the lifecycle token
  /// captured below is what keeps a response that outlived its refresh from
  /// writing unread state into whatever the user is looking at now. Every
  /// refresh path starts a catch-up, including the initial load, the ordinary
  /// membership refresh a join performs and the reconnect backstop, so the
  /// token is unconditional rather than tied to discovery. A retired refresh
  /// returns instead of throwing: nothing awaits this future, so a thrown
  /// [StaleChannelRefresh] would only surface as an unhandled error.
  ///
  /// The request fence and subscription generation are passed from the refresh
  /// that installed [channels], preserving request ownership after detachment.
  Future<void> _catchUpUnreadEvents(
    List<Channel> channels,
    _ChannelRefreshFence fence,
    int subscriptionGeneration,
  ) async {
    if (!_lifecycleRef.mounted) return;
    final active = [
      for (final channel in channels)
        if (channel.isMember && !channel.isArchived) channel,
    ];
    final ids = {for (final channel in active) channel.id};
    _completeWindows.removeWhere((id, _) => !ids.contains(id));
    _mutedSkips.removeWhere((id, _) => !ids.contains(id));
    _unreadOverflows.removeWhere((id, _) => !ids.contains(id));
    _homeRoots.pending.removeWhere((id, _) => !ids.contains(id));
    _lifecycleRef
        .read(_catchUpCoverageProvider)
        .removeWhere((id, _) => !ids.contains(id));
    if (!fence.forBackgroundRun) {
      _settledUnreadGeneration = null;
      return _catchUpWindow(active, fence, subscriptionGeneration);
    }

    // Each channel has a message and a deletion filter. Apply a completed
    // request without waiting for any other request in its wave.
    const size = _backgroundChannelsPerRequest;
    const wave = size * _historyRequestConcurrency;
    fence.historyComplete = true;
    for (var start = 0; start < active.length; start += wave) {
      fence.ensureCurrent();
      final end = min(start + wave, active.length);
      await Future.wait([
        for (var i = start; i < end; i += size)
          _catchUpWindow(
            active.sublist(i, min(i + size, end)),
            fence,
            subscriptionGeneration,
          ),
      ]);
      if (fence.historyFailed) break;
    }
  }

  Future<void> _catchUpWindow(
    List<Channel> activeChannels,
    _ChannelRefreshFence fence,
    int subscriptionGeneration,
  ) async {
    var incomplete = false;
    final channelById = {
      for (final channel in activeChannels) channel.id: channel,
    };
    final catchUpChannelIds = channelById.keys.toSet();
    try {
      final myPk = _lifecycleRef.read(myPubkeyProvider);
      if (myPk == null) {
        incomplete = true;
        return;
      }

      final session = _lifecycleRef.read(relaySessionProvider.notifier);
      final mutedChannelIds = _mutedChannelIds();
      final mutedSkipsAtStart = {
        for (final id in channelById.keys) id: _mutedSkips[id],
      };
      final overflowsAtStart = {
        for (final id in channelById.keys) id: _unreadOverflows[id],
      };
      final readState = _lifecycleRef.read(readStateProvider);
      final requestedAt =
          _lifecycleRef
              .read(channelDirectoryClockProvider)()
              .millisecondsSinceEpoch ~/
          1000;
      final savedScopeAtStart = _lifecycleRef.read(savedMessageScopeProvider);
      // Floored at the cutoff for now, not the published floor, so the
      // catch-up never asks for posts past the retention horizon.
      final readAtByChannel = {
        for (final channel in activeChannels)
          channel.id: readState.effectiveTimestamp(
            channel.id,
            now: requestedAt,
          ),
      };
      final cursorsAtStart = {
        for (final channel in activeChannels)
          channel.id: _unreadCaughtUpByChannel[channel.id],
      };
      final sinceByChannel = {
        for (final channel in activeChannels)
          channel.id: _unreadCatchUpSince(
            channel.id,
            readAtByChannel[channel.id],
            muted: mutedChannelIds.contains(channel.id),
          ),
      };
      // Reserve a full response before reading. A window can take the
      // channel from 999 pending replies to 1,999, then only roots are read.
      final failedChannelIds = <String>{};
      for (final id in channelById.keys) {
        final pending = _homeRoots.pending[id];
        if (pending == null) continue;
        final readAt = readAtByChannel[id] ?? 0;
        pending.removeWhere((_, event) => event.createdAt <= readAt);
        if (pending.isEmpty) _homeRoots.pending.remove(id);
        if (fence.forBackgroundRun && pending.length >= _unreadCatchUpLimit) {
          failedChannelIds.add(id);
        }
      }
      final filters = [
        for (final channel in activeChannels)
          if (!failedChannelIds.contains(channel.id))
            for (final (kinds, since) in [
              (EventKind.channelMessageEventKinds, sinceByChannel[channel.id]!),
              (
                [EventKind.deletion, EventKind.nip29DeleteEvent],
                _deletionsSince(channel.id, sinceByChannel[channel.id]!),
              ),
            ])
              NostrFilter(
                kinds: kinds,
                tags: {
                  '#h': [channel.id],
                },
                since: since,
                limit: _unreadCatchUpLimit,
              ),
      ];
      // A gap only matters to the Active filter, and only when a post in it
      // could be newer than the activity already known. A channel no Active
      // section shows keeps its gap for a later catch-up, and reads as
      // unknown meanwhile.
      final gapFilters = <String, NostrFilter>{};
      final deferredGaps = <String>{};
      for (final channel in activeChannels) {
        final gap = _activityGap(channel.id, sinceByChannel[channel.id]!);
        if (gap == null) continue;
        if ((_activity.latestAt(channel.id) ?? -1) >= gap.until) continue;
        if (!_activity.isWatched(channel.id)) {
          deferredGaps.add(channel.id);
          continue;
        }
        gapFilters[channel.id] = NostrFilter(
          kinds: EventKind.channelMessageEventKinds,
          tags: {
            '#h': [channel.id],
          },
          since: gap.since,
          until: gap.until,
          limit: 1,
        );
      }

      // A channel with a gap to read is unknown until that read answers, so a
      // newer refresh that retires this catch-up leaves the row visible.
      final unknownGaps = {...deferredGaps, ...gapFilters.keys};
      if (_activity.noteCatchUp(unknownGaps, unknownGaps)) {
        _publishUnreadCatchUp(const {});
      }
      final events = await _fetchChannelHistoryBatch(
        session,
        filters,
        operation: 'unread catch-up',
        fence: fence,
        failedChannelIds: failedChannelIds,
      );
      // The relay round-trip above is the window Jed's probes park in: a newer
      // refresh, a community switch or an identity switch here means every
      // write below belongs to a channel list the user has left.
      if (!_lifecycleRef.mounted ||
          _isCatchUpRetired(fence, subscriptionGeneration)) {
        return;
      }
      // Unavailable: keep the unread state already observed, but not the
      // activity, which may have missed a post.
      if (events == null) {
        fence.historyFailed = true;
        incomplete = true;
        if (_activity.noteCatchUp(catchUpChannelIds, catchUpChannelIds)) {
          _publishUnreadCatchUp(const {});
        }
        return;
      }

      void advanceHistory([String? id]) {
        _recordUnreadCaughtUp(
          id == null ? readAtByChannel : {id: readAtByChannel[id]},
          requestedAt,
          failedChannelIds,
          cursorsAtStart: cursorsAtStart,
          mutedChannelIds: mutedChannelIds,
        );
      }

      if (!fence.forBackgroundRun) advanceHistory();
      incomplete = failedChannelIds.isNotEmpty;

      // Keep this response's deletion evidence independently of the bounded
      // cross-request tombstones: a large batch can evict its own early IDs.
      final batchDeletedIds = <String>{};
      var appliedDeletion = false;
      final activityCandidates = <NostrEvent>[];
      // Deletions from before a channel's own window come only from
      // [_deletionsSince], which asks for them to see whether the Active head
      // went. They are not new to the unread state, so they only reach it.
      final headDeletedIds = <String>{};
      // Home's snapshot retires these once per response, not per deletion.
      final homeTargets = <String>{};
      for (final event in events) {
        final channelId = event.channelId;
        if (channelId != null &&
            event.createdAt < (sinceByChannel[channelId] ?? 0) &&
            (event.kind == EventKind.deletion ||
                event.kind == EventKind.nip29DeleteEvent)) {
          headDeletedIds.addAll(_deletionTargets(event));
          continue;
        }
        if (channelById.containsKey(channelId) ||
            (channelId == null && event.kind == EventKind.deletion)) {
          if (_applyUnreadDeletion(event)) {
            appliedDeletion = true;
            homeTargets.addAll(_deletionTargets(event));
            batchDeletedIds.addAll(
              event.tags
                  .where((tag) => tag.length >= 2 && tag[0] == 'e')
                  .map((tag) => tag[1]),
            );
          }
        }
      }
      pruneHomeFeedTargets(_lifecycleRef, {...headDeletedIds, ...homeTargets});

      // After the deletions above, which retire the saved pages they change.
      // Page writes are ordered. Each channel can advance once both its
      // own page and the shared activity snapshot have settled.
      final ready = <String>[];
      var listReady = false;
      void pageFinished(String id, PageMerge result) {
        if (!fence.forBackgroundRun) return;
        if (result == PageMerge.retry) {
          incomplete = true;
        } else if (listReady) {
          advanceHistory(id);
        } else {
          ready.add(id);
        }
      }

      final pages = _extendSavedPages(
        events,
        channelById,
        sinceByChannel,
        failedChannelIds,
        requestedAt,
        savedScopeAtStart,
        {...batchDeletedIds, ...headDeletedIds},
        fence,
        onPage: pageFinished,
      );

      final me = myPk.toLowerCase();
      var threadInterestChanged = false;
      for (final event in events) {
        if (batchDeletedIds.contains(event.id)) continue;
        if (EventKind.channelMessageEventKinds.contains(event.kind) &&
            event.pubkey.toLowerCase() == me &&
            _addSelfThreadInterest(event)) {
          threadInterestChanged = true;
        }
      }
      if (threadInterestChanged) _writeThreadInterestStores(myPk);

      // This history pass is synchronous. All events share the same follow
      // choices; resolving the providers per event blocks frames on large reads.
      final follows = _lifecycleRef.read(threadFollowsProvider);
      final followNotifier = _lifecycleRef.read(threadFollowsProvider.notifier);
      final quiet = _lifecycleRef.read(quietAgentMessagesProvider);
      final recordedAtByChannel = <String, int>{};
      final windowSizeByChannel = <String, int>{};
      final oldestQuietByChannel = <String, NostrEvent>{};
      for (final event in events) {
        if (!EventKind.channelMessageEventKinds.contains(event.kind)) continue;
        final channelId = event.channelId;
        if (channelId == null) continue;
        final channel = channelById[channelId];
        if (channel == null) continue;
        final readAt = readAtByChannel[channelId];
        // Read posts say nothing about whether the window hides an older
        // unread one.
        if (readAt == null || event.createdAt > readAt) {
          windowSizeByChannel.update(
            channelId,
            (n) => n + 1,
            ifAbsent: () => 1,
          );
        }
        if (batchDeletedIds.contains(event.id) ||
            _unscopedUnreadDeletedIds.contains(event.id) ||
            _unreadDeletedIdsByChannel[channelId]?.contains(event.id) == true) {
          continue;
        }
        activityCandidates.add(event);
        if (event.threadReference.rootId case final rootId?) {
          followNotifier.noteThreadChannel(rootId, channelId);
        }
        if (event.pubkey.toLowerCase() == me) continue;
        if (readAt != null && event.createdAt <= readAt) continue;
        if (!shouldNotifyForEvent(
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
        if (_isQuiet(event, channel, quiet)) {
          final oldest = oldestQuietByChannel[channelId];
          if (oldest == null || event.createdAt < oldest.createdAt) {
            oldestQuietByChannel[channelId] = event;
          }
          continue;
        }
        if (!_recordUnreadEvent(
          channel,
          event,
          myPk,
          quiet: quiet,
          loadSender: !fence.forBackgroundRun,
        ).recorded) {
          continue;
        }
        recordedAtByChannel[channelId] = max(
          recordedAtByChannel[channelId] ?? 0,
          event.createdAt,
        );
      }
      for (final id in channelById.keys) {
        final baseline = (readAtByChannel[id] ?? -1) + 1;
        final previous = _completeWindows[id];
        final muted = mutedChannelIds.contains(id);
        final extendsPrevious =
            previous != null &&
            previous.sentAt == cursorsAtStart[id]?.sentAt &&
            previous.baseline <= baseline &&
            previous.muted == muted;
        // A held window that filled while the read ran may have pushed out
        // a message the read never returned, even if quiet senders have
        // since shrunk it again.
        final overflowed = _unreadOverflows[id] != overflowsAtStart[id];
        final complete =
            !failedChannelIds.contains(id) &&
            _mutedSkips[id] == mutedSkipsAtStart[id] &&
            !overflowed &&
            (windowSizeByChannel[id] ?? 0) < _unreadCatchUpLimit &&
            (_observedUnreadEventsByChannel[id]?.length ?? 0) <
                _unreadCatchUpLimit &&
            (sinceByChannel[id]! <= baseline || extendsPrevious);
        // A whole read says whether the window filled; an incremental one
        // leaves what the last whole read found. Live posts merged in while
        // the read ran can fill it too, so a short read clears the mark only
        // when the merged window is short as well and never filled meanwhile.
        final windowFull =
            (windowSizeByChannel[id] ?? 0) >= _unreadCatchUpLimit || overflowed;
        if (!failedChannelIds.contains(id)) {
          if (windowFull) {
            _fullUnreadWindows.add(id);
          } else if (sinceByChannel[id]! <= baseline &&
              (_observedUnreadEventsByChannel[id]?.length ?? 0) <
                  _unreadCatchUpLimit) {
            _fullUnreadWindows.remove(id);
          }
        }
        if (complete) {
          _completeWindows[id] = (
            generation: subscriptionGeneration,
            sentAt: requestedAt,
            baseline: baseline,
            muted: muted,
          );
        } else {
          _completeWindows.remove(id);
        }
      }
      // A full window of quiet agent messages can hide an older unread event,
      // and every refresh asks for the same window. Count its oldest quiet
      // message instead, so the channel stays unread until it is opened.
      for (final MapEntry(key: channelId, value: quiet)
          in oldestQuietByChannel.entries) {
        if (recordedAtByChannel.containsKey(channelId)) continue;
        if ((windowSizeByChannel[channelId] ?? 0) < _unreadCatchUpLimit) {
          continue;
        }
        if (_recordUnreadEvent(
          channelById[channelId]!,
          quiet,
          myPk,
          countQuiet: true,
        ).recorded) {
          recordedAtByChannel[channelId] = quiet.createdAt;
        }
      }
      // Republish only when this catch-up actually changed unread state. A
      // batch that recorded nothing has nothing to show, and a failed or
      // superseded batch must not repaint another refresh's list: the retired
      // check above already returned in that case, and no await separates it
      // from here, so a second check would be dead code.
      // Recorded events also advance `lastMessageAt`, as live events do: a
      // deadline-unavailable latest-message batch leaves it unset.
      // So does a channel whose activity became unknown. Newer activity and
      // channels that became known republish once their signatures are
      // checked.
      gapFilters.removeWhere((id, _) => failedChannelIds.contains(id));
      deferredGaps.removeAll(failedChannelIds);
      final coverageChanged = _activity.forgetHeads({
        ...batchDeletedIds,
        ...headDeletedIds,
      });
      if (recordedAtByChannel.isNotEmpty ||
          appliedDeletion ||
          coverageChanged) {
        _publishUnreadCatchUp(recordedAtByChannel);
      }
      _queueHomeReplies(
        events,
        channelById,
        readAtByChannel,
        myPk,
        batchDeletedIds,
      );
      final roots = _recoverHomeThreadRoots(
        session,
        channelById,
        myPk,
        fence,
        subscriptionGeneration,
      );
      // Activity waits on signature checks, so it lands after the unread
      // state rather than holding it back.
      final activity = _noteCatchUpActivity(
        session,
        activityCandidates,
        catchUpChannelIds
            .difference(gapFilters.keys.toSet())
            .difference(deferredGaps),
        gapFilters,
        failedChannelIds,
        requestedAt,
        batchDeletedIds,
        fence,
        subscriptionGeneration,
      );
      if (fence.forBackgroundRun) {
        Future<void> saveList() async {
          await activity;
          fence.ensureCurrent();
          final saved = await _saveGrantSnapshot(fence);
          fence.ensureCurrent();
          if (!saved) {
            incomplete = true;
            return;
          }
          listReady = true;
          for (final id in ready) {
            advanceHistory(id);
          }
        }

        await Future.wait([pages, saveList(), roots]);
        fence.ensureCurrent();
        incomplete |= channelById.keys.any(_homeRoots.pending.containsKey);
      } else {
        unawaited(roots);
        unawaited(pages);
        unawaited(activity);
      }
    } catch (error) {
      incomplete = true;
      if (!_lifecycleRef.mounted) return;
      debugPrint('[ChannelsNotifier] unread catch-up failed: $error');
      if (!_isCatchUpRetired(fence, subscriptionGeneration) &&
          _activity.noteCatchUp(catchUpChannelIds, catchUpChannelIds)) {
        _publishUnreadCatchUp(const {});
      }
    } finally {
      // Optional history can terminate without data. Release this destination
      // with its retained unread state, but never settle a retired request.
      if (fence.forBackgroundRun) {
        // A grant reports its own result. Only a live read settles the
        // foreground destination and controls its retry backoff.
        if (!fence.isCurrent || incomplete) fence.historyComplete = false;
      } else if (_lifecycleRef.mounted &&
          !_isCatchUpRetired(fence, subscriptionGeneration)) {
        _lifecycleRef
            .read(_historyStatusProvider.notifier)
            .setIncomplete(incomplete);
        _settledUnreadGeneration = subscriptionGeneration;
        _notifyUnreadReadinessChanged();
        if (incomplete) {
          _unreadCatchUpRetry.schedule(_retryUnreadCatchUp);
        } else {
          _unreadCatchUpRetry.cancel();
        }
      }
    }
  }

  /// Records the activity an unread catch-up found once its signatures are
  /// checked, and marks [covered] channels known, except [failedIds] and those
  /// whose verified head was deleted meanwhile. Then reads the [gaps] that a
  /// newer verified post has not made moot.
  Future<void> _noteCatchUpActivity(
    RelaySessionNotifier session,
    List<NostrEvent> candidates,
    Set<String> covered,
    Map<String, NostrFilter> gaps,
    Set<String> failedIds,
    int sentAt,
    Set<String> deletedIds,
    _ChannelRefreshFence fence,
    int subscriptionGeneration,
  ) async {
    ({Set<String> authentic, Set<String> rejected})? checked;
    try {
      checked = await _authenticActivityHeads(candidates, deletedIds);
    } catch (error) {
      debugPrint('[ChannelsNotifier] activity verification failed: $error');
    }
    if (!_lifecycleRef.mounted ||
        _isCatchUpRetired(fence, subscriptionGeneration)) {
      return;
    }
    void readGaps(Map<String, NostrFilter> gaps) {
      // Gaps were marked unknown before catch-up. The foreground will
      // fill any still unresolved after verifying the heads in this batch.
      if (gaps.isEmpty || fence.forBackgroundRun) return;
      unawaited(
        _catchUpActivityGaps(
          session,
          gaps,
          sentAt,
          deletedIds,
          fence,
          subscriptionGeneration,
        ),
      );
    }

    if (checked == null) {
      if (_activity.noteCatchUp(covered, covered)) _publishUnreadCatchUp({});
      readGaps(gaps);
      return;
    }
    final authenticIds = checked.authentic;
    var changed = false;
    for (final event in candidates) {
      // Only a verified post can change a channel's activity, and only each
      // channel's newest was verified: one among up to a thousand candidates.
      if (!authenticIds.contains(event.id)) continue;
      final channelId = event.channelId!;
      if (_unscopedUnreadDeletedIds.contains(event.id) ||
          _unreadDeletedIdsByChannel[channelId]?.contains(event.id) == true) {
        continue;
      }
      changed |= _activity.note(
        channelId,
        event,
        (event) => authenticIds.contains(event.id),
      );
    }
    final stale = {
      ...checked.rejected,
      ..._deletedHeadChannels(candidates, authenticIds, deletedIds),
    };
    // A verified post at or after a gap's end makes the gap moot.
    final moot = {
      for (final MapEntry(key: channelId, value: gap) in gaps.entries)
        if (!stale.contains(channelId) &&
            (_activity.latestAt(channelId) ?? -1) >= gap.until!)
          channelId,
    };
    changed |=
        _activity.noteCatchUp(
          covered.union(moot).difference(stale),
          failedIds,
          sentAt: sentAt,
        ) |
        _activity.noteCatchUp(stale, stale);
    if (changed) _publishUnreadCatchUp(const {});
    // A stale channel stays unknown until the next list read re-reads it.
    readGaps({
      for (final MapEntry(key: channelId, value: gap) in gaps.entries)
        if (!moot.contains(channelId) && !stale.contains(channelId))
          channelId: gap,
    });
  }

  /// Reads the newest post in each channel's [_activityGap], after the unread
  /// catch-up and apart from it, so its failure only leaves activity unknown.
  /// A failed gap is not retried: the next list read's catch-up reads it again.
  ///
  /// The unread catch-up asks for deletions only after the read marker, so
  /// one made in the gap while disconnected, and read past on another
  /// device, can still hold the activity head. This also asks for those of
  /// the heads: with the posts when they fit in one request, otherwise once
  /// the posts have settled, and only for the heads no gap post replaced, so
  /// a failed deletion read never costs the posts.
  Future<void> _catchUpActivityGaps(
    RelaySessionNotifier session,
    Map<String, NostrFilter> filtersByChannel,
    int sentAt,
    Set<String> deletedIds,
    _ChannelRefreshFence fence,
    int subscriptionGeneration,
  ) async {
    final channelIds = filtersByChannel.keys.toSet();
    final heads = {
      for (final channelId in channelIds)
        channelId: ?_activity.latestId(channelId),
    };
    final since = filtersByChannel.values
        .map((filter) => filter.since!)
        .reduce(min);
    final shared =
        channelIds.length + heads.length <= kMaxExplicitChannelValues;
    final failedChannelIds = <String>{};
    List<NostrEvent>? events;
    var headDeletions = const <NostrEvent>[];
    var authenticIds = const <String>{};
    var rejected = const <String>{};
    try {
      final read = await _fetchChannelHistoryBatch(
        session,
        [
          ...filtersByChannel.values,
          if (shared) ..._headDeletionFilters(heads, since),
        ],
        operation: 'activity gap read',
        fence: fence,
        failedChannelIds: failedChannelIds,
        optional: true,
      );
      if (read != null) {
        // A deletion can carry an `h` tag too, so it must not count as a post.
        final posts = <NostrEvent>[];
        final deletions = <NostrEvent>[];
        for (final event in read) {
          (event.kind == EventKind.deletion ||
                      event.kind == EventKind.nip29DeleteEvent
                  ? deletions
                  : posts)
              .add(event);
        }
        events = posts;
        headDeletions = deletions;
        (authentic: authenticIds, :rejected) = await _authenticActivityHeads(
          events,
          deletedIds,
        );
      }
    } catch (error) {
      // Unverified, the posts read cannot settle the gaps.
      events = null;
      debugPrint('[ChannelsNotifier] activity gap read failed: $error');
    }
    if (!_lifecycleRef.mounted ||
        _isCatchUpRetired(fence, subscriptionGeneration)) {
      return;
    }
    final deleted = {
      ...deletedIds,
      ..._deletedAmong(events),
      for (final deletion in headDeletions) ..._deletionTargets(deletion),
    };
    var changed = false;
    for (final event in events ?? const <NostrEvent>[]) {
      final channelId = event.channelId;
      if (channelId == null ||
          !channelIds.contains(channelId) ||
          deleted.contains(event.id)) {
        continue;
      }
      changed |= _activity.note(
        channelId,
        event,
        (event) => authenticIds.contains(event.id),
      );
    }
    // Each gap read asks for one post, so a deleted one hides whether an
    // older post in the gap survives.
    final failed = events == null
        ? channelIds
        : {
            ...failedChannelIds,
            ...rejected,
            for (final event in events)
              if (event.channelId case final channelId?
                  when deleted.contains(event.id))
                channelId,
          };
    // After the gap's posts, so a head they replaced stays known.
    changed |= _activity.forgetHeads(deleted);
    // The heads whose deletions are still unread stay unknown until they are.
    final unprobed = shared || events == null
        ? const <String>{}
        : {
            for (final MapEntry(key: channelId, value: id) in heads.entries)
              if (!failed.contains(channelId) &&
                  _activity.latestId(channelId) == id)
                channelId,
          };
    changed |= _activity.noteCatchUp(
      channelIds.difference(unprobed),
      failed,
      sentAt: sentAt,
    );
    if (changed) _publishUnreadCatchUp(const {});
    if (unprobed.isEmpty) return;

    List<NostrEvent>? probed;
    try {
      probed = await _fetchChannelHistoryBatch(
        session,
        _headDeletionFilters({
          for (final channelId in unprobed) channelId: heads[channelId]!,
        }, since),
        operation: 'activity head deletion read',
        fence: fence,
        optional: true,
      );
    } catch (error) {
      debugPrint(
        '[ChannelsNotifier] activity head deletion read failed: $error',
      );
    }
    if (!_lifecycleRef.mounted ||
        _isCatchUpRetired(fence, subscriptionGeneration)) {
      return;
    }
    final forgot = _activity.forgetHeads({
      for (final deletion in probed ?? const <NostrEvent>[])
        ..._deletionTargets(deletion),
    });
    if (forgot |
        _activity.noteCatchUp(
          unprobed,
          probed == null ? unprobed : const {},
          sentAt: sentAt,
        )) {
      _publishUnreadCatchUp(const {});
    }
  }

  /// Filters for deletions of each channel's [heads] made since [since],
  /// [_headDeletionChannels] channels per filter.
  List<NostrFilter> _headDeletionFilters(Map<String, String> heads, int since) {
    final entries = heads.entries.toList();
    return [
      for (
        var start = 0;
        start < entries.length;
        start += _headDeletionChannels
      )
        NostrFilter(
          kinds: const [EventKind.deletion, EventKind.nip29DeleteEvent],
          tags: {
            '#h': [
              for (final head
                  in entries.skip(start).take(_headDeletionChannels))
                head.key,
            ],
            '#e': [
              for (final head
                  in entries.skip(start).take(_headDeletionChannels))
                head.value,
            ],
          },
          since: since,
          limit: _unreadCatchUpLimit,
        ),
    ];
  }

  /// [_ChannelActivity.authenticHeadIds] of [events], skipping posts that are
  /// deleted, in [deletedIds], by a deletion among [events] or by a deletion
  /// seen before, since those never count.
  Future<({Set<String> authentic, Set<String> rejected})>
  _authenticActivityHeads(List<NostrEvent> events, Set<String> deletedIds) =>
      _ChannelActivity.authenticHeadIds(events, {
        ...deletedIds,
        for (final event in events)
          if (event.kind == EventKind.deletion ||
              event.kind == EventKind.nip29DeleteEvent)
            ..._deletionTargets(event),
        ..._unscopedUnreadDeletedIds,
        for (final ids in _unreadDeletedIdsByChannel.values) ...ids,
      });

  /// The channels whose verified head among [events] was deleted, in
  /// [deletedIds] or by a deletion seen since it was verified. Their older
  /// posts went unchecked, so the read leaves them unknown.
  Set<String> _deletedHeadChannels(
    List<NostrEvent> events,
    Set<String> authenticIds,
    Set<String> deletedIds,
  ) => {
    for (final event in events)
      if (event.channelId case final channelId?
          when authenticIds.contains(event.id) &&
              (deletedIds.contains(event.id) ||
                  _unscopedUnreadDeletedIds.contains(event.id) ||
                  _unreadDeletedIdsByChannel[channelId]?.contains(event.id) ==
                      true))
        channelId,
  };

  /// Where a channel's catch-up starts.
  ///
  /// The first catch-up in a session starts after the read timestamp. Every
  /// refresh path catches up again (resume, reconnect, join), and on a slow
  /// link re-downloading up to [_unreadCatchUpLimit] messages per channel each
  /// time keeps the batch from ever finishing. A later catch-up therefore
  /// starts [relayCrossDeviceSkewSeconds] before an earlier one was sent. The
  /// earlier one returned every message stored before it was sent, and the
  /// relay stores no event with a `created_at` more than 900s from its own
  /// clock, so anything stored since then is newer than that start, however
  /// late it arrived and however far this phone's clock is from the sender's. A read timestamp that moved back since then, or a mute
  /// change (which changes what counts as unread), makes the full window apply
  /// again.
  int _unreadCatchUpSince(
    String channelId,
    int? readAt, {
    required bool muted,
  }) {
    final afterRead = (readAt ?? -1) + 1;
    final caughtUp = _unreadCaughtUpByChannel[channelId];
    if (caughtUp == null ||
        caughtUp.muted != muted ||
        (readAt ?? -1) < (caughtUp.readAt ?? -1)) {
      return afterRead;
    }
    return max(afterRead, caughtUp.sentAt - relayCrossDeviceSkewSeconds);
  }

  /// Where [channelId]'s catch-up asks for deletions. When an Active section
  /// shows it and its latest post is from the second before [since], as when
  /// the read marker sits on that post, the gap read is moot, so a deletion
  /// of that post made in the same second is asked for here.
  int _deletionsSince(String channelId, int since) =>
      _activity.isWatched(channelId) &&
          _activity.latestAt(channelId) == since - 1
      ? since - 1
      : since;

  /// The stretch a catch-up starting at [since] skips since the last read
  /// that covered the channel, for the Active filter: a post that arrived
  /// while disconnected and was read on another device lies there, as does one
  /// before an unread cursor reset. The catch-up asks for its newest post,
  /// and for deletions of the latest post known made since it began.
  /// A channel known only from a live post counts as covered at that post.
  /// Null when nothing covered the channel yet or nothing is skipped.
  ({int since, int until})? _activityGap(String channelId, int since) {
    final coveredAt =
        _activity.coveredAt(channelId) ?? _activity.latestAt(channelId);
    if (coveredAt == null) return null;
    final from = coveredAt - relayCrossDeviceSkewSeconds;
    return since > from ? (since: from, until: since - 1) : null;
  }

  /// Remembers when a catch-up over [readAtByChannel] was sent, and the read
  /// timestamps and mute state it used, for every channel except
  /// [failedChannelIds]: their filters failed, so the next catch-up still needs
  /// their earlier window. A channel whose cursor changed while the request was
  /// out, such as a live deletion of its marker, keeps that change: this
  /// response only covered the window the old cursor asked for.
  void _recordUnreadCaughtUp(
    Map<String, int?> readAtByChannel,
    int sentAt,
    Set<String> failedChannelIds, {
    required Map<String, ({int sentAt, int? readAt, bool muted})?>
    cursorsAtStart,
    required Set<String> mutedChannelIds,
  }) {
    for (final MapEntry(key: channelId, value: readAt)
        in readAtByChannel.entries) {
      if (failedChannelIds.contains(channelId)) continue;
      final atStart = cursorsAtStart[channelId];
      if (_unreadCaughtUpByChannel[channelId] != atStart) {
        continue;
      }
      _unreadCaughtUpByChannel[channelId] = (
        sentAt: sentAt,
        readAt: readAt,
        muted: mutedChannelIds.contains(channelId),
      );
    }
  }
}

Channel _advanceLastMessageAt(Channel channel, int? createdAt) {
  if (createdAt == null) return channel;
  final at = DateTime.fromMillisecondsSinceEpoch(createdAt * 1000, isUtc: true);
  final current = channel.lastMessageAt;
  if (current != null && !at.isAfter(current)) return channel;
  return channel.copyWith(lastMessageAt: at);
}
