part of '../channels_page.dart';

// Top level, so a cached tile's tap holds only the handler ref and its
// channel, not the build that created it.
VoidCallback _tapVia(
  ObjectRef<void Function(Channel)?> handler,
  Channel channel,
) =>
    () => handler.value?.call(channel);

class _ChannelsBody extends StatelessWidget {
  final GlobalKey? optionsKey;
  final Widget? soloSliver;
  final VoidCallback? onInbox;
  final List<Channel>? channels;
  final AsyncValue<List<Channel>> channelsAsync;
  final bool showError;
  final SessionStatus sessionStatus;
  final ValueChanged<bool> onReadyChanged;
  final String? currentPubkey;
  final double topSectionHeight;
  final Widget? scrollingFilters;

  /// Hides rows once they scroll under the header, for a header that keeps
  /// its big title and so has nothing to show over them.
  final bool clipUnderHeader;
  final bool duoPins;
  final bool usesPinnedGradient;
  final ScrollController scrollController;
  final Future<void> Function() onRefresh;
  final Future<void> Function(Channel channel) onSelectChannel;
  final ChannelUnreadsPageBuilder unreadsPageBuilder;
  final ConversationStepperSlot? stepper;

  /// Messages' quick filter, shown by the chips in the page header.
  final ValueNotifier<_QuickFilter> quick;
  final ValueNotifier<String?> quickProject;

  const _ChannelsBody({
    this.soloSliver,
    this.optionsKey,
    required this.quick,
    required this.quickProject,
    required this.onInbox,
    required this.channels,
    required this.channelsAsync,
    required this.showError,
    required this.sessionStatus,
    required this.onReadyChanged,
    required this.currentPubkey,
    required this.topSectionHeight,
    required this.scrollingFilters,
    this.clipUnderHeader = false,
    required this.duoPins,
    required this.usesPinnedGradient,
    required this.scrollController,
    required this.onRefresh,
    required this.onSelectChannel,
    required this.unreadsPageBuilder,
    this.stepper,
  });

