import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/widgets/header_menu_button.dart';
import 'package:buzz/shared/theme/expressive.dart';
import 'package:buzz/shared/widgets/reduce_motion.dart';

import 'dart:async';
import 'dart:ui' show DisplayFeatureType;
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;

import '../../shared/widgets/inbox_read_swipe.dart';
import '../../shared/me/me_sync.dart';
import '../channels/bestie_transcription_control.dart';
import '../../shared/widgets/native_route_controls.dart';

import 'package:duo_kit/duo_kit.dart';

import '../../shared/widgets/adaptive_conversation_pane.dart';
import '../../shared/widgets/feedback_snackbar.dart';
import '../../shared/widgets/buzz_navigation_metrics.dart';
import '../../shared/widgets/duo_workspace_scaffold.dart';
import '../../shared/widgets/duo_toolbar.dart';
import '../../shared/widgets/ios_navigation_metrics.dart';
import '../../shared/widgets/android_expanding_menu_button.dart';

import 'package:flutter/material.dart';

import '../../shared/widgets/pinned_activity_controls.dart';
import '../../shared/widgets/inbox_page_offset.dart';
import '../../shared/widgets/unread_exit.dart';
import '../../shared/widgets/top_level_page_header.dart';
import '../../shared/widgets/filter_chip_bar.dart';

import '../../shared/widgets/navigation_icon_button.dart';
import '../../shared/widgets/sheet_action_section.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/hosted/organization_environment.dart';
import '../../shared/theme/theme.dart';
import '../../shared/theme/buzz_icons.dart';
import '../../shared/community/community_membership_provider.dart';
import '../../shared/community/community_provider.dart';
import '../../shared/shortcuts/keyboard_shortcuts.dart';
import '../../shared/community/community_icon_provider.dart';
import '../../shared/community/community_avatar.dart';
import '../../shared/extensions/extension_destination_button.dart';
import '../../shared/extensions/extension_destination_strip.dart';
import '../../shared/extensions/extension_destination_tile.dart';
import '../../shared/extensions/extension_registry.dart';
import '../../shared/extensions/extension_visibility.dart';
import '../../shared/widgets/ios_message_create_button.dart';
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/bottom_up_page_route.dart';
import '../../shared/widgets/mobile_tab_footer_backdrop.dart';
import '../../shared/widgets/navigation_button_group.dart';
import '../../shared/widgets/avatar_image.dart';
import '../../shared/relay/relay.dart'
    show
        myPubkeyProvider,
        mediaGetAuthServiceProvider,
        mediaHttpClientProvider,
        mediaDiskCacheProvider,
        smallMediaImageProviders;
import '../profile/profile_provider.dart';
import '../activity/activity_page.dart';
import '../activity/inbox_item.dart' show InboxFilter;
import '../channels/channels_page.dart';
import '../../shared/widgets/composer_geometry.dart';
import '../../shared/profile/user_cache_provider.dart';

import 'package:buzz/shared/channels/open_channel_routes.dart';

import '../search/search_page.dart';
import 'catch_up_feed.dart';
import 'rolling_count.dart';
import 'catch_up_page.dart';
import 'home_screen_shortcut_host.dart';
import 'messages_navigation_bar.dart';
import '../../shared/widgets/covered_route_keyboard_insets.dart';

part 'home_page/activity_segments.dart';
part 'home_page/disturbance.dart';
part 'home_page/bar_leaves.dart';
part 'home_page/android_fold_rail.dart';
part 'home_page/controls.dart';
part 'home_page/profile_button.dart';
part 'home_page/community_shortcuts.dart';
part 'home_page/tab_memory.dart';
part 'home_page/held_messages_layout.dart';
part 'home_page/extension_room.dart';

class HomePage extends StatelessWidget {
  const HomePage({
    required this.settingsPageBuilder,
    this.presenceSettingsPageBuilder,
    required this.onAgents,
    required this.openBestieConversation,
    this.agentsTabBuilder,
    this.communityInvitePageBuilder,
    this.mePageBuilder,
    this.backgroundHost,
    super.key,
  });

  final WidgetBuilder settingsPageBuilder;
  final WidgetBuilder? presenceSettingsPageBuilder;
  final ValueChanged<BuildContext> onAgents;

  /// Builds the Agents tab with the shared header's [leading] and [actions],
  /// scrolling to its top when [reselected] fires, while [shown] says whether
  /// it shows. Without it, the Agents tab opens the full-page Agents screen.
  final Widget Function(
    BuildContext context, {
    required Widget leading,
    required List<Widget> actions,
    required ValueListenable<int> reselected,
    required bool shown,
  })?
  agentsTabBuilder;

  /// Opens the direct conversation with the Bestie, for the app shortcut.
  final Future<void> Function(BuildContext, WidgetRef, String pubkey)
  openBestieConversation;

  /// Builds a sliver inventory and publishes its two creation actions.
  final Widget Function(
    BuildContext,
    ValueNotifier<VoidCallback?>,
    ValueNotifier<VoidCallback?>,
  )?
  mePageBuilder;

  /// An invisible widget that serves background work while Home is up.
  final Widget? backgroundHost;
  final WidgetBuilder? communityInvitePageBuilder;

  @override
  Widget build(BuildContext context) =>
      _StableDisplayFeatures.wrap(HookConsumer(builder: _buildHome));

