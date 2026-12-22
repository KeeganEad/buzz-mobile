// The notifier's own ref and state, used from its library-private extension.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of 'channels_provider.dart';

/// Whether the viewer follows a thread, for the Follow and Unfollow labels.
extension ChannelThreadFollowState on ChannelsNotifier {
  /// True for an explicit follow, or, without an explicit unfollow, a thread
  /// the viewer started or replied in: the same threads whose replies count
  /// as the viewer's (see [shouldNotifyForEvent]).
  ///
  /// In an unmuted DM every reply reaches Activity whatever the follow
  /// state, and a Solo chat takes no thread replies, so only an explicit
  /// follow counts there; otherwise Unfollow would be offered for a choice
  /// that changes nothing.
  bool followsThread(String rootId, {required String? channelId}) {
    final follows = ref.read(threadFollowsProvider);
    if (follows.unfollowedRootIds.contains(rootId)) return false;
    final channel = channelId == null ? null : channelById(channelId);
    if (channel != null &&
        (channel.isSolo ||
            (channel.isDm &&
                !mutedChannelIdsOf(
                  ref.read(channelMutesProvider),
                ).contains(channel.id)))) {
      return follows.followedRootIds.contains(rootId);
    }
    return isInViewerThread(
      rootId,
      participatedRootIds: _participatedRootIds,
      followedRootIds: follows.followedRootIds,
      authoredRootIds: _authoredRootIds,
    );
  }
}

/// Synced thread follow choices in unread admission and re-evaluation.
extension _ChannelThreadFollows on ChannelsNotifier {
  Set<String> _followedRootIds() =>
      ref.read(threadFollowsProvider).followedRootIds;

  Set<String> _unfollowedRootIds() =>
      ref.read(threadFollowsProvider).unfollowedRootIds;

  /// The unfollowed threads that quiet replies in [channelId]. A DM's replies
  /// are read like messages, so an unfollow quiets them only while the DM is
  /// muted, as on desktop.
  Set<String> _unfollowedRootIdsIn(
    bool isDm,
    bool muted,
    Set<String> unfollowed,
  ) => isDm && !muted ? const {} : unfollowed;

  void _publishParticipation(String viewer) => ref
      .read(threadParticipationProvider)
      .publish(viewer, _participatedRootIds);

  /// Records the user's own thread interest and the thread's channel.
  void _noteThreadEvent(NostrEvent event, String channelId, String? myPk) {
    if (myPk != null &&
        event.pubkey.toLowerCase() == myPk.toLowerCase() &&
        _addSelfThreadInterest(event)) {
      _writeThreadInterestStores(myPk);
    }
    _noteThreadChannel(event, channelId);
  }

  void _noteThreadChannel(NostrEvent event, String channelId) {
    if (event.threadReference.rootId case final rootId?) {
      ref
          .read(threadFollowsProvider.notifier)
          .noteThreadChannel(rootId, channelId);
    }
  }

  /// Re-evaluates retained unread state when follow choices change. It
  /// starts once the channel list has loaded, so it never builds read state
  /// ahead of the community it belongs to.
  void _listenThreadFollows() {
    ref.listen(threadFollowsProvider, _onThreadFollowsChanged);
    ref.listen(channelMutesProvider.select(_mutedChannelKey), (previous, next) {
      if (previous == null) return;
      final before = previous.split(',').toSet();
      final after = next.split(',').toSet();
      final changed = before.difference(after).union(after.difference(before))
        ..remove('');
      if (changed.isEmpty) return;
      // While muted, Home can skip posts newer than an exhausted cursor.
      // Keep the cutoff but invalidate only that channel's recovered pages.
      for (final id in changed.where(after.contains)) {
        final old = _discardedWhileMuted[id];
        if (old != null) _discardedWhileMuted[id] = _Discard(old.through);
      }
      changed.forEach(_observedUnreadRevisions.touch);
      state = state.whenData((channels) => List<Channel>.of(channels));
    });
  }

  static String _mutedChannelKey(ChannelMutesState mutes) =>
      (mutedChannelIdsOf(mutes).toList()..sort()).join(',');

