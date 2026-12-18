import 'dart:async';
import 'dart:collection';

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

    test('decoding a member list walks its tags once', () {
      final tags = _CountingList([
        ['d', 'c1'],
        for (var i = 0; i < 50; i++) ['p', '$i'],
        ['membership_authority', 'a' * 64],
      ]);
      final list = NostrEvent.fromJson({
        'id': 'e',
        'pubkey': 'relay',
        'created_at': 1,
        'kind': 39002,
        'tags': tags,
        'content': '',
        'sig': '',
      });
      expect(list.membershipAuthority, 'a' * 64);
      expect(tags.walks, 1);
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

      final read = await readNewestMemberLists(
        ['c0', 'c1'],
        query,
        strong: true,
        since: {'c0': 300, 'c1': 200},
      );
      expect(requests.first, [
        {
          'kinds': [39002],
          'since': 200,
          'limit': 2,
          '#d': ['c0', 'c1'],
          'consistency': 'strong',
        },
      ], reason: 'one list per channel, from the earliest candidate on');
      expect(requests, hasLength(2), reason: 'c1 alone, asked again');
      expect(requests.last, [
        {
          'kinds': [39002],
          'since': 200,
          'limit': 1,
          '#d': ['c1'],
          'consistency': 'strong',
        },
      ]);
      expect(read.lists.map((l) => l.id), contains('single-c1'));
      expect(read.failed, isEmpty);

      requests.clear();
      await readNewestMemberLists(['c9'], query);
      expect(
        requests.single.single['limit'],
        1,
        reason: 'one channel, one list',
      );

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

  NostrEvent roster(String channel, String id, {int at = 1, String? by}) =>
      NostrEvent(
        id: id,
        pubkey: by ?? 'relay',
        createdAt: at,
        kind: 39002,
        tags: [
          ['d', channel],
          if (by != null) ['membership_authority', 'next'],
          ['p', 'me'],
        ],
        content: '',
        sig: '',
      );

  test(
    'a request that fails leaves its channels failed, not the read',
    () async {
      final read = await readNewestMemberLists(['c0', 'c1'], (filters) async {
        return null;
      });
      expect(read.lists, isEmpty);
      expect(read.failed, {'c0', 'c1'});
    },
  );

  test(
    'at most ten filters are out at once across batches and retries',
    () async {
      var inFlight = 0;
      var most = 0;
      final ids = [for (var i = 0; i < 250; i++) 'c$i'];
      await readNewestMemberLists(ids, (filters) async {
        inFlight += filters.length;
        most = inFlight > most ? inFlight : most;
        await Future<void>.delayed(Duration.zero);
        inFlight -= filters.length;
        final asked = filters.first.tags['#d']!;
        // Every batch answer comes back full, so its channels are asked again.
        return asked.length == 1
            ? const <NostrEvent>[]
            : [for (var i = 0; i < asked.length * 2; i++) roster('x', 'x$i')];
      });
      expect(most, lessThanOrEqualTo(10));
    },
  );

  group('the membership check', () {
    final budget = TagBudget(slice: 100, pause: () async {});
    NostrEvent list(
      String channel,
      String id, {
      int at = 1,
      required String by,
      String? authority,
      bool withMe = true,
    }) => NostrEvent(
      id: id,
      pubkey: by,
      createdAt: at,
      kind: 39002,
      tags: [
        ['d', channel],
        if (authority != null) ['membership_authority', authority],
        if (withMe) ['p', 'me'],
      ],
      content: '',
      sig: '',
    );
    Future<Map<String, MembershipCheck>> check(
      List<NostrEvent> named,
      NewestMemberLists answer, {
      Set<String> lost = const {},
      void Function(Set<String> ids)? asked,
    }) => checkMembership(
      named,
      'me',
      fetchNewest: (since) async {
        asked?.call(since.keys.toSet());
        return answer;
      },
      budget: budget,
      lost: lost,
    );
    const nothing = (lists: <NostrEvent>[], failed: <String>{});

    test('a check asks for each channel from its candidate on', () async {
      Map<String, int>? since;
      await checkMembership(
        [
          list('c0', 'a0', at: 300, by: 'a', authority: 'b'),
          list('c0', 'a-old', at: 100, by: 'a', authority: 'b'),
          list('c1', 'a1', at: 200, by: 'a', authority: 'b'),
        ],
        'me',
        fetchNewest: (times) async {
          since = times;
          return nothing;
        },
        budget: budget,
      );
      expect(since, {'c0': 300, 'c1': 200});
    });

    test('ordinary lists are joined without a second look', () async {
      final asked = <String>{};
      final checks = await check(
        [
          list('c0', 'relay', by: 'relay'),
          list('c1', 'own', by: 'a', authority: 'a'),
        ],
        nothing,
        asked: asked.addAll,
      );
      expect(asked, isEmpty);
      expect(
        checks.values.map((c) => c.membership),
        everyElement(Membership.joined),
      );
    });

    test('a handoff or upgrade list is checked: joined, removed or '
        'unconfirmed', () async {
      final newer = list('c1', 'b-new', at: 5, by: 'b', withMe: false);
      final none = list(
        'c2',
        'none',
        at: 5,
        by: 'b',
        authority: 'none',
        withMe: false,
      );
      final checks = await check(
        [
          list('c0', 'up0', by: 'owner', authority: 'a'),
          list('c1', 'up1', by: 'owner', authority: 'b'),
          list('c2', 'up2', by: 'a', authority: 'b'),
          list('c3', 'up3', by: 'owner', authority: 'a'),
        ],
        (lists: [newer, none], failed: {'c3'}),
      );
      expect(checks['c0']!.membership, Membership.joined);
      expect(checks['c1']!.membership, Membership.removed);
      expect(checks['c1']!.winner.id, 'b-new');
      expect(checks['c2']!.membership, Membership.removed);
      expect(
        checks['c2']!.winner.id,
        'none',
        reason: 'the none winner is kept',
      );
      expect(checks['c3']!.membership, Membership.unconfirmed);
      expect(checks['c3']!.candidate.id, 'up3');
    });

    test('a handoff to none from the #p read, or a list already lost, is '
        'removed without asking', () async {
      final asked = <String>{};
      final checks = await check(
        [
          list('c0', 'none', by: 'a', authority: 'none'),
          list('c1', 'old', by: 'owner', authority: 'a'),
        ],
        nothing,
        lost: {'old'},
        asked: asked.addAll,
      );
      expect(asked, isEmpty);
      expect(checks['c0']!.membership, Membership.removed);
      expect(checks['c0']!.winner.id, 'none');
      expect(checks['c1']!.membership, Membership.removed);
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

    test('settings looks the document up once, ever, while unknown', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final support = container.read(
        membershipAuthoritySupportProvider(
          Uri.parse('https://relay.example'),
        ).notifier,
      );
      final document = Completer<Object?>();
      var fetches = 0;
      Future<Object?> fetch() {
        fetches++;
        return document.future;
      }

      support.lookUpOnce(fetch);
      support.lookUpOnce(fetch);
      document.completeError(StateError('offline'));
      await Future<void>.delayed(Duration.zero);
      support.lookUpOnce(fetch);
      expect(fetches, 1);
    });

    test(
      "an older lookup's answer doesn't overwrite a newer document",
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final support = container.read(
          membershipAuthoritySupportProvider(
            Uri.parse('https://relay.example'),
          ).notifier,
        );
        final old = Completer<Object?>();
        support.lookUpOnce(() => old.future);
        // Profile discovery on the new connection answers first.
        support.update({
          'supported_extensions': ['buzz-membership-authority'],
        });
        old.complete({'supported_extensions': <String>[]});
        await Future<void>.delayed(Duration.zero);
        expect(
          container.read(
            membershipAuthoritySupportProvider(
              Uri.parse('https://relay.example'),
            ),
          ),
          isTrue,
        );
      },
    );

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

/// A list that counts how many times it is walked.
class _CountingList extends ListBase<dynamic> {
  _CountingList(this._inner);
  final List<dynamic> _inner;
  int walks = 0;

  @override
  Iterator<dynamic> get iterator {
    walks++;
    return _inner.iterator;
  }

  @override
  int get length => _inner.length;
  @override
  set length(int value) => _inner.length = value;
  @override
  dynamic operator [](int index) => _inner[index];
  @override
  void operator []=(int index, dynamic value) => _inner[index] = value;
}
