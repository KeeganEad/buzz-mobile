import 'package:flutter/foundation.dart';

import '../profile/user_profile.dart';
import '../utils/string_utils.dart';
import 'identity_name_policy.dart';

/// Immutable naming facts known to this client, independent of any view.
///
/// Mobile's owner hint is the verified NIP-OA owner from the profile `auth`
/// tag (or agent directory). It is display ranking only, never authority.
@immutable
class IdentityNameSources {
  final Map<String, UserProfile> profiles;

  /// NIP-FI verified display names. They outrank every self-declared name.
  final Map<String, String> verifiedNames;
  final Set<String> agentPubkeys;
  final Map<String, String> agentDisplayNames;
  final Map<String, String> agentOwners;
  final String? viewer;

  const IdentityNameSources({
    this.profiles = const {},
    this.verifiedNames = const {},
    this.agentPubkeys = const {},
    this.agentDisplayNames = const {},
    this.agentOwners = const {},
    this.viewer,
  });

  static const empty = IdentityNameSources();

  /// The naming fact for [pubkey], or null when it is not a valid key.
  ///
  /// Name: non-blank profile display name, then agent-directory name, then
  /// [fallbackName], then the compact npub. The resolver trims the name.
  /// Owner: cached profile, then agent directory, then [fallbackOwner].
  NamingIdentity? factFor(
    String pubkey, {
    String? fallbackName,
    String? fallbackOwner,
    bool isAgent = false,
  }) {
    final key = pubkey.toLowerCase();
    if (!isHexPubkey(key)) return null;
    return _knownFor(
      key,
      fallbackName: fallbackName,
      fallbackOwner: fallbackOwner,
      isAgent: isAgent,
    ).identity(key);
  }

  /// What [factFor] knows of the valid lowercase [key] before it falls back
  /// to the compact npub, which costs an encoding per key.
  _Known _knownFor(
    String key, {
    String? fallbackName,
    String? fallbackOwner,
    bool isAgent = false,
  }) {
    final profile = profiles[key];
    final owner = (profile?.ownerPubkey ?? agentOwners[key] ?? fallbackOwner)
        ?.toLowerCase();
    return _Known(
      name:
          _nonBlank(verifiedNames[key]) ??
          _nonBlank(profile?.displayName) ??
          _nonBlank(agentDisplayNames[key]) ??
          _nonBlank(fallbackName),
      isAgent: isAgent || owner != null || agentPubkeys.contains(key),
      ownerPubkey: owner != null && isHexPubkey(owner) ? owner : null,
    );
  }

  /// Owner lookup fact: only a real, non-blank owner profile name.
  NamingIdentity? _ownerFact(String owner) {
    final name =
        _nonBlank(verifiedNames[owner]) ??
        _nonBlank(profiles[owner]?.displayName);
    return name == null ? null : NamingIdentity(pubkey: owner, name: name);
  }

  /// Resolves labels for one view. [candidates] is the view's comparison
  /// context (for example channel members); [agentPubkeys] adds view-local
  /// agent roles such as channel bots; [fallbackNames] supplies view-local
  /// names used only when no profile or directory name exists;
  /// [ownerPubkeys] supplies view-local owner hints (for example from a
  /// search result that is not cached yet), used only when no cached profile
  /// or directory owner exists.
  IdentityNames scope(
    Iterable<String> candidates, {
    Set<String> agentPubkeys = const {},
    Map<String, String> fallbackNames = const {},
    Map<String, String> ownerPubkeys = const {},
  }) => IdentityNames._(
    this,
    {
      for (final key in candidates)
        if (isHexPubkey(key.toLowerCase())) key.toLowerCase(),
    },
    {for (final key in agentPubkeys) key.toLowerCase()},
    {
      for (final MapEntry(:key, :value) in fallbackNames.entries)
        key.toLowerCase(): value,
    },
    {
      for (final MapEntry(:key, :value) in ownerPubkeys.entries)
        key.toLowerCase(): value,
    },
  );
}

/// Contextual display labels for one view's comparison context.
///
/// Labels are presentation only: keep the exact key for navigation, mentions,
/// and every identity-bound action. A key outside the context is resolved
/// against the context plus that key, as the contract requires for
/// historical or non-member references.
class IdentityNames {
  final IdentityNameSources _sources;
  final Set<String> _candidates;
  final Set<String> _agentPubkeys;
  final Map<String, String> _fallbackNames;
  final Map<String, String> _ownerPubkeys;
  final Map<String, ResolvedIdentityName?> _outside = {};
  final Map<String, _Known> _known = {};
  final Map<String, NamingIdentity> _facts = {};
  final Map<String, ResolvedIdentityName> _alone = {};
  bool _resolved = false;
  late final Map<String, ResolvedIdentityName> _members = () {
    _resolved = true;
    return _resolve(_candidates);
  }();
  final Map<String, Map<String, int>> _compact = {};

