part of '../channels_page.dart';

String? _channelHomeSection(Channel channel, {required bool solo}) =>
    switch (channel.channelType) {
      'stream' || 'forum' || 'dm' when solo => 'solo',
      'stream' => 'channels',
      'forum' => 'forums',
      'dm' => 'dms',
      _ => null,
    };

SectionChatContent _watchSectionChats(
  WidgetRef ref,
  String key,
  String title,
  bool messages,
) {
  final all = ref.watch(channelsProvider).value ?? const <Channel>[];
  final legacy =
      ref.watch(meGroupsProvider).value?.channels ?? const <String>[];
  final viewer = ref.watch(myPubkeyProvider);
  final layout = ref.watch(sidebarLayoutProvider);
  final stars = ref.watch(channelStarsProvider).store.channels;
  final mutesState = ref.watch(channelMutesProvider);
  final muted = mutedChannelIdsOf(mutesState);
  final confirmedMutes = mutesState.confirmedMutedChannelIds;
  bool solo(Channel c) => c.isSoloChat(legacy);
  final members = all.where((c) => c.isMember && !c.isArchived);
  final rows = members.where((c) {
    final home = _channelHomeSection(c, solo: solo(c));
    if (home == null || (!messages && home == 'solo')) return false;
    return layout.sectionKeyFor(
          c.id,
          starred: stars[c.id]?.starred == true,
          home: home,
        ) ==
        key;
  }).toList();
  final display = messages
      ? ref.watch(messagesDisplayProvider)
      : const MessagesDisplay(messages: false);
  final sort = display.sortFor(
    ref.watch(channelSortProvider).store,
    sidebarGroupKey(key),
  );
  final ordered = key == 'dms' && sort == ChannelSortMode.alpha
      ? sortDmChannelsByDisplayLabel(
          rows,
          currentPubkey: viewer,
          names: ref.watch(identityNameSourcesProvider),
        )
      : sortChannelsForList(rows, sort);
  final read = ref.watch(readStateProvider);
  final forced = ref.watch(forcedUnreadChannelIdsProvider);
  final highlights = computeChannelListHighlights(
    channels: rows.where((c) => !solo(c)).toList(),
    readState: read,
    channelsNotifier: ref.watch(channelsProvider.notifier),
  );
  final targets = messages
      ? ref.watch(messagesActivityTargetsProvider)
      : const <String, MessagesActivityTarget>{};
  final section = key.startsWith('group:')
      ? layout.section(key.substring(6))
      : null;
  return (
    title: section?.name ?? title,
    channels: ordered,
    buildRow: (c, [onTap]) => solo(c)
        ? SoloChatTile(key: ValueKey(c.id), channel: c, onTap: onTap)
        : _ChannelTile(
            key: ValueKey(c.id),
            channel: c,
            unread: messagesRowUnread(
              c,
              unread: highlights.unread.contains(c.id),
              rowUnread: highlights.rowUnread.contains(c.id),
              attention: highlights.attention.contains(c.id),
              muted: muted.contains(c.id),
              markedUnread: forced.contains(c.id),
              confirmedMuted:
                  muted.contains(c.id) && confirmedMutes.contains(c.id),
              target: targets[c.id],
            ),
            isMuted: muted.contains(c.id),
            currentPubkey: viewer,
            sectionId: section?.teamId,
            onTap: onTap!,
          ),
    conversationFor: (c) => solo(c)
        ? ConversationTarget(
            channel: c,
            personalChat: c.isPersonalChat(viewer, legacy),
          )
        : ConversationTarget(
            channel: c,
            placement: ChannelRoutePlacement.ordinary,
          ),
  );
}
