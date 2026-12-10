import 'dart:async';
import 'dart:math' as math;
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
import '../../shared/widgets/navigation_icon_button.dart';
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
import '../../shared/widgets/ios_message_create_button.dart';
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/bottom_up_page_route.dart';
import '../../shared/widgets/mobile_tab_footer_backdrop.dart';
import '../activity/activity_page.dart';
import '../activity/inbox_unread_provider.dart';
import '../channels/channels_page.dart';
import '../search/search_page.dart';
import 'catch_up_page.dart';
import 'home_screen_shortcut_host.dart';
import 'messages_navigation_bar.dart';
import '../../shared/widgets/covered_route_keyboard_insets.dart';

part 'home_page/disturbance.dart';
part 'home_page/bar_leaves.dart';
part 'home_page/community_shortcuts.dart';
part 'home_page/tab_memory.dart';

class HomePage extends HookConsumerWidget {
  const HomePage({
    required this.settingsPageBuilder,
    required this.onAgents,
    required this.openBestieConversation,
    this.agentsTabBuilder,
    this.communityInvitePageBuilder,
    this.mePageBuilder,
    this.backgroundHost,
    this.communityAppearancePageBuilder,
    super.key,
  });

  final WidgetBuilder settingsPageBuilder;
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
  final WidgetBuilder? communityAppearancePageBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final communityId = ref.watch(
      activeCommunityProvider.select((value) => value.value?.id),
    );
    final conversations = useMemoized(ConversationPaneController.new, [
      communityId,
    ]);
    useEffect(() => conversations.dispose, [conversations]);
    useListenable(conversations);
    // Activity's own conversation, beside its list or over it. Like
    // Messages', it stays open while another tab is shown.
    final activityConversations = useMemoized(ConversationPaneController.new, [
      communityId,
    ]);
    useEffect(() => activityConversations.dispose, [activityConversations]);
    useListenable(activityConversations);
    final strip = FoldGeometry.of(context).strip;
    final wide = usesConversationPanes(context, strip: strip);
    final sidebarWidth =
        defaultTargetPlatform == TargetPlatform.iOS && strip != null
        ? duoMessagesListWidth
        : null;
    // A phone's tab bar spans the window. Side by side, it belongs to the
    // sidebar, so it never covers the conversation's composer.
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final hasRail = ios && strip != null;
    final window = MediaQuery.sizeOf(context);
    final fullWidthHome =
        ios &&
        wide &&
        window.width > window.height &&
        (strip != null || bookDivisionOf(context) != null);

