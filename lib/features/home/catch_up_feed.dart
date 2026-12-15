import 'dart:async';

import '../channels/dm_channel_labels.dart';
import '../../shared/identity_names/identity_names_provider.dart';
import '../channels/channel_messages_provider.dart';
import '../channels/timeline_message.dart';
import '../../shared/relay/channel_window.dart';
import '../../shared/channels/message_aux.dart';
import '../../shared/channels/thread_events.dart';
import '../../shared/read_state/read_state_format.dart';

import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/me/me_sync.dart';
import '../../shared/home/home_feed_snapshot_storage.dart';
import '../../shared/read_state/read_state_provider.dart';
import '../../shared/relay/relay.dart';
import '../activity/activity_provider.dart';
import '../../shared/activity/feed_item.dart';
import '../activity/inbox_item.dart';
import '../activity/inbox_local_state_provider.dart';
import '../activity/inbox_read_state.dart';
import '../channels/channel.dart';
import '../channels/channels_page/messages_activity.dart';
import '../../shared/relay/thread_reference.dart';
import '../channels/channels_provider.dart';
import '../channels/unread_badge/observed_unread_event.dart';

part 'catch_up_snapshot.dart';

/// One recap and the message read markers it covers.
typedef CatchUpEntry = ({
  String id,
  Channel channel,
  String messageId,
  int messageKind,
  String? threadId,
  String replyHeadId,
  String replyRootId,
  String section,
  String source,
  String title,
  List<NostrEvent> channelMessages,
  String message,
  List<List<String>> tags,
  String author,
  String kind,
  int at,
  Map<String, int> marks,
  Set<String> mentionIds,
});

final homeThreadSummaryProvider = FutureProvider.autoDispose
    .family<
      ThreadSummary?,
      ({String channelId, String messageId, int createdAt, String newestReply})
    >((ref, target) async {
      // Keep the lookup, in flight or settled, while Home is covered. A newer
      // reply is a new key, so the count refreshes when the card changes.
      final retain = ref.keepAlive();
      final expiry = Timer(_homeThreadSummaryRetention, retain.close);
      ref.onDispose(expiry.cancel);
      // Only an unconnected lookup follows the connection; a settled count
      // survives reconnects.
      if (ref.read(relaySessionProvider).status != SessionStatus.connected) {
        ref.watch(
          relaySessionProvider.select(
            (session) => session.status == SessionStatus.connected,
          ),
        );
        return null;
      }
      // Summary events are generated with a window page and are not stored as
      // ordinary events. Rows run newest first, then by ascending id, so a
      // cursor just before the opener makes it the only row of the page.
      final before = _precedingEventId(target.messageId);
      if (before == null) return null;
      final cursor = ChannelPageCursor(
        createdAt: target.createdAt,
        eventId: before,
      );
      final events = await ref.read(relaySessionProvider.notifier).queryRelay([
        NostrFilter(
          kinds: EventKind.channelWindowPageKinds,
          tags: {
            '#h': [target.channelId],
          },
          limit: 1,
          until: cursor.createdAt,
          extensions: {
            'top_level': true,
            'include_summaries': true,
            'before_id': cursor.eventId,
          },
        ),
      ]);
      final ChannelWindowPage page;
      try {
        page = parseChannelWindowResponse(events, target.channelId, cursor);
      } catch (_) {
        // An unserved or malformed window leaves only the local reply count.
        return null;
      }
      final opener = page.rows
          .where((row) => row.event.id == target.messageId)
          .firstOrNull;
      return threadSummaryFromRelay(target.messageId, opener?.thread);
      // The count is optional. Avoid retrying against the relay budget that sends share.
    }, retry: (_, _) => null);

const _homeThreadSummaryRetention = Duration(minutes: 5);

/// The event id one below [id], or null for the lowest id.
String? _precedingEventId(String id) {
  final value = BigInt.tryParse(id, radix: 16);
  if (id.length != 64 || value == null || value == BigInt.zero) return null;
  return (value - BigInt.one).toRadixString(16).padLeft(64, '0');
}

