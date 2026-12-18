import 'dart:async';
import '../../shared/activity/solo_preview.dart';
import '../../shared/agents/quiet_agent_messages.dart';
import '../../shared/agents/is_quiet_agent_message.dart';
import '../../shared/relay/channel_event_order.dart';
import '../channels/edit_authority.dart';

import '../channels/dm_channel_labels.dart';
import '../../shared/identity_names/identity_names_provider.dart';
import '../channels/channel_messages_provider.dart';
import '../channels/timeline_message.dart';
import '../../shared/relay/channel_window.dart';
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
import '../channels/unread_badge/unread_badge_provider.dart';
import '../activity/inbox_local_state_provider.dart';
import '../activity/inbox_read_state.dart';
import '../channels/channel.dart';
import '../channels/channels_page/messages_activity.dart';
import '../../shared/relay/thread_reference.dart';
import '../channels/channels_provider.dart';
import '../channels/unread_badge/observed_unread_event.dart';

import '../../shared/auth/auth.dart';

part 'catch_up_snapshot.dart';
part 'attention.dart';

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

/// A message whose reactions can appear in a Home recap.
typedef CatchUpReactionTarget = ({String channelId, String messageId});

// Cards built in one frame share a relay read. Providers for individual IDs
// retain their results while mounted when another card gains a message.
class _HomeHistoryBatch {
  _HomeHistoryBatch(this.fetch);
  final Future<List<NostrEvent>> Function(List<String>) fetch;
  final _pending = <String, Completer<List<NostrEvent>>>{};

  Future<List<NostrEvent>> read(String id) {
    if (_pending.isEmpty) scheduleMicrotask(_flush);
    return _pending.putIfAbsent(id, Completer<List<NostrEvent>>.new).future;
  }

  Future<void> _flush() async {
    final pending = Map.of(_pending);
    _pending.clear();
    final ids = pending.keys.toList();
    for (var i = 0; i < ids.length; i += 32) {
      final batch = ids.skip(i).take(32).toList();
      try {
        final events = await fetch(batch);
        for (final id in batch) {
          pending[id]!.complete(events);
        }
      } catch (error, stack) {
        for (final id in batch) {
          pending[id]!.completeError(error, stack);
        }
      }
    }
  }
}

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

final _auxBatchProvider = Provider.autoDispose
    .family<_HomeHistoryBatch, String>((ref, channelId) {
      final session = ref.watch(relaySessionProvider.notifier);
      return _HomeHistoryBatch(
        (ids) =>
            readChannelMessageAux(session, channelId, ids, includeEdits: true),
      );
    });

final catchUpReactionHistoryProvider = FutureProvider.autoDispose
    .family<List<NostrEvent>, CatchUpReactionTarget>((ref, target) async {
      ref.watch(relayConfigProvider);
      ref.watch(myPubkeyProvider);
      if (ref.read(relaySessionProvider).status != SessionStatus.connected) {
        ref.watch(
          relaySessionProvider.select(
            (s) => s.status == SessionStatus.connected,
          ),
        );
        return const [];
      }
      final index = ref.watch(_homeAuxIndexProvider);
      final snapshotScope = ref.read(homeFeedSnapshotScopeProvider);
      final keep = ref.keepAlive();
      index.reading++;
      try {
        final batch = await ref
            .watch(_auxBatchProvider(target.channelId))
            .read(target.messageId);
        final targeted = {
          for (final event in batch)
            if ((event.kind == EventKind.reaction ||
                    event.kind == EventKind.streamMessageEdit) &&
                event.tags.any(
                  (t) =>
                      t.length >= 2 &&
                      t.first == 'e' &&
                      t[1] == target.messageId,
                ))
              event.id: event,
        };
        for (final id in targeted.keys) {
          index.auxTargets[id] = target;
        }
        if (snapshotScope != null &&
            ref.mounted &&
            ref.read(homeFeedSnapshotScopeProvider) == snapshotScope &&
            targeted.values.any(
              (event) => event.kind == EventKind.streamMessageEdit,
            )) {
          pruneHomeFeedTargets(ref, {target.messageId});
        }
        return [
          ...targeted.values,
          for (final event in [...batch, ...index.pendingDeletes.values])
            if ((event.kind == EventKind.deletion ||
                    event.kind == EventKind.nip29DeleteEvent) &&
                (event.channelId == null ||
                    event.channelId == target.channelId) &&
                event.tags.any(
                  (t) =>
                      t.length >= 2 &&
                      t.first == 'e' &&
                      targeted.containsKey(t[1]),
                ))
              event,
        ];
      } catch (_) {
        keep.close();
        rethrow;
      } finally {
        if (--index.reading == 0) index.pendingDeletes.clear();
      }
    });

