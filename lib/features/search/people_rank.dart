/// People ranking for main Search: the relay's page for a query, then the
/// people already cached on this device, ordered by how closely the viewer
/// relates to them and how well a name matches.
///
/// The match is the shared name rule ([foldedNameMatchTier]) with its
/// people-search tier on, as desktop search ranks people (buzz-app
/// `src/features/search/people-rank.ts`). A shown name scores its tier: 0 to
/// 3, or 4 when a query of several words matches the name's words in any
/// order (`rivera sam` for `Sam Rivera`). A relay row that only a hidden
/// profile name matches scores 5 plus that tier, after every shown name.
///
/// A row is ranked by the name its title shows, which is not always the name
/// the relay sent with it. A verified display name takes the title, and with
/// none the profile cache's name does, where it holds one
/// (`IdentityNameSources.factFor`). The name a title replaces is not shown. On
/// a relay row it is a hidden name, since the relay may have found the person
/// by it. A cached person is not found by it.
///
/// An exact name leads. Every other match is ordered by relationship band
/// ([PeopleBands]) first, then tier: the person the viewer DMs comes before
/// a stranger with the same name.
///
/// While the next query loads, the rows an earlier query listed are ranked
/// against the new text and stay where a name still matches it.
///
/// Text that is a public key ([typedPublicKey]) names its person exactly,
/// though no name matches it: that person is a match at tier 0. Nobody else
/// is listed for it, whatever they are named.
library;

import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../shared/mentions/name_match.dart';
import '../../shared/profile/user_profile.dart';
import '../../shared/utils/string_utils.dart';
import '../../shared/verified_profiles/verified_profile.dart';
import '../channels/channel_management_provider.dart';
import 'people_bands.dart';

/// The score of a hidden name that equals the query.
const _hiddenTier = 5;

/// The score of a relay row that no name matches, after the last hidden
/// tier (5 plus 4). A relay on the NIP-50 fallback matches other profile
/// fields, so the row is kept, last.
const _unmatchedTier = 10;

/// Order keys are a band times this, plus a matched tier (1 to 9) below it.
const _bandStride = 10;

/// Where a match at [tier] in [band] sorts; lower is earlier. An exact name
/// leads whatever the band, and a row no name matches trails whatever the
/// band. Between them the band decides before the tier, as desktop's
/// `searchOrder` does.
int _orderKey(int tier, int band) => switch (tier) {
  0 => 0,
  _unmatchedTier => _lastOrderKey,
  _ => 1 + band * _bandStride + tier,
};

const _lastOrderKey = 1 + peopleBandNone * _bandStride + _unmatchedTier;

/// A cached person whose shown name matches the query at [tier].
typedef CachedPersonMatch = ({DirectoryUser user, int tier});

/// A query as the name rule reads it: its [normalizeName] runes, and whether
/// any of them is whitespace. That is decided here, once per query, so a name
/// costs its own length to match however long the query is.
typedef _Needle = ({List<int> runes, bool spaced});

_Needle _needleOf(List<int> runes) =>
    (runes: runes, spaced: nameNeedleIsSpaced(runes));

_Needle _needle(String query) => _needleOf(normalizeName(query).runes.toList());

int? _better(int? best, String? name, _Needle needle) {
  if (name == null || best == 0) return best;
  final tier = foldedNameMatchTier(
    name,
    needle.runes,
    anyOrder: true,
    spaced: needle.spaced,
  );
  return tier != null && (best == null || tier < best) ? tier : best;
}

/// Whether [verified] names a row in place of the person's profile name. A
/// row's title is the verified display name whenever there is one
/// (`IdentityNameSources.factFor`).
bool _replacesProfileName(VerifiedProfile? verified) =>
    verified != null && verified.displayName.trim().isNotEmpty;

