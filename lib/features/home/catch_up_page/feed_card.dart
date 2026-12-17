part of '../catch_up_page.dart';

class _FeedCard extends HookConsumerWidget {
  const _FeedCard({
    required super.key,
    required this.item,
    this.openOnStack = false,
    this.preview,
    this.onRetire,
    this.isSelected = false,
    this.onSwipedRead,
    required this.strokeColor,
    required this.cardColor,
  });

  /// Held by the [_VisibleHomeValue] above while Home is hidden, so a post
  /// that arrives meanwhile neither rebuilds nor animates this card.
  final CatchUpEntry? item;
  final Color strokeColor, cardColor;
  final bool openOnStack;
  final bool isSelected;
  final ValueNotifier<_SummaryPreview?>? preview;
  final void Function(CatchUpEntry, {double? swipedHeight})? onRetire;

  /// A swipe marked this card read; the height is the slot it may vacate.
  final ValueChanged<double>? onSwipedRead;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final splitDuo = _splitDuo(context);
    final duoRoute =
        !splitDuo &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        (FoldGeometry.of(context).strip != null ||
            context
                    .findAncestorWidgetOfExactType<
                      CenteredConversationColumn
                    >() !=
                null);
    final item = this.item;
    if (item == null) return const SizedBox.shrink();
    final cached = _HomeVisibility.cachedOf(context);
    final community = ref.watch(relayConfigProvider);
    final viewer = ref.watch(myPubkeyProvider);
    const previewLimit = _previewLimit;
    final allMessages = item.channelMessages;
    final hasMore = allMessages.length > previewLimit;
    final messages = hasMore
        ? allMessages.sublist(allMessages.length - previewLimit)
        : allMessages;
    final entrance = useState<_ReactionEntrance?>(null);
    final selected = useState<String?>(null);
    useEffect(() {
      selected.value = null;
      entrance.value = null;
      return null;
    }, [community.baseUrl, viewer]);
    VoidCallback reactTo(String channelId, TimelineMessage message) => () {
      entrance.value = null;
      selected.value = message.id;
      addReactionPickerFor(
        context: context,
        channelId: channelId,
        message: message,
        onPicked: (emoji) {
          if (cached ||
              !context.mounted ||
              MediaQuery.disableAnimationsOf(context)) {
            return;
          }
          final existing = ref.read(
            catchUpReactionsProvider((
              channelId: channelId,
              messageId: message.id,
            )),
          );
          if (!existing.any(
            (r) => r.emoji == emoji && r.reactedByCurrentUser,
          )) {
            entrance.value = (
              id: message.id,
              emoji: emoji,
              previous: existing,
              token: Object(),
            );
          }
        },
        onDismiss: () {
          if (context.mounted && selected.value == message.id) {
            selected.value = null;
          }
        },
        onAdded: (emoji) {
          if (cached || !context.mounted) return;
          ref.invalidate(
            catchUpReactionHistoryProvider((
              channelId: channelId,
              messageId: message.id,
            )),
          );
        },
        onFailed: () {
          if (context.mounted && entrance.value?.id == message.id) {
            entrance.value = null;
          }
        },
      )();
    };
    // The swipe captures its entry at drag start. The animation may be
    // replaced before confirmation when Reduce Motion changes.
    final retire = useRef(onRetire)..value = onRetire;
    void markRead(
      CatchUpEntry item, {
      double height = 0,
      bool localOnly = false,
    }) {
      if (!context.mounted ||
          ref.read(myPubkeyProvider) != viewer ||
          ref.read(relayConfigProvider).baseUrl != community.baseUrl) {
        return;
      }
      if (height > 0) retire.value?.call(item, swipedHeight: height);
      if (preview?.value case final selected?) {
        if (_sameSummaryGroup(selected.entry, item)) preview!.value = null;
      }
      if (!localOnly) _markSummaryRead(ref, item);
    }

