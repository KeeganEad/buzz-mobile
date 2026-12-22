import '../../shared/widgets/agent_artwork_panel.dart';
import 'profile_sheet_layout.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import '../../shared/widgets/profile_action_chip.dart';
import '../../shared/widgets/adaptive_conversation_pane.dart';
import '../../shared/widgets/app_list_card.dart';

import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart' show ProviderListenable;
import 'package:buzz/shared/theme/buzz_icons.dart';

import '../../shared/animated_avatar.dart';
import '../../shared/widgets/buzz_toast.dart';
import '../../shared/identity_names/identity_names.dart';
import '../../shared/identity_names/identity_names_provider.dart';
import '../../shared/relay/relay.dart';
import '../../shared/hosted/organization_environment.dart';
import '../../shared/hosted/hosted_environment.dart';
import '../../shared/theme/theme.dart';
import '../../shared/utils/string_utils.dart';
import '../../shared/widgets/avatar_shape.dart';
import '../../shared/widgets/avatar_image.dart';
import '../../shared/verified_profiles/verified_profile_directory.dart';
import '../../shared/widgets/modal_presentation.dart';
import '../../shared/widgets/native_profile_sheet.dart';
import '../../shared/widgets/progressive_animated_avatar.dart';
import '../channels/channel.dart';
import '../channels/channel_detail_page.dart';
import '../channels/channel_management_provider.dart';
import '../channels/message_content.dart';
import 'presence_cache_provider.dart';
import 'set_status_sheet.dart';
import 'profile_edit_page.dart';
import 'profile_artwork_theme.dart';
import 'profile_details.dart';
import '../../shared/profile/user_cache_provider.dart';
import 'user_status_cache_provider.dart';
import 'status_mention.dart';

part 'user_profile_sheet/thought_bubble.dart';
part 'user_profile_sheet/status_ticker.dart';

/// Show a user profile bottom sheet for the given [pubkey].
///
/// Completes after the profile and any conversation opened from it close.
///
/// The sheet names [pubkey] as the opening surface did: within the live
/// comparison context [names] (for example a channel's members). Without it,
/// the identity is compared only with itself.
Future<void> showUserProfileSheet(
  BuildContext context,
  String? pubkey, {
  ({Rect rect, GlobalKey key, String? imageUrl})? avatarOrigin,
  ProfileLead? initialPerson,
  bool initiallyExpanded = false,
  ProviderListenable<IdentityNames>? names,
  WidgetBuilder? contextualActions,
  ProfileDetails details = const ProfileDetails(),
}) async {
  final rootNavigator = Navigator.of(context, rootNavigator: true);
  ProfileLead? current = initialPerson;
  var editRequested = false;
  Channel? channel;
  do {
    ProfileLead? next;
    TransitionRoute<dynamic>? closingRoute;
    final person = current;
    final expanded = person != null || initiallyExpanded;
    // UIKit can reject presentation after the first frame. Keep even a
    // completed lookup for the Flutter fallback, scoped to this person.
    final key = (person == null ? pubkey : person.pubkey)?.toLowerCase();
    Future<String?>? about;
    final newMentions = _mentionChanges(key);
    channel = await showBuzzModalBottomSheet<Channel>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: false,
      backgroundColor: utilitySurfaceThemeData(
        Theme.of(context),
      ).scaffoldBackgroundColor,
      showCloseButton: false,
      showRailCloseButton: true,
      detentCorners: true,
      nativeDuoProfile: true,
      avatarOrigin: person == null ? avatarOrigin : null,
      // ProfileSheetLayout insets the scroll content and paints to every edge.
      padHorizontal: false,
      padBottom: false,
      initiallyExpanded: expanded,
      builder: (sheetContext) => UserProfileSheet(
        pubkey: key,
        loadProfile: (ref, pk) => about ??= _loadProfile(ref, pk),
        newMentions: newMentions,
        rosterName: person?.name,
        initialAvatarUrl: person?.avatarUrl,
        sheetControls: true,
        initiallyExpanded: expanded,
        details: person == null ? details : const ProfileDetails(),
        names: person == null ? names : null,
        contextualActions: person == null ? contextualActions : null,
        onLead: (lead) {
          final route = ModalRoute.of(sheetContext);
          if (next != null || route?.isCurrent != true) return;
          next = lead;
          closingRoute = route;
          Navigator.of(sheetContext).pop();
        },
        onEditProfile: () {
          editRequested = true;
          Navigator.of(sheetContext).pop();
        },
      ),
    );
    if (next == null) break;
    await closingRoute?.completed;
    if (!context.mounted) return;
    current = next;
  } while (true);
  if (editRequested && rootNavigator.mounted) {
    await rootNavigator.push(
      MaterialPageRoute<void>(builder: (_) => const ProfileEditPage()),
    );
    return;
  }
  final conversation = channel;
  if (conversation == null || !context.mounted) return;
  if (!mayCoverConversation(context)) return;
  await Navigator.of(context).push(
    ConversationPageRoute<void>(
      builder: (_) => ChannelDetailPage(
        channel: conversation,
        placement: ChannelRoutePlacement.ordinary,
      ),
    ),
  );
}

