import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/search/people_bands.dart';
import 'package:buzz/features/search/people_rank.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:flutter_test/flutter_test.dart';

String _key(String name) => name.codeUnits
    .map((unit) => unit.toRadixString(16))
    .join()
    .padRight(64, '0');

/// A relay row: `shown` is its display name, `hidden` its other kind:0 name.
DirectoryUser _relay(String id, {String? shown, String? hidden}) =>
    DirectoryUser(
      pubkey: _key(id),
      displayName: shown,
      searchNames: [?shown, ?hidden],
    );

VerifiedProfile _verified(String display, {String? full, String? username}) =>
    VerifiedProfile(
      displayName: display,
      username: username ?? display.toLowerCase(),
      fullName: full,
      issuerLabel: 'Example Org',
      verifiedAt: 1,
      checked: true,
      multipleIssuers: false,
    );

CachedPersonMatch _cached(String id, String name, int tier) =>
    (user: DirectoryUser(pubkey: _key(id), displayName: name), tier: tier);

/// A query's runes, counting each read of one.
class _CountedRunes extends ListBase<int> {
  _CountedRunes(this._runes);

  final List<int> _runes;
  var reads = 0;

  @override
  int get length => _runes.length;

  @override
  set length(int length) => throw UnsupportedError('fixed length');

  @override
  int operator [](int index) {
    reads++;
    return _runes[index];
  }

  @override
  void operator []=(int index, int value) => throw UnsupportedError('fixed');
}

/// A profile cache map, telling [onRead] of each entry a walk reads from it.
class _CountedCache<V> extends MapView<String, V> {
  _CountedCache(super.map, this.onRead);

  final void Function() onRead;

  @override
  Iterable<MapEntry<String, V>> get entries => super.entries.map((entry) {
    onRead();
    return entry;
  });
}

const _viewer = 'viewer';

/// A listed channel the viewer has joined, unless a row says otherwise.
Channel _channel(
  String id, {
  String type = 'stream',
  List<String> participants = const [],
  bool joined = true,
  bool archived = false,
}) => Channel(
  id: id,
  name: id,
  channelType: type,
  visibility: type == 'dm' ? 'private' : 'open',
  description: '',
  createdBy: _key(_viewer),
  createdAt: DateTime.utc(2026),
  memberCount: 0,
  participantPubkeys: [for (final id in participants) _key(id)],
  isMember: joined,
  archivedAt: archived ? DateTime.utc(2026) : null,
);

Channel _dm(String id, List<String> participants) =>
    _channel(id, type: 'dm', participants: participants);

List<ChannelMember> _roster(Iterable<String> ids) => [
  for (final id in ids)
    ChannelMember(
      pubkey: _key(id),
      role: 'member',
      joinedAt: DateTime.utc(2026),
    ),
];

