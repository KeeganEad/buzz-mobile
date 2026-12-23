part of 'channels_provider.dart';

extension _CatchUpPages on ChannelsNotifier {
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
  void _extendSavedPages(
    List<NostrEvent> events,
    Map<String, Channel> channelById,
    Map<String, int> sinceByChannel,
    Set<String> failedChannelIds,
    int sentAt,
    SavedMessageScope? scopeAtStart,
    Set<String> deletedIds,
    Set<String> members,
  ) {
    // The identity the response belongs to, not whichever is active now.
    final scope = _lifecycleRef.read(savedMessageScopeProvider);
    if (scope == null || scope != scopeAtStart) return;
    final coverage = _lifecycleRef.read(_catchUpCoverageProvider);
    coverage.removeWhere((id, _) => !members.contains(id));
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
    final pending = <String, _CatchUpCoverage>{};
    for (final channelId in channelById.keys) {
      final window = messages[channelId] ?? const <NostrEvent>[];
      final previous = coverage.remove(channelId);
      if (failedChannelIds.contains(channelId) ||
          window.length >= _unreadCatchUpLimit ||
          (deletionCounts[channelId] ?? 0) >= _unreadCatchUpLimit) {
        continue;
      }
      final since = sinceByChannel[channelId]!;
      final from =
          previous != null &&
              since <= previous.sentAt - relayCrossDeviceSkewSeconds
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
}
