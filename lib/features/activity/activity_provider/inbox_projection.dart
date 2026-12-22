// The notifier's own ref, used from _ReaderMentionSenders below.
// ignore_for_file: invalid_use_of_protected_member
part of '../activity_provider.dart';

/// Activity items for the DM messages, mentions and eligible thread replies
/// the channel list received. Channel discovery already catches up and
/// subscribes to joined channels, so Activity, the bell and the icon have
/// these even when a history read fails, lags or misses them, and no extra
/// subscription or read is needed. They always belong to the current
/// community: the channel list resets when it changes.
final observedActivityItemsProvider = Provider<List<FeedItem>>((ref) {
  final channels =
      ref.watch(channelsProvider).asData?.value ?? const <Channel>[];
  final myPk = ref.watch(myPubkeyProvider);
  return [
    for (final event
        in ref.read(channelsProvider.notifier).observedActivityEvents(channels))
      FeedItem(
        id: event.id,
        kind: event.kind,
        pubkey: event.pubkey,
        content: event.content,
        createdAt: event.createdAt,
        channelId: event.channelId,
        channelName: '',
        tags: event.tags,
        category: myPk != null && tagsAddress(event.tags, myPk)
            ? 'mention'
            : 'activity',
      ),
  ];
});

/// Conversation-grouped inbox rows derived from the raw feed. DM messages
/// group by DM channel so one conversation renders as one row.
final inboxItemsProvider = Provider<List<InboxItem>>((ref) {
  final feed = ref.watch(activityProvider).value;
  final channelsNotifier = ref.read(channelsProvider.notifier);
  // A mute applies to DM traffic the feed already read, as the channel list
  // applies it to what it received; follows count only while it's muted, and
  // a follow change rebuilds this through the channel list. Mentions still
  // count.
  ref.watch(channelMutesProvider.select(ActivityNotifier._mutedKey));
  final muted = mutedChannelIdsOf(ref.read(channelMutesProvider));
  // Agents found after the feed was read are quiet here too. The channel
  // list is watched anyway (see [_inboxRows]).
  final quiet = ref.watch(quietAgentMessagesProvider);
  final channelTypes = _channelTypes(ref.watch(channelsProvider));
  bool quieted(FeedItem item) {
    final channelId = item.channelId;
    if (channelId == null) return false;
    if (_isQuietItem(quiet, item, channelTypes)) return true;
    if (item.category != 'activity') return false;
    // Plain activity is DM traffic, and an unmuted DM is never filtered.
    if (!muted.contains(channelId)) return false;
    return !channelsNotifier.admitsUnread(
      _itemEvent(item),
      channelId,
      isDm: true,
      muted: muted,
    );
  }

  final byId = <String, FeedItem>{
    for (final item in ref.watch(observedActivityItemsProvider)) item.id: item,
    // The addressed feed owns category precedence for overlapping events.
    // The channel list applies live deletions; the feed does not see them.
    // The relay's mention rows join it first, under the same filters.
    for (final item in withReaderMentions(
      feed?.all ?? const <FeedItem>[],
      ref.watch(readerMentionRowsProvider.select((pair) => pair.rows)),
    ))
      if (!quieted(item) &&
          !channelsNotifier.isUnreadDeleted(item.id, channelId: item.channelId))
        item.id: item,
  };
  return _inboxRows(ref, byId.values);
});

/// Whether [item], read by the feed earlier, is quiet now.
bool _isQuietItem(
  QuietAgentMessages quiet,
  FeedItem item,
  Map<String, String> channelTypes,
) {
  final channelId = item.channelId;
  if (channelId == null) return false;
  return quiet.isQuiet(
    _itemEvent(item),
    channelType: channelTypes[channelId],
    channelId: channelId,
  );
}

/// The event [item] was read from, unsigned, for the classifiers.
NostrEvent _itemEvent(FeedItem item) => NostrEvent(
  id: item.id,
  pubkey: item.pubkey,
  createdAt: item.createdAt,
  kind: item.kind,
  tags: item.tags,
  content: item.content,
  sig: '',
);

/// Each listed channel's type, for the quiet classifier: a channel that isn't
/// listed has no type yet, so agents there aren't quiet.
Map<String, String> _channelTypes(AsyncValue<List<Channel>> channels) => {
  for (final channel in channels.asData?.value ?? const <Channel>[])
    channel.id: channel.channelType,
};

/// Inbox rows for only the events the channel list received. The icon reads
/// these while the feed loads, because a loading feed can still hold the
/// previous community's rows.
final observedInboxItemsProvider = Provider<List<InboxItem>>(
  (ref) => _inboxRows(ref, ref.watch(observedActivityItemsProvider)),
);

List<InboxItem> _inboxRows(Ref ref, Iterable<FeedItem> items) {
  final channels =
      ref.watch(channelsProvider).asData?.value ?? const <Channel>[];
  final dmChannelIds = {
    for (final channel in channels)
      if (channel.isDm) channel.id,
  };
  // During refresh the feed can still contain messages admitted only
  // because a now-hidden DM was visible. Addressed posts remain eligible
  // and still belong to one DM, even after it leaves the channel list.
  final hidden = ref.read(channelsProvider.notifier).hiddenDmIds;
  return buildInboxItems(
    items.where(
      (item) => item.category != 'activity' || !hidden.contains(item.channelId),
    ),
    isDmChannel: (id) => dmChannelIds.contains(id) || hidden.contains(id),
  );
}

/// The relay's mention rows ask who their senders are too, as the feed's
/// rows do: when they change, and again when the quiet classifier or the
/// channel types change (see `requiet` in [ActivityNotifier.build]). After the
/// current build, as [ActivityNotifier._requestUnknownSenders] asks, since
/// the profiles it asks for are written to another provider.
extension _ReaderMentionSenders on ActivityNotifier {
  /// Follows what makes items quiet: [requiet] asks for the feed's unknown
  /// senders, and the relay's mention rows ask for theirs, from one listener
  /// each on the quiet messages and the channel types.
  void _followQuietSenders(int generation, void Function() requiet) {
    void ask() {
      final rows = ref.read(readerMentionRowsProvider).rows;
      if (rows.isEmpty) return;
      scheduleMicrotask(() {
        if (ref.mounted && generation == _subscriptionGeneration) {
          requestReaderMentionSenders(ref, rows);
        }
      });
    }

    void both() {
      requiet();
      ask();
    }

    ref.listen(quietAgentMessagesProvider, (_, _) => both());
    ref.listen(
      channelsProvider.select(ActivityNotifier._channelTypesKey),
      (_, _) => both(),
    );
    ref.listen(
      readerMentionRowsProvider.select((pair) => pair.rows),
      (_, _) => ask(),
      fireImmediately: true,
    );
  }
}