  @override
  Widget build(BuildContext context) {
    final inbox = Semantics(
      label: 'Activity',
      button: true,
      onTap: onInbox,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.md),
        onTap: onInbox,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: _kChannelSectionInset,
            vertical: _kChannelRowVerticalPadding,
          ),
          child: Row(
            children: [
              SizedBox(
                width: _kChannelLeadingWidth,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Icon(
                    BuzzIcons.bell,
                    size: _kChannelIconSize,
                    color: navigationPrimaryForeground(context),
                  ),
                ),
              ),
              const SizedBox(width: _kChannelLabelGap),
              Expanded(
                child: Text(
                  'Activity',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: navigationSectionTextStyle.copyWith(
                    fontSize: 17,
                    height: 22 / 17,
                    color: navigationPrimaryForeground(context),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final barHeight = topSectionHeight;
    final loadedChannels = channels;
    final loading = loadedChannels == null && !showError;
    final content = showError && channelsAsync.hasError
        ? Padding(
            padding: EdgeInsets.only(top: barHeight),
            child: _ErrorView(error: channelsAsync.error!, onRetry: onRefresh),
          )
        : loadedChannels == null
        ? const SizedBox.shrink()
        : SilentRefresh(
            onRefresh: onRefresh,
            child: _ClipUnderHeader(
              height: clipUnderHeader ? barHeight : null,
              child: CustomScrollView(
                controller: scrollController,
                // Transparent list gaps must remain hit-testable so a new drag
                // can interrupt ballistic scrolling. The app bar is painted
                // later and retains its community and profile controls.
                hitTestBehavior: HitTestBehavior.translucent,
                slivers: [
                  _SliverChannelsList(
                    duoPins: duoPins,
                    optionsKey: optionsKey,
                    quick: quick,
                    quickProject: quickProject,
                    headerHeight: barHeight,
                    scrollingFilters: scrollingFilters,
                    inbox: onInbox == null ? null : inbox,
                    usesPinnedGradient: usesPinnedGradient,
                    channels: loadedChannels,
                    currentPubkey: currentPubkey,
                    onSelectChannel: onSelectChannel,
                    unreadsPageBuilder: unreadsPageBuilder,
                    soloSliver: soloSliver,
                    stepper: stepper,
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: MediaQuery.paddingOf(context).bottom,
                    ),
                  ),
                ],
              ),
            ),
          );

    final reveal = SkeletonReveal(
      onReadyChanged: onReadyChanged,
      loading: loading,
      loadingSemanticsKey: const Key('channels-connection-skeleton'),
      loadingLabel: switch (sessionStatus) {
        SessionStatus.connecting => 'Connecting',
        SessionStatus.reconnecting => 'Reconnecting',
        _ => 'Loading',
      },
      shimmerEnabled: sessionStatus != SessionStatus.disconnected,
      skeleton: _ChannelsSkeleton(
        channels: loadedChannels,
        topInset:
            barHeight + (onInbox != null && loadedChannels == null ? 56 : 0),
      ),
      content: content,
    );
    return Stack(
      children: [
        reveal,
        if (onInbox != null &&
            (loadedChannels == null || (showError && channelsAsync.hasError)))
          Positioned(top: barHeight, left: 0, right: 0, child: inbox),
      ],
    );
  }
}

class _SliverChannelsList extends HookConsumerWidget {
  final List<Channel> channels;
  final String? currentPubkey;
  final Future<void> Function(Channel channel) onSelectChannel;
  final ChannelUnreadsPageBuilder unreadsPageBuilder;

  /// Home's Solo chats, rendered at the Solo section's place in the order.
  /// Without it, Solo chats stay out of this list.
  final GlobalKey? optionsKey;
  final Widget? soloSliver;
  final ConversationStepperSlot? stepper;
  final ValueNotifier<_QuickFilter> quick;
  final ValueNotifier<String?> quickProject;

  final bool duoPins;
  final bool usesPinnedGradient;
  final double headerHeight;
  final Widget? scrollingFilters;
  final Widget? inbox;

  const _SliverChannelsList({
    required this.duoPins,
    required this.usesPinnedGradient,
    required this.headerHeight,
    required this.scrollingFilters,
    this.inbox,
    required this.channels,
    required this.currentPubkey,
    required this.onSelectChannel,
    required this.unreadsPageBuilder,
    this.soloSliver,
    this.optionsKey,
    this.stepper,
    required this.quick,
    required this.quickProject,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // One Solo element for All, the filters and the empty list, so a chip
    // change moves it instead of mounting a new one. The outer subtree has
    // no key because LeadingSection reuses a section's key.
    final soloKey = useMemoized(GlobalKey.new);
    final keyedSolo = soloSliver == null
        ? null
        : KeyedSubtree(
            child: KeyedSubtree(key: soloKey, child: soloSliver!),
          );
    final readState = ref.watch(readStateProvider);
    final sectionsState = ref.watch(channelSectionsProvider);
    final layout = ref.watch(sidebarLayoutProvider);
    final legacySoloIds = ref.watch(
      meGroupsProvider.select((g) => g.value?.channels ?? const <String>[]),
    );
    final mutesState = ref.watch(channelMutesProvider);
    final mutedChannelIds = mutedChannelIdsOf(mutesState);
    final starsState = ref.watch(channelStarsProvider);
    final starredChannelIds = {
      for (final entry in starsState.store.channels.entries)
        if (entry.value.starred) entry.key,
    };
    bool isSoloRow(Channel channel) => channel.isSoloChat(legacySoloIds);
    // Team conversations own this list's read-state seeding and highlights;
    // Solo rows keep Solo's own unread tracking.
    final visibleChannels = channels
        .where(
          (channel) =>
              channel.isMember && !channel.isArchived && !isSoloRow(channel),
        )
        .toList();
    final soloChannels = soloSliver == null
        ? const <Channel>[]
        : channels
              .where((c) => c.isMember && !c.isArchived && isSoloRow(c))
              .toList();
    final display = optionsKey == null
        ? const MessagesDisplay(messages: false)
        : ref.watch(messagesDisplayProvider);
    // A quick filter narrows the list in place; rows stay in their sections.
    useValueListenable(quick);
    final project = quickProject;
    useValueListenable(project);
    // A project chip whose project is gone resets to All, so it doesn't
    // return on its own if the project comes back.
    final projectGone =
        quick.value == _QuickFilter.project &&
        !layout.sectionKeys.contains(project.value);
    useEffect(() {
      if (!projectGone) return null;
      // The chips live in the header, so reset after this build.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // The page may have closed, or the project come back, by then.
        if (!context.mounted || quick.value != _QuickFilter.project) return;
        if (ref
            .read(sidebarLayoutProvider)
            .sectionKeys
            .contains(project.value)) {
          return;
        }
        quick.value = _QuickFilter.all;
        project.value = null;
      });
      return null;
    }, [projectGone]);
    final quickFilter = !display.messages || projectGone
        ? _QuickFilter.all
        : quick.value;
    final filtered = quickFilter != _QuickFilter.all;
    // Until read state is ready, Unreads says it is checking, as without groups.
    final groupRead = quickFilter == _QuickFilter.unreads && readState.isReady
        ? ref.watch(groupReadStatusProvider)
        : GroupReadStatus.settled;
    final pinned = soloSliver == null
        ? null
        : ref.watch(channelPinsProvider).store.channels;
    final pins = [
      ...soloChannels,
      ...visibleChannels,
    ].where((c) => pinned?[c.id]?.enabled == true).toList();
    final pinnedIds = {for (final channel in pins) channel.id};
    // Place each row once, as desktop's sidebar does: Starred, then its
    // workspace, then its home section. Mobile doesn't show forums.
    final sectionKeyOf = <String, String>{};
    final buckets = <String, List<Channel>>{};
    for (final channel in [...visibleChannels, ...soloChannels]) {
      if (!channel.isStream && !channel.isDm) continue;
      final solo = isSoloRow(channel);
      final key = layout.sectionKeyFor(
        channel.id,
        starred: starredChannelIds.contains(channel.id),
        home: solo
            ? 'solo'
            : channel.isDm
            ? 'dms'
            : 'channels',
      );
      sectionKeyOf[channel.id] = key;
      // Solo's own section lists its chats itself.
      if (key != 'solo') (buckets[key] ??= []).add(channel);
    }
    final unsortedDms = buckets['dms'] ?? const <Channel>[];
    // Rebuild only when the DM order changes, not for every profile fetch.
    final dmOrder = ref.watch(
      identityNameSourcesProvider.select(
        (names) => [
          for (final channel in sortDmChannelsByDisplayLabel(
            unsortedDms,
            currentPubkey: currentPubkey,
            names: names,
          ))
            channel.id,
        ].join('\u0000'),
      ),
    );
    final dmRank = {
      for (final (index, id) in dmOrder.split('\u0000').indexed) id: index,
    };
    final dmChannels = unsortedDms.toList()
      ..sort((a, b) => dmRank[a.id]!.compareTo(dmRank[b.id]!));

    final sortState = ref.watch(channelSortProvider);
    final filters = ref.watch(channelFilterProvider);
    // The list reads only the store. A resume refresh notifies busy and
    // settle and replaces the store with an equal one.
    useListenableSelector(filters, () => filters?.store.encoded);
    final selectedChannel = useState<String?>(null);
    // The conversation open beside the list (tablet), or being opened.
    final openId =
        selectedChannel.value ??
        ConversationPaneScope.maybeOf(context)?.selectedId;
    final clock = useState(0);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final activity = <String, AsyncValue<int?>>{};

    var nextExpiry = 0;
    for (final MapEntry(key: id, value: key) in sectionKeyOf.entries) {
      final group = sidebarGroupKey(key);
      if (display.modeFor(filters?.store, group) != ChannelFilterMode.active) {
        continue;
      }
      final evidence = ref.watch(
        display.explicitlyActive(filters?.store, group)
            ? channelFilterActivityProvider(id)
            : cachedChannelFilterActivityProvider(id),
      );
      activity[id] = evidence;
      // Solo uses the same evidence and handles its own row expiry.
      if (key == 'solo') continue;
      final at = evidence.asData?.value;
      if (at == null) continue;
      final expiry = at + display.windowFor(filters?.store, group);
      if (expiry > now && (nextExpiry == 0 || expiry < nextExpiry)) {
        nextExpiry = expiry;
      }
    }
    useEffect(() {
      if (nextExpiry == 0) return null;
      final timer = Timer(
        Duration(seconds: nextExpiry - now),
        () => clock.value++,
      );
      return timer.cancel;
    }, [nextExpiry, clock.value]);
    Future<void> openFilteredChannel(Channel channel) async {
      selectedChannel.value = channel.id;
      try {
        await onSelectChannel(channel);
      } finally {
        if (context.mounted) selectedChannel.value = null;
      }
    }

    final initialSeedComplete = useState(false);
    final seededPubkey = useRef<String?>(null);
    final seedCompleteForPubkey =
        seededPubkey.value == readState.pubkey && initialSeedComplete.value;

    useEffect(() {
      if (!readState.isReady) {
        return null;
      }

      return deferReadStateUpdate(context, () {
        if (seededPubkey.value != readState.pubkey) {
          seededPubkey.value = readState.pubkey;
          initialSeedComplete.value = false;
        }

        if (initialSeedComplete.value) {
          return;
        }

        final seeds = <String, int>{};
        for (final channel in visibleChannels) {
          if (readState.contexts.containsKey(channel.id)) {
            continue;
          }

          final lastMessageAt = dateTimeToUnixSeconds(channel.lastMessageAt);
          if (lastMessageAt != null) {
            seeds[channel.id] = lastMessageAt;
          }
        }
        // Captured now; applied once synced read state loads, since a
        // missing mark is unknown until then.
        ref.read(readStateProvider.notifier).seedContextsRead(seeds);
        initialSeedComplete.value = true;
      });
    }, [readState.isReady, readState.pubkey, visibleChannels]);

    final highlights = computeChannelListHighlights(
      channels: visibleChannels,
      readState: readState,
      channelsNotifier: ref.read(channelsProvider.notifier),
    );
    bool seeded(String channelId) =>
        seedCompleteForPubkey ||
        readState.effectiveTimestamp(channelId) != null;
    final locallyForcedChannelIds = readState.locallyForcedChannelIds;
    final unreadChannelIds = highlights.unread
        .where((id) => seeded(id) || locallyForcedChannelIds.contains(id))
        .toSet();
    final rowUnreadChannelIds = unreadChannelIds.intersection(
      highlights.rowUnread,
    );
    final attentionChannelIds = highlights.attention.where(seeded).toSet();
    // Solo rows show Solo's own unread state; filters must agree with it.
    final soloUnreadIds = soloSliver == null
        ? const <String>{}
        : ref.watch(meUnreadChannelIdsProvider);

    final targets = display.messages
        ? ref.watch(messagesActivityTargetsProvider)
        : const <String, MessagesActivityTarget>{};
    final confirmedMutedIds = mutesState.confirmedMutedChannelIds;
    final markedUnreadIds = ref.watch(forcedUnreadChannelIdsProvider);
    // Each row carries its own unread state, so the bold label, the dot, the
    // tap target and the Unreads chip all read the same value.
    MessagesRowUnread unreadOf(Channel channel) {
      final solo = isSoloRow(channel);
      final soloUnread = solo && soloUnreadIds.contains(channel.id);
      return messagesRowUnread(
        channel,
        unread: solo ? soloUnread : unreadChannelIds.contains(channel.id),
        rowUnread: solo ? soloUnread : rowUnreadChannelIds.contains(channel.id),
        attention: attentionChannelIds.contains(channel.id),
        muted: mutedChannelIds.contains(channel.id),
        markedUnread: markedUnreadIds.contains(channel.id),
        confirmedMuted:
            mutedChannelIds.contains(channel.id) &&
            confirmedMutedIds.contains(channel.id),
        target: targets[channel.id],
        solo: solo,
      );
    }

    // Desktop's unified sort record is read-only here.
    ValueChanged<ChannelSortMode>? sortSetter(String groupKey) =>
        sortState.editable
        // Live sections at apply time: See all outlives syncs, and a stale
        // list would prune their saved sorts on every device.
        ? (mode) {
            if (!context.mounted) return;
            ref
                .read(channelSortProvider.notifier)
                .setSortModeFor(
                  groupKey,
                  mode,
                  liveSectionIds: [
                    for (final s in ref.read(sidebarLayoutProvider).sections)
                      s.id,
                  ],
                );
          }
        : null;

    final collapseProvider = collapsedSectionsProvider(
      ref.watch(collapsedSectionKeyProvider),
    );
    final collapsed = ref.watch(collapseProvider);
    bool sectionExpanded(String key) => key == 'solo'
        ? ref.read(soloSectionExpandedProvider)
        : !collapsed.contains(key);

    Future<void> toggleSection(String key) async {
      try {
        await ref.read(collapseProvider.notifier).toggle(key);
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('Could not save sidebar preference.')),
          );
        }
      }
    }

    bool visible(String group, Channel channel) {
      final unread = unreadOf(channel);
      // Favorites and Project already narrow the list to one section, so they
      // list every row in it, old ones too, a muted one included.
      if (quickFilter == _QuickFilter.favorites ||
          quickFilter == _QuickFilter.project) {
        return true;
      }
      // Pins only show under All, so their rows only leave their own sections
      // there, and only while they look read: Pins shows no unread, so an
      // unread pin keeps its row, cue and reply target. A muted chat is listed
      // like any other; it only stays quiet.
      if (display.messages &&
          !filtered &&
          pinnedIds.contains(channel.id) &&
          !unread.looksUnread) {
        return false;
      }
      // Unreads lists exactly the rows that look unread.
      if (quickFilter == _QuickFilter.unreads && !unread.looksUnread) {
        return false;
      }
      final evidence = activity[channel.id];
      return channelMatchesFilter(
        mode: display.modeFor(filters?.store, group),
        unread: unread.bold || unread.attention,
        activitySeconds: evidence?.asData?.value,
        activityKnown: evidence?.asData != null,
        nowSeconds: now,
        windowSeconds: display.windowFor(filters?.store, group),
        // A row that looks unread stays listed however old the chat's last
        // message, as the Unread section it replaced listed it.
        selected:
            openId == channel.id || (display.messages && unread.looksUnread),
      );
    }

    // Only the team sections record can be edited, and only until desktop's
    // unified workspaces exist. The mobile display order is stored separately.
    final teamSections = sectionsState.editable
        ? (sectionsState.store.sections.toList()
            ..sort((a, b) => a.order.compareTo(b.order)))
        : const <ChannelSection>[];
    final teamSectionIds = {for (final s in teamSections) s.id};
    // A Team workspace's layout ID differs from its section ID when a Solo
    // project shares that ID.
    String? teamIdOf(String key) => switch (layout.section(key.substring(6))) {
      WorkspaceSection(:final teamId?) when teamSectionIds.contains(teamId) =>
        teamId,
      _ => null,
    };
    // A tile whose inputs are unchanged reuses its widget, so a message in
    // another channel doesn't rebuild it. Reused tiles tap through refs to the
    // latest handlers, so they never run a stale one. Rows whose channel left
    // the list are dropped, which bounds the cache by the current list.
    final tileCache = useRef(<String, (Channel, Object, Widget)>{});
    tileCache.value.removeWhere((id, _) => !sectionKeyOf.containsKey(id));
    final activityLatest = useRef<void Function(Channel)?>(null);
    Widget row(Channel channel, String key, [VoidCallback? onTap]) {
      if (isSoloRow(channel)) {
        return SoloChatTile(
          key: ValueKey(channel.id),
          channel: channel,
          onTap: onTap,
        );
      }
      final inputs = (
        unread: unreadOf(channel),
        isMuted: mutedChannelIds.contains(channel.id),
        currentPubkey: currentPubkey,
        sectionId: key.startsWith('group:') ? teamIdOf(key) : null,
      );
      Widget tile(VoidCallback onTap) => _ChannelTile(
        key: ValueKey(channel.id),
        channel: channel,
        unread: inputs.unread,
        isMuted: inputs.isMuted,
        currentPubkey: inputs.currentPubkey,
        onTap: onTap,
        sectionId: inputs.sectionId,
      );
      if (onTap != null) return tile(onTap);
      if (tileCache.value[channel.id] case (
        final c,
        final i,
        final widget,
      ) when identical(c, channel) && i == inputs) {
        return widget;
      }
      // A row opens at its mention or reply when it has one.
      final widget = tile(_tapVia(activityLatest, channel));
      tileCache.value[channel.id] = (channel, inputs, widget);
      return widget;
    }

    // [layoutId] keys the workspace's saved filter; it differs from the Team
    // section's ID when a Solo project shares that ID.
    _SectionEdits editsFor(ChannelSection section, String layoutId) => (
      onRename: () async {
        final config = ref.read(relayConfigProvider);
        final edit = await showSectionRenameEditor(context, section);
        if (!context.mounted || edit == null) return;
        final current = ref.read(relayConfigProvider);
        if (current.storedOrigin != config.storedOrigin ||
            current.nsec != config.nsec) {
          return;
        }
        ref
            .read(channelSectionsProvider.notifier)
            .renameSection(
              section.id,
              edit.name == section.name.trim() ? null : edit.name,
              icon: edit.icon == section.icon ? null : edit.icon,
            );
      },
      onDelete: () async {
        final account = ref.read(mobileSectionOrderKeyProvider);
        final confirmed = await showBuzzDialog<bool>(
          context: context,
          builder: (_) => AlertDialog(
            title: Text('Delete "${section.name}"?'),
            content: const Text(
              'Channels in this section will move back to the main list.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(
                  'Delete',
                  style: TextStyle(color: context.colors.error),
                ),
              ),
            ],
          ),
        );
        // Desktop can lock legacy edits while the confirmation is open; the
        // section and its saved filter then both stay.
        if (confirmed == true &&
            context.mounted &&
            ref.read(mobileSectionOrderKeyProvider) == account &&
            ref.read(channelSectionsProvider).editable) {
          // Local section removal must work without filter-read/write
          // authority. Cleanup is optional for this never-reused ID.
          ref.read(channelSectionsProvider.notifier).deleteSection(section.id);
          try {
            await filters?.clearDeletedSection(layoutId);
          } catch (_) {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    'Section deleted. Its saved filter could not be cleared.',
                  ),
                ),
              );
            }
          }
        }
      },
    );

    ConversationTarget conversationFor(Channel channel) => isSoloRow(channel)
        ? ConversationTarget(
            channel: channel,
            personalChat: channel.isPersonalChat(currentPubkey, legacySoloIds),
          )
        : ConversationTarget(
            channel: channel,
            placement: ChannelRoutePlacement.ordinary,
          );

    void openChat(Channel channel) {
      if (!context.mounted) return;
      isSoloRow(channel)
          ? openConversation(context, conversationFor(channel))
          : openFilteredChannel(channel);
    }

    Future<void> openActivity(Channel channel) async {
      final target = targets[channel.id];
      if (target == null) {
        openChat(channel);
        return;
      }
      if (target.unreadCount > 1) {
        Widget buildUnreads(BuildContext _) => CoveredRouteKeyboardInsets(
          child: unreadsPageBuilder(
            channelId: channel.id,
            conversation: conversationFor(channel),
          ),
        );
        final pane = ConversationPaneScope.maybeOf(context);
        if (pane != null) {
          pane.open(channel.id, buildUnreads, reopen: true);
        } else {
          await Navigator.of(
            context,
          ).push(MaterialPageRoute<void>(builder: buildUnreads));
        }
        return;
      }
      // The list highlights the open row by channel, not by message.
      openConversation(
        context,
        ConversationTarget(
          channel: channel,
          messageId: target.messageId,
          threadRootId: target.threadHeadId,
          placement: isSoloRow(channel)
              ? ChannelRoutePlacement.lookup
              : ChannelRoutePlacement.ordinary,
          personalChat: channel.isPersonalChat(currentPubkey, legacySoloIds),
        ),
        selectionId: channel.id,
      );
    }

    activityLatest.value = openActivity;

    // Solo's own section lists its chats itself; Unreads builds its rows here.
    final soloShelf = [
      for (final channel in soloChannels)
        if (sectionKeyOf[channel.id] == 'solo') channel,
    ];
    List<Channel> orderedRows(String key) {
      final mode = display.sortFor(sortState.store, sidebarGroupKey(key));
      if (key == 'solo') return sortChannelsForList(soloShelf, mode);
      // DMs default to the display-label alphabetical order (labels can
      // differ from channel names); Recent mode reorders by last message.
      return key == 'dms' && mode == ChannelSortMode.alpha
          ? dmChannels
          : sortChannelsForList(buckets[key] ?? const <Channel>[], mode);
    }

    // Under a chip a section stays expanded whatever its collapsed state;
    // Next Unread reads the rows the chip lists.
    final chipRows = <String, List<Channel>>{};
    List<Channel> chipRowsFor(String key) => chipRows[key] ??= orderedRows(
      key,
    ).where((c) => visible(sidebarGroupKey(key), c)).toList();
    bool expandedFor(String key) => filtered || sectionExpanded(key);
    VoidCallback? toggleFor(String key) =>
        filtered ? null : () => toggleSection(key);
    bool Function(Channel) visibleIn(String group) =>
        (c) => visible(group, c);
    // The preview is its first rows plus every row that looks unread and the
    // open one, so reading a row never makes it vanish while it is open.
    bool previewKeeps(Channel c) =>
        openId == c.id || (display.messages && unreadOf(c).looksUnread);

    Widget? sectionFor(String key) {
      final rows = buckets[key] ?? const <Channel>[];
      final group = sidebarGroupKey(key);
      ChannelSortMode mode() => display.sortFor(sortState.store, group);
      final channels = orderedRows(key);
      if (key == 'solo' && quickFilter != _QuickFilter.unreads) {
        return keyedSolo;
      }
      final previewLimit = filtered
          ? null
          : display.limitFor(filters?.store, group);
      if (key == 'starred' ||
          key == 'channels' ||
          key == 'dms' ||
          key == 'solo') {
        if (key == 'starred' && rows.isEmpty) return null;
        return _ChannelSection(
          // Only Unreads builds Solo's section here.
          key: ValueKey(key == 'solo' ? 'solo-unreads' : key),
          title: switch (key) {
            'starred' => 'Favorites',
            'channels' => 'Team',
            'solo' => 'Solo',
            _ => 'Direct messages',
          },
          group: group,
          expanded: expandedFor(key),
          onToggle: toggleFor(key),
          // Unreads feeds in only the rows it lists, so the read rows it
          // leaves out don't make a See all. Under Favorites or a Project,
          // only hidden muted chats make one.
          channels: quickFilter == _QuickFilter.unreads
              ? chipRowsFor(key)
              : channels,
          isVisible: visibleIn(group),
          alwaysShown: previewKeeps,
          buildRow: (c, [onTap]) => row(c, key, onTap),
          conversationFor: conversationFor,
          previewLimit: previewLimit,
          emptyLabel: switch (key) {
            'channels' => 'No stream channels yet',
            'dms' => 'No direct messages yet',
            _ => '',
          },
          sortMode: mode(),
          onSortModeChange: sortSetter(group),
        );
      }
      final section = layout.section(key.substring(6));
      if (section == null) return null;
      final teamId = teamIdOf(key);
      final team = teamSections.where((s) => s.id == teamId).firstOrNull;
      return _CustomChannelSection(
        key: ValueKey(key),
        section: section,
        channels: quickFilter == _QuickFilter.unreads
            ? chipRowsFor(key)
            : channels,
        isVisible: visibleIn(group),
        alwaysShown: previewKeeps,
        buildRow: (c, [onTap]) => row(c, key, onTap),
        conversationFor: conversationFor,
        previewLimit: previewLimit,
        expanded: expandedFor(key),
        onToggle: toggleFor(key),
        edits: team == null ? null : editsFor(team, section.id),
        sortMode: mode(),
        onSortModeChange: sortSetter(group),
      );
    }

    final pinsCard = soloSliver != null && pins.isNotEmpty
        ? _HomePinsSection(
            duoPins: duoPins,
            pins: pins,
            onLongPress: (channel) {
              if (isSoloRow(channel)) {
                SoloChatTile.showActions(context, channel, currentPubkey);
                return;
              }
              final key = sectionKeyOf[channel.id];
              showChannelDetailsSheet(
                context: context,
                channel: channel,
                currentPubkey: currentPubkey,
                isUnread: unreadOf(channel).needsYou,
                sectionId: key != null && key.startsWith('group:')
                    ? teamIdOf(key)
                    : null,
              );
            },
            currentPubkey: currentPubkey,
            // A pin returns to the chat if it is already open.
            onOpen: (channel) => openConversation(
              context,
              conversationFor(channel),
              returnToChat: true,
            ),
          )
        : null;
    final keys = layout.sectionKeys.where((key) => key != 'forums').toList();
    final orderKey = ref.watch(mobileSectionOrderKeyProvider);
    final saved = orderKey == null
        ? const <String>[]
        : ref.watch(mobileSectionOrderProvider(orderKey)).value ??
              const <String>[];
    final labels = <String, String>{};
    bool sectionShown(String key) => switch (quickFilter) {
      _QuickFilter.all => true,
      // Unreads keeps each row in its own section and lists the rows that
      // look unread.
      _QuickFilter.unreads => chipRowsFor(key).isNotEmpty,
      // A bucket with only hidden muted rows still shows, with See all.
      _QuickFilter.favorites =>
        key == 'starred' && buckets[key]?.isNotEmpty == true,
      _QuickFilter.project =>
        key == project.value && buckets[key]?.isNotEmpty == true,
    };
    bool exists(String key) => key == 'solo'
        ? soloSliver != null
        : !key.startsWith('group:') || layout.section(key.substring(6)) != null;
    final sections = <Widget>[if (!filtered) ?pinsCard];
    for (final key in resolveMobileSectionOrder(keys, saved)) {
      if (!exists(key)) continue;
      labels[key] = switch (key) {
        'starred' => 'Favorites',
        'solo' => 'Solo',
        'channels' => 'Team',
        'dms' => 'Direct messages',
        _ => layout.section(key.substring(6))!.name,
      };
      // A section the chip hides is never built.
      if (!sectionShown(key) ||
          (key != 'solo' && buckets[key]?.isEmpty == true)) {
        continue;
      }
      if (sectionFor(key) case final section?) sections.add(section);
    }
    // Option+Arrow steps through the rows each section shows, in order, as
    // desktop's sidebar does, Solo's included.
    List<Channel> shownRows(String key) {
      if (!exists(key) || !sectionShown(key) || !expandedFor(key)) {
        return const [];
      }
      if (filtered) return chipRowsFor(key);
      // Solo lists its chats only in Messages.
      if (key == 'solo' && !display.messages) return const [];
      final group = sidebarGroupKey(key);
      return messagesPreview(
        orderedRows(key).where((c) => visible(group, c)),
        display.limitFor(filters?.store, group),
        previewKeeps,
      );
    }

    bool step({required bool forward, required bool unreadOnly}) {
      if (!context.mounted) return false;
      final pane = ConversationPaneScope.maybeOf(context);
      final listed = [
        for (final key in resolveMobileSectionOrder(keys, saved))
          ...shownRows(key),
      ];
      final listedIds = {for (final c in listed) c.id};
      // A pin also listed as an unread row is visited there, at its target.
      final rows = [
        if (!filtered)
          for (final pin in pins)
            if (!listedIds.contains(pin.id)) pin,
        ...listed,
      ];
      final selected = rows.indexWhere((c) => c.id == pane?.selectedId);
      // Unread as the row shows it.
      bool eligible(Channel channel) =>
          !unreadOnly || unreadOf(channel).looksUnread;
      for (var offset = 1; offset <= rows.length; offset++) {
        final start = selected < 0 ? (forward ? -1 : rows.length) : selected;
        final index = (start + (forward ? offset : -offset)) % rows.length;
        final channel = rows[index];
        if (channel.id == pane?.selectedId) return false;
        if (eligible(channel)) {
          // A row with a mention or reply opens at it.
          openActivity(channel);
          return true;
        }
      }
      return false;
    }

    stepper?.step = step;
    final lastStep = useRef<ConversationStep?>(null)..value = step;
    // A key pressed after the list goes away steps nowhere and stays with the
    // focused widget.
    useEffect(
      () => () {
        final slot = stepper;
        if (slot != null && slot.step == lastStep.value) slot.step = null;
      },
      [stepper],
    );
    final empty = sectionKeyOf.isEmpty && layout.sections.isEmpty;
    final paneInsets = duoPins ? duoContentInsetsOf(context) : EdgeInsets.zero;
    Widget inset(Widget sliver) => paneInsets == EdgeInsets.zero
        ? sliver
        : SliverPadding(padding: paneInsets, sliver: sliver);
    Widget bucket(Widget section) => section is _HomePinsSection && duoPins
        ? section
        : inset(soloSliver == null ? section : _homeBucket(context, section));
    final inventory = SliverMainAxisGroup(
      slivers: [
        // Filtered lists render their own rows. Keep Home's creation
        // actions mounted without showing the Solo section or its shortcuts.
        if (filtered && !empty && soloSliver != null)
          SliverOffstage(
            offstage: true,
            sliver: FilteredSoloActions(
              workspaceId: quickFilter == _QuickFilter.project
                  ? project.value?.substring(6)
                  : null,
              child: keyedSolo!,
            ),
          ),
        if (empty) ...[
          if (pinsCard != null) bucket(pinsCard),
          if (soloSliver != null) inset(keyedSolo!),
          inset(const SliverToBoxAdapter(child: _EmptyState())),
        ],
        if (!empty &&
            sections.isEmpty &&
            filtered &&
            groupRead != GroupReadStatus.settled)
          inset(
            SliverToBoxAdapter(
              child: _UnreadsGroupRead(
                failed: groupRead == GroupReadStatus.failed,
              ),
            ),
          ),
        if (!empty &&
            sections.isEmpty &&
            filtered &&
            // "All caught up" waits until the reader's group mentions are
            // known, as Home's caught-up state does.
            groupRead == GroupReadStatus.settled)
          inset(
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(Grid.md),
                child: Text(
                  switch (quickFilter) {
                    _QuickFilter.unreads when !readState.isReady =>
                      'Checking for unread messages…',
                    _QuickFilter.unreads => "You're all caught up",
                    _QuickFilter.favorites => 'No favorites yet',
                    _ => 'Nothing here yet',
                  },
                  textAlign: TextAlign.center,
                  style: context.textTheme.bodyMedium?.copyWith(
                    color: context.colors.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        if (!empty)
          for (final (index, section) in sections.indexed) ...[
            if (index > 0 && sections[index - 1] is! _HomePinsSection)
              const SliverToBoxAdapter(child: SizedBox(height: Grid.xxs)),
            LeadingSection(
              key: section.key ?? ValueKey(section.runtimeType),
              leading: index == 0,
              child: bucket(section),
            ),
          ],
      ],
    );
    Widget content = inventory;
    if (optionsKey != null) {
      if (showMessagesLayoutBounds) {
        content = DecoratedSliver(
          position: DecorationPosition.foreground,
          decoration: _MessagesAlignmentGuides(
            inset: MessagesSectionOptions.messagesGutter(context),
          ),
          sliver: content,
        );
      }
      content = MessagesSectionOptions(
        key: optionsKey,
        openTarget: (channel) => activityLatest.value?.call(channel),
        child: content,
      );
    }
    content = SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          // The list starts at the header's bottom, never under it: the
          // see-through header takes taps.
          child: SizedBox(
            height: headerHeight,
            child: Align(
              alignment: Alignment.topCenter,
              child: scrollingFilters,
            ),
          ),
        ),
        inset(const SliverToBoxAdapter(child: _ReadStateSyncNotice())),
        if (inbox != null)
          SliverPadding(
            padding: paneInsets + const EdgeInsets.only(top: Grid.twelve),
            sliver: SliverToBoxAdapter(child: inbox),
          ),
        if (usesPinnedGradient)
          content
        else
          DecoratedSliver(
            decoration: BoxDecoration(
              color: context.colors.surface,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(Radii.dialog),
              ),
            ),
            sliver: content,
          ),
      ],
    );
    if (orderKey == null) return content;
    return SectionOrderScope(
      labels: labels,
      sectionIds: {
        for (final key in labels.keys.where((k) => k.startsWith('group:')))
          key: ?teamIdOf(key),
      },
      edit: (key, section, remove) async {
        final actions = editsFor(section, key.substring(6));
        await (remove ? actions.onDelete : actions.onRename)();
      },
      defaultOrder: keys,
      storageKey: orderKey,
      child: content,
    );
  }
}

