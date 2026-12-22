part of 'channels_provider.dart';

extension _ChannelSnapshots on ChannelsNotifier {
  Future<List<Channel>> _loadInitialChannels(
    Future<void>? connection,
    int buildGeneration,
  ) async {
    if (connection != null) await connection;
    if (!_lifecycleRef.mounted || buildGeneration != _buildGeneration) {
      throw const StaleChannelRefresh();
    }
    final channels = await _fetch(subscribeLive: true);
    if (_lifecycleRef.mounted) _listenThreadFollows();
    // As on resume, retry a failed part of the cold read, such as hidden DMs.
    if (_lifecycleRef.mounted &&
        buildGeneration == _buildGeneration &&
        _channelListChangesRead < _channelListChanges) {
      _listReadRetry.schedule(_readListIfChanged);
    }
    return channels;
  }

  ChannelListSnapshotStorage? _snapshotStorage() =>
      _lifecycleRef.read(channelListSnapshotStorageProvider);

  List<Channel>? _restoreSnapshot(String? pubkey, String relay) {
    if (pubkey == null) return null;
    final storage = _snapshotStorage();
    final snapshot = storage?.read(pubkey, relay);
    if (snapshot == null) return null;
    try {
      _verifiedHuddleIds.addAll(snapshot.verifiedHuddleIds);
      final authorities = _lifecycleRef.read(membershipAuthorityStoreProvider);
      final channels = snapshot.channels
          .map(
            (json) => Channel.fromJson(json, authorityScope: authorities.scope),
          )
          .where(
            (channel) =>
                channel.isMember &&
                !_verifiedHuddleIds.contains(channel.id) &&
                !snapshot.hiddenDmIds.contains(channel.id) &&
                !isGeneratedHuddleChannel(
                  id: channel.id,
                  name: channel.name,
                  channelType: channel.channelType,
                  visibility: channel.visibility,
                  ttlSeconds: channel.ttlSeconds,
                ),
          )
          .toList();
      for (final channel in channels) {
        authorities.acceptChannel(channel);
      }
      _hiddenDmIds = Set.unmodifiable(snapshot.hiddenDmIds);
      _hasLoaded = true;
      _hasCachedSnapshot = true;
      _needsSnapshotRevalidation = true;
      return channels;
    } catch (_) {
      unawaited(
        storage!.remove(pubkey, relay).catchError((Object error) {
          debugPrint(
            '[ChannelsNotifier] invalid snapshot removal failed: $error',
          );
        }),
      );
      return null;
    }
  }

  bool _retireRestored(String id) {
    if (_restoredMarkers.remove(id) == null) return false;
    _observedUnreadRevisions.touch(id);
    return true;
  }

  // Encode only changed rows. Bound both the pending work and the saved
  // value, even in a community too large to cache its channel list.
  void Function(List<Channel>, Set<String>) _trackHighlights(
    ChannelListSnapshotStorage storage,
    ChannelListSnapshotToken token,
    List<Channel>? snapshot,
    String pubkey,
  ) {
    // Each row holds at most two event references. Keep the whole value
    // under 64 Ki characters including the separators.
    final rows = <String, String>{};
    final dirty = <String>{};
    Set<String>? active;
    Timer? pending;
    String? lastSaved;
    var revision = 0;
    void flush() {
      pending = null;
      for (final id in dirty) {
        final hints = _highlightHints(
          (_observedUnreadEventsByChannel[id]?.values ??
                  const <ObservedUnreadEvent>[])
              .followedBy(_restoredMarkers[id]?.values ?? const []),
          pubkey,
        );
        final row = hints.isEmpty || id.length > 128
            ? null
            : '${jsonEncode(id)}:${jsonEncode(hints)}';
        if (rows[id] == row) continue;
        rows.remove(id);
        if (row == null || row.length > 500) continue;
        if (rows.length >= maxHighlightChannels) rows.remove(rows.keys.first);
        rows[id] = row;
      }
      dirty.clear();
      final raw = '{${rows.values.join(',')}}';
      if (raw == lastSaved) return;
      lastSaved = raw;
      final writing = ++revision;
      unawaited(
        storage
            .writeHighlights(token, raw)
            .then((ok) {
              if (!ok && writing == revision) lastSaved = null;
            })
            .catchError((Object error) {
              if (writing == revision) lastSaved = null;
              debugPrint('[ChannelsNotifier] highlight save failed: $error');
            }),
      );
    }

    void changed(String id) {
      if (active != null && !active!.contains(id)) return;
      dirty.remove(id);
      if (dirty.length >= maxHighlightChannels) {
        rows.remove(dirty.first);
        dirty.remove(dirty.first);
      }
      dirty.add(id);
      pending ??= Timer(const Duration(seconds: 1), flush);
    }

    _observedUnreadRevisions.onTouch = changed;
    _lifecycleRef.onDispose(() {
      pending?.cancel();
      if (pending != null) flush();
      _observedUnreadRevisions.onTouch = null;
    });
    // Rebuilds may reuse an in-memory list. Always seed the same registry
    // and writer before starting history, even on that path.
    if (snapshot != null) {
      final generation = _buildGeneration;
      _loadingHighlights = storage.readHighlights(token).then((saved) {
        if (generation != _buildGeneration || saved.isEmpty) return;
        for (final channel in snapshot) {
          final id = channel.id;
          if (!channel.isMember ||
              channel.isArchived ||
              _hiddenDmIds.contains(id)) {
            continue;
          }
          final hints = saved[id];
          if (hints is! List || hints.length > 2) continue;
          final row = '${jsonEncode(id)}:${jsonEncode(hints)}';
          if (row.length > 500) continue;
          rows[id] = row;
          for (final hint in hints) {
            if (hint case [
              String key,
              int at,
              String? root,
              bool dot,
              bool catchUp,
              bool priority,
              bool bypass,
            ]) {
              if (_unscopedUnreadDeletedIds.contains(key) ||
                  _unreadDeletedIdsByChannel[id]?.contains(key) == true) {
                continue;
              }
              if (_observedUnreadEventsByChannel[id]?.containsKey(key) ==
                  true) {
                continue;
              }
              final events = _restoredMarkers[id] ??= {};
              events.putIfAbsent(
                key,
                () => ObservedUnreadEvent(
                  id: key,
                  createdAt: at,
                  rootId: root,
                  highPriority: priority,
                  countsTowardBadge: dot,
                  channelCatchUp: catchUp,
                  restoredBypassesMute: bypass,
                ),
              );
            }
          }
          _observedUnreadRevisions.touch(id);
        }
        // Compare compact rows in the same order as the writer. Discard
        // inactive channels even if no new post arrives.
        lastSaved = rows.length == saved.length
            ? '{${rows.values.join(',')}}'
            : null;
        if (lastSaved == null) {
          pending ??= Timer(const Duration(seconds: 1), flush);
        }
        _listState = _listState.whenData(
          (channels) => List<Channel>.of(channels),
        );
      });
    }
    return (channels, hidden) {
      final members = {
        for (final c in channels)
          if (c.isMember && !c.isArchived && !hidden.contains(c.id)) c.id,
      };
      active = members;
      dirty.retainAll(members);
      for (final id in rows.keys) {
        if (!members.contains(id)) _retireRestored(id);
      }
      final before = rows.length;
      rows.removeWhere((id, _) => !members.contains(id));
      if (before != rows.length) {
        pending ??= Timer(const Duration(seconds: 1), flush);
      }
    };
  }

