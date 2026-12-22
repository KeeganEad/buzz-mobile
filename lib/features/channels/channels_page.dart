import 'package:buzz/shared/theme/expressive.dart';
import '../../shared/widgets/use_scroll_to_top_on.dart';
import '../../shared/widgets/swipe_read_action.dart';
import '../../shared/widgets/leading_section.dart';
import '../../shared/widgets/pin_shortcut_grid.dart' show usesPhonePinLayout;
import '../../shared/widgets/unread_count_badge.dart';
import '../../shared/widgets/inventory_status_slot.dart';
import '../../shared/widgets/covered_route_keyboard_insets.dart';
import '../../shared/outbox/text_outbox_store.dart';
import '../../shared/widgets/section_state_chevron.dart';
import 'channel_sections/section_show_more.dart';
import 'channel_sections/pin_shortcuts.dart';
import '../../shared/widgets/native_conversation_menu.dart';
import '../../shared/widgets/native_route_controls.dart';
import '../../shared/widgets/navigation_button_group.dart';
import '../../shared/widgets/navigation_icon_button.dart';
import '../../shared/emoji/emoji_picker.dart';

import 'package:buzz/shared/widgets/feedback_snackbar.dart';

import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/shortcuts/keyboard_shortcuts.dart';

import 'channel_unread.dart';
import 'channel_sections/collapsed_section_provider.dart';
import 'channel_filter/channel_filter_activity.dart';
import 'channel_filter/channel_filter_provider.dart';
import 'channel_filter/channel_filter_store.dart';
import '../../shared/widgets/collapsible_sliver_body.dart';
import '../../shared/http/app_http_client.dart';
import '../../shared/me/me_sync.dart';
import '../../shared/hosted/hosted_relay_auth.dart';
import '../../shared/hosted/known_communities_provider.dart';
import '../../shared/hosted/hosted_community_connection.dart';
import '../../shared/hosted/hosted_flow_provider.dart';
import '../../shared/deeplink/deep_link.dart';
import '../../shared/deeplink/pending_deep_link_provider.dart';
import '../../shared/hosted/hosted_environment.dart';
import '../../shared/hosted/known_community_sync.dart';
import '../../shared/hosted/known_community_sync_provider.dart';
import '../../shared/hosted/known_community_address.dart';
import '../../shared/hosted/account_community_sync_status.dart';
import '../../shared/hosted/organization_environment.dart';
import '../../shared/hosted/organization_sign_in.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:duo_kit/duo_kit.dart';

import '../../shared/widgets/duo_toolbar.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show PaintingContext, RenderRepaintBoundary, ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';

import '../../shared/auth/auth.dart';
import '../../shared/community/community_icon_provider.dart';
import '../../shared/community/community_avatar.dart';
import '../../shared/community/community_grid.dart';
import '../../shared/community/community_grid_option.dart';
import '../../shared/community/community_grid_add.dart';
import '../../shared/community/paired_community_landing.dart';
import '../../shared/community/community_membership_provider.dart';
import '../../shared/widgets/app_list.dart';
import '../../shared/widgets/filter_chip_bar.dart';
import 'channels_page/filters.dart';
import 'channels_page/messages_activity.dart';
import '../../shared/mentions/group_read.dart'
    show
        GroupReadStatus,
        groupReadOfflineProvider,
        groupReadOfflineText,
        groupReadStatusProvider,
        refreshGroupRead;
import 'channels_page/messages_row_unread.dart';
import 'conversation_row_icon.dart';
import '../../shared/widgets/app_list_card.dart';
import '../../shared/widgets/app_list_card_item.dart';
import '../../shared/widgets/sheet_action_section.dart';
import '../../shared/relay/relay.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/avatar_image.dart';
import '../../shared/widgets/silent_refresh.dart';
import '../../shared/widgets/buzz_loading_indicator.dart';
import '../../shared/widgets/buzz_setting_menu.dart';
import '../../shared/widgets/buzz_titled_sheet_layout.dart';
import '../../shared/widgets/ios_glass_navigation_action.dart';
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/frosted_app_bar.dart';
import '../../shared/widgets/frosted_scaffold.dart';
import '../../shared/widgets/top_level_page_header.dart';
import '../../shared/widgets/modal_presentation.dart';
import '../../shared/widgets/confirmation_dialog.dart';
import '../../shared/widgets/skeleton.dart';
import '../profile/presence_cache_provider.dart';
import '../../shared/identity_names/identity_names_provider.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../onboarding_app_entry.dart';
import '../pairing/pairing_provider.dart';
import 'channel.dart';
import 'create_channel_error.dart';
import 'ios_create_channel_sheet.dart';
import 'ios_add_members_sheet.dart';
import 'channel_actions_sheet.dart';
import 'channel_detail_page.dart';
import 'open_conversation.dart';
import 'channel_management_provider.dart';
import 'mentions/mention_candidates.dart';
import 'mentions/mention_candidates_provider.dart';
import 'mentions/mention_ranking.dart';
import 'mentions/stable_mention_rows.dart';
import 'dm_channel_labels.dart';
import 'ephemeral_channel_display.dart';
import 'channel_mutes/channel_mutes_provider.dart';
import 'channel_sections/section_options_button.dart';
import 'channel_sections/channel_sections_provider.dart';
import 'channel_sections/workspace_layout.dart';
import 'channel_sections/section_reorder_sheet.dart';
import '../../shared/custom_emoji/custom_emoji.dart' show normalizeShortcode;
import '../../shared/custom_emoji/custom_emoji_provider.dart';
import '../../shared/custom_emoji/custom_emoji_render.dart';
import 'me/me_page.dart'
    show FilteredSoloActions, SoloChatTile, openConversationListDetails;