/// The best tier over the names a row shows: its verified display name, full
/// name and username, and [profileName], which is null where the verified
/// name replaces it.
int? _shownTier(
  String? profileName,
  VerifiedProfile? verified,
  _Needle needle,
) {
  var best = _better(null, profileName, needle);
  if (verified != null) {
    best = _better(best, verified.displayName, needle);
    best = _better(best, verified.fullName, needle);
    best = _better(best, verified.username, needle);
  }
  return best;
}

/// The profile name [user]'s row shows when no verified name replaces it:
/// the [cached] profile's, when it has one, else the row's own.
String? _profileName(DirectoryUser user, UserProfile? cached) {
  final name = cached?.displayName;
  return name != null && name.trim().isNotEmpty ? name : user.displayName;
}

int _relayTier(
  DirectoryUser user,
  VerifiedProfile? verified,
  UserProfile? cached,
  _Needle needle,
) {
  // Under a verified title the cached name is not shown either.
  final titled = _replacesProfileName(verified)
      ? null
      : _profileName(user, cached);
  final shown = _shownTier(titled, verified, needle);
  if (shown != null) return shown;
  // The row's own name, where the title is another, is matched though not
  // shown, whether or not the row lists it among the names the relay found
  // it by.
  var hidden = identical(titled, user.displayName)
      ? null
      : _better(null, user.displayName, needle);
  for (final name in user.searchNames) {
    hidden = _better(hidden, name, needle);
  }
  return hidden == null ? _unmatchedTier : _hiddenTier + hidden;
}

/// Runs the cached-name match off the UI isolate. Tests run it in place,
/// since fake time never delivers another isolate's result.
@visibleForTesting
Future<Int8List> Function(Int8List Function() match) debugRunCachedPeopleMatch =
    Isolate.run;

/// Most cached names [findCachedPeople] matches on the calling isolate: the
/// names people have, not the [_namesPerPerson] places kept for each person.
/// Folding and matching cost a few microseconds a name, so this many stay
/// within a few milliseconds; a larger cache is matched off the UI isolate.
const cachedPeopleInlineNames = 1000;

/// The names matched per cached person: the profile's display name, and the
/// verified display name, full name and username. The first is null when the
/// verified display name replaces it.
const _namesPerPerson = 4;

/// The cached people a search may list, and [_namesPerPerson] names for each,
/// null where a person has none. `nameCount` is how many they have in all.
typedef _Candidates = ({
  List<String> pubkeys,
  List<String?> names,
  int nameCount,
});

/// Most cache entries [findCachedPeople] reads in one turn of the event loop.
/// The profile cache has no size limit, and reading it is the part of a
/// cached lookup that cannot leave the UI isolate. A slice this long took
/// about a millisecond at most on a laptop, well inside a frame.
const cachedPeopleSliceEntries = 2000;

/// How [findCachedPeople] gives way between two slices: a zero-length timer,
/// so a frame and input waiting on the event loop run first, which a
/// microtask would not allow. Tests hold a lookup here.
@visibleForTesting
Future<void> Function() debugYieldCachedPeopleSlice = _nextTurn;

Future<void> _nextTurn() => Future<void>.delayed(Duration.zero);

/// A read of the profile caches for the people a search may list, in cache
/// order: [profiles] with a display name, then [verified] people with no
/// profile. Leaves out [self], [archived] identities and agents. Folds and
/// matches nothing.
///
/// The maps are read through their iterators, [read] entries at a time, so a
/// large cache can be read over several turns of the event loop. Both maps
/// are replaced, never changed in place, so a read that spans turns still
/// sees the maps it began with.
class _CandidateWalk {
  _CandidateWalk({
    required this.profiles,
    required this.verified,
    required this.self,
    required this.archived,
  }) : _profiles = profiles.entries.iterator,
       _verified = verified.entries.iterator,
       _left = profiles.length + verified.length;

  final Map<String, UserProfile> profiles;
  final Map<String, VerifiedProfile> verified;
  final String? self;
  final Set<String> archived;

