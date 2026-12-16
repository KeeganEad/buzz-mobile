part of 'channels_provider.dart';

/// How much of an unread catch-up's result is worked out in one go on the UI
/// isolate, counted in events read; the pass that judges each post counts
/// [_judgedEventCost] per event. A launch on a large community reads tens of
/// thousands of events, and working through them at once holds the event
/// loop long enough to swallow a tap.
const _catchUpSlice = 10000;
const _judgedEventCost = 3;

/// How many times a plan is worked out in slices before it runs in one go;
/// see [_CatchUpPlan.readSameState].
const _slicedCatchUpAttempts = 3;

/// The budget of a plan worked out in one go: more than any response reads.
const _wholePlan = 1 << 40;

/// [_catchUpSlice] for tests, so a small result is worked out in slices.
@visibleForTesting
int debugUnreadCatchUpSlice = _catchUpSlice;

/// Lets the event loop run between two slices of a catch-up. Tests hold it
/// to act between slices.
@visibleForTesting
Future<void> Function() debugUnreadCatchUpPause = () =>
    Future<void>.delayed(Duration.zero);

/// Everything an unread catch-up's response changes, worked out without
/// changing anything.
///
/// The catch-up applies it in one go once it is whole, so listeners see
/// either none of a response or all of it. Working it out is the expensive
/// part: several passes over every event. [advance] runs it a slice at a
/// time, and the catch-up lets the event loop run in between.
///
/// A plan reads only what it was built with. Of that, the deletions seen so
/// far, the reader's threads and the thread follow choices can change
/// between two slices; [readSameState] and [readSameFollows] say whether
/// they have, and a plan that read something else is thrown away and worked
/// out again. A deletion changes what a plan read only when it names a post
/// in the response or may push an older deletion out of the bounded
/// tombstones; see [noteDeletion]. Any other, such as the removal of a
/// reaction, leaves the plan as it is.
/// Everything else that changes between slices is read when the
/// plan is applied, so a plan applied while current gives what the whole
/// catch-up would have given had it run at that moment in one go.
///
/// The reader's threads already hold the ones the response's own posts add:
/// the catch-up saves those in the turn the response lands, before the first
/// slice (see [_ownPostsIn]).
class _CatchUpPlan {
  _CatchUpPlan({
    required this.events,
    required this.channelById,
    required this.readAtByChannel,
    required this.sinceByChannel,
    required this.mutedChannelIds,
    required this.myPk,
    required this.savesPages,
    required Set<String> Function() responseIds,
    required int deletedCount,
    required Set<String> unscopedDeletedIds,
    required Map<String, Set<String>> deletedIdsByChannel,
    required Set<String> participatedRootIds,
    required Set<String> authoredRootIds,
    required this.followedRootIds,
    required this.unfollowedRootIds,
    required bool sliced,
  }) : _responseIds = responseIds,
       _deletedCount = deletedCount,
       _unscopedDeletedIds = unscopedDeletedIds,
       _deletedIdsByChannel = deletedIdsByChannel,
       _participated = participatedRootIds,
       _participatedCountAtStart = participatedRootIds.length,
       _authored = authoredRootIds,
       _authoredCountAtStart = authoredRootIds.length,
       _me = myPk.toLowerCase(),
       _slice = sliced ? debugUnreadCatchUpSlice : null;

  // The response, and what the catch-up fixed when it sent the request.
  final List<NostrEvent> events;
  final Map<String, Channel> channelById;
  final Map<String, int?> readAtByChannel;
  final Map<String, int> sinceByChannel;
  final Set<String> mutedChannelIds;
  final String myPk;
  final String _me;

  /// Whether saved channel pages can be extended; otherwise their windows
  /// are not worked out.
  final bool savesPages;

  /// The ID of every event in the response, collected when first asked for.
  final Set<String> Function() _responseIds;

  /// How many posts the response's own deletions name.
  final int _deletedCount;

  // What can change between slices, as it was when the plan began.
  var _deletedSince = false;
  final Set<String> _unscopedDeletedIds;
  final Map<String, Set<String>> _deletedIdsByChannel;
  final Set<String> _participated;
  final int _participatedCountAtStart;
  final Set<String> _authored;
  final int _authoredCountAtStart;
  final Set<String> followedRootIds;
  final Set<String> unfollowedRootIds;

  /// Deletions before a channel's own window; see [_UnreadCatchUp].
  final headDeletedIds = <String>{};

  /// The response's deletions the unread state applies, in order.
  final deletions = <NostrEvent>[];

  /// The targets of [deletions], which Home's snapshot retires.
  final homeTargets = <String>{};

