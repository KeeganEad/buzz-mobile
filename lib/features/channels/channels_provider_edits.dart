part of 'channels_provider.dart';

/// How long after this client's own accepted edit list reads go to the
/// relay's writer pool. Replicas lag it by up to about a second; the window
/// also covers the list read the edit's own notice schedules about two
/// seconds after the OK.
const _ownEditReadWindow = Duration(seconds: 5);

/// Read-your-writes for this client's own renames, description changes,
/// archives and deletes.
///
/// The relay sends OK once the edit is on its writer pool, but ordinary list
/// reads may be served by a replica that lags it. So an accepted edit is
/// written straight into the list, and for [_ownEditReadWindow] after it the
/// list's channel metadata is read with `consistency: strong` in place of the
/// replica read, so a lagging replica can't bring the old value back. A
/// failed writer read falls back to the replica read.
extension ChannelsNotifierEdits on ChannelsNotifier {
  /// Shows an edit the relay accepted for [channelId] in the list at once.
  /// Fields left null keep their listed values.
  void noteConfirmedEdit(
    String channelId, {
    String? name,
    String? description,
    bool? archived,
    bool deleted = false,
  }) {
    final now = _lifecycleRef.read(channelDirectoryClockProvider)();
    _ownEditReadsUntil = now.add(_ownEditReadWindow);
    // The saved directory forgets a deleted open channel, so it stays gone
    // after a relaunch.
    if (deleted) _forgetDirectoryChannel(channelId);
    final channels = _listState.value;
    if (channels == null || !channels.any((c) => c.id == channelId)) return;
    _listState = _listState.whenData(
      (_) => [
        for (final channel in channels)
          if (channel.id != channelId)
            channel
          else if (!deleted)
            channel.copyWith(
              name: name,
              description: description,
              archivedAt: switch (archived) {
                true => channel.archivedAt ?? now,
                false => null,
                null => channel.archivedAt,
              },
            ),
      ],
    );
  }

  /// Whether list reads go to the writer pool, shortly after an own edit.
  bool get _readsFromWriter {
    final until = _ownEditReadsUntil;
    return until != null &&
        _lifecycleRef.read(channelDirectoryClockProvider)().isBefore(until);
  }

  /// The kind:39000 metadata for the member channels [ids]: from the writer
  /// pool shortly after an own edit, otherwise (or when that read fails) from
  /// the ordinary replica read.
  Future<List<NostrEvent>> _fetchMemberMetas(
    RelaySessionNotifier session,
    List<String> ids,
  ) async {
    if (ids.isEmpty) return const [];
    if (_readsFromWriter) {
      // The same filter as the replica read; only the relay's HTTP query path
      // honors `consistency`.
      try {
        return await session.queryRelay([
          NostrFilter(
            kinds: const [39000],
            tags: {'#d': ids},
            limit: ids.length,
            extensions: const {'consistency': 'strong'},
          ),
        ]);
      } catch (error) {
        debugPrint('[ChannelsNotifier] writer metadata read failed: $error');
      }
    }
    return session.fetchHistory(NostrFilters.channelMetadata(ids));
  }
}
