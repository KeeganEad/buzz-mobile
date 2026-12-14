import 'dart:isolate';

import 'package:buzz/features/channels/channel_management_provider.dart';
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

void main() {
  // Each row: the query, the relay's page in relay order, the cached matches
  // in cache order, and the ids expected, best first.
  final ranking =
      <
        ({
          String name,
          String query,
          List<DirectoryUser> relay,
          List<CachedPersonMatch> cached,
          Map<String, VerifiedProfile> verified,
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
          cached: const [],
          verified: const {},
          expected: ['exact', 'prefix', 'later-word', 'later-prefix'],
        ),
        (
          name: 'case and accents fold',
          query: 'JOSE',
          relay: [
            _relay('prefix', shown: 'Josefa'),
            _relay('exact', shown: 'José'),
          ],
          cached: const [],
          verified: const {},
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
          cached: const [],
          verified: const {},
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
          cached: [_cached('cached', 'Ana Samson', 3)],
          verified: const {},
          expected: ['cached', 'hidden', 'unmatched', 'nameless'],
        ),
        (
          name: 'cached people follow relay rows of the same tier',
          query: 'sam',
          relay: [
            _relay('relay-a', shown: 'Sam Lee'),
            _relay('relay-b', shown: 'Sam Okafor'),
          ],
          cached: [
            _cached('cached-a', 'Sam Rivera', 1),
            _cached('cached-exact', 'Sam', 0),
            _cached('cached-b', 'Sam Patel', 1),
          ],
          verified: const {},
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
          cached: [
            _cached('both', 'Sam Cached', 1),
            _cached('other', 'Sam', 0),
          ],
          verified: const {},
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
          cached: const [],
          verified: {
            _key('verified'): _verified('Sam', full: 'Sam Rivera'),
            _key('exact'): _verified('S', username: 'sam r'),
          },
          expected: ['exact', 'plain', 'verified'],
        ),
        (
          name: 'a query with a space matches only from the start of a name',
          query: 'sam r',
          relay: [_relay('later', shown: 'Ana Sam Rivera')],
          cached: [_cached('start', 'Sam Rivera', 1)],
          verified: const {},
          expected: ['start', 'later'],
        ),
      ];

  for (final row in ranking) {
    test('rankSearchPeople: ${row.name}', () {
      final people = rankSearchPeople(
        row.query,
        limit: 24,
        relay: row.relay,
        cached: row.cached,
        verified: row.verified,
      );
      expect(
        [for (final user in people) user.pubkey],
        [for (final id in row.expected) _key(id)],
      );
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
    // Text that folds to nothing ranks nobody: the relay's order stands.
    expect(
      rankSearchPeople(
        '́',
        limit: 24,
        relay: relay,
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
          // The verified display name is exactly "Sam".
          (_key('verified-profile'), 'Sammy', 0),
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
          (_key('verified-profile'), 'Sammy', 2),
        ],
      ),
      (
        'a surname only in the verified full name',
        'sam rivera-',
        [(_key('verified-profile'), 'Sammy', 1)],
      ),
      ('no match lists nobody', 'zed', []),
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
    });
  });
}
