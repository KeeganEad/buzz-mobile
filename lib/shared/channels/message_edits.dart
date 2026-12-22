import '../relay/relay.dart';

/// Ids that kind:5 (NIP-09) and kind:9005 (Buzz-native) deletions in
/// [events] target; both are deletion markers, as on desktop.
Set<String> deletedEventIds(List<NostrEvent> events) => {
  for (final event in events)
    if (event.kind == EventKind.deletion ||
        event.kind == EventKind.nip29DeleteEvent)
      for (final tag in event.tags)
        if (tag.length >= 2 && tag[0] == 'e') tag[1],
};

/// The applied edit of each message in [events], by lowercase message id:
/// its latest permitted, undeleted edit. [agentOwners] and [relayPubkey]
/// are the evidence cross-signer edits need (see [editAuthorityNeeds]).
Map<String, NostrEvent> latestMessageEdits(
  List<NostrEvent> events,
  Set<String> deletedIds, {
  Map<String, String> agentOwners = const {},
  String? relayPubkey,
}) {
  Map<String, NostrEvent>? targets;
  final edits = <String, NostrEvent>{};
  for (final event in events) {
    if (event.kind != EventKind.streamMessageEdit) continue;
    if (deletedIds.contains(event.id)) continue;

    final targetId = editTargetId(event.tags);
    if (targetId == null || deletedIds.contains(targetId)) continue;
    targets ??= {for (final item in events) item.id.toLowerCase(): item};
    final target = targets[targetId];
    if (target == null ||
        !_mayEditMessage(event, target, agentOwners, relayPubkey)) {
      continue;
    }

    // Greatest (created_at, id) wins, as the relay resolves effective edits
    // (docs/effective-message-edits.md), whatever order [events] is in.
    final existing = edits[targetId];
    if (existing == null ||
        event.createdAt > existing.createdAt ||
        (event.createdAt == existing.createdAt &&
            event.id.compareTo(existing.id) > 0)) {
      edits[targetId] = event;
    }
  }
  return edits;
}

final _editHex = RegExp(r'^[0-9a-fA-F]{64}$');

bool _isEditHex(String? value) =>
    value != null && value.length == 64 && _editHex.hasMatch(value);

/// The message an edit with [tags] changes, as a lowercase id.
String? editTargetId(List<List<String>> tags) {
  for (final tag in tags) {
    if (tag.length >= 2 && tag[0] == 'e' && _isEditHex(tag[1])) {
      return tag[1].toLowerCase();
    }
  }
  return null;
}

/// Message kinds whose author's verified owner may edit them.
const _ownerEditableKinds = {
  EventKind.streamMessage,
  EventKind.streamMessageV2,
  EventKind.streamMessageDiff,
};

bool _mayEditMessage(
  NostrEvent edit,
  NostrEvent target,
  Map<String, String> agentOwners,
  String? relayPubkey,
) {
  final signer = edit.pubkey.toLowerCase();
  final author = _effectiveEditAuthor(target, relayPubkey);
  if (signer == target.pubkey.toLowerCase() || signer == author) return true;
  return _ownerMayEdit(edit, target) &&
      signer == agentOwners[author]?.toLowerCase();
}

bool _ownerMayEdit(NostrEvent edit, NostrEvent target) =>
    _ownerEditableKinds.contains(target.kind) &&
    edit.channelId != null &&
    edit.channelId == target.channelId;

String _effectiveEditAuthor(NostrEvent target, String? relayPubkey) {
  final signer = target.pubkey.toLowerCase();
  if (signer != relayPubkey?.toLowerCase()) return signer;
  return _attributedAuthor(target) ?? signer;
}

/// The author a relay-signed [target] names: its `actor`, else first `p`.
/// Only meaningful once the target's signer is known to be the relay.
String? _attributedAuthor(NostrEvent target) {
  final actor = target.getTagValue('actor');
  if (_isEditHex(actor)) return actor!.toLowerCase();
  for (final tag in target.tags) {
    if (tag.length >= 2 && tag[0] == 'p' && _isEditHex(tag[1])) {
      return tag[1].toLowerCase();
    }
  }
  return null;
}

/// What the cross-signer edits in [events] need before [latestMessageEdits] can
/// judge them: [owners] lists the authors whose verified owner could make an
/// edit, and [relayKey] says a target names an attributed author, which
/// counts only if the relay's signing key signed it. Edits by a message's
/// own signer need neither.
typedef EditAuthorityNeeds = ({List<String> owners, bool relayKey});

/// Computes [EditAuthorityNeeds] for the edits in [events].
EditAuthorityNeeds editAuthorityNeeds(List<NostrEvent> events) {
  Map<String, NostrEvent>? targets;
  final owners = <String>{};
  var relayKey = false;
  for (final edit in events) {
    if (edit.kind != EventKind.streamMessageEdit) continue;
    final targetId = editTargetId(edit.tags);
    if (targetId == null) continue;
    targets ??= {for (final event in events) event.id.toLowerCase(): event};
    final target = targets[targetId];
    if (target == null ||
        edit.pubkey.toLowerCase() == target.pubkey.toLowerCase()) {
      continue;
    }
    final attributed = _attributedAuthor(target);
    relayKey |= attributed != null;
    if (!_ownerMayEdit(edit, target)) continue;
    owners.add(target.pubkey.toLowerCase());
    if (attributed != null) owners.add(attributed);
  }
  return (owners: owners.toList()..sort(), relayKey: relayKey);
}
