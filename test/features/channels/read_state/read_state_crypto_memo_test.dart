import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:buzz/shared/crypto/nip44.dart';
import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_manager.dart';
import 'package:buzz/shared/read_state/read_state_storage.dart';
import 'package:buzz/shared/read_state/thread_follows_format.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../../helpers/signed_event.dart';

const _relayUrl = 'https://relay.example';

/// A crypto whose cipher work is counted: [decrypts] is how many times the
/// real NIP-44 decrypt ran.
class _CountingCrypto {
  _CountingCrypto(
    nostr.Keys keys, {
    int? maxRetainedLength,
    int minOffIsolateLength = ReadStateCrypto.defaultMinOffIsolateLength,
  }) {
    final key = _key(keys);
    crypto = ReadStateCrypto.forTesting(
      key,
      decrypt: (conversationKey, ciphertext) {
        decrypts++;
        return nip44Decrypt(conversationKey, ciphertext);
      },
      maxRetainedLength:
          maxRetainedLength ?? ReadStateCrypto.defaultMaxRetainedLength,
      minOffIsolateLength: minOffIsolateLength,
    );
  }

  late final ReadStateCrypto crypto;
  int decrypts = 0;
}

void main() {
  late nostr.Keys keys;
  setUp(() => keys = nostr.Keys.generate());

  group('ReadStateCrypto memo', () {
    test('decrypting the same ciphertext twice runs the cipher once', () {
      final counting = _CountingCrypto(keys);
      // Another device's blob: this instance never encrypted it.
      final foreign = ReadStateCrypto.forTesting(_key(keys)).encrypt('{"a":1}');

      expect(counting.crypto.decrypt(foreign), '{"a":1}');
      expect(counting.crypto.decrypt(foreign), '{"a":1}');
      expect(counting.decrypts, 1);
    });

    test('decrypting a ciphertext it produced runs the cipher zero times', () {
      final counting = _CountingCrypto(keys);
      final ciphertext = counting.crypto.encrypt('{"own":2}');

      expect(counting.crypto.decrypt(ciphertext), '{"own":2}');
      expect(counting.decrypts, 0);
    });

    test('a failed decrypt throws every time and is not memoized', () {
      final counting = _CountingCrypto(keys);
      final ciphertext = counting.crypto.encrypt('{"own":2}');
      // Flip the last base64 characters: the MAC no longer matches.
      final tampered = '${ciphertext.substring(0, ciphertext.length - 4)}AAAA';

      expect(() => counting.crypto.decrypt(tampered), throwsA(anything));
      expect(() => counting.crypto.decrypt(tampered), throwsA(anything));
      expect(counting.decrypts, 2);
    });

    test('the bound evicts the oldest entries and caps retained memory', () {
      const bound = 3000;
      final counting = _CountingCrypto(keys, maxRetainedLength: bound);
      final plain = 'x' * 400;
      final ciphertexts = <String>[
        for (var i = 0; i < 20; i++) counting.crypto.encrypt('$i$plain'),
      ];

      expect(counting.crypto.retainedLength, lessThanOrEqualTo(bound));
      expect(counting.crypto.retainedLength, greaterThan(0));

      // Newest is retained, oldest was evicted and decrypts again.
      counting.crypto.decrypt(ciphertexts.last);
      expect(counting.decrypts, 0);
      expect(counting.crypto.decrypt(ciphertexts.first), '0$plain');
      expect(counting.decrypts, 1);
      expect(counting.crypto.retainedLength, lessThanOrEqualTo(bound));
    });

    test('replaying 27 full slots twice decrypts each slot once', () {
      // A measured account: 27 slots near the 40 KiB plaintext budget, all
      // replayed on every resume. Their total (about 2.6M code units) is
      // more than an oldest-first memo of 2M can hold, which made every
      // replay miss.
      final counting = _CountingCrypto(keys);
      final otherDevice = ReadStateCrypto.forTesting(_key(keys));
      final slots = <String>[
        for (var i = 0; i < 27; i++)
          otherDevice.encrypt('$i${'z' * (readStatePlaintextBytes - 8)}'),
      ];

      for (var pass = 0; pass < 2; pass++) {
        for (final ciphertext in slots) {
          counting.crypto.decrypt(ciphertext);
        }
      }
      expect(counting.decrypts, slots.length);
    });

    test('a hit keeps an entry ahead of unused ones for eviction', () {
      const bound = 3000;
      final counting = _CountingCrypto(keys, maxRetainedLength: bound);
      final plain = 'x' * 400;
      final live = counting.crypto.encrypt('live$plain');
      // Our own superseded blobs: each publish adds one and never reads it.
      for (var i = 0; i < 20; i++) {
        counting.crypto.encrypt('$i$plain');
        expect(counting.crypto.decrypt(live), 'live$plain');
      }
      expect(counting.decrypts, 0);
    });

    test('a blob larger than the whole bound is not retained', () {
      final counting = _CountingCrypto(keys, maxRetainedLength: 100);
      final ciphertext = counting.crypto.encrypt('y' * 200);

      expect(counting.crypto.retainedLength, 0);
      expect(counting.crypto.decrypt(ciphertext), 'y' * 200);
      expect(counting.decrypts, 1);
    });
  });

  group('ReadStateCrypto blob memo', () {
    NostrEvent slot(ReadStateCrypto writer, int i) => NostrEvent(
      id: 'slot-$i',
      pubkey: keys.public,
      createdAt: 1700000000,
      kind: EventKind.readState,
      tags: [
        ['d', '${readStateDTagPrefix}slot$i'],
        ['t', 'read-state'],
      ],
      content: writer.encrypt(
        jsonEncode(
          ReadStateBlob(
            clientId: 'device-$i',
            contexts: {'channel-$i': 10 + i},
          ).toJson(),
        ),
      ),
      sig: 'sig',
    );

    test('a replayed slot parses once and shares its immutable blob', () {
      final crypto = ReadStateCrypto.forTesting(_key(keys));
      final event = slot(ReadStateCrypto.forTesting(_key(keys)), 0);
      var parses = 0;
      ReadStateBlob? counted(
        String ciphertext,
        int version,
        ReadStateBlob? Function() parse,
      ) => crypto.memoBlob(ciphertext, version, () {
        parses++;
        return parse();
      });
      DecodedReadStateEvent? decode() => decodeReadStateEvent(
        event,
        pubkey: keys.public,
        decrypt: crypto.decrypt,
        blobMemo: counted,
      );

      final first = decode()!;
      final second = decode()!;
      expect(parses, 1);
      expect(identical(first.blob, second.blob), isTrue);
      expect(first.blob.contexts, {'channel-0': 10});
      expect(() => first.blob.contexts['x'] = 1, throwsUnsupportedError);
    });

    test('a parse lives and evicts with its plaintext', () {
      final writer = ReadStateCrypto.forTesting(_key(keys));
      final events = [for (var i = 0; i < 3; i++) slot(writer, i)];
      final bounded = ReadStateCrypto.forTesting(
        _key(keys),
        // Room for one ciphertext and its shorter plaintext, not two.
        maxRetainedLength: events.first.content.length * 2,
      );
      for (final event in events) {
        decodeReadStateEvent(
          event,
          pubkey: keys.public,
          decrypt: bounded.decrypt,
          blobMemo: bounded.memoBlob,
        );
      }
      expect(bounded.retainedBlobs, 1);

      // A ciphertext whose plaintext is not retained keeps no parse.
      final tiny = ReadStateCrypto.forTesting(
        _key(keys),
        maxRetainedLength: 10,
      );
      decodeReadStateEvent(
        events.first,
        pubkey: keys.public,
        decrypt: tiny.decrypt,
        blobMemo: tiny.memoBlob,
      );
      expect(tiny.retainedBlobs, 0);
    });

    test('a resume replay of the same slots keeps the merged result', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final crypto = ReadStateCrypto.forTesting(_key(keys));
      final writer = ReadStateCrypto.forTesting(_key(keys));
      final session = _CapturingRelaySession()
        ..history = [for (var i = 0; i < 3; i++) slot(writer, i)];
      Future<Map<String, int>> merge() async {
        final manager = ReadStateManager(
          pubkey: keys.public,
          relayUrl: _relayUrl,
          prefs: prefs,
          crypto: crypto,
          relaySession: session,
          signedEventRelay: _RecordingSignedEventRelay(),
          remoteEnabled: true,
          onChanged: () {},
        );
        await manager.initialize();
        final contexts = Map.of(manager.effectiveContexts);
        manager.dispose(flushPending: false);
        return contexts;
      }

      final first = await merge();
      expect(crypto.retainedBlobs, 3);
      expect(await merge(), first);
      expect(first, {'channel-0': 10, 'channel-1': 11, 'channel-2': 12});
    });
  });

  group('ReadStateManager decrypt work', () {
    test(
      'a cold-start snapshot decrypts off the calling isolate, keeps a '
      'live mark that lands meanwhile, and still refuses a bad slot',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        // Counts only decrypts on this isolate: a worker bumps its own copy.
        final counting = _CountingCrypto(keys, minOffIsolateLength: 0);
        final otherDevice = ReadStateCrypto.forTesting(_key(keys));
        NostrEvent slot(String content, int i) => NostrEvent(
          id: '$i'.padLeft(64, '0'),
          pubkey: keys.public,
          createdAt: 1700000000 + i,
          kind: EventKind.readState,
          tags: [
            ['d', '${readStateDTagPrefix}slot$i'],
            ['t', 'read-state'],
          ],
          content: content,
          sig: 'sig',
        );
        String blob(int i, Map<String, int> contexts) => otherDevice.encrypt(
          jsonEncode(
            ReadStateBlob(clientId: 'device-$i', contexts: contexts).toJson(),
          ),
        );
        final good = blob(0, {'channel-0': 10});
        // The unread record and a follow coordinate take the same hop.
        NostrEvent tagged(int i, String d, String t, String plaintext) =>
            NostrEvent(
              id: '$i'.padLeft(64, '0'),
              pubkey: keys.public,
              createdAt: 1700000000 + i,
              kind: EventKind.readState,
              tags: [
                ['d', d],
                ['t', t],
              ],
              content: otherDevice.encrypt(plaintext),
              sig: 'sig',
            );
        final followKey = threadFollowKey('channel-f', 'f' * 64);
        final session = _CapturingRelaySession()
          ..history = [
            slot(good, 0),
            slot(blob(1, {'channel-1': 11}), 1),
            // Flipped MAC: never decrypts.
            slot('${good.substring(0, good.length - 4)}AAAA', 2),
            tagged(
              4,
              '$readStateUnreadDTagPrefix${'4' * 32}',
              readStateUnreadTag,
              jsonEncode(
                ReadStateBlob(
                  clientId: 'device-4',
                  contexts: const {},
                  version: 2,
                ).toJson(),
              ),
            ),
            tagged(
              5,
              '$threadFollowsDTagPrefix${'5' * 32}',
              threadFollowsTag,
              ThreadFollowsBlob(
                clientId: 'device-5',
                entries: {
                  followKey: {'follow': true, 'at': 5},
                },
              ).encode(),
            ),
          ];
        final manager = ReadStateManager(
          pubkey: keys.public,
          relayUrl: _relayUrl,
          prefs: prefs,
          crypto: counting.crypto,
          relaySession: session,
          signedEventRelay: _RecordingSignedEventRelay(),
          remoteEnabled: true,
          onChanged: () {},
        );
        addTearDown(() => manager.dispose(flushPending: false));

        final prior = debugRunReadStateDecrypts;
        addTearDown(() => debugRunReadStateDecrypts = prior);
        final hopStarted = Completer<void>();
        final release = Completer<void>();
        debugRunReadStateDecrypts = (decrypts) async {
          hopStarted.complete();
          await release.future;
          return Isolate.run(decrypts);
        };

        final initialized = manager.initialize();
        await Future.any([hopStarted.future, initialized]);
        expect(hopStarted.isCompleted, isTrue, reason: 'decrypts off-isolate');
        // A peer's mark arrives live while the snapshot is still decrypting.
        session.onEvent!(
          signedBy(keys, slot(blob(3, {'channel-live': 30}), 3)),
        );
        expect(manager.getEffectiveTimestamp('channel-live'), 30);
        final liveDecrypts = counting.decrypts;
        release.complete();
        await initialized;

        expect(manager.effectiveContexts, {
          'channel-0': 10,
          'channel-1': 11,
          'channel-live': 30,
        });
        expect(manager.threadFollows[followKey]?.follow, isTrue);
        expect(manager.syncError, isNull);
        // Only the bad slot is retried here, so it still fails every time;
        // the unread and follow slots were served from the memo too.
        expect(counting.decrypts - liveDecrypts, 1);
        expect(
          () => counting.crypto.decrypt(session.history[2].content),
          throwsA(anything),
        );
      },
    );

    // A regression guard for the fence after the hop, not a base failure.
    for (final leave in ['dispose', 'switch community']) {
      test('a $leave during the decrypt hop drops the snapshot', () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final otherDevice = ReadStateCrypto.forTesting(_key(keys));
        final session = _CapturingRelaySession()
          ..history = [
            NostrEvent(
              id: '0' * 64,
              pubkey: keys.public,
              createdAt: 1700000000,
              kind: EventKind.readState,
              tags: [
                ['d', '${readStateDTagPrefix}slot0'],
                ['t', 'read-state'],
              ],
              content: otherDevice.encrypt(
                jsonEncode(
                  ReadStateBlob(
                    clientId: 'device-0',
                    contexts: {'channel-0': 10},
                  ).toJson(),
                ),
              ),
              sig: 'sig',
            ),
          ];
        final manager = ReadStateManager(
          pubkey: keys.public,
          relayUrl: _relayUrl,
          prefs: prefs,
          crypto: ReadStateCrypto.forTesting(
            _key(keys),
            minOffIsolateLength: 0,
          ),
          relaySession: session,
          signedEventRelay: _RecordingSignedEventRelay(),
          remoteEnabled: true,
          onChanged: () {},
        );
        addTearDown(() => manager.dispose(flushPending: false));
        final prior = debugRunReadStateDecrypts;
        addTearDown(() => debugRunReadStateDecrypts = prior);
        final hopStarted = Completer<void>();
        final release = Completer<void>();
        debugRunReadStateDecrypts = (decrypts) async {
          hopStarted.complete();
          await release.future;
          return decrypts();
        };

        final initialized = manager.initialize();
        await hopStarted.future;
        if (leave == 'dispose') {
          manager.dispose(flushPending: false);
        } else {
          session.debugRelayUrl = 'https://other.example';
        }
        release.complete();
        await initialized;

        expect(manager.effectiveContexts, isEmpty);
      });
    }

    group('a snapshot larger than the memo', () {
      late _CountingCrypto counting;
      late _CapturingRelaySession session;
      late _RecordingSignedEventRelay relay;
      late ReadStateManager manager;
      late ReadStateCrypto otherDevice;
      // Decrypts the hop ran, in place; the rest ran on the calling isolate.
      var hopDecrypts = 0;
      int uiDecrypts() => counting.decrypts - hopDecrypts;

      NostrEvent slot(int i) => NostrEvent(
        id: '$i'.padLeft(64, '0'),
        pubkey: keys.public,
        createdAt: 1700000000 + i,
        kind: EventKind.readState,
        tags: [
          ['d', '${readStateDTagPrefix}slot$i'],
          ['t', 'read-state'],
        ],
        content: otherDevice.encrypt(
          jsonEncode(
            ReadStateBlob(
              clientId: 'device-$i',
              contexts: {
                for (var c = 0; c < 50; c++) 'channel-$i-$c': 1700000000 + c,
              },
            ).toJson(),
          ),
        ),
        sig: 'sig',
      );

      int cost(NostrEvent event) =>
          event.content.length + otherDevice.decrypt(event.content).length;

      Future<void> start(List<NostrEvent> history, {required int bound}) async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        counting = _CountingCrypto(
          keys,
          maxRetainedLength: bound,
          minOffIsolateLength: 0,
        );
        session = _CapturingRelaySession()..history = history;
        relay = _RecordingSignedEventRelay();
        manager = ReadStateManager(
          pubkey: keys.public,
          relayUrl: _relayUrl,
          prefs: prefs,
          crypto: counting.crypto,
          relaySession: session,
          signedEventRelay: relay,
          remoteEnabled: true,
          onChanged: () {},
        );
        addTearDown(() => manager.dispose(flushPending: false));
        hopDecrypts = 0;
        final prior = debugRunReadStateDecrypts;
        addTearDown(() => debugRunReadStateDecrypts = prior);
        debugRunReadStateDecrypts = (decrypts) async {
          final before = counting.decrypts;
          final plaintexts = decrypts();
          hopDecrypts += counting.decrypts - before;
          return plaintexts;
        };
      }

      setUp(() => otherDevice = ReadStateCrypto.forTesting(_key(keys)));

      test('a cold start decrypts nothing on the calling isolate', () async {
        final followKey = threadFollowKey('channel-f', 'f' * 64);
        final follow = NostrEvent(
          id: 'f' * 64,
          pubkey: keys.public,
          createdAt: 1700000000,
          kind: EventKind.readState,
          tags: [
            ['d', '$threadFollowsDTagPrefix${'f' * 32}'],
            ['t', threadFollowsTag],
          ],
          content: otherDevice.encrypt(
            ThreadFollowsBlob(
              clientId: 'device-f',
              entries: {
                followKey: {'follow': true, 'at': 5},
              },
            ).encode(),
          ),
          sig: 'sig',
        );
        final history = [follow, for (var i = 0; i < 8; i++) slot(i)];
        // Holds all but the last slot, so the first is evicted on insert.
        final bound = history
            .take(history.length - 1)
            .map(cost)
            .reduce((a, b) => a + b);
        await start(history, bound: bound);

        await manager.initialize();

        expect(uiDecrypts(), 0);
        expect(hopDecrypts, history.length);
        expect(manager.effectiveContexts, hasLength(8 * 50));
        expect(manager.threadFollows[followKey]?.follow, isTrue);
      });

      test('a publish whose snapshot crosses the bound decrypts nothing on '
          'the calling isolate', () async {
        final slots = [for (var i = 0; i < 8; i++) slot(i)];
        final bound = slots.take(7).map(cost).reduce((a, b) => a + b);
        await start(slots.take(7).toList(), bound: bound);
        await manager.initialize();
        expect(uiDecrypts(), 0);

        // An eighth slot appears; the pre-publish fetch crosses the bound.
        session.history = slots;
        manager.markContextRead('channel-a', 1800000000);
        await manager.flush();
        expect(relay.contents, isNotEmpty);
        expect(uiDecrypts(), 0);

        // Our own blob echoes back, so the next publish's coordinate checks
        // decode it alongside the others.
        session.history = [
          ...slots,
          for (var i = 0; i < relay.contents.length; i++)
            NostrEvent(
              id: 'own-$i',
              pubkey: keys.public,
              createdAt: 1800000000 + i,
              kind: EventKind.readState,
              tags: relay.tags[i],
              content: relay.contents[i],
              sig: 'sig',
            ),
        ];
        manager.markContextRead('channel-b', 1800000001);
        await manager.flush();
        expect(uiDecrypts(), 0);
        expect(manager.getEffectiveTimestamp('channel-7-0'), 1700000000);
      });
    });

    test('a sync that finds one new slot decrypts it in place', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final counting = _CountingCrypto(keys);
      final otherDevice = ReadStateCrypto.forTesting(_key(keys));
      NostrEvent slot(int i, Map<String, int> extra) => NostrEvent(
        id: '$i-${extra.length}'.padLeft(64, '0'),
        pubkey: keys.public,
        createdAt: 1700000000 + i + extra.length,
        kind: EventKind.readState,
        tags: [
          ['d', '${readStateDTagPrefix}slot$i'],
          ['t', 'read-state'],
        ],
        content: otherDevice.encrypt(
          jsonEncode(
            ReadStateBlob(
              clientId: 'device-$i',
              contexts: {
                for (var c = 0; c < 700; c++)
                  'channel-$i-$c'.padRight(40, 'x'): 1700000000 + c,
                ...extra,
              },
            ).toJson(),
          ),
        ),
        sig: 'sig',
      );
      final slots = [for (var i = 0; i < 4; i++) slot(i, const {})];
      const threshold = ReadStateCrypto.defaultMinOffIsolateLength;
      expect(slots.first.content.length, lessThan(threshold));
      expect(
        slots.fold<int>(0, (sum, e) => sum + e.content.length),
        greaterThan(threshold),
      );
      final session = _CapturingRelaySession()..history = slots;
      final manager = ReadStateManager(
        pubkey: keys.public,
        relayUrl: _relayUrl,
        prefs: prefs,
        crypto: counting.crypto,
        relaySession: session,
        signedEventRelay: _RecordingSignedEventRelay(),
        remoteEnabled: true,
        onChanged: () {},
      );
      addTearDown(() => manager.dispose(flushPending: false));
      var hops = 0;
      var hopDecrypts = 0;
      final prior = debugRunReadStateDecrypts;
      addTearDown(() => debugRunReadStateDecrypts = prior);
      debugRunReadStateDecrypts = (decrypts) async {
        hops++;
        final before = counting.decrypts;
        final plaintexts = decrypts();
        hopDecrypts += counting.decrypts - before;
        return plaintexts;
      };

      await manager.initialize();
      expect(hops, 1);
      expect(counting.decrypts - hopDecrypts, 0);
      expect(manager.effectiveContexts, hasLength(4 * 700));

      // Another device rewrites slot 0 with one more mark.
      session.history = [
        slot(0, const {'channel-new': 1700005000}),
        ...slots.skip(1),
      ];
      manager.markContextRead('channel-a', 1800000000);
      await manager.flush();
      expect(hops, 1);
      expect(counting.decrypts - hopDecrypts, 1);
      expect(manager.getEffectiveTimestamp('channel-new'), 1700005000);
    });

    test('echo and later pre-publish fetches do not re-decrypt', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final counting = _CountingCrypto(keys);
      final otherDevice = ReadStateCrypto.forTesting(_key(keys));
      final session = _CapturingRelaySession();
      final relay = _RecordingSignedEventRelay();
      final manager = ReadStateManager(
        pubkey: keys.public,
        relayUrl: _relayUrl,
        prefs: prefs,
        crypto: counting.crypto,
        relaySession: session,
        signedEventRelay: relay,
        remoteEnabled: true,
        onChanged: () {},
      );
      final slotId = ReadStateStorage(
        prefs,
      ).getOrCreateSlotId(keys.public, _relayUrl);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      NostrEvent event(String content, String id, int createdAt, String slot) =>
          NostrEvent(
            id: id,
            pubkey: keys.public,
            createdAt: createdAt,
            kind: EventKind.readState,
            tags: [
              ['d', '$readStateDTagPrefix$slot'],
              ['t', 'read-state'],
            ],
            content: content,
            sig: 'sig',
          );

      // Three blobs from other devices, stored before we ever publish.
      const foreignCount = 3;
      session.history = [
        for (var i = 0; i < foreignCount; i++)
          event(
            otherDevice.encrypt(
              jsonEncode(
                ReadStateBlob(
                  clientId: 'device-$i',
                  contexts: {'channel-$i': 10 + i},
                ).toJson(),
              ),
            ),
            'foreign-event-$i',
            now - 100 + i,
            'other-$i',
          ),
      ];
      await manager.initialize();
      expect(counting.decrypts, foreignCount);

      // Publish 1: its pre-fetch re-reads the foreign blobs.
      manager.markContextRead('channel-a', now);
      await manager.flush();
      expect(relay.contents, hasLength(1));
      expect(counting.decrypts, foreignCount);

      // The relay echoes our own blob on the live subscription.
      final echo = event(relay.contents.last, 'own-event-1', now + 1, slotId);
      session.onEvent!(echo);
      expect(counting.decrypts, foreignCount, reason: 'echo of our own blob');

      // Publish 2 and 3 pre-fetch the same events plus our own blobs.
      session.history = [...session.history, echo];
      manager.markContextRead('channel-b', now);
      await manager.flush();
      expect(relay.contents, hasLength(2));
      final echo2 = event(relay.contents.last, 'own-event-2', now + 2, slotId);
      session.history = [...session.history, echo2];
      manager.markContextRead('channel-c', now);
      await manager.flush();
      expect(relay.contents, hasLength(3));

      expect(
        counting.decrypts,
        foreignCount,
        reason: 'each ciphertext is decrypted at most once',
      );
      manager.dispose(flushPending: false);
    });
  });
}