    // Home's column may be narrower than the window on tablets.
    final phone = !usesConversationPanes(
      context,
      windowSize:
          View.of(context).physicalSize / View.of(context).devicePixelRatio,
    );
    final replyOnTap = phone && !openOnStack;
    // On an unfolded Duo, tapping opens the chat without focusing its composer.
    final duoUpdate = !openOnStack && (splitDuo || duoRoute);
    final showReplyFooter = !replyOnTap && !duoUpdate;
    void openMessage(
      CatchUpEntry item, {
      bool focusComposer = false,
      String? selectedId,
      String? threadRootId,
      NostrEvent? reply,
    }) {
      final thread = reply == null
          ? threadRootId ?? item.threadId
          : reply.parentEventId;
      final messageId = reply?.id ?? selectedId ?? item.messageId;
      final compactThread =
          thread != null &&
          !splitDuo &&
          !usesConversationPanes(
            context,
            windowSize: MediaQuery.sizeOf(context),
          );
      final forumReply = item.channel.isForum && focusComposer;
      final pane = splitDuo
          ? context
                .getInheritedWidgetOfExactType<ConversationPaneScope>()
                ?.notifier
          : null;
      final previousKey = pane?.selectionKey;
      final phoneThread = phone && thread != null && !item.channel.isForum;
      final preserveComposer =
          pane != null && pane.holdsWork && !pane.losesWorkWhenHidden;
      final inCenteredRoute = (duoRoute || preserveComposer) && !openOnStack;
      openConversation(
        context,
        ConversationTarget(
          channel: item.channel,
          messageId: messageId,
          focusComposer: focusComposer || phoneThread,
          threadRootId: forumReply ? threadRootId ?? item.replyRootId : thread,
        ),
        selectionId: messageId,
        onOpened: forumReply && !splitDuo ? () => markRead(item) : null,
        // A split Duo opens cards in the detail pane. Compact threads push.
        usePane: !(inCenteredRoute || openOnStack || compactThread),
        routeBuilder: inCenteredRoute
            ? (builder) => CenteredConversationRoute(builder: builder)
            : null,
      );
      // A composer with unsent work can veto the open. Only move the
      // preview once the pane actually accepted this message.
      if (pane != null &&
          pane.selectionKey != previousKey &&
          pane.selectedId == messageId &&
          preview != null) {
        final previous = preview!.value;
        final index = ref
            .read(homeVisibleFeedProvider)
            .indexWhere((e) => e.id == item.id);
        if (previous != null &&
            previous.key == previousKey &&
            previous.entry.id != item.id) {
          // Switching selections only releases the preview. The viewport
          // and explicit swipes own reads, including unseen thread replies.
          if (!ref.read(_feedIndexProvider).containsKey(previous.entry.id)) {
            onRetire?.call(previous.entry);
          }
        }
        preview!.value = (
          entry: item,
          index: index < 0 ? previous?.index ?? 0 : index,
          key: pane.selectionKey,
        );
      }
    }