  /// The targets of [deletions], kept apart from the bounded tombstones: a
  /// large batch can evict its own early IDs.
  final batchDeletedIds = <String>{};

  /// Per channel, for its saved page: how many messages were read, the ones
  /// no deletion removed, and how many deletions were read.
  final pageSizes = <String, int>{};
  final pageMessages = <String, List<NostrEvent>>{};
  final deletionCounts = <String, int>{};

  /// Per channel, the unread posts read: a full window can hide older ones.
  final windowSizeByChannel = <String, int>{};

  /// The posts no deletion removed, for the channels' latest activity.
  final activityCandidates = <NostrEvent>[];

  /// The channel of each thread a post is in, in order, without the repeats
  /// that tell the follow choices nothing new.
  final threadChannels = <(String, String)>[];

  /// Per channel, the oldest quiet agent message read.
  final oldestQuietByChannel = <String, NostrEvent>{};

  /// Per channel, the posts that count as unread, in order. The channels are
  /// in the order of their first such post.
  final recordsByChannel = <String, List<ObservedUnreadEvent>>{};

  /// Per channel, when the newest of [recordsByChannel] was created.
  final recordedAtByChannel = <String, int>{};

  /// The replies whose thread root may be an older post of the reader's:
  /// every check [_UnreadCatchUp._recoverHomeThreadRoots] makes but whether
  /// the root was already looked up.
  final homeReplies = <NostrEvent>[];

  /// Per channel, the newest of [activityCandidates] no deletion removed.
  final activityHeads = <String, NostrEvent>{};

  /// Whether the plan was worked out in more than one slice.
  bool get paused => _paused;
  var _paused = false;

  // The deletions as they will be once the plan is applied. Copied before
  // the first change, so the plan never changes what it was built with.
  Set<String>? _unscopedCopy;
  final _deletedCopies = <String, Set<String>>{};

  // The slice an [advance] may read, the pass it is in and how far into it.
  final int? _slice;
  var _pass = 0;
  var _at = 0;

  // What one pass leaves for a later one.
  final _notedThreadChannel = <String, String>{};
  final _repliesToCheck = <NostrEvent>[];
  final _windowIds = <String>{};
  List<Set<String>>? _deletedSets;
  final _skippedIds = <String>{};

  /// Works out the next slice. True once the plan is whole.
  ///
  /// Each pass is a plain loop over a stretch of its input rather than one
  /// generator over all of them: the VM runs a resumed generator in its
  /// slowest code, which made a sliced plan cost several times a whole one.
  bool advance() {
    var left = _slice ?? _wholePlan;
    while (_pass < 8) {
      if (left <= 0) {
        _paused = true;
        return false;
      }
      left -= switch (_pass) {
        0 => _readDeletions(left),
        1 => _readPages(left),
        2 => _judgePosts(left),
        3 => _findHomeReplies(left),
        4 => _collectWindowIds(left),
        5 => _dropRepliesToWindow(left),
        6 => _collectSkippedIds(left),
        _ => _offerActivityHeads(left),
      };
    }
    return true;
  }

  /// Notes a deletion of [targets] applied between two slices, which left
  /// its chat's tombstones, or the ones without a chat, [tombstones] long.
  ///
  /// The plan asks only whether a post in the response is deleted. So the
  /// deletion changes what it read when it names such a post, or when the
  /// tombstones are bounded out: at their limit an older deletion has made
  /// way for this one, and near it the response's own deletions push out
  /// different ones than they would have without it.
  void noteDeletion(Set<String> targets, int tombstones) {
    _deletedSince =
        _deletedSince ||
        tombstones + _deletedCount >= _unreadCatchUpLimit ||
        targets.any(_responseIds().contains);
  }

  /// Whether the deletions and the reader's threads the plan read are still
  /// what it would read now. The reader's threads only ever grow or are
  /// replaced, so their identity and size tell.
  bool readSameState({
    required Set<String> participatedRootIds,
    required Set<String> authoredRootIds,
  }) =>
      !_deletedSince &&
      identical(participatedRootIds, _participated) &&
      participatedRootIds.length == _participatedCountAtStart &&
      identical(authoredRootIds, _authored) &&
      authoredRootIds.length == _authoredCountAtStart;

  /// Whether the follow choices the plan read are still the ones in force.
  bool readSameFollows(Set<String> followed, Set<String> unfollowed) =>
      setEquals(followed, followedRootIds) &&
      setEquals(unfollowed, unfollowedRootIds);

