import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/forward/forward_snapshot.dart';
import '../../../shared/mentions/mention_tags.dart';
import '../channel_identity_names_provider.dart';
import '../timeline_message.dart';

/// Freezes [message], seen in [channelId], for a forward.
///
/// Names the author and each person the message mentions as the forwarder
/// sees them there. Throws [ForwardProblem] when it can't be forwarded.
ForwardPayload forwardPayloadFor(
  WidgetRef ref, {
  required String channelId,
  required TimelineMessage message,
}) {
  final names = ref.read(channelIdentityNamesProvider(channelId));
  return snapshotForForward(
    id: message.id,
    channelId: channelId,
    authorPubkey: message.pubkey,
    authorName: names.labelFor(message.pubkey),
    createdAt: message.createdAt,
    content: message.content,
    tags: message.tags,
    mentionNames: {
      for (final key in mentionedPubkeysFromTags(message.tags))
        key: names.labelFor(key),
    },
  );
}
