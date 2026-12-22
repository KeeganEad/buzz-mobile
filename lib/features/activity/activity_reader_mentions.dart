import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/activity/feed_item.dart';
import '../../shared/agents/quiet_agent_messages.dart';
import '../../shared/relay/relay.dart';
import '../channels/channel.dart';
import '../channels/channels_provider.dart';
import 'inbox_item.dart';

export '../../shared/mentions/group_read.dart';

/// Asks for the profiles that say whether [rows]' senders are agents (the
/// relayed-from ones too), as Activity does for its own rows, so a quiet
/// agent's post is filtered here as there.
void requestReaderMentionSenders(Ref ref, List<FeedItem> rows) {
  final quiet = ref.read(quietAgentMessagesProvider);
  final channelTypes = {
    for (final channel
        in ref.read(channelsProvider).asData?.value ?? const <Channel>[])
      channel.id: channel.channelType,
  };
  final senders = <String>{
    for (final row in rows)
      if (row.channelId case final channelId?)
        ...quiet.unknownSenders(
          NostrEvent(
            id: row.id,
            pubkey: row.pubkey,
            createdAt: row.createdAt,
            kind: row.kind,
            tags: row.tags,
            content: row.content,
            sig: '',
          ),
          channelType: channelTypes[channelId],
          channelId: channelId,
        ),
  };
  if (senders.isNotEmpty) requestSenderProfiles(ref, senders);
}

/// [feed] with the relay's mention rows ([readerMentionRowsProvider]) merged
/// in by event id. Where both have an event the higher category stands, so a
/// DM copy never displaces a group mention, and a row in both shows once.
List<FeedItem> withReaderMentions(
  Iterable<FeedItem> feed,
  List<FeedItem> mentions,
) {
  if (mentions.isEmpty) return feed.toList();
  final byId = {for (final item in feed) item.id: item};
  for (final mention in mentions) {
    final kept = byId[mention.id];
    if (kept == null ||
        categoryPriority(mention.category) < categoryPriority(kept.category)) {
      byId[mention.id] = mention;
    }
  }
  return byId.values.toList();
}
