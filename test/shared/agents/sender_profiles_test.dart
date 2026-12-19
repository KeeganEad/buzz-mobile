import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:buzz/shared/agents/quiet_agent_messages.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/profile/profile_event_parser.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:pointycastle/digests/sha256.dart';

final _agent = 'a' * 64;
final _person = 'b' * 64;
final _owner = nostr.Keys.generate();

void main() {
  test('a sender the agent directory already read is admitted from it, and '
      'only the rest is asked for', () async {
    final session = _DirectorySession();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        // The directory's profiles here are unsigned.
        admittedProfileParserProvider.overrideWithValue(
          parseProfileEventBatchSkippingMalformed,
        ),
      ],
    );
    addTearDown(container.dispose);
    final owners = container.listen(agentOwnersProvider, (_, _) {});
    addTearDown(owners.close);
    await container.read(agentOwnersProvider.future);
    expect(session.profileQueries, [
      [_agent],
    ]);

    final ask = Provider<void>(
      (ref) => requestSenderProfiles(ref, [_agent, _person]),
    );
    container.read(ask);
    await session.profileQueried(2);
    await _untilCached(container, _agent);

    expect(container.read(userCacheProvider)[_agent]?.displayName, 'Helper');
    expect(session.profileQueries, [
      [_agent],
      [_person],
    ]);
  });

  test('the directory owners arrive before the user cache checks their '
      'profiles, which it then stores, so a preload downloads none of them '
      'again', () async {
    final session = _DirectorySession();
    final parsing = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        // The directory's profiles here are unsigned, and their check waits.
        admittedProfileParserProvider.overrideWithValue((events) async {
          await parsing.future;
          return parseProfileEventBatchSkippingMalformed(events);
        }),
      ],
    );
    addTearDown(container.dispose);
    final owners = container.listen(agentOwnersProvider, (_, _) {});
    addTearDown(owners.close);
    expect(await container.read(agentOwnersProvider.future), {
      _agent: _owner.public,
    });
    expect(container.read(userCacheProvider)[_agent], isNull);

    parsing.complete();
    await _untilCached(container, _agent);
    expect(container.read(userCacheProvider)[_agent]?.displayName, 'Helper');
    expect(
      await container.read(userCacheProvider.notifier).preload([_agent]),
      isTrue,
    );
    expect(session.profileQueries, [
      [_agent],
    ]);
  });

  test('an agent a newer directory read leaves out is checked again on its '
      'next preload, so its newer profile without an owner replaces the '
      'stored one', () async {
    final session = _DirectorySession();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        // The directory's profiles here are unsigned.
        admittedProfileParserProvider.overrideWithValue(
          parseProfileEventBatchSkippingMalformed,
        ),
      ],
    );
    addTearDown(container.dispose);
    final owners = container.listen(agentOwnersProvider, (_, _) {});
    addTearDown(owners.close);
    await container.read(agentOwnersProvider.future);
    await _untilCached(container, _agent);
    final cache = container.read(userCacheProvider.notifier);
    expect(container.read(userCacheProvider)[_agent]?.ownerPubkey, isNotNull);
    expect(await cache.preload([_agent]), isTrue);
    expect(session.profileQueries, [
      [_agent],
    ]);

    // The agent publishes a profile without its owner, and the directory
    // read on reconnect no longer lists it.
    session
      ..listed = false
      ..owned = false
      ..reconnectNow();
    await container.read(agentOwnersProvider.future);
    expect(session.directoryReads, 2);
    // The stored profile shows while the check runs in the background.
    expect(await cache.preload([_agent]), isTrue);
    await session.profileQueried(2).timeout(const Duration(seconds: 5));
    expect(session.profileQueries, [
      [_agent],
      [_agent],
    ]);
    await _untilOwnerless(container, _agent);

    // It was checked once, so the next preload asks for nothing.
    expect(await cache.preload([_agent]), isTrue);
    expect(session.profileQueries, hasLength(2));
  });

  test('an agent a newer directory read leaves out while its profile is '
      'still being checked is checked again on its next preload', () async {
    final session = _DirectorySession();
    final parsing = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        // The directory's profiles here are unsigned, and their check waits.
        admittedProfileParserProvider.overrideWithValue((events) async {
          await parsing.future;
          return parseProfileEventBatchSkippingMalformed(events);
        }),
      ],
    );
    addTearDown(container.dispose);
    final owners = container.listen(agentOwnersProvider, (_, _) {});
    addTearDown(owners.close);
    await container.read(agentOwnersProvider.future);
    expect(container.read(userCacheProvider)[_agent], isNull);

    // The directory drops the agent before the cache stores its profile.
    session
      ..listed = false
      ..owned = false
      ..reconnectNow();
    await container.read(agentOwnersProvider.future);
    expect(session.directoryReads, 2);
    parsing.complete();
    await _untilCached(container, _agent);
    expect(container.read(userCacheProvider)[_agent]?.ownerPubkey, isNotNull);

    final cache = container.read(userCacheProvider.notifier);
    expect(await cache.preload([_agent]), isTrue);
    await session.profileQueried(2).timeout(const Duration(seconds: 5));
    await _untilOwnerless(container, _agent);
  });

  test('a lookup queued while the directory drops an agent whose profile is '
      'still being checked still goes out, so its newer profile arrives '
      'without another preload', () async {
    final session = _DirectorySession();
    final parsing = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        // The directory's profiles here are unsigned, and their check waits.
        admittedProfileParserProvider.overrideWithValue((events) async {
          await parsing.future;
          return parseProfileEventBatchSkippingMalformed(events);
        }),
      ],
    );
    addTearDown(container.dispose);
    final owners = container.listen(agentOwnersProvider, (_, _) {});
    addTearDown(owners.close);
    await container.read(agentOwnersProvider.future);
    final cache = container.read(userCacheProvider.notifier);

    // An unrelated lookup is on the wire, so the agent's waits behind it.
    final held = Completer<void>();
    session.held = held;
    final queries = session.profileQueries.length;
    unawaited(cache.preload([_person]));
    await session.profileQueried(queries + 1);
    final asked = cache.preload([_agent]);

    // The directory drops the agent, then the cache stores its old profile.
    session
      ..listed = false
      ..owned = false
      ..reconnectNow();
    await container.read(agentOwnersProvider.future);
    parsing.complete();
    await _untilCached(container, _agent);
    expect(container.read(userCacheProvider)[_agent]?.ownerPubkey, isNotNull);

    held.complete();
    expect(await asked.timeout(const Duration(seconds: 5)), isTrue);
    expect(session.profileQueries.last, [_agent]);
    await _untilOwnerless(container, _agent);
  });

  test('a sender asked for after the directory drops its agent is not '
      'admitted from the profile the directory read before, so a lookup '
      'queued for it still goes out', () async {
    final session = _DirectorySession();
    final parsing = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        // The directory's profiles here are unsigned, and their check waits.
        admittedProfileParserProvider.overrideWithValue((events) async {
          await parsing.future;
          return parseProfileEventBatchSkippingMalformed(events);
        }),
      ],
    );
    addTearDown(container.dispose);
    final owners = container.listen(agentOwnersProvider, (_, _) {});
    addTearDown(owners.close);
    await container.read(agentOwnersProvider.future);
    final cache = container.read(userCacheProvider.notifier);

    // An unrelated lookup is on the wire, so the agent's waits behind it.
    final held = Completer<void>();
    session.held = held;
    final queries = session.profileQueries.length;
    unawaited(cache.preload([_person]));
    await session.profileQueried(queries + 1);
    final asked = cache.preload([_agent]);

    // The directory drops the agent; then a quiet stream asks for it.
    session
      ..listed = false
      ..owned = false
      ..reconnectNow();
    await container.read(agentOwnersProvider.future);
    final ask = Provider<void>((ref) => requestSenderProfiles(ref, [_agent]));
    container.read(ask);
    parsing.complete();
    await _untilCached(container, _agent);

    held.complete();
    expect(await asked.timeout(const Duration(seconds: 5)), isTrue);
    expect(session.profileQueries.last, [_agent]);
    await _untilOwnerless(container, _agent);
  });

  test(
    'an agent a newer directory read leaves out while the cache checks '
    'its stored profile again is still checked on its next preload',
    () async {
      final session = _DirectorySession();
      Completer<void>? gate;
      final parsing = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(() => session),
          // The directory's profiles here are unsigned; a set gate holds them.
          admittedProfileParserProvider.overrideWithValue((events) async {
            if (gate case final gate?) {
              if (!parsing.isCompleted) parsing.complete();
              await gate.future;
            }
            return parseProfileEventBatchSkippingMalformed(events);
          }),
        ],
      );
      addTearDown(container.dispose);
      final owners = container.listen(agentOwnersProvider, (_, _) {});
      addTearDown(owners.close);
      await container.read(agentOwnersProvider.future);
      await _untilCached(container, _agent);

      // A reconnect reads the same profile again, and its check waits.
      final held = gate = Completer<void>();
      session.reconnectNow();
      await container.read(agentOwnersProvider.future);
      await parsing.future.timeout(const Duration(seconds: 5));

      // Meanwhile the directory drops the agent, which publishes a profile
      // without its owner; then the check stores the same old profile.
      session
        ..listed = false
        ..owned = false
        ..reconnectNow();
      await container.read(agentOwnersProvider.future);
      final queries = session.profileQueries.length;
      held.complete();
      await pumpEventQueue();
      expect(container.read(userCacheProvider)[_agent]?.ownerPubkey, isNotNull);

      final cache = container.read(userCacheProvider.notifier);
      expect(await cache.preload([_agent]), isTrue);
      await session
          .profileQueried(queries + 1)
          .timeout(const Duration(seconds: 5));
      await _untilOwnerless(container, _agent);
    },
  );

  test('before the directory owner read ends, asking starts no directory '
      'read', () async {
    final session = _DirectorySession();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        // The directory's profiles here are unsigned.
        admittedProfileParserProvider.overrideWithValue(
          parseProfileEventBatchSkippingMalformed,
        ),
      ],
    );
    addTearDown(container.dispose);
    final ask = Provider<void>((ref) => requestSenderProfiles(ref, [_agent]));
    container.read(ask);
    await session.profileQueried(1);

    expect(session.directoryReads, 0);
    expect(session.profileQueries, [
      [_agent],
    ]);
  });
}