import 'me/me_unread_provider.dart';
import 'me/me_section.dart' show soloSectionExpandedProvider;
import 'channel_sections/channel_sections_storage.dart';
import 'channel_sort/channel_sort_provider.dart';
import 'channel_sort/channel_sort_storage.dart';
import 'channel_stars/channel_stars_provider.dart';
import 'channels_provider.dart';
import '../../shared/read_state/deferred_read_state_update.dart';
import '../../shared/read_state/read_state_provider.dart';
import '../../shared/read_state/read_state_time.dart';

part 'channels_page/body.dart';
part 'channels_page/read_state_sync_notice.dart';
part 'channels_page/unreads_group_read.dart';
part 'channels_page/quick_filters.dart';
part 'channels_page/home_buckets.dart';
part 'channels_page/sections.dart';
part 'channels_page/section_chats.dart';
part 'channels_page/rename_section.dart';

part 'channels_page/channel_tile.dart';
part 'channels_page/sheets.dart';
part 'channels_page/badges.dart';
part 'channels_page/skeleton.dart';
part 'channels_page/community.dart';
part 'channels_page/community_switcher.dart';
part 'channels_page/community_switcher_action.dart';

enum _QuickAction { createChannel, newDm }

const double _kChannelSectionInset = Grid.gutter;
const double _kChannelLeadingWidth = _kChannelIconSize;
const double _kChannelIconSize = Grid.inventoryIconSize;
const double _kChannelLabelGap = Grid.inventoryLabelGap;
const double _kChannelRowVerticalPadding = Grid.inventoryRowInset;
// Keep section controls at a full touch target without adding a second row
// of vertical padding around their quiet desktop-style label.
const double _kSectionHeaderVerticalPadding = 0;

/// Compact avatars remain on direct-message rows.
const double _kDmAvatarSize = _kChannelIconSize;

const double _kTopSectionProfileAvatarSize = 36.0;
const double _kTopSectionBottomPadding = Grid.xxs;

/// Inset for the community and profile avatar row.
const double _kTopSectionInset = Grid.twelve;
const double _kHeaderFrostScrollDistance = Grid.xxl;

typedef ChannelUnreadsPageBuilder =
    Widget Function({
      required String channelId,
      required ConversationTarget conversation,
    });

class ChannelsPage extends HookConsumerWidget {
  const ChannelsPage({
    required this.settingsPageBuilder,
    required this.unreadsPageBuilder,
    this.onSearch,
    this.messagesActionsBuilder,
    this.messagesLeadingBuilder,
    this.soloSliver,
    this.newChannelAction,
    this.newDmAction,
    this.conversationStepper,
    this.onInbox,
    this.communityInvitePageBuilder,
    this.communitySwitcherAction,
    this.communityAvatarDestination,
    required this.onSettingsTransitionProgress,
    this.tabReselection,
    super.key,
  });

  /// Fires when the tab already showing this page is tapped again.
  final ValueListenable<int>? tabReselection;

  final WidgetBuilder settingsPageBuilder;
  final ChannelUnreadsPageBuilder unreadsPageBuilder;

  /// Builds Home's Messages header actions. Without it, the page uses the
  /// standalone Channels header.
  final List<Widget> Function(VoidCallback openSwitcher, GlobalKey avatarKey)?
  messagesActionsBuilder;

  /// Builds the Messages header's leading control, the community menu where
  /// Home has one. Null leaves the slot empty.
  final Widget Function(VoidCallback openSwitcher, GlobalKey avatarKey)?
  messagesLeadingBuilder;
  final Widget? soloSliver;
  final ValueNotifier<VoidCallback?>? newChannelAction;
  final ValueNotifier<VoidCallback?>? newDmAction;

  /// Filled with how the keyboard steps through this list's conversations.
  final ConversationStepperSlot? conversationStepper;

  /// Opens global search from the header.
  final VoidCallback? onSearch;

  /// Opens the conversation inbox above the channel sections.
  final VoidCallback? onInbox;

  /// Builds the invite destination opened from the community sheet.
  final WidgetBuilder? communityInvitePageBuilder;

  /// The workspace's Home menu can open the shared community switcher.
  final ValueNotifier<VoidCallback?>? communitySwitcherAction;

  /// The visible Home avatar to use for the community-switcher flight, read
  /// when the flight starts so it follows the selected tab.
  final GlobalKey? Function()? communityAvatarDestination;

