import 'package:buzz/shared/widgets/feedback_snackbar.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';

import 'dart:async';
import 'dart:math' show max;

import '../../shared/widgets/ios_message_create_button.dart';
import '../../shared/widgets/swipe_read_action.dart';
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/ios_scroll_to_top.dart';
import '../../shared/widgets/ios_navigation_metrics.dart';
import '../../shared/widgets/ios_navigation_bar.dart' show IosNavigationBar;
import '../../shared/widgets/top_edge_fade.dart';
import '../../shared/widgets/top_level_page_header.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';

import '../../shared/identity_names/identity_names_provider.dart';
import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/mentions/mention_tags.dart';
import '../../shared/relay/relay.dart';
import '../../shared/relay/thread_reference.dart';
import '../../shared/theme/theme.dart';
import '../../shared/utils/string_utils.dart';
import '../../shared/widgets/sheet_action_section.dart';
import '../../shared/widgets/avatar_image.dart';
import '../../shared/widgets/anchored_popover_menu.dart';
import '../../shared/widgets/bee_refresh_indicator.dart';
import '../../shared/widgets/buzz_loading_indicator.dart';
import '../../shared/widgets/duo_toolbar.dart';
import '../../shared/widgets/frosted_app_bar.dart';
import '../../shared/widgets/message_author_meta.dart';
import '../../shared/widgets/modal_presentation.dart';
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
import '../../shared/drafts/compose_drafts_provider.dart';
import 'dm_resurface.dart';
import '../../shared/activity/feed_item.dart';
import '../../shared/activity/thread_participation.dart';
import 'inbox_item.dart';
import 'inbox_local_state_provider.dart';
import 'inbox_read_state.dart';
import 'reminders_provider.dart' hide ReminderTarget;

part 'activity_page/header_actions.dart';
part 'activity_page/inbox_row.dart';
part 'activity_page/lists.dart';
part 'activity_page/status_views.dart';

EdgeInsets _activityScrollPadding(
  BuildContext context, {
  double horizontal = 0,
  double top = Grid.xxs,
  double bottom = Grid.xxs,
}) => EdgeInsets.fromLTRB(
  horizontal,
  top,
  horizontal,
  MediaQuery.paddingOf(context).bottom + bottom,
);

