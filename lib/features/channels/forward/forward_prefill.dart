import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/me/me_sync.dart';
import '../channel.dart';
import '../channel_management_provider.dart';
import '../channels_provider.dart';
import '../me/me_chat_assistant.dart' show meAssistantPrefKey;
import 'forward_models.dart';

/// Whether a forward into [channel] goes to one of the viewer's own Solo
/// chats, read without refreshing anything for other destinations.
///
/// A Solo-marked chat answers from its own metadata. Only an unmarked private
/// stream the viewer created can be an old mobile Solo chat, so only that
/// reads the viewer's Solo list through [legacy]; every other destination
/// leaves it alone, since reading it after a reconnect refetches it.
bool forwardIsPersonalChat(
  Channel channel,
  String? me,
  List<String> Function() legacy,
) {
  if (channel.isSolo) return channel.isPersonalChat(me, const []);
  final mine =
      me != null && channel.createdBy.toLowerCase() == me.toLowerCase();
  if (!channel.isStream || !channel.isPrivate || !mine) return false;
  return channel.isPersonalChat(me, legacy());
}

/// The members a forward's note into one of the viewer's own Solo chats
/// starts by mentioning: the agent picked in the chat's header, else
/// everyone else in the chat. They wake as a message typed there would, and
/// stay editable, so nobody is addressed without showing in the note. Read
/// from loaded state without waiting; null for any other destination, or
/// while the chat's members aren't known.
List<ChannelMember>? forwardNotePrefill(
  WidgetRef ref,
  ForwardTarget target,
  String? me,
) {
  if (target is! ForwardConversationTarget) return null;
  final id = target.conversation.id;
  final channel = ref.read(channelByIdProvider(id));
  if (channel == null ||
      !forwardIsPersonalChat(
        channel,
        me,
        () => ref.read(meGroupsProvider).value?.channels ?? const [],
      )) {
    return null;
  }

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
  return addressed.isEmpty ? null : addressed;
}