Future<void> _openLead(BuildContext context, ProfileLead lead) =>
    showUserProfileSheet(context, lead.pubkey, initialPerson: lead);

Future<String?> _loadProfile(WidgetRef ref, String pk) {
  ref.read(userStatusCacheProvider.notifier).track([pk]);
  unawaited(ref.read(userCacheProvider.notifier).refreshMissingProfiles([pk]));
  return ref
      .read(relaySessionProvider.notifier)
      .fetchHistory(NostrFilters.profile(pk))
      .then<String?>((events) {
        if (events.isEmpty) return null;
        return ProfileData.fromEvent(events.first).about ?? '';
      })
      .catchError((_) => null);
}

// Fallback repeats the same ordered keys. Any change can expose a new
// profile for a retained mention, so retry every miss except the subject.
List<String> Function(Set<String>) _mentionChanges(String? subject) {
  var previous = <String>[];
  return (current) {
    final ordered = current.toList();
    if (listEquals(previous, ordered)) return const [];
    previous = ordered;
    return ordered.where((key) => key != subject).toList();
  };
}

class UserProfileSheet extends HookConsumerWidget {
  final String? pubkey;

  /// Shared by native presentation and its fallback for one opening.
  final Future<String?> Function(WidgetRef, String)? loadProfile;
  final List<String> Function(Set<String>)? newMentions;
  final String? rosterName;
  final bool sheetControls, initiallyExpanded;
  final VoidCallback? onEditProfile;
  final ValueChanged<ProfileLead>? onLead;
  final ProfileDetails details;

  /// Opens a conversation from an embedded profile without popping its pane.
  final ValueChanged<Channel>? onOpenChannel;

  /// Uses the available pane height instead of the modal sheet height cap.
  final bool embedded;

  /// Insets the profile controls while artwork fills the surrounding pane.
  final EdgeInsets contentPadding;

  /// Agent artwork treatment within the profile sheet.
  final bool agentPresentation;
  final String? initialAvatarUrl;
  final String? agentSubtitle;
  final Widget? agentSubtitleIcon;

  /// The opening surface's comparison context. The sheet watches it, so its
  /// title follows profile and context changes while it is open. The caller
  /// owns the context, so this sheet depends on no other feature's state.
  final ProviderListenable<IdentityNames>? names;

  /// Optional actions supplied by the opening surface, below the profile tiles.
  final WidgetBuilder? contextualActions;

  /// Optional action opposite the sheet close control.
  final Widget? headerLeading;

  /// Agent-specific content supplied by the owning surface.
  final WidgetBuilder? agentIdentity;
  final WidgetBuilder? agentSettings;

  /// Space before the primary profile actions.
  final double primaryActionsSpacing;

  /// Space between primary actions and caller-supplied actions.
  final double contextualActionsSpacing;

  const UserProfileSheet({
    super.key,
    required this.pubkey,
    this.rosterName,
    this.loadProfile,
    this.newMentions,
    this.sheetControls = false,
    this.initiallyExpanded = false,
    this.onEditProfile,
    this.onLead,
    this.details = const ProfileDetails(),
    this.onOpenChannel,
    this.embedded = false,
    this.contentPadding = EdgeInsets.zero,
    this.agentPresentation = false,
    this.initialAvatarUrl,
    this.agentSubtitle,
    this.agentSubtitleIcon,
    this.names,
    this.contextualActions,
    this.headerLeading,
    this.agentIdentity,
    this.agentSettings,
    this.primaryActionsSpacing = Grid.xs + Grid.half,
    this.contextualActionsSpacing = Grid.xs,
  });

