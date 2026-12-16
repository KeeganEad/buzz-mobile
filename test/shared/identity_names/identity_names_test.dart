import 'dart:collection';

import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/mentions/mention_candidates.dart';
import 'package:buzz/features/channels/mentions/mention_candidates_provider.dart';
import 'package:buzz/features/channels/mentions/mention_ranking.dart';
import 'package:buzz/shared/agents/owned_agent_directory.dart';
import 'package:buzz/shared/identity_names/identity_name_policy.dart';
import 'package:buzz/shared/identity_names/identity_names.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:flutter_test/flutter_test.dart';

String _key(String digit) => digit * 64;

final _logan = _key('1');
final _wes = _key('2');
final _human = _key('c');
final _mine = _key('a');
final _wesAgent = _key('b');

IdentityNameSources _sources() => IdentityNameSources(
  viewer: _logan,
  profiles: {
    _logan: UserProfile(pubkey: _logan, displayName: 'Logan'),
    _wes: UserProfile(pubkey: _wes, displayName: 'Wes'),
    _human: UserProfile(pubkey: _human, displayName: 'Honey'),
    _mine: UserProfile(
      pubkey: _mine,
      displayName: 'Honey',
      ownerPubkey: _logan,
    ),
    _wesAgent: UserProfile(
      pubkey: _wesAgent,
      displayName: 'Honey',
      ownerPubkey: _wes,
    ),
  },
);

/// The contract's resolver over the whole [context]: what a view must label
/// each key, however few of them it is asked for.
Map<String, ResolvedIdentityName> _whole(
  IdentityNameSources sources,
  List<String> context,
) {
  final facts = [for (final key in context) sources.factFor(key)!];
  return resolveIdentityNames(
    [
      // A non-member owner only lends its name, and only a real one.
      for (final fact in facts)
        if (fact.ownerPubkey case final owner? when !context.contains(owner))
          if (sources.profiles[owner]?.displayName case final name?
              when name.trim().isNotEmpty)
            NamingIdentity(pubkey: owner, name: name),
      ...facts,
    ],
    viewer: sources.viewer,
    candidates: context,
  );
}