  /// Where a pass over [length] items stops when it resumes at [_at] with
  /// [budget] left and each item costs [cost]. It always reads one item.
  int _stop(int length, int budget, [int cost = 1]) =>
      min(length, _at + max(1, budget ~/ cost));

  /// Records that a pass over [length] items read up to [stop], and moves to
  /// the next pass once it has read them all. Returns what that cost.
  int _readTo(int stop, int length, [int cost = 1]) {
    final spent = (stop - _at) * cost;
    if (stop < length) {
      _at = stop;
    } else {
      _pass++;
      _at = 0;
    }
    return spent;
  }

  bool _isDeleted(String id, String channelId) =>
      (_unscopedCopy ?? _unscopedDeletedIds).contains(id) ||
      (_deletedCopies[channelId] ?? _deletedIdsByChannel[channelId])?.contains(
            id,
          ) ==
          true;

  static bool _isDeletion(NostrEvent event) =>
      event.kind == EventKind.deletion ||
      event.kind == EventKind.nip29DeleteEvent;

  Set<String> _followedRootIds() => followedRootIds;

  /// The deletions, first: every later pass leaves out what they removed.
  int _readDeletions(int budget) {
    final stop = _stop(events.length, budget);
    for (var i = _at; i < stop; i++) {
      final event = events[i];
      final channelId = event.channelId;
      final deletion = _responseDeletion(event, channelById, sinceByChannel);
      if (deletion == _ResponseDeletion.beforeWindow) {
        headDeletedIds.addAll(_deletionTargets(event));
      } else if (deletion == _ResponseDeletion.applied) {
        final targets = _deletionTargets(event);
        deletions.add(event);
        homeTargets.addAll(targets);
        batchDeletedIds.addAll(targets);
        _addUnreadTombstones(
          channelId == null
              ? _unscopedCopy ??= {..._unscopedDeletedIds}
              : _deletedCopies[channelId] ??= {
                  ...?_deletedIdsByChannel[channelId],
                },
          targets,
        );
      }
    }
    return _readTo(stop, events.length);
  }

