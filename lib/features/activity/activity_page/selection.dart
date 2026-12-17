part of '../activity_page.dart';

/// Snapshot only the openers that can move between these two filters.
/// Participation itself is mutable, so compare membership by value.
@immutable
class _JoinedOpeners {
  const _JoinedOpeners(this.ids);
  final Set<String> ids;

  @override
  bool operator ==(Object other) =>
      other is _JoinedOpeners && setEquals(ids, other.ids);

  @override
  int get hashCode => Object.hashAllUnordered(ids);
}

bool _canRetainActivity(
  WidgetRef ref,
  FeedItem target,
  Channel? channel,
  bool Function(WidgetRef, String)? accessDenied,
) =>
    channel != null &&
    channel.isMember &&
    !channel.isArchived &&
    !(accessDenied?.call(ref, channel.id) ?? false) &&
    !ref
        .read(channelsProvider.notifier)
        .isUnreadDeleted(target.id, channelId: channel.id);

bool _usesThreadScope(
  InboxItem item, {
  required bool dm,
  required bool partial,
}) {
  final root = item.threadRootId;
  // Partial DM reads always advance the conversation, even for a single thread.
  if (root == null || (dm && partial)) return false;
  return !dm ||
      item.groupItems.every(
        (e) =>
            isThreadReply(e.tags) && threadReferenceOf(e.tags).rootId == root,
      );
}
