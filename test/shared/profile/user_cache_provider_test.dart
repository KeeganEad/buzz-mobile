import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:fake_async/fake_async.dart';
import 'package:buzz/shared/profile/profile_event_parser.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:pointycastle/digests/sha256.dart';

void main() {
  test('preload reports a profile batch failure', () async {
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(_FailingProfileSession.new),
      ],
    );
    addTearDown(container.dispose);

    final succeeded = await container.read(userCacheProvider.notifier).preload(
      const ['agent'],
    );

    expect(succeeded, isFalse);
  });

  test('refresh queries profiles that are already cached', () async {
    final session = _RecordingProfileSession();
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.cacheProfileEvent(
      _profileEvent(id: 'cached-profile', createdAt: 1, name: 'Cached Human'),
    );

    final succeeded = await cache.refresh(const ['AGENT']);

    expect(succeeded, isTrue);
    expect(session.requestedFilter?.kinds, const [0]);
    expect(session.requestedFilter?.authors, const ['agent']);
    expect(session.requestedFilter?.limit, 1);
  });

  test('older refresh cannot overwrite a newer live profile', () async {
    final refreshCompleter = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(result: refreshCompleter.future);
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    final owner = nostr.Keys.generate();
    final agent = nostr.Keys.generate();
    final refresh = cache.refresh([agent.public]);

    cache.cacheProfileEvent(
      _profileEvent(
        id: 'newer-agent',
        pubkey: agent.public,
        createdAt: 2,
        name: 'Agent',
        tags: [_authTag(owner, agent.public)],
      ),
    );
    refreshCompleter.complete([
      _profileEvent(
        id: 'older-human',
        pubkey: agent.public,
        createdAt: 1,
        name: 'Human',
      ),
    ]);

    expect(await refresh, isTrue);
    expect(cache.state[agent.public]?.displayName, 'Agent');
    expect(cache.state[agent.public]?.ownerPubkey, owner.public);
  });

  test('newer refresh can remove obsolete owner attribution', () async {
    final owner = nostr.Keys.generate();
    final agent = nostr.Keys.generate();
    final session = _RecordingProfileSession(
      result: Future.value([
        _profileEvent(
          id: 'newer-human',
          pubkey: agent.public,
          createdAt: 2,
          name: 'Human',
        ),
      ]),
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.cacheProfileEvent(
      _profileEvent(
        id: 'older-agent',
        pubkey: agent.public,
        createdAt: 1,
        name: 'Agent',
        tags: [_authTag(owner, agent.public)],
      ),
    );

    expect(await cache.refresh([agent.public]), isTrue);
    expect(cache.state[agent.public]?.displayName, 'Human');
    expect(cache.state[agent.public]?.ownerPubkey, isNull);
  });

  test('non-profile history cannot poison profile order', () async {
    final session = _RecordingProfileSession(
      results: [
        Future.value([
          _profileEvent(
            id: 'non-profile-newer',
            createdAt: 3,
            name: 'Ignored',
            kind: 1,
          ),
        ]),
        Future.value([
          _profileEvent(id: 'valid-older', createdAt: 2, name: 'Valid'),
        ]),
      ],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);

    expect(await cache.refresh(const ['agent']), isTrue);
    expect(cache.state['agent'], isNull);
    expect(await cache.refresh(const ['agent']), isTrue);
    expect(cache.state['agent']?.displayName, 'Valid');
  });

  for (final operation in ['refresh', 'preload', 'resolve']) {
    test('$operation merges after parsing against newer live state', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final session = _RecordingProfileSession(
        result: Future.value([
          _profileEvent(id: 'old', createdAt: 1, name: 'Old'),
        ]),
      );
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(() => session),
          profileEventBatchParserProvider.overrideWithValue((events) async {
            final parsed = await parseProfileEventBatch(events);
            started.complete();
            await release.future;
            return parsed;
          }),
        ],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      final result = switch (operation) {
        'preload' => cache.preload(['agent']),
        'resolve' => cache.resolve(['agent']).then((_) => true),
        _ => cache.refresh(['agent']),
      };
      await started.future;
      cache.cacheProfileEvent(
        _profileEvent(id: 'new', createdAt: 2, name: 'Live'),
      );
      cache.cacheProfileEvent(
        _profileEvent(
          id: 'other',
          pubkey: 'other',
          createdAt: 1,
          name: 'Other',
        ),
      );
      release.complete();
      expect(await result, isTrue);
      expect(cache.state['agent']?.displayName, 'Live');
      expect(cache.state['other']?.displayName, 'Other');
    });

    test('$operation rejects a retired parsing completion', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final session = _RecordingProfileSession(
        result: Future.value([
          _profileEvent(id: 'old', createdAt: 1, name: 'Previous community'),
        ]),
      );
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(() => session),
          profileEventBatchParserProvider.overrideWithValue((events) async {
            final parsed = await parseProfileEventBatch(events);
            started.complete();
            await release.future;
            return parsed;
          }),
        ],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      final result = switch (operation) {
        'preload' => cache.preload(['agent']),
        'resolve' => cache.resolve(['agent']).then((_) => true),
        _ => cache.refresh(['agent']),
      };
      await started.future;
      // This is the same dependency invalidation caused by community config.
      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'https://next-community.invalid');
      container.read(userCacheProvider);
      release.complete();
      if (operation == 'resolve') {
        await expectLater(result, throwsStateError);
      } else {
        expect(await result, isFalse);
      }
      expect(container.read(userCacheProvider), isEmpty);
    });
  }

  test(
    'community change rejects an old network response before parsing',
    () async {
      final response = Completer<List<NostrEvent>>();
      var parsed = false;
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(
            () => _RecordingProfileSession(result: response.future),
          ),
          profileEventBatchParserProvider.overrideWithValue((events) async {
            parsed = true;
            return parseProfileEventBatch(events);
          }),
        ],
      );
      addTearDown(container.dispose);
      final result = container.read(userCacheProvider.notifier).refresh([
        'agent',
      ]);
      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'https://next-community.invalid');
      container.read(userCacheProvider);
      response.complete([_profileEvent(id: 'old', createdAt: 1, name: 'Old')]);
      expect(await result, isFalse);
      expect(parsed, isFalse);
      expect(container.read(userCacheProvider), isEmpty);
    },
  );

  test(
    'parser failure reports refresh failure without modifying cache',
    () async {
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(
            () => _RecordingProfileSession(
              result: Future.value([
                _profileEvent(id: 'next', createdAt: 2, name: 'Next'),
              ]),
            ),
          ),
          profileEventBatchParserProvider.overrideWithValue(
            (_) => Future.error(StateError('parse failed')),
          ),
        ],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      cache.cacheProfileEvent(
        _profileEvent(id: 'cached', createdAt: 1, name: 'Cached'),
      );
      expect(await cache.refresh(['agent']), isFalse);
      expect(cache.state['agent']?.displayName, 'Cached');
    },
  );

  test('later refresh completion cannot roll back a newer refresh', () async {
    final oldResponse = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(
      results: [
        oldResponse.future,
        Future.value([_profileEvent(id: 'new', createdAt: 2, name: 'New')]),
      ],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    final old = cache.refresh(['agent']);
    expect(await cache.refresh(['agent']), isTrue);
    oldResponse.complete([_profileEvent(id: 'old', createdAt: 1, name: 'Old')]);
    expect(await old, isTrue);
    expect(cache.state['agent']?.displayName, 'New');
  });

  test('stale malformed profile is skipped before parsing', () async {
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(
          () => _RecordingProfileSession(
            result: Future.value([
              NostrEvent(
                id: 'old',
                pubkey: 'agent',
                createdAt: 1,
                kind: 0,
                tags: [],
                content: '{"name":42}',
                sig: 'sig',
              ),
            ]),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.cacheProfileEvent(
      _profileEvent(id: 'new', createdAt: 2, name: 'New'),
    );
    expect(await cache.refresh(['agent']), isTrue);
    expect(cache.state['agent']?.displayName, 'New');
  });

  test(
    'refresh and preload share one verification worker and coalesce pending lookups',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      var running = 0;
      var maxRunning = 0;
      var calls = 0;
      final session = _RecordingProfileSession(
        results: [
          Future.value([
            _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
          ]),
          Future.value([
            _profileEvent(id: 'b', pubkey: 'b', createdAt: 1, name: 'B'),
          ]),
          Future.value([
            _profileEvent(id: 'c', pubkey: 'c', createdAt: 1, name: 'C'),
          ]),
        ],
      );
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(() => session),
          profileEventBatchParserProvider.overrideWithValue((events) async {
            running++;
            if (running > maxRunning) maxRunning = running;
            if (calls++ == 0) {
              started.complete();
              await release.future;
            }
            final parsed = await parseProfileEventBatch(events);
            running--;
            return parsed;
          }),
        ],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      final first = cache.preload(['a']);
      await started.future;
      final refresh = cache.refresh(['b']);
      final next = cache.preload(['c']);
      final duplicate = cache.preload(['c']);
      // Let the refresh reach the worker queue before releasing its predecessor.
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);
      release.complete();
      expect(
        await Future.wait([first, refresh, next, duplicate]),
        everyElement(isTrue),
      );
      expect(maxRunning, 1);
      expect(calls, 3);
      expect(session.requestCount, 3);
    },
  );

  test('a visible name promotes a background lookup joined by Solo', () async {
    final first = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(
      results: [first.future, Future.value([])],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.requestInBackground(['a']);
    await session.firstRequest.future;
    final check = cache.verifyQueueNames(['a']);
    cache.requestLinked(['a']);
    expect(
      await cache.preload(['a']).timeout(const Duration(seconds: 3)),
      isTrue,
    );
    expect(session.requestCount, 2);
    first.complete([]);
    expect(await check, isTrue);
  });

  for (final background in [false, true]) {
    test(
      'queue joins linked lookup and retries after timeout (background=$background)',
      () async {
        final first = Completer<List<NostrEvent>>();
        final session = _RecordingProfileSession(
          results: [first.future, Future.value([])],
        );
        final container = ProviderContainer(
          overrides: [relaySessionProvider.overrideWith(() => session)],
        );
        addTearDown(container.dispose);
        final cache = container.read(userCacheProvider.notifier);
        (background ? cache.requestInBackground : cache.requestLinked)(['a']);
        await session.firstRequest.future;
        final check = cache.verifyQueueNames(['a']);
        expect(session.requestCount, 1);
        first.completeError(TimeoutException('socket'));
        expect(await check, isFalse);
        await session.secondRequest.future.timeout(const Duration(seconds: 3));
        expect(session.requestCount, 2);
      },
    );
  }

  test(
    'Solo joins flights without holding a visible retry behind background',
    () async {
      final first = Completer<List<NostrEvent>>();
      final visible = Completer<List<NostrEvent>>();
      final session = _RecordingProfileSession(
        results: [first.future, visible.future, Future.value([])],
      );
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      cache.requestInBackground(['a']);
      await session.firstRequest.future;
      cache.requestLinked(['b']);
      await session.secondRequest.future;
      final check = cache.unverifiedQueueNames(['a', 'b']);
      visible.completeError(TimeoutException('socket'));
      await session.thirdRequest.future.timeout(const Duration(seconds: 3));
      expect(session.requestedFilter?.authors, ['b']);
      await cache.preload(['b']).timeout(const Duration(seconds: 3));
      first.complete([]);
      expect(await check, {'b'});
    },
  );

  test('background joins Solo and retries behind visible names', () async {
    final first = Completer<List<NostrEvent>>();
    final visible = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(
      results: [first.future, visible.future, Future.value([])],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    final check = cache.verifyQueueNames(['a']);
    await session.firstRequest.future;
    cache.requestInBackground(['a']);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(session.requestCount, 1);
    first.completeError(TimeoutException('socket'));
    expect(await check, isFalse);
    cache.requestLinked(['b']);
    await session.secondRequest.future.timeout(const Duration(seconds: 3));
    expect(session.requestedFilter?.authors, ['b']);
    visible.complete([]);
    await session.thirdRequest.future.timeout(const Duration(seconds: 3));
    expect(session.requestedFilter?.authors, ['a']);
  });

  test(
    'a linked name joining a failed queue check gets a live retry',
    () async {
      final first = Completer<List<NostrEvent>>();
      final session = _RecordingProfileSession(
        results: [first.future, Future.value([])],
      );
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      final check = cache.verifyQueueNames(['a']);
      await session.firstRequest.future;
      cache.requestLinked(['a']);
      first.completeError(TimeoutException('socket'));
      expect(await check, isFalse);
      await session.secondRequest.future.timeout(const Duration(seconds: 3));
      expect(session.requestedFilter?.authors, ['a']);
    },
  );

  test(
    'Retry refreshes an absent queue name and shares in-flight work',
    () async {
      final session = _RecordingProfileSession(
        results: [Future.value([]), Future.value([])],
      );
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      await Future.wait([
        cache.verifyQueueNames(['a']),
        cache.verifyQueueNames(['a']),
      ]);
      expect(session.requestCount, 1);
      expect(cache.needsLinkedLookup('a'), isFalse);
      cache.retryMissingNames(['a']);
      await cache.verifyQueueNames(['a']);
      expect(session.requestCount, 2);
    },
  );

  test('a preload never asks again for profiles already on the wire', () async {
    final firstBatch = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(
      results: [
        firstBatch.future,
        Future.value([
          _profileEvent(id: 'c', pubkey: 'c', createdAt: 1, name: 'C'),
        ]),
      ],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    final first = cache.preload(['a', 'b']);
    await session.firstRequest.future;
    expect(session.requestCount, 1);

    // b is on the wire; only c is new.
    final again = cache.preload(['b']);
    final more = cache.preload(['b', 'c']);
    firstBatch.complete([
      _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
      _profileEvent(id: 'b', pubkey: 'b', createdAt: 1, name: 'B'),
    ]);
    expect(await Future.wait([first, again, more]), everyElement(isTrue));
    expect(session.requestCount, 2);
    expect(session.requestedFilter?.authors, ['c']);
    expect(cache.state.keys, containsAll(['a', 'b', 'c']));
  });

  test('rows naming the same people share one profile query', () async {
    final batch = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(results: [batch.future]);
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);

    // Every row on screen asks as it builds, repeatedly.
    for (var row = 0; row < 20; row++) {
      cache.requestLinked(['a', if (row.isEven) 'b']);
    }
    await session.firstRequest.future;
    expect(session.requestCount, 1);
    expect(session.requestedFilter?.authors, unorderedEquals(['a', 'b']));

    // Rebuilds while the query is on the wire ask nothing more.
    for (var row = 0; row < 20; row++) {
      cache.requestLinked(['a', 'b']);
    }
    batch.complete([
      _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
    ]);
    await pumpEventQueue();
    // Nor after it answers: a is cached, and b has no profile.
    cache.requestLinked(['a', 'b']);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(session.requestCount, 1);
    expect(cache.state.keys, ['a']);
  });

  test(
    'a background lookup waits for the foreground and never delays it',
    () async {
      final foreground = Completer<List<NostrEvent>>();
      final background = Completer<List<NostrEvent>>();
      final session = _RecordingProfileSession(
        results: [
          foreground.future,
          background.future,
          Future.value([
            _profileEvent(id: 'b', pubkey: 'b', createdAt: 1, name: 'B'),
          ]),
        ],
      );
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      final first = cache.preload(['a']);
      await session.firstRequest.future;

      // Asked while a preload is on the wire, it waits for it to end.
      cache.requestInBackground(['x']);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(session.requestCount, 1);
      foreground.complete([
        _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
      ]);
      expect(await first, isTrue);
      await session.secondRequest.future;
      expect(session.requestedFilter?.authors, ['x']);

      // A preload while it is on the wire goes out at once and ends first.
      expect(await cache.preload(['b']), isTrue);
      expect(session.requestCount, 3);
      expect(session.requestedFilter?.authors, ['b']);
      expect(background.isCompleted, isFalse);
      background.complete([
        _profileEvent(id: 'x', pubkey: 'x', createdAt: 1, name: 'X'),
      ]);
      await _untilCached(container, 'x');
      expect(cache.state.keys, containsAll(['a', 'b', 'x']));
    },
  );

  test('a preload takes over a background key, which is asked once', () async {
    final foreground = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(results: [foreground.future]);
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    final first = cache.preload(['a']);
    await session.firstRequest.future;
    cache.requestInBackground(['x']);

    // Someone now waits on x: it rides the next foreground batch.
    final waited = cache.preload(['x']);
    foreground.complete([
      _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
    ]);
    expect(await Future.wait([first, waited]), everyElement(isTrue));
    expect(session.requestCount, 2);
    expect(session.requestedFilter?.authors, ['x']);

    // x has no profile, and the background asks nothing more for it.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(session.requestCount, 2);
  });

  test('a background parse never holds up a preload', () async {
    final heldParse = Completer<void>();
    final parsing = Completer<void>();
    final session = _RecordingProfileSession(
      results: [
        Future.value([
          _profileEvent(id: 'x', pubkey: 'x', createdAt: 1, name: 'X'),
        ]),
        Future.value([
          _profileEvent(id: 'b', pubkey: 'b', createdAt: 1, name: 'B'),
        ]),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        profileEventBatchParserProvider.overrideWithValue((events) async {
          if (events.any((event) => event.pubkey == 'x')) {
            parsing.complete();
            await heldParse.future;
          }
          return parseProfileEventBatch(events);
        }),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.requestInBackground(['x']);
    await parsing.future;

    // x's profile is parsing; a preload someone waits on doesn't queue
    // behind it.
    expect(
      await cache.preload(['b']).timeout(const Duration(seconds: 2)),
      isTrue,
    );
    expect(cache.state.keys, ['b']);
    heldParse.complete();
    await _untilCached(container, 'x');
    expect(cache.state.keys, containsAll(['b', 'x']));
  });

  test(
    'a link someone sees moves a background key to the foreground',
    () async {
      final foreground = Completer<List<NostrEvent>>();
      final session = _RecordingProfileSession(
        results: [foreground.future, Future.value(const <NostrEvent>[])],
      );
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      final first = cache.preload(['a']);
      await session.firstRequest.future;
      cache.requestInBackground(['x']);
      final next = cache.preload(['b']);

      // A visible link to x asks once more, now with the foreground.
      expect(cache.needsLinkedLookup('x'), isTrue);
      cache.requestLinked(['x']);
      expect(cache.needsLinkedLookup('x'), isFalse);
      foreground.complete(const []);
      expect(await Future.wait([first, next]), everyElement(isTrue));
      expect(session.requestCount, 2);
      expect(session.requestedFilter?.authors, unorderedEquals(['b', 'x']));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(session.requestCount, 2, reason: 'nothing left in the background');
    },
  );

  test('a background lookup tracks no verified names; a visible link does', () {
    final verified = _TrackedVerified();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(_RecordingProfileSession.new),
        verifiedProfilesProvider.overrideWith(() => verified),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.requestInBackground(['x']);
    expect(verified.tracked, isEmpty);
    cache.requestLinked(['x']);
    expect(verified.tracked, ['x']);
  });

  test(
    'a link to a profile a background lookup cached tracks its verified name '
    'without reading kind 0 again',
    () async {
      final key = 'd' * 64;
      final verified = _TrackedVerified();
      final session = _RecordingProfileSession(
        result: Future.value([
          _profileEvent(id: 'p', pubkey: key, createdAt: 1, name: 'Self'),
        ]),
      );
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(() => session),
          verifiedProfilesProvider.overrideWith(() => verified),
        ],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      cache.requestInBackground([key]);
      await _untilCached(container, key);
      expect(cache.state[key]?.displayName, 'Self');
      expect(verified.tracked, isEmpty);

      // The profile is current, but its verified name isn't tracked yet, so
      // a visible link still asks, and tracking starts.
      expect(cache.needsLinkedLookup(key), isFalse);
      expect(cache.needsLinkedRequest(key), isTrue);
      cache.requestLinked([key]);
      expect(verified.tracked, [key]);
      expect(cache.needsLinkedRequest(key), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(session.requestCount, 1);
    },
  );

  test('a name only a background read cached is tracked once someone sees '
      'it, without reading kind 0 again', () async {
    final looked = 'd' * 64;
    final admitted = 'e' * 64;
    final loaded = 'f' * 64;
    final verified = _TrackedVerified();
    final session = _RecordingProfileSession(
      results: [
        Future.value([
          _profileEvent(id: 'p', pubkey: looked, createdAt: 1, name: 'Seen'),
        ]),
        Future.value([
          _profileEvent(id: 'l', pubkey: loaded, createdAt: 1, name: 'L'),
        ]),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        verifiedProfilesProvider.overrideWith(() => verified),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.requestInBackground([looked]);
    await _untilCached(container, looked);
    expect(
      await cache.admit([
        _profileEvent(id: 'a', pubkey: admitted, createdAt: 1, name: 'A'),
      ]),
      isTrue,
    );
    expect(verified.tracked, isEmpty);
    expect(cache.needsSeenTracking(looked), isTrue);
    expect(cache.needsSeenTracking(admitted), isTrue);

    cache.trackSeen([looked, admitted, loaded]);
    expect(verified.tracked, unorderedEquals([looked, admitted]));
    expect(cache.needsSeenTracking(looked), isFalse);
    expect(cache.needsSeenTracking(admitted), isFalse);
    expect(session.requestCount, 1);

    // A key a foreground read loaded is tracked by it, never noted.
    await cache.preload([loaded]);
    expect(cache.needsSeenTracking(loaded), isFalse);
  });

  test('every name background reads cached stays marked for seen tracking, '
      'past the bound on absent answers', () async {
    String key(int i) => i.toRadixString(16).padLeft(64, '0');
    final verified = _TrackedVerified();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(_RecordingProfileSession.new),
        verifiedProfilesProvider.overrideWith(() => verified),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    for (var i = 0; i <= 1000; i++) {
      expect(
        await cache.admit([
          _profileEvent(id: 'p$i', pubkey: key(i), createdAt: 1, name: 'N$i'),
        ]),
        isTrue,
      );
    }
    expect(cache.state, hasLength(1001));
    // The oldest is still cached, so seeing it tracks its verified name.
    expect(cache.needsSeenTracking(key(0)), isTrue);
    expect(cache.needsLinkedRequest(key(0)), isTrue);
    cache.trackSeen([key(0)]);
    expect(verified.tracked, [key(0)]);
  });

  test('with no background read, a link to a cached profile tracks nothing '
      'more than main does', () {
    final key = 'd' * 64;
    final verified = _TrackedVerified();
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(_RecordingProfileSession.new),
        verifiedProfilesProvider.overrideWith(() => verified),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.put(UserProfile(pubkey: key, displayName: 'Cached'));
    expect(cache.needsLinkedRequest(key), isFalse);
    cache.requestLinked([key]);
    expect(verified.tracked, isEmpty);
  });

  test('a link to a key a background read found has no profile tracks its '
      'verified name', () async {
    final key = 'd' * 64;
    final verified = _TrackedVerified();
    final session = _RecordingProfileSession(
      result: Future.value(const <NostrEvent>[]),
    );
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => session),
        verifiedProfilesProvider.overrideWith(() => verified),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.requestInBackground([key]);
    await session.firstRequest.future;
    for (var i = 0; i < 50 && !cache.needsSeenTracking(key); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(cache.needsLinkedLookup(key), isFalse, reason: 'answered absent');
    expect(cache.needsLinkedRequest(key), isTrue);
    cache.requestLinked([key]);
    expect(verified.tracked, [key]);
    expect(session.requestCount, 1);
  });

  test('a repeated background ask never resends a failed lookup', () {
    fakeAsync((async) {
      final session = _CountingFailingSession();
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      final cache = container.read(userCacheProvider.notifier);
      cache.requestInBackground(['x']);
      async.elapse(const Duration(seconds: 1));
      // The lookup and its one retry.
      expect(session.requestCount, 2);
      cache.requestInBackground(['x']);
      async.elapse(const Duration(seconds: 1));
      expect(session.requestCount, 2);
      container.dispose();
    });
  });

  for (final soloFirst in [true, false]) {
    test(
      'a malformed linked name retries once with Solo first=$soloFirst',
      () async {
        final response = Completer<List<NostrEvent>>();
        final session = _RecordingProfileSession(
          results: [
            response.future,
            Future.value([
              _profileEvent(
                id: 'good',
                createdAt: 2,
                name: 'Fixed',
                pubkey: 'a',
              ),
            ]),
          ],
        );
        final container = ProviderContainer(
          overrides: [relaySessionProvider.overrideWith(() => session)],
        );
        addTearDown(container.dispose);
        final cache = container.read(userCacheProvider.notifier);
        const keys = ['a', 'b'];
        if (!soloFirst) {
          cache.requestLinked(keys);
          await session.firstRequest.future;
        }
        final result = cache.unverifiedQueueNames(keys);
        if (soloFirst) cache.requestLinked(keys);
        response.complete([
          const NostrEvent(
            id: 'bad',
            pubkey: 'a',
            createdAt: 1,
            kind: 0,
            tags: [],
            content: '{"name":7}',
            sig: 'sig',
          ),
          _profileEvent(id: 'peer', createdAt: 1, name: 'Peer', pubkey: 'b'),
        ]);
        expect(await result, {'a'});
        await session.secondRequest.future.timeout(const Duration(seconds: 3));
        expect(session.requestedFilter?.authors, ['a']);
        await cache.preload(['a']);
        expect(cache.state['a']?.displayName, 'Fixed');
        expect(cache.state['b']?.displayName, 'Peer');
        expect(session.requestCount, 2);
      },
    );
  }

  test('a malformed admitted profile leaves its peers stored', () async {
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(_RecordingProfileSession.new),
      ],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    expect(
      await cache.admit([
        const NostrEvent(
          id: 'bad',
          pubkey: 'bad',
          createdAt: 1,
          kind: 0,
          tags: [],
          content: '{"name":7}',
          sig: 'sig',
        ),
        _profileEvent(id: 'y', pubkey: 'y', createdAt: 1, name: 'Y'),
      ]),
      isTrue,
    );
    expect(cache.state['y']?.displayName, 'Y');
    expect(cache.state.containsKey('bad'), isFalse);
  });

  test('admitted profiles are stored and never asked for', () async {
    final session = _RecordingProfileSession();
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);

    expect(
      await cache.admit([
        _profileEvent(id: 'x', pubkey: 'x', createdAt: 1, name: 'X'),
      ]),
      isTrue,
    );
    expect(cache.state['x']?.displayName, 'X');
    cache.requestInBackground(['x']);
    cache.requestLinked(['x']);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(session.requestCount, 0);
  });

  test('a link joining a pending preload is retried after reconnect', () async {
    final firstBatch = Completer<List<NostrEvent>>();
    final liveRetry = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(
      results: [
        firstBatch.future,
        liveRetry.future,
        Future.value([
          _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
        ]),
      ],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    final preload = cache.preload(['a']);
    await session.firstRequest.future;

    // The link shares the batch on the wire instead of asking again.
    expect(cache.needsLinkedLookup('a'), isTrue);
    cache.requestLinked(['a']);
    expect(cache.needsLinkedLookup('a'), isFalse);
    expect(session.requestCount, 1);

    firstBatch.completeError('offline');
    expect(await preload, isFalse);
    // The failed lookup is asked once more on the live connection.
    await session.secondRequest.future;
    liveRetry.completeError('offline');
    await pumpEventQueue();
    // Rebuilds on the same connection don't resend it again.
    expect(cache.needsLinkedLookup('a'), isFalse);
    cache.requestLinked(['a']);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(session.requestCount, 2);
    session.setStatus(SessionStatus.disconnected);
    session.setStatus(SessionStatus.connected);
    // The retry rides the next coalesced batch.
    await session.thirdRequest.future;
    expect(session.requestedFilter?.authors, ['a']);

    expect(await cache.preload(['a']), isTrue);
    expect(session.requestCount, 3);
    expect(cache.state.keys, contains('a'));
  });

  test('a failed link lookup is asked once more while connected', () async {
    final first = Completer<List<NostrEvent>>();
    final retry = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(
      results: [
        first.future,
        retry.future,
        Future.value([
          _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
        ]),
      ],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.requestLinked(['a']);
    await session.firstRequest.future;
    first.completeError('timeout');
    await session.secondRequest.future;
    expect(session.requestedFilter?.authors, ['a']);

    // The retry failed too, so nothing more is sent until a reconnect.
    retry.completeError('timeout');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    cache.requestLinked(['a']);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(session.requestCount, 2);
    session.setStatus(SessionStatus.disconnected);
    session.setStatus(SessionStatus.connected);
    expect(await cache.preload(['a']), isTrue);
    expect(session.requestCount, 3);
    expect(cache.state.keys, contains('a'));
  });

  test(
    'a live retry asks only the keys a failed flight left unanswered',
    () async {
      final failed = Completer<List<NostrEvent>>();
      final session = _RecordingProfileSession(
        results: [Future.value(const []), failed.future],
      );
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      cache.requestLinked([for (var i = 0; i <= 1000; i++) 'k$i']);
      await session.secondRequest.future;
      expect(session.requestedFilter?.authors, ['k1000']);

      // The first page answered with no profiles; only the last key failed.
      failed.completeError('timeout');
      await session.thirdRequest.future;
      expect(session.requestedFilter?.authors, ['k1000']);
    },
  );

  test(
    'a large link lookup that fails twice asks no key a third time',
    () async {
      final first = Completer<List<NostrEvent>>();
      final second = Completer<List<NostrEvent>>();
      final session = _RecordingProfileSession(
        results: [first.future, second.future],
      );
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      // One more key than the links hold, so the oldest is no longer linked.
      cache.requestLinked([for (var i = 0; i <= 1000; i++) 'k$i']);
      await session.firstRequest.future;

      first.completeError('timeout');
      await session.secondRequest.future;
      expect(session.requestedFilter?.authors?.first, 'k1');
      // A preload queued behind the retry rides the next batch alone.
      final later = cache.preload(['z']);
      second.completeError('timeout');
      expect(await later, isTrue);
      expect(session.requestCount, 3);
      expect(session.requestedFilter?.authors, ['z']);
    },
  );

  for (final (name, failure) in [
    (
      'a refused link lookup',
      RelayClosedException(RelayCall.history, 'blocked: not allowed'),
    ),
    (
      'a link lookup past the server deadline',
      RelayClosedException(RelayCall.history, 'error: query timed out'),
    ),
  ]) {
    test('$name is not asked again while connected', () async {
      final first = Completer<List<NostrEvent>>();
      final session = _RecordingProfileSession(results: [first.future]);
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      cache.requestLinked(['a']);
      await session.firstRequest.future;
      final later = cache.preload(['z']);
      first.completeError(failure);
      expect(await later, isTrue);
      expect(session.requestCount, 2);
      expect(session.requestedFilter?.authors, ['z']);
    });
  }

  test('a failed preload is left to its caller to ask again', () async {
    final first = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(results: [first.future]);
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    final loaded = cache.preload(['a']);
    await session.firstRequest.future;
    final later = cache.preload(['z']);
    first.completeError('timeout');
    expect(await loaded, isFalse);
    expect(await later, isTrue);
    expect(session.requestCount, 2);
    expect(session.requestedFilter?.authors, ['z']);
  });

  test('a reconnect during a failing link lookup retries after it', () async {
    final firstBatch = Completer<List<NostrEvent>>();
    final session = _RecordingProfileSession(
      results: [
        firstBatch.future,
        Future.value([
          _profileEvent(id: 'a', pubkey: 'a', createdAt: 1, name: 'A'),
        ]),
      ],
    );
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);
    cache.requestLinked(['a']);
    await session.firstRequest.future;

    // The relay reconnects before the old request gives up.
    session.setStatus(SessionStatus.reconnecting);
    session.setStatus(SessionStatus.connected);
    expect(session.requestCount, 1);
    firstBatch.completeError('socket replaced');

    await session.secondRequest.future;
    expect(session.requestCount, 2);
    expect(session.requestedFilter?.authors, ['a']);
    expect(await cache.preload(['a']), isTrue);
    expect(cache.state.keys, contains('a'));
  });

  test(
    'refresh verifies real OA batch while allowing main-isolate timers',
    () async {
      final owner = nostr.Keys.generate();
      final agents = List.generate(16, (_) => nostr.Keys.generate());
      final events = [
        for (final agent in agents)
          _profileEvent(
            id: agent.public,
            pubkey: agent.public,
            createdAt: 1,
            name: 'Synthetic',
            tags: [_authTag(owner, agent.public)],
          ),
      ];
      var timerRanBeforeParsingCompleted = false;
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(
            () => _RecordingProfileSession(result: Future.value(events)),
          ),
          profileEventBatchParserProvider.overrideWithValue((events) async {
            var timerRan = false;
            final timer = Timer(Duration.zero, () => timerRan = true);
            final parsed = await parseProfileEventBatch(events);
            timerRanBeforeParsingCompleted = timerRan;
            timer.cancel();
            return parsed;
          }),
        ],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      expect(await cache.refresh(agents.map((a) => a.public).toList()), isTrue);
      expect(timerRanBeforeParsingCompleted, isTrue);
      for (final agent in agents) {
        expect(cache.state[agent.public]?.ownerPubkey, owner.public);
      }
    },
  );

  test('same-second profile tie keeps the lowest event id', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final cache = container.read(userCacheProvider.notifier);

    cache.cacheProfileEvent(
      _profileEvent(id: 'b', createdAt: 1, name: 'Larger ID'),
    );
    cache.cacheProfileEvent(
      _profileEvent(id: 'a', createdAt: 1, name: 'Lower ID'),
    );
    cache.cacheProfileEvent(
      _profileEvent(id: 'c', createdAt: 1, name: 'Later Larger ID'),
    );

    expect(cache.state['agent']?.displayName, 'Lower ID');
  });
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

/// Records the keys whose verified names are tracked.
class _TrackedVerified extends VerifiedProfilesNotifier {
  final tracked = <String>[];

  @override
  Map<String, VerifiedProfile> build() => {};

  @override
  void track(Iterable<String> pubkeys) => tracked.addAll(pubkeys);

  @override
  bool needsTracking(String pubkey) => !tracked.contains(pubkey);
}

NostrEvent _profileEvent({
  required String id,
  required int createdAt,
  required String name,
  String pubkey = 'agent',
  List<List<String>> tags = const [],
  int kind = 0,
}) => NostrEvent(
  id: id,
  pubkey: pubkey,
  createdAt: createdAt,
  kind: kind,
  tags: tags,
  content: jsonEncode({'name': name}),
  sig: 'sig',
);

List<String> _authTag(nostr.Keys owner, String agentPubkey) {
  final digest = SHA256Digest().process(
    Uint8List.fromList(
      utf8.encode('nostr:agent-auth:${agentPubkey.toLowerCase()}:'),
    ),
  );
  final message = digest
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  final signature = nostr.Schnorr.sign(
    secretKey: owner.secret,
    message: message,
  );
  return ['auth', owner.public, '', signature];
}

class _RecordingProfileSession extends RelaySessionNotifier {
  _RecordingProfileSession({
    Future<List<NostrEvent>>? result,
    List<Future<List<NostrEvent>>>? results,
  }) : _results = [...?results, ?result];

  final List<Future<List<NostrEvent>>> _results;
  NostrFilter? requestedFilter;
  int requestCount = 0;
  final firstRequest = Completer<void>();
  final secondRequest = Completer<void>();
  final thirdRequest = Completer<void>();

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    requestCount++;
    requestedFilter = filter;
    if (!firstRequest.isCompleted) firstRequest.complete();
    if (requestCount == 2) secondRequest.complete();
    if (requestCount == 3) thirdRequest.complete();
    return _results.isEmpty ? const [] : _results.removeAt(0);
  }

  void setStatus(SessionStatus status) => state = SessionState(status: status);
}

class _CountingFailingSession extends RelaySessionNotifier {
  int requestCount = 0;

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) {
    requestCount++;
    return Future.error('profile unavailable');
  }
}

class _FailingProfileSession extends RelaySessionNotifier {
  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) => Future.error('profile unavailable');
}
