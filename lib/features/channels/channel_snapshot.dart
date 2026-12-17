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

  /// Loads the groups saved for this scope, whatever the list snapshot holds:
  /// until they are read, mentions are judged with them.
  void _restoreSavedGroups(String? pubkey, String relay) {
    if (pubkey == null) return;
    final ids = _snapshotStorage()?.readGroupIds(pubkey, relay);
    if (ids == null) return;
    _groups.cachedGroupIds = ids;
    _groups.groupsKnown = true;
    _groups.savedIds = ids;
  }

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

  void Function(List<Channel>, Set<String>)? _captureSnapshotWriter(
    String pubkey,
    String relay,
  ) {
    final storage = _snapshotStorage();
    if (storage == null) return null;
    // Capture removal ownership before network I/O. Community removal retires
    // this token even while the active provider is still being torn down.
    final token = storage.capture(pubkey, relay);
    return (channels, hiddenDmIds) {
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

  /// Saves the installed group ids for this scope, under the token captured
  /// at build like the list's, so a write begun for one scope never lands in
  /// another. A failed write is forgotten, and the ids are saved again by
  /// the next complete read.
  void Function(Set<String>)? _captureGroupWriter(String pubkey, String relay) {
    final storage = _snapshotStorage();
    if (storage == null) return null;
    final token = storage.capture(pubkey, relay);
    return (ids) {
      final groups = _groups;
      final saved = Set<String>.of(ids);
      groups.savedIds = saved;
      void failed() {
        if (identical(groups.savedIds, saved)) groups.savedIds = null;
      }

      unawaited(
        storage
            .writeGroupIds(token, saved)
            .then(
              (ok) {
                if (!ok) failed();
              },
              onError: (Object error, StackTrace stack) {
                failed();
                debugPrint('[ChannelsNotifier] group ids write failed: $error');
              },
            ),
      );
    };
  }
}
