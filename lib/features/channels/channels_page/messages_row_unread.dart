import '../channel.dart';
import 'messages_activity.dart';

/// What one Messages row shows about unread. A row carries its own state, so
/// the bold label, the dot, the count, the message a tap opens and the
/// Unreads chip all read this one value and cannot disagree.
typedef MessagesRowUnread = ({
  /// Ordinary unread evidence (not attention-only); read actions use it.
  bool unread,

  /// The label and icon are bold.
  bool bold,

  /// Unread replies, mentions or DM messages need the reader.
  bool attention,

  /// The attention dot shows. A count of more than one replaces it.
  bool dot,

  /// The mention or reply a tap opens; null opens the latest message.
  MessagesActivityTarget? target,
});

extension MessagesRowUnreadLook on MessagesRowUnread {
  int get count => target?.unreadCount ?? 0;

  /// The row shows something unread: what the Unreads chip lists. A count
  /// only ever sits on a row with a target, which is bold.
  bool get looksUnread => bold || dot;

  /// The row's read action has something to clear.
  bool get needsYou => unread || attention || target != null;
}

/// Decides [channel]'s look once. A mention or reply to the reader ([target])
/// bolds the row and dots it, even with nothing unread in the channel itself
/// and even when muted: muting quiets a channel, never a mention of you.
/// Attention alone (a live reply or mention not yet in Activity) only dots,
/// unless the channel is muted. A [muted] chat stays quiet: muting means no
/// notifications, so its own backlog never bolds it. Only [target] or the
/// reader's own Mark unread ([markedUnread]) does. Direct messages and Solo chats show no dot.
MessagesRowUnread messagesRowUnread(
  Channel channel, {
  required bool unread,
  required bool rowUnread,
  required bool attention,
  required bool muted,
  required bool markedUnread,
  required bool confirmedMuted,
  required MessagesActivityTarget? target,
  bool solo = false,
}) {
  final hasTarget = target != null;
  final dotAllowed =
      !channel.isDm && !solo && (hasTarget || (attention && !confirmedMuted));
  return (
    unread: unread,
    bold: (rowUnread && (!muted || markedUnread)) || hasTarget,
    attention: attention,
    dot: dotAllowed && (target?.unreadCount ?? 0) <= 1,
    target: target,
  );
}

/// The rows a section lists: its first [limit] in order, plus every later row
/// that [looksUnread], so unread is never pushed behind See all. A null
/// [limit] lists them all.
List<T> messagesPreview<T>(
  Iterable<T> rows,
  int? limit,
  bool Function(T) looksUnread,
) => [
  for (final (index, row) in rows.indexed)
    if (limit == null || index < limit || looksUnread(row)) row,
];
