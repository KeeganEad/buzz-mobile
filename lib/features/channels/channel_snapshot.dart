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

  // Unread notifications may republish a shallow copy of the same list.
  // Share its acknowledgement, including when other groups are still saving.
  Future<bool> _saveGrantSnapshot(_ChannelRefreshFence fence) {
    fence.ensureCurrent();
    final save = _saveSnapshot;
    if (save == null) return Future.value(true);
    final channels = _listState.requireValue;
    final last = fence.lastSave;
    if (last != null &&
        identical(last.hidden, _hiddenDmIds) &&
        setEquals(last.huddles, _verifiedHuddleIds) &&
        listEquals(last.channels, channels)) {
      return last.result;
    }
    final result = save(channels, _hiddenDmIds);
    fence.lastSave = (
      channels: channels,
      hidden: _hiddenDmIds,
      huddles: Set.of(_verifiedHuddleIds),
      result: result,
    );
    return result;
  }

  Future<bool> Function(List<Channel>, Set<String>)? _captureSnapshotWriter(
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
      return storage
          .writeResult(token, snapshot)
          .then<bool>(
            (result) {
              if (result == SnapshotWrite.failed) {
                debugPrint('[ChannelsNotifier] snapshot was not saved');
              }
              return result != SnapshotWrite.failed;
            },
            onError: (Object error, StackTrace stack) {
              debugPrint('[ChannelsNotifier] snapshot write failed: $error');
              return false;
            },
          );
    };
  }
}
