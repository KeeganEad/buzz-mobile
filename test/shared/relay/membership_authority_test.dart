import 'dart:convert';

import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

NostrEvent _list(
  String id, {
  required int at,
  String channel = 'c1',
  String signer = 'relay',
  int kind = 39002,
  String? authority,
}) => NostrEvent(
  id: id,
  pubkey: signer,
  createdAt: at,
  kind: kind,
  tags: [
    ['d', channel],
    if (authority != null) ['membership_authority', authority],
  ],
  content: '',
  sig: '',
);

class _FixedRelayConfig extends RelayConfigNotifier {
  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'wss://relay.example', nsec: null);
}

void main() {
  group('which member list counts', () {
    // The rule is one function every member list read goes through; each row
    // is a relay's answer to a read that names no author, in any order.
    final cases =
        <
          (String, List<NostrEvent>, String?) // name, lists, winner's id
        >[
          (
            'the newest wins whoever signed it',
            [
              _list('a', at: 100, signer: 'relay'),
              _list('b', at: 300, signer: 'owner'),
              _list('c', at: 200, signer: 'authority'),
            ],
            'b',
          ),
          (
            'a tie goes to the lower id',
            [
              _list('f', at: 100, signer: 'relay'),
              _list('2', at: 100, signer: 'authority'),
              _list('9', at: 100, signer: 'owner'),
            ],
            '2',
          ),
          (
            // The relay signs its own, newer list in the same step, so a
            // reader that sees only the handoff has no list; an older one
            // doesn't stand in.
            'a newest handoff list naming no authority is no list',
            [
              _list('a', at: 100, signer: 'authority'),
              _list('b', at: 200, signer: 'authority', authority: 'none'),
            ],
            null,
          ),
          (
            "the relay's list after a handoff to no authority counts",
            [
              _list('b', at: 200, signer: 'authority', authority: 'none'),
              _list('c', at: 201, signer: 'relay'),
            ],
            'c',
          ),
        ];
    for (final (name, lists, winner) in cases) {
      test(name, () {
        for (final order in [lists, lists.reversed.toList()]) {
          expect(pickMemberList('c1', order)?.id, winner);
        }
      });
    }

    test('a read that spans channels picks one list per channel, and only '
        'member lists', () {
      final picked = pickMemberLists([
        _list('a1', at: 100, channel: 'a'),
        _list('a2', at: 200, channel: 'a', signer: 'authority'),
        _list('b1', at: 100, channel: 'b'),
        _list('b2', at: 200, channel: 'b'),
        _list('c1', at: 100, channel: 'c'),
        _list('m', at: 900, channel: 'c', kind: 39000),
      ]);
      expect({for (final list in picked) list.id}, {'a2', 'b2', 'c1'});
    });
  });

  group("reading a list's membership_authority", () {
    NostrEvent big(String id, {String? authority}) => NostrEvent(
      id: id,
      pubkey: 'relay',
      createdAt: 1,
      kind: 39002,
      tags: [
        ['d', 'c1'],
        for (var i = 0; i < 95; i++) ['p', '$i', '', 'member'],
        if (authority != null) ['membership_authority', authority],
      ],
      content: '',
      sig: '',
    );

    test('a large roster is read a slice at a time, once', () async {
      final ordinary = big('o');
      final handed = big('h', authority: 'none');
      var pauses = 0;
      Future<void> pause() async => pauses++;
      await readMembershipAuthorities(
        [ordinary, handed],
        slice: 10,
        pause: pause,
      );
      // 96 tags without the tag, then 97 to reach it: 193 tags, 19 pauses.
      expect(pauses, 19);
      expect(membershipAuthorityOf(ordinary), isNull);
      expect(membershipAuthorityOf(handed), 'none');

      await readMembershipAuthorities(
        [ordinary, handed],
        slice: 10,
        pause: pause,
      );
      expect(pauses, 19, reason: 'lists already read are not read again');
      expect(pickMemberLists([handed]), isEmpty);
    });
  });

  group('whether the relay supports NIP-MA', () {
    for (final (name, response, supported) in <(String, http.Response, bool)>[
      (
        'lists the extension',
        http.Response(
          jsonEncode({
            'supported_extensions': ['buzz-gif', membershipAuthorityExtension],
          }),
          200,
        ),
        true,
      ),
      (
        'lists other extensions',
        http.Response(
          jsonEncode({
            'supported_extensions': ['buzz-gif'],
          }),
          200,
        ),
        false,
      ),
      ('lists none', http.Response(jsonEncode({'name': 'relay'}), 200), false),
      ('refuses the document', http.Response('nope', 503), false),
    ]) {
      test('a relay that $name', () async {
        final container = ProviderContainer(
          overrides: [
            relayConfigProvider.overrideWith(_FixedRelayConfig.new),
            relayInformationClientProvider.overrideWithValue(
              MockClient((request) async {
                expect(request.url.toString(), 'https://relay.example');
                return response;
              }),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.listen(relayMembershipAuthoritySupportProvider, (_, _) {});
        expect(
          await container.read(relayMembershipAuthoritySupportProvider.future),
          supported,
        );
      });
    }
  });
}