  Color _offlineBadgeColor(BuildContext context) {
    final theme = Theme.of(context);
    final outline = theme.colorScheme.outline;
    return theme.brightness == Brightness.dark &&
            outline == theme.scaffoldBackgroundColor
        ? context.buzz.statusOffline
        : outline;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pk = pubkey?.toLowerCase();
    final currentPubkey = ref.watch(currentPubkeyProvider);

    // Watch cached profile, presence, and user status.
    final profile = pk == null
        ? null
        : ref.watch(userCacheProvider.select((cache) => cache[pk]));
    // A name only a background lookup cached still gets its verified name.
    final users = ref.read(userCacheProvider.notifier);
    if (pk != null && users.needsSeenTracking(pk)) users.trackSeen([pk]);
    final effectiveDetails = details.withSharedTimeZone(profile?.timeZone);
    final presenceMap = ref.watch(presentedPresenceProvider);
    final presence = presenceMap[pk];
    final statusCache = ref.watch(userStatusCacheProvider);
    final userStatus = statusCache[pk];

    // Fetch about from the user's kind:0 profile event.
    final aboutFuture = useMemoized(
      () => pk == null ? null : (loadProfile ?? _loadProfile)(ref, pk),
      [pk],
    );
    final mentions = useMemoized(() => newMentions ?? _mentionChanges(pk), [
      pk,
      newMentions,
    ]);
    final aboutSnapshot = useFuture(aboutFuture, preserveState: false);
    final about = aboutSnapshot.data ?? profile?.about ?? '';

    // Presence owns a release callback and must follow each mount.
    useEffect(() {
      if (pk == null) return null;
      return ref.read(presenceCacheProvider.notifier).track([pk]);
    }, [pk]);
    final photoOpen = useState(false);
    final hideHeaderPortrait = useState(false);
    final photoTransform = useTransformationController(keys: [photoOpen.value]);
    final swipeStart = useRef<Offset?>(null);
    final pointers = useMemoized(() => <int>{}, [photoOpen.value]);
    // The flight is fixed for this route. Detent changes belong to the layout.
    final flight = context
        .getInheritedWidgetOfExactType<NativeProfileSheet>()
        ?.avatarFlight;
    final localPortraitKey = useMemoized(GlobalKey.new);
    final portraitKey = flight?.portraitKey ?? localPortraitKey;

    final isAgent = agentPresentation || profile?.isAgent == true;
    final copied = useState(false);
    final isOpeningDirectMessage = useState(false);

    // Canonical npub for the copy action; null when [pubkey] is not a valid
    // identity, in which case the copy tile is disabled — an invalid key is
    // never placed on the clipboard.
    final relay = Uri.parse(
      ref.watch(relayConfigProvider.select((c) => c.baseUrl)),
    );
    final showPublicKey =
        !(OrganizationEnvironment.protects(relay) ||
            HostedEnvironment.requiresAuth(relay.host));
    final npub = showPublicKey && pk != null ? fullNpub(pk) : null;

    // Keep the opening surface's comparison context and qualified identity.
    final opener = names;
    final identityNames = pk == null
        ? null
        : opener != null
        ? ref.watch(opener)
        : watchIdentityNames(ref, {pk}, preloaded: {pk});
    final displayName = pk == null
        ? rosterName ?? '?'
        : identityNames!.labelFor(pk);
    final verified = ref.watch(
      verifiedProfilesProvider.select((all) => all[pk]),
    );
    final titleName = agentPresentation
        ? displayName
        : verified?.fullName ?? displayName;
    final avatarUrl = profilePortraitUrl(
      profile?.avatarUrl,
      profilePortraitUrl(initialAvatarUrl, effectiveDetails.directoryAvatarUrl),
    );
    final nip05 = profile?.nip05Handle?.trim();
    final initial =
        profile?.initial ??
        displayName.characters.firstOrNull?.toUpperCase() ??
        '?';

    final copyGeneration = useRef(0);

    Future<void> copyPublicKey() async {
      if (npub == null) return;
      await Clipboard.setData(ClipboardData(text: npub));
      if (!context.mounted) return;
      final generation = ++copyGeneration.value;
      copied.value = true;
      showBuzzToast(context, 'Public key copied', kind: ToastKind.success);
      unawaited(
        Future<void>.delayed(const Duration(seconds: 2), () {
          if (context.mounted && copyGeneration.value == generation) {
            copied.value = false;
          }
        }),
      );
    }

    Future<void> openDirectMessage() async {
      if (isOpeningDirectMessage.value) return;
      if (pk == null) {
        showBuzzToast(
          context,
          'No verified Buzz account found for this person',
        );
        return;
      }
      isOpeningDirectMessage.value = true;
      try {
        final channel = await ref
            .read(channelActionsProvider)
            .openDm(pubkeys: [pk], waitForChannelList: false);
        if (!context.mounted) return;
        if (onOpenChannel != null) {
          onOpenChannel!(channel);
        } else {
          Navigator.of(context).pop(channel);
        }
      } catch (_) {
        // Silently fail — user tapped but DM open failed.
        if (context.mounted) isOpeningDirectMessage.value = false;
      }
    }

    final presenceLabel = switch (presence) {
      'online' => 'Online',
      'away' => 'Away',
      'offline' => 'Offline',
      _ => 'Unknown',
    };
    final hasBadge = ['online', 'away', 'offline'].contains(presence);
    final status = [
      if (userStatus != null) userStatus.emoji,
      if (userStatus != null) userStatus.text,
    ].where((part) => part.trim().isNotEmpty).join(' ');
    if (status.isEmpty) mentions(const {});
    final appTheme = Theme.of(context);
    final statusFill = appTheme.brightness == Brightness.light
        ? Colors.white
        : appTheme.colorScheme.surface;
    Widget actionChip({
      required String label,
      required VoidCallback? onPressed,
    }) {
      final sampled = !isAgent && usesProfileSampling(appTheme.platform);
      final chip = ProfileActionChip(
        label: label,
        onPressed: onPressed,
        sampled: sampled,
        useThreeButtonWidth: appTheme.platform == TargetPlatform.iOS,
      );
      return sampled ? chip : Theme(data: appTheme, child: chip);
    }

    final edgeToEdgeRoster =
        !isAgent && Theme.of(context).platform == TargetPlatform.iOS;
    Widget portrait({required Widget child}) {
      final hidden = hideHeaderPortrait.value && avatarUrl != null;
      if (flight == null) return Opacity(opacity: hidden ? 0 : 1, child: child);
      return ValueListenableBuilder<bool>(
        valueListenable: flight,
        builder: (_, flying, child) =>
            Opacity(opacity: flying || hidden ? 0 : 1, child: child),
        child: child,
      );
    }

    return ProfileSheetLayout(
      avatarUrl: avatarUrl,
      agent: isAgent,
      embedded: embedded,
      sheetControls: sheetControls,
      initiallyExpanded: initiallyExpanded,
      leading: headerLeading,
      contentPadding: contentPadding,
      status: status.isEmpty
          ? null
          : Theme(
              data: appTheme,
              child: _ThoughtBubble(
                newMentions: mentions,
                text: status,
                color: statusFill,
                tags: userStatus!.renderTags,
              ),
            ),
      memberActions: !agentPresentation && contextualActions != null
          ? Builder(builder: contextualActions!)
          : null,
      hero: Builder(
        builder: (context) => Column(
          children: [
            SizedBox.square(
              key: portraitKey,
              dimension: edgeToEdgeRoster
                  ? teamPortraitSize
                  : profilePortraitSize,
              child: portrait(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    ClipPath(
                      clipper: hasBadge ? _StatusNotch(isAgent) : null,
                      child: _ProfileAvatar(
                        avatarUrl: avatarUrl,
                        initial: initial,
                        isAgent: isAgent,
                        onEnlarge: avatarUrl == null
                            ? null
                            : () {
                                hideHeaderPortrait.value = true;
                                photoOpen.value = true;
                              },
                      ),
                    ),
                    if (!hasBadge)
                      Semantics(
                        label: 'Presence: Unknown',
                        child: const SizedBox.shrink(),
                      ),
                    if (hasBadge)
                      Positioned(
                        right: 2,
                        bottom: 2,
                        child: Semantics(
                          label: 'Presence: $presenceLabel',
                          child: Container(
                            width: 20,
                            height: 20,
                            decoration: ShapeDecoration(
                              shape: avatarShape(isAgent: isAgent),
                              color: presence == 'online'
                                  ? context.appColors.success
                                  : presence == 'away'
                                  ? context.appColors.warning
                                  : _offlineBadgeColor(context),
                            ),
                          ),
                        ),
                      ),
                    if (status.isNotEmpty) ...[
                      for (final dot in [
                        (left: 5.0, top: -6.0, size: 13.0),
                        (left: 15.0, top: 7.0, size: 7.0),
                      ])
                        Positioned(
                          left: dot.left,
                          top: dot.top,
                          child: IgnorePointer(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: statusFill,
                                shape: BoxShape.circle,
                              ),
                              child: SizedBox.square(dimension: dot.size),
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Builder(
              builder: (context) => ProfileSectionLabel(
                label: titleName,
                opaqueTitle: !isAgent,
                center: true,
                textStyle: Theme.of(context).platform == TargetPlatform.iOS
                    ? context.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: context.colors.onSurface,
                      )
                    : context.textTheme.titleMedium,
              ),
            ),
            if (isAgent && about.isNotEmpty)
              ProfileSectionLabel(
                label: about,
                center: true,
                body: true,
                textStyle: context.textTheme.bodyMedium,
              ),
            if (!isAgent &&
                (effectiveDetails.city != null ||
                    effectiveDetails.timeZone != null))
              CompactProfileSummary(
                child: Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: ProfileHeaderClock(
                    city: effectiveDetails.city,
                    zoneName: effectiveDetails.timeZone,
                  ),
                ),
              ),
            SizedBox(height: edgeToEdgeRoster ? Grid.xs : Grid.xxs),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: Grid.xxs,
              runSpacing: Grid.xxs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (pk != null && pk == currentPubkey && !isAgent) ...[
                  actionChip(
                    label: 'Edit profile',
                    onPressed:
                        onEditProfile ??
                        () => Navigator.of(context, rootNavigator: true).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const ProfileEditPage(),
                          ),
                        ),
                  ),
                  actionChip(
                    label: status.isEmpty ? 'Set a status' : 'Update status',
                    onPressed: () =>
                        showSetStatusSheet(context, currentStatus: userStatus),
                  ),
                ] else if (rosterName != null ||
                    (pk != null && pk != currentPubkey))
                  actionChip(
                    label: isOpeningDirectMessage.value
                        ? 'Opening…'
                        : 'Message',
                    onPressed: isOpeningDirectMessage.value
                        ? null
                        : openDirectMessage,
                  ),
                if (agentPresentation && contextualActions != null)
                  Builder(builder: contextualActions!),
              ],
            ),
          ],
        ),
      ),
      body: Builder(
        builder: (context) => Padding(
          padding: EdgeInsets.fromLTRB(
            edgeToEdgeRoster ? 0 : 16,
            8,
            edgeToEdgeRoster ? 0 : 16,
            16,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (isAgent) ...[
                if (verified != null && verified.username.isNotEmpty)
                  AppListCard.sheet(
                    label: 'Username',
                    children: [Text(verified.username)],
                  ),
                if (nip05 != null && nip05.isNotEmpty)
                  AppListCard.sheet(label: 'NIP-05', children: [Text(nip05)]),
                if (agentIdentity != null) Builder(builder: agentIdentity!),
                if (showPublicKey)
                  AppListCard.sheet(
                    outlined: true,
                    label: 'Public key',
                    horizontalPadding: 0,
                    children: [
                      Semantics(
                        button: true,
                        enabled: npub != null,
                        label: copied.value
                            ? 'Copied public key'
                            : 'Copy public key',
                        value: npub,
                        liveRegion: true,
                        child: Tooltip(
                          message: 'Copy public key',
                          excludeFromSemantics: true,
                          child: InkWell(
                            onTap: npub == null ? null : copyPublicKey,
                            child: Padding(
                              padding: const EdgeInsets.all(Grid.xs),
                              child: ExcludeSemantics(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        npub == null
                                            ? 'Public key unavailable'
                                            : profilePublicKeyLabel(npub),
                                        style: context.textTheme.bodySmall,
                                      ),
                                    ),
                                    const SizedBox(width: Grid.xs),
                                    AnimatedSwitcher(
                                      duration: profileReduceMotion(context)
                                          ? Duration.zero
                                          : const Duration(milliseconds: 180),
                                      switchInCurve: Curves.easeOutCubic,
                                      switchOutCurve: Curves.easeInCubic,
                                      transitionBuilder: (child, animation) =>
                                          ScaleTransition(
                                            scale: animation,
                                            child: child,
                                          ),
                                      child: Icon(
                                        copied.value
                                            ? BuzzIcons.check
                                            : BuzzIcons.copy,
                                        key: ValueKey(copied.value),
                                        size: 18,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                if (agentSettings != null) Builder(builder: agentSettings!),
              ] else
                ProfileDetailsCards(
                  horizontalInset: edgeToEdgeRoster ? 16 : 0,
                  details: effectiveDetails,
                  about: about,
                  ldap: verified?.username,
                  username: verified?.username,
                  nip05: nip05,
                  avatarUrl: avatarUrl,
                  publicKey: showPublicKey && pk != null
                      ? npub ?? 'Unavailable'
                      : null,
                  onLead: onLead ?? (lead) => _openLead(context, lead),
                  onCopyKey: npub == null ? null : copyPublicKey,
                  copied: copied.value,
                ),
            ],
          ),
        ),
      ),
      portraitKey: portraitKey,
      photoOpen: photoOpen.value && avatarUrl != null,
      onPhotoBack: () => photoOpen.value = false,
      onPhotoClosed: () => hideHeaderPortrait.value = false,
      enlargedPhoto: avatarUrl == null
          ? null
          : AvatarClip(
              key: const ValueKey('enlarged-profile-portrait'),
              isAgent: isAgent,
              child: Listener(
                onPointerDown: (event) {
                  pointers.add(event.pointer);
                  swipeStart.value =
                      pointers.length == 1 &&
                          photoTransform.value.getMaxScaleOnAxis() <= 1.001
                      ? event.position
                      : null;
                },
                onPointerCancel: (event) {
                  pointers.remove(event.pointer);
                  swipeStart.value = null;
                },
                onPointerUp: (event) {
                  pointers.remove(event.pointer);
                  final start = swipeStart.value;
                  swipeStart.value = null;
                  if (start == null) return;
                  final delta = event.position - start;
                  if (delta.dy >= 40 && delta.dy > delta.dx.abs()) {
                    photoOpen.value = false;
                  }
                },
                child: InteractiveViewer(
                  transformationController: photoTransform,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      FittedBox(
                        child: SizedBox.square(
                          dimension: profilePortraitSize,
                          child: AvatarImageContent(
                            imageUrl:
                                parseAnimatedAvatarUrl(avatarUrl)?.posterUrl ??
                                avatarUrl,
                            preferThumbnail: true,
                            fallback: _AvatarFallback(initial: initial),
                          ),
                        ),
                      ),
                      _ProfileAvatar(
                        avatarUrl: avatarUrl,
                        initial: initial,
                        isAgent: isAgent,
                        transparentFallback: true,
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}

class _ProfileAvatar extends HookWidget {
  final String? avatarUrl;
  final String initial;
  final bool transparentFallback;
  final bool isAgent;

  final VoidCallback? onEnlarge;
  const _ProfileAvatar({
    this.onEnlarge,
    this.transparentFallback = false,
    required this.avatarUrl,
    required this.initial,
    required this.isAgent,
  });

  @override
  Widget build(BuildContext context) {
    final animatedAvatar = parseAnimatedAvatarUrl(avatarUrl);
    final stoppedAnimationUrl = useState<String?>(null);
    final isPlaying =
        animatedAvatar != null &&
        stoppedAnimationUrl.value != animatedAvatar.animationUrl;

    return AspectRatio(
      aspectRatio: 1,
      child: Semantics(
        button: animatedAvatar != null || onEnlarge != null,
        label: animatedAvatar != null
            ? (isPlaying ? 'Pause profile animation' : 'Play profile animation')
            : (onEnlarge != null ? 'Enlarge profile photo' : null),
        onLongPressHint: animatedAvatar != null && onEnlarge != null
            ? 'enlarge profile photo'
            : null,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: const ValueKey('selected-profile-avatar'),
            onLongPress: animatedAvatar == null ? null : onEnlarge,
            onTap: animatedAvatar == null
                ? onEnlarge
                : () => stoppedAnimationUrl.value =
                      stoppedAnimationUrl.value == animatedAvatar.animationUrl
                      ? null
                      : animatedAvatar.animationUrl,
            child: ExcludeSemantics(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final fallback = transparentFallback
                      ? const SizedBox.shrink()
                      : _AvatarFallback(initial: initial);
                  final avatar = isPlaying
                      ? ProgressiveAnimatedAvatar(
                          key: ValueKey(animatedAvatar.animationUrl),
                          descriptor: animatedAvatar,
                          fallback: fallback,
                        )
                      : AvatarImageContent(
                          imageUrl: animatedAvatar?.posterUrl ?? avatarUrl,
                          fallbackWhileLoading: true,
                          fallback: fallback,
                        );
                  return AvatarClip(
                    isAgent: isAgent,
                    child: !isAgent || !usesInsetAgentArtwork(avatarUrl)
                        ? avatar
                        : Transform.scale(
                            scale: animatedAvatarArtworkScale,
                            child: avatar,
                          ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AvatarFallback extends StatelessWidget {
  final String initial;

  const _AvatarFallback({required this.initial});

  @override
  Widget build(BuildContext context) {
    return Container(
      color: context.controlSurface,
      alignment: Alignment.center,
      child: Text(
        initial,
        style: context.textTheme.displayLarge?.copyWith(
          color: context.colors.onPrimaryContainer,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _StatusNotch extends CustomClipper<Path> {
  const _StatusNotch(this.isAgent);
  final bool isAgent;
  @override
  Path getClip(Size size) {
    if (!isAgent && size.width == teamPortraitSize) {
      final radius = size.width / 2;
      final portrait = size.center(Offset.zero);
      final badge = Offset(size.width - 12, size.height - 12);
      const notch = 16.0; // 10-point badge radius plus 6 points of clearance.
      const fillet = 5.0;
      // A fillet tangent to both circles has its centre on their offset circles.
      final delta = badge - portrait;
      final axis = delta / delta.distance;
      final inner = radius - fillet;
      const outer = notch + fillet;
      final along =
          (inner * inner - outer * outer + delta.distanceSquared) /
          (2 * delta.distance);
      final across = math.sqrt(inner * inner - along * along);
      final middle = portrait + axis * along;
      final normal = Offset(axis.dy, -axis.dx) * across;
      final upper = middle + normal;
      final lower = middle - normal;
      Offset onPortrait(Offset join) =>
          portrait + (join - portrait) * (radius / inner);
      Offset onNotch(Offset join) => badge + (join - badge) * (notch / outer);
      final start = onPortrait(lower);
      return Path()
        ..moveTo(start.dx, start.dy)
        ..arcToPoint(
          onPortrait(upper),
          radius: Radius.circular(radius),
          largeArc: true,
        )
        ..arcToPoint(onNotch(upper), radius: const Radius.circular(fillet))
        ..arcToPoint(
          onNotch(lower),
          radius: const Radius.circular(notch),
          clockwise: false,
        )
        ..arcToPoint(start, radius: const Radius.circular(fillet))
        ..close();
    }
    final outline = isAgent
        ? (Path()
            ..moveTo(39.909, 24.629)
            ..cubicTo(39.837, 26.228, 37.956, 26.169, 36.360, 26.064)
            ..cubicTo(35.660, 26.018, 34.877, 26, 34, 26)
            ..cubicTo(27.12, 26, 26, 27.12, 26, 34)
            ..cubicTo(26, 34.877, 26.018, 35.660, 26.064, 36.360)
            ..cubicTo(26.169, 37.956, 26.228, 39.837, 24.629, 39.909)
            ..cubicTo(23.216, 39.973, 21.676, 40, 20, 40)
            ..cubicTo(2.8, 40, 0, 37.2, 0, 20)
            ..cubicTo(0, 2.8, 2.8, 0, 20, 0)
            ..cubicTo(37.2, 0, 40, 2.8, 40, 20)
            ..cubicTo(40, 21.676, 39.973, 23.216, 39.909, 24.629)
            ..close())
        : (Path()
            ..moveTo(39.271, 25.349)
            ..cubicTo(38.844, 26.891, 36.913, 26.379, 35.335, 26.112)
            ..arcToPoint(
              const Offset(26.112, 35.335),
              radius: const Radius.circular(8),
              clockwise: false,
            )
            ..cubicTo(26.379, 36.913, 26.891, 38.844, 25.349, 39.271)
            ..arcToPoint(
              const Offset(39.271, 25.349),
              radius: const Radius.circular(20),
              largeArc: true,
            )
            ..close());
    return outline.transform(
      Matrix4.diagonal3Values(size.width / 40, size.height / 40, 1).storage,
    );
  }

  @override
  bool shouldReclip(_StatusNotch oldClipper) => oldClipper.isAgent != isAgent;
}