// The Messages drill-down previews the activity already on this device. Only
// Home initiates the additional history requests used by its richer recaps.
final channelThreadPreviewSnapshotProvider = Provider.autoDispose.family((
  ref,
  String channelId,
) {
  final snapshot = ref.watch(channelTimelineSnapshotProvider(channelId));
  // Timeline publication can run inside a Riverpod lifecycle callback.
  // Coalesce publications and invalidate after that callback has returned.
  var pending = false;
  void changed() {
    if (pending) return;
    pending = true;
    scheduleMicrotask(() {
      if (ref.mounted) ref.invalidateSelf();
    });
  }

  snapshot.addListener(changed);
  ref.onDispose(() => snapshot.removeListener(changed));
  final events = snapshot.value ?? const <NostrEvent>[];
  final byId = {for (final event in events) event.id: event};
  final aux = <String, List<NostrEvent>>{};
  final deletions = <NostrEvent>[];
  final deleted = <String>{};
  for (final event in events) {
    if (event.kind == EventKind.deletion ||
        event.kind == EventKind.nip29DeleteEvent) {
      deletions.add(event);
      deleted.addAll(
        event.tags
            .where((tag) => tag.length > 1 && tag.first == 'e')
            .map((tag) => tag[1]),
      );
    } else if (event.kind == EventKind.reaction ||
        event.kind == EventKind.streamMessageEdit) {
      for (final tag in event.tags) {
        if (tag.length > 1 && tag.first == 'e') {
          (aux[tag[1].toLowerCase()] ??= []).add(event);
        }
      }
    }
  }
  return (
    events: byId,
    aux: aux,
    deletions: deletions,
    deleted: deleted,
    denied: snapshot.value == null,
  );
});

final channelThreadPreviewAuxProvider = Provider.autoDispose
    .family<List<NostrEvent>, MessageAuxTarget>((ref, target) {
      final snapshot = ref.watch(
        channelThreadPreviewSnapshotProvider(target.channelId),
      );
      final history = messageAuxHistoryProvider(target);
      final cached = ref.exists(history) ? ref.watch(history).value : null;
      return mergeThreadEvents([
        ?snapshot.events[target.messageId],
        ...?snapshot.aux[target.messageId],
        ...snapshot.deletions,
        ...?cached,
      ], ref.watch(messageLiveAuxProvider(target)).values);
    });

/// Deletions known from unread tracking, the cached window, or live delivery.
final catchUpParentDeletedProvider = Provider.autoDispose
    .family<bool, MessageAuxTarget>((ref, target) {
      final channels = ref.watch(channelsProvider.notifier);
      final inUnread = ref.watch(
        channelsProvider.select(
          (_) => channels.isUnreadDeleted(
            target.messageId,
            channelId: target.channelId,
          ),
        ),
      );
      final inWindow = ref.watch(
        channelThreadPreviewSnapshotProvider(
          target.channelId,
        ).select((snapshot) => snapshot.deleted.contains(target.messageId)),
      );
      if (inUnread || inWindow) return true;
      bool deletesParent(NostrEvent event) =>
          (event.kind == EventKind.deletion ||
              event.kind == EventKind.nip29DeleteEvent) &&
          event.tags.any(
            (tag) =>
                tag.length > 1 &&
                tag.first == 'e' &&
                tag[1] == target.messageId,
          );
      final live = ref.watch(
        messageLiveAuxProvider(
          target,
        ).select((events) => events.values.any(deletesParent)),
      );
      final history = messageAuxHistoryProvider(target);
      return live ||
          (ref.exists(history) &&
              ref.watch(
                history.select(
                  (result) => result.value?.any(deletesParent) ?? false,
                ),
              ));
    });

final channelThreadPreviewParentProvider = Provider.autoDispose
    .family<NostrEvent?, MessageAuxTarget>((ref, target) {
      final snapshot = ref.watch(
        channelThreadPreviewSnapshotProvider(target.channelId),
      );
      if (snapshot.denied || ref.watch(catchUpParentDeletedProvider(target))) {
        return null;
      }
      final retained = snapshot.events[target.messageId];
      if (retained != null) return retained;
      final parent = catchUpParentProvider(target);
      return ref.exists(parent) ? ref.read(parent).value : null;
    });

final catchUpReactionsProvider = Provider.autoDispose
    .family<List<TimelineReaction>, MessageAuxTarget>((ref, target) {
      final events = ref.watch(messageAuxProvider(target));
      return catchUpMessageReactions(
        events,
        target.messageId,
        ref.watch(myPubkeyProvider),
      );
    });

List<TimelineReaction> catchUpMessageReactions(
  List<NostrEvent> events,
  String messageId,
  String? viewer,
) {
  final deleted = {
    for (final e in events)
      if (e.kind == EventKind.deletion || e.kind == EventKind.nip29DeleteEvent)
        for (final tag in e.tags)
          if (tag.length >= 2 && tag.first == 'e') tag[1],
  };
  return timelineReactionsByMessage(events, deleted, viewer)[messageId] ??
      const [];
}

