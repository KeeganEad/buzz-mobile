part of 'channel_actions_sheet.dart';

class _ChannelDetailsHero extends StatelessWidget {
  const _ChannelDetailsHero({
    required this.channel,
    this.icon,
    required this.nameKey,
    required this.displayName,
    this.avatar,
    this.nameIcon,
    this.onChannelTap,
  });

  final Channel channel;
  final IconData? icon;
  final GlobalKey nameKey;
  final String displayName;
  final Widget? avatar;

  /// The conversation's kind, leading its name.
  final IconData? nameIcon;

  /// Opens a channel link in the description. Without it, as in the native
  /// iOS sheet's separate engine, the description stays plain text so its
  /// link destinations stay readable.
  final void Function(String channelId)? onChannelTap;

  @override
  Widget build(BuildContext context) {
    final nameStyle = context.textTheme.headlineSmall?.copyWith(
      fontWeight: FontWeight.w600,
    );
    final description = channel.description.trim();
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Grid.gutter,
        Grid.xs,
        Grid.gutter,
        _channelDetailsSectionPadding,
      ),
      child: Column(
        children: [
          avatar ??
              Container(
                key: const ValueKey('channel-details-avatar'),
                width: 80,
                height: 80,
                decoration: BoxDecoration(
                  color: context.controlSurface,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  icon ?? _channelDetailsIcon(channel),
                  size: 32,
                  color: context.colors.onPrimaryContainer,
                ),
              ),
          const SizedBox(height: Grid.xxs),
          KeyedSubtree(
            key: const ValueKey('channel-details-name'),
            child: Text.rich(
              TextSpan(
                children: [
                  if (nameIcon != null)
                    // Inline, so the mark stays on the name's first line
                    // when a long name wraps.
                    WidgetSpan(
                      alignment: PlaceholderAlignment.middle,
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(
                          end: Grid.xxs,
                        ),
                        child: Icon(
                          nameIcon,
                          size: Grid.sm,
                          color: context.colors.onSurface,
                        ),
                      ),
                    ),
                  TextSpan(text: displayName),
                ],
              ),
              key: nameKey,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: nameStyle,
            ),
          ),
          if (description.isNotEmpty) ...[
            const SizedBox(height: Grid.half),
            if (onChannelTap == null)
              Text(
                description,
                key: const ValueKey('channel-details-description'),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              )
            else
              MessagePreview(
                key: const ValueKey('channel-details-description'),
                content: description,
                maxLines: 3,
                textAlign: TextAlign.center,
                openLinks: true,
                onChannelTap: onChannelTap,
                baseStyle: context.textTheme.bodyMedium?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Who is in a chat alone with agents, as its settings portrait. The regular
/// page and the long-press sheet both draw this, so they match.
class _SoloHeroPortraits extends StatelessWidget {
  const _SoloHeroPortraits({required this.avatars});
  final List<({String? imageUrl, bool isAgent, String initial})> avatars;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    key: const ValueKey('solo-details-avatars'),
    dimension: Grid.xxxl,
    child: FittedBox(
      child: DmHeaderCluster(
        count: avatars.length,
        builder: (i, size) => DmHeaderPortrait(
          imageUrl: avatars[i].imageUrl,
          size: size,
          standalone: avatars.length == 1,
          isAgent: avatars[i].isAgent,
          initial: avatars[i].initial,
          // Still portraits: a playing agent portrait is a native view, and
          // the rows after it in this list stop painting.
          animate: false,
        ),
      ),
    ),
  );
}

class _ChannelMemberPreviewRow extends StatelessWidget {
  const _ChannelMemberPreviewRow({
    super.key,
    required this.member,
    required this.currentPubkey,
    required this.onMemberTap,
    required this.displayName,
    this.size = Grid.lg,
    this.padding = Grid.xxs,
    required this.contextualLabel,
    required this.avatarUrl,
    this.isArchived = false,
  });

  final double size;
  final double padding;
  final ChannelMember member;
  final String? currentPubkey;
  final FutureOr<void> Function(BuildContext context, String pubkey)
  onMemberTap;
  final String? displayName;

  /// The channel's contextual label for this member, when resolved.
  final String? contextualLabel;
  final String? avatarUrl;

  /// Known-archived: the row says so, in text a screen reader reads too.
  final bool isArchived;

  @override
  Widget build(BuildContext context) {
    final isSelf = member.pubkey.toLowerCase() == currentPubkey?.toLowerCase();
    final hasName = displayName?.trim().isNotEmpty == true;
    final name = isSelf
        ? 'You'
        : hasName
        ? displayName!.trim()
        : member.labelFor(currentPubkey);
    final label = isSelf ? name : contextualLabel ?? name;
    // Self/named initials come from the visible label; unnamed members stay
    // keyed to the hex public key so the compact-npub label doesn't render
    // `N` for everyone.
    final initial = isSelf || hasName
        ? name[0].toUpperCase()
        : (member.pubkey.isNotEmpty ? member.pubkey[0].toUpperCase() : '?');
    final roleLabel = isArchived
        ? 'Archived \u00b7 ${_channelMemberRoleLabel(member.role)}'
        : _channelMemberRoleLabel(member.role);
    final titleStyle = context.textTheme.bodyLarge;
    final roleStyle = context.textTheme.bodySmall?.copyWith(
      color: context.colors.onSurfaceVariant,
    );

    return AppListRowRaw(
      leading: AvatarImage(
        imageUrl: avatarUrl,
        radius: size / 2,
        backgroundColor: context.controlSurface,
        fallback: Text(initial),
        isAgent: member.isBot,
      ),
      title: Text.rich(
        TextSpan(
          style: titleStyle,
          children: [
            TextSpan(text: label),
            TextSpan(text: ' · $roleLabel', style: roleStyle),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: const _ChannelDetailsChevron(),
      onTap: () => onMemberTap(context, member.pubkey),
      verticalPadding: padding,
    );
  }
}

String _channelMemberRoleLabel(String role) {
  if (role == 'bot') return 'Agent';
  if (role.isEmpty) return 'Member';
  return '${role[0].toUpperCase()}${role.substring(1)}';
}

IconData _channelDetailsIcon(Channel channel) {
  if (channel.isSolo) return BuzzIcons.messageCircle;
  if (channel.isPrivate) return BuzzIcons.lock;
  if (channel.isForum) return BuzzIcons.messageSquareText;
  return BuzzIcons.hash;
}

class _ChannelDetailsChevron extends StatelessWidget {
  const _ChannelDetailsChevron();

  @override
  Widget build(BuildContext context) => Icon(
    BuzzIcons.chevronRight,
    size: 18,
    color: context.colors.onSurfaceVariant,
  );
}
