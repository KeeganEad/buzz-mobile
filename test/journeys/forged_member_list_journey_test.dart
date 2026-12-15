import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _real = '44444444-4444-4444-8444-444444444444';
const _forged = '55555555-5555-4555-8555-555555555555';
const _managed = '77777777-7777-4777-8777-777777777777';
const _hijacked = '88888888-8888-4888-8888-888888888888';
const _ambiguous = '99999999-9999-4999-8999-999999999999';
const _authorityOnly = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
final _teammate = 'b' * 64;

void main() {
  testWidgets('a member list the relay did not sign joins nobody to anything', (
    tester,
  ) async {
    final app = await AppJourney.start(
      tester,
      channels: {_real: 'real'},
      beforeLaunch: (app) {
        final relay = app.relay;
        final impostor = nostr.Keys.generate();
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
        ]);
      },
    );
    // Both have something new, so either would be listed if joined.
    app.teammatePosts(_real, 'from the real channel');
    app.teammatePosts(_forged, 'from the forged channel');
    await app.openTab('Messages');
    app.expectSees(['real']);
    expect(app.sees('forged'), isFalse, reason: '${app.screen}');
    await app.quit();
  });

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
}
