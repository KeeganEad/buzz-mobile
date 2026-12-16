import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/read_state/read_state_format.dart';
import '../../../shared/read_state/read_state_provider.dart';
import '../../../shared/relay/nostr_models.dart';
import '../../activity/activity_provider.dart';
import '../channel_mutes/channel_mutes_provider.dart';
import '../../../shared/activity/feed_item.dart';
import '../../activity/inbox_item.dart';
import '../../activity/inbox_local_state_provider.dart';
import '../../activity/inbox_read_state.dart';

/// The message and (when applicable) thread head that a promoted row opens.
/// [openerId] is the thread's top-level message when the row's news is a reply
/// there: a channel or DM lands on it instead of opening the thread.
typedef MessagesActivityTarget = ({
  int unreadCount,
  String messageId,
  String? threadHeadId,
  String? openerId,
  int at,
});

final messagesActivityItemsProvider = Provider.autoDispose((ref) {
  return ref.watch(activityProvider.select((feed) => feed.asData == null))
      ? ref.watch(observedInboxItemsProvider)
      : ref.watch(inboxItemsProvider);
});

final messagesActivityTargetsProvider =
    NotifierProvider.autoDispose<
      _MessagesActivityTargets,
      Map<String, MessagesActivityTarget>
    >(_MessagesActivityTargets.new);

class _MessagesActivityTargets
    extends Notifier<Map<String, MessagesActivityTarget>> {
  @override
  bool updateShouldNotify(
    Map<String, MessagesActivityTarget> previous,
    Map<String, MessagesActivityTarget> next,
  ) => !mapEquals(previous, next);

  @override
  Map<String, MessagesActivityTarget> build() {
    final groups = ref.watch(
      messagesUnreadGroupsProvider(MessagesUnreadView.row),
    );
    return {
      for (final channel in groups.entries)
        channel.key: _targetOf(channel.value.first.first, channel.value.length),
    };
  }
}

MessagesActivityTarget _targetOf(FeedItem event, int unreadCount) {
  final inThread = isThreadReply(event.tags);
  return (
    unreadCount: unreadCount,
    messageId: event.id,
    threadHeadId: inThread ? event.threadHeadId : null,
    openerId: inThread ? threadReferenceOf(event.tags).rootId : null,
    at: event.createdAt,
  );
}

enum MessagesUnreadView { row, cards }

/// Whether an unread event is addressed to the reader: a mention, or an
/// ordinary top-level message in a DM that isn't [muted]. A DM message counts
/// whether or not its sender tagged the reader: mobile tags only agent DM
/// partners, and desktop never tags a human one.
bool isAddressedUnread(
  FeedItem event, {
  required bool isDm,
  bool muted = false,
}) =>
    event.category == 'mention' ||
    (isDm &&
        !muted &&
        event.category == 'activity' &&
        !isThreadReply(event.tags) &&
        !isChannelSentReply(event.tags));

/// The Messages row can combine a DM containing a mention into one destination.
/// The open Unreads page always groups its cards by thread.
final messagesUnreadGroupsProvider = Provider.autoDispose
    .family<Map<String, List<List<FeedItem>>>, MessagesUnreadView>((ref, view) {
      final read = ref.watch(readStateProvider);
      if (!read.isReady) return const <String, List<List<FeedItem>>>{};
      final local = ref.watch(inboxLocalStateProvider);
      final items = ref.watch(messagesActivityItemsProvider);
      final muted = mutedChannelIdsOf(ref.watch(channelMutesProvider));
      final dmChannels = <String>{};
      final groups = <String, Map<String, Map<String, FeedItem>>>{};
      for (final row in items) {
        late final rawReadAt = inboxItemReadAt(
          row,
          markerOf: (id) => read.contexts[id],
        );
        final unread = <FeedItem>[];
        final isDm = row.conversationId.startsWith('dm:');
        bool addressed(FeedItem event) => isAddressedUnread(
          event,
          isDm: isDm,
          muted: muted.contains(event.channelId),
        );
        // The inbox includes its representative event in groupItems.
        for (final event in row.groupItems) {
          final channelId = event.channelId;
          if (channelId == null ||
              (event.kind != EventKind.streamMessage &&
                  event.kind != EventKind.streamMessageV2)) {
            continue;
          }
          if (!addressed(event) &&
              !(event.category == 'activity' &&
                  (isThreadReply(event.tags) ||
                      isChannelSentReply(event.tags)))) {
            continue;
          }
          final baseline = local.unreadBaselines[event.id];
          if (!read.isForcedUnread(msgContextKey(event.id)) &&
              isInboxEventRead(event, markerOf: read.effectiveTimestamp) &&
              (baseline == null || rawReadAt > baseline)) {
            continue;
          }
          unread.add(event);
          if (isDm) dmChannels.add(channelId);
        }
        // When only thread activity remains, each thread needs its own
        // destination in Unreads.
        final splitThreads =
            isDm &&
            (view == MessagesUnreadView.cards || !unread.any(addressed));
        for (final event in unread) {
          final key = splitThreads
              ? inboxConversationId(event.tags, event.id)
              : row.conversationId;
          ((groups[event.channelId!] ??= {})[key] ??= {})[event.id] = event;
        }
      }
      int newest(FeedItem a, FeedItem b) {
        final time = b.createdAt.compareTo(a.createdAt);
        return time == 0 ? a.id.compareTo(b.id) : time;
      }

      // An addressed event represents its group ahead of thread replies.
      int Function(FeedItem, FeedItem) representative(String channelId) {
        final isDm = dmChannels.contains(channelId);
        final isMuted = muted.contains(channelId);
        bool first(FeedItem event) =>
            isAddressedUnread(event, isDm: isDm, muted: isMuted);
        return (a, b) {
          final ranked = first(a), other = first(b);
          if (ranked != other) return ranked ? -1 : 1;
          return newest(a, b);
        };
      }

      return <String, List<List<FeedItem>>>{
        for (final channel in groups.entries)
          channel.key: [
            for (final events in channel.value.values)
              events.values.toList()..sort(representative(channel.key)),
          ]..sort((a, b) => newest(a.first, b.first)),
      };
    });