final _parentBatchProvider = Provider.autoDispose((ref) {
  final session = ref.watch(relaySessionProvider.notifier);
  return RelayReadBatch(
    (ids) => session.fetchHistory(
      NostrFilter(
        ids: ids,
        kinds: EventKind.channelMessageEventKinds,
        limit: ids.length,
      ),
    ),
  );
});

final catchUpParentProvider = FutureProvider.autoDispose
    .family<NostrEvent?, ({String channelId, String messageId})>((
      ref,
      target,
    ) async {
      ref.watch(relayConfigProvider);
      ref.watch(myPubkeyProvider);
      if (ref.read(relaySessionProvider).status != SessionStatus.connected) {
        ref.watch(
          relaySessionProvider.select(
            (s) => s.status == SessionStatus.connected,
          ),
        );
        return null;
      }
      final events = await ref
          .watch(_parentBatchProvider)
          .read(target.messageId);
      final parent = events
          .where(
            (event) =>
                event.id == target.messageId &&
                event.channelId == target.channelId,
          )
          .firstOrNull;
      if (parent != null && ref.mounted) ref.keepAlive();
      return parent;
    });

final _unreadHistoryReadyProvider = FutureProvider<bool>((ref) async {
  ref.watch(myPubkeyProvider);
  ref.watch(relayConfigProvider);
  final connected = ref.watch(
    relaySessionProvider.select(
      (session) => session.status == SessionStatus.connected,
    ),
  );
  final listed = ref.watch(
    channelsProvider.select(
      (channels) => !channels.isLoading && channels.asData != null,
    ),
  );
  if (!connected || !listed) return false;
  await ref.watch(channelsProvider.notifier).waitForUnreadCatchUp();
  return true;
});

final catchUpIncompleteProvider = Provider<bool>((ref) {
  final activity = ref.watch(activityProvider);
  return ref.watch(unreadHistoryIncompleteProvider) ||
      ref.watch(channelsProvider).hasError ||
      activity.hasError ||
      (!activity.isLoading && activity.value?.complete == false);
});

final catchUpCountReadyProvider = Provider<bool>((ref) {
  final history = ref.watch(_unreadHistoryReadyProvider);
  final activity = ref.watch(activityProvider);
  return !ref.watch(catchUpIncompleteProvider) &&
      !history.isLoading &&
      history.asData?.value == true &&
      !activity.isLoading &&
      activity.asData?.value.complete == true &&
      ref.watch(readStateProvider).isReady;
});

final catchUpCountProvider = Provider<int?>((ref) {
  if (ref.watch(myPubkeyProvider) == null) return null;
  return ref.watch(homeVisibleFeedProvider.select((entries) => entries.length));
});

final _homeInboxProvider = Provider(
  (ref) => ref.watch(activityProvider).asData == null
      ? ref.watch(observedInboxItemsProvider)
      : ref.watch(inboxItemsProvider),
);

// A live message changes one channel's revision. Keep the sorted unread
// window and its read markers for the other channels in this account.
typedef _UnreadWindow = ({List<NostrEvent> events, Map<String, int> marks});
final _unreadWindowsProvider = Provider((ref) {
  ref.watch(channelsProvider.notifier);
  ref.watch(relayConfigProvider);
  ref.watch(myPubkeyProvider);
  ref.watch(readStateProvider);
  return <String, ({int revision, _UnreadWindow window})>{};
});

