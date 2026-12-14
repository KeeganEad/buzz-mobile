import 'package:characters/characters.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/profile/user_cache_provider.dart';
import '../../shared/read_state/read_state_provider.dart';
import '../activity/activity_provider.dart';
import '../../shared/activity/feed_item.dart';
import '../activity/inbox_item.dart';
import '../activity/inbox_local_state_provider.dart';
import '../activity/inbox_read_state.dart';
import '../channels/channels_provider.dart';

typedef HomeInboxBrief = ({
  String spoken,
  String display,
  List<String> excerpts,
});

/// Uses the same grouped rows and read markers as Activity. Only the aggregate
/// goes into speech or conversation history.
final homeInboxBriefProvider = Provider.autoDispose<HomeInboxBrief>((ref) {
  final feed = ref.watch(activityProvider).asData?.value;
  final read = ref.watch(readStateProvider);
  final local = ref.watch(inboxLocalStateProvider);
  if (feed == null || !read.isReady) {
    const message = 'I couldn’t check which Activity items are unread yet.';
    return (spoken: message, display: message, excerpts: const []);
  }
  final complete = feed.complete && !read.syncFailed;
  final unread =
      [
        for (final row in ref.watch(inboxItemsProvider))
          if (!isInboxItemDone(
            row,
            markerOf: read.effectiveTimestamp,
            rawMarkerOf: (id) => read.contexts[id],
            localUnreadOverrides: local.unreadBaselines,
            localDoneSet: local.doneIds,
          ))
            (
              row: row,
              event: row.deepLinkTarget(
                (event) =>
                    isInboxEventRead(event, markerOf: read.effectiveTimestamp),
              ),
            ),
      ]..sort((a, b) {
        final priority = (a.event.category == 'needs_action' ? 0 : 1).compareTo(
          b.event.category == 'needs_action' ? 0 : 1,
        );
        return priority != 0
            ? priority
            : b.row.latestActivityAt.compareTo(a.row.latestActivityAt);
      });

  if (unread.isEmpty) {
    final message = complete
        ? 'You’re caught up in Activity.'
        : 'I couldn’t confirm whether there’s unread Activity.';
    return (spoken: message, display: message, excerpts: const []);
  }

  final total =
      '${unread.length} unread ${unread.length == 1 ? 'item' : 'items'}';
  final spoken =
      '${complete ? 'You have' : 'I can see'} $total in Activity. ${_activityCounts(unread)}.';

  return _withPreviews(ref, spoken, unread);
});

/// Recent Activity uses the feed's chronological order and includes read rows.
final homeRecentActivityProvider = Provider.autoDispose<HomeInboxBrief>((ref) {
  final feed = ref.watch(activityProvider).asData?.value;
  final latest = ref.watch(inboxItemsProvider).take(2).toList();
  if (latest.isEmpty) {
    final message = feed?.complete == true
        ? 'There are no items in Activity.'
        : 'I couldn’t load recent Activity.';
    return (spoken: message, display: message, excerpts: const []);
  }
  final entries = latest.map((row) => (row: row, event: row.item)).toList();
  final counts = _activityCounts(entries);
  final spoken = feed?.complete == true
      ? 'The latest Activity includes $counts.'
      : 'I could load $counts from recent Activity.';
  return _withPreviews(ref, spoken, entries);
});

String _activityCounts(Iterable<({InboxItem row, FeedItem event})> entries) {
  final kinds = <(String, String), int>{};
  for (final entry in entries) {
    final label = switch (entry.event.category) {
      'needs_action' => ('approval update', 'approval updates'),
      _ when entry.row.conversationId.startsWith('dm:') => (
        'direct conversation',
        'direct conversations',
      ),
      'mention' => ('mention', 'mentions'),
      _
          when isThreadReply(entry.event.tags) ||
              isChannelSentReply(entry.event.tags) =>
        ('thread reply', 'thread replies'),
      'agent_activity' => ('agent update', 'agent updates'),
      _ => ('other update', 'other updates'),
    };
    kinds.update(label, (value) => value + 1, ifAbsent: () => 1);
  }
  return [
    for (final kind in kinds.entries)
      '${kind.value} ${kind.value == 1 ? kind.key.$1 : kind.key.$2}',
  ].join(', ');
}

HomeInboxBrief _withPreviews(
  Ref ref,
  String spoken,
  Iterable<({InboxItem row, FeedItem event})> entries,
) {
  final channels = {
    for (final channel in ref.watch(channelsProvider).asData?.value ?? const [])
      channel.id: channel.name,
  };
  final profiles = ref.watch(userCacheProvider);
  final previews = <String>[];
  final excerpts = <String>[];
  for (final entry in entries.take(2)) {
    final event = entry.event;
    final dm = entry.row.conversationId.startsWith('dm:');
    final name = profiles[event.pubkey.toLowerCase()]?.label;
    final channel = dm ? null : channels[event.channelId] ?? event.channelName;
    final label = [
      dm ? 'Direct message' : event.headline,
      if (name != null && name.isNotEmpty) 'from $name',
      if (channel != null && channel.isNotEmpty) 'in #$channel',
    ].join(' ');
    final chars = event.displayContent
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .characters;
    final preview = chars.length > 140
        ? '${chars.take(139)}…'
        : chars.toString();
    previews.add('$label\n$preview');
    if (preview.isNotEmpty) excerpts.add(preview);
  }
  return (
    spoken: spoken,
    display: [spoken, ...previews].join('\n\n'),
    excerpts: excerpts,
  );
}
