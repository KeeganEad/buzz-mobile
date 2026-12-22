import '../../shared/widgets/magnetic_stack.dart';
import 'package:buzz/shared/widgets/expressive_list.dart';
import 'package:buzz/shared/widgets/feedback_snackbar.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';

import 'dart:async';
import '../../shared/widgets/reduce_motion.dart';
import '../../shared/widgets/unread_exit.dart';
import 'dart:math' show max;

import '../../shared/widgets/ios_message_create_button.dart';
import '../../shared/widgets/inbox_read_swipe.dart';
import '../../shared/widgets/mobile_tab_footer_backdrop.dart'
    show expressiveToolbar;
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/ios_scroll_to_top.dart';
import '../../shared/widgets/ios_navigation_metrics.dart';
import '../../shared/widgets/ios_navigation_bar.dart' show IosNavigationBar;
import '../../shared/widgets/top_edge_fade.dart';
import '../../shared/widgets/top_level_page_header.dart';

import 'package:duo_kit/duo_kit.dart' show FoldGeometry;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show
        RenderProxySliver,
        RenderSliverList,
        SliverGeometry,
        SliverPhysicalParentData,
        OpacityLayer;
import 'package:flutter/services.dart';
import '../../shared/widgets/agent_navigation_icon.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';

import '../../shared/identity_names/identity_names_provider.dart';
import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/mentions/mention_tags.dart';
import '../../shared/relay/relay.dart';
import '../../shared/relay/thread_reference.dart';
import '../../shared/theme/theme.dart';
import '../../shared/theme/expressive.dart' show ConversationHeaderSurface;
import '../../shared/utils/string_utils.dart';
import '../../shared/widgets/sheet_action_section.dart';
import '../../shared/widgets/avatar_image.dart';
import '../../shared/widgets/avatar_shape.dart';
import '../../shared/widgets/anchored_popover_menu.dart';
import '../../shared/widgets/silent_refresh.dart';
import '../../shared/widgets/buzz_loading_indicator.dart';
import '../../shared/widgets/duo_toolbar.dart';
import '../../shared/widgets/frosted_app_bar.dart';
import '../../shared/widgets/pinned_activity_controls.dart';
import '../../shared/widgets/tablet_inbox_header.dart';
import '../../shared/widgets/tablet_inbox_scaffold.dart';
import '../../shared/widgets/modal_presentation.dart';
import '../../shared/widgets/bottom_up_page_route.dart';
import '../../shared/widgets/use_clock.dart';
import '../../shared/widgets/use_scroll_to_top_on.dart';
import '../channels/channel.dart';
import '../channels/open_conversation.dart';
import '../channels/channel_identity_names_provider.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channels_provider.dart';
import '../channels/me/me_page.dart';
import '../channels/dm_channel_labels.dart';
import '../channels/message_content.dart';
import '../channels/message_content/preview_text.dart'
    show messagePreviewIdentityKeys;
import '../../shared/read_state/read_state_format.dart';
import '../../shared/reminders/remind_me_later_sheet.dart';
import '../../shared/reminders/reminder_service.dart'
    show ReminderTarget, reminderServiceProvider;
import '../channels/thread_follows/thread_follows_provider.dart';
import '../../shared/read_state/read_state_provider.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/profile/user_profile.dart';
import 'activity_provider.dart';
import 'activity_reader_mentions.dart';
import '../../shared/drafts/compose_drafts_provider.dart';
import 'dm_resurface.dart';
import '../../shared/activity/feed_item.dart';
import '../../shared/activity/thread_participation.dart';
import 'inbox_item.dart';
import 'inbox_local_state_provider.dart';
import 'inbox_read_state.dart';
import '../channels/unread_badge/observed_unread_event.dart';
import 'reminders_provider.dart' hide ReminderTarget;

part 'activity_page/header_actions.dart';
part 'activity_page/sections.dart';
part 'activity_page/retained_rows.dart';
part 'activity_page/inbox_row.dart';
part 'activity_page/lists.dart';
part 'activity_page/standalone_scaffold.dart';
part 'activity_page/status_views.dart';

/// Conversation-oriented Activity inbox.
///
/// Matches desktop's Home inbox item design and semantics (see
/// `desktop/src/features/home/ui/InboxListPane.tsx`): full sender avatar +
/// name, destination chip, time,
/// message preview — while keeping mobile's list → canonical destination
/// navigation. Row taps deep-link to the represented message (oldest unread
/// for grouped conversations) rather than just opening the channel.
const _activityTypeOptions = {
  InboxFilter.all: 'All',
  InboxFilter.thread: 'Threads',
  InboxFilter.mention: 'Mentions',
  InboxFilter.dm: 'DMs',
  InboxFilter.reminders: 'Reminders',
  InboxFilter.drafts: 'Drafts',
};

enum ActivitySort { chronological, unreadFirst }

// Roll in the order the choices appear in the sheet, including sender changes.
({String text, int order}) activityFilterTitle(
  InboxFilter type,
  String sender,
) {
  final order =
      _activityTypeOptions.keys.toList().indexOf(type) * _senderOptions.length;
  final label = _activityTypeOptions[type]!;
  if (type == InboxFilter.drafts || type == InboxFilter.reminders) {
    return (text: label, order: order);
  }
  final base = type == InboxFilter.all ? 'All Activity' : label;
  return (
    text: sender == 'Anyone' ? base : '$base · $sender',
    order: order + _senderOptions.keys.toList().indexOf(sender),
  );
}

