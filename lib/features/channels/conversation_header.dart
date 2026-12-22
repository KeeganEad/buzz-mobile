import 'package:buzz/shared/widgets/android_foldable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/identity_names/identity_names_provider.dart';
import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/theme/app_theme.dart';
import '../../shared/theme/buzz_icons.dart';
import '../../shared/theme/grid.dart';
import '../../shared/widgets/dm_header_cluster.dart';
import '../../shared/widgets/dm_header_portrait.dart';
import '../../shared/widgets/ios_navigation_bar.dart';
import '../../shared/widgets/profile_workspace.dart';
import 'channel.dart';
import 'channel_management_provider.dart';
import 'dm_channel_labels.dart';

bool usesPhoneConversationHeader(BuildContext context) {
  if (defaultTargetPlatform != TargetPlatform.android) return false;
  final size = ProfileWorkspace.windowSizeOf(context);
  return size.width < 600 &&
      size.height > size.width &&
      !AndroidFoldable.compactOf(context);
}

const _phoneTitleHeight = 18.0;
const phoneChatHeaderHeight = Grid.xxl + _phoneTitleHeight;
const phoneThreadHeaderHeight = 96.0;

/// Separate portraits keep the identity shape and animation of each member.
class PhoneConversationHeader extends StatelessWidget {
  const PhoneConversationHeader({
    required this.avatars,
    required this.label,
    required this.prefix,
    required this.onTap,
    required this.semanticLabel,
    this.isChat = false,
    this.subtitle,
    this.badge,
    super.key,
  });
  final List<IosNavigationAction> avatars;
  final String label;
  final String prefix;
  final VoidCallback onTap;
  final String semanticLabel;
  final bool isChat;
  final String? subtitle;
  final Widget? badge;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final titleStyle = theme.textTheme.titleSmall?.copyWith(
      fontSize: 14,
      height: _phoneTitleHeight / 14,
      fontWeight: FontWeight.w600,
    );
    final thread = subtitle != null;
    final scaler = MediaQuery.textScalerOf(context);
    // Let the portraits scale down first. Reserve a small portrait and
    // one extra grid step for taller fallback glyphs.
    const textRoom = phoneThreadHeaderHeight - Grid.lg - 2 * Grid.half;
    final showSubtitle =
        thread &&
        subtitle!.isNotEmpty &&
        scaler.scale(14) * _phoneTitleHeight / 14 + scaler.scale(12) * 1.25 <=
            textRoom;
    const chevronSize = 14.0;
    final badgeWidth = badge == null ? 0.0 : Grid.xs;
    // Follow the character's lift without moving the sheet or the tap target.
    final liftTitle =
        isChat &&
        avatars.length == 1 &&
        DmHeaderPortrait.playsAnimation(
          avatars.single.imageUrl,
          avatars.single.avatarIsAgent,
        );
    final title = Row(
      key: ValueKey('$prefix-header-text-stack'),
      mainAxisSize: MainAxisSize.min,
      children: [
        // A group centers the visible name and controls as one unit.
        if (thread || avatars.length == 1)
          SizedBox(width: badgeWidth + Grid.half + chevronSize),
        Flexible(
          child: Text(
            label,
            semanticsLabel: semanticLabel == label ? null : semanticLabel,
            key: ValueKey(
              thread ? 'thread-app-bar-title' : '$prefix-header-name',
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: titleStyle,
          ),
        ),
        if (badge != null) SizedBox(width: badgeWidth, child: badge),
        const SizedBox(width: Grid.half),
        const Icon(BuzzIcons.chevronDown, size: chevronSize),
      ],
    );
    final button = InkWell(
      key: ValueKey(
        thread
            ? 'thread-app-bar-title-button'
            : '$prefix-header-settings-trigger',
      ),
      onTap: onTap,
      borderRadius: BorderRadius.circular(Radii.row),
      child: SizedBox(
        height: thread ? phoneThreadHeaderHeight : phoneChatHeaderHeight,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: ExcludeSemantics(child: _PhonePortraits(avatars)),
              ),
            ),
            if (thread) const SizedBox(height: Grid.half),
            if (liftTitle)
              Transform.translate(
                offset: DmHeaderPortrait.standaloneArtworkOffset,
                child: title,
              )
            else
              title,
            if (showSubtitle)
              ExcludeSemantics(
                child: Text(
                  subtitle!,
                  key: const ValueKey('thread-app-bar-channel'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 12,
                    height: 1.25,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    // A full-width title gets equal margins from FrostedAppBar, even
    // with Back on only one side. Keep the tap target around the content.
    return Center(
      child: Semantics(
        button: true,
        child: thread
            ? button
            : Tooltip(message: 'Open conversation details', child: button),
      ),
    );
  }
}

class _PhonePortraits extends StatelessWidget {
  const _PhonePortraits(this.avatars);
  final List<IosNavigationAction> avatars;

  @override
  Widget build(BuildContext context) {
    // (left, top, diameter), ordered by conversation membership.
    const layouts = [
      [(0.0, 0.0, 64.0)],
      [(0.0, 0.0, 48.0), (50.0, 18.0, 40.0)],
      [(0.0, 12.0, 40.0), (42.0, 0.0, 32.0), (74.0, 18.0, 44.0)],
      [
        (0.0, 7.0, 40.0),
        (44.0, 0.0, 28.0),
        (39.0, 31.0, 33.0),
        (75.0, 12.0, 44.0),
      ],
    ];
    final layout = layouts[avatars.length - 1];
    return SizedBox(
      key: const ValueKey('dm-header-avatar'),
      width: layout.last.$1 + layout.last.$3,
      height: Grid.xxl,
      child: Stack(
        children: [
          for (final (i, (x, y, size)) in layout.indexed)
            Positioned(
              left: x,
              top: y,
              child: DmHeaderPortrait(
                imageUrl: avatars[i].imageUrl,
                isAgent: avatars[i].avatarIsAgent,
                initial: avatars[i].avatarInitial ?? '?',
                standalone: avatars.length == 1,
                size: size,
              ),
            ),
        ],
      ),
    );
  }
}

Widget conversationHeaderPortrait(
  List<IosNavigationAction> avatars, {
  Key? portraitKey,
  double size = 36,
}) => ExcludeSemantics(
  child: SizedBox.square(
    key: portraitKey,
    dimension: size,
    child: FittedBox(
      child: DmHeaderCluster(
        count: avatars.length,
        builder: (i, size) => Transform.scale(
          scale: avatars[i].avatarIsAgent ? 0.9 : 1,
          child: DmHeaderPortrait(
            imageUrl: avatars[i].imageUrl,
            size: size,
            standalone: avatars.length == 1,
            isAgent: avatars[i].avatarIsAgent,
            initial: avatars[i].avatarInitial ?? '?',
          ),
        ),
      ),
    ),
  ),
);

@visibleForTesting
VoidCallback? debugOnSelectHeaderPortraits;

// Keep only the first four distinct portraits in membership order. A DM
// gets its order from the participants, but bot roles from the roster.
Map<String, bool> _selectHeaderPortraits(
  List<String>? participants,
  List<ChannelMember>? roster,
  String? currentPubkey,
  bool personalChat,
) {
  assert(() {
    debugOnSelectHeaderPortraits?.call();
    return true;
  }());
  final current = currentPubkey?.toLowerCase();
  final portraits = <String, bool>{};
  final dm = participants != null;
  final keys =
      participants ??
      roster?.map((member) => member.pubkey) ??
      const <String>[];
  var includesSelf = false;
  for (final raw in keys) {
    final key = raw.toLowerCase();
    if ((dm || personalChat) && key == current) {
      includesSelf = true;
      continue;
    }
    portraits[key] = false;
    if (portraits.length == 4) break;
  }
  if (portraits.isEmpty && current != null && (personalChat || includesSelf)) {
    portraits[current] = false;
  }
  for (final member in roster ?? const <ChannelMember>[]) {
    if (!member.isBot) continue;
    final key = member.pubkey.toLowerCase();
    if (portraits.containsKey(key)) portraits[key] = true;
  }
  return portraits;
}

// Only roster inputs invalidate the selection. Profile and agent changes
// can update a displayed identity without searching the membership again.
({String label, List<IosNavigationAction> avatars}) useConversationHeader(
  WidgetRef ref,
  Channel channel,
  String? currentPubkey, {
  Set<String>? agentPubkeys,
  bool personalChat = false,
}) {
  final roster = ref.watch(latestChannelMembersProvider(channel.id));
  final participants = channel.isDm ? channel.participantPubkeys : null;
  final portraits = useMemoized(
    () => _selectHeaderPortraits(
      participants,
      roster,
      currentPubkey,
      personalChat,
    ),
    [participants, roster, currentPubkey, personalChat],
  );
  final avatars = <IosNavigationAction>[];
  for (final MapEntry(key: key, value: bot) in portraits.entries) {
    final knownAgent =
        agentPubkeys?.contains(key) ??
        ref.watch<bool>(
          knownAgentPubkeysProvider.select((agents) => agents.contains(key)),
        );
    final person = ref.watch(userCacheProvider.select((users) => users[key]));
    if (person == null) ref.read(userCacheProvider.notifier).preload([key]);
    avatars.add(
      IosNavigationAction(
        label: person?.label ?? key,
        avatarIdentity: key,
        avatarInitial:
            person?.initial ?? (key.isEmpty ? '?' : key[0].toUpperCase()),
        imageUrl: person?.avatarUrl,
        avatarIsAgent: bot || knownAgent || (person?.isAgent ?? false),
      ),
    );
  }
  if (avatars.isEmpty) {
    avatars.add(
      IosNavigationAction(
        label: channel.name,
        avatarInitial: dmAvatarInitial(channel, currentPubkey: currentPubkey),
      ),
    );
  }
  return (
    avatars: avatars,
    label: !channel.isDm
        ? channel.name
        : ref.watch(
            identityNameSourcesProvider.select(
              (names) => resolveDmChannelDisplayLabel(
                channel,
                currentPubkey: currentPubkey,
                names: names,
              ),
            ),
          ),
  );
}