/// Says when unread status is not syncing with other devices: retries on tap
/// while connected, says it resumes on reconnect while offline, or, once the
/// relay refused read state for the session, says how to recover.
class _ReadStateSyncNotice extends ConsumerWidget {
  const _ReadStateSyncNotice();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (:failed, :unsupported) = ref.watch(
      readStateProvider.select(
        (state) =>
            (failed: state.syncFailed, unsupported: state.syncUnsupported),
      ),
    );
    final online = ref.watch(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
    );
    // Unsupported outlasts unrelated successes: marks stay unsendable until
    // a new session, so it does not depend on the current error.
    if (!failed && !unsupported) return const SizedBox.shrink();
    final text = Text(
      unsupported
          ? 'Unread status can’t sync with your other devices right now. Sign in again or restart Buzz to try again.'
          : online
          ? 'Unread status isn’t syncing with your other devices. Tap to retry.'
          // Reconnecting resyncs read state on its own.
          : 'Unread status isn’t syncing with your other devices. It will retry when you’re back online.',
      style: context.textTheme.bodySmall?.copyWith(
        color: context.colors.onSurfaceVariant,
      ),
    );
    if (unsupported || !online) {
      return Padding(
        key: const Key('read-state-sync-notice'),
        padding: const EdgeInsets.fromLTRB(
          Grid.gutter,
          Grid.xs,
          Grid.gutter,
          0,
        ),
        child: Padding(padding: const EdgeInsets.all(Grid.xs), child: text),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(Grid.gutter, Grid.xs, Grid.gutter, 0),
      child: Semantics(
        button: true,
        child: InkWell(
          key: const Key('read-state-sync-notice'),
          borderRadius: BorderRadius.circular(Radii.lg),
          onTap: () =>
              unawaited(ref.read(readStateProvider.notifier).retrySync()),
          child: Padding(padding: const EdgeInsets.all(Grid.xs), child: text),
        ),
      ),
    );
  }
}

/// Clips [child] below a header [height] tall, or only to its bounds when
/// null. The clip is always there, so turning it on or off (entering or
/// leaving the split layout) keeps the list and its scroll position.
class _ClipUnderHeader extends StatelessWidget {
  const _ClipUnderHeader({required this.height, required this.child});

  final double? height;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      ClipRect(clipper: _BelowClipper(height ?? 0), child: child);
}

class _BelowClipper extends CustomClipper<Rect> {
  const _BelowClipper(this.top);

  final double top;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTRB(0, top, size.width, max(top, size.height));

  @override
  bool shouldReclip(_BelowClipper oldClipper) => oldClipper.top != top;
}