/// Snapshot only the openers that can move between these two filters.
/// Participation itself is mutable, so compare membership by value.
@immutable
class _JoinedOpeners {
  const _JoinedOpeners(this.ids);
  final Set<String> ids;

  @override
  bool operator ==(Object other) =>
      other is _JoinedOpeners && setEquals(ids, other.ids);

  @override
  int get hashCode => Object.hashAllUnordered(ids);
}

class ActivityPage extends HookConsumerWidget {
  const ActivityPage({
    this.tabReselection,
    this.visible = true,
    this.showClose = true,
    this.segmentControl,
    this.stickyDates = false,
    this.showSegments = true,
    this.typeFilter,
    this.senderFilter,
    this.sortOrder,
    this.attentionGroups,
    this.manualChannels,
    this.leading,
    this.actions = const [],
    super.key,
  });

  /// Hidden tabs stay mounted, but leaving ends the current unread grouping.
  final bool visible;
  final ValueNotifier<InboxFilter>? typeFilter;
  final ValueNotifier<String>? senderFilter;
  final ValueListenable<ActivitySort>? sortOrder;
  final Widget? segmentControl;
  final bool stickyDates;
  final bool showSegments;
  final Provider<List<AttentionGroup>?>? attentionGroups;
  final Provider<List<Channel>>? manualChannels;

  /// Community and search controls for the top-level tab.
  final Widget? leading;
  final List<Widget> actions;

  /// Shows a close control. Off when Activity is a top-level tab.
  final bool showClose;

  /// Notifies this page when its already-selected tab is tapped again.
  final ValueListenable<int>? tabReselection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final today = useToday();
    final feedAsync = ref.watch(activityProvider);
    final channelsAsync = ref.watch(channelsProvider);
    final localType = useValueNotifier(InboxFilter.all);
    final localSender = useValueNotifier('Anyone');
    final filter = useListenable(typeFilter ?? localType);
    final display = useListenable(sortOrder)?.value ?? ActivitySort.unreadFirst;
    final sender = useListenable(senderFilter ?? localSender);
    final agents = ref.watch(knownAgentPubkeysProvider);
    final profiles = ref.watch(userCacheProvider);
    final scrollController = useScrollController();
    useScrollToTopOn(tabReselection, scrollController);
    final filterHeight = topLevelFilterRowHeight(context);

    final readState = ref.watch(readStateProvider);
    final localState = ref.watch(inboxLocalStateProvider);
    final drafts = ref.watch(composeDraftsProvider);
    // Keep loaded rows on refresh, but a new community can inherit the
    // old feed while loading. Its channel list already owns its own rows.
    final relay = ref.watch(relayConfigProvider);
    final loadedFor = useRef<RelayConfig?>(null);
    if (feedAsync.asData != null) loadedFor.value = relay;
    final hasLoaded = loadedFor.value == relay;
    final allItems = ref.watch(
      hasLoaded ? inboxItemsProvider : observedInboxItemsProvider,
    );
    final myPk = ref.watch(myPubkeyProvider);
    // Retain opened rows only while the list stays beside the conversation.
    // A compact chat uses the same controller but covers the list.
    final beside = DuoToolbarScope.besideConversationOf(context);
    final splitIos = defaultTargetPlatform == TargetPlatform.iOS && beside;
    final pane = visible && beside
        ? ConversationPaneScope.maybeOf(context)
        : null;
    final selectedId = pane?.selectedId;
    InboxItem? selectedSolo;

    // The current read, whose `complete` says whether a source failed.
    final feed = feedAsync.asData?.value;

    final channels = channelsAsync.asData?.value ?? const <Channel>[];
    final channelById = {for (final c in channels) c.id: c};

    int? markerOf(String contextId) => readState.effectiveTimestamp(contextId);
    final groups = attentionGroups == null ? null : ref.watch(attentionGroups!);
    final attentionRows = <InboxItem>{};
    final soloMarks = <InboxItem, Map<String, int>>{};
    bool isDone(InboxItem item) =>
        !attentionRows.contains(item) &&
        !item.groupItems.any(
          (e) => readState.isForcedUnread(msgContextKey(e.id)),
        ) &&
        isInboxItemDone(
          item,
          markerOf: markerOf,
          rawMarkerOf: (contextId) => readState.contexts[contextId],
          localUnreadOverrides: localState.unreadBaselines,
          localDoneSet: localState.doneIds,
        );

    // Rows mark channel bot members as agents, so the sender filter does too.
    final channelAgents = <String, Set<String>>{};
    bool includesSender(FeedItem e) {
      if (sender.value == 'Anyone') return true;
      final pk = e.pubkey.toLowerCase();
      final channelId = e.channelId;
      final known = channelId == null
          ? agents
          : channelAgents.putIfAbsent(
              channelId,
              () => ref.watch(agentMentionPubkeysProvider(channelId)),
            );
      final isAgent = known.contains(pk) || profiles[pk]?.ownerPubkey != null;
      return sender.value == 'Agents' ? isAgent : !isAgent;
    }