  bool _admits(
    NostrEvent event,
    String channelId,
    String myPk,
    Set<String> muted,
    Set<String> followed,
    Set<String> unfollowed, {
    required bool isDm,
  }) => shouldNotifyForEvent(
    event,
    myPk,
    participatedRootIds: _participatedRootIds,
    followedRootIds: followed,
    authoredRootIds: _authoredRootIds,
    mutedRootIds: _unfollowedRootIdsIn(
      isDm,
      muted.contains(channelId),
      unfollowed,
    ),
    mutedChannelIds: muted,
    channelId: channelId,
  );

  /// The rules every reader of retained evidence judges it by.
  _UnreadAdmissionRules _admissionRules() {
    final follows = ref.read(threadFollowsProvider);
    final myPk = ref.read(myPubkeyProvider);
    final muted = mutedChannelIdsOf(ref.read(channelMutesProvider));
    return (
      myPk: myPk,
      muted: muted,
      followed: follows.followedRootIds,
      unfollowed: follows.unfollowedRootIds,
      version: _admissionVersion.of(
        myPk,
        muted,
        follows.followedRootIds,
        follows.unfollowedRootIds,
      ),
    );
  }

  /// [observedUnreadEventsByChannel], filtered per channel only when read,
  /// behind the highlights memo.
  ObservedUnreadSnapshot _observedSnapshot({bool includeRestored = false}) {
    final rules = _admissionRules();
    // Which chats are DMs, worked out once per snapshot and only when a
    // channel needs judging.
    Set<String>? dms;
    bool isDm(String channelId) => (dms ??= {
      for (final channel in [
        ...?state.value,
        ...ref.read(_openedAheadProvider).values,
      ])
        if (channel.isDm) channel.id,
    }).contains(channelId);
    final live = _observedUnreadEventsByChannel;
    return ObservedUnreadSnapshot(
      includeRestored ? {..._restoredMarkers, ...live} : live,
      _observedUnreadRevisions.of,
      admit: (id, events) {
        final markers = includeRestored ? _restoredMarkers[id] : null;
        final viewer = rules.myPk;
        final filter = rules.unfollowed.isNotEmpty || rules.muted.contains(id);
        if (markers != null) {
          // Keep the memo for actual messages independent of the display view.
          final all = {...markers, ...?live[id]};
          return viewer == null || !filter
              ? all
              : _judgeObserved(id, all, rules, viewer, isDm(id));
        }
        return viewer == null || !filter
            ? events
            : _admittedObserved(id, events, rules, isDm: isDm(id));
      },
    );
  }

  /// The retained evidence in [channelId] that the current mutes and thread
  /// follows admit (see [shouldNotifyForEvent]). A mute or unfollow drops
  /// nothing, so undoing it brings the unread state back; the row, Unreads,
  /// the badge and Activity all read through here instead. Markers that
  /// carry no event were admitted when they arrived and stay. An unmuted DM
  /// is never filtered, as on main and desktop. Each channel's outcome is
  /// reused until its events or the rules change.
  Map<String, ObservedUnreadEvent> _admittedObserved(
    String channelId,
    Map<String, ObservedUnreadEvent> events,
    _UnreadAdmissionRules rules, {
    required bool isDm,
  }) {
    final myPk = rules.myPk;
    final muted = rules.muted.contains(channelId);
    if (myPk == null || (!muted && (isDm || rules.unfollowed.isEmpty))) {
      return events;
    }
    final key = (
      revision: _observedUnreadRevisions.of(channelId),
      rules: rules.version,
      participated: _participatedRootIds.length,
      authored: _authoredRootIds.length,
      isDm: isDm,
    );
    // Dropped with the channel's evidence (see ObservedUnreadRevisions).
    final cache = _observedUnreadRevisions.derived;
    final cached = cache[channelId];
    if (cached is _AdmittedEntry &&
        cached.key == key &&
        identical(cached.participatedSet, _participatedRootIds) &&
        identical(cached.authoredSet, _authoredRootIds)) {
      return cached.admitted;
    }
    final admitted = _judgeObserved(channelId, events, rules, myPk, isDm);
    cache[channelId] = _AdmittedEntry(
      key,
      _participatedRootIds,
      _authoredRootIds,
      admitted,
    );
    return admitted;
  }

