import 'dart:async';
import 'dart:convert';

import 'package:buzz/features/channels/message_mention_pubkeys.dart';
import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:buzz/shared/profile/profile_event_parser.dart';
import 'package:buzz/shared/profile/profile_snapshot.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/profile/verified_profile_owner.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

const _relay = 'https://relay.test';
final _nsec = nostr.Nip19.encode(
  prefix: nostr.Nip19Prefix.nsec,
  data: '1' * 64,
);
final _otherNsec = nostr.Nip19.encode(
  prefix: nostr.Nip19Prefix.nsec,
  data: '2' * 64,
);
const _alice = 'a11ce';

// Only full-length keys have verified names to track.
final _carol = 'c' * 64;
final _dave = 'd' * 64;
const _agentSecret =
    '0000000000000000000000000000000000000000000000000000000000000003';
const _ownerSecret =
    '0000000000000000000000000000000000000000000000000000000000000004';

/// Waits for the cache to reach [done]: parsing runs on an isolate, so a
/// revalidation finishes after `preload` returns for a restored key.
Future<void> _settled(
  ProviderContainer scope,
  bool Function(Map<String, UserProfile> profiles) done,
) async {
  final settled = Completer<void>();
  final sub = scope.listen(userCacheProvider, (_, next) {
    if (done(next) && !settled.isCompleted) settled.complete();
  }, fireImmediately: true);
  await settled.future.timeout(const Duration(seconds: 10));
  sub.close();
}