  /// Reports Settings route progress so its foreground and Home's background
  /// render from the same timeline.
  final ValueChanged<double> onSettingsTransitionProgress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Resolve permissions before the community menu is opened.
    if (communityInvitePageBuilder != null) {
      ref.watch(currentCommunityRoleProvider);
    }
    // The page needs only the list's load and error status; the body watches
    // the list itself, so a live message does not rebuild the page chrome.
    ref.watch(
      channelsProvider.select((a) => (a.asData != null, a.hasError, a.error)),
    );
    final channelsAsync = ref.read(channelsProvider);
    final sessionState = ref.watch(relaySessionProvider);
    // The signing key is known before any profile loads; a fresh join has none.
    final currentPubkey = ref.watch(currentPubkeyProvider);
    final messages = messagesActionsBuilder != null;
    final headerTitleStyle = context.textTheme.titleMedium?.copyWith(
      fontSize: messages ? 17 : 22,
      fontWeight: FontWeight.w600,
      color: navigationPrimaryForeground(context),
    );
    final iosMessages = messages && defaultTargetPlatform == TargetPlatform.iOS;
    final androidMessages =
        messages && defaultTargetPlatform == TargetPlatform.android;
    final strip =
        DuoToolbarScope.maybeStripOf(context) ?? FoldGeometry.of(context).strip;
    final scrollingMessagesFilters =
        (iosMessages && (strip != null || usesPhoneHomeToolbar(context))) ||
        (androidMessages &&
            strip == null &&
            MediaQuery.sizeOf(context).shortestSide < 600 &&
            !DuoToolbarScope.besideConversationOf(context));
    final largeMessagesTitle = iosMessages && !scrollingMessagesFilters;
    final duoPins = iosMessages && strip != null && soloSliver != null;
    final androidTitle = androidMessages && !scrollingMessagesFilters;
    // Beside a conversation, the list pane is too narrow for the title to
    // collapse into the controls' row, so the big title stays as it is at
    // rest while the list scrolls under it.
    final fixedTitle =
        androidTitle && DuoToolbarScope.besideConversationOf(context);
    final expandedTitleStyle = context.textTheme.headlineLarge?.copyWith(
      fontWeight: FontWeight.w700,
      color: context.colors.onSurface,
    );
    final expandedTitleHeight = androidTitle
        ? MediaQuery.textScalerOf(
                    context,
                  ).scale(expandedTitleStyle?.fontSize ?? 32) *
                  (expandedTitleStyle?.height ?? 1.25) +
              Grid.xs
        : 0.0;
    // On phones and iOS Duo the chip row belongs to the scrolling inventory.
    final chipsHeight = messages ? topLevelFilterRowHeight(context) : 0.0;
    final headerBottomPadding =
        (messages ? 0.0 : _kTopSectionBottomPadding) +
        (largeMessagesTitle ? 2 * Grid.quarter : 0);
    final topSectionHeight = scrollingMessagesFilters
        ? phoneFilterToolbarHeight(context) + chipsHeight
        : frostedAppBarHeight(
            context,
            titleStyle: headerTitleStyle,
            bottomHeight:
                headerBottomPadding + expandedTitleHeight + chipsHeight,
            useNativeNavigation: !messages || largeMessagesTitle,
            nativeLargeTitle: largeMessagesTitle,
            alignWithStatusRegion: messages,
          );
    // Center the phone chips between the toolbar and first heading.
    // The chip row includes 8pt on each side and the heading adds 4pt.
    const firstSectionPadding = Grid.xs;
    // A sheet's dim barrier can't composite over Home's native soft edge, so
    // use the Flutter backdrop while another route covers this page.
    final headerNativeSuppressed = useValueNotifier(false);
    final routeCurrent = useValueNotifier(true);
    final communityAvatarKey = useMemoized(GlobalKey.new);
    final nativeCommunityAvatarBounds = useRef<Rect?>(null);
    final optionsKey = useMemoized(GlobalKey.new);
    final headerKey = useMemoized(GlobalKey.new);
    final nativeHeaderReady = useRef(false);
    final bodyReady = useRef(false);
    final communityFlightActive = useState(false);
    final channelsScrollController = useScrollController();
    useScrollToTopOn(tabReselection, channelsScrollController);
    // Scroll updates belong to the header, not the channel inventory below it.
    final listDepth = useValueNotifier(0.0);
    final headerFrost = useValueNotifier(0.0);
    useEffect(() {
      void updateHeaderFrost() {
        if (!channelsScrollController.hasClients) return;
        final position = channelsScrollController.position;
        final depth = max(0.0, position.pixels);
        listDepth.value = depth;
        final next =
            (depth /
                    (androidTitle
                        ? expandedTitleHeight
                        : _kHeaderFrostScrollDistance))
                .clamp(0.0, 1.0);
        // Skip tiny changes, but always land on the ends: at 1 the header
        // takes over drawing the title.
        if ((headerFrost.value - next).abs() > 0.001 ||
            (next != headerFrost.value && (next == 0 || next == 1))) {
          headerFrost.value = next;
        }
      }

      channelsScrollController.addListener(updateHeaderFrost);
      return () => channelsScrollController.removeListener(updateHeaderFrost);
    }, [channelsScrollController, expandedTitleHeight, androidTitle]);

