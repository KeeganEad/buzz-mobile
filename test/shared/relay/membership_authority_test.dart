import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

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
    Map<String, dynamic> json(int kind, {String? authority}) => {
      'id': 'e$kind',
      'pubkey': 'relay',
      'created_at': 1,
      'kind': kind,
      'tags': [
        ['d', 'c1'],
        for (var i = 0; i < 95; i++) ['p', '$i', '', 'member'],
        if (authority != null) ['membership_authority', authority],
      ],
      'content': '',
      'sig': '',
    };

    test('a decoded member list carries the tag it was decoded with', () {
      final handed = NostrEvent.fromJson(json(39002, authority: 'none'));
      final ordinary = NostrEvent.fromJson(json(39002));
      // Read once while decoding: later changes to the tags don't move it.
      handed.tags.removeWhere((tag) => tag.first == 'membership_authority');
      ordinary.tags.add(['membership_authority', 'a' * 64]);
      expect(handed.membershipAuthority, 'none');
      expect(ordinary.membershipAuthority, isNull);
      expect(pickMemberLists([handed]), isEmpty);
      // Other kinds, and events built in code, read the tags when asked.
      final metadata = NostrEvent.fromJson(json(39000, authority: 'b' * 64));
      expect(metadata.membershipAuthority, 'b' * 64);
    });

    test(
      'whether lists name someone is scanned on one shared budget',
      () async {
        final list = NostrEvent.fromJson(json(39002));
        var pauses = 0;
        final budget = TagBudget(slice: 10, pause: () async => pauses++);
        expect(await listNames(list, '3', budget), isTrue);
        expect(pauses, 0, reason: 'stops at the first match');
        expect(await listNames(list, 'absent', budget), isFalse);
        expect(await listNames(list, 'absent', budget), isFalse);
        // 5 + 96 + 96 tags on one budget pause every ten: 19 times. Separate
        // counters would pause 9 + 9 and let tags run past a slice unbroken.
        expect(pauses, 19);
      },
    );
  });

  group('the second look', () {
    test('asks only for lists that name another signer', () {
      NostrEvent tagged(String signer, String? authority) => NostrEvent(
        id: signer,
        pubkey: signer,
        createdAt: 1,
        kind: 39002,
        tags: [
          ['d', 'c1'],
          if (authority != null) ['membership_authority', authority],
        ],
        content: '',
        sig: '',
      );
      expect(mayBeSuperseded(tagged('relay', null)), isFalse);
      expect(mayBeSuperseded(tagged('a', 'a')), isFalse);
      expect(mayBeSuperseded(tagged('owner', 'a')), isTrue);
      expect(mayBeSuperseded(tagged('a', 'b')), isTrue);
    });

    test('reads newest lists in one ordered query per batch, and asks again '
        'only for channels a full answer left out', () async {
      NostrEvent roster(String channel, String id) => NostrEvent(
        id: id,
        pubkey: 'relay',
        createdAt: 1,
        kind: 39002,
        tags: [
          ['d', channel],
        ],
        content: '',
        sig: '',
      );
      final requests = <List<Map<String, dynamic>>>[];
      Future<List<NostrEvent>> query(List<NostrFilter> filters) async {
        requests.add([for (final f in filters) f.toJson()]);
        final ids = filters.first.tags['#d']!;
        if (ids.length == 1) {
          return [roster(ids.single, 'single-${ids.single}')];
        }
        // c0 crowds the answer with four lists; c1 and c2 are left out.
        return [for (var i = 0; i < 4; i++) roster('c0', 'c0-$i')];
      }

      final lists = await readNewestMemberLists(
        ['c0', 'c1'],
        query,
        strong: true,
      );
      expect(requests.first, [
        {
          'kinds': [39002],
          'limit': 4,
          '#d': ['c0', 'c1'],
          'consistency': 'strong',
        },
      ]);
      expect(requests, hasLength(2), reason: 'c1 alone, asked again');
      expect(requests.last, [
        {
          'kinds': [39002],
          'limit': 2,
          '#d': ['c1'],
          'consistency': 'strong',
        },
      ]);
      expect(lists.map((l) => l.id), contains('single-c1'));

      requests.clear();
      Future<List<NostrEvent>> sparse(List<NostrFilter> filters) async {
        requests.add([for (final f in filters) f.toJson()]);
        return [roster('c0', 'c0-new')];
      }

      await readNewestMemberLists(['c0', 'c1', 'c2'], sparse);
      expect(
        requests,
        hasLength(1),
        reason:
            'an answer short of its limit is '
            'complete: a channel missing from it has no list',
      );
    });
  });

  test('a query that stops a read sends nothing after it', () async {
    var sent = 0;
    NostrEvent roster(String id) => NostrEvent(
      id: id,
      pubkey: 'relay',
      createdAt: 1,
      kind: 39002,
      tags: [
        ['d', 'c0'],
      ],
      content: '',
      sig: '',
    );
    Future<List<NostrEvent>> query(List<NostrFilter> filters) async {
      // The caller's check before each request: the refresh was retired
      // after the first answer.
      if (sent++ > 0) throw StateError('retired');
      return [for (var i = 0; i < 4; i++) roster('c0-$i')];
    }

    await expectLater(
      readNewestMemberLists(['c0', 'c1'], query),
      throwsStateError,
    );
    expect(sent, 2, reason: 'the follow-up was refused before it went out');
  });

  group('whether the relay supports NIP-MA', () {
    for (final (name, document, supported) in <(String, Object?, bool)>[
      (
        'lists the extension',
        {
          'supported_extensions': ['buzz-gif', 'buzz-membership-authority'],
        },
        true,
      ),
      (
        'lists others',
        {
          'supported_extensions': ['buzz-gif'],
        },
        false,
      ),
      ('lists none', {'name': 'relay'}, false),
      ('answers something else', 'nope', false),
    ]) {
      test('a relay whose NIP-11 document $name', () {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final support = membershipAuthoritySupportProvider(
          Uri.parse('https://relay.example'),
        );
        expect(container.read(support), isNull, reason: 'unknown at first');
        container.read(support.notifier).update(document);
        expect(container.read(support), supported);
      });
    }

    test('a lookup that fails counts as unsupported only while unknown', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final support = membershipAuthoritySupportProvider(
        Uri.parse('https://relay.example'),
      );
      container.read(support.notifier).markUnreadable();
      expect(container.read(support), isFalse);
      container.read(support.notifier).update({
        'supported_extensions': ['buzz-membership-authority'],
      });
      container.read(support.notifier).markUnreadable();
      expect(container.read(support), isTrue);
    });
  });
}
