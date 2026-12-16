import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/me/me_sync.dart';
import '../../../shared/profile/user_cache_provider.dart';
import '../channel_management_provider.dart';
import '../channels_provider.dart';
import '../me/me_chat_assistant.dart' show meAssistantPrefKey;
import '../mentions/mention_candidates.dart';
import '../mentions/mention_ranking.dart';
import 'forward_models.dart';

/// The mentions a forward's note into one of the viewer's own Solo chats
/// starts with: the agent picked in the chat's header, else everyone else in
/// the chat. They wake whoever they name as a message typed there would, and
/// stay editable, so nobody is addressed without showing in the note. Read
/// from loaded state without waiting; null for any other destination, or
/// while the chat's members aren't known.
List<MentionCandidate>? forwardNotePrefill(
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
  final picked = sync.prefs
      ?.getString(meAssistantPrefKey(sync, id))
      ?.toLowerCase();
  final pickedMember = [
    for (final m in others)
      if (m.pubkey.toLowerCase() == picked) m,
  ];
  final addressed = pickedMember.isNotEmpty ? pickedMember : others;
  if (addressed.isEmpty) return null;

  final profiles = ref.read(userCacheProvider);
  return [
    for (final member in addressed)
      memberMentionCandidate(
        member,
        userCache: profiles,
        ownerByAgentPubkey: const {},
      ),
  ];
}