    // Cache the last successfully loaded channels so the UI never flashes
    // back to a loading state when the provider rebuilds (e.g. reconnect).
    // Clear the cache on community switch so we show a full loader instead of
    // stale channels from the previous community. unwrapPrevious() ensures the
    // selector sees null during loading (not the previous community's ID).
    final activeCommunityId = ref.watch(
      activeCommunityProvider.select((v) => v.unwrapPrevious().value?.id),
    );
    // Each community starts on All: its projects and favorites are its own.
    final quick = useValueNotifier(_QuickFilter.all, [activeCommunityId]);
    final quickProject = useValueNotifier<String?>(null, [activeCommunityId]);
    final cachedChannels = useRef<List<Channel>?>(null);
    final lastCommunityId = useRef<String?>(null);
    if (lastCommunityId.value != activeCommunityId) {
      cachedChannels.value = null;
      lastCommunityId.value = activeCommunityId;
    }
    if (channelsAsync.asData?.value case final data?) {
      cachedChannels.value = data;
    }
    final channels = cachedChannels.value;
    Future<void> openChannel(Channel channel) async {
      if (!context.mounted) return;
      await openConversation(
        context,
        ConversationTarget(
          channel: channel,
          placement: ChannelRoutePlacement.ordinary,
        ),
      );
    }

    // Only surface fetch errors while the relay is stably connected. During a
    // reconnect the session owns recovery, so a cancelled in-flight query must
    // not turn into a manual Retry page.
    final showError = useState(false);
    final hasError = channelsAsync.hasError && channels == null;
    final canSurfaceError =
        hasError &&
        sessionState.status != SessionStatus.connecting &&
        sessionState.status != SessionStatus.reconnecting;
    useEffect(() {
      if (!canSurfaceError) {
        showError.value = false;
        return null;
      }
      final timer = Timer(const Duration(seconds: 2), () {
        showError.value = true;
      });
      return timer.cancel;
    }, [canSurfaceError]);

    Rect? measureCommunityAvatar() {
      if (!messages && defaultTargetPlatform == TargetPlatform.iOS) {
        final header = headerKey.currentContext?.findRenderObject();
        final bounds = nativeCommunityAvatarBounds.value;
        return header is RenderBox && bounds != null
            ? MatrixUtils.transformRect(header.getTransformTo(null), bounds)
            : null;
      }
      final avatar = (communityAvatarDestination?.call() ?? communityAvatarKey)
          .currentContext
          ?.findRenderObject();
      return avatar is RenderBox && avatar.hasSize
          ? MatrixUtils.transformRect(
              avatar.getTransformTo(null),
              // The menu keeps a larger touch target around its 36dp avatar.
              messages
                  ? Rect.fromCenter(
                      center: avatar.size.center(Offset.zero),
                      width: 36,
                      height: 36,
                    )
                  : Offset.zero & avatar.size,
            )
          : null;
    }

    Future<Rect?> prepareCommunityLanding() async {
      // The list snapshot precedes unread history and DM profile hydration.
      // Both can still change weight, labels, and sorting behind the picker.
      // A restored list is already usable offline. Refresh its unread state
      // and participant profiles behind the page instead of gating navigation.
      if (!ref.read(channelsProvider.notifier).hasCachedSnapshot) {
        final channels = ref.read(channelsProvider).requireValue;
        final dmPubkeys = {
          for (final channel in channels)
            if (channel.isMember && !channel.isArchived && channel.isDm)
              ...channel.participantPubkeys,
        };
        await Future.wait([
          ref.read(channelsProvider.notifier).waitForUnreadCatchUp(),
          if (dmPubkeys.isNotEmpty)
            ref.read(userCacheProvider.notifier).preload(dmPubkeys.toList()),
        ]);
      }
      if (!context.mounted || !communityFlightActive.value) return null;
      // Settle Home's scale and scroll while the loading backdrop is opaque.
      onSettingsTransitionProgress(0);
      if (channelsScrollController.hasClients) {
        channelsScrollController.jumpTo(
          channelsScrollController.position.minScrollExtent,
        );
      }
      Rect? previous;
      var stableFrames = 0;
      while (context.mounted && communityFlightActive.value) {
        await WidgetsBinding.instance.endOfFrame;
        if (!context.mounted) return null;
        final ready =
            communityAvatarDestination?.call() != null ||
            (ref.read(_communityContentReadyProvider).value == true &&
                bodyReady.value &&
                (messages ||
                    defaultTargetPlatform != TargetPlatform.iOS ||
                    nativeHeaderReady.value));
        final bounds = ready ? measureCommunityAvatar() : null;
        stableFrames = ready && bounds == previous ? stableFrames + 1 : 0;
        previous = bounds;
        if (ready && stableFrames >= 2) return bounds;
      }
      return null;
    }

