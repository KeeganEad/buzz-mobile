import 'package:buzz/shared/theme/expressive.dart';
import 'package:buzz/shared/widgets/expressive_list.dart';
import 'package:buzz/shared/widgets/profile_workspace.dart';
import '../../shared/widgets/top_edge_fade.dart';

import 'dart:async';

import 'package:buzz/shared/widgets/feedback_snackbar.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';

import '../../shared/widgets/duo_toolbar.dart';
import '../../shared/widgets/navigation_backdrop.dart';
import '../../shared/widgets/ios_navigation_bar.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import '../../shared/identity_archives/identity_archives.dart';
import '../../shared/identity_names/identity_names_provider.dart';
import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/mentions/mention_tags.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/avatar_image.dart';
import '../../shared/widgets/buzz_loading_indicator.dart';
import '../../shared/widgets/buzz_search_field.dart';
import '../../shared/widgets/filter_chip_bar.dart';
import '../../shared/widgets/top_level_page_header.dart';
import '../../shared/widgets/concentric_sheet_surface.dart';
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/message_author_meta.dart';
import '../channels/channel.dart';
import '../channels/channel_detail_page.dart';
import '../channels/open_conversation.dart';
import '../channels/channel_identity_names_provider.dart';
import '../channels/channel_link_navigation.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channels_provider.dart';
import '../channels/small_avatar.dart';
import '../channels/message_content.dart';
import '../channels/message_content/preview_text.dart'
    show messagePreviewIdentityKeys;
import '../channels/date_formatters.dart';
import '../forum/forum_thread_page.dart';
import '../profile/profile_provider.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/profile/user_profile.dart';
import '../../shared/relay/thread_reference.dart';
import 'recent_searches_provider.dart';
import 'search_provider.dart';

part 'search_page/centred_above_keyboard.dart';
part 'search_page/message_tile.dart';

enum _SearchFilter { all, messages, channels, people }

class SearchPage extends HookConsumerWidget {
  const SearchPage({this.tabReselection, this.embedded = false, super.key});

  final bool embedded;

  /// Notifies this page when its already-selected tab is tapped again.
  final ValueListenable<int>? tabReselection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final searchState = ref.watch(searchProvider);
    final currentPubkey = ref
        .watch(profileProvider)
        .whenData((value) => value?.pubkey)
        .value;
    final activeFilter = useState(_SearchFilter.all);
    final textController = useTextEditingController(text: searchState.query);
    final focusNode = useFocusNode();
    final nativeIos = defaultTargetPlatform == TargetPlatform.iOS;
    // The tab appears immediately. Keep its field on the same surface from
    // the first frame instead of replacing a placeholder with UIKit glass.
    final glassField = nativeIos && !embedded;
    final searchSurfaceColor =
        lightHeaderFill(context) ?? navigationSearchSurface(context);
    final searchPrimaryColor = navigationPrimaryForeground(context);
    final toolbar = DuoToolbarScope.maybeOf(context);
    final hasStrip = toolbar?.strip != null;
    final phoneTab = nativeIos && embedded;
    final androidPhoneTab =
        embedded &&
        defaultTargetPlatform == TargetPlatform.android &&
        !hasStrip &&
        MediaQuery.sizeOf(context).shortestSide < 600;
    const controlSize = 44.0;
    final fieldHeight = buzzSearchPageFieldHeight(
      context,
      minimum: phoneTab ? controlSize : Grid.xl,
    );
    final portraitInsets = phoneTab && !hasStrip
        ? duoPortraitSearchInsets(context, fieldHeight)
        : null;
    final filtersHeight = (phoneTab && hasStrip) || androidPhoneTab
        ? topLevelFilterRowHeight(context)
        : FilterChipBar.slidingFilterHeight(context) + Grid.half * 2;

    void activateSearch() => focusNode.requestFocus();

