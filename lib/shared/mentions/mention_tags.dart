/// Mention tags on channel messages (portable mention rules, section 8).
///
/// A `["p", key]` tag addresses and notifies a recipient. A two-field
/// `["mention", key]` tag names a reference for display only. A three-field
/// `mention` tag is display metadata for an addressed agent, not a reference.
library;

/// The most keys in one list.
const maxMentionTagKeys = 32;

final _key = RegExp(r'^[0-9a-f]{64}$');

/// Whether [key] is a lowercase 64-hex public key.
bool isMentionKey(String key) => _key.hasMatch(key);

/// Whether [tags] address [pubkey] through a `p` tag. A workflow message's
/// owner attribution, `["p", <owner>, "", "owner"]` beside
/// `["buzz:workflow", "true"]`, names who owns the message rather than whom it
/// addresses, so it does not count. The relay adds a plain `p` tag when a
/// workflow does mention its owner. This matches the relay's
/// `is_workflow_owner_attribution`.
///
/// Unread catch-up asks this of every message it reads, most of which carry
/// no `p` tag, so it is one pass that does nothing for the other tags.
bool tagsAddress(Iterable<List<String>> tags, String pubkey) {
  String? normalized;
  var workflow = false;
  var ownerAttribution = false;
  for (final tag in tags) {
    if (tag.length < 2) continue;
    final name = tag[0];
    if (name == 'p') {
      if (tag[1].toLowerCase() != (normalized ??= pubkey.toLowerCase())) {
        continue;
      }
      // Any other `p` tag for the key addresses it, workflow or not.
      if (tag.length < 4 || tag[3] != 'owner') return true;
      ownerAttribution = true;
    } else if (name == 'buzz:workflow' && tag.length == 2 && tag[1] == 'true') {
      workflow = true;
    }
  }
  return ownerAttribution && !workflow;
}

/// The lowercase keys [tags] address, as [tagsAddress] decides for each key,
/// in one pass over the tags. A `p` key in any case counts, as notifications
/// match it.
Set<String> addressedKeys(Iterable<List<String>> tags) {
  final plain = <String>{};
  final owner = <String>{};
  var workflow = false;
  for (final tag in tags) {
    if (tag.length < 2) continue;
    if (tag[0] == 'p') {
      final key = tag[1].toLowerCase();
      if (!isMentionKey(key)) continue;
      (tag.length < 4 || tag[3] != 'owner' ? plain : owner).add(key);
    } else if (tag[0] == 'buzz:workflow' &&
        tag.length == 2 &&
        tag[1] == 'true') {
      workflow = true;
    }
  }
  return workflow ? plain : {...plain, ...owner};
}

/// Why a writer refused a message's mention tags.
enum MentionTagError { notMember, invalid, tooMany }

class MentionTagException implements Exception {
  final MentionTagError error;
  const MentionTagException(this.error);

  @override
  String toString() => switch (error) {
    MentionTagError.notMember =>
      'A mentioned person is not in this conversation',
    MentionTagError.invalid => 'A mention has an invalid key',
    MentionTagError.tooMany => 'A message can mention at most 32 people',
  };
}

/// The ordered `p` and `mention` tags for one message. [members] must hold
/// the channel members, including the sender. Throws [MentionTagException]
/// instead of dropping or converting a bad key.
List<List<String>> writeMentionTags({
  required Iterable<String> recipients,
  required Iterable<String> references,
  required Set<String> members,
}) {
  List<String> unique(Iterable<String> keys) {
    final list = <String>[];
    for (final key in keys) {
      if (!isMentionKey(key)) {
        throw const MentionTagException(MentionTagError.invalid);
      }
      if (!list.contains(key)) list.add(key);
    }
    if (list.length > maxMentionTagKeys) {
      throw const MentionTagException(MentionTagError.tooMany);
    }
    return list;
  }

  final p = unique(recipients);
  final mention = unique(references);
  if (p.any((key) => !members.contains(key))) {
    throw const MentionTagException(MentionTagError.notMember);
  }
  return [
    for (final key in p) ['p', key],
    for (final key in mention) ['mention', key],
  ];
}

/// The keys a message addresses ([mentions]) and names without notifying
/// ([references]), in first-seen order. Invalid keys are ignored. A key in
/// both lists is addressed.
({List<String> mentions, List<String> references}) readMentionTags(
  Iterable<List<String>> tags,
) {
  final mentions = <String>[];
  final references = <String>[];
  for (final tag in tags) {
    if (tag.length < 2 || !isMentionKey(tag[1])) continue;
    if (tag[0] == 'p') {
      if (!mentions.contains(tag[1])) mentions.add(tag[1]);
    } else if (tag[0] == 'mention' && tag.length == 2) {
      if (!references.contains(tag[1])) references.add(tag[1]);
    }
  }
  return (mentions: mentions, references: references);
}

/// Every key a message names, for resolving profile names.
Set<String> mentionedPubkeysFromTags(Iterable<List<String>> tags) {
  final read = readMentionTags(tags);
  return {...read.mentions, ...read.references};
}

/// Whether [tags] mark a thread reply's channel copy
/// (`buzz:sent-from-thread`). The copy names everyone as a reference so no
/// one is notified twice, so its tags can't say whom the reply notified.
bool isThreadChannelCopy(Iterable<List<String>> tags) =>
    tags.any((tag) => tag.isNotEmpty && tag[0] == 'buzz:sent-from-thread');

/// Whether [tags] mark a forwarded message (`buzz:forward`). A forward
/// quotes the original without its recipients, so its tags can't say whom
/// the original notified.
bool isForwardedMessage(Iterable<List<String>> tags) =>
    tags.any((tag) => tag.isNotEmpty && tag[0] == 'buzz:forward');