/// Completes once [key]'s cached profile names no owner.
Future<void> _untilOwnerless(ProviderContainer container, String key) async {
  bool ownerless() =>
      container.read(userCacheProvider)[key]?.ownerPubkey == null;
  if (ownerless()) return;
  final done = Completer<void>();
  final sub = container.listen(userCacheProvider, (_, _) {
    if (ownerless() && !done.isCompleted) done.complete();
  });
  try {
    await done.future.timeout(const Duration(seconds: 5));
  } finally {
    sub.close();
  }
}

/// Completes once [key]'s profile is in the cache.
Future<void> _untilCached(ProviderContainer container, String key) async {
  if (container.read(userCacheProvider).containsKey(key)) return;
  final cached = Completer<void>();
  final sub = container.listen(userCacheProvider, (_, next) {
    if (next.containsKey(key) && !cached.isCompleted) cached.complete();
  });
  try {
    await cached.future;
  } finally {
    sub.close();
  }
}

class _DirectorySession extends RelaySessionNotifier {
  var directoryReads = 0;

  /// Whether the directory lists the agent, and its profile names an owner.
  var listed = true;
  var owned = true;
  final profileQueries = <List<String>>[];
  final _queried = <int, Completer<void>>{};

  /// While set, a query for [_person]'s profile waits for it.
  Completer<void>? held;

