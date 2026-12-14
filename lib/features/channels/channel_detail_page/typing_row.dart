part of '../channel_detail_page.dart';

/// The typing row under the timeline's newest message, null while nobody is
/// typing, and whether it joins that message's group, taking the group's
/// avatar from it; see [useTypingJoinsMessageGroup].
({bool joined, Widget? row}) _useTypingRow(
  _MessageList list,
  List<List<MainTimelineEntry>> displayEntries,
  List<TypingEntry> typing,
) {
  final preview = TypingMotionPreview.enabled;
  final newest = displayEntries.lastOrNull?.first.message;
  final joined = useTypingJoinsMessageGroup(preview ? null : newest, typing);
  if (preview) {
    return (joined: false, row: TypingMotionPreview(channelId: list.channelId));
  }
  if (typing.isEmpty) return (joined: false, row: null);
  return (
    joined: joined,
    row: InlineAgentTyping(
      channelId: list.channelId,
      entries: typing,
      knownAgents: {for (final ids in list.threadWorking.values) ...ids},
      joined: joined,
      // As the avatar of the message above opens it.
      onAvatarTap: newest == null
          ? null
          : (context) => showUserProfileSheet(
              context,
              newest.pubkey,
              names: channelIdentityNamesProvider(list.channelId),
            ),
      viewerPubkey: list.currentPubkey,
    ),
  );
}