    final standaloneMention =
        item.section == 'Mentions' &&
        item.threadId == null &&
        item.channelMessages.isEmpty;
    final threadCard =
        item.section == 'Thread replies' ||
        (item.section == 'Mentions' && !standaloneMention) ||
        (item.section == 'DMs' && item.threadId != null);
    Widget reactionBubble(
      String channelId,
      NostrEvent event,
      Widget Function(double, TimelineMessage) child, {
      Widget Function(Widget)? wrapMessage,
      Widget Function(Widget?)? layout,
      Widget? trailing,
      double avatarGutter = 0,
    }) => _VisibleHomeValue<List<NostrEvent>>(
      key: ValueKey((channelId, event.id)),
      initial: const [],
      equals: listEquals,
      read: (ref) => cached
          ? const []
          : ref.watch(
              (openOnStack
                  ? channelThreadPreviewAuxProvider
                  : catchUpMessageAuxProvider)((
                channelId: channelId,
                messageId: event.id,
              )),
            ),
      builder: (aux) => HookConsumer(
        builder: (context, ref, _) {
          final hasEdit = aux.any((e) => e.kind == EventKind.streamMessageEdit);
          final formatPreview = openOnStack || hasEdit;
          final events = formatPreview
              ? mergeThreadEvents([event], aux)
              : const <NostrEvent>[];
          final authority = useEditAuthority(ref, events);
          final formatted = formatPreview
              ? formatTimeline(
                  events,
                  currentPubkey: viewer,
                  agentOwners: authority.owners,
                  relayPubkey: authority.relayKey,
                ).where((m) => m.id == event.id).firstOrNull
              : null;
          if (openOnStack && formatted == null) {
            return layout?.call(null) ?? const SizedBox.shrink();
          }
          final message = formatted ?? _originalMessage(event);
          final bubble = _ReactionBubble(
            live: catchUpMessageReactions(aux, event.id, viewer),
            wrapMessage: wrapMessage,
            trailing: trailing,
            avatarGutter: avatarGutter,
            strokeColor: strokeColor,
            channelId: channelId,
            message: message,
            onReact: reactTo(channelId, message),
            onActions: () {
              final channel = ref.read(channelByIdProvider(channelId));
              // Either source can hold the newest edit: the channel cache, or
              // Home's own history for this message. Format both together,
              // with edit authority, so Edit never seeds an older revision.
              final events = {
                for (final e in [
                  ...?ref.read(channelMessagesProvider(channelId)).value,
                  event,
                  ...aux,
                ])
                  e.id: e,
              }.values.toList();
              final authority = readEditAuthority(ref.read, events);
              final timeline = formatTimeline(
                events,
                currentPubkey: viewer,
                agentOwners: authority.owners,
                relayPubkey: authority.relayKey,
              );
              // A deletion may reach the channel cache before Home drops it.
              if (events.any(
                (e) =>
                    (e.kind == EventKind.deletion ||
                        e.kind == EventKind.nip29DeleteEvent) &&
                    e.tags.any(
                      (t) => t.length > 1 && t[0] == 'e' && t[1] == message.id,
                    ),
              )) {
                return;
              }
              // Forum kinds aren't timeline messages, so they keep Home's own
              // and, as on the forum page, can't be edited here.
              final resolved = timeline
                  .where((m) => m.id == message.id)
                  .firstOrNull;
              final selected = resolved ?? message;
              final reactions = cached
                  ? null
                  : ref.read(
                      catchUpReactionsProvider((
                        channelId: channelId,
                        messageId: message.id,
                      )),
                    );
              showMessageActions(
                context: context,
                ref: ref,
                message: selected,
                onReply: () => openMessage(
                  item,
                  focusComposer: true,
                  selectedId: message.id,
                  threadRootId: item.channel.isForum
                      ? parseThreadReference(event.tags).rootId ?? event.id
                      : event.parentEventId ?? (threadCard ? event.id : null),
                ),
                channelId: channelId,
                canManageMessage: readCanManageMessage(
                  ref,
                  message.pubkey,
                  viewer,
                ),
                canEdit: resolved != null,
                currentPubkey: viewer,
                isMember: channel?.isMember ?? false,
                isArchived: channel?.isArchived ?? false,
                reactions: reactions ?? const [],
                allMessages: [
                  ...timeline,
                  if (!timeline.any((m) => m.id == message.id)) selected,
                ],
              );
            },
            selected: selected.value == message.id,
            onLanded: (completed) {
              if (context.mounted && entrance.value == completed) {
                entrance.value = null;
              }
            },
            entrance: entrance.value?.id == message.id ? entrance.value : null,
            child: (inset) => child(inset, message),
          );
          return layout?.call(bubble) ?? bubble;
        },
      ),
    );
    Widget senderAvatar(
      String author, {
      double size = 64,
      bool alignWithHeading = false,
    }) {
      return ExcludeSemantics(
        child: Consumer(
          builder: (context, ref, _) {
            final profile = ref.watch(
              userCacheProvider.select((p) => p[author]),
            );
            final isAgent = profile?.ownerPubkey != null;
            final descriptor = parseAnimatedAvatarUrl(profile?.avatarUrl);
            final fallback = Center(
              child: Text(
                (profile?.label ?? shortPubkey(author)).characters.first,
                textScaler: TextScaler.noScaling,
                style: _recapSpacing.copyWith(fontSize: size * .4),
              ),
            );
            final poster = descriptor?.posterUrl ?? profile?.avatarUrl;
            if (usesInsetAgentArtwork(poster) || descriptor != null) {
              const inset = 2.0;
              final Widget artwork;
              if (usesInsetAgentArtwork(poster)) {
                artwork = PresetAgentAvatar(
                  imageUrl: poster!,
                  size: size - 2 * inset,
                  artworkScale: 1,
                  fallback: fallback,
                );
              } else if (MediaQuery.disableAnimationsOf(context)) {
                artwork = AvatarImageContent(
                  imageUrl: poster,
                  fallback: fallback,
                );
              } else {
                artwork = ProgressiveAnimatedAvatar(
                  descriptor: descriptor!,
                  fallback: fallback,
                  preferPosterThumbnail: false,
                );
              }
              final portrait = SizedBox.square(
                dimension: size,
                child: Padding(
                  padding: const EdgeInsets.all(inset),
                  child: artwork,
                ),
              );
              // The portrait canvas includes transparent space around the character.
              return alignWithHeading
                  ? Transform.translate(
                      offset: const Offset(-Grid.xxs, 0),
                      child: portrait,
                    )
                  : portrait;
            }
            return AvatarImage(
              imageUrl: profile?.avatarUrl,
              radius: size / 2,
              isAgent: isAgent,
              backgroundColor: context.controlSurface,
              fallback: fallback,
            );
          },
        ),
      );
    }

