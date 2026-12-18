part of 'channels_provider.dart';

/// Resolves display labels for the other participants in every DM meta.
///
/// The relay stores DM channels with the literal name "DM", and the pure-Nostr
/// architecture puts name resolution in the client. So collect the non-self
/// participant pubkeys across all DM metas and batch-fetch their kind:0
/// profiles in one round-trip. Returns lowercase pubkey to label.
///
/// Lives in this part file because `channels_provider.dart` sits against the
/// repository-wide 1200-line file ceiling enforced by `just file-size-check`.
Future<Map<String, String>> _resolveDmDisplayNames(
  Ref ref,
  _ChannelRefreshFence fence,
  Iterable<ChannelData> channelMetas,
  String myPk, {
  required bool refreshCached,
}) async {
  final dmParticipants = <String>{};
  final myPkLower = myPk.toLowerCase();
  for (final data in channelMetas) {
    if (data.channelType != 'dm') continue;
    for (final pk in data.participantPubkeys) {
      final lower = pk.toLowerCase();
      if (lower != myPkLower) dmParticipants.add(lower);
    }
  }
  if (dmParticipants.isEmpty) return const {};

  final profiles = await _fenced(
    fence,
    ref
        .read(userCacheProvider.notifier)
        .resolve(
          dmParticipants.toList(),
          refreshCached: refreshCached,
          ensureCurrent: fence.ensureCurrent,
          read: fence.forBackgroundRun ? fence.history : null,
        ),
  );
  final displayNames = <String, String>{};
  for (final profile in profiles.values) {
    final label = profile.displayName?.trim().isNotEmpty == true
        ? profile.displayName!.trim()
        : profile.nip05Handle?.trim().isNotEmpty == true
        ? profile.nip05Handle!.trim()
        : shortPubkey(profile.pubkey);
    displayNames[profile.pubkey.toLowerCase()] = label;
  }
  return displayNames;
}

Map<String, NostrEvent> _latestChannelEvents(
  Iterable<NostrEvent> events, {
  required int kind,
}) {
  final latestById = <String, NostrEvent>{};
  for (final event in events) {
    if (event.kind != kind) continue;
    final id = event.getTagValue('d');
    if (id == null) continue;
    final current = latestById[id];
    if (current == null ||
        event.createdAt > current.createdAt ||
        (event.createdAt == current.createdAt &&
            event.id.compareTo(current.id) < 0)) {
      latestById[id] = event;
    }
  }
  return latestById;
}

Future<List<NostrEvent>> _memberMetadata(
  RelaySessionNotifier session,
  _ChannelRefreshFence fence,
  List<String> ids,
) async {
  if (!fence.forBackgroundRun) {
    return session.fetchHistory(NostrFilters.channelMetadata(ids));
  }
  final events = <NostrEvent>[];
  for (var i = 0; i < ids.length; i += kMaxExplicitChannelValues) {
    final chunk = ids.sublist(
      i,
      min(i + kMaxExplicitChannelValues, ids.length),
    );
    events.addAll(
      await fence.history(session, NostrFilters.channelMetadata(chunk)),
    );
  }
  return events;
}

/// The hidden DM ids, or null when the relay doesn't answer.
Future<Set<String>?> _fetchHiddenDmIds(
  RelaySessionNotifier session,
  _ChannelRefreshFence fence,
  String myPk,
) async {
  try {
    return hiddenDmIdsFromEvents(
      await fence.history(session, NostrFilters.hiddenDms(myPk)),
    );
  } catch (_) {
    return null;
  }
}

/// The DM ids hidden by the newest of the caller's NIP-DV snapshots.
Set<String> hiddenDmIdsFromEvents(List<NostrEvent> events) {
  if (events.isEmpty) return const {};
  NostrEvent latest = events.first;
  for (final event in events.skip(1)) {
    if (event.createdAt > latest.createdAt) latest = event;
  }
  return {
    for (final tag in latest.tags)
      if (tag.length >= 2 && tag[0] == 'h') tag[1],
  };
}

Future<List<NostrEvent>> _fetchHuddleStarts(
  RelaySessionNotifier session,
  _ChannelRefreshFence fence,
  List<String> parentChannelIds,
) async {
  if (parentChannelIds.isEmpty) return const [];
  try {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // Each REQ stays within the relay's aggregate explicit-channel cap, with
    // the same bounded concurrency as channel history.
    final filters = [
      for (
        var start = 0;
        start < parentChannelIds.length;
        start += kMaxExplicitChannelValues
      )
        NostrFilter(
          kinds: const [EventKind.huddleStarted],
          tags: {
            '#h': parentChannelIds.sublist(
              start,
              min(start + kMaxExplicitChannelValues, parentChannelIds.length),
            ),
          },
          since: now - const Duration(hours: 2).inSeconds,
          limit: 500,
        ),
    ];
    final results = <List<NostrEvent>>[];
    for (
      var start = 0;
      start < filters.length;
      start += _historyRequestConcurrency
    ) {
      results.addAll(
        await Future.wait(
          filters
              .sublist(
                start,
                min(start + _historyRequestConcurrency, filters.length),
              )
              .map((filter) => fence.history(session, filter)),
        ),
      );
    }
    return [for (final events in results) ...events];
  } catch (error) {
    debugPrint(
      '[ChannelsNotifier] Huddle backing-channel query failed: $error',
    );
    return const [];
  }
}

/// Per account and community. Narrow the next grant after overflow, without
/// moving a cursor or reducing the window that proves a channel caught up.
class _GrantBatches {
  int memberships = 64;
  int channels = 16;
  String? _blocked;
  DateTime? _retryAt;

  bool blocked(List<NostrFilter> filters, DateTime now) {
    if (_retryAt == null || !now.isBefore(_retryAt!)) return false;
    return _blocked == jsonEncode(filters);
  }

  void overflow(List<NostrFilter> filters, DateTime now) {
    if (filters.length == 1 &&
        filters.single.kinds.contains(39002) &&
        memberships > 1) {
      memberships ~/= 2;
      return;
    }
    final ids = {
      for (final filter in filters)
        if (filter.limit == _unreadCatchUpLimit) ...?filter.tags['#h'],
    };
    if (ids.length > 1 && channels > 1) {
      channels = min(channels ~/ 2, ids.length ~/ 2);
      return;
    }
    // A single oversized window cannot be split safely. Back off the
    // unchanged request, leaving foreground recovery available immediately.
    _blocked = jsonEncode(filters);
    _retryAt = now.add(const Duration(hours: 1));
  }
}