/// Solo and DM recaps and addressed activity for the active identity.
final catchUpFeedProvider = Provider<List<CatchUpEntry>>((ref) {
  final channels = ref.watch(channelsProvider).asData?.value ?? [];
  final reads = ref.watch(readStateProvider);
  final legacy = ref.watch(meGroupsProvider).asData?.value.channels ?? [];
  if (!reads.isReady) return [];
  final result = <CatchUpEntry>[];
  final observed = ref
      .read(channelsProvider.notifier)
      .observedUnreadEventsByChannel;
  final joined = {
    for (final c in channels)
      if (c.isMember && !c.isArchived) c.id: c,
  };
  final dmInbox = <String, Map<String, NostrEvent>>{};
  final local = ref.watch(inboxLocalStateProvider);
  final viewer = ref.watch(myPubkeyProvider);
  for (final row in ref.watch(_homeInboxProvider)) {
    final channel = joined[row.item.channelId];
    if (channel == null ||
        !channel.isDm ||
        isInboxItemDone(
          row,
          markerOf: reads.effectiveTimestamp,
          rawMarkerOf: (id) => reads.contexts[id],
          localUnreadOverrides: local.unreadBaselines,
          localDoneSet: local.doneIds,
        )) {
      continue;
    }
    for (final e in [row.item, ...row.groupItems]) {
      if (!EventKind.channelMessageEventKinds.contains(e.kind) ||
          e.pubkey == viewer ||
          e.displayContent.trim().isEmpty ||
          (isInboxEventRead(e, markerOf: reads.effectiveTimestamp) &&
              !local.unreadBaselines.containsKey(e.id))) {
        continue;
      }
      (dmInbox[channel.id] ??= {})[e.id] = _previewEvent(e);
    }
  }
  final windows = ref.watch(_unreadWindowsProvider);
  windows.removeWhere((id, _) => !joined.containsKey(id));
  _UnreadWindow windowFor(Channel c) {
    final revision = observed is ObservedUnreadSnapshot
        ? observed.revisionOf(c.id)
        : null;
    final cached = windows[c.id];
    if (revision != null && cached?.revision == revision) return cached!.window;
    final events = <NostrEvent>[];
    for (final record
        in observed[c.id]?.values ?? const <ObservedUnreadEvent>[]) {
      // Addressed messages have their own mention or thread card.
      if (!c.isDm && record.activityEvent != null) continue;
      final event = record.recapEvent;
      if (event != null &&
          event.content.trim().isNotEmpty &&
          event.createdAt >
              (observedUnreadEventReadAt(
                    record,
                    c.id,
                    reads.effectiveTimestamp,
                  ) ??
                  0)) {
        events.add(event);
      }
    }
    events.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final window = (
      events: events,
      marks: {for (final e in events) e.id: e.createdAt},
    );
    if (revision != null) windows[c.id] = (revision: revision, window: window);
    return window;
  }

  for (final c in joined.values) {
    if (!c.isDm && !c.isSoloChat(legacy)) continue;
    final window = windowFor(c);
    final events = window.events;
    if (c.isDm) {
      final messages = {...?dmInbox[c.id], for (final e in events) e.id: e};
      final groups = <String?, List<NostrEvent>>{};
      for (final e in messages.values) {
        (groups[threadReferenceOf(e.tags).rootId] ??= []).add(e);
      }
      for (final group in groups.entries) {
        final sorted = group.value
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        final latest = sorted.last;
        final peer = resolveDmChannelDisplayLabel(
          c,
          currentPubkey: viewer,
          names: ref.watch(identityNameSourcesProvider),
        );
        final source =
            'DM with ${isGenericDmChannelName(peer) ? ref.watch(identityNameSourcesProvider).scope([latest.pubkey]).labelFor(latest.pubkey) : peer}';
        result.add((
          id: group.key == null
              ? 'source:${c.id}'
              : 'dm-thread:${c.id}:${group.key}',
          channel: c,
          messageId: latest.id,
          messageKind: latest.kind,
          replyHeadId: latest.parentEventId ?? latest.id,
          replyRootId: threadReferenceOf(latest.tags).rootId ?? latest.id,
          threadId: latest.parentEventId,
          section: 'DMs',
          source: source,
          title: source,
          channelMessages: sorted,
          message: latest.content,
          tags: latest.tags,
          author: latest.pubkey,
          kind: 'Source',
          at: latest.createdAt,
          // Recipient tags on DMs address the conversation's participants.
          mentionIds: const <String>{},
          marks: {for (final e in sorted) e.id: e.createdAt},
        ));
      }
      continue;
    }
    if (events.isEmpty) continue;
    final latest = events.first;
    result.add((
      id: 'source:${c.id}',
      channel: c,
      messageId: latest.id,
      messageKind: latest.kind,
      replyHeadId: threadReferenceOf(latest.tags).parentId ?? latest.id,
      replyRootId: threadReferenceOf(latest.tags).rootId ?? latest.id,
      threadId: isBroadcastReply(latest.tags)
          ? null
          : threadReferenceOf(latest.tags).parentId,
      section: 'Solo',
      source: c.name,
      title: c.name,
      channelMessages: [latest],
      message: latest.content,
      tags: latest.tags,
      author: latest.pubkey,
      kind: 'Source',
      at: latest.createdAt,
      mentionIds: const <String>{},
      marks: window.marks,
    ));
  }
  result.addAll(
    ref
        .watch(_unreadConversationActivityProvider)
        .where((item) => !item.channel.isDm),
  );
  result.sort(_compareHomeCards);
  return result;
});

int _compareHomeCards(CatchUpEntry a, CatchUpEntry b) => a.section == b.section
    ? b.at.compareTo(a.at)
    : a.section.compareTo(b.section);