  /// Completes once [count] profile queries were made.
  Future<void> profileQueried(int count) => profileQueries.length >= count
      ? Future.value()
      : _queried.putIfAbsent(count, Completer.new).future;

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  void reconnectNow() {
    state = const SessionState(status: SessionStatus.disconnected);
    state = const SessionState(status: SessionStatus.connected);
  }

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (filter.kinds.contains(10100)) {
      directoryReads++;
      return [
        if (listed)
          NostrEvent(
            id: 'directory',
            pubkey: _agent,
            createdAt: 1,
            kind: 10100,
            tags: const [],
            content: '{"display_name":"Helper","respond_to":"anyone"}',
            sig: 'sig',
          ),
      ];
    }
    final authors = [...?filter.authors];
    profileQueries.add(authors);
    _queried.remove(profileQueries.length)?.complete();
    if (authors.contains(_person)) await held?.future;
    return [
      for (final author in authors)
        if (author == _agent)
          NostrEvent(
            id: owned ? 'profile' : 'profile-2',
            pubkey: _agent,
            createdAt: owned ? 1 : 2,
            kind: 0,
            tags: [if (owned) _authTag(_owner, _agent)],
            content: '{"name":"Helper"}',
            sig: 'sig',
          ),
    ];
  }
}

/// A NIP-OA `auth` tag in which [owner] vouches for [agentPubkey].
List<String> _authTag(nostr.Keys owner, String agentPubkey) {
  final digest = SHA256Digest().process(
    Uint8List.fromList(utf8.encode('nostr:agent-auth:$agentPubkey:')),
  );
  final message = digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return [
    'auth',
    owner.public,
    '',
    nostr.Schnorr.sign(secretKey: owner.secret, message: message),
  ];
}