    final cardShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(40),
      side: splitDuo && isSelected
          ? BorderSide(color: context.colors.onSurface, width: 2)
          : BorderSide.none,
    );

    final peers = item.channel.isDm
        ? item.channel.participantPubkeys
              .map((p) => p.toLowerCase())
              .where((p) => p != viewer?.toLowerCase())
              .toSet()
        : const <String>{};
    void replyToCard() => openMessage(
      item,
      focusComposer: true,
      selectedId: threadCard ? messages.lastOrNull?.id : null,
      threadRootId: threadCard
          ? messages.lastOrNull?.parentEventId ?? item.replyHeadId
          : null,
    );
    void openCard() => replyOnTap
        ? replyToCard()
        : openMessage(
            item,
            threadRootId:
                (openOnStack || item.section == 'Mentions') && threadCard
                ? item.threadId ?? item.replyHeadId
                : null,
          );
    final directMessage = item.section == 'DMs' && item.threadId == null;
    final mentionAuthor = standaloneMention
        ? ref.watch(userCacheProvider.select((p) => p[item.author]?.label)) ??
              shortPubkey(item.author)
        : null;
    final groupAvatar = directMessage && peers.length > 1;
    final shownPeers = groupAvatar ? peers.take(4).toList() : const <String>[];
    ref.read(userCacheProvider.notifier).requestLinked({
      item.author,
      ...shownPeers,
      ...messages.map((event) => event.pubkey),
    });
    final content = GestureDetector(
      excludeFromSemantics: true,
      behavior: HitTestBehavior.opaque,
      onTap: openCard,
      // Fill the swipe area even when a short preview has no footer.
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
          horizontal: Grid.sm,
          vertical: Grid.md,
        ),
        child: _ChannelRecap(
          messages: messages,
          showSenderAvatars: groupAvatar,
          exchange: threadCard && item.channelMessages.isNotEmpty
              ? _UnreadThreadExchange(
                  replies: messages,
                  cachedPreview: openOnStack,
                  item: item,
                  avatar: senderAvatar,
                  openThread: (id) =>
                      openMessage(item, selectedId: id, threadRootId: id),
                  openReply: (event) => openMessage(
                    item,
                    reply: event,
                    focusComposer: replyOnTap,
                    threadRootId: item.channel.isForum
                        ? parseThreadReference(event.tags).rootId ??
                              item.replyRootId
                        : null,
                  ),
                  reactionBubble: reactionBubble,
                )
              : null,
          sender: threadCard
              ? null
              : groupAvatar
              ? _PreviewAuthors(
                  authors: shownPeers,
                  size: 64,
                  avatar: senderAvatar,
                )
              : senderAvatar(item.author, alignWithHeading: true),
          senderTitle: directMessage
              ? item.source
              : mentionAuthor != null
              ? openOnStack
                    ? '$mentionAuthor mentioned you'
                    : '$mentionAuthor mentioned you in'
              : null,
          source: switch ((threadCard, openOnStack)) {
            (true, true) => 'Thread reply',
            (true, false) => 'Thread in ${item.source}',
            _ => openOnStack || directMessage ? null : item.source,
          },
          item: item,
          avatar: senderAvatar,
          reactionBubble: reactionBubble,
          footer: showReplyFooter || (hasMore && !threadCard)
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (hasMore && !threadCard)
                      TextButton(
                        onPressed: () =>
                            openMessage(item, selectedId: allMessages.first.id),
                        child: const Text('View full conversation'),
                      ),
                    if (showReplyFooter)
                      _ReplyFooter(
                        onReact: reactTo(
                          item.channel.id,
                          _originalMessage(
                            messages.lastOrNull ?? _recapEvent(item),
                          ),
                        ),
                        onReply: replyToCard,
                      ),
                  ],
                )
              : null,
        ),
      ),
    );
    VoidCallback captureSwipe() {
      final localOnly = isSelected && _summaryAlreadyRead(ref, item);
      return () {
        // The last laid-out height; a card resizing right now still has one.
        // A card already scrolled above the screen leaves no gap to close:
        // the feed holds its position when that card goes.
        final box = context.findRenderObject();
        var height = 0.0;
        if (box is RenderBox && box.hasSize && box.attached) {
          final Object? viewport = RenderAbstractViewport.maybeOf(box);
          final top = viewport is RenderBox
              ? viewport.localToGlobal(Offset.zero).dy
              : 0.0;
          final bottom = box.localToGlobal(Offset(0, box.size.height)).dy;
          if (bottom > top) height = box.size.height;
        }
        onSwipedRead?.call(height);
        markRead(item, height: height, localOnly: localOnly);
      };
    }

    return Semantics(
      container: true,
      explicitChildNodes: true,
      selected: splitDuo ? isSelected : null,
      onTap: openCard,
      onTapHint: replyOnTap ? 'Reply' : null,
      child: Padding(
        padding: const EdgeInsets.only(bottom: Grid.half),
        child: InboxReadSwipe(
          id: item.id,
          onAction: () => captureSwipe()(),
          captureAction: captureSwipe,
          child: Card(
            margin: EdgeInsets.zero,
            elevation: 0,
            color: cardColor,
            shape: cardShape,
            clipBehavior: Clip.antiAlias,
            child: content,
          ),
        ),
      ),
    );
  }
}

