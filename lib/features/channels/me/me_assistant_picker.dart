import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/me/me_sync.dart';
import '../../../shared/me/me_assistants.dart';
import '../channel_management_provider.dart';

/// Revalidates membership and the implicit agent before personal chat delivery.
Future<List<String>> meRecipients(
  WidgetRef ref,
  String channelId,
  String? selected,
  List<String> explicit, {
  List<String> toolbar = const [],
}) async {
  final sync = ref.read(meSyncProvider);
  final recipients = explicit.isNotEmpty ? explicit : [?selected];
  if (recipients.isEmpty) {
    throw StateError('Choose an agent before sending.');
  }
  sync.check();
  // Explicit mentions may address any member, including people and agents
  // owned by someone else. Only agents the viewer didn't type (the header's
  // or the composer stack's) need ownership.
  final implicit = explicit.isEmpty
      ? recipients
      : [
          for (final key in recipients)
            if (toolbar.contains(key)) key,
        ];
  for (final recipient in implicit.toSet()) {
    ref.invalidate(meAssistantOwnershipProvider(recipient));
  }
  ref.invalidate(channelMembersProvider(channelId));
  // Start both independent checks together instead of scanning the directory
  // and then fetching membership on every message.
  final (ownership, members) = await (
    Future.wait([
      for (final recipient in implicit)
        ref.read(meAssistantOwnershipProvider(recipient).future),
    ]),
    ref.read(channelMembersProvider(channelId).future),
  ).wait;
  sync.check();
  if (ownership.any((owned) => !owned) ||
      recipients.any((key) => !members.any((member) => member.pubkey == key))) {
    throw StateError('Choose an available agent in this chat before sending.');
  }
  return recipients;
}