void main() {
  for (final source in ['directory', 'channel role', 'profile owner']) {
    test('agent suffixes from $source distinguish all identity labels', () {
      final keys = [_mine, _wesAgent];
      final names = IdentityNameSources(
        agentPubkeys: source == 'directory' ? keys.toSet() : {},
        profiles: {
          for (final key in keys)
            key: UserProfile(
              pubkey: key,
              displayName: 'Scout',
              ownerPubkey: source == 'profile owner' ? _wes : null,
            ),
        },
      ).scope(keys, agentPubkeys: source == 'channel role' ? keys.toSet() : {});
      for (final key in keys) {
        expect(names.labelFor(key.toUpperCase()), names.resolve(key)!.name);
        final resolved = names.resolve(key)!;
        expect(resolved.qualifier, isNotNull);
        expect(names.labelFor(key), 'Scout · ${resolved.qualifier}');
      }
      expect(names.resolve(_mine)!.name, isNot(names.resolve(_wesAgent)!.name));
    });
  }

  test('agent display keeps readable owners and literal name punctuation', () {
    final names = IdentityNameSources(
      viewer: _logan,
      profiles: {
        _wes: UserProfile(pubkey: _wes, displayName: 'Wes'),
        for (final key in [_mine, _wesAgent])
          key: UserProfile(
            pubkey: key,
            displayName: 'Scout · 1234',
            ownerPubkey: _wes,
          ),
      },
    ).scope([_mine, _wesAgent]);
    for (final key in [_mine, _wesAgent]) {
      expect(names.labelFor(key), startsWith('Wes’s Scout · 1234 · '));
      expect(names.resolve(key)!.qualifier, isNotNull);
    }
    expect(
      IdentityNameSources(
        agentDisplayNames: {_mine: 'Scout · 1234'},
        agentPubkeys: {_mine},
      ).scope([_mine]).labelFor(_mine),
      'Scout · 1234',
    );
  });

  test('human identity suffixes remain visible', () {
    final names = IdentityNameSources(
      profiles: {
        for (final key in [_mine, _wesAgent])
          key: UserProfile(pubkey: key, displayName: 'Scout'),
      },
    ).scope([_mine, _wesAgent]);
    for (final key in [_mine, _wesAgent]) {
      expect(names.resolve(key)!.qualifier, isNotNull);
      expect(names.labelFor(key), names.resolve(key)!.name);
    }
  });

  test('channel context: human, then mine, then owner-qualified others', () {
    // Wes is not a member: his profile is only an owner lookup fact.
    final names = _sources().scope([_logan, _human, _mine, _wesAgent]);
    expect(names.labelFor(_human), 'Honey');
    expect(names.labelFor(_mine), 'Honey (agent)');
    expect(names.labelFor(_wesAgent), 'Wes’s Honey');
    expect(names.labelFor(_logan), 'Logan');
  });

  test('a non-member reference is compared with the members plus itself', () {
    final names = _sources().scope([_human]);
    // Alone, Logan's agent is plain; against the human it is marked.
    expect(_sources().scope([_mine]).labelFor(_mine), 'Honey');
    expect(names.labelFor(_mine), 'Honey (agent)');
    expect(names.labelFor(_human), 'Honey');
  });

  test('a non-member labels as it would as a member, whatever its name', () {
    // Review of #9841: a non-member whose name no member's label can take
    // skips re-resolving the roster, so it must label exactly as the
    // resolver labels it inside it, including names shaped like a qualified
    // label.
    final members = [_logan, _human, _wesAgent];
    for (final name in [
      'Quinn',
      'Honey',
      'Wes\u2019s Honey',
      'Honey (agent)',
      'Honey \u00b7 abcd',
      ' Logan ',
    ]) {
      // As a person, and as Wes's agent, which loses a tie to a person.
      for (final owner in [null, _wes]) {
        final outsider = _key('e');
        final sources = IdentityNameSources(
          viewer: _logan,
          profiles: {
            ..._sources().profiles,
            outsider: UserProfile(
              pubkey: outsider,
              displayName: name,
              ownerPubkey: owner,
            ),
          },
        );
        expect(
          sources.scope(members).resolve(outsider),
          _whole(sources, [...members, outsider])[outsider],
          reason: '$name, owner $owner',
        );
      }
    }
  });

  test('one label asked of a view is the label the whole view gives it', () {
    // A row that shows one name (a mention in a Home card) asks a view for
    // that key alone, and the view answers without resolving every member.
    // Each key asked alone, and every key asked in turn of one view, must
    // read as the contract's resolver labels it in the whole context.
    final quinn = _key('3');
    final twin = _key('4');
    final unnamed = _key('5');
    final other = _key('6');
    final outsider = _key('e');
    // Two keys whose compact npubs both read npub1uks…fph7, and one that
    // starts with the same digits and reads differently.
    const pair = [
      'e5a17c1239acaea516633128b23f2984a2677a8f053d91b8d882e86dc2f07586',
      'e5a17c3a5aeee2e611118e47411c63a5e51e30d770d2809d63df8745da6a3a28',
    ];
    const near =
        'e5a1a4cd9fe8c7602b7fc1397a559029e5e80bdb720065c413910f08562ed486';
    expect(shortPubkey(pair[0]), shortPubkey(pair[1]));
    expect(shortPubkey(near), isNot(shortPubkey(pair[0])));
    final suffix = fullNpub(_human)!.substring(59);
    UserProfile named(String key, String name, [String? owner]) =>
        UserProfile(pubkey: key, displayName: name, ownerPubkey: owner);

    final rows =
        <
          ({
            String reason,
            List<UserProfile> profiles,
            List<String> members,
            List<String> outside,
          })
        >[
          (
            reason: 'names no one shares',
            profiles: [named(quinn, 'Quinn'), named(outsider, 'Avery')],
            members: [_logan, _wes, _human, quinn],
            outside: [outsider, unnamed],
          ),
          (
            reason: 'a name a person and two agents share',
            profiles: [named(outsider, 'Honey')],
            members: [_logan, _human, _mine, _wesAgent],
            outside: [_wes, outsider, unnamed],
          ),
          (
            reason: 'names written like an owner prefix and an agent mark',
            profiles: [
              // Agents, so that neither wins its name outright.
              named(quinn, 'Wes’s Honey', _human),
              named(twin, 'Honey (agent)', _logan),
              named(outsider, 'Wes’s Honey'),
            ],
            members: [_human, _mine, _wesAgent, quinn, twin],
            outside: [_wes, outsider],
          ),
          (
            reason: 'a name written like a key suffix label',
            profiles: [
              named(twin, 'Honey'),
              named(quinn, 'Honey · $suffix'),
              named(outsider, 'Honey · $suffix'),
            ],
            members: [_human, twin, quinn, _logan],
            outside: [outsider],
          ),
          (
            reason: 'names padded with spaces',
            profiles: [named(quinn, ' Logan '), named(outsider, 'Wes　')],
            members: [_logan, _wes, quinn],
            outside: [outsider],
          ),
          (
            reason: 'a member named as an unnamed member’s compact npub',
            profiles: [
              named(quinn, shortPubkey(unnamed)),
              named(twin, 'Wait… what'),
              named(outsider, shortPubkey(other)),
            ],
            members: [unnamed, other, quinn, twin, _logan],
            outside: [outsider, _key('7')],
          ),
          (
            reason: 'names written nearly like a compact npub',
            profiles: [
              named(quinn, '${shortPubkey(unnamed)}\u3000'),
              named(twin, shortPubkey(other).toUpperCase()),
              named(_key('8'), shortPubkey(unnamed).replaceFirst('…', '...')),
              named(outsider, shortPubkey(other).replaceFirst('…', '‥')),
            ],
            members: [unnamed, other, quinn, twin, _key('8'), _logan],
            outside: [outsider],
          ),
          (
            reason: 'two members given the same compact-looking name',
            profiles: [
              named(quinn, shortPubkey(_key('9'))),
              named(twin, shortPubkey(_key('9'))),
              named(outsider, shortPubkey(_key('9'))),
            ],
            members: [unnamed, quinn, twin, _logan],
            outside: [outsider, _key('9')],
          ),
          (
            reason: 'unnamed members whose compact npubs read the same',
            profiles: [],
            members: [...pair, near, unnamed, _logan],
            outside: [outsider],
          ),
          (
            reason: 'an unnamed non-member whose compact npub a member has',
            profiles: [],
            members: [pair[0], near, _logan],
            outside: [pair[1], unnamed],
          ),
        ];

    for (final row in rows) {
      for (final viewer in [null, _logan]) {
        final sources = IdentityNameSources(
          viewer: viewer,
          profiles: {
            ..._sources().profiles,
            for (final profile in row.profiles) profile.pubkey: profile,
          },
        );
        final members = _whole(sources, row.members);
        final inTurn = sources.scope(row.members);
        for (final key in [...row.members, ...row.outside]) {
          final reason = '${row.reason}: $key, viewer $viewer';
          final expected =
              members[key] ?? _whole(sources, [...row.members, key])[key];
          expect(
            sources.scope(row.members).resolve(key),
            expected,
            reason: reason,
          );
          expect(inTurn.resolve(key), expected, reason: reason);
        }
        // Every label once more, now that the view has answered for all.
        for (final key in row.members) {
          expect(inTurn.resolve(key), members[key], reason: row.reason);
        }
      }
    }

    // A viewer that is not a key is still refused, as the resolver does.
    expect(
      () => IdentityNameSources(
        viewer: 'not-a-key',
        profiles: _sources().profiles,
      ).scope([_logan, _wes]).labelFor(_wes),
      throwsArgumentError,
    );
  });

  test('one label of a large roster encodes no other member’s npub', () {
    // The compact npub costs a bech32 encoding, and most of a large roster
    // has no name. Naming one member must not encode the rest.
    String key(int i) => '${(0xd000 + i).toRadixString(16)}${'0' * 60}';
    final outsider = 'ee${'1' * 62}';
    final roster = [for (var i = 0; i < 300; i++) key(i), _logan, _wes];
    final names = _sources().scope(roster);
    final before = npubCacheSize;

    expect(names.missingOwnerProfiles(), isEmpty);
    expect(names.labelFor(_wes), 'Wes');
    expect(names.labelFor(outsider), startsWith('npub1'));
    expect(names.isAgent(key(7)), isFalse);
    // Only the outside key's own.
    expect(npubCacheSize, before + 1);

    // A member with no name is compared with the members that share its
    // first three digits: the 16 keys d000… to d00f…, among them itself.
    expect(names.labelFor(key(3)), shortPubkey(key(3)));
    expect(npubCacheSize, before + 1 + 16);
  });

  test('a name with an ellipsis encodes no member’s npub', () {
    // Only a name of the compact npub's exact shape is compared with the
    // unnamed members; any other name with an ellipsis is a plain name.
    String key(int i) => '${(0x7000 + i).toRadixString(16)}${'2' * 60}';
    final member = _key('3');
    final outsider = _key('e');
    final roster = [for (var i = 0; i < 300; i++) key(i), member, _logan];
    final sources = IdentityNameSources(
      viewer: _logan,
      profiles: {
        ..._sources().profiles,
        member: UserProfile(pubkey: member, displayName: 'Wait… what'),
        outsider: UserProfile(pubkey: outsider, displayName: 'Soon…'),
      },
    );
    final names = sources.scope(roster);
    final before = npubCacheSize;

    final memberLabel = names.labelFor(member);
    final outsiderLabel = names.labelFor(outsider);
    expect(npubCacheSize, before);

    expect(memberLabel, _whole(sources, roster)[member]!.name);
    expect(
      outsiderLabel,
      _whole(sources, [...roster, outsider])[outsider]!.name,
    );
  });

  test('a name shaped like a compact npub is compared with its own bucket', () {
    // A compact npub carries its key's first three hex digits, so a name of
    // that shape is compared with the unnamed members starting with those
    // digits, not with the named key's own.
    String key(String digits, int i) =>
        '$digits${i.toRadixString(16)}${'3' * 60}';
    final target = 'f1a${'9' * 61}';
    final member = _key('4');
    final roster = [
      for (var i = 0; i < 16; i++) key('f1a', i),
      for (var i = 0; i < 16; i++) key('f2b', i),
      member,
      _logan,
    ];
    final sources = IdentityNameSources(
      viewer: _logan,
      profiles: {
        ..._sources().profiles,
        member: UserProfile(pubkey: member, displayName: shortPubkey(target)),
      },
    );
    final names = sources.scope(roster);
    final before = npubCacheSize;

    final label = names.labelFor(member);
    // The 16 keys f1a0… to f1af…, and none of f2b0… to f2bf….
    expect(npubCacheSize, before + 16);
    expect(label, _whole(sources, roster)[member]!.name);
  });

  test(
    'a name shaped like a compact npub finds its bucket for every prefix',
    () {
      // The bucket is read back from the name's three characters after
      // `npub1`, which carry the key's first 15 bits. The fourth digit varies
      // as well, so each of the 32 bech32 characters appears in each of the
      // three places.
      final member = _key('4');
      final seen = [<String>{}, <String>{}, <String>{}];
      for (var prefix = 0; prefix < 4096; prefix++) {
        final unnamed =
            '${prefix.toRadixString(16).padLeft(3, '0')}'
            '${(prefix >> 4 & 15).toRadixString(16)}${'7' * 60}';
        final compact = shortPubkey(unnamed);
        for (var i = 0; i < 3; i++) {
          seen[i].add(compact[5 + i]);
        }
        final sources = IdentityNameSources(
          viewer: _logan,
          profiles: {
            ..._sources().profiles,
            member: UserProfile(pubkey: member, displayName: compact),
          },
        );
        final roster = [unnamed, member, _logan];
        final whole = _whole(sources, roster)[member]!;

        // Named as an unnamed member's compact npub, so the name alone is not
        // enough to tell the two apart.
        expect(whole.qualifier, isNotNull, reason: unnamed);
        expect(sources.scope(roster).resolve(member), whole, reason: unnamed);
      }
      expect([for (final characters in seen) characters.length], [32, 32, 32]);
    },
  );

  test('profiles outside the context do not create collisions', () {
    final names = _sources().scope([_wesAgent]);
    expect(names.labelFor(_wesAgent), 'Honey');
  });

  test('view-local agent roles and fallback names become facts', () {
    final bot = _key('d');
    final names = IdentityNameSources(
      profiles: {_human: UserProfile(pubkey: _human, displayName: 'Honey')},
    ).scope([_human, bot], agentPubkeys: {bot}, fallbackNames: {bot: 'Honey'});
    expect(names.labelFor(bot), 'Honey (agent)');
    expect(names.labelFor(_human), 'Honey');
    expect(names.isAgent(bot.toUpperCase()), isTrue);
    expect(names.isAgent(_human), isFalse);
  });

  test(
    'blank names fall back to the compact npub; invalid keys stay plain',
    () {
      final names = IdentityNameSources(
        profiles: {
          _human: UserProfile(pubkey: _human, displayName: '  '),
          'legacy': const UserProfile(pubkey: 'legacy', displayName: 'Honey'),
        },
      ).scope([_human, 'not-a-key', 'legacy']);
      expect(names.candidates, {_human});
      expect(names.labelFor(_human), shortPubkey(_human));
      expect(names.labelFor('not-a-key'), unknownIdentityLabel);
      // A malformed key is not an identity fact: plain name, no qualifier.
      expect(names.labelFor('legacy'), 'Honey');
    },
  );

  test('a malformed key is no agent and has no owner to load', () {
    final names = const IdentityNameSources().scope(
      [_human],
      agentPubkeys: {'not-a-key'},
      ownerPubkeys: {'not-a-key': _wes, _human: _logan},
    );
    expect(names.isAgent('not-a-key'), isFalse);
    expect(names.missingOwnerProfiles(['not-a-key']), isEmpty);
    expect(names.missingOwnerProfiles(['not-a-key', _human]), {_logan});
  });

  test('reports owner profiles to load, without inventing owner names', () {
    final sources = IdentityNameSources(
      viewer: _logan,
      profiles: {
        _human: UserProfile(pubkey: _human, displayName: 'Honey'),
        _wesAgent: UserProfile(
          pubkey: _wesAgent,
          displayName: 'Honey',
          ownerPubkey: _wes,
        ),
      },
    );
    expect(sources.scope([_human, _wesAgent]).missingOwnerProfiles(), {_wes});
    expect(
      sources.scope([_human, _wesAgent]).labelFor(_wesAgent),
      'Honey (agent)',
    );
  });

  test('mention picker labels compare all choices but keep wire names', () {
    final candidates = [
      MentionCandidate(pubkey: _human, displayName: 'Honey', isMember: true),
      MentionCandidate(
        pubkey: _wesAgent,
        displayName: 'Honey',
        isAgent: true,
        ownerPubkey: _wes,
      ),
    ];
    final names = mentionPickerNames(_sources(), candidates);
    final labeled = [
      for (final c in candidates) c.withContextLabel(names.labelFor(c.pubkey)),
    ];
    // A query that matches only the agent still shows its contextual label.
    final ranked = rankMentionCandidates(labeled, 'hon');
    expect(ranked.map((c) => c.pickerLabel), ['Honey', 'Wes’s Honey']);
    // The inserted mention text still uses the agent's own name.
    expect(ranked.map((c) => c.label), ['Honey', 'Honey']);
  });

  test('a searched agent keeps its owner before its profile is cached', () {
    final scout = _key('d');
    final myScout = _key('e');
    // Only the viewer's profile is cached; the viewer's newly searched agent
    // is not, and the member bot has no known owner.
    final sources = IdentityNameSources(
      viewer: _logan,
      profiles: {_logan: UserProfile(pubkey: _logan, displayName: 'Logan')},
    );
    final candidates = buildMentionCandidates(
      members: [
        ChannelMember(
          pubkey: scout,
          role: 'bot',
          joinedAt: DateTime(2026),
          displayName: 'Scout',
        ),
      ],
      relayAgents: const [],
      sharedChannelIds: const {},
      userCache: sources.profiles,
      ownerByAgentPubkey: const {},
      searchResults: [
        UserProfile(pubkey: myScout, displayName: 'Scout', ownerPubkey: _logan),
      ],
      currentPubkey: _logan,
      ownedAgents: [OwnedAgentDirectoryEntry(pubkey: myScout)],
    );
    expect(candidates.map((c) => c.pubkey), [scout, myScout]);
    final names = mentionPickerNames(sources, candidates);
    expect(names.labelFor(myScout), 'Scout');
    expect(names.labelFor(scout), isNot(names.labelFor(myScout)));
    expect(names.labelFor(scout), isNot('Scout'));
    // The owner is the viewer, whose profile is cached: nothing to load.
    expect(names.missingOwnerProfiles(), isEmpty);
  });

  test('a scope derives the naming facts of each key once', () {
    final keys = [for (final d in '1234'.split('')) _key(d)];
    final profiles = _CountingProfiles({
      for (final key in keys) key: UserProfile(pubkey: key, displayName: key),
    });
    final names = IdentityNameSources(profiles: profiles).scope(keys);

    // Owner loading, every label, and an outside key all read the whole
    // context; each member's profile is still read once.
    names.missingOwnerProfiles();
    for (final key in keys) {
      names.labelFor(key);
    }
    names.labelFor(_key('9'));

    for (final key in keys) {
      expect(profiles.reads[key], 1, reason: key);
    }
  });
}

/// A profile map that counts lookups per key.
class _CountingProfiles extends MapBase<String, UserProfile> {
  _CountingProfiles(this._inner);

  final Map<String, UserProfile> _inner;
  final Map<String, int> reads = {};

  @override
  UserProfile? operator [](Object? key) {
    if (key is String) reads[key] = (reads[key] ?? 0) + 1;
    return _inner[key];
  }

  @override
  void operator []=(String key, UserProfile value) => _inner[key] = value;

  @override
  void clear() => _inner.clear();

  @override
  Iterable<String> get keys => _inner.keys;

  @override
  UserProfile? remove(Object? key) => _inner.remove(key);

  @override
  bool containsKey(Object? key) => _inner.containsKey(key);
}