  final Iterator<MapEntry<String, UserProfile>> _profiles;
  final Iterator<MapEntry<String, VerifiedProfile>> _verified;
  int _left;

  final _pubkeys = <String>[];
  final _names = <String?>[];
  var _nameCount = 0;

  /// Whether an entry of either map is still unread.
  bool get isUnfinished => _left > 0;

  /// The people found so far.
  _Candidates get candidates =>
      (pubkeys: _pubkeys, names: _names, nameCount: _nameCount);

  /// Reads the next [entries] entries, or as many as are left.
  void read(int entries) {
    for (var read = 0; read < entries && _left > 0; read++, _left--) {
      if (_profiles.moveNext()) {
        final MapEntry(key: pubkey, value: profile) = _profiles.current;
        if (profile.isAgent || _hidden(pubkey)) continue;
        final name = profile.displayName;
        final named = name != null && name.trim().isNotEmpty;
        final names = verified[pubkey];
        if (named || names != null) _add(pubkey, named ? name : null, names);
      } else if (_verified.moveNext()) {
        final MapEntry(key: pubkey, value: names) = _verified.current;
        if (!profiles.containsKey(pubkey) && !_hidden(pubkey)) {
          _add(pubkey, null, names);
        }
      }
    }
  }

  bool _hidden(String pubkey) => pubkey == self || archived.contains(pubkey);

  void _add(String pubkey, String? displayName, VerifiedProfile? verified) {
    _pubkeys.add(pubkey);
    // A cached person is found by a name their row shows. The verified
    // display name is its title, so the profile name it replaces matches
    // nothing here, as in desktop search, whose cache keeps only the
    // verified names of such a person.
    _addName(_replacesProfileName(verified) ? null : displayName);
    _addName(verified?.displayName);
    _addName(verified?.fullName);
    _addName(verified?.username);
  }

  void _addName(String? name) {
    _names.add(name);
    if (name != null) _nameCount++;
  }
}

/// The cached people a search may list ([_CandidateWalk]), read in one go.
_Candidates _candidates({
  required Map<String, UserProfile> profiles,
  required Map<String, VerifiedProfile> verified,
  required String? self,
  required Set<String> archived,
}) {
  final walk = _CandidateWalk(
    profiles: profiles,
    verified: verified,
    self: self,
    archived: archived,
  );
  walk.read(profiles.length + verified.length);
  return walk.candidates;
}

/// Each person's best tier for [query] over their [names], or -1 for no
/// match. Top-level, taking only strings, so it can run on another isolate.
Int8List _matchTiers(String query, List<String?> names) =>
    matchCachedNames(normalizeName(query).runes.toList(), names);

/// [_matchTiers] for a query whose [normalizeName] runes are [runes].
///
/// Linear in [names], and no slower for a long query: the query is read once
/// for its whitespace, and a name then costs its own length. A query of
/// several words is also read, for each name of two words or more, as far as
/// its first word the name lacks and the gap after that word; search asks
/// with capped text, which bounds that.
@visibleForTesting
Int8List matchCachedNames(List<int> runes, List<String?> names) {
  final needle = _needleOf(runes);
  final tiers = Int8List(names.length ~/ _namesPerPerson);
  for (var person = 0; person < tiers.length; person++) {
    int? best;
    final first = person * _namesPerPerson;
    for (var at = first; at < first + _namesPerPerson; at++) {
      best = _better(best, names[at], needle);
    }
    tiers[person] = best ?? -1;
  }
  return tiers;
}

Future<Int8List> _matchTiersOffIsolate(String query, List<String?> names) =>
    debugRunCachedPeopleMatch(() => _matchTiers(query, names));