class _CapturingRelaySession extends RelaySessionNotifier {
  List<NostrEvent> history = [];
  void Function(NostrEvent)? onEvent;

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async => history;

  @override
  Future<List<NostrEvent>> fetchReadStateSnapshot({
    Duration timeout = const Duration(seconds: 8),
  }) async => history;

  @override
  Future<void Function()> subscribeWithStatus(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
    required void Function(RelaySubscriptionStatus status) onStatusChanged,
    bool resumeSince = true,
  }) => subscribe(filter, onEvent, onClosed: onClosed);

  @override
  Future<void Function()> subscribe(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
  }) async {
    this.onEvent = onEvent;
    return () {};
  }
}

class _RecordingSignedEventRelay implements SignedEventRelay {
  final List<String> contents = [];
  final List<List<List<String>>> tags = [];

  @override
  String? get pubkey => null;

  @override
  Future<NostrEvent> submit({
    required int kind,
    required String content,
    required List<List<String>> tags,
    int? createdAt,
    void Function(NostrEvent event)? onSigned,
    Future<bool> Function()? mayPublish,
  }) async {
    contents.add(content);
    this.tags.add(tags);
    return NostrEvent(
      id: 'ack-${contents.length}',
      pubkey: '',
      createdAt: createdAt ?? 0,
      kind: kind,
      tags: tags,
      content: content,
      sig: '',
    );
  }
}

Uint8List _key(nostr.Keys keys) => getConversationKey(
  nostr.Nip19.decode(payload: keys.nsec).data,
  keys.public,
);