typedef HomeAuxObserver = void Function() Function(void Function(NostrEvent));
final homeAuxObserverProvider = Provider<HomeAuxObserver>(
  (ref) => ref.watch(relaySessionProvider.notifier).addLiveEventObserver,
);

/// One observer routes live changes only to messages requested in this session.
class _HomeAuxIndex {
  final messages = <String, CatchUpReactionTarget>{};
  final auxTargets = <String, CatchUpReactionTarget>{};
  final updates = <CatchUpReactionTarget, void Function(NostrEvent)>{};

  // A delete can arrive after a history request starts but before its
  // reaction IDs are indexed. Keep these only until the reads complete.
  final pendingDeletes = <String, NostrEvent>{};
  int reading = 0;

  void observe(NostrEvent event) {
    final deletion =
        event.kind == EventKind.deletion ||
        event.kind == EventKind.nip29DeleteEvent;
    if (!deletion &&
        event.kind != EventKind.reaction &&
        event.kind != EventKind.streamMessageEdit) {
      return;
    }
    if (deletion && reading > 0) pendingDeletes[event.id] = event;
    final targets = <CatchUpReactionTarget>{};
    for (final tag in event.tags) {
      if (tag.length < 2 || tag.first != 'e') continue;
      final target = messages[tag[1]] ?? auxTargets[tag[1]];
      if (target == null ||
          (event.channelId != null && target.channelId != event.channelId)) {
        continue;
      }
      targets.add(target);
      if (!deletion) auxTargets[event.id] = target;
    }
    for (final target in targets) {
      updates[target]?.call(event);
    }
  }
}

final _homeAuxIndexProvider = Provider((ref) {
  ref.watch(relayConfigProvider);
  ref.watch(myPubkeyProvider);
  final index = _HomeAuxIndex();
  ref.onDispose(ref.watch(homeAuxObserverProvider)(index.observe));
  return index;
});

class _MessageLiveAux extends Notifier<Map<String, NostrEvent>> {
  _MessageLiveAux(this.target);
  final CatchUpReactionTarget target;

  @override
  Map<String, NostrEvent> build() {
    final index = ref.watch(_homeAuxIndexProvider);
    index.messages[target.messageId] = target;
    index.updates[target] = (event) {
      if (!state.containsKey(event.id)) state = {...state, event.id: event};
    };
    ref.onDispose(() => index.updates.remove(target));
    return const {};
  }
}

final _messageLiveAuxProvider =
    NotifierProvider.family<
      _MessageLiveAux,
      Map<String, NostrEvent>,
      CatchUpReactionTarget
    >(_MessageLiveAux.new);

final catchUpMessageAuxProvider = Provider.autoDispose
    .family<List<NostrEvent>, CatchUpReactionTarget>((ref, target) {
      final history =
          ref.watch(catchUpReactionHistoryProvider(target)).value ??
          const <NostrEvent>[];
      final live = ref.watch(_messageLiveAuxProvider(target)).values;
      return mergeThreadEvents(history, live);
    });

List<NostrEvent> _watchSnapshot(
  Ref ref,
  ValueNotifier<List<NostrEvent>?> snapshot,
) {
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
  return snapshot.value ?? const <NostrEvent>[];
}