    // Opening search as its own route means the user wants to type, so raise
    // the keyboard right away instead of waiting for a tap on the field.
    useEffect(() {
      if (embedded) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) focusNode.requestFocus();
      });
      return null;
    }, const []);

    useEffect(() {
      final reselection = tabReselection;
      if (reselection == null) return null;
      void reactivateSearch() {
        focusNode.requestFocus();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) focusNode.requestFocus();
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      }

      reselection.addListener(reactivateSearch);
      return () => reselection.removeListener(reactivateSearch);
    }, [tabReselection, focusNode]);

    void closeSearch() {
      focusNode.unfocus();
      Navigator.of(context).pop();
    }

    void runRecentSearch(String query) {
      textController.value = TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      );
      activateSearch();
      ref.read(recentSearchesProvider.notifier).record(query);
      ref.read(searchProvider.notifier).search(query);
    }

    final compactDuo = hasStrip && isCompactDuoWindow(context);
    final expandedIos =
        nativeIos &&
        usesConversationPanes(
          context,
          strip: toolbar?.strip,
          windowSize: ProfileWorkspace.windowSizeOf(context),
        );
    return DuoToolbarPortal(
      strip: toolbar?.strip,
      active:
          !embedded &&
          (toolbar?.active ?? true) &&
          (ModalRoute.isCurrentOf(context) ?? true),
      actions: [
        IosNavigationAction(
          label: 'Close search',
          symbol: 'xmark',
          onPressed: closeSearch,
        ),
      ],
      child: Scaffold(
        backgroundColor: context.colors.surface,
        resizeToAvoidBottomInset: false,
        body: SafeArea(
          left: !hasStrip,
          right: !hasStrip,
          top: !hasStrip && portraitInsets == null,
          bottom: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              NavigationBackdrop(
                // Embedded results scroll below the field, so there is
                // nothing behind this header to blur.
                active: hasStrip && !embedded,
                suppressNativeView: !hasStrip || embedded,
                child: Padding(
                  padding: EdgeInsets.only(
                    top: hasStrip ? MediaQuery.paddingOf(context).top : 0,
                    left: toolbar?.contentInsets.left ?? 0,
                    right: toolbar?.contentInsets.right ?? 0,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding:
                            portraitInsets ??
                            EdgeInsets.fromLTRB(
                              Grid.gutter,
                              phoneTab && hasStrip
                                  ? duoSearchFieldTop(context, fieldHeight)
                                  : phoneTab
                                  ? (kToolbarHeight - controlSize) / 2
                                  : expandedIos
                                  ? Grid.twelve
                                  : compactDuo
                                  ? Grid.xs
                                  : Grid.half,
                              Grid.gutter,
                              androidPhoneTab
                                  ? phoneFilterTopGap +
                                        Grid.half -
                                        (expressiveAndroid ? Grid.xxs : 0)
                                  : phoneTab && hasStrip
                                  ? phoneFilterTopGap
                                  : phoneTab
                                  ? Grid.xs
                                  : Grid.xxs,
                            ),
                        child: Row(
                          children: [
                            if (!embedded && !hasStrip) ...[
                              if (nativeIos)
                                IosGlassNavigationButton(
                                  key: const Key('search-close'),
                                  icon: IosGlassNavigationIcon.close,
                                  semanticLabel: 'Close search',
                                  onPressed: closeSearch,
                                  controlSize: 48,
                                  foregroundColor: searchPrimaryColor,
                                )
                              else
                                SizedBox.square(
                                  key: const Key('search-close'),
                                  dimension: 48,
                                  child: IconButton(
                                    tooltip: 'Close search',
                                    onPressed: closeSearch,
                                    style: IconButton.styleFrom(
                                      side: context.navigationControlStroke,
                                      backgroundColor: searchSurfaceColor,
                                      foregroundColor: searchPrimaryColor,
                                    ),
                                    icon: const Icon(
                                      BuzzIcons.x,
                                      size: buzzSearchControlIconSize,
                                    ),
                                  ),
                                ),
                              const SizedBox(width: Grid.xxs),
                            ],
                            Expanded(
                              child: SizedBox(
                                key: const Key('search-field-container'),
                                height: fieldHeight,
                                child: ConcentricSheetSurface(
                                  enabled: glassField,
                                  usesGlass: true,
                                  providesSheetSurface: false,
                                  padding: EdgeInsets.zero,
                                  color: searchSurfaceColor,
                                  minimumRadius: fieldHeight / 2,
                                  contentClipRadius: fieldHeight / 2,
                                  child: BuzzSearchField.page(
                                    context,
                                    embedded: embedded,
                                    height: fieldHeight,
                                    controller: textController,
                                    focusNode: focusNode,
                                    onChanged: (value) => ref
                                        .read(searchProvider.notifier)
                                        .search(value),
                                    onSubmitted: (value) {
                                      final query = value.trim();
                                      if (query.isNotEmpty) {
                                        ref
                                            .read(
                                              recentSearchesProvider.notifier,
                                            )
                                            .record(query);
                                      }
                                    },
                                  ),
                                ),
                              ),
                            ),
                            if (embedded &&
                                defaultTargetPlatform == TargetPlatform.android)
                              ListenableBuilder(
                                listenable: Listenable.merge([
                                  focusNode,
                                  textController,
                                ]),
                                builder: (context, _) {
                                  final hasQuery =
                                      textController.text.isNotEmpty;
                                  final visible =
                                      hasQuery || focusNode.hasFocus;
                                  return androidSearchAction(
                                    context,
                                    visible: visible,
                                    tooltip: hasQuery
                                        ? 'Clear search'
                                        : 'Dismiss keyboard',
                                    onPressed: () {
                                      if (!hasQuery) {
                                        focusNode.unfocus();
                                        return;
                                      }
                                      textController.clear();
                                      ref.read(searchProvider.notifier).clear();
                                      activateSearch();
                                    },
                                  );
                                },
                              ),
                          ],
                        ),
                      ),
                      SizedBox(
                        key: const ValueKey('search-header-filters'),
                        height: filtersHeight,
                        child: FilterChipBar<_SearchFilter>(
                          sliding: true,
                          barVerticalPadding: Grid.half,
                          selected: activeFilter.value,
                          onSelected: (filter) {
                            if (activeFilter.value == filter) return;
                            unawaited(HapticFeedback.selectionClick());
                            activeFilter.value = filter;
                          },
                          items: [
                            for (final filter in _SearchFilter.values)
                              FilterChipItem(id: filter, label: filter.label),
                          ],
                        ),
                      ),
                      if (!phoneTab) const SizedBox(height: Grid.xxs),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: toolbar?.contentInsets ?? EdgeInsets.zero,
                  child: TopEdgeFade(
                    child: _SearchBody(
                      phoneTab: phoneTab,
                      state: searchState,
                      filter: activeFilter.value,
                      currentPubkey: currentPubkey,
                      onRecentSearchSelected: runRecentSearch,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SearchBody extends ConsumerWidget {
  final SearchState state;
  final _SearchFilter filter;
  final String? currentPubkey;
  final ValueChanged<String> onRecentSearchSelected;

  final bool phoneTab;
  const _SearchBody({
    required this.phoneTab,
    required this.state,
    required this.filter,
    required this.currentPubkey,
    required this.onRecentSearchSelected,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (state.query.isEmpty) {
      final recentSearches = ref.watch(recentSearchesProvider);
      if (recentSearches.isNotEmpty) {
        return _RecentSearches(
          phoneTab: phoneTab,
          searches: recentSearches,
          onSelected: onRecentSearchSelected,
          onClear: ref.read(recentSearchesProvider.notifier).clear,
        );
      }

      return _CentredAboveKeyboard(
        child: Padding(
          key: const Key('search-empty-state'),
          padding: const EdgeInsets.symmetric(
            horizontal: Grid.gutter,
            vertical: Grid.xs,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: Grid.xxl,
                height: Grid.xxl,
                decoration: BoxDecoration(
                  color: context.controlSurface,
                  shape: BoxShape.circle,
                ),
                child: const Icon(BuzzIcons.search, size: 40),
              ),
              const SizedBox(height: Grid.gutter),
              Text(
                'Search messages, channels, and people',
                textAlign: TextAlign.center,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final showChannels =
        filter == _SearchFilter.all || filter == _SearchFilter.channels;
    final showPeople =
        filter == _SearchFilter.all || filter == _SearchFilter.people;
    final showMessages =
        filter == _SearchFilter.all || filter == _SearchFilter.messages;
    // Known-archived people leave the results. The search asks for more
    // people than are shown, so they do not push live people out.
    final archived = ref.watch(hiddenArchivedIdentitiesProvider);
    final people = state.userResults
        .where((user) => !archived.contains(user.pubkey.toLowerCase()))
        .take(searchPeopleShown)
        .toList();

    // Only the active tab's results count, so a tab with none of its own
    // says so rather than showing a blank list.
    final hasAnyResults =
        (showChannels && state.channelResults.isNotEmpty) ||
        (showPeople && people.isNotEmpty) ||
        (showMessages && state.messageResults.isNotEmpty);
    void recordResultSelection() =>
        ref.read(recentSearchesProvider.notifier).record(state.query);
    // A failed directory means unjoined open channels may be missing, so the
    // page must not claim there are no results.
    final channelsFailed = showChannels && state.channelSearchFailed;
    void retryChannels() => ref.read(searchProvider.notifier).retryChannels();

    if (!state.isLoading && !hasAnyResults && channelsFailed) {
      return _CentredAboveKeyboard(
        child: _ChannelSearchFailed(onRetry: retryChannels),
      );
    }

    if (!state.isLoading && !hasAnyResults) {
      // The query is quoted in full, so the message wraps inside the page
      // gutters, and scrolls when a paste or a large text size makes it
      // taller than the space above the keyboard.
      return _CentredAboveKeyboard(
        key: const Key('search-no-results-state'),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Grid.gutter,
            vertical: Grid.xs,
          ),
          child: Text(
            "No results for '${state.query}'",
            textAlign: TextAlign.center,
            style: context.textTheme.bodyMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return CustomScrollView(
      key: const Key('search-results-list'),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.only(
            bottom:
                Grid.xl +
                MediaQuery.paddingOf(context).bottom +
                MediaQuery.viewInsetsOf(context).bottom,
          ),
          sliver: SliverMainAxisGroup(
            slivers: [
              if (showChannels && state.channelResults.isNotEmpty)
                _ChannelsSection(
                  channels: state.channelResults,
                  onResultSelected: recordResultSelection,
                ),
              if (channelsFailed)
                SliverToBoxAdapter(
                  child: _ChannelSearchFailed(onRetry: retryChannels),
                ),
              if (showPeople && people.isNotEmpty)
                _PeopleSection(
                  users: people,
                  onResultSelected: recordResultSelection,
                ),
              if (showMessages && state.messageResults.isNotEmpty)
                _MessagesSection(
                  hits: state.messageResults,
                  currentPubkey: currentPubkey,
                  onResultSelected: recordResultSelection,
                ),
              if (state.isLoading)
                const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.all(Grid.sm),
                    child: Center(
                      child: BuzzLoadingIndicator(
                        size: 36,
                        semanticLabel: 'Loading more search results',
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Tells the user open-channel search failed, with desktop's Retry channels.
class _ChannelSearchFailed extends StatelessWidget {
  final VoidCallback onRetry;

  const _ChannelSearchFailed({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Padding(
      key: const Key('search-channels-failed'),
      padding: const EdgeInsets.symmetric(
        horizontal: Grid.gutter,
        vertical: Grid.xs,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            liveRegion: true,
            child: Text(
              "Open channel search couldn't finish.",
              textAlign: TextAlign.center,
              style: context.textTheme.bodyMedium?.copyWith(
                color: context.colors.onSurfaceVariant,
              ),
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('Retry channels')),
        ],
      ),
    );
  }
}

class _RecentSearches extends StatelessWidget {
  final List<String> searches;
  final ValueChanged<String> onSelected;
  final VoidCallback onClear;

  final bool phoneTab;
  const _RecentSearches({
    required this.phoneTab,
    required this.searches,
    required this.onSelected,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('recent-searches-list'),
      padding: EdgeInsets.only(
        bottom:
            Grid.xl +
            MediaQuery.paddingOf(context).bottom +
            MediaQuery.viewInsetsOf(context).bottom,
      ),
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
            Grid.gutter,
            phoneTab ? 0 : Grid.xs,
            Grid.xxs,
            Grid.half,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Recent searches',
                  key: const Key('recent-searches-heading'),
                  style: activityContextTextStyle.copyWith(
                    color: context.colors.onSurfaceVariant,
                  ),
                ),
              ),
              TextButton(
                key: const Key('clear-recent-searches'),
                onPressed: onClear,
                child: Text(
                  'Clear',
                  style: activityContextTextStyle.copyWith(
                    color: context.colors.primary,
                  ),
                ),
              ),
            ],
          ),
        ),
        for (var index = 0; index < searches.length; index++)
          segmentedRow(
            context,
            index,
            searches.length,
            InkWell(
              key: ValueKey('recent-search-$index'),
              onTap: () => onSelected(searches[index]),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: Grid.xl),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Grid.gutter,
                    vertical: Grid.twelve,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        BuzzIcons.clock,
                        size: 18,
                        color: context.colors.onSurfaceVariant,
                      ),
                      const SizedBox(width: Grid.twelve),
                      Expanded(
                        child: Text(
                          searches[index],
                          style: contentListTitleTextStyle.copyWith(
                            color: context.colors.onSurface,
                          ),
                        ),
                      ),
                      Icon(
                        BuzzIcons.chevronRight,
                        size: 16,
                        color: context.colors.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ChannelsSection extends ConsumerWidget {
  final List<Channel> channels;
  final VoidCallback onResultSelected;
  const _ChannelsSection({
    required this.channels,
    required this.onResultSelected,
  });
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SliverList.builder(
      itemCount: channels.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) return const _SectionLabel(label: 'Channels');
        final channel = channels[index - 1];
        return segmentedRow(
          context,
          index - 1,
          channels.length,
          ListTile(
            key: ValueKey('search-channel-row-${channel.id}'),
            contentPadding: const EdgeInsets.symmetric(horizontal: Grid.gutter),
            leading: Icon(
              channelIcon(channel),
              key: ValueKey('search-channel-leading-${channel.id}'),
              size: 20,
            ),
            title: Text(
              channel.name,
              key: ValueKey('search-channel-title-${channel.id}'),
              style: contentListTitleTextStyle,
            ),
            subtitle: channel.isMember
                ? Text(
                    '${channel.memberCount} member${channel.memberCount == 1 ? '' : 's'}',
                    style: contentListBodyTextStyle.copyWith(
                      color: context.colors.onSurfaceVariant,
                    ),
                  )
                : null,
            trailing: !channel.isMember && !channel.isDm
                ? Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Grid.half + 2,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: context.colors.primary.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(Radii.sm),
                    ),
                    child: Text(
                      'Open',
                      style: context.textTheme.labelSmall?.copyWith(
                        color: context.colors.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  )
                : null,
            onTap: () {
              onResultSelected();
              _openSearchChannel(context, channel);
            },
          ),
        );
      },
    );
  }
}

class _PeopleSection extends ConsumerWidget {
  final List<DirectoryUser> users;
  final VoidCallback onResultSelected;

  const _PeopleSection({required this.users, required this.onResultSelected});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The shown results are the comparison context.
    final names = watchIdentityNames(
      ref,
      [for (final user in users) user.pubkey],
      agentPubkeys: {
        for (final user in users)
          if (user.isAgent) user.pubkey,
      },
      fallbackNames: {for (final user in users) user.pubkey: user.label},
    );
    return SliverList.builder(
      itemCount: users.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) return const _SectionLabel(label: 'People');
        final user = users[index - 1];
        return segmentedRow(
          context,
          index - 1,
          users.length,
          ListTile(
            key: ValueKey('search-person-row-${user.pubkey}'),
            contentPadding: const EdgeInsets.symmetric(horizontal: Grid.gutter),
            leading: AvatarImage(
              key: ValueKey('search-person-leading-${user.pubkey}'),
              imageUrl: user.avatarUrl,
              radius: 20,
              fallback: Text(user.initial),
              isAgent: user.isAgent,
            ),
            title: Text(
              names.labelFor(user.pubkey),
              key: ValueKey('search-person-title-${user.pubkey}'),
              style: contentListTitleTextStyle,
            ),
            subtitle: Text(
              user.secondaryLabel,
              style: contentListBodyTextStyle.copyWith(
                color: context.colors.onSurfaceVariant,
              ),
            ),
            onTap: () async {
              onResultSelected();
              final channel = await ref
                  .read(channelActionsProvider)
                  .openDm(pubkeys: [user.pubkey], waitForChannelList: false);
              if (!context.mounted) return;
              await openConversation(
                context,
                ConversationTarget(
                  channel: channel,
                  placement: ChannelRoutePlacement.ordinary,
                ),
              );
            },
          ),
        );
      },
    );
  }
}

class _MessagesSection extends HookConsumerWidget {
  final List<SearchHit> hits;
  final String? currentPubkey;
  final VoidCallback onResultSelected;

  const _MessagesSection({
    required this.hits,
    required this.currentPubkey,
    required this.onResultSelected,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profiles = ref.watch(userCacheProvider);
    final channels = ref.watch(channelsProvider).asData?.value ?? [];

    // Preload author profiles.
    final preloadPubkeys = {
      for (final hit in hits) hit.pubkey.toLowerCase(),
      for (final hit in hits) ...mentionedPubkeysFromTags(hit.tags),
    }.toList()..sort();
    final preloadPubkeysKey = preloadPubkeys.join('\u0000');
    useEffect(() {
      ref.read(userCacheProvider.notifier).preload(preloadPubkeys);
      return null;
    }, [preloadPubkeysKey]);

    return SliverList.builder(
      itemCount: hits.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) return const _SectionLabel(label: 'Messages');
        final hit = hits[index - 1];
        return segmentedRow(
          context,
          index - 1,
          hits.length,
          _MessageTile(
            hit: hit,
            authorProfile: profiles[hit.pubkey.toLowerCase()],
            userCache: profiles,
            channel: channels.where((c) => c.id == hit.channelId).firstOrNull,
            currentPubkey: currentPubkey,
            onResultSelected: onResultSelected,
          ),
        );
      },
    );
  }
}

extension on _SearchFilter {
  String get label => switch (this) {
    _SearchFilter.all => 'All',
    _SearchFilter.messages => 'Messages',
    _SearchFilter.channels => 'Channels',
    _SearchFilter.people => 'People',
  };
}

/// Let the destination resolve placement once, including on a fresh launch.
Future<void> _openSearchChannel(
  BuildContext context,
  Channel channel, {
  String? messageId,
  String? threadRootId,
}) async {
  try {
    if (!context.mounted) return;
    await openConversation(
      context,
      ConversationTarget(
        channel: channel,
        messageId: messageId,
        threadRootId: threadRootId,
        // A channel result's unread anchor reads at once, as on main.
        awaitsWindow: messageId != null,
      ),
    );
  } catch (_) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showFeedbackSnackBar(
      const SnackBar(content: Text('Couldn’t open conversation')),
      kind: ToastKind.error,
    );
  }
}
