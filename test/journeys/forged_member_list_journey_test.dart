import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _real = '44444444-4444-4444-8444-444444444444';
const _forged = '55555555-5555-4555-8555-555555555555';
const _managed = '77777777-7777-4777-8777-777777777777';
const _hijacked = '88888888-8888-4888-8888-888888888888';
const _ambiguous = '99999999-9999-4999-8999-999999999999';
const _authorityOnly = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _handedOff = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const _upgraded = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
final _teammate = 'b' * 64;

void main() {
  // The same on a relay with NIP-MA, where a forged list can also carry a
  // `membership_authority` tag, backdated to look like a handoff the relay
  // was never shown.
  for (final nipMa in [false, true]) {
    testWidgets('a member list the relay did not sign joins nobody to anything'
        '${nipMa ? ', on a relay with membership authorities' : ''}', (
      tester,
    ) async {
      final app = await AppJourney.start(
        tester,
        channels: {_real: 'real'},
        membershipAuthority: nipMa,
        beforeLaunch: (app) {
          final relay = app.relay;
          final impostor = nostr.Keys.generate();
          final authority = nostr.Keys.generate();
          final old = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 1000;
          relay.seed([
            // Someone other than the relay signs a list naming the viewer.
            relay.sign(
              kind: 39002,
              author: impostor,
              tags: [
                ['d', _forged],
                ['p', relay.pubkey],
              ],
            ),
            relay.sign(
              kind: 39000,
              tags: [
                ['d', _forged],
                ['name', 'forged'],
                ['t', 'stream'],
                ['private'],
              ],
            ),
            // And a list for the real channel, newer than the relay's, that
            // leaves the viewer out.
            relay.sign(
              kind: 39002,
              author: impostor,
              createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60,
              tags: [
                ['d', _real],
              ],
            ),
            if (nipMa) ...[
              // A forged list that hands the channel back to the relay,
              // dated before anything real, naming the viewer again.
              relay.sign(
                kind: 39002,
                author: impostor,
                createdAt: old,
                tags: [
                  ['d', _forged],
                  ['p', relay.pubkey],
                  ['membership_authority', 'none'],
                ],
              ),
              // A channel whose authority never listed the viewer, and a
              // forged list tagged with that authority that does.
              relay.sign(
                kind: 39000,
                tags: [
                  ['d', _hijacked],
                  ['name', 'hijacked'],
                  ['t', 'stream'],
                  ['private'],
                  ['membership_authority', authority.public],
                ],
              ),
              relay.sign(
                kind: 39002,
                author: authority,
                tags: [
                  ['d', _hijacked],
                  ['p', _teammate],
                ],
              ),
              relay.sign(
                kind: 39002,
                author: impostor,
                createdAt: old,
                tags: [
                  ['d', _hijacked],
                  ['p', relay.pubkey],
                  ['membership_authority', authority.public],
                ],
              ),
            ],
          ]);
        },
      );
      // Each has something new, so it would be listed if joined.
      app.teammatePosts(_real, 'from the real channel');
      app.teammatePosts(_forged, 'from the forged channel');
      if (nipMa) app.teammatePosts(_hijacked, 'from the hijacked channel');
      await app.openTab('Messages');
      app.expectSees(['real']);
      expect(app.sees('forged'), isFalse, reason: '${app.screen}');
      expect(app.sees('hijacked'), isFalse, reason: '${app.screen}');
      await app.quit();
    });
  }

  testWidgets('a channel with a membership authority is joined by its list', (
    tester,
  ) async {
    final authority = nostr.Keys.generate();
    final impostor = nostr.Keys.generate();
    final stranger = 'c' * 64;
    final app = await AppJourney.start(
      tester,
      channels: {_real: 'real'},
      membershipAuthority: true,
      beforeLaunch: (app) {
        final relay = app.relay;
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        List<List<String>> metadata(String id, String name, String key) => [
          ['d', id],
          ['name', name],
          ['t', 'stream'],
          ['private'],
          ['membership_authority', key],
        ];
        List<List<String>> members(String id, [String? other]) => [
          ['d', id],
          ['p', relay.pubkey],
          if (other != null) ['p', other],
        ];
        relay.seed([
          relay.sign(
            kind: 39000,
            tags: metadata(_managed, 'managed', authority.public),
          ),
          // The authority's list names the viewer and one teammate. The relay
          // and an impostor each publish a newer one naming a stranger too.
          relay.sign(
            kind: 39002,
            author: authority,
            createdAt: now - 60,
            tags: members(_managed, _teammate),
          ),
          relay.sign(
            kind: 39002,
            createdAt: now - 30,
            tags: [
              ...members(_managed, stranger),
              ['p', 'd' * 64],
            ],
          ),
          relay.sign(
            kind: 39002,
            author: impostor,
            createdAt: now,
            tags: [
              ...members(_managed, stranger),
              ['p', 'e' * 64],
            ],
          ),
          // Only the authority lists the viewer here.
          relay.sign(
            kind: 39000,
            tags: metadata(_authorityOnly, 'authority only', authority.public),
          ),
          relay.sign(
            kind: 39002,
            author: authority,
            tags: members(_authorityOnly),
          ),
          // Here the authority never listed the viewer, so only the relay's
          // list and the impostor's do.
          relay.sign(
            kind: 39000,
            tags: metadata(_hijacked, 'hijacked', authority.public),
          ),
          relay.sign(kind: 39002, tags: members(_hijacked)),
          relay.sign(kind: 39002, author: impostor, tags: members(_hijacked)),
          // Two authority tags name no one, so the relay still signs.
          relay.sign(
            kind: 39000,
            tags: [
              ...metadata(_ambiguous, 'ambiguous', authority.public),
              ['membership_authority', impostor.public],
            ],
          ),
          relay.sign(kind: 39002, tags: members(_ambiguous)),
        ]);
        for (final id in [
          _real,
          _managed,
          _authorityOnly,
          _hijacked,
          _ambiguous,
        ]) {
          app.teammatePosts(id, 'from $id');
        }
      },
    );
    await app.openTab('Messages');
    app.expectSees(['real', 'managed', 'authority only', 'ambiguous']);
    expect(app.sees('hijacked'), isFalse, reason: '${app.screen}');

    await app.tapText('managed');
    await app.tapText('managed');
    app.expectSees(['2 members']);
    await app.back();
    await app.back();

    // A relay without NIP-MA ignores the tag: the relay signs every list, so
    // the authority's list says nothing and the relay's decides.
    await app.quit();
    app.relay.membershipAuthority = false;
    await app.launch();
    await app.openTab('Messages');
    app.expectSees(['real', 'ambiguous', 'hijacked']);
    expect(app.sees('authority only'), isFalse, reason: '${app.screen}');
    await app.quit();
  });

  testWidgets('a channel follows the key its lists hand it to', (tester) async {
    final first = nostr.Keys.generate();
    final second = nostr.Keys.generate();
    final owner = nostr.Keys.generate();
    final service = nostr.Keys.generate();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    late AppJourney app;

    NostrEvent metadata(
      String id,
      String name,
      nostr.Keys? authority,
      int at,
    ) => app.relay.sign(
      kind: 39000,
      createdAt: now + at,
      tags: [
        ['d', id],
        ['name', name],
        ['t', 'stream'],
        ['private'],
        if (authority != null) ['membership_authority', authority.public],
      ],
    );
    // The viewer, an owner and as many strangers as it takes to make
    // [count] members, signed by [author] (the relay when null). A list that
    // names [next] hands the channel to it.
    NostrEvent list(
      String id,
      nostr.Keys? author,
      int at,
      int count, {
      nostr.Keys? next,
    }) => app.relay.sign(
      kind: 39002,
      author: author,
      createdAt: now + at,
      tags: [
        ['d', id],
        ['p', app.relay.pubkey, '', 'member'],
        ['p', owner.public, '', 'owner'],
        for (var i = 2; i < count; i++)
          ['p', i.toRadixString(16).padLeft(64, '0'), '', 'member'],
        if (next != null) ['membership_authority', next.public],
      ],
    );

    app = await AppJourney.start(
      tester,
      channels: {_real: 'real'},
      membershipAuthority: true,
      beforeLaunch: (journey) {
        app = journey;
        journey.relay.seed([
          metadata(_handedOff, 'handed', first, -60),
          list(_handedOff, first, -60, 2),
          // An ordinary channel, whose owner will upgrade it.
          metadata(_upgraded, 'upgraded', null, -60),
          list(_upgraded, null, -60, 2),
        ]);
        for (final id in [_real, _handedOff, _upgraded]) {
          journey.teammatePosts(id, 'from $id');
        }
      },
    );
    await app.openTab('Messages');
    app.expectSees(['real', 'handed', 'upgraded']);

    // The first authority hands the channel to a second. Its handoff list is
    // the membership until the second signs one, and the second's lists are
    // heard live from then on, not the first's.
    await app.tapText('handed');
    await app.tapText('handed');
    app.expectSees(['2 members']);
    app.relay
      ..deliver(metadata(_handedOff, 'handed', second, 10))
      ..deliver(list(_handedOff, first, 10, 3, next: second));
    await app.settle();
    app.expectSees(['3 members']);
    app.relay.deliver(list(_handedOff, second, 20, 4));
    await app.settle();
    app.expectSees(['4 members']);
    // The first key's later list is nobody's now, here or on a later look.
    app.relay.deliver(list(_handedOff, first, 30, 9));
    await app.settle();
    await app.back();
    await app.back();
    await app.tapText('handed');
    await app.tapText('handed');
    app.expectSees(['4 members']);
    await app.back();
    await app.back();

    // An owner of the ordinary channel gives it an authority that is not an
    // owner, and from then on only that key's lists decide: not the relay's.
    await app.tapText('upgraded');
    await app.tapText('upgraded');
    app.expectSees(['2 members']);
    app.relay
      ..deliver(metadata(_upgraded, 'upgraded', service, 10))
      ..deliver(list(_upgraded, owner, 10, 3, next: service));
    await app.settle();
    app.expectSees(['3 members']);
    app.relay.deliver(list(_upgraded, service, 20, 4));
    await app.settle();
    app.expectSees(['4 members']);
    app.relay.deliver(list(_upgraded, null, 30, 9));
    await app.settle();
    await app.back();
    await app.back();
    await app.tapText('upgraded');
    await app.tapText('upgraded');
    app.expectSees(['4 members']);
    await app.quit();
  });
}