SoloPreview? watchSoloPreview(WidgetRef ref, SoloPreviewKey key) =>
    ref.watch(soloPreviewProvider(key));

/// Observe only history the user has already opened. A cold chat has no preview.
final soloPreviewProvider = Provider.autoDispose
    .family<SoloPreview?, SoloPreviewKey>((ref, key) {
      final snapshot = ref.watch(
        key.personal
            ? personalTimelineSnapshotProvider(key.channel)
            : channelTimelineSnapshotProvider(key.channel),
      );
      final events = _watchSnapshot(ref, snapshot);
      if (events.isEmpty) return null;
      final quiet = ref.watch(quietAgentMessagesProvider);
      final authority = cachedEditAuthority(ref, events);
      final (:deletedIds, :edits) = timelineMutations(
        events,
        agentOwners: authority.owners,
        relayPubkey: authority.relayKey,
      );
      SoloPreview? latest;
      for (final original in events) {
        if ((key.target != null && original.id != key.target) ||
            original.pubkey == key.viewer ||
            !EventKind.channelMessageEventKinds.contains(original.kind) ||
            deletedIds.contains(original.id) ||
            (latest != null &&
                compareChannelTimelineEventsChronologically(
                      original,
                      latest.original,
                    ) <=
                    0)) {
          continue;
        }
        final effective = edits[original.id.toLowerCase()] ?? original;
        if (effective.content.trim().isEmpty ||
            isQuietAgentMessage(effective.tags) ||
            quiet.isQuiet(
              original,
              channelType: 'stream',
              channelId: key.channel,
            )) {
          continue;
        }
        latest = (
          original: original,
          content: effective.content,
          tags: effective.tags,
        );
        if (key.target != null) break;
      }
      if (latest == null) return null;
      // A covered chat can detach from live delivery. Reuse Home’s observer
      // for the selected message without asking for more history.
      final original = latest.original;
      final live = ref.watch(
        _messageLiveAuxProvider((
          channelId: key.channel,
          messageId: original.id,
        )),
      );
      if (live.isEmpty) return latest;
      final mutations = [
        original,
        for (final e in events.followedBy(live.values))
          if (e.kind == EventKind.streamMessageEdit ||
              e.kind == EventKind.deletion ||
              e.kind == EventKind.nip29DeleteEvent)
            e,
      ];
      final evidence = cachedEditAuthority(ref, mutations);
      final resolved = timelineMutations(
        mutations,
        agentOwners: evidence.owners,
        relayPubkey: evidence.relayKey,
      );
      if (resolved.deletedIds.contains(original.id)) return null;
      final current = resolved.edits[original.id.toLowerCase()] ?? original;
      if (current.content.trim().isEmpty || isQuietAgentMessage(current.tags)) {
        return null;
      }
      return (original: original, content: current.content, tags: current.tags);
    });