/// Conversation-oriented Activity inbox.
///
/// Matches desktop's Home inbox item design and semantics (see
/// `desktop/src/features/home/ui/InboxListPane.tsx`): full sender avatar +
/// name, contextual "Mentioned in #channel"-style label, unread dot + time,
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
    this.showClose = true,
    this.leading,
    this.actions = const [],
    super.key,
  });

  /// Top-level tab header controls, drawn above a large title like Messages.
  final Widget? leading;
  final List<Widget> actions;

  /// Shows a close control. Off when Activity is a top-level tab.
  final bool showClose;

  /// Notifies this page when its already-selected tab is tapped again.
  final ValueListenable<int>? tabReselection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feedAsync = ref.watch(activityProvider);
    final channelsAsync = ref.watch(channelsProvider);
    final filter = useState(InboxFilter.all);
    final unreadOnly = useState(false);
    final sender = useState('Anyone');
    final agents = ref.watch(knownAgentPubkeysProvider);
    final profiles = ref.watch(userCacheProvider);
    final scrollController = useScrollController();
    useScrollToTopOn(tabReselection, scrollController);
    final headerTitleStyle = context.textTheme.titleMedium?.copyWith(
      fontSize: 22,
      fontWeight: FontWeight.w600,
      color: navigationPrimaryForeground(context),
    );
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

    final channels = channelsAsync.asData?.value ?? const <Channel>[];
    final channelById = {for (final c in channels) c.id: c};

    int? markerOf(String contextId) => readState.effectiveTimestamp(contextId);
    bool isDone(InboxItem item) => isInboxItemDone(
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
    final events = allItems.expand((i) => i.groupItems);
    final byThread = filter.value == InboxFilter.thread;
    final byMention = filter.value == InboxFilter.mention;
    final mentions = [
      if (byThread || byMention)
        for (final event in events)
          if (event.category == 'mention') event.id,
    ];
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

    final candidates = buildInboxItems(
      events.where(
        (e) =>
            (!byMention ||
                (e.category == 'mention' && !joined.contains(e.id))) &&
            (!byThread || isThreadReply(e.tags) || joined.contains(e.id)) &&
            includesSender(e),
      ),
      isDmChannel: (id) =>
          (channelById[id]?.isDm ?? false) ||
          ref.read(channelsProvider.notifier).hiddenDmIds.contains(id),
    );
    final rowsArePartial = byThread || byMention || sender.value != 'Anyone';
    final visibleItems = [
      for (final item in candidates)
        if ((byThread || matchesInboxFilter(item, filter.value)) &&
            (!unreadOnly.value || !isDone(item)))
          item,
    ];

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
      final events = {
        for (final e in [
          ...allItems.expand((i) => i.groupItems),
          ...shown.values,
        ])
          if (inContext(e)) e.id: e,
      }.values.toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      int? cap;
      for (final e in events) {
        if (!shown.containsKey(e.id) &&
            !isInboxEventRead(e, markerOf: markerOf)) {
          cap = e.createdAt - 1;
          break;
        }
        cap = e.createdAt;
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

    void markItemRead(InboxItem item) {
      final notifier = ref.read(readStateProvider.notifier);
      final inbox = ref.read(inboxLocalStateProvider.notifier);
      // Only this row's own marks. A scope-wide clear belongs to catch-up
      // and to an explicit channel or thread mark read.
      inbox.clearUnread(groupedInboxItemIds(item));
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
      final readState = ref.read(readStateProvider);
      ref
          .read(inboxLocalStateProvider.notifier)
          .markUnread(
            groupedInboxItemIds(item),
            baseline: inboxItemReadAt(
              item,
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
      await Future.wait([
        ref.read(activityProvider.notifier).refresh(),
        ref.read(remindersProvider.notifier).refresh(),
      ]);
    }

    // Every state is a sliver of one scroll view, so the filters stay in it
    // and stay usable whether the page has rows or a status message.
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
    } else if (feedAsync.hasError && allItems.isEmpty) {
      bodySliver = _FillSurface(child: _ErrorView(onRetry: refresh));
    } else if (!hasLoaded && allItems.isEmpty) {
      bodySliver = const _LoadingSkeleton();
    } else if (visibleItems.isEmpty) {
      bodySliver = _FillSurface(
        child: _EmptyFilterState(
          filter: filter.value,
          unreadOnly: unreadOnly.value,
        ),
      );
    } else {
      bodySliver = DecoratedSliver(
        decoration: BoxDecoration(
          color: context.colors.surface,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(Radii.dialog),
          ),
        ),
        sliver: SliverPadding(
          padding: _activityScrollPadding(context),
          sliver: SliverList.builder(
            itemCount: visibleItems.length,
            itemBuilder: (context, index) {
              final item = visibleItems[index];
              final channel = item.item.channelId != null
                  ? channelById[item.item.channelId]
                  : null;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _InboxRow(
                    key: ValueKey(item.id),
                    item: item,
                    channel: channel,
                    currentPubkey: myPk,
                    isDone: isDone(item),
                    onTap: () => unawaited(openItem(item)),
                    onMarkRead: () => markItemRead(item),
                    onMarkUnread: () => markItemUnread(item),
                  ),
                ],
              );
            },
          ),
        ),
      );
    }
    Widget scrollView({
      List<Widget> header = const [],
      double edgeOffset = 0,
    }) => BeeRefreshIndicator(
      edgeOffset: edgeOffset,
      onRefresh: refresh,
      child: CustomScrollView(
        // Reminders, Drafts and the feed are different lists, so each opens
        // at its top instead of at the last list's offset.
        key: ValueKey(switch (filter.value) {
          InboxFilter.reminders || InboxFilter.drafts => filter.value,
          _ => InboxFilter.all,
        }),
        controller: scrollController,
        slivers: [...header, bodySliver],
      ),
    );

    final view = View.of(context);
    final windowSize = view.physicalSize / view.devicePixelRatio;
    final measurePortrait =
        defaultTargetPlatform == TargetPlatform.iOS &&
        windowSize.width >= 600 &&
        windowSize.height > windowSize.width;
    final portraitHeader = measurePortrait
        ? IosNavigationMetrics.of(context).portraitHeaderFor(windowSize)
        : null;
    final strip = DuoToolbarScope.maybeStripOf(context);
    final closeInRail =
        showClose &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        strip != null &&
        usesConversationPanes(
          context,
          strip: strip,
          windowSize:
              View.of(context).physicalSize / View.of(context).devicePixelRatio,
        );
    // Duo reports no top safe area beside its strip. Clear the window edge
    // as the other Duo pane headers do, on the cover and the wide layout.
    final headerTop =
        defaultTargetPlatform == TargetPlatform.iOS && strip != null
        ? duoHeaderTopClearance
        : Grid.xxs;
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
              options: const {
                'Anyone': 'Anyone',
                'People': 'People',
                'Agents': 'Agents',
              },
              onChanged: (value) => sender.value = value,
            ),
            const SizedBox(width: Grid.xxs),
            _UnreadFilterButton(
              selected: unreadOnly.value,
              onPressed: () => unreadOnly.value = !unreadOnly.value,
            ),
          ],
        ),
      ),
    );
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
            edgeOffset: topLevelPageContentTop(context, filters: true),
          ),
        ),
      );
    }
    return IosScrollToTop(
      child: Scaffold(
        backgroundColor: context.colors.surface,
        body: SafeArea(
          top: !measurePortrait,
          bottom: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Stack(
                children: [
                  if (measurePortrait)
                    const Positioned.fill(
                      child: IgnorePointer(
                        child: ExcludeSemantics(
                          child: IosNavigationBar(
                            title: '',
                            backdropOnly: true,
                          ),
                        ),
                      ),
                    ),
                  if (closeInRail)
                    FrostedAppBar(
                      nativeTitle: '',
                      railOnly: true,
                      automaticallyImplyLeading: false,
                      nativeLeading: IosNavigationAction(
                        label: 'Close activity',
                        symbol: 'xmark',
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ),
                  Padding(
                    padding: EdgeInsets.only(
                      top:
                          portraitHeader?.top ??
                          (measurePortrait
                              ? MediaQuery.paddingOf(context).top
                              : 0),
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight:
                            portraitHeader?.height ?? headerTop + 44 + Grid.xxs,
                      ),
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: Grid.gutter,
                          right:
                              Grid.gutter +
                              (portraitHeader == null
                                  ? 0
                                  : max(
                                      0.0,
                                      MediaQuery.sizeOf(context).width -
                                          portraitHeader.right,
                                    )),
                          top: portraitHeader == null ? headerTop : 0,
                          bottom: portraitHeader == null ? Grid.xxs : 0,
                        ),
                        child: Row(
                          children: [
                            if (showClose && !closeInRail)
                              defaultTargetPlatform == TargetPlatform.iOS
                                  ? Padding(
                                      padding: const EdgeInsets.only(
                                        right: Grid.twelve,
                                      ),
                                      child: IosGlassNavigationButton(
                                        icon: IosGlassNavigationIcon.close,
                                        semanticLabel: 'Close activity',
                                        width: 44,
                                        height: 44,
                                        controlSize: 44,
                                        foregroundColor:
                                            navigationPrimaryForeground(
                                              context,
                                            ),
                                        onPressed: () =>
                                            Navigator.of(context).pop(),
                                      ),
                                    )
                                  : IconButton(
                                      tooltip: 'Close activity',
                                      style: androidNavigationButtonStyle(
                                        context,
                                      ),
                                      icon: const Icon(BuzzIcons.x),
                                      onPressed: () =>
                                          Navigator.of(context).pop(),
                                    ),
                            if (showClose &&
                                !closeInRail &&
                                defaultTargetPlatform == TargetPlatform.android)
                              const SizedBox(width: Grid.twelve),
                            Expanded(
                              child: Text('Activity', style: headerTitleStyle),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              filters,
              Expanded(
                child: TopEdgeFade(
                  key: const ValueKey('activity-content-viewport'),
                  child: scrollView(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
