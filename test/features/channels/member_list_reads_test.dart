import 'dart:io';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/mobile_huddle_controller.dart';
import 'package:buzz/shared/channels/saved_message_store.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';

const _channel = '11111111-1111-4111-8111-111111111111';
const _scope = (communityId: 'community', pubkey: 'me');
const _page = (channelId: _channel, rootId: '');

/// Every read of one channel's member list, against a relay that, like one
/// with NIP-MA, answers a read that names no `authors` with every list it
/// holds for the channel: its own, an owner's upgrade list, an authority's and
/// a handoff list. The newest one is the membership, whoever signed it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeRelay relay;
  late ProviderContainer container;
  late SavedMessageStore store;
  final owner = nostr.Keys.generate();
  final authorityA = nostr.Keys.generate();
  final teammates = [for (var i = 1; i <= 4; i++) '$i' * 64];
  late int now;

  NostrEvent list(
    nostr.Keys author,
    int age,
    List<String> others, {
    bool withMe = true,
    String? authority,
    int? validUntil,
  }) => relay.sign(
    kind: 39002,
    author: author,
    createdAt: now - age,
    tags: [
      ['d', _channel],
      if (authority != null) ['membership_authority', authority],
      if (validUntil != null) ['valid_until', '$validUntil'],
      if (withMe) ['p', relay.pubkey, '', 'owner'],
      for (final pubkey in others) ['p', pubkey, '', 'member'],
    ],
  );

  /// Starts the app on a relay that holds [lists], with the channel listed.
  Future<void> start(
    List<NostrEvent> Function() lists, {
    bool authoritySupported = true,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final directory = await Directory.systemTemp.createTemp('buzz-lists');
    addTearDown(() => directory.delete(recursive: true));
    store = SavedMessageStore(
      root: () async => directory,
      diagnostics: const NoopDiagnosticReporter(),
    );
    relay = FakeRelay(membershipAuthority: authoritySupported);
    now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    relay.seed([
      relay.sign(
        kind: 39000,
        author: nostr.Keys.generate(),
        tags: [
          ['d', _channel],
          ['name', 'managed'],
          ['t', 'stream'],
          ['private'],
        ],
      ),
      ...lists(),
    ]);
    container = ProviderContainer(
      overrides: [
        ...relay.overrides,
        savedPrefsProvider.overrideWithValue(
          await SharedPreferences.getInstance(),
        ),
        savedMessageScopeProvider.overrideWithValue(_scope),
        savedMessageStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(container.dispose);
    container.listen(channelsProvider, (_, _) {});
  }

  Future<Channel?> listed() async {
    final channels = await container.read(channelsProvider.future);
    return channels.where((c) => c.id == _channel).firstOrNull;
  }

  Future<List<String>> sheet() async {
    final provider = channelMembersProvider(_channel);
    container.invalidate(provider);
    container.listen(provider, (_, _) {});
    final members = await container.read(provider.future);
    return [for (final member in members) member.pubkey];
  }

  Future<Object> headCount() async {
    try {
      return await container.read(huddleHumanCountProvider)(_channel);
    } on StateError catch (error) {
      return error;
    }
  }

  // Each row: the lists the relay holds when the app starts, the lists that
  // arrive while it runs, and who the channel's newest list names.
  for (final (name, initial, later, expected)
      in <
        (
          String,
          List<NostrEvent> Function(),
          List<NostrEvent> Function(),
          List<String> Function(),
        )
      >[
        (
          // The owner upgrades the channel to a membership authority B that
          // hasn't signed anything yet: the upgrade list is the membership.
          'an upgrade whose new authority is silent',
          () => [
            list(nostr.Keys.generate(), 300, [teammates[0]]),
          ],
          () => [
            list(
              owner,
              100,
              [teammates[0], teammates[1]],
              authority: 'b' * 64,
              validUntil: now + 3600,
            ),
          ],
          () => [relay.pubkey, teammates[0], teammates[1]],
        ),
        (
          // A hands the channel to B, who hasn't signed anything yet: A's
          // handoff list is the membership, not the older lists before it.
          'a handoff to an authority that is silent',
          () => [
            list(nostr.Keys.generate(), 400, [teammates[0]]),
            list(owner, 300, [teammates[0], teammates[1]]),
            list(authorityA, 200, [teammates[0]]),
          ],
          () => [
            list(authorityA, 100, [
              teammates[0],
              teammates[2],
            ], authority: 'b' * 64),
          ],
          () => [relay.pubkey, teammates[0], teammates[2]],
        ),
        (
          // A hands the channel back to no authority while the app runs: the
          // list the relay signs next is newer than A's, and counts.
          'a handoff to no authority',
          () => [
            list(nostr.Keys.generate(), 400, [teammates[0]]),
            list(authorityA, 100, [teammates[0], teammates[1]]),
          ],
          () => [
            list(nostr.Keys.generate(), 0, [teammates[3]]),
          ],
          () => [relay.pubkey, teammates[3]],
        ),
      ]) {
    test(
      '$name: the channel stays listed and the newest list counts',
      () async {
        await start(initial);
        var channel = await listed();
        expect(channel?.isMember, isTrue);
        final ticket = store.capture(_scope, _page);

        relay.seed(later());
        await container.read(channelsProvider.notifier).refresh();

        channel = await listed();
        expect(channel?.isMember, isTrue, reason: 'listed after the change');
        expect(store.isCurrent(ticket), isTrue, reason: 'saved copy purged');
        expect(channel?.memberCount, expected().length);
        expect(await sheet(), expected());
        expect(await headCount(), expected().length);

        // Every read of a member list is authorless: the relay answers with
        // the lists of everyone who signed one, and the newest counts.
        final reads = [
          for (final filters in relay.queries)
            for (final filter in filters)
              if ((filter['kinds'] as List?)?.contains(39002) ?? false) filter,
        ];
        expect(reads, isNotEmpty);
        expect(reads.where((f) => f.containsKey('authors')), isEmpty);
      },
    );
  }

  /// The 39002 reads that name channels by `#d` (the check for a newer list),
  /// as opposed to the `#p` read that finds the user's channels.
  List<Map<String, dynamic>> listReadsByChannel() => [
    for (final filters in relay.queries)
      for (final filter in filters)
        if (((filter['kinds'] as List?)?.contains(39002) ?? false) &&
            filter.containsKey('#d'))
          filter,
  ];

  // Each row: the lists the relay holds when the app starts (the viewer is in
  // the newest of them, which names an authority), then a newer list that
  // leaves the viewer out. The `#p` read still returns the older list.
  for (final (name, initial, newer)
      in <(String, List<NostrEvent> Function(), NostrEvent Function())>[
        (
          'a handoff from A to B whose first list for B drops the viewer',
          () => [
            list(nostr.Keys.generate(), 400, [teammates[0]]),
            list(authorityA, 200, [teammates[0]], authority: 'b' * 64),
          ],
          () => list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
        ),
        (
          "an owner's upgrade list followed by a list that drops the viewer",
          () => [
            list(nostr.Keys.generate(), 400, [teammates[0]]),
            list(owner, 200, [teammates[0]], authority: 'b' * 64),
          ],
          () => list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
        ),
      ]) {
    test(
      '$name: the channel is removed and its saved messages purged',
      () async {
        await start(initial);
        expect((await listed())?.isMember, isTrue);
        final ticket = store.capture(_scope, _page);

        relay.seed([newer()]);
        relay.queries.clear();
        await container.read(channelsProvider.notifier).refresh();

        expect((await listed())?.isMember ?? false, isFalse);
        expect(store.isCurrent(ticket), isFalse, reason: 'saved copy purged');
        final firstReads = listReadsByChannel();
        // The next refresh knows that list was replaced: it asks nothing.
        relay.queries.clear();
        await container.read(channelsProvider.notifier).refresh();
        expect((await listed())?.isMember ?? false, isFalse);
        expect(listReadsByChannel(), isEmpty);
        relay.queries
          ..clear()
          ..add([...firstReads]);
        // The check is authorless, one query for the channel, and made on the
        // replica pass and again on the writer pass whose answer purges.
        final reads = listReadsByChannel();
        expect(reads.where((f) => f.containsKey('authors')), isEmpty);
        expect(reads.map((f) => f['#d']), everyElement([_channel]));
        expect(reads.map((f) => f['limit']), everyElement(1));
        expect(reads.where((f) => f['consistency'] == 'strong'), hasLength(1));
        expect(reads.where((f) => f['consistency'] != 'strong'), hasLength(1));
      },
    );
  }

  test('a large newer list on a handed channel is scanned in slices, '
      'like the roster read', () async {
    final slice = debugRosterSlice;
    final pause = debugRosterPause;
    addTearDown(() {
      debugRosterSlice = slice;
      debugRosterPause = pause;
    });
    final crowd = [
      for (var i = 0; i < 60; i++) i.toRadixString(16).padLeft(64, 'a'),
    ];
    await start(
      () => [
        list(nostr.Keys.generate(), 400, [teammates[0]]),
        list(authorityA, 200, [teammates[0]], authority: 'b' * 64),
      ],
    );
    expect((await listed())?.isMember, isTrue);

    // B's first list is large and leaves the viewer out: the whole list is
    // scanned to learn that, and the scan yields every slice.
    debugRosterSlice = 10;
    var pauses = 0;
    debugRosterPause = () async {
      pauses++;
      await Future<void>.delayed(Duration.zero);
    };
    relay.seed([list(nostr.Keys.generate(), 100, crowd, withMe: false)]);
    await container.read(channelsProvider.notifier).refresh();

    expect((await listed())?.isMember ?? false, isFalse);
    // The replica pass and the writer pass each scan the 60-tag list (plus
    // its `d` tag): six pauses apiece. No roster is left to parse after.
    expect(pauses, greaterThanOrEqualTo(12));
  });

  test('after a restart, a failed check of a replaced list leaves the channel '
      'unjoined', () async {
    // A cold start knows no memo and no membership: A's handoff still names
    // the viewer, B's newer list doesn't, and the check of B fails.
    late FakeRelay relayAtStart;
    await start(() {
      relayAtStart = relay;
      relay.failQuery(
        (filter) =>
            filter.containsKey('#d') &&
            !filter.containsKey('#p') &&
            ((filter['kinds'] as List?)?.contains(39002) ?? false),
      );
      return [
        list(nostr.Keys.generate(), 400, [teammates[0]]),
        list(authorityA, 200, [teammates[0]], authority: 'b' * 64),
        list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
      ];
    });
    expect(identical(relayAtStart, relay), isTrue);
    expect(
      (await listed())?.isMember ?? false,
      isFalse,
      reason: 'a failed check never makes a channel joined',
    );
  });

  test('a join whose own `#p` answer is a handoff to no authority downloads '
      'it once', () async {
    late NostrEvent handoff;
    await start(
      () => [
        handoff = list(authorityA, 100, [teammates[0]], authority: 'none'),
      ],
    );
    await listed();
    relay.queries.clear();
    await expectLater(
      container.read(channelActionsProvider).recheckJoin(_channel),
      throwsA(isA<ChannelJoinUnconfirmed>()),
    );
    final reads = [
      for (final filters in relay.queries)
        for (final filter in filters)
          if ((filter['kinds'] as List?)?.contains(39002) ?? false) filter,
    ];
    expect(reads.where((f) => !f.containsKey('#p')), isEmpty);
    final byViewer = reads.where((f) => f.containsKey('#p')).toList();
    expect(byViewer.length, greaterThan(1), reason: 'every attempt ran');
    expect(
      byViewer.skip(1).map((f) => f['since']),
      everyElement(handoff.createdAt + 1),
    );
  });

  test('after a restart, a replaced list a replica found is not asked about '
      'again', () async {
    await start(
      () => [
        list(nostr.Keys.generate(), 400, [teammates[0]]),
        list(owner, 200, [teammates[0]], authority: authorityA.public),
        list(
          authorityA,
          100,
          [teammates[0]],
          withMe: false,
          authority: authorityA.public,
        ),
      ],
    );
    expect((await listed())?.isMember ?? false, isFalse);
    relay.queries.clear();
    await container.read(channelsProvider.notifier).refresh();
    expect((await listed())?.isMember ?? false, isFalse);
    expect(listReadsByChannel(), isEmpty);
  });

  test('a handoff to no authority replaces the list for good: the next '
      'refresh asks nothing', () async {
    final authorityB = nostr.Keys.generate();
    await start(
      () => [
        list(authorityA, 200, [teammates[0]], authority: authorityB.public),
      ],
    );
    expect((await listed())?.isMember, isTrue);
    // B hands the channel back to no authority without the viewer; the
    // relay's own list is kept from them.
    relay.seed([
      list(authorityB, 100, [teammates[0]], withMe: false, authority: 'none'),
    ]);
    await container.read(channelsProvider.notifier).refresh();
    expect((await listed())?.isMember ?? false, isFalse);

    relay.queries.clear();
    await container.read(channelsProvider.notifier).refresh();
    expect((await listed())?.isMember ?? false, isFalse);
    expect(listReadsByChannel(), isEmpty, reason: "A isn't checked again");
  });

  test('an unconfirmed channel keeps the roster and row it had', () async {
    await start(
      () => [
        list(authorityA, 300, [teammates[0]], authority: 'b' * 64),
      ],
    );
    final notifier = container.read(channelsProvider.notifier);
    final before = await listed();
    expect(before?.isMember, isTrue);
    final roster = [
      for (final member in notifier.cachedMembersForChannel(_channel))
        member.pubkey,
    ];

    // A's newer handoff names other members; B's list since leaves the
    // viewer out; the check of B fails; and this read brings no metadata.
    relay
      ..stored.removeWhere((event) => event.kind == 39000)
      ..seed([
        list(authorityA, 200, [
          teammates[1],
          teammates[2],
        ], authority: 'b' * 64),
        list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
      ])
      ..failQuery(
        (filter) =>
            filter.containsKey('#d') &&
            !filter.containsKey('#p') &&
            ((filter['kinds'] as List?)?.contains(39002) ?? false),
      );
    await notifier.refresh();

    final after = await listed();
    expect(after?.isMember, isTrue, reason: 'the row stays');
    expect(after?.memberCount, before?.memberCount);
    expect([
      for (final member in notifier.cachedMembersForChannel(_channel))
        member.pubkey,
    ], roster);
  });

  test('after a restart, an unconfirmed channel keeps its saved row and count '
      'and installs no roster', () async {
    await start(
      () => [
        list(authorityA, 300, [teammates[0]], authority: 'b' * 64),
      ],
    );
    final before = await listed();
    expect(before?.isMember, isTrue);
    await pumpEventQueue();

    // Restart: a new process (relay session and container) restores the
    // saved list, rows but no rosters, with the same identity.
    container.dispose();
    final next = FakeRelay(keys: relay.keys, membershipAuthority: true)
      ..seed(relay.stored)
      ..seed([
        list(authorityA, 200, [
          teammates[1],
          teammates[2],
        ], authority: 'b' * 64),
        list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
      ])
      ..failQuery(
        (filter) =>
            filter.containsKey('#d') &&
            !filter.containsKey('#p') &&
            ((filter['kinds'] as List?)?.contains(39002) ?? false),
      );
    final restarted = ProviderContainer(
      overrides: [
        ...next.overrides,
        savedPrefsProvider.overrideWithValue(
          await SharedPreferences.getInstance(),
        ),
        savedMessageScopeProvider.overrideWithValue(_scope),
        savedMessageStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(restarted.dispose);
    restarted.listen(channelsProvider, (_, _) {});
    await restarted.read(channelsProvider.future);
    await restarted.read(channelsProvider.notifier).refresh();
    await pumpEventQueue();
    final after = (await restarted.read(
      channelsProvider.future,
    )).where((c) => c.id == _channel).firstOrNull;
    expect(
      next.queries
          .expand((f) => f)
          .where((f) => f.containsKey('#d') && !f.containsKey('#p')),
      isNotEmpty,
      reason: 'the check ran and failed',
    );
    expect(after?.isMember, isTrue);
    expect(after?.memberCount, before?.memberCount);
    expect(
      restarted
          .read(channelsProvider.notifier)
          .cachedMembersForChannel(_channel),
      isEmpty,
      reason: "the old list's roster isn't installed",
    );
  });

  test('after a restart, a replaced list is still not asked about on replica '
      'reads, and a writer check asks again', () async {
    await start(
      () => [
        list(nostr.Keys.generate(), 400, [teammates[0]]),
        list(owner, 200, [teammates[0]], authority: authorityA.public),
        list(
          authorityA,
          100,
          [teammates[0]],
          withMe: false,
          authority: authorityA.public,
        ),
      ],
    );
    expect((await listed())?.isMember ?? false, isFalse);
    expect(listReadsByChannel(), isNotEmpty, reason: 'found replaced once');
    await pumpEventQueue();

    container.dispose();
    final next = FakeRelay(keys: relay.keys, membershipAuthority: true)
      ..seed(relay.stored);
    final restarted = ProviderContainer(
      overrides: [
        ...next.overrides,
        savedPrefsProvider.overrideWithValue(
          await SharedPreferences.getInstance(),
        ),
        savedMessageScopeProvider.overrideWithValue(_scope),
        savedMessageStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(restarted.dispose);
    restarted.listen(channelsProvider, (_, _) {});
    await restarted.read(channelsProvider.future);
    await restarted.read(channelsProvider.notifier).refresh();
    await pumpEventQueue();
    List<Map<String, dynamic>> newestReads() => [
      for (final filters in next.queries)
        for (final filter in filters)
          if (((filter['kinds'] as List?)?.contains(39002) ?? false) &&
              filter.containsKey('#d'))
            filter,
    ];
    expect(newestReads(), isEmpty, reason: 'remembered across the restart');

    try {
      await restarted.read(channelActionsProvider).recheckJoin(_channel);
    } on ChannelJoinUnconfirmed {
      // Removed, as the list says.
    }
    expect(
      newestReads().where((f) => f['consistency'] == 'strong'),
      isNotEmpty,
      reason: 'a writer check never relies on the memory',
    );
  });

  test('a writer pass that answers a channel the replica pass left unchecked '
      'leaves nothing to retry', () async {
    const other = '22222222-2222-4222-8222-222222222222';
    await start(
      () => [
        list(authorityA, 300, [teammates[0]], authority: 'b' * 64),
        relay.sign(
          kind: 39000,
          author: nostr.Keys.generate(),
          tags: [
            ['d', other],
            ['name', 'other'],
            ['t', 'stream'],
            ['public'],
          ],
        ),
        relay.sign(
          kind: 39002,
          author: nostr.Keys.generate(),
          tags: [
            ['d', other],
            ['p', relay.pubkey, '', 'member'],
          ],
        ),
      ],
    );
    final notifier = container.read(channelsProvider.notifier);
    final before = await container.read(channelsProvider.future);
    expect(before.where((c) => c.isMember).map((c) => c.id).toSet(), {
      _channel,
      other,
    });

    // The viewer leaves `other` elsewhere, so the replica pass misses a known
    // membership and the writer pass runs. The replica's check of the
    // managed channel times out; the writer's answers it.
    relay
      ..stored.removeWhere(
        (event) => event.kind == 39002 && event.getTagValue('d') == other,
      )
      ..failQuery(
        (filter) =>
            filter['consistency'] != 'strong' &&
            filter.containsKey('#d') &&
            !filter.containsKey('#p') &&
            ((filter['kinds'] as List?)?.contains(39002) ?? false),
      );
    relay.queries.clear();
    await notifier.refresh();

    expect(
      listReadsByChannel().where((f) => f['consistency'] == 'strong'),
      isNotEmpty,
      reason: 'the writer pass checked it',
    );
    expect((await listed())?.isMember, isTrue);
    expect(notifier.membershipOf(_channel), Membership.joined);
  });

  test('a confirmed join stays recorded while its check is unchecked, so the '
      'next answer that leaves it out is confirmed by the writer', () async {
    bool newestRead(Map<String, dynamic> filter) =>
        filter['consistency'] != 'strong' &&
        filter.containsKey('#d') &&
        !filter.containsKey('#p') &&
        ((filter['kinds'] as List?)?.contains(39002) ?? false);
    await start(() => []);
    final notifier = container.read(channelsProvider.notifier);
    expect((await listed())?.isMember ?? false, isFalse);

    // The join lands as a handoff list, the channel's row can't be read yet,
    // and checking the handoff times out: the join is all that records it.
    relay
      ..stored.removeWhere((event) => event.kind == 39000)
      ..seed([
        list(authorityA, 300, [teammates[0]], authority: 'b' * 64),
      ])
      ..failQuery(newestRead);
    expect(await notifier.installConfirmedJoin(_channel), isFalse);
    expect(notifier.membershipOf(_channel), Membership.unconfirmed);

    // B's first list leaves the viewer out. The replica answers removed, and
    // because the join is still recorded, the writer read confirms it.
    relay
      ..seed([
        list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
      ])
      ..queries.clear();
    await notifier.refresh();
    expect(
      relay.queries.expand((f) => f).where((f) => f['consistency'] == 'strong'),
      isNotEmpty,
      reason: 'the recorded join sent the read to the writer',
    );
    expect(notifier.membershipOf(_channel), Membership.removed);
  });

  test('a held-back list is not read for Huddle owners', () async {
    await start(() => []);
    final notifier = container.read(channelsProvider.notifier);
    expect((await listed())?.isMember ?? false, isFalse);

    // The viewer's join lands as a handoff list that names them owner, and
    // its check times out. A Huddle start the viewer signed names this
    // channel as its backing channel. Only an answered list may say who owns
    // it, so the channel isn't taken for a Huddle's backing room.
    relay
      ..seed([
        list(authorityA, 300, [teammates[0]], authority: 'b' * 64),
        relay.sign(
          kind: EventKind.huddleStarted,
          author: relay.keys,
          content: '{"ephemeral_channel_id":"$_channel"}',
          tags: [
            ['h', _channel],
          ],
        ),
      ])
      ..failQuery(
        (filter) =>
            filter.containsKey('#d') &&
            !filter.containsKey('#p') &&
            ((filter['kinds'] as List?)?.contains(39002) ?? false),
      );

    expect(await notifier.installConfirmedJoin(_channel), isTrue);
    expect(notifier.membershipOf(_channel), Membership.unconfirmed);
    expect(
      (await listed())?.isMember,
      isTrue,
      reason: 'not hidden as a Huddle',
    );
  });

  test('a writer check that fails after a replica found the list replaced '
      'keeps the channel and its saved messages', () async {
    await start(
      () => [
        list(nostr.Keys.generate(), 400, [teammates[0]]),
        list(authorityA, 200, [teammates[0]], authority: 'b' * 64),
      ],
    );
    expect((await listed())?.isMember, isTrue);
    final ticket = store.capture(_scope, _page);

    // A newer list leaves the viewer out; the replica sees it, but the
    // writer's check of the channel's newest list fails.
    relay
      ..seed([
        list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
      ])
      ..failQuery(
        (filter) =>
            filter['consistency'] == 'strong' &&
            filter.containsKey('#d') &&
            !filter.containsKey('#p') &&
            ((filter['kinds'] as List?)?.contains(39002) ?? false),
      );
    await container.read(channelsProvider.notifier).refresh();

    expect(store.isCurrent(ticket), isTrue, reason: 'nothing purged');
    expect((await listed())?.isMember, isTrue);
  });

  test(
    'a handoff list that no newer list replaces keeps the channel',
    () async {
      await start(
        () => [
          list(authorityA, 200, [teammates[0]], authority: 'b' * 64),
          list(nostr.Keys.generate(), 300, [teammates[1]], withMe: false),
        ],
      );
      final ticket = store.capture(_scope, _page);
      expect((await listed())?.isMember, isTrue);
      expect(store.isCurrent(ticket), isTrue);
      expect(listReadsByChannel(), isNotEmpty);
    },
  );

  test(
    'a handoff to no authority, then an owner removes the viewer: the channel '
    'and everything kept for it go',
    () async {
      // A hands the channel back to the relay, which signs its own list in
      // the same step. The viewer sees both.
      late final NostrEvent ownList;
      await start(
        () => [
          list(authorityA, 100, [teammates[0]], authority: 'none'),
          ownList = list(nostr.Keys.generate(), 99, [teammates[0]]),
        ],
      );
      final notifier = container.read(channelsProvider.notifier);
      expect((await listed())?.isMember, isTrue);
      expect(
        notifier.cachedMembersForChannel(_channel).map((m) => m.pubkey),
        contains(relay.pubkey),
      );
      final ticket = store.capture(_scope, _page);

      // An owner's kind:9001 removes the viewer. The relay's next list leaves
      // them out and, like the channel's kind:39000, is no longer served to
      // them. All they can still read is A's handoff list, which names them.
      relay.stored.removeWhere(
        (event) => event.id == ownList.id || event.kind == 39000,
      );
      await notifier.refresh();

      expect((await listed())?.isMember ?? false, isFalse);
      expect(store.isCurrent(ticket), isFalse, reason: 'saved copy purged');
      expect(notifier.cachedMembersForChannel(_channel), isEmpty);
      expect(await headCount(), isA<StateError>());
    },
  );

  test('a join whose newest list is a handoff to no authority stays '
      'unconfirmed for the whole window', () async {
    final authorityB = nostr.Keys.generate();
    late NostrEvent handoff;
    await start(
      () => [
        // A handed the channel to B, naming the viewer; B then handed it to
        // no authority, and the relay's own list is kept from the viewer.
        list(authorityA, 200, [teammates[0]], authority: authorityB.public),
        handoff = list(
          authorityB,
          100,
          [teammates[0]],
          withMe: false,
          authority: 'none',
        ),
      ],
    );
    await listed();
    relay.queries.clear();
    await expectLater(
      container.read(channelActionsProvider).recheckJoin(_channel),
      throwsA(isA<ChannelJoinUnconfirmed>()),
    );
    final byViewer = [
      for (final filters in relay.queries)
        for (final filter in filters)
          if (((filter['kinds'] as List?)?.contains(39002) ?? false) &&
              filter.containsKey('#p'))
            filter,
    ];
    expect(byViewer.length, greaterThan(1), reason: 'every attempt ran');
    // The relay's own list after a handoff to `none` is dated at least a
    // second later, so the reads start past the handoff itself.
    expect(
      byViewer.skip(1).map((f) => f['since']),
      everyElement(handoff.createdAt + 1),
    );
  });

  test(
    "an authority's own list, naming itself, needs no second look",
    () async {
      await start(
        () => [
          list(authorityA, 200, [teammates[0]], authority: authorityA.public),
        ],
      );
      expect((await listed())?.isMember, isTrue);
      await container.read(channelsProvider.notifier).refresh();
      expect(listReadsByChannel(), isEmpty);
    },
  );

  test('channels with no membership authority make no check for a newer '
      'list', () async {
    await start(
      () => [
        list(nostr.Keys.generate(), 100, [teammates[0]]),
      ],
    );
    expect((await listed())?.isMember, isTrue);
    await container.read(channelsProvider.notifier).refresh();
    expect(listReadsByChannel(), isEmpty);
  });

  test('a tagged list starts the check even when NIP-11 says nothing of '
      'NIP-MA', () async {
    // The relay's NIP-11 document doesn't list the extension (as when it
    // can't be read): the tag on the list is what asks for a newer one.
    await start(
      () => [
        list(authorityA, 200, [teammates[0]], authority: 'b' * 64),
      ],
      authoritySupported: false,
    );
    expect((await listed())?.isMember, isTrue);
    final ticket = store.capture(_scope, _page);
    relay.seed([
      list(nostr.Keys.generate(), 100, [teammates[0]], withMe: false),
    ]);
    await container.read(channelsProvider.notifier).refresh();
    expect((await listed())?.isMember ?? false, isFalse);
    expect(store.isCurrent(ticket), isFalse, reason: 'saved copy purged');
    expect(listReadsByChannel(), isNotEmpty);
  });

  test('a newest list past its valid_until still counts: mobile applies no '
      'expiry', () async {
    await start(
      () => [
        list(nostr.Keys.generate(), 300, [teammates[0]]),
        list(authorityA, 100, [
          teammates[0],
          teammates[1],
        ], validUntil: now - 10),
      ],
    );
    expect((await listed())?.isMember, isTrue);
    expect(await sheet(), [relay.pubkey, teammates[0], teammates[1]]);
    expect(await headCount(), 3);
  });

  test('a created channel is found, and a join confirmed, by the newest list '
      'only', () async {
    await start(
      () => [
        // An owner's upgrade list that has the viewer, then the authority's
        // newest, which hasn't.
        list(owner, 300, [teammates[0]], authority: authorityA.public),
        list(
          authorityA,
          100,
          [teammates[0]],
          withMe: false,
          authority: authorityA.public,
        ),
      ],
    );
    await listed();
    final actions = container.read(channelActionsProvider);
    expect(await actions.findJoinedChannel(_channel), isNull);
    relay.queries.clear();
    await expectLater(
      actions.recheckJoin(_channel),
      throwsA(isA<ChannelJoinUnconfirmed>()),
    );
    // Every attempt reads the list that names the viewer; the channel's
    // newest is read once, since the same upgrade list keeps coming back.
    final joinReads = [
      for (final filters in relay.queries)
        for (final filter in filters)
          if ((filter['kinds'] as List?)?.contains(39002) ?? false) filter,
    ];
    final byViewer = joinReads.where((f) => f.containsKey('#p')).toList();
    expect(byViewer.length, greaterThan(1));
    expect(joinReads.where((f) => !f.containsKey('#p')), hasLength(1));
    // After the first, each `#p` read starts at the newest list's time
    // (inclusive), so the replaced upgrade list isn't downloaded again.
    expect(byViewer.first.containsKey('since'), isFalse);
    expect(byViewer.skip(1).map((f) => f['since']), everyElement(now - 100));

    // The authority adds the viewer in a newer list.
    relay.seed([
      list(authorityA, 0, [teammates[0]], authority: authorityA.public),
    ]);
    final found = await actions.findJoinedChannel(_channel);
    expect(found?.memberCount, 2);
  });
}