  IdentityNames._(
    this._sources,
    this._candidates,
    this._agentPubkeys,
    this._fallbackNames,
    this._ownerPubkeys,
  );

  /// The comparison context's lowercase keys.
  Set<String> get candidates => _candidates;

  /// The same comparison context and view-local facts, resolved against
  /// [sources]. A destination opened from this view (a sheet or route) uses
  /// it with its live sources, so its labels follow later profile and owner
  /// changes instead of keeping the opener's snapshot.
  IdentityNames withSources(IdentityNameSources sources) =>
      identical(sources, _sources)
      ? this
      : IdentityNames._(
          sources,
          _candidates,
          _agentPubkeys,
          _fallbackNames,
          _ownerPubkeys,
        );

  /// Owner keys of the context (or of [keys] only) whose profile is not
  /// cached yet. Callers load them so readable owner prefixes can appear;
  /// none are invented meanwhile.
  Set<String> missingOwnerProfiles([Iterable<String>? keys]) => {
    for (final key in keys?.map((key) => key.toLowerCase()) ?? _candidates)
      // The context's own keys are valid already.
      if (keys == null || isHexPubkey(key))
        if (_knownFor(key).ownerPubkey case final owner?
            when !_sources.profiles.containsKey(owner))
          owner,
  };

  /// What is known of the valid lowercase [key]. It is fixed for this
  /// scope's sources, so each key is derived once even though owner loading
  /// and resolution both read the whole context.
  _Known _knownFor(String key) => _known[key] ??= _sources._knownFor(
    key,
    fallbackName: _fallbackNames[key],
    fallbackOwner: _ownerPubkeys[key],
    isAgent: _agentPubkeys.contains(key),
  );

  /// The naming fact of the valid lowercase [key].
  NamingIdentity _factFor(String key) =>
      _facts[key] ??= _knownFor(key).identity(key);

  /// Resolves every member at once, for a view about to label all of them
  /// (the mention picker): each later member lookup then reads the result
  /// instead of checking that member alone first.
  void resolveAll() => _members;

  /// The resolved label and qualifier for [pubkey], or null for an invalid key.
  ResolvedIdentityName? resolve(String pubkey) {
    final key = pubkey.toLowerCase();
    if (_candidates.contains(key)) {
      // A row that asks for one member (a mention in a card) need not
      // resolve the whole context, which costs a pass over every member and
      // a compact npub for each one that has no name. Once the context is
      // resolved anyway, its result is the answer.
      return _resolved ? _members[key] : _alone[key] ??= _member(key);
    }
    return _outside.putIfAbsent(key, () {
      if (!isHexPubkey(key)) return null;
      return _unshared(key) ?? _resolve({..._candidates, key})[key];
    });
  }

  ResolvedIdentityName _member(String key) {
    final viewer = _sources.viewer;
    // The whole context is checked when it is resolved; keep that for a
    // viewer it would reject.
    if (viewer == null || isHexPubkey(viewer)) {
      if (_unshared(key) case final plain?) return plain;
    }
    return _members[key]!;
  }

  /// The label of the valid [key] when it is its plain name whatever the
  /// rest of the context holds: no other member is named the same, and no
  /// member's label can grow into it, as a name with the shape of a
  /// qualified label (an owner prefix, an agent mark or a key suffix) could.
  /// Such a name never collides, so it needs no qualifier and leaves the
  /// members' labels as they are. Null when the context has to be resolved.
  ResolvedIdentityName? _unshared(String key) {
    final named = _knownFor(key).name;
    final name = named == null ? _factFor(key).name : trimIdentityName(named);
    if (name.contains('\u2019s ') ||
        name.endsWith(' (agent)') ||
        name.contains(' \u00b7 ')) {
      return null;
    }
    final index = _memberIndex;
    final own = _candidates.contains(key) ? 1 : 0;
    final bool shared;
    if (named == null) {
      // Only its own compact npub: a member named exactly that, or another
      // unnamed member whose compact npub reads the same. A compact npub
      // starts with the key's first 15 bits, so only keys that share three
      // hex digits can read the same.
      shared =
          index.named.containsKey(name) ||
          (_compactIn(key.substring(0, 3))[name] ?? 0) > own;
    } else {
      // A name written exactly like a compact npub is also compared with the
      // unnamed members whose compact npub could read the same: those whose
      // key starts with the hex digits the name encodes, whatever the named
      // key's own digits.
      final digits = _compactNpubDigits(name);
      shared =
          (index.named[name] ?? 0) > own ||
          (digits != null && _compactIn(digits).containsKey(name));
    }
    return shared ? null : ResolvedIdentityName(name, null);
  }