/// The matched [candidates] as rows, in cache order.
List<CachedPersonMatch> _matches(
  _Candidates candidates,
  Int8List tiers,
  Map<String, UserProfile> profiles,
) {
  final matches = <CachedPersonMatch>[];
  for (var person = 0; person < tiers.length; person++) {
    final tier = tiers[person];
    if (tier < 0) continue;
    final pubkey = candidates.pubkeys[person];
    final profile = profiles[pubkey];
    final first = person * _namesPerPerson;
    matches.add((
      user: DirectoryUser(
        pubkey: pubkey,
        // The name the row shows, which its initial is taken from: the
        // profile's, or the verified display name where that replaces it or
        // there is none.
        displayName: candidates.names[first] ?? candidates.names[first + 1],
        avatarUrl: profile?.avatarUrl,
        nip05Handle: profile?.nip05Handle,
      ),
      tier: tier,
    ));
  }
  return matches;
}

/// The cached person a typed public [key] names, at tier 0, under the rules
/// [_candidates] applies. Two map reads, whatever the cache size.
List<CachedPersonMatch> _cachedByKey(
  String key, {
  required Map<String, UserProfile> profiles,
  required Map<String, VerifiedProfile> verified,
  required String? self,
  required Set<String> archived,
}) {
  final candidates = _candidates(
    profiles: {key: ?profiles[key]},
    verified: {key: ?verified[key]},
    self: self,
    archived: archived,
  );
  // Zero-filled: every candidate is at tier 0.
  return _matches(candidates, Int8List(candidates.pubkeys.length), profiles);
}

/// The cached people whose shown name matches [query], in cache order:
/// [profiles] with a display name, then [verified] people with no profile.
/// Leaves out [self], [archived] identities and agents. Both maps are keyed
/// by lowercase public key, as [self] and [archived] are. A [query] that is
/// a public key finds only the person it names, by key.
///
/// One pass over both maps, with at most four names matched per person. It
/// runs on the calling isolate whatever the cache size: search uses
/// [findCachedPeople].
List<CachedPersonMatch> cachedPeopleMatches(
  String query, {
  required Map<String, UserProfile> profiles,
  required Map<String, VerifiedProfile> verified,
  String? self,
  Set<String> archived = const {},
}) {
  if (typedPublicKey(query) case final key?) {
    return _cachedByKey(
      key,
      profiles: profiles,
      verified: verified,
      self: self,
      archived: archived,
    );
  }
  // An empty query matches every name, which would list the whole cache.
  if (normalizeName(query).isEmpty) return const [];
  final candidates = _candidates(
    profiles: profiles,
    verified: verified,
    self: self,
    archived: archived,
  );
  return _matches(candidates, _matchTiers(query, candidates.names), profiles);
}

/// [cachedPeopleMatches] for search, which keeps a cache of any size from
/// holding the UI isolate for long.
///
/// The caches are read [cachedPeopleSliceEntries] entries at a time, with a
/// turn of the event loop between two slices, so a frame or a keystroke
/// waits for one slice at most. A cache that fits in one slice is read in
/// place, with no wait. After each wait [superseded] says whether the lookup
/// is still wanted; one that is not reads no further and finds nobody.
///
/// The matching then runs off the UI isolate when the people the lookup may
/// list have more than [cachedPeopleInlineNames] names between them: at
/// 10,000 profiles folding and matching every name takes tens of
/// milliseconds. Only the name strings go to the other isolate, and its
/// result is not copied back.
Future<List<CachedPersonMatch>> findCachedPeople(
  String query, {
  required Map<String, UserProfile> profiles,
  required Map<String, VerifiedProfile> verified,
  String? self,
  Set<String> archived = const {},
  bool Function()? superseded,
}) async {
  if (typedPublicKey(query) case final key?) {
    return _cachedByKey(
      key,
      profiles: profiles,
      verified: verified,
      self: self,
      archived: archived,
    );
  }
  if (normalizeName(query).isEmpty) return const [];
  final walk = _CandidateWalk(
    profiles: profiles,
    verified: verified,
    self: self,
    archived: archived,
  );
  walk.read(cachedPeopleSliceEntries);
  while (walk.isUnfinished) {
    await debugYieldCachedPeopleSlice();
    if (superseded != null && superseded()) return const [];
    walk.read(cachedPeopleSliceEntries);
  }
  final candidates = walk.candidates;
  final names = candidates.names;
  final tiers = candidates.nameCount <= cachedPeopleInlineNames
      ? _matchTiers(query, names)
      : await _matchTiersOffIsolate(query, names);
  return _matches(candidates, tiers, profiles);
}

