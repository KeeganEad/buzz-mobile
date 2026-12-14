/// What the Forward sheet shows and asks for, with no providers or widgets.
///
/// The sheet reads a [ForwardPickerData] and sends through a
/// [ForwardSender]. Everything the app knows about conversations and people
/// stays behind those two seams, so another host, such as a share extension
/// running its own Flutter engine on saved data, can supply its own.
library;

import '../../../shared/forward/forward_snapshot.dart';

/// How a conversation is shown in the picker.
enum ForwardConversationKind { channel, dm, solo }

/// A conversation a forward can go to.
class ForwardConversation {
  const ForwardConversation({
    required this.id,
    required this.label,
    required this.kind,
    this.isPrivate = false,
    this.lastActivity,
  });

  final String id;

  /// The name the picker shows: a channel's name or a DM's people.
  final String label;
  final ForwardConversationKind kind;

  /// Whether people outside it can't read it. DMs and Solo chats always are.
  final bool isPrivate;

  /// When it last had a message, or was created. Recents sort on this.
  final DateTime? lastActivity;
}

/// A person or agent a forward can be addressed to.
class ForwardPerson {
  const ForwardPerson({
    required this.pubkey,
    required this.label,
    this.detail,
    this.avatarUrl,
    this.isAgent = false,
  });

  /// Lowercase 64-hex public key.
  final String pubkey;
  final String label;

  /// A second line that tells namesakes apart, such as an owner.
  final String? detail;
  final String? avatarUrl;
  final bool isAgent;
}

/// Where a forward goes.
sealed class ForwardTarget {
  const ForwardTarget();

  /// Identifies the target, so a resend of the same forward is recognized.
  String get key;

  /// What the sheet calls the target.
  String get label;
}

/// An existing conversation.
final class ForwardConversationTarget extends ForwardTarget {
  const ForwardConversationTarget(this.conversation);

  final ForwardConversation conversation;

  @override
  String get key => 'conversation:${conversation.id}';

  @override
  String get label => conversation.label;
}

/// One to eight people. A forward opens or reuses their direct message, the
/// way New DM does, when it is sent.
final class ForwardPeopleTarget extends ForwardTarget {
  const ForwardPeopleTarget(this.people);

  final List<ForwardPerson> people;

  @override
  String get key =>
      'people:${(people.map((p) => p.pubkey).toList()..sort()).join(',')}';

  @override
  String get label => people.length > 2
      ? '${people.length} people'
      : people.map((p) => p.label).join(' and ');
}

/// A Solo chat that doesn't exist yet. Sending creates it with [agent].
final class ForwardNewSoloTarget extends ForwardTarget {
  const ForwardNewSoloTarget(this.agent);

  final ForwardPerson agent;

  @override
  String get key => 'new-solo:${agent.pubkey}';

  @override
  String get label => 'New Solo chat';
}

/// What the picker lists for one query.
class ForwardPickerData {
  const ForwardPickerData({
    this.newSolo,
    this.bestie,
    this.conversations = const [],
    this.people = const [],
    this.searching = false,
    this.searchFailed = false,
  });

  /// The pinned New Solo chat row, when a Bestie can start one.
  final ForwardNewSoloTarget? newSolo;

  /// The pinned Bestie row: their direct message, or them as a person when
  /// there is none yet.
  final ForwardTarget? bestie;

  /// Writable conversations, newest first, narrowed by the query.
  final List<ForwardConversation> conversations;

  /// People matching the query, not yet picked.
  final List<ForwardPerson> people;

  /// Whether a directory search for [people] is still running.
  final bool searching;

  /// Whether the directory search failed.
  final bool searchFailed;
}

/// A forward ready to send.
class ForwardRequest {
  const ForwardRequest({
    required this.target,
    required this.event,
    required this.mentionPubkeys,
    this.note = '',
  });

  final ForwardTarget target;

  /// The note as typed, which names a new Solo chat.
  final String note;

  /// The content and tags, without `h`, `p` or `e`.
  final ForwardEvent event;

  /// The people the note addresses; each is a member of the target.
  final List<String> mentionPubkeys;
}

/// Where a forward was delivered.
class ForwardDelivery {
  const ForwardDelivery({required this.channelId, required this.label});

  final String channelId;

  /// What to call it in "Forwarded to {label}".
  final String label;
}

/// Delivers forwards.
abstract interface class ForwardSender {
  /// Sends [request]. Throws when it can't, and the caller may call again
  /// with the same request: a forward the relay may already have is never
  /// sent as a second copy.
  Future<ForwardDelivery> send(ForwardRequest request);
}