void main() {
  // Each row: the query, the relay's page in relay order, the cached matches
  // in cache order, the names the profile cache holds, and the ids expected,
  // best first.
  final ranking =
      <
        ({
          String name,
          String query,
          List<DirectoryUser> relay,
          List<DirectoryUser> stale,
          List<CachedPersonMatch> cached,
          Map<String, VerifiedProfile> verified,
          Map<String, String> profiles,
          List<String> expected,
        })
      >[
        (
          name: 'tiers 0 to 3 order shown names, whatever the relay order',
          query: 'sam',
          relay: [
            _relay('later-prefix', shown: 'Ana Samson'),
            _relay('later-word', shown: 'Ana Sam'),
            _relay('prefix', shown: 'Samir'),
            _relay('exact', shown: 'Sam'),
          ],
          stale: const [],
          cached: const [],
          verified: const {},
          profiles: const {},
          expected: ['exact', 'prefix', 'later-word', 'later-prefix'],
        ),
        (
          name: 'case and accents fold',
          query: 'JOSE',
          relay: [
            _relay('prefix', shown: 'Josefa'),
            _relay('exact', shown: 'José'),
          ],
          stale: const [],
          cached: const [],
          verified: const {},
          profiles: const {},
          expected: ['exact', 'prefix'],
        ),
        (
          name: 'a hidden name ranks after every shown name, by its own tier',
          query: 'sriv',
          relay: [
            _relay('hidden-prefix', shown: 'Bea', hidden: 'srivastava'),
            _relay('hidden-exact', shown: 'Ace', hidden: 'sriv'),
            _relay('shown-later', shown: 'Cy Srivas'),
          ],
          stale: const [],
          cached: const [],
          verified: const {},
          profiles: const {},
          expected: ['shown-later', 'hidden-exact', 'hidden-prefix'],
        ),
        (
          name: 'a relay row no name matches is kept, last',
          query: 'sam',
          relay: [
            _relay('unmatched', shown: 'Zed', hidden: 'zed'),
            _relay('nameless'),
            _relay('hidden', shown: 'Ace', hidden: 'sam'),
          ],
          stale: const [],
          cached: [_cached('cached', 'Ana Samson', 3)],
          verified: const {},
          profiles: const {},
          expected: ['cached', 'hidden', 'unmatched', 'nameless'],
        ),
        (
          name: 'cached people follow relay rows of the same tier',
          query: 'sam',
          relay: [
            _relay('relay-a', shown: 'Sam Lee'),
            _relay('relay-b', shown: 'Sam Okafor'),
          ],
          stale: const [],
          cached: [
            _cached('cached-a', 'Sam Rivera', 1),
            _cached('cached-exact', 'Sam', 0),
            _cached('cached-b', 'Sam Patel', 1),
          ],
          verified: const {},
          profiles: const {},
          expected: [
            'cached-exact',
            'relay-a',
            'relay-b',
            'cached-a',
            'cached-b',
          ],
        ),
        (
          name:
              'a person on the relay page and in the cache shows once, as '
              'the relay row',
          query: 'sam',
          relay: [
            _relay('both', shown: 'Sam Relay'),
            DirectoryUser(
              pubkey: _key('both').toUpperCase(),
              displayName: 'Sam Again',
            ),
          ],
          stale: const [],
          cached: [
            _cached('both', 'Sam Cached', 1),
            _cached('other', 'Sam', 0),
          ],
          verified: const {},
          profiles: const {},
          expected: ['other', 'both'],
        ),
        (
          name: "a relay row's verified names are shown names",
          query: 'sam r',
          relay: [
            _relay('plain', shown: 'Sam Roe'),
            _relay('verified', shown: 'Sammy'),
            _relay('exact', shown: 'S'),
          ],
          stale: const [],
          cached: const [],
          verified: {
            _key('verified'): _verified('Sam', full: 'Sam Rivera'),
            _key('exact'): _verified('S', username: 'sam r'),
          },
          profiles: const {},
          expected: ['exact', 'plain', 'verified'],
        ),
        (
          name:
              'a profile name the verified name replaces in the row is a '
              'hidden name: an exact one does not lead',
          query: 'sam',
          relay: [
            // Titled "Alex Jones": no name the row shows matches.
            _relay('replaced', shown: 'Sam'),
            _relay('replaced-prefix', shown: 'Samir'),
            _relay('partner', shown: 'Sam Rivera'),
            _relay('later', shown: 'Ana Samson'),
            // The verified name is the one shown, and it matches.
            _relay('verified-exact', shown: 'Zed'),
          ],
          // An earlier row is kept by the replaced name too, though it was
          // not among the names the relay found the row by.
          stale: [
            DirectoryUser(pubkey: _key('stale-replaced'), displayName: 'Sam'),
            DirectoryUser(pubkey: _key('stale-gone'), displayName: 'Zed'),
          ],
          cached: const [],
          verified: {
            _key('replaced'): _verified('Alex Jones'),
            _key('replaced-prefix'): _verified('Bo Lee'),
            _key('verified-exact'): _verified('Sam'),
            _key('stale-replaced'): _verified('Cy Park'),
            _key('stale-gone'): _verified('Di Roe'),
          },
          profiles: const {},
          expected: [
            'verified-exact',
            'partner',
            'later',
            'replaced',
            'stale-replaced',
            'replaced-prefix',
          ],
        ),
        (
          name:
              'a cached profile name titles a row in place of its own: the '
              'row ranks by it, and its own name is a hidden name',
          query: 'sam',
          relay: [
            // Titled "Alex Jones": the name the relay sent is not shown.
            _relay('renamed', shown: 'Sam'),
            // A verified name outranks the cached one, which is then not
            // shown either, and matches nothing.
            _relay('verified', shown: 'Zed'),
            // Hidden, though not among the names the relay found it by.
            DirectoryUser(pubkey: _key('renamed-prefix'), displayName: 'Samir'),
            _relay('partner', shown: 'Sam Rivera'),
            _relay('later', shown: 'Ana Samson'),
            // The cached name is the one shown, and it matches.
            _relay('cached-exact', shown: 'Zed'),
            // A blank cached name titles nothing.
            _relay('blank', shown: 'Sam Okafor'),
          ],
          // An earlier row is kept by the cached name, or by its own as a
          // hidden name.
          stale: [
            DirectoryUser(pubkey: _key('stale-cached'), displayName: 'Zed'),
            DirectoryUser(pubkey: _key('stale-renamed'), displayName: 'Sam'),
            DirectoryUser(pubkey: _key('stale-gone'), displayName: 'Zed'),
          ],
          cached: const [],
          verified: {_key('verified'): _verified('Di Roe')},
          profiles: const {
            'renamed': 'Alex Jones',
            'verified': 'Sam',
            'renamed-prefix': 'Bo Lee',
            'cached-exact': 'Sam',
            'blank': ' ',
            'stale-cached': 'Sam Park',
            'stale-renamed': 'Cy Park',
            'stale-gone': 'Ed Roe',
          },
          expected: [
            'cached-exact',
            'partner',
            'blank',
            'stale-cached',
            'later',
            'renamed',
            'stale-renamed',
            'renamed-prefix',
            'verified',
          ],
        ),
        (
          name:
              "a name's words in any order match a query of several words, "
              'after a name that starts with it; every word but the last '
              'must be whole',
          query: 'rivera s',
          relay: [
            _relay('unmatched', shown: 'Sam River'),
            _relay('hidden-any', shown: 'Ace', hidden: 'sam rivera'),
            _relay('any', shown: 'Sam Rivera'),
            _relay('hidden-start', shown: 'Bea', hidden: 'rivera sol'),
            _relay('middle', shown: 'Ana Sam Rivera'),
            _relay('start', shown: 'Rivera Sol'),
            _relay('verified', shown: 'Sammy'),
            _relay('exact', shown: 'Rivera S'),
          ],
          // An earlier row stays while a name's words match in any order,
          // a hidden name's too.
          stale: [
            _relay('stale-gone', shown: 'Sam River'),
            _relay('stale-hidden', shown: 'Cy', hidden: 'sam rivera'),
            _relay('stale-any', shown: 'Samuel Rivera'),
          ],
          cached: [_cached('cached', 'Sam Rivera-Lee', 4)],
          verified: {_key('verified'): _verified('Sam', full: 'Sam Rivera')},
          profiles: const {},
          expected: [
            'exact',
            'start',
            'any',
            'middle',
            'verified',
            'stale-any',
            'cached',
            'hidden-start',
            'hidden-any',
            'stale-hidden',
            'unmatched',
          ],
        ),
        (
          name:
              "an earlier query's row stays only while a shown or hidden "
              'name matches, and a dropped one hides nobody',
          query: 'sam r',
          relay: const [],
          stale: [
            _relay('gone', shown: 'Sam Lee'),
            _relay('hidden', shown: 'Ace', hidden: 'sam rao'),
            _relay('nameless'),
            _relay('shown', shown: 'Sam Rivera'),
            _relay('verified', shown: 'Sammy'),
            // Dropped, and the same person is a cached match.
            _relay('recached', shown: 'Sal Park'),
            // Dropped, and a later row of the same person matches: that
            // row is listed, and their cached match is not listed too.
            _relay('twice', shown: 'Sal Roe'),
            _relay('twice', shown: 'Sam Roe'),
          ],
          cached: [
            _cached('recached', 'Sam Reyes', 1),
            _cached('twice', 'Sam Ruiz', 1),
          ],
          verified: {_key('verified'): _verified('Sam', full: 'Sam Reyes')},
          profiles: const {},
          expected: ['shown', 'verified', 'twice', 'recached', 'hidden'],
        ),
        (
          name:
              'after a failed read, earlier rows come before cached '
              'people, and each person shows once',
          query: 'sam',
          relay: const [],
          stale: [
            _relay('page-a', shown: 'Sam Lee'),
            _relay('page-b', shown: 'Sam Okafor'),
            // A shown row that was on the page, and one from the cache.
            DirectoryUser(
              pubkey: _key('page-a').toUpperCase(),
              displayName: 'Sam Again',
            ),
            _relay('was-cached', shown: 'Sam Rivera'),
          ],
          cached: [
            _cached('new', 'Sam Patel', 1),
            _cached('was-cached', 'Sam Cached', 1),
            _cached('exact', 'Sam', 0),
          ],
          verified: const {},
          profiles: const {},
          expected: ['exact', 'page-a', 'page-b', 'was-cached', 'new'],
        ),
        (
          name:
              "this query's answer keeps a row no name matches; an earlier "
              'row of the same person does not stand in for it',
          query: 'sam',
          relay: [
            _relay('unmatched', shown: 'Zed'),
            _relay('answer', shown: 'Sam Lee'),
          ],
          stale: [
            _relay('unmatched', shown: 'Sam Zed'),
            _relay('earlier', shown: 'Sam Okafor'),
          ],
          cached: const [],
          verified: const {},
          profiles: const {},
          expected: ['answer', 'earlier', 'unmatched'],
        ),
        (
          name:
              'a typed public key lists its person alone, though no name '
              'matches it, and nobody whose name is that key',
          query: ' ${_key('keyed').toUpperCase()} ',
          relay: [
            _relay('other', shown: 'Zed'),
            _relay('named-as-key', shown: _key('keyed')),
            _relay('keyed', shown: 'Pat'),
          ],
          stale: const [],
          cached: [_cached('cached-as-key', _key('keyed'), 0)],
          verified: const {},
          profiles: const {},
          expected: ['keyed'],
        ),
        (
          name:
              "an earlier query's row stays while the typed key is its own, "
              'and not while the key is only its name',
          query: _key('keyed'),
          relay: const [],
          stale: [
            _relay('gone', shown: 'Sam Lee'),
            _relay('named-as-key', shown: _key('keyed')),
            _relay('hidden-as-key', shown: 'Cy', hidden: _key('keyed')),
            _relay('verified-as-key', shown: 'Di'),
            _relay('keyed', shown: 'Pat'),
          ],
          cached: const [],
          verified: {_key('verified-as-key'): _verified(_key('keyed'))},
          profiles: const {},
          expected: ['keyed'],
        ),
      ];

  for (final row in ranking) {
    test('rankSearchPeople: ${row.name}', () {
      final people = rankSearchPeople(
        row.query,
        limit: 24,
        relay: row.relay,
        stale: row.stale,
        cached: row.cached,
        verified: row.verified,
        profiles: {
          for (final MapEntry(key: id, value: name) in row.profiles.entries)
            _key(id): UserProfile(pubkey: _key(id), displayName: name),
        },
      );
      expect(
        [for (final user in people) user.pubkey],
        [for (final id in row.expected) _key(id)],
      );
    });
  }

  // Each row: the query, the viewer's listed channels and cached rosters,
  // the relay's page in relay order, the cached matches, and the ids
  // expected.
  final relationships =
      <
        ({
          String name,
          String query,
          List<Channel> channels,
          Map<String, List<ChannelMember>> rosters,
          List<DirectoryUser> relay,
          List<CachedPersonMatch> cached,
          List<String> expected,
        })
      >[
        (
          name:
              'the DM partner, then group DMs, then channel co-members, '
              'then strangers in relay order; an exact name still leads',
          query: 'sam',
          channels: [
            _channel('general'),
            _dm('group', [_viewer, 'group-a', 'group-b']),
            _dm('direct', [_viewer, 'partner']),
          ],
          rosters: {
            'general': _roster([_viewer, 'member']),
          },
          relay: [
            _relay('stranger-a', shown: 'Sam Abara'),
            _relay('member', shown: 'Sam Member'),
            _relay('group-b', shown: 'Sam Group'),
            _relay('stranger-b', shown: 'Sam Baker'),
            _relay('exact', shown: 'Sam'),
          ],
          cached: [
            _cached('group-a', 'Sam Other', 1),
            _cached('partner', 'Sam Rivera', 1),
          ],
          expected: [
            'exact',
            'partner',
            'group-b',
            'group-a',
            'member',
            'stranger-a',
            'stranger-b',
          ],
        ),
        (
          name: 'the band decides before the tier, hidden names included',
          query: 'sam',
          channels: [
            _dm('direct-a', [_viewer, 'partner-later']),
            _dm('direct-b', [_viewer, 'partner-hidden']),
            _dm('group', [_viewer, 'group', 'someone']),
          ],
          rosters: const {},
          relay: [
            _relay('stranger', shown: 'Sam Abara'),
            _relay('group', shown: 'Sam Group'),
            _relay('partner-hidden', shown: 'Ace', hidden: 'sam'),
            _relay('partner-later', shown: 'Ana Samson'),
          ],
          cached: const [],
          expected: ['partner-later', 'partner-hidden', 'group', 'stranger'],
        ),
        (
          name: 'a relay row no name matches goes last, whatever its band',
          query: 'sam',
          channels: [
            _dm('direct', [_viewer, 'partner']),
          ],
          rosters: const {},
          relay: [
            _relay('partner', shown: 'Zed'),
            _relay('stranger-hidden', shown: 'Ace', hidden: 'samson'),
            _relay('stranger', shown: 'Ana Samson'),
          ],
          cached: const [],
          expected: ['stranger', 'stranger-hidden', 'partner'],
        ),
        (
          name:
              'the closest relationship counts; keys match in any case; a '
              'DM with no named participants reads its roster',
          query: 'sam',
          channels: [
            _channel('general'),
            _dm('group', [_viewer, 'both', 'someone']),
            _channel('direct', type: 'dm'),
            _dm('direct-upper', [_viewer, 'upper']),
          ],
          rosters: {
            'general': _roster([_viewer, 'both', 'partner', 'upper']),
            'direct': _roster([_viewer, 'partner']),
          },
          relay: [
            _relay('stranger', shown: 'Sam Abara'),
            _relay('both', shown: 'Sam Both'),
            DirectoryUser(
              pubkey: _key('upper').toUpperCase(),
              displayName: 'Sam Upper',
            ),
            _relay('partner', shown: 'Sam Partner'),
          ],
          cached: const [],
          expected: ['upper', 'partner', 'both', 'stranger'],
        ),
        (
          name:
              'only rosters of joined, live, listed channels count, and '
              'the viewer alone in a DM relates to nobody',
          query: 'sam',
          channels: [
            _channel('open', joined: false),
            _channel('archived', archived: true),
            _channel('joined'),
            _dm('notes', [_viewer]),
          ],
          rosters: {
            'open': _roster(['open-member']),
            'archived': _roster(['archived-member']),
            'unlisted': _roster(['unlisted-member']),
            'joined': _roster(['joined-member']),
          },
          relay: [
            _relay('open-member', shown: 'Sam Open'),
            _relay('archived-member', shown: 'Sam Archived'),
            _relay('unlisted-member', shown: 'Sam Unlisted'),
            _relay('joined-member', shown: 'Sam Joined'),
          ],
          cached: const [],
          expected: [
            'joined-member',
            'open-member',
            'archived-member',
            'unlisted-member',
          ],
        ),
        (
          name:
              'at most $peopleBandsEntryLimit entries are read: DMs first, '
              'then rosters in list order',
          query: 'sam',
          channels: [
            _channel('huge'),
            _channel('after'),
            _dm('direct', [_viewer, 'partner']),
          ],
          rosters: {
            // The DM's two participants are read first, so the limit falls
            // on this roster's last member.
            'huge': _roster([
              for (var i = 0; i < peopleBandsEntryLimit - 3; i++) 'filler-$i',
              'within',
              'past',
            ]),
            'after': _roster(['after-member']),
          },
          relay: [
            _relay('after-member', shown: 'Sam After'),
            _relay('past', shown: 'Sam Past'),
            _relay('within', shown: 'Sam Within'),
            _relay('partner', shown: 'Sam Partner'),
          ],
          cached: const [],
          expected: ['partner', 'within', 'after-member', 'past'],
        ),
        (
          name:
              'words in any order keep their band: a DM partner found by a '
              'hidden name in any order comes before a stranger whose name '
              'starts with the query',
          query: 'rivera sam',
          channels: [
            _dm('direct-a', [_viewer, 'partner-hidden']),
            _dm('direct-b', [_viewer, 'partner']),
          ],
          rosters: const {},
          relay: [
            _relay('unmatched', shown: 'Zed'),
            _relay('stranger-any', shown: 'Sam Rivera'),
            _relay('stranger', shown: 'Rivera Samson'),
            _relay('partner-hidden', shown: 'Ace', hidden: 'sam rivera'),
            _relay('exact', shown: 'Rivera Sam'),
          ],
          cached: [_cached('partner', 'Samuel Rivera', 4)],
          expected: [
            'exact',
            'partner',
            'partner-hidden',
            'stranger',
            'stranger-any',
            'unmatched',
          ],
        ),
      ];

  for (final row in relationships) {
    test('rankSearchPeople by relationship: ${row.name}', () {
      final people = rankSearchPeople(
        row.query,
        limit: 24,
        relay: row.relay,
        cached: row.cached,
        bands: peopleBands(
          channels: row.channels,
          rosters: row.rosters,
          viewer: _key(_viewer).toUpperCase(),
        ),
      );
      expect(
        [for (final user in people) user.pubkey.toLowerCase()],
        [for (final id in row.expected) _key(id)],
      );
    });
  }

  // Each row: a change to the viewer's channel list, and whether the bands
  // built before it still hold, so a search need not read the rosters again.
  final listed = [
    _channel('general'),
    _dm('direct', [_viewer, 'partner']),
  ];
  final listChanges = <(String, List<Channel> Function(), bool)>[
    ('the same list', () => listed, true),
    (
      'a live message, a rename and a new member count',
      () => [
        listed[0].copyWith(
          name: 'renamed',
          memberCount: 9,
          lastMessageAt: DateTime.utc(2027),
        ),
        listed[1],
      ],
      true,
    ),
    (
      'the same channels read again from the relay',
      () => [
        _channel('general'),
        _dm('direct', [_viewer, 'partner']),
      ],
      true,
    ),
    (
      'a new DM',
      () => [
        ...listed,
        _dm('new', [_viewer, 'other']),
      ],
      false,
    ),
    ('a DM gone', () => [listed[0]], false),
    (
      'another person in a DM',
      () => [
        listed[0],
        _dm('direct', [_viewer, 'partner', 'other']),
      ],
      false,
    ),
    (
      'a channel left',
      () => [listed[0].copyWith(isMember: false), listed[1]],
      false,
    ),
    (
      'a channel archived',
      () => [listed[0].copyWith(archivedAt: DateTime.utc(2027)), listed[1]],
      false,
    ),
    // The entry limit reads rosters in list order.
    ('another order', () => [listed[1], listed[0]], false),
  ];
  for (final (name, change, same) in listChanges) {
    test('sameBandChannels: $name', () {
      expect(sameBandChannels(listed, change()), same);
    });
  }

  test('rankSearchPeople keeps relay facts, and the first rows only', () {
    final relay = [
      for (var i = 0; i < 30; i++) _relay('relay-$i', shown: 'Sam $i'),
    ];
    final people = rankSearchPeople(
      'sam',
      limit: 24,
      relay: relay,
      cached: [_cached('cached', 'Sam', 0)],
    );
    expect(people, hasLength(24));
    expect(people.first.pubkey, _key('cached'));
    // The same objects, in relay order: nothing about a relay row changes.
    expect(people.skip(1), relay.take(23));
    // Text that folds to nothing ranks nobody: the relay's order stands,
    // and no earlier row is kept.
    expect(
      rankSearchPeople(
        '́',
        limit: 24,
        relay: relay,
        stale: [_relay('earlier', shown: 'Sam')],
        cached: [_cached('cached', 'Sam', 0)],
      ),
      relay.take(24),
    );
  });

  group('cachedPeopleMatches', () {
    final self = _key('self');
    final archived = _key('archived');
    final profiles = {
      _key('named'): UserProfile(
        pubkey: _key('named'),
        displayName: 'Sam Rivera',
        avatarUrl: 'https://example.org/sam.png',
        nip05Handle: 'sam@example.org',
      ),
      self: UserProfile(pubkey: self, displayName: 'Sam Self'),
      archived: UserProfile(pubkey: archived, displayName: 'Sam Archived'),
      _key('agent'): UserProfile(
        pubkey: _key('agent'),
        displayName: 'Sam Agent',
        ownerPubkey: _key('named'),
      ),
      _key('blank'): UserProfile(pubkey: _key('blank'), displayName: '  '),
      _key('nameless'): UserProfile(pubkey: _key('nameless')),
      _key('verified-profile'): UserProfile(
        pubkey: _key('verified-profile'),
        displayName: 'Sammy',
      ),
      _key('verified-blank'): UserProfile(
        pubkey: _key('verified-blank'),
        displayName: '',
      ),
      _key('other'): UserProfile(pubkey: _key('other'), displayName: 'Ada'),
    };
    final verified = {
      _key('verified-profile'): _verified('Sam', full: 'Sam Rivera-Lee'),
      _key('verified-blank'): _verified('Riv', username: 'sam.riv'),
      _key('verified-only'): _verified('Sam Okafor'),
      // A verified name does not bring back an agent or the viewer.
      _key('agent'): _verified('Sam Agent'),
      self: _verified('Sam Self'),
      _key('archived-verified'): _verified('Sam Gone'),
    };

    List<(String, String?, int)> matches(String query) => [
      for (final (:user, :tier) in cachedPeopleMatches(
        query,
        profiles: profiles,
        verified: verified,
        self: self,
        archived: {archived, _key('archived-verified')},
      ))
        (user.pubkey, user.displayName, tier),
    ];

    final cases = <(String, String, List<(String, String?, int)>)>[
      (
        'named profiles, then verified people with none; no self, archived '
            'identity, agent or nameless profile',
        'sam',
        [
          (_key('named'), 'Sam Rivera', 1),
          // The verified display name is exactly "Sam", and it is the name
          // the row carries, in place of the profile's "Sammy".
          (_key('verified-profile'), 'Sam', 0),
          // A blank profile name shows the verified display name; the
          // username starts with the query.
          (_key('verified-blank'), 'Riv', 1),
          (_key('verified-only'), 'Sam Okafor', 1),
        ],
      ),
      (
        'a later word of the name',
        'rivera',
        [
          (_key('named'), 'Sam Rivera', 2),
          (_key('verified-profile'), 'Sam', 2),
        ],
      ),
      (
        'a surname only in the verified full name',
        'sam rivera-',
        [
          // The query's words are "sam" and "rivera", whatever separates
          // them: a name of those words matches, after one that starts
          // with the text as typed.
          (_key('named'), 'Sam Rivera', 4),
          (_key('verified-profile'), 'Sam', 1),
        ],
      ),
      (
        "a name's words in any order, the verified full name's too",
        'rivera sam',
        [
          (_key('named'), 'Sam Rivera', 4),
          (_key('verified-profile'), 'Sam', 4),
        ],
      ),
      ('no match lists nobody', 'zed', []),
      ('a profile name the verified name replaces finds nobody', 'sammy', []),
      (
        'a typed public key finds its person by key, whatever their name',
        _key('named').toUpperCase(),
        [(_key('named'), 'Sam Rivera', 0)],
      ),
      (
        'a typed key finds a verified person under the verified name',
        _key('verified-profile'),
        [(_key('verified-profile'), 'Sam', 0)],
      ),
      (
        'a typed key finds a verified person with no profile',
        _key('verified-only'),
        [(_key('verified-only'), 'Sam Okafor', 0)],
      ),
      for (final hidden in [self, archived, _key('agent'), _key('nameless')])
        ('a typed key lists no hidden or nameless person: $hidden', hidden, []),
      ('text that folds to nothing lists nobody', '́', []),
    ];
    for (final (name, query, expected) in cases) {
      test(name, () => expect(matches(query), expected));
    }

    test('a cached row carries the profile it shows', () {
      final row = cachedPeopleMatches(
        'rivera',
        profiles: profiles,
        verified: verified,
      ).first.user;
      expect(row.avatarUrl, 'https://example.org/sam.png');
      expect(row.nip05Handle, 'sam@example.org');
      expect(row.secondaryLabel, 'sam@example.org');
      expect(row.isAgent, isFalse);
    });

    test('a large cache is matched on another isolate, with the same '
        'result', () async {
      final many = {
        for (var i = 0; i <= cachedPeopleInlineNames; i++)
          _key('p$i'): UserProfile(
            pubkey: _key('p$i'),
            displayName: i.isEven ? 'Sam $i' : 'José $i',
          ),
      };
      // The test configuration runs matches in place; this one must cross.
      final inPlace = debugRunCachedPeopleMatch;
      addTearDown(() => debugRunCachedPeopleMatch = inPlace);
      var crossed = 0;
      debugRunCachedPeopleMatch = (match) {
        crossed++;
        return Isolate.run(match);
      };

      List<(String, int)> rows(List<CachedPersonMatch> matches) => [
        for (final (:user, :tier) in matches) (user.pubkey, tier),
      ];
      final found = await findCachedPeople(
        'jose',
        profiles: many,
        verified: {_key('p0'): _verified('Jose')},
      );
      expect(crossed, 1);
      expect(found, hasLength(cachedPeopleInlineNames ~/ 2 + 1));
      expect(
        rows(found),
        rows(
          cachedPeopleMatches(
            'jose',
            profiles: many,
            verified: {_key('p0'): _verified('Jose')},
          ),
        ),
      );

      // A small cache stays on this isolate.
      await findCachedPeople('sam', profiles: profiles, verified: verified);
      expect(crossed, 1);

      // The limit counts the names people have, not the four places kept for
      // each person: as many people as the limit, with one name each, stay.
      final atLimit = {
        for (var i = 0; i < cachedPeopleInlineNames; i++)
          _key('p$i'): many[_key('p$i')]!,
      };
      await findCachedPeople('jose', profiles: atLimit, verified: const {});
      expect(crossed, 1);
      // A verified person's two names, in place of the profile name they
      // replace, take them over it.
      await findCachedPeople(
        'jose',
        profiles: atLimit,
        verified: {_key('p0'): _verified('Jose')},
      );
      expect(crossed, 2);
    });

    test('a large cache is read in slices, a turn of the event loop '
        'apart', () async {
      // The i-th cached person. Every third profile has no name, so nobody
      // lists it: it is read, and counts toward a slice, all the same.
      String key(int i) => i.toRadixString(16).padLeft(64, '0');
      Map<String, UserProfile> named(int count) => {
        for (var i = 0; i < count; i++)
          key(i): UserProfile(
            pubkey: key(i),
            displayName: i % 3 == 0 ? null : 'Sam $i',
          ),
      };
      Map<String, VerifiedProfile> verifiedOnly(int from, int count) => {
        for (var i = from; i < from + count; i++) key(i): _verified('Sam $i'),
      };

      // Reads [profiles] and then [verified] for "sam". Gives the entries
      // read by the time of each wait between two slices, and the people
      // found. `stopAt` supersedes the lookup during that wait.
      Future<(List<int>, List<CachedPersonMatch>)> read(
        Map<String, UserProfile> profiles,
        Map<String, VerifiedProfile> verified, {
        int? stopAt,
      }) async {
        var reads = 0;
        var stopped = false;
        final waits = <int>[];
        final found = await runZoned(
          () => findCachedPeople(
            'sam',
            profiles: _CountedCache(profiles, () => reads++),
            verified: _CountedCache(verified, () => reads++),
            superseded: () => stopped,
          ),
          // The wait is a zero-length timer and nothing else: frames and
          // input take their turn before it, and no time is lost to it.
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, turn) {
              expect(duration, Duration.zero);
              final read = reads;
              waits.add(read);
              return parent.createTimer(zone, duration, () {
                // Nothing was read while the timer was pending.
                expect(reads, read);
                stopped = waits.length == stopAt;
                turn();
              });
            },
          ),
        );
        // A lookup left to finish has read every entry, once. One that was
        // superseded has read nothing since the wait it was stopped in.
        expect(
          reads,
          stopAt == null ? profiles.length + verified.length : waits.last,
        );
        return (waits, found);
      }

      const slice = cachedPeopleSliceEntries;
      expect(slice, 2000);
      for (final (profiles, verified, waits) in [
        // A cache that fits in one slice is read in place: no timer.
        (named(slice), verifiedOnly(0, 0), <int>[]),
        (named(1500), verifiedOnly(1500, 500), <int>[]),
        // One entry more waits once, and 10,000 profiles are five slices.
        (named(slice + 1), verifiedOnly(0, 0), [2000]),
        (named(10000), verifiedOnly(0, 0), [2000, 4000, 6000, 8000]),
        // The verified people are part of the same read: a slice may start
        // among the profiles and end among them.
        (named(3000), verifiedOnly(3000, 2500), [2000, 4000]),
        (named(0), verifiedOnly(0, 4100), [2000, 4000]),
      ]) {
        final (waited, found) = await read(profiles, verified);
        final reason =
            '${profiles.length} profiles, ${verified.length} '
            'verified';
        expect(waited, waits, reason: reason);
        // The same people, in the same order, as a read in one go.
        expect(
          [for (final (:user, :tier) in found) (user.pubkey, tier)],
          [
            for (final (:user, :tier) in cachedPeopleMatches(
              'sam',
              profiles: profiles,
              verified: verified,
            ))
              (user.pubkey, tier),
          ],
          reason: reason,
        );
        expect(found, isNotEmpty, reason: reason);
      }

      // A lookup superseded during a wait reads no further slice, and lists
      // nobody: after its first slice, and after its third.
      for (final (stopAt, waits) in [
        (1, [2000]),
        (3, [2000, 4000, 6000]),
      ]) {
        final (waited, found) = await read(
          named(10000),
          verifiedOnly(10000, 100),
          stopAt: stopAt,
        );
        expect(waited, waits);
        expect(found, isEmpty);
      }
    });

    test('a long query costs a large cache no more than a short one', () {
      // Four names a person, as the cached pass holds them. A name of one
      // word, of several words, and none.
      final names = [
        for (var i = 0; i < 5000; i++) ...[
          'Sam Rivera $i',
          null,
          'Samantha Rivera-Rao',
          'sam$i',
        ],
      ];
      // A paste with no space, longer than any name: the query is read once,
      // for its whitespace, and no name reads it again.
      final paste = _CountedRunes(List.filled(4000, 0x73));
      expect(matchCachedNames(paste, names), everyElement(-1));
      expect(paste.reads, paste.length);

      // Text as long as search asks with, of several words, the first of
      // them in no name: a name reads its first word and the gap after it,
      // and not the dozen words that follow.
      final words = _CountedRunes(
        'zed ${'rivera ' * 13}'.trim().runes.toList(),
      );
      expect(words.length, inInclusiveRange(90, 100));
      expect(matchCachedNames(words, names), everyElement(-1));
      // About 8 reads for each of the 10,000 names of two words or more;
      // reading the whole text for each would be over 90.
      expect(words.reads, lessThan(10000 * 12));
    });
  });
}