  /// How many unnamed members carry each compact npub among those whose key
  /// starts with the three hex [digits]. Counted once per context, through
  /// [_factFor], so each key is encoded at most once even when the shared
  /// npub cache is full.
  Map<String, int> _compactIn(String digits) => _compact[digits] ??= () {
    final counts = <String, int>{};
    for (final key in _memberIndex.unnamed[digits] ?? const <String>[]) {
      final name = _factFor(key).name;
      counts[name] = (counts[name] ?? 0) + 1;
    }
    return counts;
  }();

  /// The context's members by what [_unshared] compares: how many carry each
  /// given name, and the unnamed ones by their key's first three hex digits.
  late final ({Map<String, int> named, Map<String, List<String>> unnamed})
  _memberIndex = () {
    final named = <String, int>{};
    final unnamed = <String, List<String>>{};
    for (final key in _candidates) {
      final name = _knownFor(key).name;
      if (name == null) {
        (unnamed[key.substring(0, 3)] ??= []).add(key);
      } else {
        final trimmed = trimIdentityName(name);
        named[trimmed] = (named[trimmed] ?? 0) + 1;
      }
    }
    return (named: named, unnamed: unnamed);
  }();

  /// The unambiguous display label for [pubkey], including any qualifier
  /// needed to distinguish identities with the same name and owner.
  /// A malformed key keeps its plain known name and is never disambiguated.
  String labelFor(String pubkey) =>
      resolve(pubkey)?.name ?? _plainName(pubkey.toLowerCase());

  /// Whether [pubkey] has a real name here: a profile, directory or view
  /// fallback name, not just the compact npub [labelFor] falls back to.
  bool hasName(String pubkey) {
    final key = pubkey.toLowerCase();
    return _nonBlank(_sources.verifiedNames[key]) != null ||
        _nonBlank(_sources.profiles[key]?.displayName) != null ||
        _nonBlank(_sources.agentDisplayNames[key]) != null ||
        _nonBlank(_fallbackNames[key]) != null;
  }

  /// Whether [pubkey] is an agent here: a bot role, agent directory entry
  /// or owned profile.
  bool isAgent(String pubkey) {
    final key = pubkey.toLowerCase();
    return isHexPubkey(key) && _knownFor(key).isAgent;
  }

  String _plainName(String key) =>
      _nonBlank(_sources.verifiedNames[key])?.trim() ??
      _nonBlank(_sources.profiles[key]?.displayName)?.trim() ??
      _nonBlank(_sources.agentDisplayNames[key])?.trim() ??
      _nonBlank(_fallbackNames[key])?.trim() ??
      shortPubkey(key);

  Map<String, ResolvedIdentityName> _resolve(Set<String> candidates) {
    final facts = <NamingIdentity>[];
    final owners = <String>{};
    for (final key in candidates) {
      final fact = _factFor(key);
      facts.add(fact);
      if (fact.ownerPubkey case final owner? when !candidates.contains(owner)) {
        owners.add(owner);
      }
    }
    // Owners outside the context are lookup facts, not collision candidates;
    // placing them first keeps a candidate's own fact preferred.
    final ownerFacts = [
      for (final owner in owners) ?_sources._ownerFact(owner),
    ];
    return resolveIdentityNames(
      [...ownerFacts, ...facts],
      viewer: _sources.viewer,
      candidates: candidates,
    );
  }
}

/// A key's naming facts short of its compact npub: [name] is null when no
/// source names it.
class _Known {
  const _Known({
    required this.name,
    required this.isAgent,
    required this.ownerPubkey,
  });
  final String? name;
  final bool isAgent;
  final String? ownerPubkey;

  NamingIdentity identity(String key) => NamingIdentity(
    pubkey: key,
    name: name ?? shortPubkey(key),
    isAgent: isAgent,
    ownerPubkey: ownerPubkey,
  );
}

/// The first three hex digits of every key whose compact npub could be
/// [name], or null when [name] is not shaped like one. [shortPubkey] gives a
/// valid key `npub1`, three bech32 characters carrying the key's first 15
/// bits, an ellipsis and four more characters.
String? _compactNpubDigits(String name) {
  if (name.length != 13 ||
      !name.startsWith('npub1') ||
      name.codeUnitAt(8) != 0x2026) {
    return null;
  }
  var bits = 0;
  for (var i = 5; i < 8; i++) {
    final value = _bech32.indexOf(name[i]);
    if (value < 0) return null;
    bits = bits << 5 | value;
  }
  return (bits >> 3).toRadixString(16).padLeft(3, '0');
}

const _bech32 = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

String? _nonBlank(String? value) {
  if (value == null) return null;
  final trimmed = trimIdentityName(value);
  return trimmed.isEmpty ? null : value;
}