    // Mentions, Threads and sender filters apply to each event before
    // regrouping, so a row shows the matching activity rather than a later
    // unrelated message from the same conversation.
    final byThread = filter.value == InboxFilter.thread;
    final byMention = filter.value == InboxFilter.mention;
    final mentions = {
      if (byThread || byMention)
        for (final group in [
          ...allItems.map((item) => item.groupItems),
          ...?groups?.map((group) => group.events),
        ])
          for (final event in group)
            if (event.category == 'mention') event.id,
    };
    final joined = mentions.isEmpty
        ? const <String>{}
        : ref
              .watch(
                threadParticipationProvider.select(
                  (participation) => _JoinedOpeners({
                    for (final id in mentions)
                      if (participation.contains(myPk, id)) id,
                  }),
                ),
              )
              .ids;

    bool matches(FeedItem e) =>
        (!byMention || (e.category == 'mention' && !joined.contains(e.id))) &&
        (!byThread || isThreadReply(e.tags) || joined.contains(e.id)) &&
        includesSender(e);
    bool isDm(String id) =>
        (channelById[id]?.isDm ?? false) ||
        ref.read(channelsProvider.notifier).hiddenDmIds.contains(id);
    final covered = <String>{};
    if (groups != null) {
      for (final group in groups) {
        covered.addAll(group.events.map((e) => e.id));
        covered.addAll(group.soloMarks.keys);
        final events = group.events.where(matches).toList();
        if (events.isEmpty) continue;
        final row = buildInboxItems(events, isDmChannel: isDm).first;
        attentionRows.add(row);
        if (selectedId != null && group.soloMarks.containsKey(selectedId)) {
          selectedSolo = row;
        }
        if (group.soloMarks.isNotEmpty &&
            sender.value == 'Anyone' &&
            !byMention &&
            !byThread) {
          soloMarks[row] = group.soloMarks;
        }
      }
    }
    final candidates = buildInboxItems(
      allItems
          .expand((i) => i.groupItems)
          .where((e) => !covered.contains(e.id) && matches(e)),
      isDmChannel: isDm,
    );
    if (groups != null) {
      candidates.addAll(attentionRows);
      candidates.sort(
        (a, b) => b.latestActivityAt.compareTo(a.latestActivityAt),
      );
    }
    final rowsArePartial = byThread || byMention || sender.value != 'Anyone';
    final visibleItems = [
      for (final item in candidates)
        if (byThread || matchesInboxFilter(item, filter.value)) item,
    ];

    // An unread group can disappear before the first selected frame. Keep
    // its presentation separate from the live read state and badge count.
    bool matchesSelection(InboxItem item) =>
        item == selectedSolo || item.groupItems.any((e) => e.id == selectedId);
    final opened = useListenable(
      useValueNotifier<Map<String, _HeldActivity>>(const {}, [
        myPk,
        relay.baseUrl,
        pane,
        visible,
        filter.value,
        sender.value,
        display,
      ]),
    );
    // A closed DM may finish reopening after the filter or account changes.
    final currentVisit = useRef(opened)..value = opened;
    final retained = _retainActivityRows(
      opened.value,
      visibleItems,
      channelById,
      ref.read(channelsProvider.notifier),
    );
    void releaseRow(InboxItem item) {
      if (!retained.containsKey(item)) return;
      final ids = groupedInboxItemIds(item).toSet();
      opened.value = {...opened.value}
        ..removeWhere(
          (id, row) =>
              ids.contains(id) ||
              ids.contains(row.item.id) ||
              identical(item, row.item),
        );
    }

    final reduce = reduceMotionOf(context);
    final explicit = {
      for (final entry in retained.entries)
        if (entry.value.action != null) entry.key.id,
    };
    final leaving = {
      for (final row in retained.keys)
        if (explicit.contains(row.id) || !matchesSelection(row)) row.id: row,
    };
    final exits = useUnreadExits(
      context,
      visit: opened,
      leaving: leaving.keys,
      immediate: explicit,
      reduce: reduce,
      onComplete: (id) {
        final row = leaving[id];
        if (row != null &&
            currentVisit.value == opened &&
            (explicit.contains(id) ||
                !row.groupItems.any((e) => e.id == pane?.selectedId))) {
          releaseRow(row);
        }
      },
    );

    // Preload sender profiles for visible rows, and for every author while a
    // sender filter needs their agent ownership.
    final preloadPubkeys = {
      if (sender.value != 'Anyone')
        for (final item in allItems)
          for (final e in item.groupItems) e.pubkey.toLowerCase(),
      for (final item in visibleItems) item.item.pubkey.toLowerCase(),
      for (final item in visibleItems)
        ...mentionedPubkeysFromTags(item.item.tags),
    }.toList()..sort();
    final preloadPubkeysKey = preloadPubkeys.join('\u0000');
    useEffect(() {
      ref.read(userCacheProvider.notifier).preload(preloadPubkeys);
      return null;
    }, [preloadPubkeysKey]);