/// Unread mentions and thread replies addressed to this account.
final _unreadConversationActivityProvider = Provider<List<CatchUpEntry>>((ref) {
  final channels = ref.watch(channelsProvider).asData?.value ?? [];
  final reads = ref.watch(readStateProvider);
  final local = ref.watch(inboxLocalStateProvider);
  final legacy = ref.watch(meGroupsProvider).asData?.value.channels ?? [];
  final inbox = ref.watch(_homeInboxProvider);
  if (!reads.isReady) return [];
  final joined = {
    for (final c in channels)
      if (c.isMember && !c.isArchived) c.id: c,
  };
  final result = <CatchUpEntry>[];
  for (final row in inbox) {
    final e = row.item;
    final c = joined[e.channelId];
    if (c == null) continue;
    final events = {
      for (final event in [e, ...row.groupItems]) event.id: event,
    };
    late final rawReadAt = inboxItemReadAt(
      row,
      markerOf: (id) => reads.contexts[id],
    );
    final unread = events.values.where((event) {
      final baseline = local.unreadBaselines[event.id];
      return reads.isForcedUnread(msgContextKey(event.id)) ||
          !isInboxEventRead(event, markerOf: reads.effectiveTimestamp) ||
          (baseline != null && rawReadAt <= baseline);
    });
    final groups = <String, List<FeedItem>>{};
    for (final event in unread) {
      if (event.category == 'mention' ||
          isThreadReply(event.tags) ||
          isChannelSentReply(event.tags)) {
        (groups[inboxConversationId(event.tags, event.id)] ??= []).add(event);
      }
    }
    for (final group in groups.values) {
      group.sort((a, b) {
        if ((a.category == 'mention') != (b.category == 'mention')) {
          return a.category == 'mention' ? -1 : 1;
        }
        return b.createdAt.compareTo(a.createdAt);
      });
      final event = group.first;
      result.add(
        _unreadCard(
          c,
          group,
          id: event.category == 'mention'
              ? event.id
              : 'thread:${inboxConversationId(event.tags, event.id)}',
          source: c.isSoloChat(legacy) || c.isDm ? c.name : '#${c.name}',
          broadcastInThread: row.threadRootId != null,
        ),
      );
    }
  }
  return result;
});

final channelUnreadCardsProvider = Provider.autoDispose
    .family<List<CatchUpEntry>, String>((ref, channelId) {
      final channel = ref
          .watch(channelsProvider)
          .value
          ?.where((c) => c.id == channelId && c.isMember && !c.isArchived)
          .firstOrNull;
      if (channel == null) return [];
      final groups = ref.watch(
        messagesUnreadGroupsProvider(MessagesUnreadView.cards),
      )[channelId];
      if (groups == null) return [];
      return [
        for (final group in groups)
          _unreadCard(
            channel,
            group,
            id: inboxConversationId(group.first.tags, group.first.id),
            source: channel.isDm ? channel.name : '#${channel.name}',
          ),
      ];
    });

CatchUpEntry _unreadCard(
  Channel channel,
  List<FeedItem> group, {
  required String id,
  required String source,
  bool broadcastInThread = false,
}) {
  // Preserve an unread opener even when a newer mention represents the inbox row.
  final event =
      group
          .where(
            (event) =>
                event.category == 'mention' &&
                threadReferenceOf(event.tags).parentId == null,
          )
          .firstOrNull ??
      group.first;
  final mention = event.category == 'mention';
  final thread = threadReferenceOf(event.tags);
  final replies =
      [
        for (final reply in group)
          if (threadReferenceOf(reply.tags).parentId != null)
            _previewEvent(reply),
      ]..sort((a, b) {
        final time = a.createdAt.compareTo(b.createdAt);
        return time != 0 ? time : a.id.compareTo(b.id);
      });
  return (
    id: id,
    channel: channel,
    messageId: event.id,
    messageKind: event.kind,
    threadId: isBroadcastReply(event.tags) && !broadcastInThread
        ? null
        : thread.parentId,
    replyHeadId: thread.parentId ?? event.id,
    replyRootId: thread.rootId ?? event.id,
    section: mention ? 'Mentions' : 'Thread replies',
    source: source,
    title: event.displayContent,
    channelMessages: replies,
    message: event.displayContent,
    tags: event.tags,
    author: event.pubkey,
    kind: mention ? 'Mentions' : 'Threads',
    at: event.createdAt,
    mentionIds: {
      for (final item in group)
        if (!channel.isDm && item.category == 'mention') item.id,
    },
    marks: {for (final item in group) item.id: item.createdAt},
  );
}

NostrEvent _previewEvent(FeedItem event) => NostrEvent(
  id: event.id,
  kind: event.kind,
  pubkey: event.pubkey,
  createdAt: event.createdAt,
  content: event.displayContent,
  tags: event.tags,
  sig: '',
);