void main() {
  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  ProviderContainer cacheScope(_ProfileSession session) {
    final container = ProviderContainer(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        relayConfigProvider.overrideWith(_Config.new),
        relaySessionProvider.overrideWith(() => session),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('profiles persist across launches and revalidate once', () async {
    // First launch: nothing on disk, so the name loads from the relay.
    final first = _ProfileSession([
      Future.value([_profile('v1', 1, 'Alice', zone: 'Europe/Paris')]),
    ]);
    final launch1 = cacheScope(first);
    final cache1 = launch1.read(userCacheProvider.notifier);
    expect(cache1.get(_alice), isNull);
    await cache1.preload(const [_alice]);
    expect(cache1.state[_alice]?.displayName, 'Alice');
    // Leaving the scope flushes the pending snapshot write.
    launch1.dispose();
    await pumpEventQueue();

    final unchanged = cacheScope(
      _ProfileSession([
        Future.value([_profile('v1', 1, 'Alice', zone: 'Europe/Paris')]),
      ]),
    );
    final restored = unchanged.read(userCacheProvider);
    await unchanged.read(userCacheProvider.notifier).resolve(const [_alice]);
    expect(unchanged.read(userCacheProvider), same(restored));
    unchanged.dispose();

    // Second launch, relay unreachable: the stored name renders immediately
    // and the failed revalidation leaves it in place for another attempt.
    final offline = _ProfileSession([], fail: true);
    final launch2 = cacheScope(offline);
    final cache2 = launch2.read(userCacheProvider.notifier);
    expect(cache2.get(_alice)?.displayName, 'Alice');
    expect(cache2.get(_alice)?.timeZone, 'Europe/Paris');
    expect(await cache2.preload(const [_alice]), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(offline.requests, 1);
    expect(cache2.state[_alice]?.displayName, 'Alice');
    cache2.get(_alice);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(offline.requests, 2, reason: 'a failed revalidation retries');
    launch2.dispose();

    // Third launch, relay reachable: one revalidation picks up the rename,
    // and later lookups are served from memory.
    final held = Completer<List<NostrEvent>>();
    final online = _ProfileSession([
      held.future,
      Future.value([_profile('v2', 2, 'Alice Renamed')]),
    ]);
    final launch3 = cacheScope(online);
    final cache3 = launch3.read(userCacheProvider.notifier);
    expect(cache3.get(_alice)?.displayName, 'Alice');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(online.requests, 1);
    // A gate resolving while that revalidation is on the wire must not trust
    // the restored profile; it confirms with the relay itself.
    final resolved = await cache3.resolve(const [_alice]);
    expect(resolved[_alice]?.displayName, 'Alice Renamed');
    expect(resolved[_alice]?.timeZone, isNull);
    expect(online.requests, 2);
    held.complete(const []);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(cache3.state[_alice]?.displayName, 'Alice Renamed');
    cache3.get(_alice);
    await cache3.preload(const [_alice]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(online.requests, 2);
    launch3.dispose();
    await pumpEventQueue();

    // Signing out of the community deletes the snapshot.
    final storage = ProfileSnapshotStorage(prefs);
    final pubkey = pubkeyFromNsec(_nsec)!;
    expect(
      storage.read(pubkey, _relay).single.profile.displayName,
      'Alice Renamed',
    );
    await storage.remove(pubkey, _relay);
    final launch4 = cacheScope(_ProfileSession([]));
    expect(launch4.read(userCacheProvider), isEmpty);
  });

  test('signed owner evidence persists, backfills and is replaced', () async {
    final agent = derivePublicKeyHex(_agentSecret);
    final owner = derivePublicKeyHex(_ownerSecret);
    final attested = _signedProfile(name: 'Helper', createdAt: 10);
    final storage = ProfileSnapshotStorage(prefs);
    final me = pubkeyFromNsec(_nsec)!;
    final key = ProfileSnapshotStorage.key(me, _relay);
    String? verifiedOwner(ProviderContainer scope) =>
        scope.read(verifiedProfileOwnerProvider(agent));

    // A snapshot from before evidence was kept: the name and the agent badge
    // still render, but the owner is unverified, so it grants no permission.
    await prefs.setString(
      key,
      jsonEncode({
        'v': 1,
        'profiles': [
          {
            'pubkey': agent,
            'event_id': attested.id,
            'created_at': attested.createdAt,
            'display_name': 'Helper',
            'owner': owner,
          },
        ],
      }),
    );
    final upgrade = _ProfileSession([
      Future.value([attested]),
    ]);
    final launch1 = cacheScope(upgrade);
    final cache1 = launch1.read(userCacheProvider.notifier);
    expect(cache1.get(agent)?.displayName, 'Helper');
    expect(cache1.state[agent]?.ownerPubkey, owner);
    expect(verifiedOwner(launch1), isNull);
    // Revalidation returns the same event, which fills in its evidence.
    // Wait for that rather than for a time: parsing runs on an isolate.
    final backfilled = Completer<void>();
    launch1.listen(verifiedProfileOwnerProvider(agent), (_, next) {
      if (next == owner && !backfilled.isCompleted) backfilled.complete();
    });
    await backfilled.future.timeout(const Duration(seconds: 10));
    expect(upgrade.requests, 1);
    expect(verifiedOwner(launch1), owner);
    launch1.dispose();
    await pumpEventQueue();

    // The evidence is saved with the profile, so an offline launch verifies
    // the owner before the relay answers.
    final stored = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
    final entry = (stored['profiles'] as List).single as Map<String, dynamic>;
    expect((entry['signed'] as Map)['id'], attested.id);
    final offline = _ProfileSession([], fail: true);
    final launch2 = cacheScope(offline);
    expect(verifiedOwner(launch2), owner);
    expect(offline.requests, 0);

    // A newer profile without the attestation clears the owner at once.
    final cache2 = launch2.read(userCacheProvider.notifier);
    final removed = NostrEvent.fromJson(
      signNostrEvent(
        kind: 0,
        content: jsonEncode({'name': 'Helper'}),
        secretKey: _agentSecret,
        createdAt: 20,
      ).toMap(),
    );
    cache2.cacheProfileEvent(removed);
    expect(verifiedOwner(launch2), isNull);
    expect(cache2.state[agent]?.ownerEvidence, isNull);
    launch2.dispose();
    await pumpEventQueue();
    expect(
      ((jsonDecode(prefs.getString(key)!) as Map)['profiles'] as List).single,
      isNot(contains('signed')),
    );

    // Stored evidence is checked, not trusted: a tampered copy keeps the
    // name but verifies no owner, and another event's copy is dropped.
    Map<String, Object?> withEvidence(NostrEvent signed) => {
      'pubkey': agent,
      'event_id': attested.id,
      'created_at': attested.createdAt,
      'display_name': 'Helper',
      'owner': owner,
      'signed': signed.toJson(),
    };
    final tampered = NostrEvent.fromJson({
      ...attested.toJson(),
      'content': jsonEncode({'name': 'Impostor'}),
    });
    final other = _signedProfile(name: 'Helper', createdAt: 11);
    for (final signed in [tampered, other]) {
      await prefs.setString(
        key,
        jsonEncode({
          'v': 1,
          'profiles': [withEvidence(signed)],
        }),
      );
      final restored = storage.read(me, _relay).single.profile;
      expect(restored.displayName, 'Helper');
      expect(
        restored.ownerEvidence == null
            ? null
            : verifiedEvidenceOwner(restored.ownerEvidence!, agent),
        isNull,
      );
    }
    expect(storage.read(me, _relay).single.profile.ownerEvidence, isNull);

    // So is an entry stored as its signed event alone: a copy with altered
    // content or a bad signature restores no owner.
    final badSignature = NostrEvent.fromJson({
      ...attested.toJson(),
      'sig': '0' * 128,
    });
    for (final signed in [tampered, badSignature]) {
      await prefs.setString(
        key,
        jsonEncode({
          'v': 1,
          'profiles': [
            {'owner': owner, 'signed': signed.toJson()},
          ],
        }),
      );
      final restore = cacheScope(_ProfileSession([], fail: true));
      expect(restore.read(userCacheProvider)[agent]?.ownerPubkey, owner);
      expect(verifiedOwner(restore), isNull);
      restore.dispose();
      await pumpEventQueue();
    }

    // An attested profile is stored once, as its signed event, so one
    // whose fields and event together would pass the bound keeps both.
    final large = _signedProfile(name: 'Helper', createdAt: 12, pad: 9000);
    final parsed = parseProfileEvent(large);
    expect(parsed.profile.ownerEvidence, isNotNull);
    await storage.write(storage.capture(me, _relay), [parsed]);
    final kept = storage.read(me, _relay).single;
    expect(kept.eventId, large.id);
    expect(kept.createdAt, large.createdAt);
    expect(kept.profile.displayName, 'Helper');
    expect(kept.profile.about, hasLength(9000));
    expect(kept.profile.ownerPubkey, owner);
    expect(verifiedEvidenceOwner(kept.profile.ownerEvidence!, agent), owner);

    // A signed event past the bound is left out; the name is kept and the
    // owner is verified again after the next fetch.
    final oversized = _signedProfile(
      name: 'Helper',
      createdAt: 13,
      banner: maxProfileSnapshotEntryBytes,
    );
    await storage.write(storage.capture(me, _relay), [
      parseProfileEvent(oversized),
    ]);
    final named = storage.read(me, _relay).single;
    expect(named.eventId, oversized.id);
    expect(named.profile.displayName, 'Helper');
    expect(named.profile.ownerPubkey, owner);
    expect(named.profile.ownerEvidence, isNull);
  });

  test(
    'a restored name whose newer record is malformed is checked again',
    () async {
      final first = _ProfileSession([
        Future.value([_profile('v1', 1, 'Alice')]),
      ]);
      final launch1 = cacheScope(first);
      await launch1.read(userCacheProvider.notifier).preload(const [_alice]);
      launch1.dispose();
      await pumpEventQueue();

      NostrEvent malformed(String id) => NostrEvent(
        id: id,
        pubkey: _alice,
        createdAt: 2,
        kind: 0,
        tags: const [],
        content: '{"name":7}',
        sig: 'sig',
      );
      final peer = NostrEvent(
        id: 'peer',
        pubkey: 'b0b',
        createdAt: 1,
        kind: 0,
        tags: const [],
        content: jsonEncode({'name': 'Bob'}),
        sig: 'sig',
      );

      // An admitted set: the peer is stored, and the restored name is still
      // due a check.
      final launch2 = cacheScope(_ProfileSession([]));
      final admitted = launch2.read(userCacheProvider.notifier);
      expect(admitted.needsLinkedLookup(_alice), isTrue);
      expect(await admitted.admit([malformed('m1'), peer]), isTrue);
      expect(admitted.state['b0b']?.displayName, 'Bob');
      expect(admitted.state[_alice]?.displayName, 'Alice');
      expect(admitted.needsLinkedLookup(_alice), isTrue);
      launch2.dispose();

      // A background lookup's reply: the same. The peer's newer name shows
      // the reply was merged, which the restored Bob alone can't.
      final renamed = NostrEvent(
        id: 'peer2',
        pubkey: 'b0b',
        createdAt: 2,
        kind: 0,
        tags: const [],
        content: jsonEncode({'name': 'Bobby'}),
        sig: 'sig',
      );
      final session = _ProfileSession([
        Future.value([malformed('m2'), renamed]),
      ]);
      final launch3 = cacheScope(session);
      final looked = launch3.read(userCacheProvider.notifier);
      expect(looked.state['b0b']?.displayName, 'Bob');
      looked.requestInBackground(const [_alice, 'b0b']);
      for (var i = 0; i < 200; i++) {
        if (looked.state['b0b']?.displayName == 'Bobby') break;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await pumpEventQueue();
      expect(session.requests, 1);
      expect(looked.state['b0b']?.displayName, 'Bobby');
      // The batch is settled: the peer is answered and no longer pending.
      expect(looked.needsLinkedLookup('b0b'), isFalse);
      expect(looked.state[_alice]?.displayName, 'Alice');
      expect(looked.needsLinkedLookup(_alice), isTrue);
    },
  );

  test('a name only a background read stored, and nobody saw, is not saved '
      'for the next launch', () async {
    final unseen = 'c' * 64;
    final seen = 'd' * 64;
    NostrEvent named(String pubkey, String name) => NostrEvent(
      id: 'p-$pubkey',
      pubkey: pubkey,
      createdAt: 1,
      kind: 0,
      tags: const [],
      content: jsonEncode({'name': name}),
      sig: 'sig',
    );
    final first = _ProfileSession([
      Future.value([_profile('v1', 1, 'Alice')]),
    ]);
    final launch1 = cacheScope(first);
    final cache1 = launch1.read(userCacheProvider.notifier);
    await cache1.preload(const [_alice]);
    expect(
      await cache1.admit([named(unseen, 'Unseen'), named(seen, 'Seen')]),
      isTrue,
    );
    expect(cache1.needsSeenTracking(unseen), isTrue);
    cache1.trackSeen([seen]);
    launch1.dispose();
    await pumpEventQueue();

    // The next launch looks the unseen key up, and tracks its verified
    // name, on first view, as main does.
    final launch2 = cacheScope(_ProfileSession([]));
    final cache2 = launch2.read(userCacheProvider);
    expect(cache2[_alice]?.displayName, 'Alice');
    expect(cache2[seen]?.displayName, 'Seen');
    expect(cache2.containsKey(unseen), isFalse);
  });

  test('a restored name only a background read confirmed is saved with its '
      'latest profile', () async {
    final storage = ProfileSnapshotStorage(prefs);
    final me = pubkeyFromNsec(_nsec)!;
    await storage.write(storage.capture(me, _relay), [
      _parsed(_carol, 1, 'Carol'),
    ]);
    final launch = cacheScope(
      _ProfileSession([
        Future.value([
          _profile('v2', 2, 'Carol Renamed', pubkey: _carol),
          _profile('d1', 1, 'Dave', pubkey: _dave),
        ]),
      ]),
    );
    final cache = launch.read(userCacheProvider.notifier);
    cache.requestInBackground([_carol, _dave]);
    await _settled(
      launch,
      (profiles) => profiles[_carol]?.displayName == 'Carol Renamed',
    );
    await pumpEventQueue();
    expect(cache.needsSeenTracking(_carol), isTrue);
    launch.dispose();
    await pumpEventQueue();

    // Dave, whom nobody saw, is still left out.
    final saved = storage.read(me, _relay).single.profile;
    expect(saved.pubkey, _carol);
    expect(saved.displayName, 'Carol Renamed');
  });

  for (final (scope, relay, nsec) in [
    ('account', _relay, _otherNsec),
    ('community', 'https://other.test', _nsec),
  ]) {
    test('a name restored for one $scope is not saved for the next one, where '
        'only a background read stored it', () async {
      final storage = ProfileSnapshotStorage(prefs);
      final me = pubkeyFromNsec(_nsec)!;
      await storage.write(storage.capture(me, _relay), [
        _parsed(_carol, 1, 'Carol'),
      ]);
      final launch = cacheScope(
        _ProfileSession([
          Future.value([
            _profile('v2', 2, 'Carol Elsewhere', pubkey: _carol),
            _profile('d1', 1, 'Dave', pubkey: _dave),
          ]),
        ]),
      );
      expect(launch.read(userCacheProvider)[_carol]?.displayName, 'Carol');

      launch
          .read(relayConfigProvider.notifier)
          .update(baseUrl: relay, nsec: nsec);
      expect(launch.read(userCacheProvider), isEmpty);
      final cache = launch.read(userCacheProvider.notifier);
      cache.requestInBackground([_carol, _dave]);
      await _settled(launch, (profiles) => profiles.length == 2);
      await pumpEventQueue();
      expect(cache.needsSeenTracking(_carol), isTrue);
      cache.trackSeen([_dave]);
      launch.dispose();
      await pumpEventQueue();

      expect(
        storage
            .read(pubkeyFromNsec(nsec)!, relay)
            .map((saved) => saved.profile.pubkey),
        [_dave],
      );
      expect(storage.read(me, _relay).single.profile.displayName, 'Carol');
    });
  }

  test('a preload leaves a restored name to its background check on the wire, '
      'which is sent again if it fails', () async {
    final storage = ProfileSnapshotStorage(prefs);
    await storage.write(storage.capture(pubkeyFromNsec(_nsec)!, _relay), [
      _parsed(_carol, 1, 'Carol'),
    ]);
    final check = Completer<List<NostrEvent>>();
    final session = _ProfileSession([
      check.future,
      Future.value(const []),
      Future.value([_profile('v2', 2, 'Carol Renamed', pubkey: _carol)]),
    ]);
    final launch = cacheScope(session);
    final cache = launch.read(userCacheProvider.notifier);
    cache.requestInBackground([_carol]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(session.asked, [
      [_carol],
    ]);

    // A name with no profile yet is asked for at once.
    await cache.preload([_carol, _dave]);
    expect(session.asked.skip(1), [
      [_dave],
    ]);

    check.completeError(StateError('offline'));
    await _settled(
      launch,
      (profiles) => profiles[_carol]?.displayName == 'Carol Renamed',
    );
    expect(session.asked.skip(2), [
      [_carol],
    ]);
  });

  test('a missing name on the wire in the background, and a restored one still '
      'waiting there, are asked for at once when someone needs them', () async {
    final storage = ProfileSnapshotStorage(prefs);
    await storage.write(storage.capture(pubkeyFromNsec(_nsec)!, _relay), [
      _parsed(_carol, 1, 'Carol'),
    ]);
    final held = Completer<List<NostrEvent>>();
    final session = _ProfileSession([held.future]);
    final cache = cacheScope(session).read(userCacheProvider.notifier);
    cache.requestInBackground([_dave]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    cache.requestInBackground([_carol]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(session.asked, [
      [_dave],
    ]);

    cache.requestLinked([_dave]);
    await cache.preload([_carol]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(session.asked.skip(1), [
      unorderedEquals([_carol, _dave]),
    ]);
    held.complete(const []);
  });

  test('a background name seen after a snapshot write is saved by the next '
      'one', () async {
    final key = 'c' * 64;
    final storage = ProfileSnapshotStorage(prefs);
    final me = pubkeyFromNsec(_nsec)!;
    final launch1 = cacheScope(
      _ProfileSession([
        Future.value([_profile('v1', 1, 'Alice')]),
      ]),
    );
    final cache1 = launch1.read(userCacheProvider.notifier);
    await cache1.preload(const [_alice]);
    expect(
      await cache1.admit([
        NostrEvent(
          id: 'p-c',
          pubkey: key,
          createdAt: 1,
          kind: 0,
          tags: const [],
          content: jsonEncode({'name': 'Later'}),
          sig: 'sig',
        ),
      ]),
      isTrue,
    );
    // The pending write runs while nobody has seen the name, so it is left
    // out.
    for (var i = 0; i < 100 && storage.read(me, _relay).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(storage.read(me, _relay).map((p) => p.profile.pubkey), [_alice]);

    // Seeing it schedules another write, which leaving the scope flushes.
    cache1.trackSeen([key]);
    launch1.dispose();
    await pumpEventQueue();
    expect(
      storage.read(me, _relay).map((p) => p.profile.pubkey),
      unorderedEquals([_alice, key]),
    );
  });

  test('a kind:0 that declares is_agent without an owner keeps the flag '
      'through parsing and the snapshot', () async {
    final storage = ProfileSnapshotStorage(prefs);
    final me = pubkeyFromNsec(_nsec)!;
    for (final field in ['is_agent', 'isAgent']) {
      final declared = parseProfileEvent(
        NostrEvent.fromJson(
          signNostrEvent(
            kind: 0,
            content: jsonEncode({'name': 'Helper', field: true}),
            secretKey: _agentSecret,
            createdAt: 20,
            tags: const [],
          ).toMap(),
        ),
      );
      expect(declared.profile.ownerPubkey, isNull);
      expect(declared.profile.declaresAgent, isTrue);
      expect(declared.profile.wakesInDm, isTrue);
      // The agent badge and owner checks still follow NIP-OA only.
      expect(declared.profile.isAgent, isFalse);

      await storage.write(storage.capture(me, _relay), [declared]);
      expect(storage.read(me, _relay).single.profile.declaresAgent, isTrue);
    }

    final person = parseProfileEvent(
      NostrEvent.fromJson(
        signNostrEvent(
          kind: 0,
          content: jsonEncode({'name': 'Person', 'is_agent': 'true'}),
          secretKey: _agentSecret,
          createdAt: 21,
          tags: const [],
        ).toMap(),
      ),
    );
    expect(person.profile.declaresAgent, isFalse);
    await storage.write(storage.capture(me, _relay), [person]);
    expect(storage.read(me, _relay).single.profile.declaresAgent, isFalse);
  });

  test('a declared-only agent restored from a snapshot written by main stays '
      'unknown through an unrelated snapshot write, is tagged in its 1:1 DM '
      'meanwhile, and keeps its tag once revalidated', () async {
    final me = pubkeyFromNsec(_nsec)!;
    final agent = derivePublicKeyHex(_agentSecret);
    final declared = NostrEvent.fromJson(
      signNostrEvent(
        kind: 0,
        content: jsonEncode({'name': 'Helper', 'is_agent': true}),
        secretKey: _agentSecret,
        createdAt: 20,
        tags: const [],
      ).toMap(),
    );
    // Main writes slim entries without the agent key.
    final storage = ProfileSnapshotStorage(prefs);
    await storage.write(storage.capture(me, _relay), [
      parseProfileEvent(declared),
      parseProfileEvent(_profile('v1', 1, 'Alice')),
    ]);
    final key = ProfileSnapshotStorage.key(me, _relay);
    final raw = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
    for (final entry in raw['profiles'] as List<dynamic>) {
      (entry as Map<String, dynamic>).remove('agent');
    }
    await prefs.setString(key, jsonEncode(raw));
    UserProfile stored(String pubkey) => storage
        .read(me, _relay)
        .singleWhere((entry) => entry.profile.pubkey == pubkey)
        .profile;
    expect(stored(agent).declaresAgent, isNull);

    // After upgrading, another contact changes before the agent's own
    // profile is read again, and the snapshot is written for it.
    final first = cacheScope(
      _ProfileSession([
        Future.value([_profile('v2', 2, 'Alice Renamed')]),
      ]),
    );
    final cache1 = first.read(userCacheProvider.notifier);
    await cache1.preload(const [_alice]);
    await _settled(first, (p) => p[_alice]?.displayName == 'Alice Renamed');
    expect(cache1.state[_alice]?.displayName, 'Alice Renamed');
    first.dispose();
    await pumpEventQueue();
    expect(stored(_alice).displayName, 'Alice Renamed');
    expect(stored(agent).declaresAgent, isNull);

    // Relaunched: a DM sent before the agent is revalidated still tags it,
    // and once the relay returns the same event it is tagged as an agent.
    final second = cacheScope(
      _ProfileSession([
        Future.value([declared]),
      ]),
    );
    final cache2 = second.read(userCacheProvider.notifier);
    String? tagged() => dmImplicitPartner(
      [agent],
      knownAgentPubkeys: () => const {},
      profiles: () => cache2.state,
    );
    expect(cache2.get(agent)?.declaresAgent, isNull);
    expect(tagged(), agent);
    await cache2.preload([agent]);
    await _settled(second, (p) => p[agent]?.declaresAgent == true);
    expect(cache2.state[agent]?.declaresAgent, isTrue);
    expect(tagged(), agent);

    // The next snapshot records the declaration for later launches.
    second.dispose();
    await pumpEventQueue();
    expect(stored(agent).declaresAgent, isTrue);
  });

  test('a known person restored from a snapshot without the agent key is '
      'untagged in a 1:1 DM once revalidated', () async {
    final me = pubkeyFromNsec(_nsec)!;
    final person = NostrEvent.fromJson(
      signNostrEvent(
        kind: 0,
        content: jsonEncode({'name': 'Person'}),
        secretKey: _ownerSecret,
        createdAt: 20,
        tags: const [],
      ).toMap(),
    );
    final storage = ProfileSnapshotStorage(prefs);
    await storage.write(storage.capture(me, _relay), [
      parseProfileEvent(person),
    ]);
    final key = ProfileSnapshotStorage.key(me, _relay);
    final raw = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
    for (final entry in raw['profiles'] as List<dynamic>) {
      (entry as Map<String, dynamic>).remove('agent');
    }
    await prefs.setString(key, jsonEncode(raw));

    final launch = cacheScope(
      _ProfileSession([
        Future.value([person]),
      ]),
    );
    final cache = launch.read(userCacheProvider.notifier);
    String? tagged() => dmImplicitPartner(
      [person.pubkey],
      knownAgentPubkeys: () => const {},
      profiles: () => cache.state,
    );
    expect(tagged(), person.pubkey, reason: 'unknown until revalidated');
    await cache.preload([person.pubkey]);
    await _settled(launch, (p) => p[person.pubkey]?.declaresAgent == false);
    expect(cache.state[person.pubkey]?.declaresAgent, isFalse);
    expect(tagged(), isNull);
    launch.dispose();
    await pumpEventQueue();
    expect(storage.read(me, _relay).single.profile.declaresAgent, isFalse);
  });

  test('snapshot scopes are per identity and relay, and bounded', () async {
    final storage = ProfileSnapshotStorage(prefs);
    final huge = _parsed('huge', 3, 'x' * maxProfileSnapshotEntryBytes);
    final token = storage.capture('ME', 'wss://relay.test');
    expect(
      await storage.write(token, [_parsed(_alice, 1, 'Alice'), huge]),
      isTrue,
    );
    // The wss:// and https:// onboarding paths share a scope.
    expect(storage.read('me', _relay).map((p) => p.profile.pubkey), [_alice]);
    expect(storage.read('someone-else', _relay), isEmpty);

    // A removal retires writers captured before it.
    await storage.remove('me', _relay);
    expect(await storage.write(token, [_parsed(_alice, 1, 'Alice')]), isFalse);
    expect(storage.read('me', _relay), isEmpty);

    // Corrupt data is discarded.
    await prefs.setString(ProfileSnapshotStorage.key('me', _relay), '{');
    expect(storage.read('me', _relay), isEmpty);
    expect(prefs.getString(ProfileSnapshotStorage.key('me', _relay)), isNull);
  });
}

/// The agent's kind:0, signed, with a valid owner attestation.
NostrEvent _signedProfile({
  required String name,
  required int createdAt,
  int pad = 0,
  int banner = 0,
}) {
  final agent = derivePublicKeyHex(_agentSecret);
  final digest = crypto.sha256.convert(utf8.encode('nostr:agent-auth:$agent:'));
  return NostrEvent.fromJson(
    signNostrEvent(
      kind: 0,
      content: jsonEncode({
        'name': name,
        if (pad > 0) 'about': 'x' * pad,
        if (banner > 0) 'banner': 'x' * banner,
      }),
      secretKey: _agentSecret,
      createdAt: createdAt,
      tags: [
        [
          'auth',
          derivePublicKeyHex(_ownerSecret),
          '',
          signSchnorrHex(secretKey: _ownerSecret, messageHex: '$digest'),
        ],
      ],
    ).toMap(),
  );
}

NostrEvent _profile(
  String id,
  int createdAt,
  String name, {
  String? zone,
  String pubkey = _alice,
}) => NostrEvent(
  id: id,
  pubkey: pubkey,
  createdAt: createdAt,
  kind: 0,
  tags: const [],
  content: jsonEncode({'name': name, 'tz': ?zone}),
  sig: 'sig',
);

({UserProfile profile, int createdAt, String eventId}) _parsed(
  String pubkey,
  int createdAt,
  String name,
) => (
  profile: UserProfile(pubkey: pubkey, displayName: name),
  createdAt: createdAt,
  eventId: 'e-$pubkey',
);

class _Config extends RelayConfigNotifier {
  @override
  RelayConfig build() => RelayConfig(baseUrl: _relay, nsec: _nsec);
}

class _ProfileSession extends RelaySessionNotifier {
  _ProfileSession(this._results, {this.fail = false});

  final List<Future<List<NostrEvent>>> _results;
  final bool fail;
  int requests = 0;
  final asked = <List<String>>[];

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    requests++;
    asked.add(filter.authors ?? const []);
    if (fail) throw StateError('offline');
    return _results.isEmpty ? const [] : await _results.removeAt(0);
  }
}