    // A filtered row holds only part of its conversation. Its synced thread
    // or channel marker is one watermark, so advance it through every event
    // that is now read (shown here, or already read) and stop just before the
    // first unread event the filter hides. Shown events past that point get
    // local per-message marks until the hidden one is read too.
    void markPartialRowRead(
      InboxItem item,
      String channelId, {
      required bool isDmRow,
    }) {
      final notifier = ref.read(readStateProvider.notifier);
      final shown = {
        for (final e in [item.item, ...item.groupItems]) e.id: e,
      };
      final rootId = isDmRow ? null : item.threadRootId;
      bool inContext(FeedItem e) =>
          e.channelId == channelId &&
          (isDmRow || !readsByOwnMark(e)) &&
          (rootId == null ||
              (isThreadReply(e.tags) &&
                  threadReferenceOf(e.tags).rootId == rootId));
      // The current list and marks, read at the tap: a menu can outlive the
      // build, and the watermark stops short of what arrived meanwhile.
      final loadedNow = loadedFor.value == ref.read(relayConfigProvider);
      final current = ref.read(
        loadedNow ? inboxItemsProvider : observedInboxItemsProvider,
      );
      final reads = ref.read(readStateProvider);
      bool unseen(FeedItem e) =>
          !shown.containsKey(e.id) &&
          !isInboxEventRead(e, markerOf: reads.effectiveTimestamp);
      final events = {
        for (final e in [
          ...current.expand((i) => i.groupItems),
          ...shown.values,
        ])
          if (inContext(e)) e.id: e,
      }.values.toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      int? cap;
      for (final e in events) {
        if (unseen(e)) {
          // Never past where the scan had got to (ties included).
          if (cap == null || cap >= e.createdAt) cap = e.createdAt - 1;
          break;
        }
        cap = e.createdAt;
      }
      // One the menu's list held that has since dropped out of the current
      // list, still unread, only lowers the watermark.
      for (final e in allItems.expand((i) => i.groupItems)) {
        if (cap != null && e.createdAt <= cap && inContext(e) && unseen(e)) {
          cap = e.createdAt - 1;
        }
      }
      // With no shown event in context, the row holds only replies read by
      // their own marks, and no watermark is due.
      final watermark = shown.values.any(inContext) ? cap : null;
      if (watermark != null) {
        notifier.markContextRead(
          rootId == null ? channelId : threadContextKey(rootId),
          watermark,
          explicit: true,
        );
      }
      for (final e in shown.values) {
        if (inContext(e) && watermark != null && e.createdAt <= watermark) {
          continue;
        }
        notifier.markContextRead(
          msgContextKey(e.id),
          e.createdAt,
          explicit: true,
        );
      }
    }

    // The catch-up scope covering a row: its thread, or its whole channel
    // for a DM or top-level row.
    String? scopeOf(InboxItem item) {
      final threadRootId = item.conversationId.startsWith('dm:')
          ? null
          : item.threadRootId;
      return threadRootId != null
          ? threadContextKey(threadRootId)
          : item.item.channelId;
    }

    // A swipe captures the displayed IDs. Check the current window again
    // on release so a late, older event cannot be read by accident.
    String? readFrontier(InboxItem item, String id, Map<String, int> marks) {
      final directory = ref.read(channelsProvider.notifier);
      final feed = ref.read(activityProvider);
      if (!directory.hasCompleteUnreadWindow(id) ||
          feed.isLoading ||
          feed.asData?.value.complete != true ||
          // Nor while the group read is not current: an older group mention
          // not yet shown could lie past the frontier.
          !groupReadMarksMayReachPastFrom(ref)) {
        return null;
      }
      final current = ref.read(attentionGroups!);
      if (current == null) return null;
      final observed = directory.observedUnreadEventsByChannel[id];
      bool missing(String key, int at) =>
          at <= item.latestActivityAt && !marks.containsKey(key);
      final notifier = ref.read(readStateProvider.notifier);
      final solo = soloMarks.containsKey(item);
      if (solo) {
        if (!marks.keys.every(
          (key) => observed?[key]?.channelCatchUp == true,
        )) {
          return null;
        }
        for (final g in current) {
          if (g.events.first.channelId == id &&
              g.soloMarks.entries.any((m) => missing(m.key, m.value))) {
            return null;
          }
        }
        final frontier = activityContextKey(id);
        return notifier.coversUndisplayedMark(id, frontier, marks)
            ? null
            : frontier;
      }
      final root = item.threadRootId;
      final threadOnly =
          root != null &&
          item.groupItems.every(
            (e) =>
                isThreadReply(e.tags) &&
                threadReferenceOf(e.tags).rootId == root,
          );
      if (!threadOnly && !isDm(id)) return null;
      bool hidden(FeedItem e) =>
          e.channelId == id &&
          missing(e.id, e.createdAt) &&
          (!threadOnly || threadReferenceOf(e.tags).rootId == root);
      if (current.any((g) => g.events.any(hidden))) return null;
      final reads = ref.read(readStateProvider);
      final frontier = threadOnly ? threadContextKey(root) : id;
      if (notifier.coversUndisplayedMark(id, frontier, marks)) return null;
      for (final row in ref.read(inboxItemsProvider)) {
        for (final e in row.groupItems) {
          if (hidden(e) &&
              !isInboxEventRead(e, markerOf: reads.effectiveTimestamp)) {
            return null;
          }
        }
      }
      if (observed != null) {
        for (final e in observed.values) {
          if (missing(e.id, e.createdAt) &&
              (!threadOnly || e.rootId == root) &&
              e.createdAt >
                  (observedUnreadEventReadAt(e, id, reads.effectiveTimestamp) ??
                      0)) {
            return null;
          }
        }
      }
      return frontier;
    }

