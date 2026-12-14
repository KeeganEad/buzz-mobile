import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/profile/user_cache_provider.dart';
import '../../shared/widgets/ios_navigation_bar.dart';
import 'channel.dart';
import 'channel_management_provider.dart';
import 'dm_channel_labels.dart';

/// Who a conversation shows as its portrait: up to four of the others in
/// it. The header and the settings page both read this, so one conversation
/// looks the same wherever it is shown.
List<IosNavigationAction> watchConversationPortraits(
  WidgetRef ref,
  Channel channel,
  String? currentPubkey,
  Set<String> agentPubkeys, {
  List<ChannelMember>? soloMembers,
  bool personalChat = false,
}) {
  final normalizedCurrent = currentPubkey?.toLowerCase();
  final members = !channel.isDm
      ? (soloMembers?.map((member) => member.pubkey) ??
            (personalChat ? [?currentPubkey] : const <String>[]))
      : channel.participantPubkeys;
  final normalized = members.map((key) => key.toLowerCase()).toSet().toList();
  final others = normalized.where((key) => key != normalizedCurrent).toList();
  final portraits =
      (channel.isDm || personalChat
              ? (others.isEmpty ? normalized : others)
              : normalized)
          .take(4)
          .toList();
  if (personalChat && portraits.isEmpty && normalizedCurrent != null) {
    portraits.add(normalizedCurrent);
  }
  final avatars = <IosNavigationAction>[];
  for (final key in portraits) {
    final person = ref.watch(userCacheProvider.select((users) => users[key]));
    if (person == null) ref.read(userCacheProvider.notifier).preload([key]);
    avatars.add(
      IosNavigationAction(
        label: person?.label ?? key,
        avatarIdentity: key,
        avatarInitial:
            person?.initial ?? (key.isEmpty ? '?' : key[0].toUpperCase()),
        imageUrl: person?.avatarUrl,
        avatarIsAgent:
            agentPubkeys.contains(key) ||
            (person?.isAgent ?? false) ||
            (soloMembers?.any(
                  (member) =>
                      member.pubkey.toLowerCase() == key && member.isBot,
                ) ??
                false),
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
  return avatars;
}