    final communitySurfaceProgress = useState(0.0);
    final voiceScope = ref.watch(meSyncProvider);
    final selectedTab = useState(
      !ios && strip != null && !wide ? MobileTab.messages : MobileTab.home,
    );
    final revealMessagesOnOpen = useRef(false);
    revealMessagesOnOpen.value = hasRail || fullWidthHome;
    // A phone shows a chat opened from Home over it. One opened in Messages
    // stays behind Home, including after rotating the open Duo to portrait.
    // State, so reopening the selected chat from Home, which leaves the pane
    // unchanged, still rebuilds Home to show it.
    final openedOnHome = useState(false);
    // The latest [changeTab] and [openIn], for callbacks set up once.
    final changeTabLater = useRef<bool Function(MobileTab)>((_) => true);
    final openInLater =
        useRef<bool Function(ConversationPaneController, String, bool)>(
          (_, _, _) => true,
        );
    useEffect(() {
      conversations.onOpen = (id, reopen) =>
          openInLater.value(conversations, id, reopen);
      activityConversations.onOpen = (id, reopen) =>
          openInLater.value(activityConversations, id, reopen);
      return () => conversations.onOpen = activityConversations.onOpen = null;
    }, [conversations, activityConversations]);
    // Rotating the open Duo into the rail moves a chat opened over Home to
    // Messages, where landscape opens it, instead of hiding it behind Home.
    final revealsMessages = revealMessagesOnOpen.value;
    useEffect(() {
      if (!revealsMessages || !openedOnHome.value) return null;
      openedOnHome.value = false;
      if (conversations.selectedId == null) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) changeTabLater.value(MobileTab.messages);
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
    final overviewSelected = homeSelected || activitySelected || agentsSelected;
    // Activity and Agents keep their own conversations, so they take the
    // whole workspace, as they did as pages pushed over it. Home sits beside
    // Messages' conversation unless the layout expands it.
    bool expandsWorkspace(MobileTab tab) => switch (tab) {
      MobileTab.activity || MobileTab.agents => true,
      MobileTab.home => fullWidthHome || hasRail,
      MobileTab.messages => false,
    };
    final expandHome =
        activitySelected ||
        agentsSelected ||
        (homeSelected &&
            (expandsWorkspace(MobileTab.home) ||
                (!wide &&
                    conversations.selectedId != null &&
                    !openedOnHome.value)));
    // A chat open beside the rail owns it, in Activity as in Messages.
    final showWorkspaceNavigation =
        wide ||
        (activitySelected
            ? activityConversations.selectedId == null
            : expandHome || conversations.selectedId == null);
    // The phone tab bar stays up in chats and threads: the list is a tap away.
    final phoneNavigation = strip == null && !wide;
    final tabBarReserve = phoneNavigation
        ? mobileTabBarHeight + mobileTabBarBottomGap
        : 0.0;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    final barBottom = mobileTabBarBottom(context);
    final barTop = barBottom + mobileTabBarHeight;
    // A chat under the bar treats it as a taller home indicator: its composer
    // rests above it and the keyboard slides over it. One fixed value, so
    // nothing in the chat relays out while the keyboard moves.
    final conversationClearance = barTop + Grid.sm;
    final homeCommunityAvatar = useMemoized(GlobalKey.new);
    final messagesLayout = useRef<(double, double, EdgeInsets)?>(null);
    // Read by the memoized Messages page, which a tab switch doesn't rebuild.
    final homeShown = useRef(homeSelected)..value = homeSelected;
    final communitySwitcher = useValueNotifier<VoidCallback?>(null);
    final hasUnreadInbox = ref.watch(inboxHasUnreadProvider);
    final inboxLabel = hasUnreadInbox ? 'Activity, unread items' : 'Activity';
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
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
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
    void openSearch() => cover(
      () => Navigator.of(context).push(
        BottomUpPageRoute<void>(
          builder: (_) => CoveredRouteKeyboardInsets(
            child: AdaptiveConversationDestination(
              preferredListWidth: sidebarWidth,
              listToolbarSlots: 1,
              child: const SearchPage(),
            ),
          ),
          reducedMotion: reducedMotion,
        ),
      ),
    );
    void openSettings() => cover(
      () => Navigator.of(
        context,
      ).push(MaterialPageRoute<void>(builder: settingsPageBuilder)),
    );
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
    void openInbox() => cover(
      () => Navigator.of(context).push(
        BottomUpPageRoute<void>(
          builder: (_) => AdaptiveConversationDestination(
            preferredListWidth: sidebarWidth,
            listToolbarSlots: 1,
            child: const ActivityPage(),
          ),
          reducedMotion: reducedMotion,
        ),
      ),
    );
    final currentTab = agentsSelected
        ? MobileTab.agents
        : activitySelected
        ? MobileTab.activity
        : homeSelected
        ? MobileTab.home
        : MobileTab.messages;
    final (:visited, :reselections) = _useTabMemory(currentTab);
    // Messages' conversation on screen, beside the list or over it.
    final messagesChatShown = conversations.selectedId != null && !expandHome;
    final chatShown = messagesChatShown && !wide;
    final activityChatOpen =
        activitySelected && activityConversations.selectedId != null;
    final activityChatShown = activityChatOpen && !wide;
    // Whether choosing [tab] hides Messages' conversation: Activity and Agents
    // take the whole workspace, and Home covers a chat opened in Messages
    // unless it sits beside it.
    bool hidesMessagesChat(MobileTab tab) => switch (tab) {
      MobileTab.messages => false,
      MobileTab.activity || MobileTab.agents => true,
      MobileTab.home =>
        expandsWorkspace(MobileTab.home) || (!wide && !openedOnHome.value),
    };
    gate.value = (intent) => _mayDisturb(
      context,
      intent,
      messages: conversations,
      activity: activityConversations,
      currentTab: currentTab,
      hidesMessagesChat: (tab) => messagesChatShown && hidesMessagesChat(tab),
    );

    // The only writer of the selected tab.
    bool changeTab(MobileTab tab) {
      if (tab == currentTab) return true;
      // Without a tab of its own, Agents opens as a page over this one.
      if (tab == MobileTab.agents && agentsTabBuilder == null) {
        openAgentsPage();
        return true;
      }
      if (!mayDisturb(_LeaveFor(tab))) return false;
      selectedTab.value = tab;
      return true;
    }

    changeTabLater.value = changeTab;
    // Every open in a pane. Messages' chat shows only on Messages when the
    // current tab hides it, so the open switches there first.
    openInLater.value = (pane, id, reopen) {
      final reveal =
          pane == conversations &&
          (revealMessagesOnOpen.value ||
              currentTab == MobileTab.activity ||
              currentTab == MobileTab.agents);
      // A chat still opening after Activity was left goes nowhere.
      if (pane == activityConversations && currentTab != MobileTab.activity) {
        return false;
      }
      if (!mayDisturb(_Show(pane, id, replace: reopen))) return false;
      if (reveal && !changeTab(MobileTab.messages)) return false;
      if (pane == conversations) {
        openedOnHome.value = selectedTab.value == MobileTab.home;
      }
      return true;
    };
    // A tap on a tab: the tab bar, the rail, the native tab bar, the keyboard
    // shortcut and the community menu's Agents. Tapping the tab under an open
    // phone chat returns to that tab's root, as does leaving a chat opened
    // from Home; that closes the chat, so any work in it keeps it.
    void trySelectTab(MobileTab tab) {
      if (chatShown && (tab == currentTab || openedOnHome.value)) {
        if (!mayDisturb(_Show(conversations, null)) ||
            !conversations.popCompactConversation()) {
          return;
        }
      } else if (activityChatShown && tab == MobileTab.activity) {
        if (mayDisturb(_Show(activityConversations, null))) {
          activityConversations.popCompactConversation();
        }
        return;
      } else if (tab == currentTab) {
        reselections[tab]!.value++;
        return;
      }
      changeTab(tab);
    }

    // A folded Android Duo has no tab bar: Home and Activity push over
    // Messages, and Agents opens as its own page.
    final tabless = !ios && strip != null && !wide;
    List<({String label, String symbol, VoidCallback onPressed})>
    communityActions(VoidCallback openSwitcher) => [
      // An internal build reaches only its organization's community.
      if (!OrganizationEnvironment.enabled)
        (
          label: 'Switch community',
          symbol: 'arrow.left.arrow.right',
          onPressed: () {
            if (mayDisturb(const _SwitchCommunity())) openSwitcher();
          },
        ),
      if (canInvite && communityInvitePageBuilder != null)
        (
          label: 'Invite',
          symbol: 'person.badge.plus',
          onPressed: () => openPage(communityInvitePageBuilder!),
        ),
      (
        label: 'Agents',
        symbol: 'agent',
        onPressed: () => tabless || agentsTabBuilder == null
            ? openAgentsPage()
            : trySelectTab(MobileTab.agents),
      ),
      if (communityAppearancePageBuilder != null)
        (
          label: 'Appearance',
          symbol: 'circle.lefthalf.filled',
          onPressed: () => openPage(communityAppearancePageBuilder!),
        ),
      (label: 'Settings', symbol: 'gearshape', onPressed: openSettings),
    ];
    final creationActions = [
      (
        label: 'New chat',
        symbol: 'message.circle',
        onPressed: covering(newChat.value),
      ),
      (
        label: 'New channel',
        symbol: 'number',
        onPressed: covering(newChannel.value),
      ),
      (
        label: 'New DM',
        symbol: 'person.circle',
        onPressed: covering(newDm.value),
      ),
      (
        label: 'New workspace',
        symbol: 'folder',
        onPressed: covering(newWorkspace.value),
      ),
    ];
    // The community avatar menu that leads every top-level page header.
    Widget communityMenuButton() => defaultTargetPlatform == TargetPlatform.iOS
        ? IosMessageCreateButton(
            actions: communityActions(() => communitySwitcher.value?.call()),
            dividerBefore: OrganizationEnvironment.enabled
                ? const {}
                : const {1},
            avatarUrl: communityIcon,
            avatarInitial: communityName.isEmpty
                ? '?'
                : communityName.characters.first.toUpperCase(),
            accessibilityLabel: 'Community menu',
            width: buzzNavigationActionSize,
            height: buzzNavigationActionSize,
            plain: false,
          )
        : AndroidExpandingMenuButton(
            label: 'Community menu',
            mayOpen: mayCover,
            actions: communityActions(() => communitySwitcher.value?.call()),
            dividerBefore: OrganizationEnvironment.enabled
                ? const {}
                : const {1},
            width: androidNavigationActionSize,
            height: androidNavigationActionSize,
            trigger: CommunityAvatar(
              name: communityName,
              relayUrl: community?.relayUrl,
              size: buzzNavigationAvatarSize,
            ),
          );
    Widget searchButton() => NavigationIconButton(
      icon: IosGlassNavigationIcon.search,
      materialIcon: BuzzIcons.search,
      semanticLabel: 'Search',
      onPressed: openSearch,
    );
    Widget newMessageButton() => defaultTargetPlatform == TargetPlatform.iOS
        ? IosMessageCreateButton(
            key: const ValueKey('home-bottom-new'),
            actions: creationActions,
            icon: 'compose',
            dividerBefore: const {3},
            accessibilityLabel: 'New message',
            width: mobileTabBarHeight,
            height: mobileTabBarHeight,
            plain: false,
          )
        : AndroidExpandingMenuButton(
            key: const ValueKey('home-bottom-new'),
            label: 'New message',
            actions: creationActions,
            mayOpen: mayCover,
            dividerBefore: const {3},
            width: mobileTabBarHeight,
            height: mobileTabBarHeight,
            trigger: const Icon(BuzzIcons.edit),
            blurBackground: true,
            floating: true,
          );
    Widget activityButton() => _NativeControlsGate(
      builder: (gateContext, nativeControlsVisible) =>
          defaultTargetPlatform == TargetPlatform.iOS && !nativeControlsVisible
          ? const SizedBox.square(dimension: buzzNavigationActionSize)
          : Stack(
              alignment: Alignment.center,
              children: [
                NavigationIconButton(
                  icon: IosGlassNavigationIcon.bell,
                  materialIcon: BuzzIcons.bell,
                  semanticLabel: inboxLabel,
                  onPressed: openInbox,
                ),
                Positioned.fill(
                  child: IgnorePointer(
                    child: ExcludeSemantics(
                      child: Center(
                        child: AnimatedOpacity(
                          opacity: hasUnreadInbox ? 1 : 0,
                          duration: reducedMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 150),
                          curve: Curves.easeOut,
                          child: SizedBox.square(
                            key: const Key('home-inbox-badge'),
                            dimension: 24,
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Positioned(
                                  top: 0,
                                  right: 2,
                                  child: Container(
                                    key: const Key('home-inbox-dot'),
                                    width: 10,
                                    height: 10,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: context.colors.primary,
                                      border: Border.all(
                                        color:
                                            defaultTargetPlatform ==
                                                TargetPlatform.android
                                            ? context.buzz.surfaceApp
                                            : context.controlSurface,
                                        width: 2,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
    Widget catchUp(BuildContext _, {bool visible = true}) => CatchUpPage(
      key: ValueKey(communityId),
      visible: visible,
      fullWidth: fullWidthHome,
      tabBarTopInset: strip == null || (wide && !hasRail)
          ? mobileTabBarTop(context)
          : null,
      // Every other layout has New in its tab bar or rail.
      creationActions: tabless ? creationActions : const [],
      headerActions: [searchButton()],
      mayOpenMenu: mayCover,
      tabReselection: reselections[MobileTab.home],
      communityName: communityName,
      communityIcon: communityIcon,
      communityRelay: community?.relayUrl,
      communityAvatarKey: !ios && strip != null && !wide
          ? null
          : homeCommunityAvatar,
      // The rail owns this menu, and a folded Android Duo pushes Home over
      // Messages, whose header owns it.
      communityActions: hasRail || (strip != null && !wide)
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
        // Land on Home's avatar only while Home is showing. A folded Duo
        // measures the Messages header menu below; Messages elsewhere has
        // no community avatar, so its landing waits for the list instead.
        communityAvatarDestination: () =>
            homeShown.value ? homeCommunityAvatar : null,
        messagesActionsBuilder: (openSwitcher, avatarKey) {
          // Activity is a tab and New sits beside the tabs, so only the
          // tabless folded Android Duo keeps controls in this header.
          if (!tabless) return [];
          return [
            activityButton(),
            // Home isn't a tab here, and the list's Home row is missing while
            // the list fails to load, so keep Settings and community
            // switching in the header.
            const SizedBox(width: Grid.xs),
            SizedBox(
              key: avatarKey,
              child: AndroidExpandingMenuButton(
                label: 'Community menu',
                mayOpen: mayCover,
                actions: communityActions(openSwitcher),
                dividerBefore: OrganizationEnvironment.enabled
                    ? const {}
                    : const {1},
                width: androidNavigationActionSize,
                height: androidNavigationActionSize,
                trigger: CommunityAvatar(
                  name: communityName,
                  relayUrl: community?.relayUrl,
                  size: buzzNavigationAvatarSize,
                ),
              ),
            ),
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
                  ?solo,
                ],
              )
            : solo,
        newChannelAction: newChannel,
        newDmAction: newDm,
        conversationStepper: conversationStepper,
        communityInvitePageBuilder: communityInvitePageBuilder,
        communityAppearancePageBuilder: communityAppearancePageBuilder,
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
      hasUnreadInbox,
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
      fullWidthHome,
      community,
      communityIcon,
      canInvite,
      wide,
      strip,
      hasRail,
      tabless,
      hasUnreadInbox,
      reducedMotion,
      Theme.of(context),
      mobileTabBarTop(context),
      sidebarWidth,
      newChat.value,
      newWorkspace.value,
      newDm.value,
      newChannel.value,
    ]);
    // Activity and Agents end above the floating bar's real top, which grows
    // with the system's bottom inset, not above a fixed reserve.
    // As on the platform, padding is what the keyboard leaves of that inset,
    // so a sheet over a chat sits on the keyboard, not above the bar's room.
    MediaQueryData bottomRoom(MediaQueryData media, double bottom) =>
        media.copyWith(
          padding: media.viewPadding.copyWith(
            bottom: math.max(0, bottom - media.viewInsets.bottom),
          ),
          viewPadding: media.viewPadding.copyWith(bottom: bottom),
        );
    MediaQueryData overviewTabMedia(MediaQueryData media) =>
        bottomRoom(media, phoneNavigation ? barTop : media.viewPadding.bottom);

    // The tab bar beside a tablet's list, which the list's content clears.
    final footer = wide && !hasRail
        ? mobileTabBarHeight + mobileTabBarBottomGap
        : 0.0;
    final destinations = IndexedStack(
      index: agentsSelected
          ? 3
          : activitySelected
          ? 2
          : homeSelected
          ? 1
          : 0,
      children: [
        // Messages pauses while Activity or Agents takes the workspace, as it
        // did under their pages.
        TickerMode(
          enabled: !activitySelected && !agentsSelected,
          child: PauseWhenCovered(
            enabled: true,
            // Hidden, it also holds the keyboard insets it last had.
            child: CoveredRouteKeyboardInsets(
              isCovered: activitySelected || agentsSelected,
              // Hidden behind expanded Home, Messages keeps its split width
              // and rail insets instead of laying out again at the window's.
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final media = MediaQuery.sizeOf(context).width;
                  final pane = DuoToolbarScope.maybeOf(context);
                  final insets = pane?.contentInsets ?? EdgeInsets.zero;
                  if (!expandHome) {
                    messagesLayout.value = (
                      constraints.maxWidth,
                      media,
                      insets,
                    );
                  }
                  final (width, mediaWidth, heldInsets) =
                      messagesLayout.value ??
                      (constraints.maxWidth, media, insets);
                  return OverflowBox(
                    alignment: Alignment.centerLeft,
                    minWidth: width,
                    maxWidth: width,
                    child: MediaQueryOverride(
                      transform: (media) => media.copyWith(
                        size: Size(mediaWidth, media.size.height),
                      ),
                      child: pane == null
                          ? messages
                          : DuoToolbarScope(
                              strip: pane.strip,
                              // Hidden behind another tab, Messages owns no
                              // controls or Back.
                              active: pane.active && !overviewSelected,
                              showsAdjacentConversation:
                                  pane.showsAdjacentConversation,
                              contentInsets: heldInsets,
                              leadingSlots: pane.leadingSlots,
                              child: messages,
                            ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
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
                child: homeFeed,
              ),
            ),
          ),
        // Activity keeps its own pane at every width, kept across resizes.
        if (visited.contains(MobileTab.activity))
          _HiddenTab(
            hidden: !activitySelected,
            // Its chat and sheets get a Messages chat's room, the list the bar's.
            child: MediaQueryOverride(
              transform: (media) => bottomRoom(
                media,
                phoneNavigation ? safeBottom : media.viewPadding.bottom,
              ),
              child: AdaptiveConversationDestination(
                key: ObjectKey(activityConversations), // fresh per community
                controller: activityConversations,
                preferredListWidth: sidebarWidth,
                // Its chat's rail controls sit below the workspace's.
                listToolbarSlots: hasRail && wide ? 2 : 0,
                detailBottomClearance: phoneNavigation
                    ? conversationClearance
                    : 0,
                child: MediaQueryOverride(
                  transform: (screen) {
                    final media = overviewTabMedia(screen);
                    return media.copyWith(
                      padding: media.padding.copyWith(
                        bottom: media.padding.bottom + footer,
                      ),
                      viewPadding: media.viewPadding.copyWith(
                        bottom: media.viewPadding.bottom + footer,
                      ),
                    );
                  },
                  child: ActivityPage(
                    showClose: false,
                    leading: communityMenuButton(),
                    actions: [searchButton()],
                    tabReselection: reselections[MobileTab.activity],
                  ),
                ),
              ),
            ),
          )
        else
          const SizedBox.shrink(),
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
      ],
    );
    Widget navigationBar(
      BuildContext gateContext,
      Axis axis, {
      bool stretch = false,
    }) => MessagesNavigationBar(
      axis: axis,
      stretch: stretch,
      selectedTab: currentTab,
      activityUnread: hasUnreadInbox,
      selectTab: trySelectTab,
    );
    // The tabs stretch beside New, on phones and on tablets' list pane.
    Widget tabBarWithNew(BuildContext gateContext) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: Grid.gutter),
      child: Row(
        children: [
          Expanded(
            child: navigationBar(gateContext, Axis.horizontal, stretch: true),
          ),
          const SizedBox(width: Grid.xs),
          newMessageButton(),
        ],
      ),
    );
    final workspace = DuoWorkspaceScaffold(
      navigationBuilder: (context, placement) => _NativeControlsGate(
        builder: (railContext, visible) {
          if (!hasRail ||
              !showWorkspaceNavigation ||
              !visible ||
              communitySurfaceProgress.value != 0) {
            return const SizedBox.shrink();
          }
          final anchor = duoRailAnchor(
            window,
            strip,
            IosNavigationMetrics.of(context),
          );
          return Transform.translate(
            offset: Offset(anchor.dx - strip.rect.center.dx, 0),
            child: Padding(
              padding: EdgeInsets.only(
                top: anchor.dy - strip.rect.top,
                // The workspace gives the rail the home indicator's inset too.
                bottom: MediaQuery.paddingOf(railContext).bottom + Grid.xs,
              ),
              // A short window scrolls the rail rather than clipping its tabs.
              child: CustomScrollView(
                primary: false,
                physics: const ClampingScrollPhysics(),
                slivers: [
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Column(
                      children: [
                        // Activity is its own tab here, so the rail has no
                        // bell. The slot stays, so New holds its place as the
                        // tabs change.
                        if (homeSelected)
                          SizedBox(
                            key: homeCommunityAvatar,
                            child: communityMenuButton(),
                          )
                        else
                          const SizedBox.square(
                            dimension: buzzNavigationActionSize,
                          ),
                        const SizedBox(height: Grid.xs),
                        IosMessageCreateButton(
                          key: const ValueKey('home-rail-new'),
                          actions: creationActions,
                          dividerBefore: const {3},
                          accessibilityLabel: 'New',
                          width: buzzNavigationActionSize,
                          height: buzzNavigationActionSize,
                          plain: false,
                        ),
                        // Home here has no header, so the rail carries its
                        // Search as it does its community menu.
                        if (homeSelected) ...[
                          const SizedBox(height: Grid.xs),
                          searchButton(),
                        ],
                        const Spacer(),
                        navigationBar(railContext, Axis.vertical),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
      body: Scaffold(
        resizeToAvoidBottomInset: false,
        extendBody: true,
        bottomNavigationBar: phoneNavigation
            ? Padding(
                padding: EdgeInsets.only(bottom: barBottom),
                child: SizedBox(
                  height: mobileTabBarHeight,
                  // The bar stays with a chat and its threads, and steps aside
                  // for a sheet, viewer or other page opened over them.
                  child: ValueListenableBuilder(
                    valueListenable: activitySelected
                        ? activityConversations.detailCovered
                        : conversations.detailCovered,
                    builder: (_, detailCovered, _) =>
                        detailCovered && (chatShown || activityChatShown)
                        ? const SizedBox.shrink()
                        : _HiddenUnderKeyboard(
                            child: _NativeControlsGate(
                              builder: (gateContext, nativeControlsVisible) =>
                                  (defaultTargetPlatform !=
                                          TargetPlatform.iOS ||
                                      nativeControlsVisible)
                                  ? tabBarWithNew(gateContext)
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
                  listToolbarSlots: hasRail && wide ? 2 : 0,
                  emptyContent: strip == null
                      ? null
                      : Image.asset(
                          'assets/images/buzz-icon.png',
                          width: 80,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          colorBlendMode: BlendMode.srcIn,
                          semanticLabel: 'Buzz',
                        ),
                  // One wrapper at every width keeps the list mounted, and
                  // its scroll position, when a resize crosses the breakpoint.
                  list: Builder(
                    builder: (paneContext) {
                      final insets =
                          DuoToolbarScope.maybeOf(paneContext)?.contentInsets ??
                          EdgeInsets.zero;
                      // Activity and Agents expand this slot over the whole
                      // workspace; their bar keeps to the list pane's width.
                      final barWidth =
                          wide &&
                              !hasRail &&
                              (activitySelected || agentsSelected)
                          ? splitListContentWidth(
                              paneContext,
                              MediaQuery.sizeOf(paneContext).width,
                              preferred: sidebarWidth,
                            )
                          : null;
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          // A leaf reads the pane's MediaQuery, so the bar
                          // below doesn't rebuild on each keyboard frame.
                          // The list keeps the insets it was tuned with
                          // beneath the bar.
                          MediaQueryOverride(
                            transform: (paneMedia) => paneMedia.copyWith(
                              padding: paneMedia.padding.copyWith(
                                bottom: phoneNavigation
                                    ? barTop + tabBarReserve
                                    : paneMedia.padding.bottom +
                                          (activitySelected ? 0 : footer),
                              ),
                              viewPadding: paneMedia.viewPadding.copyWith(
                                bottom: phoneNavigation
                                    ? tabBarReserve
                                    : paneMedia.viewPadding.bottom +
                                          (activitySelected ? 0 : footer),
                              ),
                            ),
                            child: destinations,
                          ),
                          if ((wide && !hasRail) || phoneNavigation)
                            _TabBarFade(
                              width: barWidth,
                              hidden: activityChatShown,
                              tint: paneContext.controlSurface,
                            ),
                          if (voiceScope.config.nsec?.isNotEmpty == true)
                            Positioned(
                              right: insets.right + Grid.sm,
                              bottom: mobileTabBarTop(context) + Grid.sm,
                              child: Offstage(
                                offstage:
                                    (!overviewSelected &&
                                        (strip == null || wide)) ||
                                    !showWorkspaceNavigation,
                                child: PauseWhenCovered(
                                  enabled: true,
                                  child: BestieTranscriptionControl(
                                    key: ValueKey(voiceScope.cacheKey),
                                    scope: voiceScope.cacheKey,
                                    recipient: null,
                                    recoveryOnly: true,
                                    child: const SizedBox.shrink(),
                                  ),
                                ),
                              ),
                            ),
                          if (wide && !hasRail) ...[
                            Positioned(
                              left: insets.left,
                              right: barWidth == null ? insets.right : null,
                              width: barWidth == null
                                  ? null
                                  : barWidth - insets.left,
                              bottom: mobileTabBarBottom(paneContext),
                              height: mobileTabBarHeight,
                              child: _NativeControlsGate(
                                // Only iOS hides its native controls under a
                                // covering route; Android's New menu opens
                                // from this button.
                                builder: (gateContext, nativeControlsVisible) =>
                                    defaultTargetPlatform !=
                                            TargetPlatform.iOS ||
                                        nativeControlsVisible
                                    ? tabBarWithNew(gateContext)
                                    : const SizedBox.shrink(),
                              ),
                            ),
                          ],
                        ],
                      );
                    },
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
        AppShortcut.search => handles(openSearch),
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
      child: workspace,
    );
    return defaultTargetPlatform == TargetPlatform.android
        ? MenuSnapshotBoundary(child: shortcuts)
        : shortcuts;
  }
}