    // Whether the marker [item] would move reads an unread event the row
    // didn't show, in the current inbox or Activity's feed, or the feed
    // hasn't loaded. Main's behaviour without a group read.
    bool outlivedRow(InboxItem item) {
      if (!groupReadInPlayFrom(ref)) return false;
      final feed = ref.read(activityProvider);
      final loaded = feed.asData?.value;
      if (loaded == null || feed.isLoading) return true;
      final root = item.conversationId.startsWith('dm:')
          ? null
          : item.threadRootId;
      final channelRead = root == null
          ? null
          : groupedChannelReadTimestamp(item);
      final planned = <String, int>{
        root != null ? threadContextKey(root) : item.item.channelId!:
            item.latestActivityAt,
        if (channelRead != null) channelRead.channelId: channelRead.timestamp,
      };
      final reads = ref.read(readStateProvider);
      int? after(String context) {
        final now = reads.effectiveTimestamp(context);
        final next = planned[context];
        return now == null || next == null ? now ?? next : max(now, next);
      }

      final shown = groupedInboxItemIds(item).toSet();
      bool readUnseen(FeedItem e) =>
          !shown.contains(e.id) &&
          !isInboxEventRead(e, markerOf: reads.effectiveTimestamp) &&
          isInboxEventRead(e, markerOf: after);
      return ref
              .read(inboxItemsProvider)
              .any((row) => [row.item, ...row.groupItems].any(readUnseen)) ||
          [
            ...loaded.mentions,
            ...loaded.needsAction,
            ...loaded.activity,
            ...loaded.agentActivity,
          ].any(readUnseen);
    }

    // Sticky tablet dates and Android's segmented stack own different exits.
    final segmented =
        !stickyDates && expressiveToolbar && segmentControl != null;
    void markItemRead(InboxItem item, _ReadAction action) {
      releaseRow(item);
      // Commit the read immediately. Only the old slot stays for the slide.
      if (visible &&
          !(segmented && action == _ReadAction.swipe) &&
          display == ActivitySort.unreadFirst &&
          !reduce &&
          currentVisit.value == opened) {
        opened.value = {...opened.value, item.id: (item: item, action: action)};
      }
      final notifier = ref.read(readStateProvider.notifier);
      final inbox = ref.read(inboxLocalStateProvider.notifier);
      // Partial rows retain precise per-message marks.
      if (attentionRows.contains(item)) {
        final marks =
            soloMarks[item] ??
            {for (final event in item.groupItems) event.id: event.createdAt};
        inbox.clearUnread(marks.keys);
        final id = item.item.channelId;
        if (id != null) {
          final frontier = readFrontier(item, id, marks);
          if (frontier != null) {
            notifier.clearCovered(displayed: marks.keys);
            notifier.markContextRead(frontier, item.latestActivityAt);
            if (frontier == id) {
              ref
                  .read(channelsProvider.notifier)
                  .clearObservedUnreadCoveredByRead(id, item.latestActivityAt);
            }
            return;
          }
        }
        notifier.markMessagesRead(marks);
        return;
      }
      inbox.clearUnread(groupedInboxItemIds(item));
      notifier.clearCovered(displayed: groupedInboxItemIds(item));
      // Until the group read is current, only what the row shows is read: a
      // conversation or thread marker could read past a group mention not
      // yet listed. So too when the row is older than the inbox or the feed
      // (a swipe or menu outlived it). A row with no channel has no marker
      // to reach past anything: it is marked done below.
      if (item.item.channelId != null &&
          (!groupReadMarksMayReachPastFrom(ref) || outlivedRow(item))) {
        notifier.markMessagesRead({
          for (final e in [item.item, ...item.groupItems]) e.id: e.createdAt,
        });
        return;
      }
      final isDmRow = item.conversationId.startsWith('dm:');
      final partialChannelId = rowsArePartial ? item.item.channelId : null;
      if (partialChannelId != null) {
        markPartialRowRead(item, partialChannelId, isDmRow: isDmRow);
        return;
      }
      // Replies also sent to the channel are read by their own marks; the
      // remaining events take the thread or channel marker as before.
      var latestRemaining = item.latestActivityAt;
      if (!isDmRow) {
        final events = {
          for (final e in [item.item, ...item.groupItems]) e.id: e,
        }.values;
        int? latest;
        for (final e in events) {
          if (readsByOwnMark(e)) {
            // A user's read, so it syncs like the partial row's marks.
            notifier.markContextRead(
              msgContextKey(e.id),
              e.createdAt,
              explicit: true,
            );
          } else if (latest == null || e.createdAt > latest) {
            latest = e.createdAt;
          }
        }
        if (latest == null) return;
        latestRemaining = latest;
      }
      // A DM row can group replies under several thread roots; its channel
      // marker reads all of them.
      final threadRootId = isDmRow ? null : item.threadRootId;
      if (threadRootId != null) {
        notifier.markContextRead(
          threadContextKey(threadRootId),
          latestRemaining,
        );
        final channelRead = groupedChannelReadTimestamp(item);
        if (channelRead != null) {
          notifier.markContextRead(
            channelRead.channelId,
            channelRead.timestamp,
          );
        }
        return;
      }
      final channelId = item.item.channelId;
      if (channelId != null) {
        notifier.markContextRead(channelId, latestRemaining);
        ref
            .read(channelsProvider.notifier)
            .clearObservedUnreadCoveredByRead(channelId, latestRemaining);
        return;
      }
      ref.read(inboxLocalStateProvider.notifier).markDone(item.id);
    }