/// The first [limit] people for [query]: this query's [relay] rows, then the
/// [stale] rows an earlier query listed, then the [cached] matches not among
/// either. A person whose name equals the query leads; the rest are ordered
/// by their band in [bands], then by tier. Ties keep the given order, so
/// equal matches stay as the relay ranked them.
///
/// A relay row keeps its own facts and is never dropped: one that no name
/// matches goes last. That keep is for this query's answer only: a [stale]
/// row stays while a shown or hidden name of it matches [query], and is
/// dropped otherwise. A dropped row does not stand for its person, who is
/// still listed by a later [stale] row or a [cached] match. [verified] names
/// the rows' verified profiles, and [profiles] is the profile cache, keyed
/// by lowercase public key: a relay or earlier row is ranked by the name its
/// title shows, which is the cached name where the row has no verified one.
/// Its own name is then a hidden name.
///
/// When [query] is a public key, only the person it names is listed, by
/// their relay row, earlier row or cached match, in that order of choice.
/// Every other row is dropped, a relay row included. A profile name is
/// whatever its owner chose, another person's key among them, and a tap on a
/// row so named would open a conversation with its owner, under the key the
/// viewer typed.
List<DirectoryUser> rankSearchPeople(
  String query, {
  required int limit,
  List<DirectoryUser> relay = const [],
  List<DirectoryUser> stale = const [],
  List<CachedPersonMatch> cached = const [],
  Map<String, VerifiedProfile> verified = const {},
  Map<String, UserProfile> profiles = const {},
  PeopleBands bands = PeopleBands.none,
}) {
  final needle = _needle(query);
  // Text that folds to nothing matches every name alike: keep relay order,
  // and no earlier row, since none can be said to match.
  if (needle.runes.isEmpty) return relay.take(limit).toList();
  // One list per order key, filled in candidate order: a stable order with
  // no sort, however many cached people match.
  final ordered = [
    for (var key = 0; key <= _lastOrderKey; key++) <DirectoryUser>[],
  ];
  final seen = <String>{};
  final key = typedPublicKey(query);
  // A typed key lists its owner alone: no name is matched against it.
  bool unlisted(String pubkey) => key != null && pubkey != key;
  int tierOf(DirectoryUser user, String pubkey) => pubkey == key
      ? 0
      : _relayTier(user, verified[pubkey], profiles[pubkey], needle);
  void place(DirectoryUser user, String pubkey, int tier) =>
      ordered[_orderKey(tier, bands.of(pubkey))].add(user);
  for (final user in relay) {
    final pubkey = user.pubkey.toLowerCase();
    if (unlisted(pubkey) || !seen.add(pubkey)) continue;
    place(user, pubkey, tierOf(user, pubkey));
  }
  for (final user in stale) {
    final pubkey = user.pubkey.toLowerCase();
    if (unlisted(pubkey) || seen.contains(pubkey)) continue;
    final tier = tierOf(user, pubkey);
    // A dropped row leaves its person to a later row or a cached match.
    if (tier == _unmatchedTier) continue;
    seen.add(pubkey);
    place(user, pubkey, tier);
  }
  for (final (:user, :tier) in cached) {
    final pubkey = user.pubkey.toLowerCase();
    if (!unlisted(pubkey) && seen.add(pubkey)) place(user, pubkey, tier);
  }
  return [for (final rows in ordered) ...rows].take(limit).toList();
}
