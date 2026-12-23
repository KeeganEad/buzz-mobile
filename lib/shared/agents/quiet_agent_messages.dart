import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../extensions/quiet_agent_scopes.dart';
import '../mentions/agent_identity_provider.dart';
import '../profile/user_cache_provider.dart';
import '../profile/user_profile.dart';
import '../profile/verified_profile_owner.dart';
import '../relay/relay.dart';
import 'is_quiet_agent_message.dart';

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// What the classifier remembers for the active community and identity.
class _QuietMemo {
  _QuietMemo(this.quiet);

  static const _limit = 10000;

  /// Messages found quiet in conversations extensions named, so a message
  /// stays quiet after its conversation leaves every list. Shared with the
  /// earlier memos for this community and identity (see [_quietIdsProvider]).
  /// Bounded, oldest first out.
  final Set<String> quiet;

  /// Senders whose profile was asked for so their agent status is known,
  /// since this community and identity became active.
  final asked = <String>{};

  void remember(String id) {
    if (!quiet.add(id)) return;
    if (quiet.length > _limit) quiet.remove(quiet.first);
  }
}

/// Quiet message ids by community and identity, kept until the app quits
/// (the newest [_QuietMemo._limit] of each) so switching away and back
/// keeps them quiet. One set per community and
/// identity used this run, each bounded by [_QuietMemo._limit].
final _quietIdsProvider = Provider<Map<String, Set<String>>>((ref) => {});

final _quietMemoProvider = Provider<_QuietMemo>((ref) {
  final relay = ref.watch(relayConfigProvider.select((c) => c.baseUrl));
  final me = ref.watch(myPubkeyProvider);
  return _QuietMemo(
    ref.read(_quietIdsProvider).putIfAbsent('$relay $me', () => <String>{}),
  );
});

/// The verified owner of each cached profile whose owner attestation has
/// been checked, so the classifier rebuilds only when one changes.
///
/// The classifier never checks an attestation itself: that is elliptic-curve
/// work, so unchecked ones go to [VerifiedOwnersNotifier], which checks them
/// off the UI isolate, and their senders count as people until it finishes.
@immutable
class _ProfileOwners {
  const _ProfileOwners(this.owners, [this.unchecked = const []]);

  final Map<String, String> owners;

  /// Signed profiles not checked yet. Not part of equality: the provider
  /// queues them each time it builds.
  final List<NostrEvent> unchecked;

  /// One pass over the user cache, with no cryptography.
  static _ProfileOwners of(Map<String, UserProfile> cache) {
    final owners = <String, String>{};
    final unchecked = <NostrEvent>[];
    for (final MapEntry(:key, :value) in cache.entries) {
      final evidence = value.ownerEvidence;
      if (evidence == null) continue;
      switch (checkedEvidenceOwner(evidence, key)) {
        case null:
          unchecked.add(evidence);
        case (owner: final owner?):
          owners[key] = owner.toLowerCase();
        case (owner: null):
          break;
      }
    }
    return _ProfileOwners(owners, unchecked);
  }

  @override
  bool operator ==(Object other) =>
      other is _ProfileOwners && mapEquals(other.owners, owners);

  @override
  int get hashCode => Object.hashAllUnordered(
    owners.entries.map((entry) => Object.hash(entry.key, entry.value)),
  );
}

/// Which messages are quiet: an `audience: agents` message anywhere, and an
/// agent's message in a conversation an extension named quiet for agents.
///
/// A sender is an agent when the relay's agent directory lists it or its
/// profile carries a verified owner attestation. A message signed by a
/// person with one `relayed-from` tag naming an agent that person verifiably
/// owns is that agent's, but only inside a named conversation. Ownership
/// comes only from the agent's own signed profile, checked whole (its id,
/// signature and the attestation's conditions); the directory's owner list
/// checks the attestation alone, so it doesn't count here. Anyone else,
/// including a sender whose profile hasn't loaded or been checked yet, is a
/// person. Agents' mentions of the viewer stay quiet too. A message found
/// quiet stays quiet for this community and identity until the app quits,
/// while it is among the newest 10,000 found quiet there.
///
/// Direct messages are never quiet for an agent, even in a named channel:
/// callers pass the channel's type, and a DM, or a channel whose type isn't
/// known yet, counts as before. The scopes can't drop DMs themselves,
/// because channel types come from the channel list, which reads this
/// classifier.
class QuietAgentMessages {
  QuietAgentMessages._(
    this._scopes,
    this._memo, {
    Set<String> directoryAgents = const {},
    Map<String, String> profileOwners = const {},
  }) : _directoryAgents = directoryAgents,
       _profileOwners = profileOwners;

  final QuietAgentScopes _scopes;
  final _QuietMemo _memo;
  final Set<String> _directoryAgents;
  final Map<String, String> _profileOwners;

  /// Whether [event] is quiet. [channelType] is the type of its channel
  /// (`null` when not known yet). [channelId] overrides the event's own `h`
  /// tag, for a caller that already knows the channel.
  bool isQuiet(
    NostrEvent event, {
    required String? channelType,
    String? channelId,
  }) {
    if (isQuietAgentMessage(event.tags)) return true;
    if (_memo.quiet.contains(event.id)) return true;
    if (!isNamedAgents(event, channelType: channelType, channelId: channelId)) {
      return false;
    }
    _memo.remember(event.id);
    return true;
  }

