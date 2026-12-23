part of 'channels_provider.dart';

/// What the relay unread carryover reads of the channel list.
extension ChannelCarryReadiness on ChannelsNotifier {
  /// A complete membership read has committed for this relay and identity,
  /// so the list is the person's membership, not only a saved copy.
  bool get membershipsConfirmed => _hasAuthoritativeMemberships;

  bool get carryRosterReady => membershipsConfirmed && _visibilityConfirmed;

  void _extendDiscard(String id, int through) {
    final discard = _discardedWhileMuted[id] ??= _Discard(through);
    discard.through = max(through, discard.through);
  }

  // Authorship matters only if it can admit a reply Home didn't count.
  bool _waitingForThreadInterest() {
    if (_homeRoots.pending.isEmpty) return false;
    final muted = _mutedChannelIds();
    final unfollowed = _unfollowedRootIds();
    final dms = {
      for (final channel in _listState.asData?.value ?? const <Channel>[])
        if (channel.isDm) channel.id,
    };
    return _homeRoots.pending.values.any((event) {
      final id = event.channelId!;
      final dm = dms.contains(id);
      return !admitsUnread(event, id, isDm: dm, muted: muted) &&
          !_unfollowedRootIdsIn(
            dm,
            muted.contains(id),
            unfollowed,
          ).contains(event.threadReference.rootId);
    });
  }

  bool get unreadCatchUpSettled =>
      _settledUnreadGeneration == _subscriptionVersion;
}

/// Identity fences a channel's recovery even if leave and rejoin produce
/// the same cutoff. A repeated Home page only extends the time covered.
class _Discard {
  _Discard(this.through);
  int through;
}

/// Decided: start on page one, even when Home already loaded 1,000 posts.
/// The caller's backoff owns retries. Only one batch can be outstanding.
class CarryHistoryReader {
  // One budget for all pending authors in this binding. Retries and time
  // in the background consume it. Home can keep looking after carryover.
  Timer? _rootDeadline;

  bool _waitingForRoots(ChannelsNotifier home) {
    if (!home._waitingForThreadInterest()) return false;
    _rootDeadline ??= Timer(
      const Duration(seconds: 8),
      () => onRecovered?.call(),
    );
    return _rootDeadline!.isActive;
  }

  void resetRootWait() {
    _rootDeadline?.cancel();
    _rootDeadline = null;
  }

  bool _reading = false;
  VoidCallback? onRecovered;
  final _work = <String, _CarryWindow>{};

  Map<String, ObservedUnreadEvent>? events(String id) => _work[id]?.events;

  bool ready(ChannelsNotifier home) {
    final ref = home._lifecycleRef;
    if (_reading ||
        !home.unreadCatchUpSettled ||
        home._historyFollowRevision != home._followRevision ||
        ref.read(unreadHistoryIncompleteProvider) ||
        !ref.read(appForegroundProvider) ||
        _waitingForRoots(home)) {
      return false;
    }
    final muted = home._mutedChannelIds();
    final state = ref.read(readStateProvider);
    final overrides = ref
        .read(readStateProvider.notifier)
        .activeChannelOverrides;
    final observed = home.observedUnreadEventsByChannel;
    final needed = <String>{};
    final pending = <String, _CarryWindow>{};
    for (final channel in home._listState.asData?.value ?? const <Channel>[]) {
      final id = channel.id;
      final discard = home._discardedWhileMuted[id];
      if (discard == null ||
          muted.contains(id) ||
          (!state.contexts.containsKey(id) && !overrides.contains(id)) ||
          !channel.isMember ||
          channel.isArchived ||
          home.hiddenDmIds.contains(id)) {
        continue;
      }
      final since = (state.effectiveTimestamp(id) ?? -1) + 1;
      if (since > discard.through) continue;
      needed.add(id);
      var window = _work[id];
      if (window == null ||
          window.discard != discard ||
          window.since > since ||
          window.channel.isDm != channel.isDm) {
        window = _work[id] = _CarryWindow(channel, since, discard);
      }
      // A live positive can be deleted before cutoff. Keep the cursor.
      final seen = recoveredHighlights(channel, state, observed[id]);
      if (!seen.rowUnread && !seen.attention && window.needsPage(home, state)) {
        pending[id] = window;
      }
    }
    _work.removeWhere((id, _) => !needed.contains(id));
    if (pending.isEmpty) return true;
    _reading = true;
    unawaited(_recover(home, pending));
    return false;
  }

