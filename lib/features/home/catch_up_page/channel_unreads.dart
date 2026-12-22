part of '../catch_up_page.dart';

class _UnreadCards {
  const _UnreadCards(this.cards);
  final List<CatchUpEntry> cards;
  @override
  bool operator ==(Object other) =>
      other is _UnreadCards &&
      cards.length == other.cards.length &&
      Iterable<int>.generate(cards.length).every(
        (i) => _SelectedEntry(cards[i]) == _SelectedEntry(other.cards[i]),
      );
  @override
  int get hashCode => Object.hashAll(cards.map((card) => card.id));
}

/// The unread conversations behind a channel's Unread row in Messages.
class ChannelUnreadsPage extends ConsumerWidget {
  const ChannelUnreadsPage({
    super.key,
    required this.channelId,
    required this.conversation,
  });
  final String channelId;

  /// The channel these unreads belong to, opened by its title and Go to channel.
  final ConversationTarget conversation;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cards = ref
        .watch(channelUnreadCardsProvider(channelId).select(_UnreadCards.new))
        .cards;
    final current = ModalRoute.isCurrentOf(context) == true;
    final ready =
        ref.watch(channelsProvider.select((state) => state.hasValue)) &&
        ref.watch(readStateProvider.select((state) => state.isReady));
    // With no cards, caught up only once the reader's group mentions are
    // known: loading while they are read, Retry after a failed read.
    final groupRead = cards.isEmpty && ready
        ? ref.watch(groupReadStatusProvider)
        : GroupReadStatus.settled;
    final channel = ref.watch(
      channelsProvider.select(
        (state) => state.value?.where((c) => c.id == channelId).firstOrNull,
      ),
    );
    final name = channel == null
        ? ''
        : channel.isDm
        ? resolveDmChannelDisplayLabel(
            channel,
            currentPubkey: ref.watch(myPubkeyProvider),
            names: ref.watch(identityNameSourcesProvider),
          )
        : channel.name;
    final caughtUp =
        cards.isEmpty && ready && groupRead == GroupReadStatus.settled;
    final empty = cards.isEmpty && ready;
    void openChannel() {
      // Caught up, the channel takes this page's place, so Back skips it.
      openConversation(
        context,
        conversation,
        replacing: caughtUp,
        usePane: caughtUp && ConversationPaneScope.isBaseRouteOf(context),
      );
    }

    final titleLabel = 'Unreads, open $name';
    final bottom = conversationNavigationBottomPadding(context);
    final theme = Theme.of(context);
    final colors = _catchUpColors(theme);
    return FrostedScaffold(
      useUtilitySurfaceTheme: theme.brightness == Brightness.light,
      backgroundColor: colors.background,
      appBar: FrostedAppBar(
        bottomHeight: bottom,
        alwaysFrosted: true,
        nativeSubtitle: name.isEmpty ? null : name,
        onNativeTitlePressed: name.isEmpty ? null : openChannel,
        nativeTitleAccessibilityLabel: name.isEmpty ? null : titleLabel,
        title: name.isEmpty
            ? const Text('Unreads')
            : Semantics(
                button: true,
                label: titleLabel,
                onTap: openChannel,
                excludeSemantics: true,
                child: TextButton(
                  onPressed: openChannel,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('Unreads', style: channelTitleTextStyle),
                      Flexible(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.textTheme.labelSmall,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
        nativeTitle: 'Unreads',
      ),
      body: empty
          ? SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Grid.gutter),
                child: Center(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        switch (groupRead) {
                          GroupReadStatus.settled => Text(
                            _caughtUpHeadline,
                            style: context.textTheme.titleLarge,
                          ),
                          GroupReadStatus.pending
                              when ref.watch(groupReadOfflineProvider) =>
                            Text(
                              groupReadOfflineText,
                              textAlign: TextAlign.center,
                              style: context.textTheme.bodyMedium,
                            ),
                          GroupReadStatus.pending => Semantics(
                            label: 'Loading',
                            child: const SizedBox.square(
                              dimension: Grid.lg,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                          GroupReadStatus.failed => Column(
                            children: [
                              Text(
                                'Couldn’t check for mentions',
                                style: context.textTheme.bodyMedium,
                              ),
                              TextButton(
                                onPressed: () => refreshGroupRead(ref),
                                child: const Text('Retry'),
                              ),
                            ],
                          ),
                        },
                        const SizedBox(height: Grid.md),
                        _SecondaryButton(
                          label: 'Go to channel',
                          onPressed: openChannel,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          : _HomeVisibility(
              visible: current,
              child: ListView.builder(
                padding: EdgeInsets.fromLTRB(
                  Grid.half,
                  frostedAppBarHeight(context, bottomHeight: bottom) +
                      Grid.half,
                  Grid.half,
                  MediaQuery.paddingOf(context).bottom + Grid.half,
                ),
                scrollCacheExtent: const ScrollCacheExtent.pixels(0),
                itemCount: cards.length,
                itemBuilder: (context, index) {
                  final card = cards[index];
                  return _FeedCard(
                    key: ValueKey(card.id),
                    item: card,
                    strokeColor: colors.card,
                    cardColor: colors.card,
                    openOnStack: true,
                  );
                },
              ),
            ),
    );
  }
}