  void Function(List<Channel>, Set<String>)? _captureSnapshotWriter(
    String pubkey,
    String relay,
    List<Channel>? snapshot,
  ) {
    final storage = _snapshotStorage();
    if (storage == null) return null;
    // Capture removal ownership before network I/O. Community removal retires
    // this token even while the active provider is still being torn down.
    final token = storage.capture(pubkey, relay);
    final prune = storage.files == null
        ? null
        : _trackHighlights(storage, token, snapshot, pubkey);
    return (channels, hiddenDmIds) {
      prune?.call(channels, hiddenDmIds);
      final snapshot = ChannelListSnapshot(
        channels: [
          for (final channel in channels)
            if (channel.isMember) channel.toJson(),
        ],
        hiddenDmIds: hiddenDmIds,
        verifiedHuddleIds: Set.of(_verifiedHuddleIds),
      );
      unawaited(
        storage
            .write(token, snapshot)
            .then(
              (saved) {
                if (!saved) {
                  debugPrint('[ChannelsNotifier] snapshot was not saved');
                }
              },
              onError: (Object error, StackTrace stack) {
                debugPrint('[ChannelsNotifier] snapshot write failed: $error');
              },
            ),
      );
    };
  }
}

// Keep one ordinary post and one attention event per chat. The existing
// read marks still decide whether each is unread. No message bodies.
List<List<Object?>> _highlightHints(
  Iterable<ObservedUnreadEvent> events,
  String pubkey,
) {
  final newest = <bool, ObservedUnreadEvent>{};
  for (final event in events) {
    if (event.createdAt > (newest[event.attention]?.createdAt ?? -1)) {
      newest[event.attention] = event;
    }
  }
  bool bypassesMute(ObservedUnreadEvent marker) {
    final event = marker.activityEvent ?? marker.recapEvent;
    return marker.restoredBypassesMute ??
        (event != null &&
            (_isBroadcastReply(event) ||
                isHighPriorityEvent(event.tags, pubkey)));
  }

  return [
    for (final e in newest.values)
      [
        e.id,
        e.createdAt,
        e.rootId,
        e.attention,
        e.channelCatchUp,
        e.highPriority,
        bypassesMute(e),
      ],
  ];
}

/// One view for both display and explicit read actions. Navigation, automatic
/// reads and history pagination only see posts received from the relay.
extension ChannelUnreadMarkers on ChannelsNotifier {
  Map<String, Map<String, ObservedUnreadEvent>>
  get unreadForDisplayAndMarkRead => _restoredMarkers.isEmpty
      ? observedUnreadEventsByChannel
      : _observedSnapshot(includeRestored: true);

  Map<String, int> get latestForDisplay {
    final latest = latestObservedByChannel;
    if (_restoredMarkers.isEmpty) return latest;
    final result = Map.of(latest);
    for (final MapEntry(key: id, value: markers) in _restoredMarkers.entries) {
      for (final marker in markers.values) {
        result[id] = max(result[id] ?? 0, marker.createdAt);
      }
    }
    return result;
  }
}
