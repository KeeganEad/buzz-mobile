part of '../activity_page.dart';

const _inboxReminderPreviewLength = 100;

/// One conversation row, matching desktop's inbox item hierarchy:
/// avatar | sender + unread dot + time | contextual label | preview.
///
/// Swiping left reveals the row's read-state action. Opening remains a tap or
/// long-press action, so the swipe has one clear, easily recoverable outcome.
const _inboxRowPadding = EdgeInsets.symmetric(
  horizontal: Grid.gutter,
  vertical: Grid.twelve,
);

const _editableKinds = {EventKind.streamMessage, EventKind.streamMessageV2};

/// Reconnects in this community, and the count each row's edits were read
/// at.
final _reconnectsProvider = NotifierProvider.autoDispose<_Reconnects, int>(
  _Reconnects.new,
);

class _Reconnects extends Notifier<int> {
  final editsReadAt = <MessageAuxTarget, int>{};

  @override
  int build() {
    ref.watch(relayConfigProvider);
    ref.watch(myPubkeyProvider);
    editsReadAt.clear();
    ref.listen(relaySessionProvider.select((s) => s.status), (was, now) {
      if (was == SessionStatus.reconnecting && now == SessionStatus.connected) {
        state++;
      }
    });
    return 0;
  }
}

/// The message whose edits [item]'s row reads, if it can be edited.
MessageAuxTarget? _editTarget(FeedItem item) => switch (item.channelId) {
  final channelId? when _editableKinds.contains(item.kind) => (
    channelId: channelId,
    messageId: item.id,
  ),
  _ => null,
};

/// The text of [item] after its latest permitted edit. Like Home's cards,
/// only rows the list builds read their edits, so a closed Activity reads
/// none.
String _useEditedContent(BuildContext context, WidgetRef ref, FeedItem item) {
  final target = _editTarget(item);
  // A row whose edits were read before a reconnect reads them again when it
  // next shows, in case it missed one while disconnected.
  final reconnects = ref.watch(_reconnectsProvider);
  final shown = Visibility.of(context);
  useEffect(() {
    if (target == null || !shown) return null;
    final readAt = ref.read(_reconnectsProvider.notifier).editsReadAt;
    if ((readAt[target] ?? reconnects) < reconnects) {
      ref.invalidate(messageAuxHistoryProvider(target));
    }
    readAt[target] = reconnects;
    return null;
  }, [target, reconnects, shown]);
  final aux = target == null
      ? const <NostrEvent>[]
      : ref.watch(messageAuxProvider(target));
  final events = useMemoized(
    () => aux.any((e) => e.kind == EventKind.streamMessageEdit)
        ? [
            NostrEvent(
              id: item.id,
              pubkey: item.pubkey,
              createdAt: item.createdAt,
              kind: item.kind,
              tags: item.tags,
              content: item.content,
              sig: '',
            ),
            ...aux,
          ]
        : const <NostrEvent>[],
    [aux, item],
  );
  final authority = useEditAuthority(ref, events);
  final edit = events.isEmpty
      ? null
      : latestMessageEdits(
          events,
          deletedEventIds(events),
          agentOwners: authority.owners,
          relayPubkey: authority.relayKey,
        )[item.id.toLowerCase()];
  final edited = edit?.content.trim() ?? '';
  return edited.isEmpty ? item.displayContent : edited;
}

class _InboxRow extends HookConsumerWidget {
  final InboxItem item;
  final Channel? channel;
  final String? currentPubkey;
  final bool isDone;
  final VoidCallback onTap;
  final VoidCallback onMarkRead;
  final VoidCallback onMarkUnread;

