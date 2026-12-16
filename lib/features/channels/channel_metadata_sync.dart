part of 'channels_provider.dart';

/// Keeps the list and the saved directory in step with the shared channel
/// values ([ChannelMetadataValues]): real relay revisions only, the newest
/// one winning, and a deleted channel forgotten.
///
/// Lives in this part file because `channels_provider.dart` and
/// `channel_directory.dart` sit against the 1200-line file ceiling enforced
/// by `just file-size-check`.
extension _ChannelsNotifierMetadata on ChannelsNotifier {
  /// Shows changed shared values in the list itself, for its readers that
  /// don't go through [listedChannelsProvider].
  void _showValues(Map<String, ChannelMetadataValue> values) {
    if (_listState case AsyncData(value: final channels)) {
      final shown = [
        for (final channel in channels)
          values[channel.id]?.applyTo(channel) ?? channel,
      ];
      if (shown.indexed.any((e) => !identical(e.$2, channels[e.$1]))) {
        _listState = AsyncData(shown);
      }
    }
  }

  /// Installs a read of the whole directory as this scope's directory. A
  /// held revision newer than the read's, of a channel the read still
  /// serves, stays, so a lagging read can't save an older one.
  void _installFullRead(_DirectoryRead read, String scope) {
    final held = {
      for (final event in _directoryMetas) ?event.getTagValue('d'): event,
    };
    _installDirectory(
      [
        for (final event in read.metas)
          if (held[event.getTagValue('d')] case final heldEvent?
              when isNewerChannelRevision(
                channelRevisionOf(heldEvent),
                channelRevisionOf(event),
              ))
            heldEvent
          else
            event,
      ],
      scope,
      readStartedAt: read.startedAt,
      full: true,
    );
  }

  /// Takes the member read's newer revisions [memberMetas] of channels the
  /// held directory lists into it, so a channel left after a rename keeps
  /// its new name until the next directory read.
  void _takeNewerDirectoryRevisions(
    List<NostrEvent> memberMetas,
    String scope,
  ) {
    if (_savedDirectory.scope != scope) return;
    final held = {
      for (final event in _directoryMetas) ?event.getTagValue('d'): event,
    };
    final newer = [
      for (final event in memberMetas)
        if (held[event.getTagValue('d')] case final heldEvent?
            when isNewerChannelRevision(
              channelRevisionOf(event),
              channelRevisionOf(heldEvent),
            ))
          event,
    ];
    if (newer.isEmpty) return;
    _installDirectory([..._directoryMetas, ...newer], scope);
  }

  /// Drops [channelId] from the held directory and from the list's unjoined
  /// channels, as when opening it finds the relay no longer serves it.
  void _forgetDirectoryChannel(String channelId) {
    // A load in flight may bring it back even when none is held yet.
    _refreshCoordinator.forget(channelId);
    final scope = _savedDirectory.scope;
    if (scope == null) {
      // Nothing held: a restore in flight, or a later one, leaves it out,
      // and the saved copy forgets it.
      _savedDirectory.forgotten.add(channelId);
      unawaited(_forgetSavedChannel(channelId));
      return;
    }
    if (!_directoryMetas.any((event) => event.getTagValue('d') == channelId)) {
      return;
    }
    _installDirectory([
      for (final event in _directoryMetas)
        if (event.getTagValue('d') != channelId) event,
    ], scope);
    _mergeDirectoryIntoList();
  }

  /// Saves this scope's directory copy again without [channelId], unless a
  /// directory is held by then (it saved without it).
  Future<void> _forgetSavedChannel(String channelId) async {
    final scope = channelDirectoryScope(
      _lifecycleRef.read(relayConfigProvider).baseUrl,
      _lifecycleRef.read(myPubkeyProvider),
    );
    final storage = _lifecycleRef.read(openChannelDirectoryStorageProvider);
    try {
      final saved = await storage?.read();
      if (saved == null || _savedDirectory.scope == scope) return;
      final kept = [
        for (final event in saved.metas)
          if (event.getTagValue('d') != channelId) event,
      ];
      if (kept.length == saved.metas.length) return;
      await storage!.write(
        SavedOpenChannelDirectory(
          metas: kept,
          fullAt: saved.fullAt,
          readAt: saved.readAt,
        ),
      );
    } catch (error) {
      // The copy is a cache: a full read replaces it.
      debugPrint(
        '[ChannelsNotifier] forgetting a saved channel failed: $error',
      );
    }
  }
}
