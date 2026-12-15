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

  /// The writer pool's answer: its kind:39000 [event] for the channel, or
  /// none once the channel is deleted.
  factory _ConfirmedEdit.fromWriter(NostrEvent? event) {
    if (event == null) {
      return _ConfirmedEdit(deleted: true, archivedAt: DateTime.now());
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
      writer: event,
    );
  }

  final String? name;
  final String? description;
  final bool? archived;
  final bool deleted;

  /// Shown as the archive time when the list has none.
  final DateTime archivedAt;

  /// The writer pool's kind:39000 these values come from, or null while an
  /// accepted edit hasn't been read back from the writer yet.
  final NostrEvent? writer;

  /// This record with [later]'s accepted fields on top, waiting for the
  /// writer again.
  _ConfirmedEdit then(_ConfirmedEdit later) => _ConfirmedEdit(
    name: later.name ?? name,
    description: later.description ?? description,
    archived: later.archived ?? archived,
    deleted: deleted || later.deleted,
    archivedAt: later.archivedAt,
  );

  /// Whether the listed revision [seen] has caught up with the writer's
  /// answer: the same revision or a newer one. Without a writer answer
  /// nothing has caught up: an Undo's value can match the revision from
  /// before its archive.
  bool caughtUpBy(NostrEvent? seen) => switch ((writer, seen)) {
    (final writer?, final seen?) =>
      seen.id == writer.id || seen.createdAt > writer.createdAt,
    _ => false,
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
/// laid over every list this notifier holds. Each list read settles the
/// records against the revisions its list shows (member reads and the held
/// directory): a record is dropped once that revision has caught up with the
/// writer's answer, or once no row can show it. Records still behind are
/// then read from the writer pool in one batch, without holding the list,
/// and take its values (the edit itself, or a newer change
/// from elsewhere), so a lagging replica can't bring an old value back.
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
    // The saved directory forgets a deleted open channel, so it stays gone
    // after a relaunch.
    if (deleted) _forgetDirectoryChannel(channelId);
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

  /// Settles the records against a list read: [memberMetas] is its
  /// kind:39000 for the member channels [memberIds], and the held directory
  /// is the list's other source. Then asks the writer pool, in one read,
  /// about every remaining record that is a member channel's or has no
  /// writer answer yet.
  ///
  /// A deleted record never goes to the writer: it hides the row until
  /// neither source lists it. A record the listed revision caught up with, or
  /// one no row can show, is dropped. A directory row whose writer answer is
  /// known keeps it until a directory read catches up.
  void _settleConfirmedEdits(
    RelaySessionNotifier session,
    Set<String> memberIds,
    List<NostrEvent> memberMetas,
  ) {
    if (_confirmedEdits.isEmpty) return;
    final listed = {
      for (final event in _latestChannelEvents([
        ...memberMetas,
        ..._directoryMetas,
      ], kind: 39000))
        ?event.getTagValue('d'): event,
    };
    final ask = <String, _ConfirmedEdit>{};
    _confirmedEdits.removeWhere((id, edit) {
      final seen = listed[id];
      if (edit.deleted) return seen == null;
      if (seen == null && !memberIds.contains(id)) return true;
      if (edit.caughtUpBy(seen)) return true;
      final needsWriter = edit.writer == null || memberIds.contains(id);
      if (needsWriter && !_editsAtWriter.contains(edit)) ask[id] = edit;
      return false;
    });
    if (ask.isNotEmpty) unawaited(_readEditsFromWriter(session, ask));
  }

  /// Reads [ask]'s channels from the writer pool and gives each record still
  /// in place the writer's values. A record replaced since (a later edit, or
  /// a scope switch) is left alone. A failed read leaves the records for the
  /// next list read.
  Future<void> _readEditsFromWriter(
    RelaySessionNotifier session,
    Map<String, _ConfirmedEdit> ask,
  ) async {
    _editsAtWriter.addAll(ask.values);
    final List<NostrEvent> events;
    try {
      events = await session.queryRelay([
        NostrFilter(
          kinds: const [39000],
          tags: {'#d': ask.keys.toList()},
          limit: ask.length,
          extensions: const {'consistency': 'strong'},
        ),
      ]);
    } catch (error) {
      debugPrint('[ChannelsNotifier] writer read for own edits failed: $error');
      return;
    } finally {
      _editsAtWriter.removeAll(ask.values);
    }
    if (!_lifecycleRef.mounted) return;
    final writerById = {
      for (final event in _latestChannelEvents(events, kind: 39000))
        ?event.getTagValue('d'): event,
    };
    var changed = false;
    for (final MapEntry(key: id, value: edit) in ask.entries) {
      if (!identical(_confirmedEdits[id], edit)) continue;
      _confirmedEdits[id] = _ConfirmedEdit.fromWriter(writerById[id]);
      changed = true;
    }
    if (changed) _listState = _listState;
  }
}
