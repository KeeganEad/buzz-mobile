import 'dart:async';
import '../../shared/widgets/native_route_controls.dart';
import 'dart:ui' as ui;

import 'package:duo_kit/duo_kit.dart';

import '../../shared/widgets/adaptive_conversation_pane.dart';
import '../../shared/widgets/buzz_navigation_metrics.dart';
import '../../shared/widgets/duo_workspace_scaffold.dart';
import '../../shared/widgets/duo_toolbar.dart';
import '../../shared/widgets/ios_navigation_metrics.dart';
import '../../shared/widgets/android_expanding_menu_button.dart';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/hosted/organization_environment.dart';
import '../../shared/theme/theme.dart';
import '../../shared/theme/buzz_icons.dart';
import '../../shared/community/community_membership_provider.dart';
import '../../shared/community/community_provider.dart';
import '../../shared/diagnostics/diagnostic_navigation_observer.dart';
import '../../shared/deeplink/deep_link.dart';
import '../../shared/deeplink/pending_deep_link_provider.dart';
import '../../shared/shortcuts/home_screen_shortcuts.dart';
import '../../shared/community/community_icon_provider.dart';
import '../../shared/community/community_avatar.dart';
import '../../shared/relay/relay.dart' show myPubkeyProvider;
import '../../shared/widgets/ios_message_create_button.dart';
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/bottom_up_page_route.dart';
import '../../shared/widgets/mobile_tab_footer_backdrop.dart';
import '../activity/activity_page.dart';
import '../activity/inbox_unread_provider.dart';
import '../agents/agents_page.dart';
import '../channels/channel_detail_page.dart';
import '../channels/channels_page.dart';
import '../channels/channels_provider.dart';
import '../search/search_page.dart';
import '../profile/user_profile_sheet.dart';
import 'home_launcher.dart';
import 'home_side_sheets.dart';
import 'home_screen_shortcut_host.dart';
import 'messages_navigation_bar.dart';
import '../../shared/widgets/covered_route_keyboard_insets.dart';

class HomePage extends HookConsumerWidget {
  const HomePage({
    required this.settingsPageBuilder,
    required this.onAgents,
    required this.defaultAgentBuilder,
    required this.openBestieConversation,
    this.communityInvitePageBuilder,
    this.mePageBuilder,
    this.backgroundHost,
    this.communityAppearancePageBuilder,
    this.voiceNavigation,
    super.key,
  });

  final WidgetBuilder settingsPageBuilder;
  final ValueChanged<BuildContext> onAgents;
  final WidgetBuilder defaultAgentBuilder;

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
  final HomeVoiceNavigation? voiceNavigation;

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
    final strip = FoldGeometry.of(context).strip;
    final wide = usesConversationPanes(context, strip: strip);
    final sidebarWidth =
        defaultTargetPlatform == TargetPlatform.iOS && strip != null
        ? 375.0
        : null;
    final showWorkspaceNavigation = wide || conversations.selectedId == null;