    final arrivingCommunity = ref.watch(pairedCommunityLandingProvider);
    useEffect(() {
      if (arrivingCommunity == null) return null;
      var cancelled = false;
      Future<void> revealPairedCommunity() async {
        // Add-community pairing is a pushed route. Let it finish dismissing
        // before placing the loading surface above the destination Home page.
        do {
          await WidgetsBinding.instance.endOfFrame;
          if (cancelled || !context.mounted) return;
        } while (!routeCurrent.value);
        if (ref.read(pairedCommunityLandingProvider)?.id !=
            arrivingCommunity.id) {
          return;
        }
        ref.read(pairedCommunityLandingProvider.notifier).clear();
        communityFlightActive.value = true;
        final completedPairing = ref.read(pairingProvider);
        final navigator = Navigator.of(context, rootNavigator: true);
        await navigator.push<void>(
          PageRouteBuilder<void>(
            opaque: false,
            transitionDuration: Duration.zero,
            reverseTransitionDuration: Duration.zero,
            pageBuilder: (_, _, _) => CommunitySwitcherPage(
              arrivingCommunity: arrivingCommunity,
              destination: measureCommunityAvatar(),
              prepareLanding: prepareCommunityLanding,
              onFlightChanged: (flying) {
                if (context.mounted) communityFlightActive.value = flying;
              },
              onTransitionProgress: onSettingsTransitionProgress,
            ),
          ),
        );
        if (context.mounted) {
          communityFlightActive.value = false;
          if (completedPairing.status == PairingStatus.success &&
              identical(ref.read(pairingProvider), completedPairing)) {
            ref.read(pairingProvider.notifier).reset();
          }
        }
      }

      unawaited(revealPairedCommunity());
      return () => cancelled = true;
    }, [arrivingCommunity]);

    void openCommunityGrid() {
      if (!context.mounted) return;
      ref.invalidate(communityIconProvider);
      final destination = measureCommunityAvatar();
      late final _CommunitySwitcherRoute route;
      route = _CommunitySwitcherRoute(
        onTransitionProgress: onSettingsTransitionProgress,
        builder: (_) => CommunitySwitcherPage(
          destination: destination,
          prepareLanding: prepareCommunityLanding,
          onFlightChanged: (flying) {
            route.flying = flying;
            communityFlightActive.value = flying;
          },
          onTransitionProgress: onSettingsTransitionProgress,
        ),
      );
      Navigator.of(context).push(route).whenComplete(() {
        if (context.mounted) communityFlightActive.value = false;
      });
    }

    useEffect(() {
      communitySwitcherAction?.value = openCommunityGrid;
      return null;
    });

    final showImportedCommunities = ref.watch(communityGridLandingProvider);
    useEffect(() {
      if (!showImportedCommunities) return null;
      var cancelled = false;
      Future<void> revealImportedCommunities() async {
        // Let the hosted sheet and pushed Add route finish dismissing first.
        do {
          await WidgetsBinding.instance.endOfFrame;
          if (cancelled || !context.mounted) return;
        } while (!routeCurrent.value);
        if (!ref.read(communityGridLandingProvider)) return;
        ref.read(communityGridLandingProvider.notifier).clear();
        openCommunityGrid();
      }

      unawaited(revealImportedCommunities());
      return () => cancelled = true;
    }, [showImportedCommunities]);

    void openCommunitySwitcher() {
      // Freeze the menu shape for this presentation. If a cold permission
      // lookup is still pending, the next opening uses its resolved result.
      final role = ref.read(currentCommunityRoleProvider).unwrapPrevious();
      final canInvite = role.hasError || canManageCommunityInvites(role.value);
      unawaited(HapticFeedback.selectionClick());
      if (OrganizationEnvironment.enabled &&
          (!canInvite || communityInvitePageBuilder == null)) {
        Navigator.of(
          context,
          rootNavigator: true,
        ).push(MaterialPageRoute<void>(builder: settingsPageBuilder));
        return;
      }
      Widget menu(BuildContext _) => _CommunityMenuSheet(
        canInvite: canInvite,
        onSwitchCommunity: openCommunityGrid,
        invitePageBuilder: communityInvitePageBuilder,
      );
      final window = MediaQueryData.fromView(View.of(context));
      final bounded =
          defaultTargetPlatform == TargetPlatform.iOS &&
          window.size.shortestSide >= 600;
      showBuzzModalBottomSheet<void>(
        context: context,
        useRootNavigator: true,
        useDuoFullWidth: !bounded,
        constraints: bounded ? const BoxConstraints(maxWidth: 480) : null,
        showCloseButton: false,
        showDragHandle: true,
        builder: menu,
      );
    }