  Map<String, ObservedUnreadEvent> _judgeObserved(
    String channelId,
    Map<String, ObservedUnreadEvent> events,
    _UnreadAdmissionRules rules,
    String myPk,
    bool isDm,
  ) {
    final muted = rules.muted.contains(channelId);
    bool keeps(ObservedUnreadEvent observed) {
      final event = observed.activityEvent ?? observed.recapEvent;
      if (observed.restored) {
        if (observed.restoredBypassesMute!) return true;
        if ((!isDm || muted) && rules.unfollowed.contains(observed.rootId)) {
          return false;
        }
        return !muted ||
            isInViewerThread(
              observed.rootId,
              participatedRootIds: _participatedRootIds,
              followedRootIds: rules.followed,
              authoredRootIds: _authoredRootIds,
            );
      }
      return event == null ||
          (!muted &&
              !rules.unfollowed.contains(event.threadReference.rootId)) ||
          _admits(
            event,
            channelId,
            myPk,
            rules.muted,
            rules.followed,
            rules.unfollowed,
            isDm: isDm,
          );
    }

    // Copies only when something is left out.
    if (events.values.every(keeps)) return events;
    return {
      for (final MapEntry(key: id, value: observed) in events.entries)
        if (keeps(observed)) id: observed,
    };
  }

  /// Re-evaluates retained unread evidence after merged follow choices
  /// change, from this device or another. An unfollowed thread's replies stop
  /// counting where they are read (in a DM only while it is muted); mentions
  /// and broadcasts still count, and following again brings them back. A
  /// thread newly followed, or back to automatic, can count replies that were
  /// never retained, so those threads' channels catch up again over their
  /// whole window.
  /// No read frontier moves either way.
  void _onThreadFollowsChanged(
    ThreadFollowsState? previous,
    ThreadFollowsState next,
  ) {
    final unfollowed = next.unfollowedRootIds.difference(
      previous?.unfollowedRootIds ?? const {},
    );
    final widened = {
      ...next.followedRootIds.difference(previous?.followedRootIds ?? const {}),
      ...(previous?.unfollowedRootIds ?? const <String>{}).difference(
        next.unfollowedRootIds,
      ),
    };
    // A follow dropped back to automatic narrows a muted DM like an unfollow.
    final unfollowedOrDropped = {
      ...unfollowed,
      ...(previous?.followedRootIds ?? const <String>{}).difference(
        next.followedRootIds,
      ),
    };
    if (unfollowedOrDropped.isEmpty && widened.isEmpty) return;
    // Only channels holding a reply in a changed thread read differently.
    final changedRoots = {...unfollowedOrDropped, ...widened};
    for (final MapEntry(key: channelId, value: events)
        in _observedUnreadEventsByChannel.entries) {
      if (events.values.any((observed) {
        final event = observed.activityEvent ?? observed.recapEvent;

        return event != null &&
            changedRoots.contains(event.threadReference.rootId);
      })) {
        _observedUnreadRevisions.touch(channelId);
      }
    }
    // Decided: only an older follow without a channel can affect all windows.
    for (final root in changedRoots) {
      final id = next.channelByRoot[root] ?? previous?.channelByRoot[root];
      if (id == null) {
        _discardedWhileMuted.updateAll((_, old) => _Discard(old.through));
        break;
      }
      final old = _discardedWhileMuted[id];
      if (old != null) _discardedWhileMuted[id] = _Discard(old.through);
    }
    for (final entry in _restoredMarkers.entries) {
      if (entry.value.values.any(
        (marker) => changedRoots.contains(marker.rootId),
      )) {
        _observedUnreadRevisions.touch(entry.key);
      }
    }
    if (widened.isNotEmpty) {
      _followRevision++;
      // Only the widened threads' channels catch up again; a root whose
      // channel is unknown could be in any of them.
      final widenedChannels = {
        for (final rootId in widened)
          next.channelByRoot[rootId] ?? previous?.channelByRoot[rootId],
      };
      if (widenedChannels.contains(null)) {
        _unreadCaughtUpByChannel.clear();
      } else {
        widenedChannels.forEach(_unreadCaughtUpByChannel.remove);
      }
      unawaited(_refreshInBackground(queueIfBusy: true));
    }
    state = state.whenData((channels) => List<Channel>.of(channels));
  }
}

/// Unread admission for surfaces that read events outside the channel list.
extension UnreadAdmission on ChannelsNotifier {
  /// The judged evidence cached for [channelId], to show when it is reused.
  @visibleForTesting
  Object? admittedCacheEntry(String channelId) =>
      _observedUnreadRevisions.derived[channelId];