// The Messages drill-down previews the activity already on this device. Only
// Home initiates the additional history requests used by its richer recaps.
final channelThreadPreviewSnapshotProvider = Provider.autoDispose.family((
  ref,
  String channelId,
) {
  final snapshot = ref.watch(channelTimelineSnapshotProvider(channelId));
  final events = _watchSnapshot(ref, snapshot);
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
    .family<List<NostrEvent>, CatchUpReactionTarget>((ref, target) {
      final snapshot = ref.watch(
        channelThreadPreviewSnapshotProvider(target.channelId),
      );
      final history = catchUpReactionHistoryProvider(target);
      final cached = ref.exists(history) ? ref.watch(history).value : null;
      return mergeThreadEvents([
        ?snapshot.events[target.messageId],
        ...?snapshot.aux[target.messageId],
        ...snapshot.deletions,
        ...?cached,
      ], ref.watch(_messageLiveAuxProvider(target)).values);
    });

/// Deletions known from unread tracking, the cached window, or live delivery.
final catchUpParentDeletedProvider = Provider.autoDispose
    .family<bool, CatchUpReactionTarget>((ref, target) {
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
        _messageLiveAuxProvider(
          target,
        ).select((events) => events.values.any(deletesParent)),
      );
      final history = catchUpReactionHistoryProvider(target);
      return live ||
          (ref.exists(history) &&
              ref.watch(
                history.select(
                  (result) => result.value?.any(deletesParent) ?? false,
                ),
              ));
    });

final channelThreadPreviewParentProvider = Provider.autoDispose
    .family<NostrEvent?, CatchUpReactionTarget>((ref, target) {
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
    .family<List<TimelineReaction>, CatchUpReactionTarget>((ref, target) {
      final events = ref.watch(catchUpMessageAuxProvider(target));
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
  return _HomeHistoryBatch(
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
  final cached = ref.watch(homeCachedFeedProvider);
  if (cached != null) return cached.length;
  return ref.watch(_attentionInventoryProvider).count;
});

// Reconnect refreshes retain AsyncData. A relay change reloads the
// dependency as AsyncLoading, whose previous value belongs to the old relay.
final _activityAvailableProvider = Provider(
  (ref) => ref.watch(activityProvider.select((feed) => feed.asData != null)),
);

final _homeInboxProvider = Provider(
  (ref) => !ref.watch(_activityAvailableProvider)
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

typedef _DmGroup = ({Channel channel, String? root, List<NostrEvent> messages});

/// Live previews for the two Inbox pages only.
final _catchUpGroupsProvider = Provider.autoDispose((ref) {
  final dms = <_DmGroup>[];
  final channels = ref.watch(channelsProvider).asData?.value ?? [];
  final reads = ref.watch(readStateProvider);
  final legacy = ref.watch(meGroupsProvider).asData?.value.channels ?? [];
  if (!reads.isReady) return (entries: <CatchUpEntry>[], dms: dms);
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
    if (channel == null || !channel.isDm) continue;
    for (final e in _unreadRowEvents(row, reads, local)) {
      if (!_dmMessage(e, viewer)) continue;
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
    if (revision != null && cached?.revision == revision) {
      return cached!.window;
    }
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
    if (revision != null) {
      windows[c.id] = (revision: revision, window: window);
    }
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
        dms.add((channel: c, root: group.key, messages: group.value));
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
  return (entries: result, dms: dms);
});

final catchUpFeedProvider = Provider.autoDispose<List<CatchUpEntry>>((ref) {
  final groups = ref.watch(_catchUpGroupsProvider);
  final result = [...groups.entries];
  final viewer = ref.watch(myPubkeyProvider);
  for (final group in groups.dms) {
    final c = group.channel;
    final sorted = [...group.messages]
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
      id: group.root == null
          ? 'source:${c.id}'
          : 'dm-thread:${c.id}:${group.root}',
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
  result.sort(_compareHomeCards);
  return result;
});

int _compareHomeCards(CatchUpEntry a, CatchUpEntry b) {
  if (a.section != b.section) return a.section.compareTo(b.section);
  // Relay timestamps have second precision. Keep ties in relay history
  // order even if the saved feed and live queries enumerate them differently.
  final time = b.at.compareTo(a.at);
  return time != 0 ? time : _tieId(a).compareTo(_tieId(b));
}

String _tieId(CatchUpEntry entry) {
  var id = entry.messageId;
  for (final mark in entry.marks.entries) {
    if (mark.value == entry.at && mark.key.compareTo(id) < 0) id = mark.key;
  }
  return id;
}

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
    final unread = _unreadRowEvents(row, reads, local);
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
  bool addressed(FeedItem event) =>
      isAddressedUnread(event, isDm: channel.isDm);
  // Preserve an unread opener even when a newer mention represents the inbox row.
  final event =
      group
          .where(
            (event) =>
                addressed(event) &&
                threadReferenceOf(event.tags).parentId == null,
          )
          .firstOrNull ??
      group.first;
  final mention = addressed(event);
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