    final activeCommunity = ref
        .watch(activeCommunityProvider)
        .unwrapPrevious()
        .value;
    final communityRelay = activeCommunity?.relayUrl;
    final communityAvatar = communityRelay == null
        ? null
        : ref.watch(communityIconPresentationProvider(communityRelay));
    final communityName = activeCommunity?.name.trim() ?? '';
    final topSectionGradient = context.appColors.topSectionGradient;
    final usesPinnedGradient = topSectionGradient != null;
    Future<void> openCreateAction(_QuickAction action) async {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
        Channel? channel;
        try {
          if (action == _QuickAction.createChannel) {
            final actions = ref.read(channelActionsProvider);
            channel = await IosCreateChannelSheet.present(
              context: context,
              onCreate:
                  ({
                    required name,
                    required description,
                    required visibility,
                    required ttlSeconds,
                  }) => actions.createChannel(
                    name: name,
                    description: description,
                    visibility: visibility,
                    channelType: 'stream',
                    ttlSeconds: ttlSeconds,
                  ),
            );
          } else {
            channel = await showGeneralDialog<Channel>(
              context: context,
              barrierColor: Colors.transparent,
              transitionDuration: Duration.zero,
              pageBuilder: (_, _, _) => _NewDirectMessageSheet(
                currentPubkey: currentPubkey,
                nativePresentation: true,
              ),
            );
          }
          if (channel != null && context.mounted) await openChannel(channel);
        } on PlatformException catch (error) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showFeedbackSnackBar(
              SnackBar(
                content: Text(error.message ?? 'Couldn’t open the form'),
              ),
              kind: ToastKind.error,
            );
          }
        }
        return;
      }
      final channel = await showBuzzModalBottomSheet<Channel>(
        context: context,
        showCloseButton: false,
        constraints: _quickActionSheetConstraints(context),
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => SizedBox(
          height: double.infinity,
          child: action == _QuickAction.createChannel
              ? const _CreateChannelSheet()
              : _NewDirectMessageSheet(currentPubkey: currentPubkey),
        ),
      );
      if (channel != null && context.mounted) await openChannel(channel);
    }

    Future<void> openCreateMenu() async {
      final action = await showBuzzModalBottomSheet<_QuickAction>(
        context: context,
        title: 'Create',
        builder: (sheetContext) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: Grid.gutter),
          child: SheetActionSection(
            children: [
              ListTile(
                leading: const AppListRowIcon(BuzzIcons.hash),
                title: const Text('New channel'),
                onTap: () =>
                    Navigator.pop(sheetContext, _QuickAction.createChannel),
              ),
              ListTile(
                leading: const AppListRowIcon(BuzzIcons.messageSquare),
                title: const Text('New DM'),
                onTap: () => Navigator.pop(sheetContext, _QuickAction.newDm),
              ),
            ],
          ),
        ),
      );
      if (action == null || !context.mounted) return;
      await openCreateAction(action);
    }

    useEffect(() {
      var active = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!active) return;
        newChannelAction?.value = () =>
            openCreateAction(_QuickAction.createChannel);
        newDmAction?.value = () => openCreateAction(_QuickAction.newDm);
      });
      return () => active = false;
    }, [newChannelAction, newDmAction, currentPubkey]);

    void displayOptions() =>
        showMessagesDisplayOptions(optionsKey.currentContext ?? context);
    final page = ValueListenableBuilder(
      valueListenable: headerFrost,
      // Retain the inventory during header animation. List updates rebuild
      // only this body; parent updates still construct a fresh one.
      child: Consumer(
        child: scrollingMessagesFilters
            ? Padding(
                padding: EdgeInsets.only(
                  top: topSectionHeight - chipsHeight + phoneFilterTopGap,
                  left: duoPins ? duoContentInsetsOf(context).left : 0,
                  right: duoPins ? duoContentInsetsOf(context).right : 0,
                ),
                child: SizedBox(
                  width: double.infinity,
                  height: chipsHeight,
                  child: _MessagesQuickFilters(
                    includeSolo: soloSliver != null,
                    quick: quick,
                    project: quickProject,
                  ),
                ),
              )
            : null,
        builder: (context, bodyRef, filters) {
          final live = bodyRef.watch(channelsProvider);
          if (live.asData?.value case final data?) {
            cachedChannels.value = data;
          }
          return _ChannelsBody(
            duoPins: duoPins,
            optionsKey: messages ? optionsKey : null,
            quick: quick,
            quickProject: quickProject,
            soloSliver: soloSliver,
            onInbox: onInbox,
            onReadyChanged: (ready) => bodyReady.value = ready,
            channels: cachedChannels.value,
            channelsAsync: live,
            showError: showError.value,
            sessionStatus: sessionState.status,
            currentPubkey: currentPubkey,
            clipUnderHeader: fixedTitle,
            scrollingFilters: filters,
            topSectionHeight:
                topSectionHeight +
                (scrollingMessagesFilters ? firstSectionPadding : 0),
            usesPinnedGradient: usesPinnedGradient,
            scrollController: channelsScrollController,
            onRefresh: () async {
              // Restart the reader for Solo chat and project placement.
              if (soloSliver != null) ref.invalidate(meGroupsProvider);
              // The reader's group mentions too, on their own.
              refreshGroupRead(ref);
              await Future.wait([
                ref.read(channelsProvider.notifier).refresh(),
                if (ref.read(channelFilterProvider) case final manager?)
                  manager.refresh(),
              ]);
            },
            unreadsPageBuilder: unreadsPageBuilder,
            onSelectChannel: openChannel,
            stepper: conversationStepper,
          );
        },
      ),
      builder: (context, frostProgress, child) {
        // How far the big title has collapsed into the header's row.
        final titleProgress = fixedTitle ? 0.0 : frostProgress;
        final risingTitleStyle = TextStyle.lerp(
          expandedTitleStyle,
          headerTitleStyle,
          titleProgress,
        );
        final textScaler = MediaQuery.textScalerOf(context);
        return FrostedScaffold(
          extendBodyUnderRail:
              duoPins &&
              channels != null &&
              !(showError.value && channelsAsync.hasError),
          navigationScrollOffset: largeMessagesTitle ? listDepth : null,
          backgroundColor: usesPinnedGradient
              ? Colors.transparent
              : context.colors.surface,
          backgroundGradient: topSectionGradient,
          appBar: FrostedAppBar(
            key: headerKey,
            onNativeReadyChanged: (ready) => nativeHeaderReady.value = ready,
            // Android phones omit the visual title but still announce the page.
            nativeTitle:
                androidMessages || (messages && !scrollingMessagesFilters)
                ? 'Messages'
                : '',
            prefersSoftTopEdge: scrollingMessagesFilters,
            nativeLargeTitleWithActions: largeMessagesTitle,
            useNativeNavigation: !messages || largeMessagesTitle,
            nativeLargeTitle: largeMessagesTitle,
            alignWithStatusRegion: messages,
            nativeViewSuppressed: headerNativeSuppressed,
            nativeLeading: messages
                ? null
                : IosNavigationAction(
                    label: 'Community settings',
                    onAvatarBoundsChanged: (bounds) {
                      final header = headerKey.currentContext
                          ?.findRenderObject();
                      if (header is RenderBox) {
                        // Store native coordinates, then apply the current Home transform
                        // when measuring the destination immediately before departure.
                        nativeCommunityAvatarBounds.value =
                            header.globalToLocal(bounds.topLeft) & bounds.size;
                      }
                    },
                    avatarHidden: communityFlightActive.value,
                    avatarIdentity: activeCommunity?.id,
                    symbol: 'building.2.crop.circle',
                    imageUrl: communityAvatar,
                    avatarInitial: communityName.isEmpty
                        ? '?'
                        : communityName.substring(0, 1).toUpperCase(),
                    onPressed: openCommunitySwitcher,
                  ),
            nativeActions: messages
                ? const []
                : [
                    if (onSearch != null)
                      IosNavigationAction(
                        label: 'Search',
                        symbol: 'magnifyingglass',
                        icon: BuzzIcons.search300,
                        onPressed: onSearch,
                      ),
                    IosNavigationAction(
                      label: 'Create',
                      symbol: 'plus',
                      icon: BuzzIcons.plus,
                      children: [
                        IosNavigationAction(
                          label: 'New channel',
                          symbol: 'number',
                          onPressed: () =>
                              openCreateAction(_QuickAction.createChannel),
                        ),
                        IosNavigationAction(
                          label: 'New DM',
                          symbol: 'bubble.left',
                          onPressed: () => openCreateAction(_QuickAction.newDm),
                        ),
                      ],
                    ),
                  ],
            horizontalInset:
                messages || defaultTargetPlatform == TargetPlatform.android
                ? Grid.gutter
                : _kTopSectionInset,
            // Let the full Buzz gradient show at rest. Once the list begins to
            // move beneath this row, build up blur over the first 64dp of scroll
            // without adding the usual white frosted wash. The Buzz list is
            // transparent, so the blurred pixels remain a continuation of the
            // pinned gradient instead of turning into a white header.
            // A big title that stays has nothing scrolling under it: the
            // list is clipped at the chips, so the header needs no surface
            // and looks as it does at rest.
            frosted:
                !fixedTitle &&
                (messages || !usesPinnedGradient || frostProgress > 0),
            alwaysFrosted: messages && !fixedTitle && !scrollingMessagesFilters,
            leading: messages
                ? messagesLeadingBuilder?.call(
                    openCommunityGrid,
                    communityAvatarKey,
                  )
                : _CommunityIndicator(
                    onTap: openCommunitySwitcher,
                    avatarKey: communityAvatarKey,
                    hidden: communityFlightActive.value,
                  ),
            centerTitle: messages,
            titleStyle: headerTitleStyle,

            automaticallyImplyLeading: !messages,
            title:
                messages &&
                    !scrollingMessagesFilters &&
                    (!androidTitle || titleProgress == 1)
                ? Text('Messages', style: headerTitleStyle)
                : null,
            collapsingTitle: androidTitle && titleProgress < 1
                ? FrostedCollapsingTitle(
                    progress: titleProgress,
                    restHeight: expandedTitleHeight,
                    // Shrinks to fit its room, but no smaller than the
                    // header's title, which it becomes at the end. A title
                    // that stays big shrinks as far as its pane needs. The
                    // ratio uses rendered sizes, since nonlinear text scaling
                    // grows small sizes more than large ones.
                    minScale: fixedTitle
                        ? 0
                        : min(
                            1.0,
                            textScaler.scale(headerTitleStyle?.fontSize ?? 17) /
                                textScaler.scale(
                                  risingTitleStyle?.fontSize ?? 17,
                                ),
                          ),
                    child: IgnorePointer(
                      child: Semantics(
                        namesRoute: true,
                        headingLevel: 1,
                        header: true,
                        child: Text(
                          'Messages',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: risingTitleStyle,
                        ),
                      ),
                    ),
                  )
                : null,
            actions: messages
                ? [
                    // Display options sit left of the header's other actions,
                    // so Search keeps the far edge it has on every tab.
                    _MessagesOptionsButton(onPressed: displayOptions),
                    ...switch (messagesActionsBuilder?.call(
                          openCommunityGrid,
                          communityAvatarKey,
                        ) ??
                        const <Widget>[]) {
                      final rest when rest.isNotEmpty => [
                        SizedBox(
                          width: scrollingMessagesFilters ? Grid.xxs : Grid.xs,
                        ),
                        ...rest,
                      ],
                      _ => const <Widget>[],
                    },
                  ]
                : [
                    if (onSearch != null)
                      NavigationIconButton(
                        icon: IosGlassNavigationIcon.search,
                        materialIcon: BuzzIcons.search300,
                        semanticLabel: 'Search',
                        onPressed: onSearch,
                      ),
                    NavigationIconButton(
                      icon: IosGlassNavigationIcon.plus,
                      materialIcon: BuzzIcons.plus,
                      semanticLabel: 'Create',
                      onPressed: openCreateMenu,
                    ),
                  ],
            bottomHeight:
                headerBottomPadding +
                expandedTitleHeight * (1 - titleProgress) +
                (scrollingMessagesFilters ? 0 : chipsHeight),
            bottom: scrollingMessagesFilters
                ? null
                : messages
                ? Padding(
                    padding: EdgeInsets.only(
                      top: expandedTitleHeight * (1 - titleProgress),
                    ),
                    child: topLevelPageHeaderBottom(
                      context,
                      filters: _MessagesQuickFilters(
                        includeSolo: soloSliver != null,
                        quick: quick,
                        project: quickProject,
                      ),
                    ),
                  )
                : const SizedBox.expand(),
            seeThrough: true,
          ),
          body: child!,
        );
      },
    );
    return _RouteCurrencySync(
      current: routeCurrent,
      nativeSuppressed: headerNativeSuppressed,
      suppressesNative: messages,
      child: page,
    );
  }
}