  /// Whether [event] is an agent's in a conversation an extension named, by
  /// this classifier alone: unlike [isQuiet] it neither reads nor adds to
  /// the messages remembered as quiet.
  bool isNamedAgents(
    NostrEvent event, {
    required String? channelType,
    String? channelId,
  }) {
    if (!_inScope(event, channelId, channelType)) return false;
    final signer = event.pubkey.toLowerCase();
    return _isAgent(signer) || _relayedAgent(event, signer) != null;
  }

  /// Whether any of [channelId]'s messages could be quiet for an agent.
  bool names(String channelId) => _scopes.names(channelId);

  /// The identities whose profiles would say whether [event], in a named
  /// conversation, is an agent's: its signer when nothing says yet that it is
  /// an agent or that it relayed this message for an agent it owns, and the
  /// agent its `relayed-from` tag names when that agent's owner isn't known
  /// yet. Each is returned once per community and identity.
  List<String> unknownSenders(
    NostrEvent event, {
    required String? channelType,
    String? channelId,
  }) {
    if (!_inScope(event, channelId, channelType)) return const [];
    final signer = event.pubkey.toLowerCase();
    final relayed = _relayedFrom(event, signer);
    final verified = relayed != null && _profileOwners[relayed] == signer;
    return [
      if (!verified && !_isAgent(signer) && _hex64.hasMatch(signer)) signer,
      if (relayed != null && !_profileOwners.containsKey(relayed)) relayed,
    ].where(_memo.asked.add).toList();
  }

  bool _inScope(NostrEvent event, String? channelId, String? channelType) {
    if (_scopes.isEmpty) return false;
    // Unknown counts as a DM until the channel list says otherwise.
    if (channelType == null || channelType == 'dm') return false;
    if (!EventKind.channelMessageEventKinds.contains(event.kind)) return false;
    final channel = channelId ?? event.channelId;
    if (channel == null) return false;
    return _scopes.covers(channel, event.threadReference.rootId ?? event.id);
  }

  bool _isAgent(String pubkey) =>
      _directoryAgents.contains(pubkey) || _profileOwners.containsKey(pubkey);

  /// The agent a relayed message verifiably came from: [_relayedFrom]'s
  /// agent, when its checked profile names the signer as its owner.
  String? _relayedAgent(NostrEvent event, String signer) {
    final agent = _relayedFrom(event, signer);
    return agent != null && _profileOwners[agent] == signer ? agent : null;
  }

  /// The agent a stream message says it was relayed from: its one
  /// well-formed `relayed-from` tag, naming a key other than the signer.
  /// Ownership isn't checked here.
  static String? _relayedFrom(NostrEvent event, String signer) {
    if (event.kind != EventKind.streamMessage) return null;
    String? agent;
    for (final tag in event.tags) {
      if (tag.isEmpty || tag[0] != 'relayed-from') continue;
      if (agent != null || tag.length < 2) return null;
      agent = tag[1];
    }
    if (agent == null || !_hex64.hasMatch(agent) || agent == signer) {
      return null;
    }
    return agent;
  }
}

/// The classifier for the active community and identity. It reads agent
/// facts only while an extension names a conversation, so a build without
/// such an extension pays nothing for it.
final quietAgentMessagesProvider = Provider<QuietAgentMessages>((ref) {
  final memo = ref.watch(_quietMemoProvider);
  final scopes = ref.watch(quietAgentScopesProvider);
  if (scopes.isEmpty) return QuietAgentMessages._(scopes, memo);
  return QuietAgentMessages._(
    scopes,
    memo,
    directoryAgents: ref.watch(knownAgentPubkeysProvider),
    profileOwners: ref.watch(_profileOwnersProvider).owners,
  );
});

/// Asks for the profiles that say whether [keys] are agents (see
/// [QuietAgentMessages.unknownSenders]). One the agent directory's owner
/// read already fetched is admitted from there; the rest are looked up in
/// the background, behind any lookup someone is waiting on.
void requestSenderProfiles(Ref ref, Iterable<String> keys) {
  final known = agentDirectoryProfiles(ref);
  final cache = ref.read(userCacheProvider.notifier);
  final fetched = <NostrEvent>[];
  final rest = <String>[];
  for (final key in keys) {
    if (known[key] case final event?) {
      fetched.add(event);
    } else {
      rest.add(key);
    }
  }
  if (fetched.isNotEmpty) {
    // Profiles that can't be stored leave their senders counted as people.
    unawaited(cache.admit(fetched).catchError((Object _) => false));
  }
  if (rest.isNotEmpty) cache.requestInBackground(rest);
}

final _profileOwnersProvider = Provider<_ProfileOwners>((ref) {
  ref.watch(verifiedOwnersProvider);
  final owners = _ProfileOwners.of(ref.watch(userCacheProvider));
  ref.read(verifiedOwnersProvider.notifier).verify(owners.unchecked);
  return owners;
});