    void markItemUnread(InboxItem item) {
      releaseRow(item);
      final readState = ref.read(readStateProvider);
      // Reconciliation compares the full conversation, even if a filter
      // exposed only an older message. Reopen only the visible IDs.
      final ids = groupedInboxItemIds(item).toSet();
      final full = allItems.firstWhere(
        (row) => row.groupItems.any((event) => ids.contains(event.id)),
        orElse: () => item,
      );
      ref
          .read(inboxLocalStateProvider.notifier)
          .markUnread(
            ids,
            baseline: inboxItemReadAt(
              full,
              markerOf: (contextId) => readState.contexts[contextId],
            ),
            scope: scopeOf(item),
          );
    }

    Future<void> openItem(InboxItem item) async {
      final channelId = item.item.channelId;
      if (channelId == null) {
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('No linked conversation')),
          kind: ToastKind.error,
        );
        return;
      }
      final hold =
          pane != null && display == ActivitySort.unreadFirst && !isDone(item);
      // Resolve the tap before a closed DM can suspend navigation.
      // Deep-link to the represented message: oldest unread in the group,
      // falling back to the latest event.
      final target = item.deepLinkTarget(
        (event) => isInboxEventRead(event, markerOf: markerOf),
      );
      final thread = threadReferenceOf(target.tags);
      // A reply also sent to the channel opens in its thread when the row is
      // a thread row, so the row's ordinary replies stay in view.
      final threadRootId =
          isBroadcastReply(target.tags) && item.threadRootId == null
          ? null
          : thread.parentId ??
                (byThread && joined.contains(target.id) ? target.id : null);

      var channel = channelById[channelId];
      if (channel == null &&
          myPk != null &&
          ref.read(channelsProvider.notifier).hiddenDmIds.contains(channelId)) {
        final expectedPubkey = myPk.toLowerCase();
        final expectedRelayUrl = ref.read(relayConfigProvider).baseUrl;
        bool isCurrentScope() =>
            context.mounted &&
            ref.read(myPubkeyProvider)?.toLowerCase() == expectedPubkey &&
            ref.read(relayConfigProvider).baseUrl == expectedRelayUrl;
        try {
          final members = await ref.read(
            channelMembersProvider(channelId).future,
          );
          if (!isCurrentScope()) return;
          final peers = dmPeerPubkeysFromMembers(
            members.map((member) => member.pubkey),
            expectedPubkey,
          );
          if (peers.isEmpty) {
            throw StateError('Could not determine the DM membership.');
          }
          final reopened = await ref
              .read(channelActionsProvider)
              .openDm(pubkeys: peers.toList());
          if (!isCurrentScope()) return;
          if (reopened.id != channelId) {
            throw StateError('Relay reopened a different DM conversation.');
          }
          channel = reopened;
        } catch (error) {
          if (!isCurrentScope()) return;
          if (!context.mounted) return;
          ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
            SnackBar(content: Text('Could not reopen conversation: $error')),
            kind: ToastKind.error,
          );
          return;
        }
      }
      if (channel == null) {
        if (!context.mounted) return;
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Conversation not found here')),
          kind: ToastKind.error,
        );
        return;
      }
      final resolvedChannel = channel;

      if (!context.mounted) return;
      openConversation(
        context,
        ConversationTarget(
          channel: resolvedChannel,
          messageId: target.id,
          threadRootId: threadRootId,
        ),
        onOpened: hold
            ? () {
                if (context.mounted &&
                    pane.selectedId == target.id &&
                    currentVisit.value == opened) {
                  opened.value = {
                    ...opened.value,
                    target.id: (item: item, action: null),
                  };
                }
              }
            : null,
      );
    }

    void openDraft(ComposeDraft draft) {
      final channel = channelById[draft.channelId];
      if (channel == null) {
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Draft’s conversation unavailable')),
          kind: ToastKind.error,
        );
        return;
      }
      openConversation(
        context,
        ConversationTarget(
          channel: channel,
          threadRootId: draft.threadHeadId,
          focusComposer: channel.isForum && draft.threadHeadId != null,
        ),
        selectionId: 'draft:${draft.channelId}:${draft.threadHeadId}',
      );
    }

    void openReminder(Reminder reminder) {
      final target = reminder.target;
      if (target == null) {
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Reminder has no linked message')),
          kind: ToastKind.error,
        );
        return;
      }
      final channel = channelById[target.channelId];
      if (channel == null) {
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Reminder’s conversation unavailable')),
          kind: ToastKind.error,
        );
        return;
      }
      openConversation(
        context,
        ConversationTarget(channel: channel, messageId: target.eventId),
      );
    }

    Future<void> refresh() async {
      if (opened.value.isNotEmpty) opened.value = const {};
      // The relay's mention rows too, on their own: nothing waits on them.
      refreshGroupRead(ref);
      await Future.wait([
        ref.read(activityProvider.notifier).refresh(),
        ref.read(remindersProvider.notifier).refresh(),
      ]);
    }

    // Every state is a sliver of one scroll view, so the filters stay in it
    // and stay usable whether the page has rows or a status message.
    final manual =
        manualChannels != null &&
            filter.value == InboxFilter.all &&
            sender.value == 'Anyone'
        ? ref.watch(manualChannels!)
        : const <Channel>[];
    void clearManual(Channel channel) {
      final notifier = ref.read(readStateProvider.notifier);
      for (final mark in readState.forcedUnreadContexts.entries) {
        if (mark.value == channel.id) notifier.clearForcedUnread(mark.key);
      }
    }

    final magnetic = useMagneticStack();
    // Preserve the departing row's position until the gap closes, even
    // though its read mark is already saved. Never delay the mark itself.
    final exiting = useListenableSelector(magnetic, () => magnetic.exiting);

    final whiteRows = segmented && context.theme.brightness == Brightness.light;
    final pageTheme = whiteRows
        ? utilitySurfaceThemeData(context.theme)
        : context.theme;
    final pageColor = pageTheme.colorScheme.surface;
    BorderRadius? segmentRadius(bool first, bool last) =>
        !segmented ? null : segmentCorners(first, last);

    final (rows: manualRows, :headingExit) = _useManualRows(
      context,
      manual,
      channelById,
      visit: opened,
      animate: visible && !reduce,
      clear: clearManual,
      stack: magnetic,
      segmented: segmented,
      joinsFeed:
          segmented &&
          manual.isNotEmpty &&
          display == ActivitySort.unreadFirst &&
          visibleItems.any(
            (item) => !isDone(item) || retained.containsKey(item),
          ),
    );
    var unreadInFeed = false;
    var hasDates = false;
    late final Widget bodySliver;
    if (filter.value == InboxFilter.reminders) {
      bodySliver = _RemindersList(onOpen: openReminder);
    } else if (filter.value == InboxFilter.drafts) {
      bodySliver = _DraftsList(
        drafts: drafts.where((d) => !d.recovered).toList(),
        channelById: channelById,
        myPubkey: myPk,
        onOpen: openDraft,
        onDelete: (draft) =>
            ref.read(composeDraftsProvider.notifier).remove(draft.key),
      );
    } else if (allItems.isEmpty &&
        visibleItems.isEmpty &&
        (feedAsync.hasError || feed?.complete == false)) {
      // A read that failed with nothing to show offers Retry, not an empty
      // inbox.
      bodySliver = _FillSurface(child: _ErrorView(onRetry: refresh));
    } else if (!hasLoaded && allItems.isEmpty && visibleItems.isEmpty) {
      bodySliver = const _LoadingSkeleton();
    } else if (visibleItems.isEmpty && manualRows.isNotEmpty) {
      bodySliver = const SliverToBoxAdapter();
    } else if (visibleItems.isEmpty &&
        // Watched only here, where it changes what shows.
        ref.watch(groupReadStatusProvider) != GroupReadStatus.settled) {
      // Nothing shows, but group mentions may be missing: never an empty
      // inbox or filter until the group read settles.
      bodySliver = ref.read(groupReadStatusProvider) == GroupReadStatus.failed
          ? _FillSurface(child: _ErrorView(onRetry: refresh))
          : const _LoadingSkeleton();
    } else if (visibleItems.isEmpty) {
      bodySliver = _FillSurface(child: _EmptyFilterState(filter: filter.value));
    } else {
      final sections = _activitySections(
        visibleItems,
        // Solo previews exist only in the unread feed. A channel catch-up
        // can remove one without writing the message marks history checks.
        (item) =>
            exiting != null &&
                display == ActivitySort.unreadFirst &&
                exiting.id == 'inbox-swipe-read-${item.id}'
            ? exiting.section != 'Unread'
            : isDone(item) ||
                  (retained.containsKey(item) &&
                      item.item.category == 'solo' &&
                      !attentionRows.contains(item)),
        today,
        groupUnread: display == ActivitySort.unreadFirst,
        retained: retained.keys.toSet(),
      );
      hasDates = stickyDates;
      unreadInFeed = sections.first.heading == 'Unread';
      bodySliver = _activityList(
        context,
        sections,
        pageColor: pageColor,
        segmented: segmented,
        stickyDates: stickyDates,
        manualRows: manualRows,
        headingExit: headingExit,
        exits: exits,
        retained: retained,
        reduce: reduce,
        rowFor: (index, item, read) => _InboxRow(
          stack: magnetic,
          position: manualRows.length + index,
          section: sections[index].section,
          segmentRadius: segmentRadius(
            sections[index].heading != null &&
                !(index == 0 && manualRows.isNotEmpty && unreadInFeed),
            index == sections.length - 1 || sections[index + 1].heading != null,
          ),
          today: today,
          key: ValueKey(item.id),
          item: item,
          channel: channelById[item.item.channelId],
          currentPubkey: myPk,
          chronological: display == ActivitySort.chronological,
          isDone: read,
          selected: splitIos ? matchesSelection(item) : null,
          onTap: () => unawaited(openItem(item)),
          onMarkRead: (action) => markItemRead(item, action),
          onMarkUnread: () => markItemUnread(item),
        ),
      );
    }
    Widget scrollView({List<Widget> header = const []}) => SilentRefresh(
      onRefresh: refresh,
      child: CustomScrollView(
        // Reminders, Drafts and the feed are different lists, so each opens
        // at its top instead of at the last list's offset.
        key: ValueKey(switch (filter.value) {
          InboxFilter.reminders || InboxFilter.drafts => filter.value,
          _ => InboxFilter.all,
        }),
        controller: scrollController,
        slivers: [
          ...header,
          if (!hasDates && manualRows.isNotEmpty)
            _manualUnreadSection(
              context,
              manualRows,
              stickyDates,
              unreadInFeed ? null : headingExit,
            ),
          if (whiteRows)
            Theme(data: context.theme, child: bodySliver)
          else
            bodySliver,
        ],
      ),
    );

    final filters = SizedBox(
      height: filterHeight,
      child: SingleChildScrollView(
        key: const ValueKey('activity-filters'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: Grid.gutter,
          vertical: Grid.half,
        ),
        child: Row(
          children: [
            _ActivityMenuButton<InboxFilter>(
              controlKey: 'activity-type-menu',
              popoverKey: 'activity-type-popover',
              semanticLabel:
                  'Activity type, ${_activityTypeOptions[filter.value]}',
              value: filter.value,
              active: filter.value != InboxFilter.all,
              options: _activityTypeOptions,
              onChanged: (value) => filter.value = value,
            ),
            const SizedBox(width: Grid.xxs),
            _ActivityMenuButton<String>(
              controlKey: 'activity-sender-menu',
              popoverKey: 'activity-sender-popover',
              semanticLabel: 'From ${sender.value}',
              value: sender.value,
              active: sender.value != 'Anyone',
              options: _senderOptions,
              onChanged: (value) => sender.value = value,
            ),
          ],
        ),
      ),
    );
    if (segmentControl case final control?) {
      final ios = defaultTargetPlatform == TargetPlatform.iOS;
      final pinnedInbox = usesPhoneHomeToolbar(context);
      final top = frostedAppBarHeight(context, alignWithStatusRegion: ios);
      final inset = MediaQuery.paddingOf(context).top;
      final toolbar = FrostedAppBar(
        useNativeNavigation: !pinnedInbox && !stickyDates,
        externalBackdrop: stickyDates,
        prefersSoftTopEdge: pinnedInbox,
        seeThrough: pinnedInbox,
        nativeTitle: '',
        automaticallyImplyLeading: false,
        alignWithStatusRegion: ios,
        nativeLargeTitleWithActions: ios,
        horizontalInset: Grid.gutter,
        leading: leading,
        actions: actions,
      );
      if (stickyDates) {
        final header = TabletInboxHeader(
          hasDates: hasDates || manualRows.isNotEmpty,
          toolbar: toolbar,
          segments: showSegments ? control : null,
          surface: context.colors.surface,
        );
        return TabletInboxScaffold(
          body: scrollView(
            header: [
              header,
              SliverToBoxAdapter(
                child: SizedBox(
                  height: inboxHeadingGap - Grid.half - header.dateGap,
                ),
              ),
            ],
          ),
        );
      }
      final page = ActivityScrollScaffold(
        toolbar: toolbar,
        backgroundColor: pageColor,
        body: scrollView(
          header: [
            ...activityHeaderSlivers(
              context,
              top: inset,
              toolbarHeight: pinnedInbox && showSegments
                  ? phoneFilterToolbarHeight(context)
                  : top,
              scrollingToolbar: toolbar,
              segments: showSegments ? control : const SizedBox.shrink(),
            ),
            // The first heading includes 4 dp. Feed rows also have 8 dp
            // of list padding, while manual unread rows start immediately.
            if (defaultTargetPlatform == TargetPlatform.android &&
                showSegments &&
                filter.value != InboxFilter.reminders &&
                filter.value != InboxFilter.drafts &&
                (manual.isNotEmpty || visibleItems.isNotEmpty))
              SliverToBoxAdapter(
                child: SizedBox(
                  height: Grid.sm - Grid.half - (manual.isEmpty ? Grid.xxs : 0),
                ),
              ),
            if (pinnedInbox && showSegments)
              // The list and its first heading already inset the text by 12.
              const SliverToBoxAdapter(
                child: SizedBox(height: inboxHeadingGap - Grid.xxs - Grid.half),
              ),
          ],
        ),
      );
      if (!whiteRows) return page;
      return Theme(
        data: pageTheme,
        child: ConversationHeaderSurface(
          buttonColor: context.colors.surface,
          child: page,
        ),
      );
    }
    if (leading != null || actions.isNotEmpty) {
      return IosScrollToTop(
        child: TopLevelPageScaffold(
          title: 'Activity',
          leading: leading,
          actions: actions,
          filters: filters,
          body: scrollView(
            header: [
              SliverToBoxAdapter(
                child: SizedBox(
                  height: topLevelPageContentTop(context, filters: true),
                ),
              ),
            ],
          ),
        ),
      );
    }
    return _StandaloneActivityScaffold(
      showClose: showClose,
      filters: filters,
      body: scrollView(),
    );
  }
}