/// Mirrors whether this page's route is current into [current], and into
/// [nativeSuppressed] when [suppressesNative] is set.
///
/// Only this leaf depends on the route, so a route or sheet opening above Home
/// rebuilds it and the header listening to [nativeSuppressed], not the channel
/// inventory. The header is a descendant, so it updates in the same frame.
class _RouteCurrencySync extends HookWidget {
  const _RouteCurrencySync({
    required this.current,
    required this.nativeSuppressed,
    required this.suppressesNative,
    required this.child,
  });

  final ValueNotifier<bool> current;
  final ValueNotifier<bool> nativeSuppressed;
  final bool suppressesNative;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isCurrent = ModalRoute.isCurrentOf(context) ?? true;
    current.value = isCurrent;
    final nativeVisible = useNativeRouteControlsVisible(context);
    nativeSuppressed.value = suppressesNative && !nativeVisible;
    return child;
  }
}

/// Scale-and-fade route retained for the community switcher.
class _CommunitySurfaceRoute extends PageRouteBuilder<void> {
  _CommunitySurfaceRoute({
    required WidgetBuilder builder,
    required this.onTransitionProgress,
    bool? opaque,
  }) : super(
         pageBuilder: (context, animation, secondaryAnimation) =>
             builder(context),
         transitionsBuilder: _buildSettingsTransition,
         // Stop compositing Home's UIKit controls once Settings has settled.
         // Opaque routes still paint the previous page during both transitions.
         opaque: opaque ?? defaultTargetPlatform == TargetPlatform.iOS,
         allowSnapshotting: false,
         transitionDuration: const Duration(milliseconds: 150),
         reverseTransitionDuration: const Duration(milliseconds: 150),
       );

