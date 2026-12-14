import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/avatar_image.dart';
import 'agent_typing_bubble.dart';
import 'channel_identity_names_provider.dart';
import 'channel_typing_provider.dart';
import 'date_formatters.dart';
import 'message_author_visibility.dart';
import 'timeline_message.dart';
import 'typing_avatar_cluster.dart';

/// Whether [entry] is typing where a further message would follow [above]:
/// untagged, or tagged with the thread [above] is in.
bool _typesWhereMessageIs(TimelineMessage above, TypingEntry entry) {
  final thread = entry.threadHeadId?.toLowerCase();
  return thread == null ||
      thread == above.rootId?.toLowerCase() ||
      thread == above.parentId?.toLowerCase();
}

/// Whether the typing row under [above] belongs to that message's group.
///
/// True when one author is typing, they wrote [above], they are typing where
/// [above] is, and a message sent when they last typed there would group with
/// it under the lists' rule: no attachment, the same local day and at most
/// 300 seconds later. Typing in another thread never joins: its message will
/// not land under [above].
///
/// [alreadyJoined] says this typing joined [above] when it started. The
/// time no longer counts then, so long work does not leave the group midway;
/// see [useTypingJoinsMessageGroup].
bool typingJoinsMessageGroup(
  TimelineMessage above,
  List<TypingEntry> entries, {
  bool alreadyJoined = false,
}) {
  if (above.isSystem || above.hasAttachments) return false;
  final author = above.pubkey.toLowerCase();
  int? lastTypedAt;
  for (final entry in entries) {
    if (entry.pubkey.toLowerCase() != author) return false;
    if (!_typesWhereMessageIs(above, entry)) continue;
    final typedAt = entry.typedAtMs ~/ 1000;
    if (lastTypedAt == null || typedAt > lastTypedAt) lastTypedAt = typedAt;
  }
  if (lastTypedAt == null) return false;
  return alreadyJoined ||
      (isSameDay(above.createdAt, lastTypedAt) &&
          lastTypedAt - above.createdAt <= 300);
}

/// Whether the typing row under [newest], a list's last message, is joined to
/// that message's group; see [typingJoinsMessageGroup].
///
/// The join is decided when the author starts typing under [newest] and then
/// holds while they keep typing there, past 300 seconds and past midnight.
/// It is decided afresh once they stop or another message becomes the
/// newest. The message that arrives still groups by the lists' rule.
bool useTypingJoinsMessageGroup(
  TimelineMessage? newest,
  List<TypingEntry> entries,
) => useMemoized(_TypingJoin.new).update(newest, entries);

class _TypingJoin {
  /// The message the author's current typing joined.
  String? _joinedId;

  bool update(TimelineMessage? above, List<TypingEntry> entries) {
    if (above == null) {
      _joinedId = null;
      return false;
    }
    final author = above.pubkey.toLowerCase();
    // Someone else typing as well splits the row but does not end the join.
    final held =
        _joinedId == above.id &&
        entries.any(
          (entry) =>
              entry.pubkey.toLowerCase() == author &&
              _typesWhereMessageIs(above, entry),
        );
    final joined = typingJoinsMessageGroup(above, entries, alreadyJoined: held);
    _joinedId = joined || held ? above.id : null;
    return joined;
  }
}

/// One pending reply, shared by everyone currently typing.
class InlineAgentTyping extends ConsumerWidget {
  const InlineAgentTyping({
    super.key,
    required this.channelId,
    required this.entries,
    this.previewAvatars = const {},
    this.knownAgents = const {},
    this.joined = false,
    this.onAvatarTap,
    this.viewerPubkey,
  });
  final String channelId;
  final List<TypingEntry> entries;
  final Map<String, Widget> previewAvatars;

  /// Draws the row as the last row of the message group above it, as
  /// [typingJoinsMessageGroup] decides: no name line, no gap above, and the
  /// group's avatar. The message above gives its own avatar up.
  final bool joined;

