part of 'channels_provider.dart';

/// What one conversation shows after this client's accepted edits. A null
/// field was left alone.
@immutable
final class _ConfirmedEdit {
  const _ConfirmedEdit({
    this.name,
    this.description,
    this.archived,
    this.deleted = false,
    required this.archivedAt,
    this.writer,
  });

  /// The writer pool's answer: its kind:39000 [event] for the channel, or no
  /// event once the channel is deleted.
  factory _ConfirmedEdit.fromWriter(NostrEvent? event) {
    if (event == null) {
      return _ConfirmedEdit(
        deleted: true,
        archivedAt: DateTime.now(),
        writer: (event: null),
      );
    }
    final data = ChannelData.fromEvent(event);
    return _ConfirmedEdit(
      name: data.name,
      description: data.description,
      archived: data.isArchived,
      archivedAt: DateTime.fromMillisecondsSinceEpoch(
        event.createdAt * 1000,
        isUtc: true,
      ),
      writer: (event: event),
    );
  }

  final String? name;
  final String? description;
  final bool? archived;
  final bool deleted;

  /// Shown as the archive time when the list has none.
  final DateTime archivedAt;

  /// The writer pool's answer these values come from, or null while an
  /// accepted edit hasn't been read back from the writer yet.
  final ({NostrEvent? event})? writer;

  /// This record with [later]'s accepted fields on top, waiting for the
  /// writer again.
  _ConfirmedEdit then(_ConfirmedEdit later) => _ConfirmedEdit(
    name: later.name ?? name,
    description: later.description ?? description,
    archived: later.archived ?? archived,
    deleted: deleted || later.deleted,
    archivedAt: later.archivedAt,
  );

  /// Whether a replica answer [seen] for the channel has caught up with the
  /// writer's answer: the same revision, a newer one, or for a deleted
  /// channel none at all. Without a writer answer nothing has caught up: an
  /// Undo's value can match the revision from before its archive.
  bool caughtUpBy(NostrEvent? seen) => switch (writer) {
    null => false,
    (event: null) => seen == null,
    (event: final event?) =>
      seen != null && (seen.id == event.id || seen.createdAt > event.createdAt),
  };

  /// [channel] with these values, the same object when it already has them,
  /// or null when the edit deleted it.
  Channel? applyTo(Channel channel) {
    if (deleted) return null;
    final archivedAt = switch (archived) {
      true => channel.archivedAt ?? this.archivedAt,
      false => null,
      null => channel.archivedAt,
    };
    if ((name ?? channel.name) == channel.name &&
        (description ?? channel.description) == channel.description &&
        archivedAt == channel.archivedAt) {
      return channel;
    }
    return channel.copyWith(
      name: name,
      description: description,
      archivedAt: archivedAt,
    );
  }
}

/// Read-your-writes for this client's own renames, description changes,
/// archives and deletes.
///
/// The relay sends OK once the edit is on its writer pool, but list reads may
/// be served by a replica that lags it. So each accepted edit is recorded and
/// laid over every list this notifier holds. A list read that finds a record
/// asks the writer pool for that conversation's metadata, and the writer's
/// answer (the edit itself, or a newer change from elsewhere) replaces the
/// record's values. The record is dropped once a replica answer has caught
/// up with that writer answer, so a lagging replica can't bring an old value
/// back in between.
extension ChannelsNotifierEdits on ChannelsNotifier {
  /// Records an edit the relay accepted for [channelId] and shows it at once.
  /// Fields left null keep any earlier accepted edit's values.
  void noteConfirmedEdit(
    String channelId, {
    String? name,
    String? description,
    bool? archived,
    bool deleted = false,
  }) {
    final edit = _ConfirmedEdit(
      name: name,
      description: description,
      archived: archived,
      deleted: deleted,
      archivedAt: DateTime.now(),
    );
    _confirmedEdits[channelId] = _confirmedEdits[channelId]?.then(edit) ?? edit;
    // The setter lays the record over the list.
    _listState = _listState;
  }

