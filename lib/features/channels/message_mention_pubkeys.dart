import '../../shared/profile/user_profile.dart';

/// Semantic recipients for an outgoing mobile message.
///
/// Explicit mentions are always preserved. In a DM ([dmPartners] non-null),
/// the partner from [dmImplicitPartner] is also addressed with a `p` tag
/// without inserting a visible `@mention`. Outside a DM, only explicit
/// mentions are addressed. [knownAgentPubkeys] and [profiles] are read only
/// when a 1:1 partner isn't already mentioned, so other sends never build the
/// directory or decode the profile cache.
List<String> messageMentionPubkeys({
  required String? senderPubkey,
  required Iterable<String> explicitMentions,
  Iterable<String>? dmPartners,
  Set<String> Function() knownAgentPubkeys = _noAgents,
  Map<String, UserProfile> Function() profiles = _noProfiles,
}) {
  final sender = senderPubkey?.toLowerCase();
  final mentioned = [
    for (final mention in explicitMentions)
      if (mention.trim().isNotEmpty) mention.toLowerCase(),
  ];
  final implicit = dmPartners == null
      ? null
      : dmImplicitPartner(
          dmPartners.where((partner) => partner.toLowerCase() != sender),
          alreadyTagged: mentioned.toSet(),
          knownAgentPubkeys: knownAgentPubkeys,
          profiles: profiles,
        );

  final seen = <String>{?sender};
  return [
    for (final candidate in [...mentioned, ?implicit])
      if (seen.add(candidate)) candidate,
  ];
}

Set<String> _noAgents() => const {};

Map<String, UserProfile> _noProfiles() => const {};

/// The 1:1 DM partner the app positively knows is an agent: in the agent
/// directory ([knownAgentPubkeys]), or a cached profile with an owner or an
/// agent declaration. Unlike [dmImplicitPartner], a missing or undecided
/// profile isn't counted, so a queued row can keep this decision without
/// keeping a fallback tag that a later profile would have dropped.
String? dmKnownAgentPartner(
  Iterable<String> partners, {
  Set<String> alreadyTagged = const {},
  required Set<String> Function() knownAgentPubkeys,
  required Map<String, UserProfile> Function() profiles,
}) {
  final keys = {
    for (final partner in partners)
      if (partner.trim().isNotEmpty) partner.toLowerCase(),
  };
  if (keys.length != 1) return null;
  final key = keys.single;
  if (alreadyTagged.contains(key)) return null;
  if (profiles()[key]?.wakesInDm == true) return key;
  return knownAgentPubkeys().contains(key) ? key : null;
}

/// The DM partner a message tags without a typed mention, like desktop: only
/// a 1:1 DM's other member, and only when it is an agent, because a hosted
/// agent wakes only on a `p` tag naming it and a `p` tag on a person is a
/// mention that gets through their mute. Group DMs get typed mentions only.
///
/// Decided from what the app already holds, with no waiting: the partner is
/// an agent when it is in the agent directory ([knownAgentPubkeys]) or its
/// cached profile has an owner or declares itself an agent. A partner with no
/// cached profile, or one whose declaration isn't known yet, is tagged too,
/// since a missed agent wake is worse than one stray tag on a person.
String? dmImplicitPartner(
  Iterable<String> partners, {
  Set<String> alreadyTagged = const {},
  required Set<String> Function() knownAgentPubkeys,
  required Map<String, UserProfile> Function() profiles,
}) {
  final keys = {
    for (final partner in partners)
      if (partner.trim().isNotEmpty) partner.toLowerCase(),
  };
  if (keys.length != 1) return null;
  final key = keys.single;
  if (alreadyTagged.contains(key)) return null;
  final profile = profiles()[key];
  if (profile == null || profile.wakesInDm || profile.declaresAgent == null) {
    return key;
  }
  return knownAgentPubkeys().contains(key) ? key : null;
}