  /// Opens the author's profile from a [joined] row's avatar, which is then
  /// the button the avatar of the message above is while it has it. Called
  /// with this row's context.
  final void Function(BuildContext context)? onAvatarTap;

  /// The viewer. A joined row hides its avatar where the viewer's messages
  /// from this author do; see [showMessageAuthorName].
  final String? viewerPubkey;

  /// Lowercase pubkeys known to be agents, such as the user's own.
  final Set<String> knownAgents;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keys = entries.map((entry) => entry.pubkey.toLowerCase()).toSet();
    if (keys.isEmpty) return const SizedBox.shrink();
    // Bound profile resolution and avatar construction independently of fanout.
    final visibleKeys = keys.take(keys.length > 4 ? 3 : 4).toList();
    final labels = watchChannelIdentityLabels(
      ref,
      channelId,
      visibleKeys.where((key) => !previewAvatars.containsKey(key)),
    );
    final name = previewAvatars.containsKey(visibleKeys.first)
        ? 'Demo agent'
        : labels[visibleKeys.first] ?? 'Someone';
    final title = keys.length == 1
        ? name
        : '$name and ${keys.length - 1} ${keys.length == 2 ? 'other' : 'others'}';
    final showAvatars =
        !joined ||
        showMessageAuthorName(ref, channelId, visibleKeys.first, viewerPubkey);
    final onAvatarTap = joined && showAvatars ? this.onAvatarTap : null;
    final openProfile = onAvatarTap == null ? null : () => onAvatarTap(context);
    return Semantics(
      liveRegion: true,
      label: '$title ${keys.length == 1 ? 'is' : 'are'} typing',
      child: ExcludeSemantics(
        excluding: openProfile == null,
        child: Padding(
          padding: EdgeInsets.only(top: joined ? 0 : Grid.xs, bottom: Grid.xxs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (showAvatars) ...[
                Semantics(
                  container: openProfile != null,
                  label: openProfile == null ? null : 'Open $name profile',
                  button: openProfile != null,
                  excludeSemantics: true,
                  onTap: openProfile,
                  child: GestureDetector(
                    onTap: openProfile,
                    child: TypingAvatarCluster(
                      count: keys.length,
                      avatars: {
                        for (final key in visibleKeys)
                          key:
                              previewAvatars[key] ?? _avatar(context, ref, key),
                      },
                    ),
                  ),
                ),
                const SizedBox(width: messageAvatarContentGap),
              ],
              Expanded(
                child: ExcludeSemantics(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (!joined) ...[
                        Padding(
                          padding: const EdgeInsets.only(left: Grid.xs),
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: messageUsernameTextStyle.copyWith(
                              color: context.colors.onSurface,
                              fontSize: 13.1,
                              height: 17 / 13.1,
                            ),
                          ),
                        ),
                        const SizedBox(height: Grid.xxs),
                      ],
                      const AgentTypingBubble(),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _avatar(BuildContext context, WidgetRef ref, String key) {
    final profile =
        ref.watch(userCacheProvider)[key] ??
        ref.read(userCacheProvider.notifier).get(key);
    return AvatarImage(
      key: ValueKey('inline-agent-typing-$key'),
      imageUrl: profile?.avatarUrl,
      radius: messageAvatarSize / 2,
      // A joined row draws the group's avatar as the group's messages draw
      // it, and they do not read [knownAgents].
      isAgent:
          (!joined && knownAgents.contains(key)) ||
          ref.watch(agentMentionPubkeysProvider(channelId)).contains(key) ||
          (profile?.isAgent ?? false),
      backgroundColor: context.controlSurface,
      fallback: Text(
        profile?.initial ?? key.substring(0, 1).toUpperCase(),
        style: joined
            ? context.textTheme.labelMedium?.copyWith(
                color: context.colors.onPrimaryContainer,
                fontWeight: FontWeight.w600,
              )
            : null,
      ),
    );
  }
}
