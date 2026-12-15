part of 'channels_provider.dart';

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

/// Per channel, the oldest `created_at` from which every event the relay
/// stores was read by an unbroken run of unread catch-ups, and when the newest
/// of them was sent. It restarts with the identity and the community.
typedef _CatchUpCoverage = ({int from, int sentAt});

final _catchUpCoverageProvider = Provider<Map<String, _CatchUpCoverage>>((ref) {
  ref.watch(myPubkeyProvider);
  ref.watch(relayConfigProvider);
  ref.watch(savedMessageScopeProvider);
  return {};
});

class _HomeThreadRoots {
  final resolved = <(String, String)>{};
  final pending = <String, NostrEvent>{};
  final retry = _Backoff();
  void clear() {
    resolved.clear();
    pending.clear();
    retry.cancel();
  }
}

extension _UnreadCatchUp on ChannelsNotifier {
  void _publishUnreadCatchUp(Map<String, int> recordedAtByChannel) {
    _listState = _listState.whenData(
      (channels) => [
        for (final channel in channels)
          _advanceLastMessageAt(channel, recordedAtByChannel[channel.id]),
      ],
    );
  }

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
  /// page's newest message; with a gap the page stays as saved. A message
  /// the response's deletions name never reaches a page, which already drops
  /// the targets of deletions it observes: [plan] left those out.
  void _extendSavedPages(
    _CatchUpPlan plan,
    Map<String, Channel> channelById,
    Map<String, int> sinceByChannel,
    Set<String> failedChannelIds,
    int sentAt,
    SavedMessageScope? scopeAtStart,
  ) {
    // The identity the response belongs to, not whichever is active now.
    final scope = _lifecycleRef.read(savedMessageScopeProvider);
    if (scope == null || scope != scopeAtStart) return;
    final coverage = _lifecycleRef.read(_catchUpCoverageProvider);
    coverage.removeWhere((id, _) => !channelById.containsKey(id));
    final windows = <String, SavedCatchUpWindow>{};
    final pending = <String, _CatchUpCoverage>{};
    for (final channelId in channelById.keys) {
      final previous = coverage.remove(channelId);
      if (failedChannelIds.contains(channelId) ||
          (plan.pageSizes[channelId] ?? 0) >= _unreadCatchUpLimit ||
          (plan.deletionCounts[channelId] ?? 0) >= _unreadCatchUpLimit) {
        continue;
      }
      final since = sinceByChannel[channelId]!;
      final from =
          previous != null &&
              since <= previous.sentAt - relayCrossDeviceSkewSeconds
          ? min(previous.from, since)
          : since;
      // The window's messages that no deletion removed.
      final fresh = plan.pageMessages[channelId] ?? const <NostrEvent>[];
      if (fresh.isEmpty) {
        coverage[channelId] = (from: from, sentAt: sentAt);
      } else {
        // Recorded once the page holds the window: coverage of messages that
        // never reached the page would join a later window across them.
        windows[channelId] = (coveredFrom: from, events: fresh);
        pending[channelId] = (from: from, sentAt: sentAt);
      }
    }
    if (windows.isEmpty) return;
    unawaited(
      _lifecycleRef
          .read(savedMessageStoreProvider)
          .mergeCatchUp(scope, windows)
          .then((incorporated) {
            // A map left behind by an identity or community change is unused.
            for (final channelId in incorporated) {
              // A later catch-up's own record is newer.
              coverage.putIfAbsent(channelId, () => pending[channelId]!);
            }
          }),
    );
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
    // A catch-up that misses channels is retried, as a list read.
    var incomplete = false;
    _settledUnreadGeneration = null;
    var catchUpChannelIds = const <String>{};
    // The live replies that land while the plan is worked out in slices.
    final liveReplies = <NostrEvent>[];
    try {
      // Before any read that can throw, so a failed setup marks them unknown.
      final activeChannels = [
        for (final channel in channels)
          if (channel.isMember && !channel.isArchived) channel,
      ];
      final channelById = {
        for (final channel in activeChannels) channel.id: channel,
      };
      catchUpChannelIds = channelById.keys.toSet();
      _completeWindows.removeWhere((id, _) => !channelById.containsKey(id));
      _mutedSkips.removeWhere((id, _) => !channelById.containsKey(id));
      final myPk = _lifecycleRef.read(myPubkeyProvider);
      if (myPk == null) return;

      final session = _lifecycleRef.read(relaySessionProvider.notifier);
      final mutedChannelIds = _mutedChannelIds();
      final mutedSkipsAtStart = Map.of(_mutedSkips);
      final readState = _lifecycleRef.read(readStateProvider);
      final requestedAt = currentUnixSeconds();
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
      final filters = [
        for (final channel in activeChannels)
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
      final failedChannelIds = <String>{};
      final events = await _fetchChannelHistoryBatch(
        session,
        filters,
        operation: 'unread catch-up',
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
        incomplete = true;
        if (_activity.noteCatchUp(catchUpChannelIds, catchUpChannelIds)) {
          _publishUnreadCatchUp(const {});
        }
        return;
      }

      // Working out what the response changes takes several passes over
      // every event, so a large one is worked out a slice at a time with the
      // event loop running in between. Nothing is written until the plan is
      // whole: whatever lands between two slices finds the state as it was
      // before the response, as if the response had not arrived yet.
      var sliced = 0;
      _CatchUpPlan newPlan() => _CatchUpPlan(
        events: events,
        channelById: channelById,
        readAtByChannel: readAtByChannel,
        sinceByChannel: sinceByChannel,
        mutedChannelIds: mutedChannelIds,
        myPk: myPk,
        savesPages: savedScopeAtStart != null,
        deletionRevision: _unreadDeletionRevision,
        unscopedDeletedIds: _unscopedUnreadDeletedIds,
        deletedIdsByChannel: _unreadDeletedIdsByChannel,
        participatedRootIds: _participatedRootIds,
        authoredRootIds: _authoredRootIds,
        followedRootIds: _followedRootIds(),
        unfollowedRootIds: _unfollowedRootIds(),
        // A plan whose inputs keep changing ends up worked out in one go,
        // as every catch-up was before, so it always finishes.
        sliced: sliced++ < _slicedCatchUpAttempts,
      );
      var plan = newPlan();
      var paused = false;
      for (;;) {
        while (!plan.advance()) {
          paused = true;
          _repliesSincePlan = liveReplies;
          await debugUnreadCatchUpPause();
          // Stop early once a newer refresh has started or the list is gone.
          // These checks, and the one of what the plan read, cost nothing;
          // the ones that read providers wait until the plan is whole, as
          // each read is slow in a debug build.
          if (!_lifecycleRef.mounted ||
              !fence.isNewest ||
              subscriptionGeneration != _subscriptionVersion) {
            return;
          }
          // A deletion or a post of the reader's own that landed meanwhile
          // changes what the plan read: start it again.
          if (!plan.readSameState(
            deletionRevision: _unreadDeletionRevision,
            participatedRootIds: _participatedRootIds,
            authoredRootIds: _authoredRootIds,
          )) {
            plan = newPlan();
          }
        }
        if (!paused) break;
        // As after the relay round-trip: a newer refresh, a community switch
        // or an identity switch retires this catch-up before it wrote.
        if (_isCatchUpRetired(fence, subscriptionGeneration)) return;
        // A follow choice made meanwhile also changes what the plan read.
        if (!plan.paused ||
            plan.readSameFollows(_followedRootIds(), _unfollowedRootIds())) {
          break;
        }
        plan = newPlan();
      }
      // No await from here to the publish: the plan is applied in one go.

      _recordUnreadCaughtUp(
        readAtByChannel,
        requestedAt,
        failedChannelIds,
        cursorsAtStart: cursorsAtStart,
        mutedChannelIds: mutedChannelIds,
      );
      incomplete = failedChannelIds.isNotEmpty;

      // Keep this response's deletion evidence independently of the bounded
      // cross-request tombstones: a large batch can evict its own early IDs.
      final batchDeletedIds = plan.batchDeletedIds;
      // Deletions from before a channel's own window come only from
      // [_deletionsSince], which asks for them to see whether the Active head
      // went. They are not new to the unread state, so they only reach it.
      final headDeletedIds = plan.headDeletedIds;
      for (final deletion in plan.deletions) {
        _applyUnreadDeletion(deletion);
      }
      final appliedDeletion = plan.deletions.isNotEmpty;
      // Home's snapshot retires these once per response, not per deletion.
      pruneHomeFeedTargets(_lifecycleRef, {
        ...headDeletedIds,
        ...plan.homeTargets,
      });

      // After the deletions above, which retire the saved pages they change.
      _extendSavedPages(
        plan,
        channelById,
        sinceByChannel,
        failedChannelIds,
        requestedAt,
        savedScopeAtStart,
      );

      _participatedRootIds.addAll(plan.participatedAdded);
      _authoredRootIds.addAll(plan.authoredAdded);
      if (plan.participatedAdded.isNotEmpty || plan.authoredAdded.isNotEmpty) {
        _writeThreadInterestStores(myPk);
      }

      final followNotifier = _lifecycleRef.read(threadFollowsProvider.notifier);
      for (final (rootId, channelId) in plan.threadChannels) {
        followNotifier.noteThreadChannel(rootId, channelId);
      }
      final recordedAtByChannel = plan.recordedAtByChannel;
      for (final MapEntry(key: channelId, value: observed)
          in plan.recordsByChannel.entries) {
        _storeObservedUnreadEvents(
          channelId,
          observed,
          recordedAtByChannel[channelId]!,
        );
      }
      final windowSizeByChannel = plan.windowSizeByChannel;
      for (final id in channelById.keys) {
        final baseline = (readAtByChannel[id] ?? -1) + 1;
        final previous = _completeWindows[id];
        final muted = mutedChannelIds.contains(id);
        final extendsPrevious =
            previous != null &&
            previous.sentAt == cursorsAtStart[id]?.sentAt &&
            previous.baseline <= baseline &&
            previous.muted == muted;
        final complete =
            !failedChannelIds.contains(id) &&
            _mutedSkips[id] == mutedSkipsAtStart[id] &&
            (windowSizeByChannel[id] ?? 0) < _unreadCatchUpLimit &&
            (_observedUnreadEventsByChannel[id]?.length ?? 0) <
                _unreadCatchUpLimit &&
            (sinceByChannel[id]! <= baseline || extendsPrevious);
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
          in plan.oldestQuietByChannel.entries) {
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
      // A live reply that landed between two slices may have been judged
      // before its thread was the reader's: it was dropped, or held as
      // ordinary unread if it was also sent to the channel. Judge again, by
      // the rules in force now, each one in a thread the response makes the
      // reader's, as if it had landed after the response was applied. That
      // is every such thread, not only those the plan adds: the reader's own
      // live reply may have added the thread after the first one landed.
      if (liveReplies.isNotEmpty) {
        late final muted = _mutedChannelIds();
        late final followed = _followedRootIds();
        late final unfollowed = _unfollowedRootIds();
        for (final reply in liveReplies) {
          final channel = channelById[reply.channelId];
          if (channel == null ||
              !plan.ownThreads.contains(reply.threadReference.rootId) ||
              !_admits(
                reply,
                channel.id,
                myPk,
                muted,
                followed,
                unfollowed,
                isDm: channel.isDm,
              )) {
            continue;
          }
          _observedUnreadEventsByChannel[channel.id]?.remove(reply.id);
          if (_recordUnreadEvent(channel, reply, myPk).recorded) {
            recordedAtByChannel[channel.id] = max(
              recordedAtByChannel[channel.id] ?? 0,
              reply.createdAt,
            );
          }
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
      unawaited(
        _recoverHomeThreadRoots(
          session,
          plan.homeReplies,
          channelById,
          readAtByChannel,
          myPk,
          fence,
          subscriptionGeneration,
          // Starting the lookup is slow enough to give a turn of the event
          // loop to itself when the response was large.
          pauseBeforeLookup: paused,
        ),
      );
      // Activity waits on signature checks, so it lands after the unread
      // state rather than holding it back.
      unawaited(
        _noteCatchUpActivity(
          session,
          plan.activityCandidates,
          plan.activityHeads,
          catchUpChannelIds
              .difference(gapFilters.keys.toSet())
              .difference(deferredGaps),
          gapFilters,
          failedChannelIds,
          requestedAt,
          batchDeletedIds,
          fence,
          subscriptionGeneration,
        ),
      );
    } catch (error) {
      incomplete = true;
      if (!_lifecycleRef.mounted) return;
      debugPrint('[ChannelsNotifier] unread catch-up failed: $error');
      if (!_isCatchUpRetired(fence, subscriptionGeneration) &&
          _activity.noteCatchUp(catchUpChannelIds, catchUpChannelIds)) {
        _publishUnreadCatchUp(const {});
      }
    } finally {
      // Unless a newer catch-up has started keeping its own.
      if (identical(_repliesSincePlan, liveReplies)) _repliesSincePlan = null;
      // Optional history can terminate without data. Release this destination
      // with its retained unread state, but never settle a retired request.
      if (_lifecycleRef.mounted &&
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

  /// Looks up the thread roots of [replies], the catch-up's
  /// [_CatchUpPlan.homeReplies], and of the replies still waiting from
  /// earlier lookups, and counts the replies to the reader's older posts.
  Future<void> _recoverHomeThreadRoots(
    RelaySessionNotifier session,
    List<NostrEvent> replies,
    Map<String, Channel> channelById,
    Map<String, int?> readAtByChannel,
    String myPk,
    _ChannelRefreshFence fence,
    int subscriptionGeneration, {
    bool pauseBeforeLookup = false,
  }) async {
    if (!_lifecycleRef.mounted ||
        _isCatchUpRetired(fence, subscriptionGeneration)) {
      return;
    }
    _homeRoots.retry.cancelPending();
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
      for (final event in replies) {
        if (_homeRoots.resolved.contains((
          event.channelId!,
          event.threadReference.rootId!,
        ))) {
          continue;
        }
        _homeRoots.pending[event.id] = event;
      }
      final candidates = _homeRoots.pending.values.toList();
      for (final event in candidates) {
        missingRoots
            .putIfAbsent(event.channelId!, () => {})
            .add(event.threadReference.rootId!);
      }
      var recoveredInterest = false;
      if (missingRoots.isNotEmpty) {
        if (pauseBeforeLookup) {
          // Twice: timers that are due together run back to back, so after
          // one pause the lookup would start straight after whatever the
          // publish queued.
          await debugUnreadCatchUpPause();
          await debugUnreadCatchUpPause();
          // Retired meanwhile: its answer would have been dropped below.
          if (!_lifecycleRef.mounted ||
              _isCatchUpRetired(fence, subscriptionGeneration)) {
            return;
          }
        }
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
            isQuietAgentMessage(event.tags) ||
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
        if (_recordUnreadEvent(channel, event, myPk).recorded) {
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

  /// Records the activity an unread catch-up found once the signatures of
  /// [heads], each channel's newest of [candidates], are checked, and marks
  /// [covered] channels known, except [failedIds] and those whose verified
  /// head was deleted meanwhile. Then reads the [gaps] that a newer verified
  /// post has not made moot.
  Future<void> _noteCatchUpActivity(
    RelaySessionNotifier session,
    List<NostrEvent> candidates,
    Map<String, NostrEvent> heads,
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
      checked = await _ChannelActivity.checkHeads(heads);
    } catch (error) {
      debugPrint('[ChannelsNotifier] activity verification failed: $error');
    }
    if (!_lifecycleRef.mounted ||
        _isCatchUpRetired(fence, subscriptionGeneration)) {
      return;
    }
    void readGaps(Map<String, NostrFilter> gaps) {
      if (gaps.isEmpty) return;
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
      if (atStart != null && _unreadCaughtUpByChannel[channelId] != atStart) {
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