  /// [channels] with every recorded edit applied, the same list when none
  /// changes it.
  List<Channel> _applyConfirmedEdits(List<Channel> channels) {
    if (_confirmedEdits.isEmpty) return channels;
    List<Channel>? changed;
    for (final (index, channel) in channels.indexed) {
      final shown = switch (_confirmedEdits[channel.id]) {
        final edit? => edit.applyTo(channel),
        null => channel,
      };
      if (changed == null && identical(shown, channel)) continue;
      changed ??= channels.sublist(0, index);
      if (shown != null) changed.add(shown);
    }
    return changed ?? channels;
  }

  AsyncValue<List<Channel>> _withConfirmedEdits(
    AsyncValue<List<Channel>> value,
  ) {
    final channels = value.value;
    if (channels == null || _confirmedEdits.isEmpty) return value;
    final shown = _applyConfirmedEdits(channels);
    if (identical(shown, channels)) return value;
    return value.whenData((_) => shown);
  }

  /// Kind:39000 metadata for the member channels [ids], from a replica.
  ///
  /// For each recorded edit the replica hasn't caught up with, the channel's
  /// metadata comes from the writer pool instead. What the read learns about
  /// the records is noted on [fence] for [_installEditUpdates]. A failed
  /// writer read leaves those records as they were and keeps the replica's
  /// metadata, so the rest of the list read still lands.
  Future<List<NostrEvent>> _readMemberMetas(
    _ChannelRefreshFence fence,
    RelaySessionNotifier session,
    List<String> ids,
  ) async {
    final metas = ids.isEmpty
        ? const <NostrEvent>[]
        : await session.fetchHistory(NostrFilters.channelMetadata(ids));
    if (_confirmedEdits.isEmpty || !fence.isNewest) return metas;
    final seen = {
      for (final event in _latestChannelEvents(metas, kind: 39000))
        ?event.getTagValue('d'): event,
    };
    final behind = <String, _ConfirmedEdit>{};
    for (final MapEntry(key: id, value: edit) in _confirmedEdits.entries) {
      if (edit.caughtUpBy(seen[id])) {
        fence.editUpdates[id] = (edit, null);
      } else {
        behind[id] = edit;
      }
    }
    if (behind.isEmpty) return metas;
    final List<NostrEvent> fromWriter;
    try {
      fromWriter = await session.queryRelay([
        NostrFilter(
          kinds: const [39000],
          tags: {'#d': behind.keys.toList()},
          limit: behind.length,
          extensions: const {'consistency': 'strong'},
        ),
      ]);
    } catch (error) {
      debugPrint('[ChannelsNotifier] writer read for own edits failed: $error');
      return metas;
    }
    final writerById = {
      for (final event in _latestChannelEvents(fromWriter, kind: 39000))
        ?event.getTagValue('d'): event,
    };
    for (final MapEntry(key: id, value: edit) in behind.entries) {
      fence.editUpdates[id] = (edit, _ConfirmedEdit.fromWriter(writerById[id]));
    }
    final members = ids.toSet();
    return [
      for (final event in metas)
        if (!behind.containsKey(event.getTagValue('d'))) event,
      for (final MapEntry(key: id, value: event) in writerById.entries)
        if (members.contains(id)) event,
    ];
  }

  /// Applies what [fence]'s read learned about the records, once its list is
  /// about to be installed: a record a replica caught up with is dropped, and
  /// one read from the writer takes the writer's values. A record replaced
  /// since (a later edit accepted while the read was out) stays as it is.
  void _installEditUpdates(_ChannelRefreshFence fence) {
    for (final MapEntry(key: id, value: (read, next))
        in fence.editUpdates.entries) {
      if (!identical(_confirmedEdits[id], read)) continue;
      if (next == null) {
        _confirmedEdits.remove(id);
      } else {
        _confirmedEdits[id] = next;
      }
    }
  }
}
