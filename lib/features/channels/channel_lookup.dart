part of 'channels_provider.dart';

/// The channel with this id from the list, else as it was opened ahead of the
/// list (see [ChannelsNotifier.rememberOpened]).
final channelByIdProvider = Provider.autoDispose.family<Channel?, String>(
  (ref, channelId) =>
      ref.watch(
        channelsProvider.select(
          (channels) => channels.value
              ?.where((channel) => channel.id == channelId)
              .firstOrNull,
        ),
      ) ??
      ref.watch(_openedAheadProvider.select((opened) => opened[channelId])),
);

extension ChannelLinkLookup on ChannelsNotifier {
  /// Read the target and our membership together. Public metadata on its
  /// own cannot tell a recent join from a read-only preview.
  Future<Channel?> fetchLinkedChannel(String id, Duration timeout) =>
      _withOpeningAuthority(
        id,
        (authorities) => _readLinkedChannel(id, timeout, authorities),
      );

  Future<Channel?> _readLinkedChannel(
    String id,
    Duration timeout,
    MembershipAuthorityStore authorities,
  ) async {
    final me = _lifecycleRef.read(myPubkeyProvider);
    final session = _lifecycleRef.read(relaySessionProvider.notifier);

    final events = await session.queryRelay([
      _strongChannelMetadata(id),
      if (me != null) ...[
        NostrFilter(
          kinds: const [39002],
          extensions: const {'consistency': 'strong'},
          tags: {
            '#d': [id],
            '#p': [me],
          },
          limit: 1,
        ),
        NostrFilters.hiddenDms(me),
        NostrFilter(
          kinds: const [9007],
          tags: {
            '#h': [id],
          },
          limit: 1,
        ),
      ],
    ], timeout: timeout);
    final meta = _latestChannelEvents(events, kind: 39000)[id];
    if (meta == null) return null;
    final data = ChannelData.fromEvent(meta);
    final roster = _latestChannelEvents(events, kind: 39002)[id];
    final member =
        me != null &&
        roster != null &&
        membersFromEvent(roster).any((entry) => entry.pubkey == me);
    if (!member && (data.visibility == 'private' || data.channelType == 'dm')) {
      return null;
    }
    if (data.channelType == 'dm' &&
        hiddenDmIdsFromEvents(
          events.where((e) => e.kind == EventKind.dmVisibility).toList(),
        ).contains(id)) {
      return null;
    }
    if (_verifiedHuddleIds.contains(id) ||
        createdHuddleChannelIds(events, [data]).contains(id) ||
        isGeneratedHuddleChannel(
          id: id,
          name: data.name,
          channelType: data.channelType,
          visibility: data.visibility,
          ttlSeconds: data.ttlSeconds,
        )) {
      return null;
    }
    final names = <String, String>{};
    if (data.channelType == 'dm' && _lifecycleRef.mounted) {
      final cache = _lifecycleRef.read(userCacheProvider);
      for (final pk in data.participantPubkeys) {
        final profile = cache[pk.toLowerCase()];
        if (profile != null) names[pk.toLowerCase()] = _dmDisplayName(profile);
      }
    }
    return _channelFromMeta(
      meta,
      data,
      authorities,
      isMember: member,
      displayNames: names,
    );
  }

  // A newer directory revision can arrive before or during either lookup.
  Future<Channel?> _withOpeningAuthority(
    String id,
    Future<Channel?> Function(MembershipAuthorityStore) read,
  ) async {
    final authorities = _lifecycleRef.read(membershipAuthorityStoreProvider);
    final finish = authorities.beginOpen(id);
    try {
      _seedOpenFromDirectory(id, authorities);
      final channel = await read(authorities);
      if (channel != null) authorities.acceptChannel(channel);
      return channel;
    } finally {
      finish();
    }
  }

  /// Restore Messages and live mentions through the usual batched list read.
  void rememberLinkedChannel(Channel channel) {
    rememberOpened(channel);
    if (channel.isMember && channelForLink(channel.id) == null) {
      _noteListChanged();
    }
  }

  /// Decided: Only visible or listed conversations open immediately.
  /// Search repeats the bounded lookup for unlisted results even after a
  /// list failure. Remembered rows are for rendering an open conversation.
  Channel? channelForLink(String id) =>
      _listState.asData?.value.where((row) => row.id == id).firstOrNull;
}

/// Whether this channel can start or continue threads. A Solo chat's agents
/// answer at its top level, so it keeps existing threads readable but starts
/// none and takes no thread replies, as desktop does. A channel not loaded yet
/// keeps the default thread behavior.
final channelStartsThreadsProvider = Provider.autoDispose.family<bool, String>(
  (ref, channelId) => !(ref.watch(
    channelByIdProvider(
      channelId,
    ).select((channel) => channel?.isSolo ?? false),
  )),
);

/// Channels opened from their own metadata before the list had them, as a
/// fast DM open does. Scoped to one relay and identity. Each is dropped once
/// the list has it, so a DM later hidden or left is not found through it.
final _openedAheadProvider =
    NotifierProvider<_OpenedAheadNotifier, Map<String, Channel>>(
      _OpenedAheadNotifier.new,
    );

class _OpenedAheadNotifier extends Notifier<Map<String, Channel>> {
  @override
  Map<String, Channel> build() {
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    ref.watch(myPubkeyProvider);
    return const {};
  }

  void remember(Channel channel) => state = {...state, channel.id: channel};

  void dropListed(List<Channel> listed) {
    if (state.isEmpty) return;
    final ids = {for (final channel in listed) channel.id};
    if (!state.keys.any(ids.contains)) return;
    state = {
      for (final entry in state.entries)
        if (!ids.contains(entry.key)) entry.key: entry.value,
    };
  }
}

/// The kind:39000 read behind [ChannelsNotifier.fetchOpenChannel].
///
/// A WebSocket REQ may be served by a replica that lags the writer. With
/// `strong`, the read goes through the relay's HTTP query with
/// `consistency: strong`, which pins the writer, so a channel created moments
/// ago is not reported missing.
extension _ChannelMetadataRead on ChannelsNotifier {
  Future<List<NostrEvent>> _readChannelMetadata(
    String channelId, {
    required bool strong,
  }) {
    final session = _lifecycleRef.read(relaySessionProvider.notifier);
    if (!strong) {
      return session.fetchHistory(NostrFilters.channelMetadata([channelId]));
    }
    return session.queryRelay([_strongChannelMetadata(channelId)]);
  }

  NostrFilter _strongChannelMetadata(String channelId) => NostrFilter(
    kinds: const [39000],
    tags: {
      '#d': [channelId],
    },
    limit: 1,
    extensions: const {'consistency': 'strong'},
  );
}