  Widget _buildHome(BuildContext context, WidgetRef ref, Widget? _) {
    watchRelayActivity(ref);
    useHomeFeedSnapshotCheckpoint(ref);
    final communityId = ref.watch(
      activeCommunityProvider.select((value) => value.value?.id),
    );
    final retiring = _useCommunityHandoff(ref);
    final paneKeys = [communityId, retiring.value];
    final conversations = _useConversationPane(paneKeys);
    // Activity keeps its own conversation while another tab is shown.
    final activityConversations = _useConversationPane(paneKeys);
    final searchConversations = _useConversationPane(paneKeys);
    final strip = FoldGeometry.of(context).strip;
    final wide = usesConversationPanes(context, strip: strip);
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final hasRail = ios && strip != null;
    // Android shares Duo's pane geometry but keeps the Pixel toolbar.
    final androidSplit = expressiveAndroid && wide && strip == null;
    final sidebarWidth = hasRail || androidSplit ? duoMessagesListWidth : null;
    final railWidth = androidSplit ? _androidFoldRailWidth(context) : 0.0;
    final androidRail = railWidth > 0;
    final window = _workspaceSize(MediaQuery.sizeOf(context), railWidth);
    final fullWidthHome =
        ios &&
        wide &&
        window.width > window.height &&
        !hasRail &&
        bookDivisionOf(context) != null;

    final tabletSplit =
        ios && wide && !hasRail && bookDivisionOf(context) == null;
    final splitInbox = (hasRail && wide) || tabletSplit;
    final sharedSplit = splitInbox || androidSplit;

    final communitySurfaceProgress = useState(0.0);
    final voiceScope = ref.watch(meSyncProvider);
    final prefs = ref.watch(savedPrefsProvider);
    const summaryKey = 'inbox.showSummary.v1';
    final showSummary = useState(prefs.getBool(summaryKey) ?? true);
    const lastActivityKey = 'inbox.lastWasActivity.v1';
    final inboxStart =
        !showSummary.value || (prefs.getBool(lastActivityKey) ?? false)
        ? MobileTab.activity
        : MobileTab.home;
    final selectedTab = useState(
      !ios && strip != null && !wide ? MobileTab.messages : inboxStart,
    );
    final activitySegment = useRef(inboxStart);
    final page = useAnimationController(
      initialValue: inboxStart == MobileTab.activity ? 1 : 0,
    );
    final prepared = useState(false);
    final revealMessagesOnOpen = useRef(false);
    revealMessagesOnOpen.value = (hasRail && !wide) || fullWidthHome;
    // A phone shows a chat opened from Home over it. One opened in Messages
    // stays behind Home, including after rotating the open Duo to portrait.
    // State, so reopening the selected chat from Home, which leaves the pane
    // unchanged, still rebuilds Home to show it.
    final openedOnHome = useState(false);
    // The latest [changeTab] and [openIn], for callbacks set up once.
    final changeTabLater = useRef<bool Function(MobileTab)>((_) => true);
    // The latest [trySelectTab], for menus inside a memoized page.
    final trySelectTabLater = useRef<void Function(MobileTab)>((_) {});
    final openInLater =
        useRef<bool Function(ConversationPaneController, String, bool)>(
          (_, _, _) => true,
        );
    useEffect(() {
      final panes = [conversations, activityConversations, searchConversations];
      for (final pane in panes) {
        pane.onOpen = (id, reopen) => openInLater.value(pane, id, reopen);
      }
      return () {
        for (final pane in panes) {
          pane.onOpen = null;
        }
      };
    }, [conversations, activityConversations, searchConversations]);
    // Folding a split workspace keeps the open chat reachable in Messages.
    final revealsMessages = revealMessagesOnOpen.value;
    useEffect(() {
      if (!revealsMessages || !openedOnHome.value) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted || !revealMessagesOnOpen.value) return;
        if (conversations.selectedId != null &&
            selectedTab.value == MobileTab.home) {
          changeTabLater.value(MobileTab.messages);
        }
        openedOnHome.value = false;
      });
      return null;
    }, [revealsMessages]);
    final homeSelected =
        selectedTab.value == MobileTab.home && (ios || strip == null || wide);
    final activitySelected =
        selectedTab.value == MobileTab.activity &&
        (ios || strip == null || wide);
    // A folded Android Duo has no Agents tab: it shows Messages, and keeps
    // the choice for when it unfolds.
    final agentsSelected =
        selectedTab.value == MobileTab.agents &&
        agentsTabBuilder != null &&
        (ios || strip == null || wide);
    final phoneNavigation = strip == null && !wide;
    final supportsInboxSlides = phoneNavigation || sharedSplit || hasRail;
    // iPad keeps the phone destinations in the list pane's own bar.
    final searchTab = ios || phoneNavigation || androidSplit;
    final showProfile =
        (ios && !hasRail) ||
        (androidSplit && !androidRail) ||
        (phoneNavigation && defaultTargetPlatform == TargetPlatform.android);
    final searchSelected =
        selectedTab.value == MobileTab.search &&
        (searchTab || searchConversations.selectedId != null);
    final overviewSelected =
        homeSelected || activitySelected || agentsSelected || searchSelected;
    // Activity and Agents keep their own conversations, so they take the
    // whole workspace, as they did as pages pushed over it. Home sits beside
    // Messages' conversation unless the layout expands it.
    bool expandsWorkspace(MobileTab tab) => switch (tab) {
      MobileTab.activity || MobileTab.agents || MobileTab.search => true,
      MobileTab.home => fullWidthHome || (hasRail && !wide),
      MobileTab.messages => false,
    };
    final emptySummary = splitInbox && homeSelected && !openedOnHome.value;
    final expandHome =
        searchSelected ||
        activitySelected ||
        agentsSelected ||
        // Keep the same detail active through the fold, including the frame
        // before Messages takes over. Hiding it cancels a recording.
        (homeSelected &&
            !(openedOnHome.value && conversations.selectedId != null) &&
            (expandsWorkspace(MobileTab.home) ||
                (!wide && conversations.selectedId != null)));
    // A chat open beside the rail owns it, in Activity as in Messages.
    final showWorkspaceNavigation =
        wide ||
        (searchSelected
            ? searchConversations.selectedId == null
            : activitySelected
            ? activityConversations.selectedId == null
            : expandHome || conversations.selectedId == null);
    final tabBarReserve = phoneNavigation
        ? floatingRowHeight +
              (expressiveToolbar ? Grid.xs : mobileTabBarBottomGap)
        : 0.0;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    final barBottom = mobileTabBarBottom(context);
    final barTop = barBottom + floatingRowHeight;
    // A chat under the bar treats it as a taller home indicator: its composer
    // rests above it and the keyboard slides over it. One fixed value, so
    // nothing in the chat relays out while the keyboard moves.
    final conversationClearance =
        barTop + (expressiveToolbar ? Grid.twelve : Grid.sm);
    final homeCommunityAvatar = useMemoized(GlobalKey.new);
    final messagesLayout = useRef<(double, double, EdgeInsets)?>(null);
    // Read by the memoized Messages page, which a tab switch doesn't rebuild.
    final homeShown = useRef(homeSelected)..value = homeSelected;
    final communitySwitcher = useValueNotifier<VoidCallback?>(null);
    final hasUnreadInbox = ref.watch(attentionDotProvider);
    // Only those the user hasn't hidden in Settings.
    final extensionDestinations = ref.watch(shownExtensionDestinationsProvider);

    final newChat = useValueNotifier<VoidCallback?>(null);
    final newWorkspace = useValueNotifier<VoidCallback?>(null);
    final newChannel = useValueNotifier<VoidCallback?>(null);
    final newDm = useValueNotifier<VoidCallback?>(null);
    final conversationStepper = useMemoized(ConversationStepperSlot.new, [
      communityId,
    ]);
    useListenable(newChat);
    useListenable(newWorkspace);
    useListenable(newChannel);
    useListenable(newDm);
    final reducedMotion = reduceMotionOf(context);
    // The latest gate, for callbacks a memoized page keeps.
    final gate = useRef<bool Function(_Intent)>((_) => true);
    bool mayDisturb(_Intent intent) => gate.value(intent);
    bool mayCover() => mayDisturb(const _Cover());
    // [action], once the gate allows covering the workspace with it.
    VoidCallback? covering(VoidCallback? action) => action == null
        ? null
        : () {
            if (mayCover()) action();
          };
    void cover(VoidCallback action) => covering(action)!();
    void openSearch() =>
        cover(() => _pushSearch(context, sidebarWidth, reducedMotion));
    void openSettings() =>
        cover(() => Navigator.of(context).push(_settingsRoute(reducedMotion)));
    final community = ref.watch(activeCommunityProvider).unwrapPrevious().value;
    final communityName = community?.name.trim() ?? '';
    final communityIcon = community == null
        ? null
        : ref.watch(communityIconPresentationProvider(community.relayUrl));
    final role = ref.watch(currentCommunityRoleProvider).unwrapPrevious();
    final canInvite = role.hasError || canManageCommunityInvites(role.value);
    void openPage(WidgetBuilder builder) => cover(
      () =>
          Navigator.of(context).push(MaterialPageRoute<void>(builder: builder)),
    );
    void openAgentsPage() => cover(() => onAgents(context));
    void openInbox() =>
        cover(() => _pushInbox(context, sidebarWidth, reducedMotion));
    final currentTab = searchSelected
        ? MobileTab.search
        : agentsSelected
        ? MobileTab.agents
        : activitySelected
        ? MobileTab.activity
        : homeSelected
        ? MobileTab.home
        : MobileTab.messages;
    final (:visited, :reselections) = _useTabMemory(currentTab);
    // Messages' conversation on screen, beside the list or over it.
    final messagesChatShown =
        conversations.selectedId != null && !expandHome && !emptySummary;
    final chatShown = messagesChatShown && !wide;
    final activityChatOpen =
        activitySelected && activityConversations.selectedId != null;
    final activityChatShown = activityChatOpen && !wide;
    final activePane = searchSelected
        ? searchConversations
        : activitySelected
        ? activityConversations
        : conversations;
    // Whether choosing [tab] hides Messages' conversation: Activity and Agents
    // take the whole workspace, and Home covers a chat opened in Messages
    // unless it sits beside it.
    bool hidesMessagesChat(MobileTab tab) => switch (tab) {
      MobileTab.messages => false,
      MobileTab.activity || MobileTab.agents || MobileTab.search => true,
      MobileTab.home =>
        expandsWorkspace(MobileTab.home) ||
            ((!wide || splitInbox) && !openedOnHome.value),
    };
    gate.value = (intent) => _mayDisturb(
      context,
      intent,
      messages: conversations,
      activity: activityConversations,
      search: searchConversations,
      currentTab: currentTab,
      hidesMessagesChat: (tab) => messagesChatShown && hidesMessagesChat(tab),
    );

    void settle(MobileTab tab) => _settleInbox(
      page,
      tab,
      animate:
          !reducedMotion &&
          supportsInboxSlides &&
          (homeSelected || activitySelected),
    );

    final beforeSearch = useRef(MobileTab.messages);
    final backFromSearch =
        androidSplit &&
        searchSelected &&
        searchConversations.selectedId == null;
    // The only writer of the selected tab.
    bool changeTab(MobileTab tab) {
      if (!showSummary.value &&
          tab == MobileTab.home &&
          (ios || strip == null || wide)) {
        tab = MobileTab.activity;
      }
      if (tab == currentTab) return true;
      // Without a tab of its own, Agents opens as a page over this one.
      if (tab == MobileTab.agents && (hasRail || agentsTabBuilder == null)) {
        openAgentsPage();
        return true;
      }
      if (!mayDisturb(_LeaveFor(tab))) return false;
      if (searchSelected && searchConversations.selectedId != null) {
        if (wide) {
          // The shared guard above has checked the expanded conversation.
          searchConversations.clear();
        } else if (!searchConversations.popCompactConversation()) {
          return false;
        }
      }
      if (tab == MobileTab.home || tab == MobileTab.activity) {
        if (activitySegment.value != tab) {
          activitySegment.value = tab;
          unawaited(prefs.setBool(lastActivityKey, tab == MobileTab.activity));
        }
        settle(tab);
      }
      if (splitInbox && homeSelected && openedOnHome.value) {
        // This selection belongs to the Summary visit. Leave the route mounted
        // for Messages, including any work staged in its composer.
        openedOnHome.value = false;
      }
      if (tab == MobileTab.search) beforeSearch.value = currentTab;
      selectedTab.value = tab;
      return true;
    }

    changeTabLater.value = changeTab;
    // Every open in a pane. Messages' chat shows only on Messages when the
    // current tab hides it, so the open switches there first.
    openInLater.value = (pane, id, reopen) {
      if (retiring.value) return false;
      final reveal =
          pane == conversations &&
          (revealMessagesOnOpen.value ||
              currentTab == MobileTab.activity ||
              currentTab == MobileTab.agents ||
              searchSelected);
      // Ignore late results after leaving Activity or Search.
      if ((pane == activityConversations && !activitySelected) ||
          (pane == searchConversations && !searchSelected)) {
        return false;
      }
      if (!mayDisturb(_Show(pane, id, replace: reopen))) return false;
      if (reveal && !changeTab(MobileTab.messages)) return false;
      if (pane == conversations) {
        openedOnHome.value = selectedTab.value == MobileTab.home;
      }
      return true;
    };
    bool switchByGesture(MobileTab tab) {
      final previous = selectedTab.value;
      if (!changeTab(tab)) return false;
      if (selectedTab.value != previous) {
        unawaited(HapticFeedback.selectionClick());
      }
      return true;
    }

    final trySelectTab = _tabSelectionHandler(
      currentTab: currentTab,
      chatShown: chatShown,
      activityChatShown: activityChatShown,
      searchSelected: searchSelected,
      wide: wide,
      openedOnHome: openedOnHome,
      conversations: conversations,
      activityConversations: activityConversations,
      searchConversations: searchConversations,
      reselections: reselections,
      mayDisturb: mayDisturb,
      switchByGesture: switchByGesture,
    );
    trySelectTabLater.value = trySelectTab;
    // A folded Android Duo has no tab bar: Home and Activity push over
    // Messages, and Agents opens as its own page.
    final tabless = !ios && strip != null && !wide;
    // Profile and extension buttons precede a conversation's rail controls.
    final railDestinations = extensionDestinations
        .take(hasRail ? _railExtensionRoom(context, window, strip) : 0)
        .toList();
    final railSlots = hasRail && wide
        ? _railControls + railDestinations.length
        : 0;
    final inviteAction = canInvite && communityInvitePageBuilder != null
        ? (
            label: 'Invite',
            symbol: 'person.badge.plus',
            onPressed: () => openPage(communityInvitePageBuilder!),
          )
        : null;
    List<({String label, String symbol, VoidCallback onPressed})>
    communityActions(VoidCallback openSwitcher) => [
      // The internal Android picker lists saved organization identities only.
      if (expressiveAndroid || !OrganizationEnvironment.enabled)
        (
          label: 'Switch community',
          symbol: 'arrow.left.arrow.right',
          onPressed: () {
            if (mayDisturb(const _SwitchCommunity())) openSwitcher();
          },
        ),
      if (!expressiveAndroid && inviteAction != null) inviteAction,
      (
        label: 'Agents',
        symbol: 'agent',
        onPressed: () => searchTab || tabless || agentsTabBuilder == null
            ? openAgentsPage()
            : trySelectTabLater.value(MobileTab.agents),
      ),
      if (expressiveAndroid && inviteAction != null) inviteAction,
      ..._extensionMenuActions(
        extensionDestinations,
        (it) => cover(() => unawaited(openExtensionDestination(context, it))),
      ),
      if (!showProfile && !androidRail)
        (label: 'Settings', symbol: 'gearshape', onPressed: openSettings),
    ];
    final creationActions = _creationActions(
      newChat: covering(newChat.value),
      newChannel: covering(newChannel.value),
      newDm: covering(newDm.value),
      newWorkspace: covering(newWorkspace.value),
    );
    Widget communityMenuButton([VoidCallback? openSwitcher, Color? fill]) =>
        _communityMenuButton(
          context,
          actions: communityActions(
            openSwitcher ?? () => communitySwitcher.value?.call(),
          ),
          communityIcon: communityIcon,
          communityName: communityName,
          relayUrl: community?.relayUrl,
          mayCover: mayCover,
          fill: fill,
        );
    final activityType = useValueNotifier(InboxFilter.all, [communityId]);
    final activitySort = useValueNotifier(ActivitySort.unreadFirst, [
      communityId,
    ]);
    final activitySender = useValueNotifier('Anyone', [communityId]);
    final (
      :profileButton,
      :inboxOptions,
      :searchButton,
      :newMessageButton,
      :activityButton,
      :segmentControl,
      :openActivityFilters,
    ) = _headerControls(
      context: context,
      hasRail: hasRail,
      openSettings: openSettings,
      cover: cover,
      activityType: activityType,
      activitySender: activitySender,
      activitySort: activitySort,
      showSummary: showSummary,
      openSearch: openSearch,
      creationActions: creationActions,
      mayCover: mayCover,
      openInbox: openInbox,
      hasUnreadInbox: hasUnreadInbox,
      page: page,
      selectedTab: selectedTab,
      changeTab: (tab) => changeTabLater.value(tab),
      trySelectTab: (tab) => trySelectTabLater.value(tab),
      saveSummary: (v) => unawaited(prefs.setBool(summaryKey, v)),
    );
    Widget catchUp(BuildContext _, {bool visible = true}) => CatchUpPage(
      key: ValueKey(communityId),
      visible: visible,
      showAllActivity: () {
        activityType.value = InboxFilter.all;
        activitySender.value = 'Anyone';
        activitySort.value = ActivitySort.unreadFirst;
        trySelectTabLater.value(MobileTab.activity);
      },
      tabletHeader: tabletSplit,
      segmentControl: tabless ? null : segmentControl(divider: !tabletSplit),
      fullWidth: fullWidthHome,
      tabBarTopInset: androidRail
          ? safeBottom
          : strip == null || (wide && !hasRail)
          ? mobileTabBarTop(context)
          : null,
      // Every other layout has New in its tab bar or rail.
      creationActions: tabless ? creationActions : const [],
      headerActions: [
        if (!tabless) inboxOptions(visible, expandHome ? null : conversations),
        if (showProfile) ...[const SizedBox(width: Grid.xxs), profileButton()],
        if (!searchTab) searchButton(),
      ],
      mayOpenMenu: mayCover,
      tabReselection: reselections[MobileTab.home],
      communityName: communityName,
      communityIcon: communityIcon,
      communityRelay: community?.relayUrl,
      communityAvatarKey: !ios && strip != null && !wide
          ? null
          : homeCommunityAvatar,
      // A folded Android Duo pushes Home over Messages, whose header owns it.
      communityActions: tabless
          ? const []
          : communityActions(() => communitySwitcher.value?.call()),
    );
    Widget buildMessages() {
      final solo = mePageBuilder?.call(context, newChat, newWorkspace);
      return ChannelsPage(
        tabReselection: reselections[MobileTab.messages],
        unreadsPageBuilder: ChannelUnreadsPage.new,
        onSearch: openSearch,
        settingsPageBuilder: settingsPageBuilder,
        communitySwitcherAction: communitySwitcher,
        // Land on Home's avatar only while Home is showing. Otherwise the
        // Messages header's own community menu is measured.
        communityAvatarDestination: () =>
            homeShown.value ? homeCommunityAvatar : null,
        // Keep community and list options together in the pane header.
        messagesLeadingBuilder: tabless
            ? null
            : (openSwitcher, avatarKey) =>
                  SizedBox(key: avatarKey, child: communityMenuButton()),
        messagesActionsBuilder: (openSwitcher, avatarKey) {
          if (hasRail) return const [];
          if (!tabless) {
            return [
              if (showProfile) profileButton(),
              if (!searchTab) searchButton(),
            ];
          }
          // Activity is a tab and New sits beside the tabs elsewhere, so the
          // tabless folded Android Duo keeps those controls in this header.
          return [
            searchButton(),
            const SizedBox(width: Grid.xs),
            activityButton(),
            // Home isn't a tab here, and the list's Home row is missing while
            // the list fails to load, so keep Settings and community
            // switching in the header.
            const SizedBox(width: Grid.xs),
            SizedBox(key: avatarKey, child: communityMenuButton(openSwitcher)),
          ];
        },
        soloSliver: !ios && strip != null && !wide
            ? SliverMainAxisGroup(
                slivers: [
                  SliverToBoxAdapter(
                    child: ListTile(
                      leading: const Icon(BuzzIcons.house300),
                      title: const Text('Home'),
                      onTap: () => openPage(catchUp),
                    ),
                  ),
                  // With no tab bar, extension destinations join Home here.
                  for (final destination in extensionDestinations)
                    SliverToBoxAdapter(
                      child: ExtensionDestinationTile(
                        destination: destination,
                        canOpen: mayCover,
                      ),
                    ),
                  ?solo,
                ],
              )
            : solo,
        newChannelAction: newChannel,
        newDmAction: newDm,
        conversationStepper: conversationStepper,
        communityInvitePageBuilder: communityInvitePageBuilder,
        onSettingsTransitionProgress: (progress) {
          communitySurfaceProgress.value = progress;
        },
      );
    }

    final messages = useMemoized(buildMessages, [
      this,
      community,
      communityIcon,
      canInvite,
      wide,
      strip,
      hasRail,
      androidRail,
      hasUnreadInbox,
      extensionDestinations,
      reducedMotion,
      Theme.of(context),
      newChat.value,
      newWorkspace.value,
      newDm.value,
      newChannel.value,
    ]);
    // The feed is rebuilt only for what it shows, not whenever Home is, so a
    // conversation opening in another tab leaves it alone while hidden.
    final feedVisible = homeSelected && showWorkspaceNavigation;
    final homeFeed = useMemoized(() => catchUp(context, visible: feedVisible), [
      this,
      communityId,
      feedVisible,
      if (!hasRail) activitySegment.value,
      fullWidthHome,
      community,
      communityIcon,
      canInvite,
      wide,
      strip,
      hasRail,
      androidRail,
      tabless,
      hasUnreadInbox,
      extensionDestinations,
      reducedMotion,
      Theme.of(context),
      mobileTabBarTop(context),
      sidebarWidth,
      newChat.value,
      newWorkspace.value,
      newDm.value,
      newChannel.value,
    ]);
    MediaQueryData overviewTabMedia(MediaQueryData media) =>
        _bottomRoom(media, phoneNavigation ? barTop : media.viewPadding.bottom);

    // The tab bar beside a tablet's list, which the list's content clears.
    final footer = wide && !hasRail && !androidRail
        ? floatingRowHeight +
              (expressiveToolbar ? Grid.xs : mobileTabBarBottomGap)
        : 0.0;
    MediaQueryData overviewListMedia(MediaQueryData screen) =>
        _withListFooter(overviewTabMedia(screen), footer);

    // Messages gives the hidden Inbox only its list width. Keep the
    // Activity workspace split so its detail never slides in from x=0.
    final activityWidth = sharedSplit ? window.width : null;
    final pagingEnabled =
        showSummary.value &&
        supportsInboxSlides &&
        showWorkspaceNavigation &&
        (homeSelected || activitySelected) &&
        !chatShown &&
        !activityChatShown;
    final slide = _useInboxSlide(
      page,
      prepared,
      currentTab,
      pagingEnabled,
      switchByGesture,
      settle,
    );
    final destinations = IndexedStack(
      index: searchSelected
          ? 3
          : agentsSelected
          ? 2
          : activitySelected || homeSelected
          ? 1
          : 0,
      children: [
        // Messages pauses while Activity or Agents takes the workspace, as it
        // did under their pages.
        TickerMode(
          enabled: !activitySelected && !agentsSelected && !searchSelected,
          child: PauseWhenCovered(
            enabled: true,
            // Hidden, it also holds the keyboard insets it last had.
            child: CoveredRouteKeyboardInsets(
              isCovered: activitySelected || agentsSelected || searchSelected,
              child: _HeldMessagesLayout(
                layout: messagesLayout,
                hold: expandHome,
                active: !overviewSelected,
                child: messages,
              ),
            ),
          ),
        ),
        _InboxPager(
          visible: homeSelected || activitySelected,
          activitySelected: activitySelected,
          progress: page,
          split: sharedSplit,
          children: [
            if (!ios && strip != null && !wide)
              const SizedBox.shrink()
            else
              // A cover pauses each tab only while it shows, so the hidden one's
              // consumers don't rebuild on every conversation open and close.
              PauseWhenCovered(
                enabled: homeSelected,
                // Home has no text field, so it ignores the keyboard instead of
                // rebuilding on every keyboard frame. Rotation still applies.
                child: MediaQueryOverride(
                  transform: (media) {
                    return media.copyWith(
                      viewInsets: EdgeInsets.zero,
                      padding: media.viewPadding,
                      viewPadding: media.viewPadding,
                    );
                  },
                  // Folding keeps the same wrapper, so the feed keeps its scroll.
                  child: OverflowBox(
                    minWidth: fullWidthHome ? window.width : null,
                    maxWidth: fullWidthHome ? window.width : null,
                    // Isolate Summary accessibility nodes when the hidden inbox resizes.
                    child: retiring.value
                        ? null
                        : slide(0, Semantics(container: true, child: homeFeed)),
                  ),
                ),
              ),
            // Activity keeps its own pane at every width, kept across resizes.
            if (!retiring.value &&
                (prepared.value || visited.contains(MobileTab.activity)))
              _HiddenTab(
                hidden: !activitySelected,
                child: OverflowBox(
                  alignment: Alignment.centerLeft,
                  minWidth: activityWidth,
                  maxWidth: activityWidth,
                  // Its chat and sheets get a Messages chat's room, the list the bar's.
                  child: MediaQueryOverride(
                    transform: (media) => _bottomRoom(
                      activityWidth == null
                          ? media
                          : media.copyWith(size: window),
                      phoneNavigation ? safeBottom : media.viewPadding.bottom,
                    ),
                    child: AdaptiveConversationDestination(
                      key: ObjectKey(
                        activityConversations,
                      ), // fresh per community
                      controller: activityConversations,
                      preferredListWidth: sidebarWidth,
                      // Its chat's rail controls sit below the workspace's.
                      listToolbarSlots: railSlots,
                      detailBottomClearance: phoneNavigation
                          ? conversationClearance
                          : 0,
                      child: MediaQueryOverride(
                        transform: overviewListMedia,
                        child: slide(
                          1,
                          ActivityPage(
                            visible: activitySelected,
                            attentionGroups: attentionGroupsProvider,
                            manualChannels: manualInboxChannelsProvider,
                            showClose: false,
                            stickyDates: tabletSplit,
                            segmentControl: segmentControl(
                              divider: !tabletSplit,
                            ),
                            showSegments: showSummary.value,
                            typeFilter: activityType,
                            senderFilter: activitySender,
                            sortOrder: activitySort,
                            leading: communityMenuButton(
                              null,
                              expressiveAndroid &&
                                      context.theme.brightness ==
                                          Brightness.light
                                  ? context.colors.surface
                                  : null,
                            ),
                            actions: [
                              inboxOptions(
                                activitySelected,
                                activityConversations,
                              ),
                              if (showProfile) ...[
                                const SizedBox(width: Grid.xxs),
                                profileButton(),
                              ],
                              if (!searchTab) searchButton(),
                            ],
                            tabReselection: reselections[MobileTab.activity],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              )
            else
              const SizedBox.shrink(),
          ],
        ),
        if (agentsTabBuilder case final build?
            when visited.contains(MobileTab.agents))
          _HiddenTab(
            hidden: !agentsSelected,
            child: MediaQueryOverride(
              transform: overviewTabMedia,
              child: Builder(
                builder: (context) => build(
                  context,
                  leading: communityMenuButton(),
                  actions: [searchButton()],
                  reselected: reselections[MobileTab.agents]!,
                  shown: agentsSelected,
                ),
              ),
            ),
          )
        else
          const SizedBox.shrink(),
        if (!retiring.value && searchSelected)
          MediaQueryOverride(
            transform: overviewTabMedia,
            child: AdaptiveConversationDestination(
              controller: searchConversations,
              preferredListWidth: sidebarWidth,
              listToolbarSlots: railSlots,
              detailBottomClearance: phoneNavigation
                  ? conversationClearance
                  : 0,
              child: MediaQueryOverride(
                transform: overviewListMedia,
                child: SearchPage(
                  embedded: true,
                  tabReselection: reselections[MobileTab.search],
                ),
              ),
            ),
          )
        else
          const SizedBox.shrink(),
      ],
    );
    Widget navigationBar(Axis axis) => MessagesNavigationBar(
      axis: axis,
      stretch: axis == Axis.horizontal,
      fillComposerWidth: expressiveToolbar && phoneNavigation,
      selectedTab: currentTab,
      activityUnread: hasUnreadInbox,
      activityDestination: activitySegment.value,
      showSearch: searchTab || searchSelected,
      selectTab: trySelectTab,
    );
    Widget tabBarWithNew() => _bottomTabBar(
      tabletSplit: tabletSplit,
      compactAndroid: expressiveToolbar && phoneNavigation,
      navigationBar: navigationBar,
      extensionDestinations: extensionDestinations,
      mayCover: mayCover,
      newMessageButton: newMessageButton,
    );
    final workspace = DuoWorkspaceScaffold(
      navigationBuilder: (context, placement) => _homeRail(
        context,
        strip: strip,
        showWorkspaceNavigation: showWorkspaceNavigation,
        progress: communitySurfaceProgress.value,
        profileButton: profileButton,
        creationActions: creationActions,
        railDestinations: railDestinations,
        mayCover: mayCover,
        navigationBar: navigationBar,
      ),
      body: Scaffold(
        resizeToAvoidBottomInset: false,
        extendBody: true,
        bottomNavigationBar: phoneNavigation
            ? Padding(
                padding: EdgeInsets.only(bottom: barBottom),
                child: SizedBox(
                  height: floatingRowHeight,
                  // The bar stays with a chat and its threads, and steps aside
                  // for a sheet, viewer or other page opened over them.
                  child: ValueListenableBuilder(
                    valueListenable: activePane.detailCovered,
                    builder: (_, detailCovered, _) =>
                        detailCovered && activePane.selectedId != null && !wide
                        ? const SizedBox.shrink()
                        : _HiddenUnderKeyboard(
                            child: _NativeControlsGate(
                              builder: (_, nativeControlsVisible) =>
                                  (defaultTargetPlatform !=
                                          TargetPlatform.iOS ||
                                      nativeControlsVisible)
                                  ? tabBarWithNew()
                                  : const SizedBox.shrink(),
                            ),
                          ),
                  ),
                ),
              )
            : null,
        body: Stack(
          children: [
            if (defaultTargetPlatform == TargetPlatform.iOS)
              ConversationPaneScope(
                controller: conversations,
                child: HomeScreenShortcutHost(
                  leaveSearch: () =>
                      !searchSelected || changeTab(MobileTab.messages),
                  newChat: newChat,
                  newDm: newDm,
                  covering: covering,
                  onAgents: onAgents,
                  openBestieConversation: openBestieConversation,
                ),
              ),
            ?backgroundHost,
            // Scaffold takes the safe area off a body under its bar. The pane
            // gets it back, so a chat and its sheets lay out as they would
            // on the full screen.
            MediaQueryOverride(
              transform: (media) => !phoneNavigation
                  ? media
                  : media.copyWith(
                      viewPadding: media.viewPadding.copyWith(
                        bottom: safeBottom,
                      ),
                      padding: media.padding.copyWith(
                        bottom: math.max(
                          0,
                          safeBottom - media.viewInsets.bottom,
                        ),
                      ),
                    ),
              child: Opacity(
                key: const Key('home-community-surface-visibility'),
                // The switcher uses a transparent route for its avatar flight.
                // Keep Home laid out, but do not paint it through UIKit glass.
                opacity: communitySurfaceProgress.value == 0 ? 1 : 0,
                child: AdaptiveConversationPane(
                  controller: conversations,
                  pauseCoveredList: false,
                  detailBottomClearance: phoneNavigation
                      ? conversationClearance
                      : 0,
                  strip: strip,
                  preferredListWidth: sidebarWidth,
                  expandList: expandHome,
                  showPlaceholder: emptySummary,
                  listToolbarSlots: railSlots,
                  // One wrapper at every width keeps the list mounted, and
                  // its scroll position, when a resize crosses the breakpoint.
                  list: Builder(
                    builder: (paneContext) => _workspaceList(
                      paneContext,
                      constrainBar:
                          activitySelected || agentsSelected || searchSelected,
                      hideVoice:
                          (!overviewSelected && (strip == null || wide)) ||
                          !showWorkspaceNavigation,
                      voiceKey: voiceScope.config.nsec?.isNotEmpty == true
                          ? voiceScope.cacheKey
                          : null,
                      wide: wide,
                      hasRail: hasRail || androidRail,
                      phoneNavigation: phoneNavigation,
                      listOwnsFooter: activitySelected || searchSelected,
                      activityChatShown: activityChatShown,
                      sidebarWidth: sidebarWidth,
                      barTop: barTop,
                      tabBarReserve: tabBarReserve,
                      footer: footer,
                      destinations: destinations,
                      tabBarWithNew: tabBarWithNew,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    bool Function()? step({required bool forward, bool unreadOnly = false}) =>
        switch (conversationStepper.step) {
          null => null,
          final step => () {
            // Checked before stepping, so a refusal opens nothing; the key
            // is still handled, so it doesn't fall through.
            if (!mayDisturb(const _LeaveFor(MobileTab.messages))) return true;
            final before = conversations.selectionKey;
            if (!step(forward: forward, unreadOnly: unreadOnly)) return false;
            // A chat the gate refused isn't open, so there is nothing to show.
            if (conversations.selectionKey != before) {
              changeTab(MobileTab.messages);
            }
            return true;
          },
        };
    VoidCallback? stepCommunity(int by) =>
        _stepCommunity(ref, communityId, mayDisturb, by);

    final shortcuts = AppKeyboardShortcuts(
      // A phone keeps its keyboard's own keys, such as Option+Arrow for the
      // caret; the workspace shortcuts are for the side-by-side layout.
      enabled: wide,
      coverWithin: conversationPaneDetailCover,
      actionFor: (shortcut) => switch (shortcut) {
        // Reselecting the tab itself clears the detail. A keyboard shortcut
        // only asks the embedded field to take focus again.
        AppShortcut.search when androidSplit && searchSelected => handles(
          () => reselections[MobileTab.search]!.value++,
        ),
        AppShortcut.search => handles(
          hasRail ? () => trySelectTab(MobileTab.search) : openSearch,
        ),
        AppShortcut.newChat => handles(covering(newChat.value)),
        AppShortcut.activity => handles(
          tabless ? openInbox : () => trySelectTab(MobileTab.activity),
        ),
        AppShortcut.settings => handles(openSettings),
        AppShortcut.focusComposer => handles(shortcutComposerFocus()),
        AppShortcut.previousConversation => step(forward: false),
        AppShortcut.nextConversation => step(forward: true),
        AppShortcut.previousUnreadConversation => step(
          forward: false,
          unreadOnly: true,
        ),
        AppShortcut.nextUnreadConversation => step(
          forward: true,
          unreadOnly: true,
        ),
        AppShortcut.previousCommunity => handles(stepCommunity(-1)),
        AppShortcut.nextCommunity => handles(stepCommunity(1)),
        // Activity's chat shares Home's route, so its Back is handled here.
        AppShortcut.back when activityChatOpen => handles(
          activityConversations.maybePopConversation,
        ),
        AppShortcut.back
            when searchSelected && searchConversations.selectedId != null =>
          handles(searchConversations.maybePopConversation),
        AppShortcut.back when backFromSearch => handles(
          () => changeTab(beforeSearch.value),
        ),
        AppShortcut.help => handles(
          covering(() => showKeyboardShortcutsHelp(context)),
        ),
        AppShortcut.back => null,
      },
      onCommunity: (index) => _switchToCommunity(ref, mayDisturb, index),
      // Mod+[ leaves a screen opened over Home, unless it refuses to close.
      onBackWhenCovered: () {
        unawaited(Navigator.of(context).maybePop());
        return true;
      },
      child: _InboxTouchGuard(
        child: DuoWorkspaceSplit(
          pane: emptySummary ? null : activePane,
          androidSplit: androidSplit,
          tablet: tabletSplit,
          strip: hasRail && wide ? strip : null,
          child: workspace,
        ),
      ),
    );
    return defaultTargetPlatform == TargetPlatform.android
        ? MenuSnapshotBoundary(
            child: _AndroidFoldWorkspace(
              pane: activePane,
              railWidth: railWidth,
              chatOpen:
                  messagesChatShown ||
                  activityChatOpen ||
                  (searchSelected && searchConversations.selectedId != null),
              visible: communitySurfaceProgress.value == 0,
              profile: profileButton,
              tabs: navigationBar,
              newButton: newMessageButton,
              destinations: extensionDestinations,
              mayCover: mayCover,
              child: PopScope<Object?>(
                canPop: !backFromSearch,
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop && backFromSearch) changeTab(beforeSearch.value);
                },
                child: shortcuts,
              ),
            ),
          )
        : shortcuts;
  }
}
