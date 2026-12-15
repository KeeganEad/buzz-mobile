import 'dart:async';

import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/fake_relay.dart';

const _channel = '11111111-1111-4111-8111-111111111111';

typedef Step = (nostr.Keys?, int, List<String>, List<String>);

/// Who signs a channel's member list (NIP-MA): the one rule every member list
/// read shares.
void main() {
  late FakeRelay relay;
  late ProviderContainer container;
  final authority = nostr.Keys.generate();
  final other = nostr.Keys.generate();

  Future<RosterTrust> trust({bool supported = true}) async {
    relay = FakeRelay(membershipAuthority: supported);
    container = ProviderContainer(overrides: relay.overrides);
    addTearDown(container.dispose);
    final connected = Completer<void>();
    container.listen(relaySessionProvider, (_, state) {
      if (state.status == SessionStatus.connected && !connected.isCompleted) {
        connected.complete();
      }
    }, fireImmediately: true);
    await connected.future;
    return readRosterTrust(container.read(Provider((ref) => ref)));
  }

  NostrEvent metadata(
    List<String> authorities, {
    nostr.Keys? author,
    String channel = _channel,
  }) => relay.sign(
    kind: 39000,
    author: author,
    tags: [
      ['d', channel],
      ['t', 'stream'],
      for (final key in authorities) ['membership_authority', key],
    ],
  );

  NostrEvent list(nostr.Keys? author, {String channel = _channel}) =>
      relay.sign(
        kind: 39002,
        author: author,
        tags: [
          ['d', channel],
          ['p', relay.pubkey],
        ],
      );

  // The signer is the relay unless the relay supports NIP-MA and its own
  // metadata names exactly one well-formed authority.
  group('the signer of a channel\'s member list', () {
    for (final (name, supported, authors, signedByRelay, named) in [
      ('is the named authority', true, [authority.public], true, true),
      (
        'is the relay when the relay lacks NIP-MA',
        false,
        [authority.public],
        true,
        false,
      ),
      ('is the relay when none is named', true, <String>[], true, false),
      (
        'is the relay when two are named',
        true,
        [authority.public, other.public],
        true,
        false,
      ),
      (
        'is the relay when the key is malformed',
        true,
        ['not-a-key'],
        true,
        false,
      ),
      (
        'is the relay when someone else wrote the metadata',
        true,
        [authority.public],
        false,
        false,
      ),
    ]) {
      test(name, () async {
        final roster = await trust(supported: supported);
        final event = metadata(authors, author: signedByRelay ? null : other);
        expect(
          roster.signerFor(_channel, event),
          named ? authority.public : relay.relayKeys.public,
        );
      });
    }

    test('is moved by a signed list, never by later metadata', () async {
      final roster = await trust();
      expect(
        roster.signerFor(_channel, metadata([authority.public])),
        authority.public,
      );
      // Later metadata that names another, or none, or isn't known, can't
      // move it.
      for (final later in [
        metadata([other.public]),
        metadata([]),
        null,
      ]) {
        expect(roster.signerFor(_channel, later), authority.public);
      }
      expect(roster.signerFor('another channel', null), relay.relayKeys.public);
      // A reader is told that the relay now says something no list has
      // proved, so it goes looking for the list; metadata that is unclear
      // says nothing.
      expect(roster.contradicts(_channel, metadata([other.public])), isTrue);
      expect(roster.contradicts(_channel, metadata([])), isTrue);
      expect(roster.contradicts(_channel, metadata([authority.public])), false);
      expect(
        roster.contradicts(
          _channel,
          metadata([authority.public, other.public]),
        ),
        isFalse,
      );
      expect(
        roster.contradicts(_channel, metadata([other.public], author: other)),
        isFalse,
      );
    });

    test('stays the relay for a channel created without one', () async {
      final roster = await trust();
      expect(roster.signerFor(_channel, metadata([])), relay.relayKeys.public);
      // Settled, so no further metadata read is needed, and later metadata
      // naming an authority can't take the list from the relay.
      expect(roster.knownSigner(_channel), relay.relayKeys.public);
      expect(
        roster.signerFor(_channel, metadata([authority.public])),
        relay.relayKeys.public,
      );
      expect(
        roster.contradicts(_channel, metadata([authority.public])),
        isTrue,
      );
    });
  });

  // From then on only a signed list moves a channel: its signer's handoff
  // (to a key, or `none` for the relay), or, while the relay signs, an
  // owner's upgrade (NIP-MA examples 15 to 22 and 25 and 26 as they apply to
  // a client that trusts the relay's lists). `names` are the
  // `membership_authority` tags a list carries; each step says whom it is
  // signed by (null for the relay) and when.
  group('the signer of a channel after signed lists', () {
    final next = nostr.Keys.generate();
    final owner = nostr.Keys.generate();
    final creator = nostr.Keys.generate();
    final stranger = nostr.Keys.generate();
    Step step(
      nostr.Keys? by,
      int at, {
      List<String> names = const [],
      List<String> owners = const [],
    }) => (by, at, names, owners);
    for (final (name, seeded, creates, steps, counted, signer)
        in <
          (
            String,
            nostr.Keys?,
            nostr.Keys?,
            List<Step>,
            List<bool>,
            nostr.Keys?,
          )
        >[
          (
            'a handoff moves the signer to the key it names',
            authority,
            null,
            [
              step(authority, 10, names: [next.public]),
            ],
            [true],
            next,
          ),
          (
            'the outgoing key\'s newer list is ignored',
            authority,
            null,
            [
              step(authority, 10, names: [next.public]),
              step(authority, 20),
            ],
            [true, false],
            next,
          ),
          (
            'the new signer\'s list older than the handoff is ignored',
            authority,
            null,
            [
              step(authority, 10, names: [next.public]),
              step(next, 5),
              step(next, 11),
            ],
            [true, false, true],
            next,
          ),
          (
            'a tag naming the current authority changes nothing',
            authority,
            null,
            [
              step(authority, 10, names: [authority.public]),
              step(authority, 11),
            ],
            [true, true],
            authority,
          ),
          (
            'a handoff to none gives the relay back its lists',
            authority,
            null,
            [
              step(authority, 10, names: ['none']),
              step(null, 9),
              step(null, 11),
              step(authority, 12),
            ],
            [true, false, true, false],
            null,
          ),
          (
            'the relay cannot move a channel with a list of its own',
            null,
            null,
            [
              step(null, 10, names: [next.public]),
              step(next, 11),
            ],
            [true, false],
            null,
          ),
          (
            'an owner upgrades a channel the relay signs',
            null,
            null,
            [
              step(null, 5, owners: [owner.public]),
              step(owner, 10, names: [next.public]),
              step(next, 11),
              step(null, 12),
            ],
            [true, true, true, false],
            next,
          ),
          (
            'a list that is not an owner\'s cannot upgrade',
            null,
            null,
            [
              step(null, 5, owners: [owner.public]),
              step(stranger, 10, names: [next.public]),
            ],
            [true, false],
            null,
          ),
          (
            'an upgrade while an authority holds the channel is ignored',
            authority,
            null,
            [
              step(authority, 5, owners: [owner.public]),
              step(owner, 10, names: [next.public]),
            ],
            [true, false],
            authority,
          ),
          (
            'an upgrade not newer than the relay\'s list is ignored',
            null,
            null,
            [
              step(null, 10, owners: [owner.public]),
              step(owner, 9, names: [next.public]),
            ],
            [true, false],
            null,
          ),
          (
            'a channel handed back to the relay can be upgraded again',
            authority,
            null,
            [
              step(authority, 10, names: ['none'], owners: [owner.public]),
              step(owner, 11, names: [next.public]),
            ],
            [true, true],
            next,
          ),
          (
            'the creator upgrades a channel no list was read for',
            null,
            creator,
            [
              step(creator, 10, names: [next.public]),
            ],
            [true],
            next,
          ),
          (
            'someone else cannot upgrade it',
            null,
            creator,
            [
              step(stranger, 10, names: [next.public]),
            ],
            [false],
            null,
          ),
          (
            'a creator the relay no longer lists as an owner cannot upgrade',
            null,
            creator,
            [
              step(null, 5, owners: [owner.public]),
              step(creator, 10, names: [next.public]),
            ],
            [true, false],
            null,
          ),
          (
            'a malformed or repeated tag makes the list not count',
            authority,
            null,
            [
              step(authority, 10, names: ['not-a-key']),
              step(authority, 11, names: [next.public, other.public]),
              step(authority, 12),
            ],
            [false, false, true],
            authority,
          ),
        ]) {
      test(name, () async {
        final roster = await trust();
        roster.signerFor(
          _channel,
          relay.sign(
            kind: 39000,
            tags: [
              ['d', _channel],
              ['t', 'stream'],
              if (seeded != null) ['membership_authority', seeded.public],
              if (creates != null) ['P', creates.public],
            ],
          ),
        );
        final results = <bool>[];
        for (final (by, at, names, owners) in steps) {
          final event = relay.sign(
            kind: 39002,
            author: by,
            createdAt: 1700000000 + at,
            tags: [
              ['d', _channel],
              for (final key in owners) ['p', key, '', 'owner'],
              for (final key in names) ['membership_authority', key],
            ],
          );
          results.add(roster.follow(_channel, [event]).isNotEmpty);
        }
        expect(results, counted);
        expect(
          roster.knownSigner(_channel),
          signer?.public ?? relay.relayKeys.public,
        );
      });
    }
  });

  // A read keeps a list only from its channel's signer. It withholds a
  // channel when it can't tell the refused list from the real one, so a
  // caller never purges on that: no metadata says who signs, or the metadata
  // names a signer no list has been accepted for yet (the list that handed
  // the channel to it may be the membership). Once the chain has a list,
  // another key's list is plainly not the channel's.
  group('member lists a read accepts', () {
    for (final (name, supported, withMetadata, signer, accepted, withheld) in [
      (
        'the authority\'s with its metadata',
        true,
        true,
        authority,
        true,
        false,
      ),
      (
        'the authority\'s without metadata to name it',
        true,
        false,
        authority,
        false,
        true,
      ),
      (
        'the relay\'s without metadata, as for an ordinary channel',
        true,
        false,
        null,
        true,
        false,
      ),
      (
        'the relay\'s once the metadata names an authority',
        true,
        true,
        null,
        false,
        true,
      ),
      ('an impostor\'s with metadata', true, true, other, false, true),
      ('an impostor\'s without metadata', true, false, other, false, true),
      (
        'the authority\'s on a relay without NIP-MA',
        false,
        true,
        authority,
        false,
        false,
      ),
    ]) {
      test(name, () async {
        final roster = await trust(supported: supported);
        if (withMetadata) {
          relay.seed([
            metadata([authority.public]),
          ]);
        }
        final lists = await acceptMemberLists(relay.session, roster, [
          list(signer),
        ]);
        expect(lists.lists, hasLength(accepted ? 1 : 0));
        expect(lists.withheld, withheld ? {_channel} : isEmpty);
      });
    }
  });

  // The relay's metadata alone never moves a list's signer. When it names
  // one the chain isn't at, the read looks for the signed handoff that moved
  // it: with one, the new signer's list counts; without, the list is only
  // withheld, so a caller cannot purge on a change nothing proved.
  group('member lists after the metadata names a new signer', () {
    for (final (name, handoffOnRelay, signer, accepted, withheld)
        in <(String, bool, nostr.Keys, bool, bool)>[
          (
            'the new signer\'s list with the handoff to show for it',
            true,
            other,
            true,
            false,
          ),
          (
            'the new signer\'s list with no proof of the handoff',
            false,
            other,
            false,
            true,
          ),
          (
            'the old signer\'s list while the move is unproved',
            false,
            authority,
            true,
            false,
          ),
          (
            'the old signer\'s list once the handoff is proved',
            true,
            authority,
            false,
            false,
          ),
        ]) {
      test(name, () async {
        final roster = await trust();
        roster.signerFor(_channel, metadata([authority.public]));
        final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        relay.seed([
          // Re-signed after the authority handed the channel on.
          relay.sign(
            kind: 39000,
            createdAt: at + 5,
            tags: [
              ['d', _channel],
              ['t', 'stream'],
              ['membership_authority', other.public],
            ],
          ),
          if (handoffOnRelay)
            relay.sign(
              kind: 39002,
              author: authority,
              createdAt: at + 10,
              tags: [
                ['d', _channel],
                ['membership_authority', other.public],
              ],
            ),
        ]);
        final candidate = relay.sign(
          kind: 39002,
          author: signer,
          // The handed-off channel's own list is the newer one; the old
          // signer's is whatever it signed before.
          createdAt: signer == other ? at + 20 : at + 1,
          tags: [
            ['d', _channel],
            ['p', relay.pubkey],
          ],
        );
        final lists = await acceptMemberLists(relay.session, roster, [
          candidate,
        ]);
        expect(lists.lists, accepted ? [candidate] : isEmpty);
        expect(lists.withheld, withheld ? {_channel} : isEmpty);
      });
    }
  });

  // A client that was away during handoffs still holds the key it knew. The
  // relay keeps serving each handoff list, so it walks them: key `i` hands to
  // key `names` at time `at`, each signed by its own key. A stranger's "handoff"
  // and one older than what the client already accepted move nothing.
  group('walking handoffs a client missed', () {
    final keys = [for (var i = 0; i < 20; i++) nostr.Keys.generate()];
    final stranger = nostr.Keys.generate();
    // (name, handoffs on the relay as (by, to, at), a list from key 0 the
    // client already accepted at this time or null, the key it ends on, and
    // whether the walk ended at a signer with no handoff).
    for (final (name, handoffs, known, ends, complete)
        in <(String, List<(int, int, int)>, int?, int, bool)>[
          (
            'a client that missed two handoffs ends on the third key',
            [(0, 1, 10), (1, 2, 20)],
            null,
            2,
            true,
          ),
          (
            'it stops at the key that has handed nothing on',
            [(0, 1, 10)],
            null,
            1,
            true,
          ),
          (
            'a handoff from another key does not move it',
            [(-1, 1, 10)],
            null,
            0,
            true,
          ),
          (
            'a forged hop after a real one does not move it',
            [(0, 1, 10), (-1, 2, 20)],
            null,
            1,
            true,
          ),
          (
            'a handoff older than the newest list it accepted does not move it',
            [(0, 1, 10)],
            20,
            0,
            true,
          ),
          (
            'a chain past the bound leaves the channel unsettled',
            [for (var i = 0; i < 18; i++) (i, i + 1, 10 + i)],
            null,
            16,
            false,
          ),
        ]) {
      test(name, () async {
        final roster = await trust();
        final at = 1700000000;
        roster.signerFor(
          _channel,
          relay.sign(
            kind: 39000,
            tags: [
              ['d', _channel],
              ['t', 'stream'],
              ['membership_authority', keys[0].public],
            ],
          ),
        );
        if (known != null) {
          roster.follow(_channel, [
            relay.sign(
              kind: 39002,
              author: keys[0],
              createdAt: at + known,
              tags: [
                ['d', _channel],
              ],
            ),
          ]);
        }
        relay.seed([
          for (final (by, to, time) in handoffs)
            relay.sign(
              kind: 39002,
              author: by < 0 ? stranger : keys[by],
              createdAt: at + time,
              tags: [
                ['d', _channel],
                ['membership_authority', keys[to].public],
              ],
            ),
        ]);
        final walk = await roster.readChain(relay.session, _channel);
        expect(roster.knownSigner(_channel), keys[ends].public);
        expect(walk.complete, complete);
      });
    }

    test('a read withholds a channel whose walk hit the bound', () async {
      final roster = await trust();
      final at = 1700000000;
      NostrEvent handoff(int by, int to) => relay.sign(
        kind: 39002,
        author: keys[by],
        createdAt: at + by,
        tags: [
          ['d', _channel],
          ['membership_authority', keys[to].public],
        ],
      );
      // The metadata names a key the walk reaches, and the chain goes on.
      NostrEvent metadataNaming(nostr.Keys key) => relay.sign(
        kind: 39000,
        tags: [
          ['d', _channel],
          ['t', 'stream'],
          ['membership_authority', key.public],
        ],
      );
      roster.signerFor(_channel, metadataNaming(keys[0]));
      relay.seed([
        metadataNaming(keys[16]),
        for (var i = 0; i < 18; i++) handoff(i, i + 1),
      ]);
      final lists = await acceptMemberLists(relay.session, roster, [
        list(stranger),
      ]);
      expect(roster.knownSigner(_channel), keys[16].public);
      expect(lists.lists, isEmpty);
      expect(lists.withheld, {_channel});
    });
  });

  // A client that has never seen the channel seeds its chain from metadata
  // that names the signer a handoff or upgrade chose, who may have published
  // nothing yet. Mobile trusts what the relay signed (the metadata and the
  // creator it names) but not what a list says about itself, so the list that
  // made the change is the membership only when the channel's creator signed
  // it and it names the seeded signer. Any other key's, and any list at all
  // for a channel seeded at the relay, is no entry: the channel has no
  // membership until the signer publishes, and is neither purged nor empty.
  // `via` is who signed that list and `names` the tag it carries.
  group('a channel whose new signer is silent', () {
    final next = nostr.Keys.generate();
    final owner = nostr.Keys.generate();
    final creator = nostr.Keys.generate();
    final later = nostr.Keys.generate();
    final stranger = nostr.Keys.generate();
    // (name, who the metadata names, who signed the change, its tag, taken)
    for (final (name, seeded, via, names, taken)
        in <(String, nostr.Keys?, nostr.Keys, String, bool)>[
          ('a handoff by the creator', next, creator, next.public, true),
          ('an upgrade by the creator', next, creator, next.public, true),
          (
            'a handoff by another authority',
            next,
            authority,
            next.public,
            false,
          ),
          ('an upgrade by another owner', next, owner, next.public, false),
          ('a handoff to none', null, authority, 'none', false),
          ('a handoff to none by the creator', null, creator, 'none', false),
          (
            'a creator\'s list naming another key',
            next,
            creator,
            later.public,
            false,
          ),
          (
            'a creator\'s list naming none, when a key is named',
            next,
            creator,
            'none',
            false,
          ),
        ]) {
      NostrEvent change(FakeRelay relay, {int at = 0}) => relay.sign(
        kind: 39002,
        author: via,
        createdAt: 1700000000 + at,
        tags: [
          ['d', _channel],
          ['p', relay.pubkey, '', 'member'],
          ['p', owner.public, '', 'owner'],
          ['membership_authority', names],
        ],
      );
      NostrEvent seed(FakeRelay relay) => relay.sign(
        kind: 39000,
        tags: [
          ['d', _channel],
          ['t', 'stream'],
          ['P', creator.public],
          if (seeded != null) ['membership_authority', seeded.public],
        ],
      );

      test('the channel list ${taken ? 'takes' : 'refuses'} $name', () async {
        final roster = await trust();
        final entry = change(relay);
        relay.seed([seed(relay)]);
        final lists = await acceptMemberLists(relay.session, roster, [entry]);
        expect(lists.lists, taken ? [entry] : isEmpty);
        // Until the new signer has a list, nothing says the viewer isn't in
        // a list that was refused.
        expect(lists.withheld, taken ? isEmpty : {_channel});
        expect(
          roster.knownSigner(_channel),
          (seeded ?? relay.relayKeys).public,
        );
      });

      test('the roster read ${taken ? 'takes' : 'refuses'} $name', () async {
        final roster = await trust();
        final entry = change(relay);
        relay.seed([seed(relay), entry]);
        final read = await roster.readRoster(relay.session, _channel);
        expect(read.list, taken ? entry : isNull);
        expect(read.settled, taken);
        expect(
          roster.knownSigner(_channel),
          (seeded ?? relay.relayKeys).public,
        );
      });

      if (taken) {
        test('after $name only newer lists of the signer count', () async {
          final roster = await trust();
          final entry = change(relay);
          roster.signerFor(_channel, seed(relay));
          expect(roster.follow(_channel, [entry]), [entry]);
          NostrEvent own(int at) => relay.sign(
            kind: 39002,
            author: seeded,
            createdAt: 1700000000 + at,
            tags: [
              ['d', _channel],
            ],
          );
          expect(roster.follow(_channel, [own(-5)]), isEmpty);
          final newer = own(5);
          expect(roster.follow(_channel, [newer]), [newer]);
          expect(roster.current(_channel, [entry, newer]), [newer]);
        });
      }
    }

    NostrEvent seededAt(nostr.Keys? key) => relay.sign(
      kind: 39000,
      tags: [
        ['d', _channel],
        ['t', 'stream'],
        ['P', creator.public],
        if (key != null) ['membership_authority', key.public],
      ],
    );
    NostrEvent listBy(
      nostr.Keys? by,
      int at, {
      String? names,
      bool viewer = true,
    }) => relay.sign(
      kind: 39002,
      author: by,
      createdAt: 1700000000 + at,
      tags: [
        ['d', _channel],
        if (viewer) ['p', relay.pubkey, '', 'member'],
        ['p', owner.public, '', 'owner'],
        if (names != null) ['membership_authority', names],
      ],
    );

    // A relay can serve any key's list, backdated to precede the real one.
    test('a forged entry in an ordinary channel is refused', () async {
      final roster = await trust();
      final forged = listBy(stranger, -1000, names: 'none');
      relay.seed([seededAt(null)]);
      final lists = await acceptMemberLists(relay.session, roster, [forged]);
      expect(lists.lists, isEmpty);
      expect(lists.withheld, {_channel});
      final read = await roster.readRoster(relay.session, _channel);
      expect(read.list, isNull);
      expect(read.settled, isFalse);
    });

    test(
      'a forged entry names the signer; the signer\'s own list wins',
      () async {
        final roster = await trust();
        // B's own list leaves the viewer out; a forged list tagged B, which
        // the channel list's `#p` read returns instead, would put it back.
        final own = listBy(next, 0, viewer: false);
        final forged = listBy(stranger, -1000, names: next.public);
        relay.seed([seededAt(next), own]);
        final lists = await acceptMemberLists(relay.session, roster, [forged]);
        expect(lists.lists, isEmpty);
        expect(lists.withheld, isEmpty);
        final read = await roster.readRoster(relay.session, _channel);
        expect(read.list, own);
        expect(read.settled, isTrue);
      },
    );

    test(
      'a creator\'s backdated entry loses to a newer list of the signer',
      () async {
        final roster = await trust();
        final entry = listBy(creator, -1000, names: next.public);
        final own = listBy(next, 0, viewer: false);
        relay.seed([seededAt(next), entry, own]);
        final read = await roster.readRoster(relay.session, _channel);
        expect(read.list, own);
        expect(read.settled, isTrue);
        final lists = await acceptMemberLists(relay.session, roster, [entry]);
        expect(lists.lists, isEmpty);
      },
    );

    test('the newest entry the creator signed counts', () async {
      final roster = await trust();
      final older = listBy(creator, 0, names: next.public);
      final newer = listBy(creator, 10, names: next.public);
      relay.seed([seededAt(next), older, newer]);
      final read = await roster.readRoster(relay.session, _channel);
      expect(read.list, newer);
      // Whichever order they come in.
      final again = (await trust());
      relay.seed([seededAt(next)]);
      again.signerFor(_channel, seededAt(next));
      expect(again.current(_channel, [newer, older]), [newer]);
    });

    test(
      'a read with no list from anyone leaves the channel unsettled',
      () async {
        final roster = await trust();
        relay.seed([seededAt(next)]);
        final read = await roster.readRoster(relay.session, _channel);
        expect(read.list, isNull);
        expect(read.settled, isFalse);
      },
    );
  });
}