  /// Whether [event] in [channelId] counts as unread under the current mutes
  /// and thread follows, as it would if the channel list received it now.
  /// Pass [isDm] for a conversation the channel list doesn't hold, such as
  /// a hidden DM.
  /// Pass [muted] when judging many events at once, so the muted set is
  /// worked out once. Reads the rules directly: no cache, so no version.
  bool admitsUnread(
    NostrEvent event,
    String channelId, {
    bool? isDm,
    Set<String>? muted,
  }) {
    final myPk = ref.read(myPubkeyProvider);
    if (myPk == null) return true;
    final follows = ref.read(threadFollowsProvider);
    return _admits(
      event,
      channelId,
      myPk,
      muted ?? mutedChannelIdsOf(ref.read(channelMutesProvider)),
      follows.followedRootIds,
      follows.unfollowedRootIds,
      isDm: isDm ?? channelById(channelId)?.isDm ?? false,
    );
  }
}

typedef _UnreadAdmissionRules = ({
  String? myPk,
  Set<String> muted,
  Set<String> followed,
  Set<String> unfollowed,
  int version,
});

/// Numbers the admission rules by value: the number changes only when the
/// reader, the muted chats or the followed or unfollowed threads change, not
/// whenever their providers rebuild (a read mark rebuilds thread follows).
class _AdmissionVersion {
  int _version = 0;
  (String?, Set<String>, Set<String>, Set<String>)? _last;

  int of(
    String? myPk,
    Set<String> muted,
    Set<String> followed,
    Set<String> unfollowed,
  ) {
    final last = _last;
    if (last == null ||
        last.$1 != myPk ||
        !setEquals(last.$2, muted) ||
        !setEquals(last.$3, followed) ||
        !setEquals(last.$4, unfollowed)) {
      _version++;
    }
    // Kept even when equal, so the next read with these same sets stops at
    // setEquals' identity check instead of walking them again.
    _last = (myPk, muted, followed, unfollowed);
    return _version;
  }
}

/// A class, not a record, so reading it back from the untyped cache is a
/// plain type check.
final class _AdmittedEntry {
  _AdmittedEntry(
    this.key,
    this.participatedSet,
    this.authoredSet,
    this.admitted,
  );

  final ({int revision, int rules, int participated, int authored, bool isDm})
  key;
  final Set<String> participatedSet;
  final Set<String> authoredSet;
  final Map<String, ObservedUnreadEvent> admitted;
}

/// The user's own thread interest (threads they started or replied in),
/// saved per identity on this phone.
extension _ThreadInterestStores on ChannelsNotifier {
  void _loadThreadInterestStores(String pubkey) {
    final normalizedPubkey = pubkey.toLowerCase();
    if (_threadInterestPubkey == normalizedPubkey) return;
    _threadInterestPubkey = normalizedPubkey;
    try {
      final prefs = ref.read(savedPrefsProvider);
      _participatedRootIds = _readRootIdSet(
        prefs.getString('$_participatedRootIdsPrefix:$normalizedPubkey'),
      );
      _authoredRootIds = _readRootIdSet(
        prefs.getString('$_authoredRootIdsPrefix:$normalizedPubkey'),
      );
    } catch (_) {
      _participatedRootIds = {};
      _authoredRootIds = {};
    }
    _publishParticipation(normalizedPubkey);
  }

  /// Adds [event]'s thread to the in-memory interest sets; true when new.
  /// Callers persist with [_writeThreadInterestStores], once per batch: each
  /// write re-encodes both whole sets on the main thread.
  bool _addSelfThreadInterest(NostrEvent event) {
    final ref = event.threadReference;
    final target = ref.rootId != null ? _participatedRootIds : _authoredRootIds;
    return target.add(ref.rootId ?? event.id);
  }

  void _writeThreadInterestStores(String pubkey) {
    final normalizedPubkey = pubkey.toLowerCase();
    _publishParticipation(normalizedPubkey);
    try {
      final prefs = ref.read(savedPrefsProvider);
      prefs.setString(
        '$_participatedRootIdsPrefix:$normalizedPubkey',
        _encodeRootIdSet(_participatedRootIds),
      );
      prefs.setString(
        '$_authoredRootIdsPrefix:$normalizedPubkey',
        _encodeRootIdSet(_authoredRootIds),
      );
    } catch (_) {
      // Ignore storage failures; in-memory interest still works this session.
    }
  }
}