  Future<void> _recover(
    ChannelsNotifier home,
    Map<String, _CarryWindow> pending,
  ) async {
    final ref = home._lifecycleRef;
    try {
      final viewer = ref.read(myPubkeyProvider);
      if (viewer == null) return;
      // A pass issues at most two relay requests. Yield to the caller before
      // going deeper. A failed request leaves its exact cursors for backoff.
      for (var wave = 0; wave < 2 && pending.isNotEmpty; wave++) {
        final muted = home._mutedChannelIds();
        final state = ref.read(readStateProvider);
        pending.removeWhere(
          (id, w) =>
              muted.contains(id) ||
              w.discard != home._discardedWhileMuted[id] ||
              !w.needsPage(home, state),
        );
        if (pending.isEmpty) break;
        final batch = Map.fromEntries(
          pending.entries.take(kMaxExplicitChannelValues ~/ 2),
        );
        bool current() =>
            ref.mounted &&
            ref.read(appForegroundProvider) &&
            ref.read(relaySessionProvider).status == SessionStatus.connected;

        bool eligible() {
          if (!current() || !home.unreadCatchUpSettled) return false;
          final muted = home._mutedChannelIds();
          return batch.entries.every(
            (e) =>
                !muted.contains(e.key) &&
                e.value.discard == home._discardedWhileMuted[e.key],
          );
        }

        final page = await home._fetchChannelHistoryBatch(
          ref.read(relaySessionProvider.notifier),
          [for (final w in batch.values) ...w.filters],
          operation: 'unread carryover',
          optional: true,
          eligible: eligible,
        );
        if (page == null || !current()) return;
        // A remute during the request invalidates only its own page.
        final nowMuted = home._mutedChannelIds();
        batch.removeWhere(
          (id, w) =>
              nowMuted.contains(id) ||
              w.discard != home._discardedWhileMuted[id],
        );
        final groups = <String, List<NostrEvent>>{};
        for (final event in page) {
          final id = event.channelId;
          if (id == null && event.kind == EventKind.deletion) {
            for (final w in batch.values) {
              w.deleted.addAll(home._deletionTargets(event));
            }
          } else if (id != null && batch.containsKey(id)) {
            (groups[id] ??= []).add(event);
          }
        }
        for (final e in batch.entries) {
          e.value.accept(home, viewer, groups[e.key] ?? const []);
        }
      }
      Timer.run(() => onRecovered?.call());
    } catch (error) {
      debugPrint('[CarryHistoryReader] history unavailable: $error');
    } finally {
      _reading = false;
    }
  }
}

ChannelPageCursor _olderCursor(ChannelPageCursor? current, NostrEvent event) =>
    current == null || isOlderThanChannelCursor(event, current)
    ? ChannelPageCursor(createdAt: event.createdAt, eventId: event.id)
    : current;

class _CarryWindow {
  _CarryWindow(this.channel, this.since, this.discard);

  final Channel channel;
  final int since;
  final _Discard discard;
  ChannelPageCursor? messages;
  ChannelPageCursor? deletions;
  bool deleting = true;
  bool exhausted = false;
  final deleted = <String>{};
  final events = <String, ObservedUnreadEvent>{};

  bool needsPage(ChannelsNotifier home, ReadStateState state) {
    if (deleting) return true;
    events.removeWhere(
      (id, _) =>
          deleted.contains(id) ||
          home.isUnreadDeleted(id, channelId: channel.id),
    );
    if (exhausted) {
      deleted.clear();
      return false;
    }
    // A positive can disappear before cutoff (read mention, unfollow, delete).
    // Keep its continuation until then, without retaining earlier pages.
    final seen = recoveredHighlights(channel, state, events);
    return !seen.rowUnread && !seen.attention;
  }

  NostrFilter _filter(List<int> kinds, ChannelPageCursor? cursor) =>
      NostrFilter(
        kinds: kinds,
        tags: {
          '#h': [channel.id],
        },
        since: since,
        limit: _unreadCatchUpLimit,
        until: cursor?.createdAt,
        extensions: {'before_id': ?cursor?.eventId},
      );

  bool get readingMessages => !deleting || deletions == null;
  List<NostrFilter> get filters => [
    if (readingMessages) _filter(EventKind.channelMessageEventKinds, messages),
    if (deleting)
      _filter([EventKind.deletion, EventKind.nip29DeleteEvent], deletions),
  ];

  void accept(ChannelsNotifier home, String viewer, List<NostrEvent> page) {
    final readPosts = readingMessages;
    final posts = <NostrEvent>[];
    final removals = <NostrEvent>[];
    for (final event in page) {
      if (readPosts &&
          EventKind.channelMessageEventKinds.contains(event.kind)) {
        posts.add(event);
      } else if (deleting &&
          (event.kind == EventKind.deletion ||
              event.kind == EventKind.nip29DeleteEvent)) {
        removals.add(event);
      }
    }
    final nextPosts = readPosts ? _next(messages, posts) : messages;
    final nextDeletes = _next(deletions, removals);
    for (final event in removals) {
      deleted.addAll(home._deletionTargets(event));
    }
    if (readPosts) {
      final follows = home._lifecycleRef.read(threadFollowsProvider);
      final quiet = home._quietAgents;
      NostrEvent? oldest;
      events.clear();
      for (final event in posts) {
        if (event.pubkey.toLowerCase() == viewer.toLowerCase() ||
            deleted.contains(event.id) ||
            home.isUnreadDeleted(event.id, channelId: channel.id) ||
            !home._admits(
              event,
              channel.id,
              viewer,
              const <String>{},
              follows.followedRootIds,
              follows.unfollowedRootIds,
              isDm: channel.isDm,
            )) {
          continue;
        }
        if (home._isQuiet(event, channel, quiet)) {
          if (oldest == null || event.createdAt < oldest.createdAt) {
            oldest = event;
          }
        } else {
          events[event.id] = home._observedEvent(channel, event, viewer);
        }
      }
      if (oldest != null && events.isEmpty && nextPosts != null) {
        events[oldest.id] = home._observedEvent(
          channel,
          oldest,
          viewer,
          countQuiet: true,
        );
      }
      exhausted = nextPosts == null;
      messages = nextPosts;
    }
    deletions = nextDeletes;
    deleting = nextDeletes != null;
  }

  ChannelPageCursor? _next(ChannelPageCursor? cursor, List<NostrEvent> page) {
    ChannelPageCursor? tail;
    for (final event in page) {
      if (cursor != null && !isOlderThanChannelCursor(event, cursor)) {
        throw StateError('Unread recovery cursor did not advance');
      }
      tail = _olderCursor(tail, event);
    }
    return page.length < _unreadCatchUpLimit ? null : tail;
  }
}