  /// Saved pages, when they can be extended.
  int _readPages(int budget) {
    final length = savesPages ? events.length : 0;
    final stop = _stop(length, budget);
    for (var i = _at; i < stop; i++) {
      final event = events[i];
      final channelId = event.channelId;
      if (channelId == null || !channelById.containsKey(channelId)) continue;
      if (EventKind.channelMessageEventKinds.contains(event.kind)) {
        pageSizes.update(channelId, (n) => n + 1, ifAbsent: () => 1);
        if (!batchDeletedIds.contains(event.id) &&
            !headDeletedIds.contains(event.id) &&
            !_isDeleted(event.id, channelId)) {
          pageMessages.putIfAbsent(channelId, () => []).add(event);
        }
      } else if (_isDeletion(event)) {
        deletionCounts.update(channelId, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    return _readTo(stop, length);
  }

  /// Which posts count as unread. All events share the same follow choices.
  int _judgePosts(int budget) {
    final me = _me;
    final stop = _stop(events.length, budget, _judgedEventCost);
    for (var i = _at; i < stop; i++) {
      final event = events[i];
      if (!EventKind.channelMessageEventKinds.contains(event.kind)) continue;
      final channelId = event.channelId;
      if (channelId == null) continue;
      final channel = channelById[channelId];
      if (channel == null) continue;
      final readAt = readAtByChannel[channelId];
      // Read posts say nothing about whether the window hides an older
      // unread one.
      if (readAt == null || event.createdAt > readAt) {
        windowSizeByChannel.update(channelId, (n) => n + 1, ifAbsent: () => 1);
      }
      if (batchDeletedIds.contains(event.id) ||
          _isDeleted(event.id, channelId)) {
        continue;
      }
      activityCandidates.add(event);
      if (event.threadReference.rootId case final rootId?) {
        // Noting the channel a thread was last noted in changes nothing.
        if (_notedThreadChannel[rootId] != channelId) {
          _notedThreadChannel[rootId] = channelId;
          threadChannels.add((rootId, channelId));
        }
      }
      if (event.pubkey.toLowerCase() == me) continue;
      if (readAt != null && event.createdAt <= readAt) continue;
      if (!shouldNotifyForEvent(
        event,
        myPk,
        participatedRootIds: _participated,
        followedRootIds: followedRootIds,
        authoredRootIds: _authored,
        mutedRootIds: _unfollowedRootIdsIn(
          channel.isDm,
          mutedChannelIds.contains(channel.id),
          unfollowedRootIds,
        ),
        mutedChannelIds: mutedChannelIds,
        channelId: channel.id,
      )) {
        continue;
      }
      if (isQuietAgentMessage(event.tags)) {
        final oldest = oldestQuietByChannel[channelId];
        if (oldest == null || event.createdAt < oldest.createdAt) {
          oldestQuietByChannel[channelId] = event;
        }
        continue;
      }
      (recordsByChannel[channelId] ??= []).add(
        _observedUnread(
          channel,
          event,
          myPk,
          participatedRootIds: _participated,
          followedRootIds: _followedRootIds,
          authoredRootIds: _authored,
        ),
      );
      recordedAtByChannel[channelId] = max(
        recordedAtByChannel[channelId] ?? 0,
        event.createdAt,
      );
    }
    return _readTo(stop, events.length, _judgedEventCost);
  }

  /// The replies to look a thread root up for, but for the check that the
  /// root is not in the window. Most of a window is top-level posts, which
  /// have no root. The checks are independent, so they run cheapest first.
  int _findHomeReplies(int budget) {
    final me = _me;
    final stop = _stop(events.length, budget);
    for (var i = _at; i < stop; i++) {
      final event = events[i];
      final root = event.threadReference.rootId;
      if (root == null) continue;
      final channel = event.channelId;
      if (channel == null ||
          !channelById.containsKey(channel) ||
          event.createdAt <= (readAtByChannel[channel] ?? 0) ||
          !EventKind.channelMessageEventKinds.contains(event.kind) ||
          _authored.contains(root) ||
          _participated.contains(root) ||
          event.pubkey.toLowerCase() == me ||
          isQuietAgentMessage(event.tags)) {
        continue;
      }
      _repliesToCheck.add(event);
    }
    return _readTo(stop, events.length);
  }

  /// The window's IDs, collected only when a reply needs them.
  int _collectWindowIds(int budget) {
    final length = _repliesToCheck.isEmpty ? 0 : events.length;
    final stop = _stop(length, budget);
    for (var i = _at; i < stop; i++) {
      _windowIds.add(events[i].id);
    }
    return _readTo(stop, length);
  }

  int _dropRepliesToWindow(int budget) {
    final stop = _stop(_repliesToCheck.length, budget);
    for (var i = _at; i < stop; i++) {
      final event = _repliesToCheck[i];
      if (!_windowIds.contains(event.threadReference.rootId)) {
        homeReplies.add(event);
      }
    }
    return _readTo(stop, _repliesToCheck.length);
  }

  /// The posts that cannot be a channel's newest: as in
  /// [_ChannelActivity.authenticHeadIds], a post is left out when any chat's
  /// deletions name it. Each set of deletions is bounded, so a slice ends
  /// between two of them.
  int _collectSkippedIds(int budget) {
    final sets = _deletedSets ??= [
      batchDeletedIds,
      _unscopedCopy ?? _unscopedDeletedIds,
      for (final channelId in {
        ..._deletedIdsByChannel.keys,
        ..._deletedCopies.keys,
      })
        _deletedCopies[channelId] ?? _deletedIdsByChannel[channelId]!,
    ];
    var spent = 0;
    var i = _at;
    for (; i < sets.length && spent < budget; i++) {
      _skippedIds.addAll(sets[i]);
      spent += sets[i].length + 1;
    }
    _readTo(i, sets.length);
    return spent;
  }

  /// Each channel's newest surviving post, whose signature is then checked.
  int _offerActivityHeads(int budget) {
    final stop = _stop(activityCandidates.length, budget);
    for (var i = _at; i < stop; i++) {
      _ChannelActivity.offerHead(
        activityHeads,
        activityCandidates[i],
        _skippedIds,
      );
    }
    return _readTo(stop, activityCandidates.length);
  }
}

/// What an unread catch-up does with a deletion in its response.
enum _ResponseDeletion {
  /// Not a deletion the unread state applies.
  none,

  /// From before its channel's own window; see [_UnreadCatchUp]. It only
  /// reaches the Active head.
  beforeWindow,

  /// Applied to the unread state.
  applied,
}

_ResponseDeletion _responseDeletion(
  NostrEvent event,
  Map<String, Channel> channelById,
  Map<String, int> sinceByChannel,
) {
  if (event.kind != EventKind.deletion &&
      event.kind != EventKind.nip29DeleteEvent) {
    return _ResponseDeletion.none;
  }
  final channelId = event.channelId;
  // NIP-09 can omit `h`; a relay deletion cannot.
  if (channelId == null) {
    return event.kind == EventKind.deletion
        ? _ResponseDeletion.applied
        : _ResponseDeletion.none;
  }
  if (event.createdAt < (sinceByChannel[channelId] ?? 0)) {
    return _ResponseDeletion.beforeWindow;
  }
  return channelById.containsKey(channelId)
      ? _ResponseDeletion.applied
      : _ResponseDeletion.none;
}

/// The reader's own posts in an unread catch-up's response that none of the
/// deletions it applies names (the posts whose threads become the reader's),
/// and how many posts those deletions name.
///
/// One pass that reads each event's kind and author, so the catch-up can
/// save those threads in the turn the response lands, however large it is.
({List<NostrEvent> ownPosts, int deletedCount}) _ownPostsIn(
  List<NostrEvent> events,
  Map<String, Channel> channelById,
  Map<String, int> sinceByChannel,
  String myPk,
) {
  final me = myPk.toLowerCase();
  final own = <NostrEvent>[];
  Set<String>? deleted;
  for (final event in events) {
    if (EventKind.channelMessageEventKinds.contains(event.kind)) {
      if (event.pubkey.toLowerCase() == me) own.add(event);
    } else if (_responseDeletion(event, channelById, sinceByChannel) ==
        _ResponseDeletion.applied) {
      (deleted ??= {}).addAll(_deletionTargets(event));
    }
  }
  if (deleted != null) own.removeWhere((post) => deleted!.contains(post.id));
  return (ownPosts: own, deletedCount: deleted?.length ?? 0);
}

extension _CatchUpPauses on ChannelsNotifier {
  /// Lets the event loop run between two slices of [plan], which is told of
  /// the deletions applied meanwhile.
  Future<void> _pauseCatchUp(_CatchUpPlan plan) async {
    _pausedPlan = plan;
    try {
      await debugUnreadCatchUpPause();
    } finally {
      if (identical(_pausedPlan, plan)) _pausedPlan = null;
    }
  }
}

/// Whether the unread state applies [event] as a deletion. NIP-09 can omit
/// `h`; a relay deletion cannot.
bool _isUnreadDeletion(NostrEvent event) =>
    (event.kind == EventKind.deletion ||
        event.kind == EventKind.nip29DeleteEvent) &&
    (event.channelId != null || event.kind == EventKind.deletion);

/// Adds [targets] to the bounded tombstones [deleted], oldest out first.
void _addUnreadTombstones(Set<String> deleted, Set<String> targets) {
  deleted.addAll(targets);
  while (deleted.length > _unreadCatchUpLimit) {
    deleted.remove(deleted.first);
  }
}

Set<String> _deletionTargets(NostrEvent deletion) => {
  for (final tag in deletion.tags)
    if (tag.length >= 2 && tag[0] == 'e') tag[1],
};

/// What [event] in [channel] is recorded as when it counts as unread.
///
/// A counted quiet event ([countQuiet]) is only a backlog marker: it never
/// earns attention through its mentions or thread.
ObservedUnreadEvent _observedUnread(
  Channel channel,
  NostrEvent event,
  String myPk, {
  bool countQuiet = false,
  required Set<String> participatedRootIds,
  required Set<String> Function() followedRootIds,
  required Set<String> authoredRootIds,
}) {
  final isBroadcast = !countQuiet && _isBroadcastReply(event);
  final thread = event.threadReference;
  final isThreadedReply =
      !countQuiet && thread.parentId != null && !isBroadcast;
  // A reply also sent to the channel earns attention only in one of the
  // viewer's threads; elsewhere it is ordinary unread, like a top-level post.
  final isHighPriority =
      channel.isDm ||
      (!countQuiet &&
          (isHighPriorityEvent(event.tags, myPk) ||
              (isBroadcast &&
                  isInViewerThread(
                    thread.rootId,
                    participatedRootIds: participatedRootIds,
                    followedRootIds: followedRootIds(),
                    authoredRootIds: authoredRootIds,
                  ))));
  return makeObservedUnreadEvent(
    id: event.id,
    createdAt: event.createdAt,
    // A reply also sent to the channel is kept without its thread root.
    rootId: countQuiet || isBroadcast ? null : thread.rootId,
    highPriority: isHighPriority,
    channelType: channel.channelType,
    isThreadedReply: isThreadedReply,
    isBroadcast: isBroadcast,
    // Activity lists DM messages, mentions and the thread replies that
    // earn attention, including replies also sent to the channel, which
    // earn it only here. Ordinary channel traffic and quiet backlog
    // markers stay out.
    recapEvent: countQuiet ? null : event,
    activityEvent:
        !countQuiet && (channel.isDm || isThreadedReply || isHighPriority)
        ? event
        : null,
  );
}