  final ValueChanged<double> onTransitionProgress;

  Animation<double>? _progressAnimation;
  bool _hasStartedForwardTransition = false;

  @override
  void install() {
    super.install();
    _progressAnimation = animation?..addListener(_reportProgress);
  }

  void _reportProgress() {
    final progressAnimation = _progressAnimation;
    if (progressAnimation == null) return;

    // ProxyAnimation briefly exposes the previous completed value while the
    // route installs its new controller. Ignore that handoff notification and
    // begin reporting only once the route is genuinely moving forward.
    if (!_hasStartedForwardTransition) {
      if (progressAnimation.status != AnimationStatus.forward) return;
      _hasStartedForwardTransition = true;
    }
    onTransitionProgress(progressAnimation.value);
  }

  @override
  void dispose() {
    _progressAnimation?.removeListener(_reportProgress);
    super.dispose();
  }

  static Widget _buildSettingsTransition(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child;

    final motion = CurvedAnimation(
      parent: animation,
      // Keep the complete page on one timeline. A gentler forward ease keeps
      // the entrance visible without letting scale finish ahead of opacity;
      // the existing reverse curve preserves the exit motion.
      curve: Curves.easeOutQuad,
      reverseCurve: Curves.easeOutCubic,
    );
    return FadeTransition(
      key: const ValueKey('settings-transition-opacity'),
      opacity: motion,
      child: RepaintBoundary(
        key: const ValueKey('settings-transition-layer'),
        child: ScaleTransition(
          key: const ValueKey('settings-transition-scale'),
          scale: Tween<double>(begin: 1.04, end: 1).animate(motion),
          alignment: Alignment.center,
          child: child,
        ),
      ),
    );
  }
}

BoxConstraints _quickActionSheetConstraints(BuildContext context) {
  final mediaQuery = MediaQuery.of(context);
  return BoxConstraints(
    maxHeight: mediaQuery.size.height - mediaQuery.viewPadding.top,
  );
}