bool _splitDuo(BuildContext context) =>
    defaultTargetPlatform == TargetPlatform.iOS &&
    DuoToolbarScope.maybeStripOf(context) != null &&
    DuoToolbarScope.besideConversationOf(context);

typedef _SummaryPreview = ({CatchUpEntry entry, int index, LocalKey key});
const _previewLimit = 3;

// A thread's newest mention can replace the representative event ID.
bool _sameSummaryGroup(CatchUpEntry a, CatchUpEntry b) =>
    a.id == b.id ||
    (a.channel.id == b.channel.id &&
        a.replyRootId == b.replyRootId &&
        (a.section == 'Mentions' || b.section == 'Mentions'));

// Only the selected card can outlive its unread row. Observe deletion
// evidence for its target and at most the three displayed replies.
bool _previewDeleted(WidgetRef ref, CatchUpEntry entry) {
  final accessible = ref.watch(
    channelsProvider.select(
      (channels) =>
          channels.value?.any(
            (c) => c.id == entry.channel.id && c.isMember && !c.isArchived,
          ) ??
          false,
    ),
  );
  if (!accessible) return true;
  final ids = {
    entry.messageId,
    ...entry.channelMessages.reversed.take(_previewLimit).map((e) => e.id),
  };
  return ids.any(
    (id) => ref.watch(
      displayedMessageDeletedProvider((
        channelId: entry.channel.id,
        messageId: id,
      )),
    ),
  );
}

bool _summaryAlreadyRead(WidgetRef ref, CatchUpEntry item) {
  final reads = ref.read(readStateProvider);
  final overrides = ref.read(inboxLocalStateProvider).unreadBaselines;
  final channel = item.channel.id;
  final observed = ref
      .read(channelsProvider.notifier)
      .observedUnreadEventsByChannel[channel];
  if (item.marks.isEmpty || overrides.containsKey(item.id)) return false;
  return item.marks.entries.every((mark) {
    final key = msgContextKey(mark.key);
    if (reads.isForcedUnread(key) || overrides.containsKey(mark.key)) {
      return false;
    }
    final event = observed?[mark.key];
    if (event != null) {
      return (observedUnreadEventReadAt(
                event,
                channel,
                reads.effectiveTimestamp,
              ) ??
              0) >=
          mark.value;
    }
    return [
      channel,
      key,
      if (item.threadId != null &&
          mark.key != item.replyRootId &&
          item.section != 'Solo') ...[
        threadContextKey(item.replyRootId),
        threadActivityContextKey(item.replyRootId),
      ],
    ].any((key) => (reads.effectiveTimestamp(key) ?? 0) >= mark.value);
  });
}

