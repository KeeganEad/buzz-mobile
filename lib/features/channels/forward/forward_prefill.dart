import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/drafts/compose_drafts_provider.dart';
import '../../../shared/me/me_sync.dart';
import '../../../shared/profile/user_cache_provider.dart';
import '../channel_management_provider.dart';
import '../channels_provider.dart';
import '../me/me_chat_assistant.dart' show meAssistantPrefKey;
import '../mentions/mention_candidates.dart';
import 'forward_models.dart';

/// The note a forward into one of the viewer's own Solo chats starts with:
/// a mention of the agent picked in the chat's header, else of everyone else
/// in the chat. It wakes them as a message typed there would, and stays
/// editable, so nobody is addressed without showing in the note. Read from
/// loaded state without waiting; null for any other destination, or while
/// the chat's members aren't known.
({String text, List<ComposeDraftMention> mentions})? forwardNotePrefill(
  WidgetRef ref,
  ForwardTarget target,
  String? me,
) {
  if (target is! ForwardConversationTarget) return null;
  final id = target.conversation.id;
  final channel = ref.read(channelByIdProvider(id));
  final legacy = ref.read(meGroupsProvider).value?.channels ?? const [];
  if (channel == null || !channel.isPersonalChat(me, legacy)) return null;

  final roster = channelMembersProvider(id);
  final members =
      (ref.exists(roster) ? ref.read(roster).value : null) ??
      ref.read(channelsProvider.notifier).cachedMembersForChannel(id);
  final others = [
    for (final m in members)
      if (m.pubkey.toLowerCase() != me?.toLowerCase()) m,
  ];
  final sync = ref.read(meSyncProvider);
  final picked = sync.prefs?.getString(meAssistantPrefKey(sync, id));
  final pickedMember = others
      .where((m) => m.pubkey.toLowerCase() == picked?.toLowerCase())
      .toList();
  final addressed = pickedMember.isNotEmpty ? pickedMember : others;
  if (addressed.isEmpty) return null;

  final profiles = ref.read(userCacheProvider);
  final text = StringBuffer();
  final mentions = <ComposeDraftMention>[];
  for (final member in addressed) {
    final label = memberMentionCandidate(
      member,
      userCache: profiles,
      ownerByAgentPubkey: const {},
    ).label;
    final start = text.length;
    text.write('@$label');
    mentions.add(
      ComposeDraftMention(
        start: start,
        end: text.length,
        pubkey: member.pubkey.toLowerCase(),
      ),
    );
    text.write(' ');
  }
  return (text: text.toString(), mentions: mentions);
}