    final side = useState<HomeSide?>(null);
    voiceNavigation?.workspaceChannel = conversations.selectedId;
    voiceNavigation?.workspaceScreen = switch (side.value) {
      HomeSide.messages when conversations.selectedId != null => 'channel',
      HomeSide.messages => 'messages',
      HomeSide.activity => 'activity',
      null => 'home',
    };
    useListenable(voiceNavigation?.raised);
    final communitySurfaceProgress = useState(0.0);
    final recordingFocus = useState(false);
    final hasUnreadInbox = ref.watch(inboxHasUnreadProvider);
    final inboxLabel = hasUnreadInbox ? 'Activity, unread items' : 'Activity';
    final newChat = useValueNotifier<VoidCallback?>(null);
    final newWorkspace = useValueNotifier<VoidCallback?>(null);
    final newChannel = useValueNotifier<VoidCallback?>(null);
    final newDm = useValueNotifier<VoidCallback?>(null);
    useListenable(newChat);
    useListenable(newWorkspace);
    useListenable(newChannel);
    useListenable(newDm);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    void openSearch() => Navigator.of(context).push(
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
    );
    void openSettings() => Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: settingsPageBuilder));
    final community = ref.watch(activeCommunityProvider).unwrapPrevious().value;
    final communityName = community?.name.trim() ?? '';
    final communityIcon = community == null
        ? null
        : ref.watch(communityIconPresentationProvider(community.relayUrl));
    final role = ref.watch(currentCommunityRoleProvider).unwrapPrevious();
    final canInvite = role.hasError || canManageCommunityInvites(role.value);
    void openPage(WidgetBuilder builder) =>
        Navigator.of(context).push(MaterialPageRoute<void>(builder: builder));
    final solo = mePageBuilder?.call(context, newChat, newWorkspace);
    void openInbox() => Navigator.of(context).push(
      BottomUpPageRoute<void>(
        builder: (_) => AdaptiveConversationDestination(
          preferredListWidth: sidebarWidth,
          listToolbarSlots: 1,
          child: const ActivityPage(),
        ),
        reducedMotion: reducedMotion,
      ),
    );
    void openAgentDestination(HomeCommand command) {
      switch (command.destination) {
        case HomeDestination.home ||
            HomeDestination.messages ||
            HomeDestination.activity:
          if (voiceNavigation == null) {
            if (command.destination == HomeDestination.activity) openInbox();
            return;
          }
          Navigator.of(context).popUntil(
            (route) =>
                route.isFirst ||
                (route is ModalRoute &&
                    route.popDisposition == RoutePopDisposition.doNotPop),
          );
          side.value = switch (command.destination) {
            HomeDestination.messages => HomeSide.messages,
            HomeDestination.activity => HomeSide.activity,
            _ => null,
          };
        case HomeDestination.back:
          final navigator = Navigator.of(context);
          if (navigator.canPop()) {
            unawaited(navigator.maybePop());
          } else if (side.value == HomeSide.messages &&
              conversations.selectedId != null &&
              !wide) {
            conversations.clear();
          } else {
            side.value = null;
          }
        case HomeDestination.agents:
          if (command.query case final name?) {
            unawaited(showAgents(context, initialAgent: name));
          } else {
            onAgents(context);
          }
        case HomeDestination.search:
          openSearch();
        case HomeDestination.settings:
          openSettings();
        case HomeDestination.profile:
          if (ref.read(myPubkeyProvider) case final pubkey?) {
            unawaited(showUserProfileSheet(context, pubkey));
          }
        case HomeDestination.channel || HomeDestination.message:
          if (command.query case final target?) {
            final message = command.destination == HomeDestination.message
                ? parseMessageDeepLink(Uri.parse(target))
                : null;
            if (command.destination == HomeDestination.message &&
                message == null) {
              return;
            }
            final channel = ref
                .read(channelsProvider.notifier)
                .channelById(message?.channelId ?? target);
            if (channel != null) {
              unawaited(
                openConversationPane(
                  context,
                  channel.id,
                  (_) => ChannelDetailPage(
                    channel: channel,
                    initialMessageId: message?.messageId,
                    initialThreadRootId: message?.threadRootId,
                  ),
                  reopen: message != null,
                ),
              );
            }
          }
      }
    }

    Future<String> openOnPhone(
      String destination,
      String? target,
      bool Function() current,
    ) async {
      final nav = voiceNavigation;
      if (nav == null || !current() || !context.mounted) return 'unavailable';
      final navigator = Navigator.of(context);
      final origin = nav.topRoute;
      final oldSide = side.value;
      final oldChannel = conversations.selectedId;
      bool unchanged() =>
          current() &&
          context.mounted &&
          origin == nav.topRoute &&
          oldSide == side.value &&
          oldChannel == conversations.selectedId;
      final command = destination == 'agent'
          ? HomeDestination.agents
          : HomeDestination.values.asNameMap()[destination];
      if (command == null ||
          ((target != null) !=
              const {'agent', 'channel', 'message'}.contains(destination))) {
        return 'unavailable';
      }
      if (destination == 'agent') {
        final result = Completer<String>();
        unawaited(
          showAgents(
            context,
            initialAgent: target,
            mayOpenInitialAgent: () => current() && !result.isCompleted,
            onInitialAgentResult: (status) {
              if (!result.isCompleted) result.complete(status);
            },
          ).whenComplete(() {
            if (!result.isCompleted) result.complete('unavailable');
          }),
        );
        return result.future;
      }
      if (command == HomeDestination.channel ||
          command == HomeDestination.message) {
        final uri = Uri.tryParse(
          command == HomeDestination.channel
              ? 'buzz://channel/$target'
              : target!,
        );
        final message = uri == null ? null : parseMessageDeepLink(uri);
        final channelId =
            (uri == null ? null : parseChannelDeepLink(uri)?.channelId) ??
            message?.channelId;
        if (channelId == null ||
            (command == HomeDestination.message && message == null)) {
          return 'unavailable';
        }
        final channels = ref.read(channelsProvider.notifier);
        final channel =
            channels.channelById(channelId) ??
            await channels.fetchOpenChannel(channelId);
        if (!unchanged()) return 'screen_changed';
        if (channel == null ||
            ((channel.isPrivate || channel.isDm) && !channel.isMember)) {
          return 'unavailable';
        }
        final route = MaterialPageRoute<void>(
          builder: (_) => ChannelDetailPage(
            channel: channel,
            initialMessageId: message?.messageId,
            initialThreadRootId: message?.threadRootId,
          ),
        );
        unawaited(navigator.push(route));
        await WidgetsBinding.instance.endOfFrame;
        if (!current() || !route.isCurrent || route.subtreeContext == null) {
          return 'screen_changed';
        }
        // The timeline loads its linked event independently of presenting the channel.
        return message == null ? 'opened' : 'conversation_opened';
      }
      if (command == HomeDestination.home ||
          command == HomeDestination.messages ||
          command == HomeDestination.activity) {
        final trail = ref.read(diagnosticScreenTrailProvider);
        while (nav.topRoute?.isFirst == false) {
          final host = nav.topRoute!;
          final page = trail.visiblePageOf(host);
          if (!page.isCurrent ||
              page.popDisposition != RoutePopDisposition.pop) {
            return 'blocked';
          }
          await page.navigator!.maybePop();
          if (!current() || !context.mounted || page.isCurrent) {
            return 'blocked';
          }
          if (page != host) {
            // The parent can pop once the sheet has left and NavigatorPopHandler rebuilds.
            final revealed = trail.visiblePageOf(host);
            await page.completed;
            await WidgetsBinding.instance.endOfFrame;
            if (!current() ||
                !context.mounted ||
                nav.topRoute != host ||
                trail.visiblePageOf(host) != revealed) {
              return 'screen_changed';
            }
          }
        }
        if (command == HomeDestination.messages) conversations.clear();
        side.value = switch (command) {
          HomeDestination.messages => HomeSide.messages,
          HomeDestination.activity => HomeSide.activity,
          _ => null,
        };
        await WidgetsBinding.instance.endOfFrame;
        return current() &&
                nav.topRoute?.isFirst == true &&
                nav.workspaceScreen == destination
            ? 'opened'
            : 'blocked';
      }
      if (command == HomeDestination.back) {
        final oldScreen = nav.screen(ref);
        if (origin?.isFirst == false) {
          await navigator.maybePop();
        } else if (side.value == HomeSide.messages &&
            oldChannel != null &&
            !wide) {
          conversations.clear();
        } else if (side.value != null) {
          side.value = null;
        }
        await WidgetsBinding.instance.endOfFrame;
        return current() &&
                (origin != nav.topRoute || oldScreen != nav.screen(ref))
            ? 'opened'
            : 'blocked';
      }
      openAgentDestination((destination: command, query: null));
      await WidgetsBinding.instance.endOfFrame;
      return current() &&
              nav.topRoute != origin &&
              nav.screen(ref) == destination
          ? 'opened'
          : 'unavailable';
    }

    useEffect(() {
      voiceNavigation?.onPhoneOpen = openOnPhone;
      voiceNavigation?.onNavigate = openAgentDestination;
      return () {
        voiceNavigation?.onNavigate = null;
        voiceNavigation?.onPhoneOpen = null;
      };
    });

    final pendingLink = ref.watch(pendingDeepLinkProvider);
    final shortcut = useValueListenable(pendingHomeScreenShortcut);
    useEffect(() {
      if (voiceNavigation != null &&
          (pendingLink is ChannelDeepLink ||
              pendingLink is MessageDeepLink ||
              shortcut != null)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) side.value = HomeSide.messages;
        });
      }
      return null;
    }, [pendingLink, shortcut, voiceNavigation]);

    Future<void> openHomeLauncher() async {
      final openedCommunity = ref.read(activeCommunityProvider).value?.id;
      await Navigator.of(context).push(
        HomeBriefingRoute(
          initial: false,
          reducedMotion: reducedMotion,
          onNavigate: (command) {
            if (!context.mounted ||
                ref.read(activeCommunityProvider).value?.id !=
                    openedCommunity) {
              return;
            }
            openAgentDestination(command);
          },
        ),
      );
    }

    final messages = ChannelsPage(
      settingsPageBuilder: settingsPageBuilder,
      messagesActionsBuilder: (openSwitcher, avatarKey) {
        final moreActions = [
          // An internal build reaches only its organization's community.
          if (!OrganizationEnvironment.enabled)
            (
              label: 'Switch community',
              symbol: 'arrow.left.arrow.right',
              onPressed: openSwitcher,
            ),
          if (voiceNavigation == null)
            (label: 'Home', symbol: 'mic', onPressed: openHomeLauncher),
          if (canInvite && communityInvitePageBuilder != null)
            (
              label: 'Invite',
              symbol: 'person.badge.plus',
              onPressed: () => openPage(communityInvitePageBuilder!),
            ),
          (
            label: 'Agents',
            symbol: 'agent',
            onPressed: () => onAgents(context),
          ),
          if (communityAppearancePageBuilder != null)
            (
              label: 'Appearance',
              symbol: 'circle.lefthalf.filled',
              onPressed: () => openPage(communityAppearancePageBuilder!),
            ),
          (label: 'Settings', symbol: 'gearshape', onPressed: openSettings),
        ];
        return [
          if (voiceNavigation == null)
            _NativeControlsGate(
              builder: (_, nativeControlsVisible) =>
                  defaultTargetPlatform == TargetPlatform.iOS &&
                      !nativeControlsVisible
                  ? const SizedBox.square(dimension: buzzNavigationActionSize)
                  : Stack(
                      alignment: Alignment.center,
                      children: [
                        defaultTargetPlatform == TargetPlatform.iOS &&
                                !recordingFocus.value
                            ? IosGlassNavigationButton(
                                icon: IosGlassNavigationIcon.bell,
                                semanticLabel: inboxLabel,
                                width: buzzNavigationActionSize,
                                height: buzzNavigationActionSize,
                                controlSize: buzzNavigationActionSize,
                                foregroundColor: context.colors.onSurface,
                                onPressed: openInbox,
                              )
                            : IconButton.filledTonal(
                                tooltip: inboxLabel,
                                style: IconButton.styleFrom(
                                  side: context.navigationControlStroke,
                                  shape: const CircleBorder(),
                                  backgroundColor:
                                      context.colors.surfaceContainerHighest,
                                  foregroundColor: context.colors.onSurface,
                                  minimumSize: const Size.square(48),
                                ),
                                icon: const Icon(BuzzIcons.bell),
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
                                                    ? context
                                                          .colors
                                                          .surfaceContainerHighest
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
            ),
          const SizedBox(width: Grid.xs),
          SizedBox(
            key: avatarKey,
            child:
                defaultTargetPlatform == TargetPlatform.iOS &&
                    !recordingFocus.value
                ? IosMessageCreateButton(
                    actions: moreActions,
                    dividerBefore: OrganizationEnvironment.enabled
                        ? const {}
                        : const {1},
                    icon: 'more',
                    avatarUrl: communityIcon,
                    avatarInitial: communityName.isEmpty
                        ? '?'
                        : communityName.characters.first.toUpperCase(),
                    accessibilityLabel: 'Community menu',
                    width: buzzNavigationActionSize,
                    height: buzzNavigationActionSize,
                    plain: false,
                  )
                : recordingFocus.value &&
                      defaultTargetPlatform == TargetPlatform.iOS
                ? SizedBox.square(
                    dimension: buzzNavigationActionSize,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: context.colors.surfaceContainerHighest,
                      ),
                      child: Center(
                        child: ClipOval(
                          child: CommunityAvatar(
                            name: communityName,
                            relayUrl: community?.relayUrl,
                            size: 36,
                          ),
                        ),
                      ),
                    ),
                  )
                : AndroidExpandingMenuButton(
                    label: 'Community menu',
                    backgroundColor: context.colors.surfaceContainerHighest,
                    actions: moreActions,
                    dividerBefore: OrganizationEnvironment.enabled
                        ? const {}
                        : const {1},
                    width: 48,
                    height: 48,
                    trigger: CommunityAvatar(
                      name: communityName,
                      relayUrl: community?.relayUrl,
                      size: 36,
                    ),
                  ),
          ),
        ];
      },
      soloSliver: solo,
      newChannelAction: newChannel,
      newDmAction: newDm,
      communityInvitePageBuilder: communityInvitePageBuilder,
      communityAppearancePageBuilder: communityAppearancePageBuilder,
      onSettingsTransitionProgress: (progress) {
        communitySurfaceProgress.value = progress;
      },
    );
    final focusedMessages = Stack(
      children: [
        ImageFiltered(
          key: const ValueKey('voice-recording-focus'),
          enabled: recordingFocus.value,
          imageFilter: ui.ImageFilter.blur(sigmaX: 6, sigmaY: 6),
          child: ExcludeSemantics(
            excluding: recordingFocus.value,
            child: messages,
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !recordingFocus.value,
            child: ColoredBox(
              color: recordingFocus.value
                  ? context.colors.surface.withValues(alpha: 0.18)
                  : Colors.transparent,
            ),
          ),
        ),
      ],
    );
    final bottom = mobileTabBarBottom(context);
    Widget navigationBar(Axis axis) => MessagesNavigationBar(
      axis: axis,
      onRecordingChanged: (value) => recordingFocus.value = value,
      onSearch: openSearch,
      agent: ConversationPaneScope(
        controller: conversations,
        child: Builder(builder: defaultAgentBuilder),
      ),
      creationActions: [
        (label: 'New chat', symbol: 'message.circle', onPressed: newChat.value),
        (label: 'New channel', symbol: 'number', onPressed: newChannel.value),
        (label: 'New DM', symbol: 'person.circle', onPressed: newDm.value),
        (
          label: 'New workspace',
          symbol: 'folder',
          onPressed: newWorkspace.value,
        ),
      ],
    );
    final workspace = DuoWorkspaceScaffold(
      navigationOverflow: 100,
      navigationBuilder: (context, placement) => _NativeControlsGate(
        builder: (_, nativeControlsVisible) =>
            wide ||
                !showWorkspaceNavigation ||
                !nativeControlsVisible ||
                communitySurfaceProgress.value != 0
            ? const SizedBox.shrink()
            : Transform.translate(
                offset: Offset(
                  IosNavigationMetrics.of(context).railCenter(
                        MediaQuery.sizeOf(context),
                        strip!.rect.center.dx,
                      ) -
                      strip.rect.center.dx -
                      (256 -
                              (isCompactDuoWindow(context)
                                  ? duoCoverRailActionSize
                                  : 56)) /
                          2,
                  0,
                ),
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    // Match the compact composer's safe-area gutter and its
                    // downward resting offset in _ComposerDockFrame.
                    padding: EdgeInsets.only(
                      bottom:
                          (MediaQuery.viewPaddingOf(context).bottom +
                                  Grid.xxs -
                                  Grid.twelve -
                                  Grid.quarter)
                              .clamp(0.0, double.infinity),
                    ),
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: navigationBar(Axis.vertical),
                    ),
                  ),
                ),
              ),
      ),
      body: Scaffold(
        resizeToAvoidBottomInset: false,
        extendBody: true,
        bottomNavigationBar: strip == null && showWorkspaceNavigation
            ? Padding(
                padding: EdgeInsets.only(bottom: bottom),
                child: SizedBox(
                  height: mobileTabBarHeight,
                  child: _NativeControlsGate(
                    builder: (_, nativeControlsVisible) =>
                        (defaultTargetPlatform != TargetPlatform.iOS ||
                            nativeControlsVisible)
                        ? Center(child: navigationBar(Axis.horizontal))
                        : const SizedBox.shrink(),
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
                  onAgents: onAgents,
                  openBestieConversation: openBestieConversation,
                ),
              ),
            ?backgroundHost,
            MediaQueryOverride(
              transform: (media) => media.copyWith(
                padding: media.padding.copyWith(
                  bottom:
                      media.padding.bottom +
                      (strip == null && showWorkspaceNavigation
                          ? mobileTabBarHeight + mobileTabBarBottomGap
                          : 0),
                ),
                viewPadding: media.viewPadding.copyWith(
                  bottom:
                      media.viewPadding.bottom +
                      (strip == null && showWorkspaceNavigation
                          ? mobileTabBarHeight + mobileTabBarBottomGap
                          : 0),
                ),
              ),
              child: Opacity(
                key: const Key('home-community-surface-visibility'),
                // The switcher uses a transparent route for its avatar flight.
                // Keep Home laid out, but do not paint it through UIKit glass.
                opacity: communitySurfaceProgress.value == 0 ? 1 : 0,
                child: AdaptiveConversationPane(
                  controller: conversations,
                  strip: strip,
                  preferredListWidth: sidebarWidth,
                  emptyContent: strip == null
                      ? null
                      : Image.asset(
                          'assets/images/buzz-icon.png',
                          width: 80,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          colorBlendMode: BlendMode.srcIn,
                          semanticLabel: 'Buzz',
                        ),
                  list: wide && strip != null
                      ? Builder(
                          builder: (paneContext) {
                            final paneMedia = MediaQuery.of(paneContext);
                            final insets =
                                DuoToolbarScope.maybeOf(
                                  paneContext,
                                )?.contentInsets ??
                                EdgeInsets.zero;
                            return Stack(
                              fit: StackFit.expand,
                              children: [
                                MediaQuery(
                                  data: paneMedia.copyWith(
                                    padding: paneMedia.padding.copyWith(
                                      bottom:
                                          paneMedia.padding.bottom +
                                          mobileTabBarHeight +
                                          mobileTabBarBottomGap,
                                    ),
                                    viewPadding: paneMedia.viewPadding.copyWith(
                                      bottom:
                                          paneMedia.viewPadding.bottom +
                                          mobileTabBarHeight +
                                          mobileTabBarBottomGap,
                                    ),
                                  ),
                                  child: focusedMessages,
                                ),
                                Positioned(
                                  left: 0,
                                  right: 0,
                                  bottom: 0,
                                  child: IgnorePointer(
                                    child: MobileTabFooterBackdrop(
                                      height: mobileTabFooterBackdropHeight(
                                        paneContext,
                                      ),
                                      tint: paneContext.controlSurface,
                                    ),
                                  ),
                                ),
                                Positioned(
                                  left: insets.left,
                                  right: insets.right,
                                  bottom: mobileTabBarBottom(paneContext),
                                  height: mobileTabBarHeight,
                                  child: _NativeControlsGate(
                                    builder: (_, nativeControlsVisible) =>
                                        nativeControlsVisible
                                        ? Center(
                                            child: navigationBar(
                                              Axis.horizontal,
                                            ),
                                          )
                                        : const SizedBox.shrink(),
                                  ),
                                ),
                              ],
                            );
                          },
                        )
                      : focusedMessages,
                ),
              ),
            ),
            if (strip == null && showWorkspaceNavigation)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: IgnorePointer(
                  child: MobileTabFooterBackdrop(
                    height: mobileTabFooterBackdropHeight(context),
                    tint: context.controlSurface,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    final messagesWorkspace = defaultTargetPlatform == TargetPlatform.android
        ? MenuSnapshotBoundary(child: workspace)
        : workspace;
    if (voiceNavigation == null) return messagesWorkspace;
    return HomeSideSheets(
      side: side.value,
      voiceRaised: voiceNavigation!.raised.value,
      onChange: (value) => side.value = value,
      home: HomeBriefing(voiceRaised: voiceNavigation!.raised.value),
      messages: messagesWorkspace,
      activity: AdaptiveConversationDestination(
        preferredListWidth: sidebarWidth,
        listToolbarSlots: 1,
        child: ActivityPage(onClose: () => side.value = null),
      ),
    );
  }
}

class _NativeControlsGate extends HookWidget {
  const _NativeControlsGate({required this.builder});

  final Widget Function(BuildContext context, bool nativeControlsVisible)
  builder;

  @override
  Widget build(BuildContext context) {
    return builder(context, useNativeRouteControlsVisible(context));
  }
}