  const _InboxRow({
    super.key,
    required this.item,
    required this.channel,
    required this.currentPubkey,
    required this.isDone,
    required this.onTap,
    required this.onMarkRead,
    required this.onMarkUnread,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Today's rows read Yesterday after midnight, with nothing else changed.
    final today = useToday();
    final senderPubkey = item.item.pubkey.toLowerCase();
    final mentionPubkeys = mentionedPubkeysFromTags(item.item.tags);
    final content = _useEditedContent(context, ref, item.item);
    // Identity links name their own keys: resolve those for display only.
    // Only links in the two-line preview render, so only those resolve.
    final linkedPubkeys = useMemoized(
      () => messagePreviewIdentityKeys(content, maxLines: 2),
      [content],
    );
    final relevantPubkeys = {senderPubkey, ...mentionPubkeys, ...linkedPubkeys};
    final profiles = <String, UserProfile?>{
      for (final pubkey in relevantPubkeys)
        pubkey: ref.watch(userCacheProvider.select((cache) => cache[pubkey])),
    };
    final profile = profiles[senderPubkey];
    // The shared label contract: blank cached names (empty or whitespace-only
    // are relay-valid) fall back to the compact npub, never a blank sender.
    // Rows compare names within their own channel, like the channel itself.
    final channelId = channel?.id ?? item.item.channelId;
    final Map<String, String> contextualLabels;
    if (channelId == null) {
      // No channel: the row's own identities are the comparison context.
      final names = watchIdentityNames(ref, relevantPubkeys);
      requestLinkedProfiles(ref, linkedPubkeys);
      contextualLabels = identityLabels(names, {
        senderPubkey,
        ...mentionPubkeys,
      }, linkedPubkeys);
    } else {
      contextualLabels = watchChannelIdentityLabels(ref, channelId, {
        senderPubkey,
        ...mentionPubkeys,
      }, linkedPubkeys: linkedPubkeys);
    }
    final senderLabel =
        contextualLabels[senderPubkey] ??
        profile?.label ??
        shortPubkey(item.item.pubkey);
    final profileMentionNames = {
      for (final pubkey in mentionPubkeys)
        if (profiles[pubkey]?.displayName?.trim().isNotEmpty == true)
          pubkey: profiles[pubkey]!.displayName!.trim(),
    };
    final knownAgentPubkeys = channel == null
        ? ref.watch(knownAgentPubkeysProvider)
        : ref.watch(agentMentionPubkeysProvider(channel!.id));
    final isAgent =
        knownAgentPubkeys.contains(senderPubkey) ||
        profile?.ownerPubkey != null;
    final agentMentionPubkeys = agentPubkeysWithProfileOwners(
      knownAgentPubkeys: knownAgentPubkeys,
      profileOwnedAgentPubkeys: [
        for (final pubkey in {...mentionPubkeys, ...linkedPubkeys})
          if (profiles[pubkey]?.ownerPubkey != null) pubkey,
      ],
    );
    final mentionNames = mentionNamesWithDirectoryLabels(
      mentionPubkeys: mentionPubkeys,
      profileMentionNames: profileMentionNames,
      directoryDisplayNames: ref.watch(agentDirectoryDisplayNamesProvider),
      agentMentionPubkeys: agentMentionPubkeys,
    );

    final isDm = channel?.isDm ?? false;
    final channelName = channel != null && !isDm
        ? (channel!.name.isNotEmpty ? channel!.name : null)
        : null;
    final label = inboxTypeLabel(
      item,
      channelName: channelName,
      isDm: isDm,
      senderLabel: senderLabel,
    );

    final mutedColor = context.colors.onSurfaceVariant;
    final labelColor = item.isActionRequired && !isDone
        ? context.colors.tertiary
        : mutedColor;

    return SwipeReadAction(
      contentPadding: _inboxRowPadding,
      isRead: isDone,
      onMarkRead: onMarkRead,
      onMarkUnread: onMarkUnread,
      backgroundKey: ValueKey('inbox-swipe-background-${item.id}'),
      actionKey: ValueKey('inbox-swipe-read-${item.id}'),
      child: Material(
        color: context.colors.surface,
        child: InkWell(
          key: ValueKey('inbox-row-${item.id}'),
          onTap: onTap,
          onLongPress: () => _showRowActions(context, ref),
          child: Padding(
            padding: _inboxRowPadding,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _RowAvatar(
                  pubkey: item.item.pubkey,
                  profile: profile,
                  isAgent: isAgent,
                ),
                const SizedBox(width: messageAvatarContentGap),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Sender + unread dot + timestamp.
                      Row(
                        children: [
                          Expanded(
                            child: MessageAuthorMeta(
                              displayName: senderLabel,
                              username: messageUsernameLabel(profile),
                              timestamp: _inboxTimestamp(
                                item.latestActivityAt,
                                today,
                              ),
                              nameColor: context.colors.onSurface,
                              metadataColor: mutedColor,
                              nameStyle: activityUsernameTextStyle,
                              timestampStyle: activityTimestampTextStyle,
                              displayNameKey: ValueKey(
                                'activity-author-${item.id}',
                              ),
                              usernameKey: ValueKey(
                                'activity-username-${item.id}',
                              ),
                              timestampKey: ValueKey(
                                'activity-timestamp-${item.id}',
                              ),
                            ),
                          ),
                          if (!isDone) ...[
                            const SizedBox(width: Grid.xxs),
                            Container(
                              key: ValueKey('inbox-unread-dot-${item.id}'),
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: context.colors.primary,
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: Grid.quarter),
                      // Contextual label: "Mentioned in #channel" etc.
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              label.text,
                              style: activityContextTextStyle.copyWith(
                                color: labelColor,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (label.channelLabel != null) ...[
                            const SizedBox(width: Grid.half),
                            Flexible(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: Grid.half + Grid.quarter,
                                  vertical: Grid.quarter / 2,
                                ),
                                decoration: BoxDecoration(
                                  color: context.colors.surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(
                                    Grid.half,
                                  ),
                                ),
                                child: Text(
                                  '#${label.channelLabel}',
                                  style: activityContextTextStyle.copyWith(
                                    color: mutedColor,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: Grid.half),
                      // Message preview.
                      MessagePreview(
                        content: content,
                        mentionNames: mentionNames,
                        mentionLabels: contextualLabels,
                        agentMentionPubkeys: agentMentionPubkeys,
                        tags: item.item.tags,
                        maxLines: 2,
                        baseStyle: activityPreviewTextStyle.copyWith(
                          color: context.colors.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Messages, not other inbox activity, can start a Solo chat.
  bool get _canStartSoloChat =>
      item.item.channelId != null &&
      item.item.content.trim().isNotEmpty &&
      const {
        EventKind.streamMessage,
        EventKind.streamMessageV2,
        EventKind.forumPost,
        EventKind.forumComment,
      }.contains(item.item.kind);

  /// Thread root that Follow acts on: the conversation's root for thread
  /// rows, the message itself for top-level rows (matching the message
  /// actions sheet). Solo chats have no threads, and grouped DM conversations
  /// have no single thread, so neither offers Follow.
  String? get _followRootId {
    if (channel?.isSolo ?? false) return null;
    if (item.conversationId.startsWith('dm:')) return null;
    return item.conversationId;
  }

  void _showRowActions(BuildContext context, WidgetRef ref) {
    final followRootId = _followRootId;
    final following =
        followRootId != null &&
        ref.read(threadFollowsProvider).isFollowing(followRootId);
    final reminderChannelId = item.item.channelId;
    final canRemind =
        reminderChannelId != null && ref.read(reminderServiceProvider) != null;

    showBuzzModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              Grid.gutter,
              0,
              Grid.gutter,
              Grid.xs,
            ),
            child: IconTheme.merge(
              data: const IconThemeData(size: 18),
              child: SheetActionSection(
                children: [
                  ListTile(
                    leading: AppListRowIcon(
                      isDone ? BuzzIcons.mail : BuzzIcons.mailOpen,
                    ),
                    title: Text(isDone ? 'Mark unread' : 'Mark as read'),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      isDone ? onMarkUnread() : onMarkRead();
                    },
                  ),
                  if (followRootId != null)
                    ListTile(
                      leading: AppListRowIcon(
                        following ? BuzzIcons.bellOff : BuzzIcons.bellRing,
                      ),
                      title: Text(
                        following ? 'Unfollow thread' : 'Follow thread',
                      ),
                      onTap: () async {
                        final messenger = ScaffoldMessenger.maybeOf(context);
                        Navigator.of(sheetContext).pop();
                        final notifier = ref.read(
                          threadFollowsProvider.notifier,
                        );
                        final channelId = item.item.channelId;
                        if (channelId == null) return;
                        final saved = await (following
                            ? notifier.unfollowThread(channelId, followRootId)
                            : notifier.followThread(channelId, followRootId));
                        if (!saved) {
                          messenger?.showFeedbackSnackBar(
                            SnackBar(content: Text(notifier.failureMessage)),
                            kind: ToastKind.error,
                          );
                        }
                      },
                    ),
                  if (canRemind)
                    ListTile(
                      leading: const AppListRowIcon(BuzzIcons.clock),
                      title: const Text('Remind me'),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        unawaited(
                          _remindMe(context, ref, channelId: reminderChannelId),
                        );
                      },
                    ),
                  ListTile(
                    leading: const AppListRowIcon(BuzzIcons.externalLink),
                    title: const Text('Open conversation'),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      onTap();
                    },
                  ),
                  if (_canStartSoloChat)
                    ListTile(
                      leading: const AppListRowIcon(BuzzIcons.messageCircle),
                      title: const Text('Start Solo chat'),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        final message = item.item;
                        unawaited(
                          openSoloChatFromMessage(
                            context,
                            ref,
                            channel: channel,
                            channelId: message.channelId!,
                            messageId: message.id,
                            threadRootId: parseThreadReference(
                              message.tags,
                            ).rootId,
                            content: message.content,
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Opens the reminder sheet for the row's message. An existing pending
  /// reminder for that message is rescheduled rather than duplicated, so the
  /// reminder list must be loaded first (it otherwise loads only with the
  /// Reminders filter).
  Future<void> _remindMe(
    BuildContext context,
    WidgetRef ref, {
    required String channelId,
  }) async {
    final List<Reminder> reminders;
    try {
      reminders = await ref.read(remindersProvider.future);
    } catch (error) {
      debugPrint('[Inbox] loading reminders failed: $error');
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showFeedbackSnackBar(
        const SnackBar(content: Text('Couldn’t load reminders. Try again.')),
        kind: ToastKind.error,
      );
      return;
    }
    if (!context.mounted) return;
    final existing = reminders
        .where(
          (reminder) =>
              reminder.status == 'pending' &&
              reminder.target?.eventId == item.item.id,
        )
        .firstOrNull;
    showRemindMeLaterSheet(
      context: context,
      ref: ref,
      target: ReminderTarget(
        eventId: item.item.id,
        channelId: channelId,
        preview: item.item.displayContent.characters
            .take(_inboxReminderPreviewLength)
            .toString(),
        authorPubkey: item.item.pubkey,
      ),
      existing: existing == null
          ? null
          : (
              dTag: existing.id,
              note: existing.note,
              // Only a labeled record re-reads its head: an unlabeled one
              // reschedules exactly as before labels existed.
              currentLabel: existing.label == null
                  ? null
                  : () => ref
                        .read(remindersProvider.notifier)
                        .currentLabel(existing.id),
            ),
      onSaved: () => unawaited(ref.read(remindersProvider.notifier).refresh()),
    );
  }
}

class _RowAvatar extends StatelessWidget {
  final String pubkey;
  final UserProfile? profile;
  final bool isAgent;

  const _RowAvatar({
    required this.pubkey,
    required this.profile,
    required this.isAgent,
  });

  @override
  Widget build(BuildContext context) {
    final initial =
        profile?.initial ?? (pubkey.isNotEmpty ? pubkey[0].toUpperCase() : '?');
    return AvatarImage(
      imageUrl: profile?.avatarUrl,
      radius: activityAvatarSize / 2,
      notificationSender: pubkey,
      backgroundColor: context.controlSurface,
      fallback: Text(
        initial,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: context.colors.onPrimaryContainer,
        ),
      ),
      isAgent: isAgent,
    );
  }
}