void _markSummaryRead(WidgetRef ref, CatchUpEntry item) {
  final allMessages = item.channelMessages;
  final messages = allMessages.skip(
    math.max(0, allMessages.length - _previewLimit),
  );
  final excluded = item.mentionIds.difference({
    for (final message in messages) message.id,
    if (allMessages.isEmpty || item.messageId == item.replyRootId)
      item.messageId,
  });
  final marks = excluded.isEmpty
      ? item.marks
      : (Map.of(item.marks)..removeWhere((id, _) => excluded.contains(id)));
  ref.read(inboxLocalStateProvider.notifier).clearUnread([
    if (excluded.isEmpty) item.id,
    ...marks.keys,
  ]);
  if (marks.isEmpty) return;
  final source = item.id == 'source:${item.channel.id}';
  final ordinaryRecap = source && !item.channel.isDm;
  String? frontier;
  if (ordinaryRecap) {
    final observed = ref
        .read(channelsProvider.notifier)
        .observedUnreadEventsByChannel[item.channel.id];
    // This marker covers ordinary posts only. Broadcast replies require
    // individual message marks even when shown in a channel recap.
    if (item.marks.keys.every((id) => observed?[id]?.channelCatchUp == true)) {
      frontier = activityContextKey(item.channel.id);
    }
  } else if (source) {
    frontier = item.channel.id;
  }
  final current = ref.read(homeVisibleFeedProvider);
  final overlapping = current
      .where(
        (entry) =>
            entry.channel.id == item.channel.id &&
            (ordinaryRecap
                ? entry.id == item.id
                : source ||
                      entry.replyRootId == item.replyRootId ||
                      entry.id == 'source:${entry.channel.id}'),
      )
      .expand((entry) => entry.marks.entries)
      .any(
        (mark) => mark.value <= item.at && !item.marks.containsKey(mark.key),
      );
  if (excluded.isEmpty &&
      frontier != null &&
      !overlapping &&
      ref
          .read(channelsProvider.notifier)
          .hasCompleteUnreadWindow(item.channel.id) &&
      ref.read(catchUpCountReadyProvider)) {
    ref
        .read(readStateProvider.notifier)
        .markContextRead(frontier, item.at, explicit: true);
    return;
  }
  ref.read(readStateProvider.notifier).markMessagesRead(marks);
}

typedef _FeedRow = ({String id, String section, int at});

final _feedIndexProvider = Provider(
  (ref) => {
    for (final item in ref.watch(homeVisibleFeedProvider)) item.id: item,
  },
);
final _feedLayoutProvider = Provider(
  (ref) => _FeedLayout([
    for (final item in ref.watch(homeVisibleFeedProvider))
      (id: item.id, section: item.section, at: item.at),
  ]),
);

class _FeedLayout {
  const _FeedLayout(this.rows);
  final List<_FeedRow> rows;
  // A card's time alone does not change the layout: the page rebuilds only
  // when a card arrives, leaves or moves, and reads the times then.
  @override
  bool operator ==(Object other) =>
      other is _FeedLayout &&
      rows.length == other.rows.length &&
      Iterable<int>.generate(rows.length).every(
        (i) =>
            rows[i].id == other.rows[i].id &&
            rows[i].section == other.rows[i].section,
      );
  @override
  int get hashCode =>
      Object.hashAll([for (final row in rows) (row.id, row.section)]);
}

class _SelectedEntry {
  const _SelectedEntry(this.entry);
  final CatchUpEntry? entry;
  @override
  bool operator ==(Object other) {
    if (other is! _SelectedEntry) return false;
    final a = entry, b = other.entry;
    if (a == null || b == null) return a == b;
    return identical(a, b) ||
        (a.id == b.id &&
            a.channel == b.channel &&
            a.messageId == b.messageId &&
            a.messageKind == b.messageKind &&
            a.replyHeadId == b.replyHeadId &&
            a.replyRootId == b.replyRootId &&
            a.threadId == b.threadId &&
            a.section == b.section &&
            a.source == b.source &&
            a.title == b.title &&
            a.message == b.message &&
            a.author == b.author &&
            a.kind == b.kind &&
            a.at == b.at &&
            _sameTags(a.tags, b.tags) &&
            mapEquals(a.marks, b.marks) &&
            setEquals(a.mentionIds, b.mentionIds) &&
            a.channelMessages.length == b.channelMessages.length &&
            Iterable<int>.generate(a.channelMessages.length).every((i) {
              final x = a.channelMessages[i], y = b.channelMessages[i];
              return x.id == y.id &&
                  x.content == y.content &&
                  x.pubkey == y.pubkey &&
                  x.createdAt == y.createdAt &&
                  _sameTags(x.tags, y.tags);
            }));
  }

  @override
  int get hashCode => entry?.id.hashCode ?? 0;
}

bool _sameTags(List<List<String>> a, List<List<String>> b) =>
    identical(a, b) ||
    (a.length == b.length &&
        Iterable<int>.generate(a.length).every((i) => listEquals(a[i], b[i])));
