import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../features/activity/inbox_local_state_provider.dart';
import '../../features/channels/channels_page/messages_activity.dart';
import '../../features/channels/channels_provider.dart';
import '../relay/buzz_v1/activity_api.dart'
    show ActivityRowKind, ReadIntent, activityRowKey;
import '../relay/buzz_v1/activity_provider.dart'
    show BuzzV1ActivitySwitch, buzzV1ActivityProvider;
import '../relay/nostr_models.dart';
import '../relay/thread_reference.dart';
import 'observed_unread_event.dart';
import 'read_state_provider.dart';
import 'read_state_time.dart';

/// Send only a known timeline anchor. The menu also clears covered
/// messages locally, while Activity releases only its manual flags.
int? recordChannelRead(
  WidgetRef ref,
  String channelId, {
  required bool clearDisplayed,
}) {
  final channels = ref.read(channelsProvider.notifier);
  String? anchor;
  int? anchorTime;
  void consider(String id, int time) {
    if (anchorTime == null || time > anchorTime!) {
      anchor = id;
      anchorTime = time;
    }
  }

  var timestamp = dateTimeToUnixSeconds(
    channels.channelById(channelId)?.lastMessageAt,
  );
  for (final event
      in channels.unreadForDisplayAndMarkRead[channelId]?.values ??
          const <ObservedUnreadEvent>[]) {
    if (event.rootId == null) consider(event.id, event.createdAt);
    if (timestamp == null || event.createdAt > timestamp) {
      timestamp = event.createdAt;
    }
  }
  if (ref.exists(messagesActivityItemsProvider)) {
    final ids = <String>{};
    for (final row in ref.read(messagesActivityItemsProvider)) {
      for (final event in row.groupItems) {
        if (event.channelId != channelId ||
            (event.kind != EventKind.streamMessage &&
                event.kind != EventKind.streamMessageV2)) {
          continue;
        }
        ids.add(event.id);
        if (parseThreadReference(event.tags).parentId == null) {
          consider(event.id, event.createdAt);
        }
        if (timestamp == null || event.createdAt > timestamp) {
          timestamp = event.createdAt;
        }
      }
    }
    if (clearDisplayed) {
      ref.read(inboxLocalStateProvider.notifier).clearUnread(ids);
      ref.read(readStateProvider.notifier).clearCovered(displayed: ids);
    }
  }
  if (BuzzV1ActivitySwitch.enabled && timestamp != null) {
    // Never clear a preview newer than the row the person acted on.
    final rows = ref.read(buzzV1ActivityProvider)?.rows;
    if (rows != null) {
      for (final kind in const [
        ActivityRowKind.channel,
        ActivityRowKind.dm,
        ActivityRowKind.solo,
      ]) {
        final row = rows[activityRowKey(kind, channelId)];
        if (row == null) continue;
        final preview = row.preview;
        if (row.channelId == channelId &&
            row.rootId == null &&
            preview != null &&
            preview.createdAt <= timestamp) {
          consider(preview.id, preview.createdAt);
          break;
        }
      }
    }
    if (anchor != null) {
      ref.read(buzzV1ActivityProvider.notifier).recordMarks([
        ReadIntent.markThrough(channelId, anchor!),
      ]);
    }
  }
  return timestamp;
}

/// Marks [channelId] read through the newest message known at the moment of
/// the call, its listed last message or a newer observed unread event, so a
/// message that arrived while a menu was open is covered and
/// one that arrives later stays unread. With no known message time it only
/// releases forced-unread flags.
void markChannelReadNow(WidgetRef ref, String channelId) {
  final channels = ref.read(channelsProvider.notifier);
  final timestamp = recordChannelRead(ref, channelId, clearDisplayed: true);
  // Time 0 never advances a read marker, so it only releases the flags.
  ref
      .read(readStateProvider.notifier)
      .markContextRead(
        channelId,
        timestamp ?? 0,
        clearForcedMessages: true,
        explicit: true,
      );
  if (timestamp != null) {
    ref.read(inboxLocalStateProvider.notifier).clearScope(channelId);
    channels.clearObservedUnreadCoveredByRead(channelId, timestamp);
  }
}
