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
  ProviderContainer container, {
  required String channelId,
  required TimelineMessage message,
}) {
  final names = container.read(channelIdentityNamesProvider(channelId));
  // A workflow's message is relay-signed; it is attributed to its owner.
  final owner = workflowOwner(message.tags);
  final author = owner ?? message.pubkey;
  return snapshotForForward(
    id: message.id,
    channelId: channelId,
    authorPubkey: author,
    authorName: names.labelFor(author),
    workflow: owner != null,
    createdAt: message.createdAt,
    content: message.content,
    tags: message.tags,
    mentionNames: {
      for (final key in mentionedPubkeysFromTags(message.tags))
        key: names.labelFor(key),
    },
  );
}
