import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_backoff.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_carryover.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_flags.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nostr/nostr.dart' as nostr;

import 'fake_buzz_v1_relay.dart';
import 'memory_activity_storage.dart';

// A BIP-340 test vector key, not anyone's account.
final _keys = nostr.Keys(
  'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
);
const _relayUrl = 'https://relay.example.org';
const _vectorsPath = 'test/shared/relay/buzz_v1/relay_unread_vectors.json';

/// The channel list, mutes and NIP-RS as a test sets them.
class _Source implements CarryoverSource {
  _Source({
    this.mutes = const {},
    this.channels = const [],
    this.contexts = const {'general': 5},
    this.overridden = const {},
  });

  Set<String>? mutes;
  List<CarryChannel> channels;
  Map<String, int> contexts;
  Set<String> overridden;
  @override
  bool confirmed = true;

  /// Whether the unread history is complete, and how often it was asked.
  bool historyComplete = true;
  int historyChecks = 0;

  /// How often the channel list was read, each a walk of every unread event
  /// on the device.
  int inputsReads = 0;

  @override
  bool get evidenceReady {
    historyChecks++;
    return historyComplete;
  }

  @override
  Set<String>? muted() => mutes;

  @override
  bool get storesNothing => contexts.isEmpty && overridden.isEmpty;

  @override
  CarryInputs inputs() {
    inputsReads++;
    return CarryInputs(
      contexts: contexts,
      overridden: overridden,
      channels: channels,
    );
  }
}

class _Fixed implements math.Random {
  _Fixed(this.value);

  final double value;

  @override
  double nextDouble() => value;

  @override
  bool nextBool() => true;

  @override
  int nextInt(int max) => 0;
}

const _allFlags = ActivityFlags(mutesMoved: true, carried: true);

typedef _Run = ({
  ActivityStore store,
  ActivityCarryover carryover,
  ValueNotifier<bool> settled,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBuzzV1Relay relay;
  late MemoryActivityFlagStorage flags;

  /// The saved record, as each start finds it.
  var storage = MemoryActivityStorage();
  final vectors =
      jsonDecode(File(_vectorsPath).readAsStringSync()) as Map<String, dynamic>;

  setUp(() async {
    storage = MemoryActivityStorage();
    flags = MemoryActivityFlagStorage();
    relay = FakeBuzzV1Relay(pubkey: _keys.public);
  });

  /// One start: a store over the saved record, waiting for its carryover as
  /// the app's does, and the carryover over it.
  _Run start(CarryoverSource source, {bool settled = true}) {
    final client = BuzzV1Client(
      relayOrigin: Uri.parse(_relayUrl),
      nsec: _keys.nsec,
      pubkey: _keys.public,
      http: RelayHttpQueryClient(client: relay.client),
    );
    final gate = ValueNotifier(settled);
    final store = ActivityStore(
      read: client.activity,
      write: client.readState,
      // Each start reads what the last one saved.
      storage: storage = MemoryActivityStorage(storage.saved),
      flags: flags,
      gates: [gate],
      random: _Fixed(0),
    );
    final carryover = ActivityCarryover(
      store: store,
      source: source,
      settled: gate,
      random: _Fixed(0.5),
    );
    addTearDown(() {
      carryover.dispose();
      store.dispose();
      gate.dispose();
    });
    return (store: store, carryover: carryover, settled: gate);
  }

  /// The binding's triggers: a list read, then the carryover.
  Future<void> trigger(_Run run) async {
    await run.store.sync();
    await run.carryover.run();
  }

  void flush(FakeAsync async, _Run run) {
    unawaited(trigger(run));
    async.flushMicrotasks();
  }

  void wait(FakeAsync async, Duration time) {
    async.elapse(time);
    async.flushMicrotasks();
  }

  /// Every intent the relay was sent, answered or not, request by request.
  List<List<Object?>> posts() => [
    for (final request in relay.requests)
      if (request.method == 'POST')
        (jsonDecode(request.body) as Map)['intents'] as List,
  ];

  List<Object?> sent() => [for (final post in posts()) ...post];

  http.Response answer(List<String> outcomes) => http.Response(
    jsonEncode({
      'outcomes': [
        for (final outcome in outcomes) {'status': outcome},
      ],
      'rows': [],
    }),
    200,
  );

  Map<String, Object?> carry(String channel) => {
    'type': 'carry_unread',
    'target': {'channel_id': channel},
  };

  Map<String, Object?> mute(String channel, {bool muted = true}) => {
    'type': 'set_state',
    'target': {'channel_id': channel},
    'state': muted ? 'muted' : 'default',
  };

  Map<String, Object?> markThrough(String channel) => {
    'type': 'mark_through',
    'target': {'channel_id': channel},
    'message_id': hex('1'),
  };

  const unreadGeneral = CarryChannel(id: 'general', dm: false, rowUnread: true);

  test('the shared vectors are the file both apps vendor, unchanged', () {
    expect(
      sha256.convert(File(_vectorsPath).readAsBytesSync()).toString(),
      '97c2d5803471af096325ef47881e8048f3ca619e60b699d66ae140afeb19332c',
    );
  });

  // The file also holds the heal's vectors; the heal itself is parked.
  for (final vector in vectors['heal'] as List) {
    test(
      'shared heal vector ${(vector as Map)['name']}',
      () {},
      skip: 'heal is parked, follow-up 187-1',
    );
  }

  group('shared carry vectors', () {
    for (final vector in vectors['carry'] as List) {
      final name = (vector as Map)['name'];
      test(name, skip: _threadCarry(vector), () async {
        for (final row in vector['rows'] as List) {
          relay.put(Map<String, Object?>.from(row as Map));
        }
        final state = vector['state'] as Map;
        final overrides = (state['overrides'] as Map).cast<String, Map>();
        final frontiers = Map<String, int>.from(state['frontiers'] as Map);
        final channels = [
          for (final channel in vector['channels'] as List)
            channel as Map<String, dynamic>,
        ];
        final source = _Source(
          mutes: {
            for (final channel in channels)
              if (channel['muted'] == true) channel['id'] as String,
          },
          contexts: frontiers,
          // A synced channel unread, judged as NIP-RS judges it against the
          // read position.
          overridden: {
            for (final MapEntry(key: id, value: o) in overrides.entries)
              if (isOverrideActive(
                (s: o['set'] as int, c: o['clear'] as int, b: o['baseline']),
                frontiers[id] ?? 0,
                now: o['set'] as int,
              ))
                id,
          },
          channels: [
            for (final channel in channels)
              CarryChannel(
                id: channel['id'] as String,
                dm: channel['dm'] as bool,
                rowUnread: (channel['nip_rs'] as Map)['observed'] as int > 0,
                attention: (channel['nip_rs'] as Map)['attention'] as int > 0,
                forced:
                    (channel['nip_rs'] as Map)['manual'] != 'none' ||
                    (channel['nip_rs'] as Map)['marked'] as int > 0,
              ),
          ],
        );
        final run = start(source);
        await trigger(run);

        final mutes = vector['expect_mutes'] as List;
        final carries = vector['expect'] as List;
        expect(posts(), [
          if (mutes.isNotEmpty) mutes,
          if (carries.isNotEmpty) carries,
        ]);
        expect(run.store.carried, isTrue);
        expect(run.store.mutesMoved, isTrue);
      });
    }
  });

  test('marks wait for the carryover, which goes ahead of them: mutes, then '
      'carries, then the marks', () async {
    relay
      ..put(channelRow('general', at: 1, unread: true))
      ..put({...channelRow('quiet', at: 1), 'state': 'default'});
    final source = _Source(mutes: {'quiet'}, channels: [unreadGeneral]);
    final run = start(source);
    await run.store.sync();

    final marked = run.store.send([
      ReadIntent.markThrough('general', hex('1')),
    ]);
    await pumpEventQueue();
    expect(posts(), isEmpty, reason: 'nothing goes before the carryover');

    await run.carryover.run();
    expect(await marked, [IntentOutcome.applied]);
    expect(posts(), [
      [mute('quiet')],
      [carry('general')],
      [markThrough('general')],
    ]);
  });

  test('nothing runs until the list answered this start, NIP-RS settled, the '
      'mutes are known and the roster is confirmed', () async {
    relay.put(channelRow('general', at: 1, unread: true));
    final source = _Source(mutes: null, channels: [unreadGeneral])
      ..confirmed = false;
    final run = start(source, settled: false);

    await run.carryover.run();
    expect(relay.requests, isEmpty, reason: 'the list has not answered');
    await trigger(run);
    expect(posts(), isEmpty, reason: 'NIP-RS has not settled');

    run.settled.value = true;
    await run.carryover.run();
    expect(posts(), isEmpty, reason: 'the mutes are not known');

    source.mutes = {};
    await run.carryover.run();
    // Mutes move before the roster is confirmed; there were none to send.
    expect(run.store.mutesMoved, isTrue);
    expect(posts(), isEmpty, reason: 'the roster is not confirmed');
    expect(run.store.carried, isFalse);

    source.confirmed = true;
    await run.carryover.run();
    expect(posts(), [
      [carry('general')],
    ]);
    expect(run.store.carried, isTrue);
  });

  test('NIP-RS reloading after the mutes moved holds the carries until it '
      'settles again', () async {
    relay.put(channelRow('general', at: 1, unread: true));
    final source = _Source(channels: [unreadGeneral])..confirmed = false;
    final run = start(source);
    await trigger(run);
    await run.carryover.run();
    expect(run.store.mutesMoved, isTrue);

    // A reload shows nothing stored yet.
    run.settled.value = false;
    source
      ..confirmed = true
      ..contexts = {};
    await run.carryover.run();
    expect(posts(), isEmpty);
    expect(run.store.carried, isFalse);

    run.settled.value = true;
    source.contexts = {'general': 5};
    await run.carryover.run();
    expect(posts(), [
      [carry('general')],
    ]);
  });

  test('NIP-RS reloading while the mutes go out holds the carries', () async {
    relay
      ..put(channelRow('general', at: 1, unread: true))
      ..put(channelRow('news', at: 1));
    final source = _Source(mutes: {'news'}, channels: [unreadGeneral]);
    final run = start(source);
    await run.store.sync();
    final hold = relay.hold = Completer<void>();
    final pass = run.carryover.run();
    await pumpEventQueue();

    run.settled.value = false;
    source.contexts = {};
    relay.hold = null;
    hold.complete();
    await pass;
    expect(posts(), [
      [mute('news')],
    ]);
    expect(run.store.mutesMoved, isTrue);
    expect(run.store.carried, isFalse);

    run.settled.value = true;
    source.contexts = {'general': 5};
    await run.carryover.run();
    expect(posts().last, [carry('general')]);
  });

  test('an unknown outcome is sent again with the same operands; one that '
      'stays unknown backs off and leaves the marks held', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1, unread: true));
      final run = start(_Source(channels: [unreadGeneral]));
      unawaited(run.store.sync());
      async.flushMicrotasks();
      // Three attempts, each with the queue's own three resends, all unknown.
      for (var i = 0; i < 12; i++) {
        relay.queued.add(answer(['unknown']));
      }
      unawaited(run.carryover.run());
      async.flushMicrotasks();
      // The queue's resend waits: 0.5, 1 and 2 s per attempt.
      wait(async, const Duration(milliseconds: 10600));
      expect(sent(), everyElement(carry('general')));
      expect(sent(), hasLength(12));
      expect(run.store.carried, isFalse);

      List<IntentOutcome>? marked;
      run.store
          .send([ReadIntent.markThrough('general', hex('1'))])
          .then((outcomes) => marked = outcomes);
      wait(async, const Duration(milliseconds: 500));
      expect(marked, isNull);
      expect(sent(), hasLength(12));

      // The carryover's backoff passes, and the relay answers.
      wait(async, oneTimeBackoff(0, _Fixed(0.5)));
      expect(run.store.carried, isTrue);
      expect(marked, [IntentOutcome.applied]);
      expect(sent().last, markThrough('general'));
    });
  });

  test('a carry with a known outcome is not sent again after a backoff: '
      'only the unknown ones go, with the same operands', () {
    fakeAsync((async) {
      relay
        ..put(channelRow('general', at: 1, unread: true))
        ..put(channelRow('random', at: 1, unread: true));
      final source = _Source(
        channels: [
          unreadGeneral,
          const CarryChannel(id: 'random', dm: false, rowUnread: true),
        ],
        contexts: {'general': 5, 'random': 5},
      );
      final run = start(source);
      unawaited(run.store.sync());
      async.flushMicrotasks();
      // The first answer settles general; random stays unknown, pass after
      // pass, for a few minutes of backoff.
      relay.queued.add(answer(['applied', 'unknown']));
      for (var i = 0; i < 400; i++) {
        relay.queued.add(answer(['unknown']));
      }
      unawaited(run.carryover.run());
      async.flushMicrotasks();
      wait(async, const Duration(minutes: 2));
      expect(run.store.carried, isFalse);
      expect(relay.queued, isNotEmpty);
      final checks = source.historyChecks;

      // The relay recovers: random goes, from the list built once, and
      // general, already confirmed, never goes again. The list is built,
      // so the unread history going incomplete again doesn't hold it.
      relay.queued.clear();
      source.historyComplete = false;
      wait(async, const Duration(minutes: 6));
      expect(source.historyChecks, checks);
      expect(posts().last, [carry('random')]);
      expect(
        sent().where(
          (intent) => jsonEncode(intent) == jsonEncode(carry('general')),
        ),
        hasLength(1),
      );
      expect(source.inputsReads, 1);
      expect(run.store.carried, isTrue);
    });
  });

  test('after a backoff the mute step sends only what is still owed: a mute '
      'undone here meanwhile is dropped, one made meanwhile goes, and a '
      'known one never goes again', () {
    fakeAsync((async) {
      relay
        ..put(channelRow('quiet', at: 1))
        ..put(channelRow('news', at: 1));
      relay.put(channelRow('later', at: 1));
      final source = _Source(mutes: {'quiet', 'news', 'done'}, contexts: {});
      relay.put(channelRow('done', at: 1));
      final run = start(source);
      unawaited(run.store.sync());
      async.flushMicrotasks();
      // The first answer settles one mute; the rest stay unknown.
      relay.queued.add(answer(['unknown', 'unknown', 'applied']));
      for (var i = 0; i < 400; i++) {
        relay.queued.add(answer(['unknown', 'unknown']));
      }
      unawaited(run.carryover.run());
      async.flushMicrotasks();
      final first = posts().first.map(jsonEncode).toList();
      final settled = (posts().first.last as Map)['target'] as Map;
      wait(async, const Duration(minutes: 1));
      expect(run.store.mutesMoved, isFalse);
      expect(first, hasLength(3));

      // News is unmuted and later muted on this device during the backoff.
      source.mutes = {'quiet', 'done', 'later'}..remove('news');
      relay.queued.clear();
      final before = sent().length;
      wait(async, const Duration(minutes: 6));
      final after = [
        for (final intent in sent().skip(before)) jsonEncode(intent),
      ];
      expect(after, isNot(contains(jsonEncode(mute('news')))));
      expect(after, contains(jsonEncode(mute('later'))));
      final known = settled['channel_id'] as String;
      expect(after, isNot(contains(jsonEncode(mute(known)))));
      for (final owed in {'quiet', 'done'}.difference({known})) {
        expect(after, contains(jsonEncode(mute(owed))));
      }
      expect(run.store.mutesMoved, isTrue);
    });
  });

  test('a carried flag that fails to save keeps the marks held and sends no '
      'carry again; the save is tried again after a backoff', () {
    fakeAsync((async) {
      flags.failSaves = (value) => value.carried;
      relay.put(channelRow('general', at: 1, unread: true));
      final run = start(_Source(channels: [unreadGeneral]));
      flush(async, run);
      expect(posts(), [
        [carry('general')],
      ]);
      expect(flags.flags, const ActivityFlags(mutesMoved: true));
      expect(run.store.carried, isFalse);

      List<IntentOutcome>? marked;
      run.store
          .send([ReadIntent.markThrough('general', hex('1'))])
          .then((outcomes) => marked = outcomes);
      wait(async, const Duration(milliseconds: 500));
      expect(marked, isNull);

      // The write works the next time: nothing is carried again.
      flags.failSaves = null;
      wait(async, oneTimeBackoff(0, _Fixed(0.5)));
      expect(flags.flags, _allFlags);
      expect(run.store.carried, isTrue);
      expect(marked, [IntentOutcome.applied]);
      expect(posts(), [
        [carry('general')],
        [markThrough('general')],
      ]);
    });
  });

  test('a mutesMoved flag that fails to save holds the carries; the mutes '
      'are not sent again when the save is tried again', () {
    fakeAsync((async) {
      flags.failSaves = (value) => value.mutesMoved;
      relay
        ..put(channelRow('general', at: 1, unread: true))
        ..put(channelRow('quiet', at: 1));
      final run = start(_Source(mutes: {'quiet'}, channels: [unreadGeneral]));
      flush(async, run);
      expect(posts(), [
        [mute('quiet')],
      ]);
      expect(run.store.mutesMoved, isFalse);
      expect(flags.flags, const ActivityFlags());

      flags.failSaves = null;
      wait(async, oneTimeBackoff(0, _Fixed(0.5)));
      expect(posts(), [
        [mute('quiet')],
        [carry('general')],
      ]);
      expect(flags.flags, _allFlags);
      expect(run.store.carried, isTrue);
    });
  });

  test('while the unread history is incomplete, the evidence check reads '
      'only NIP-RS, never the channel list', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1, unread: true));
      final source = _Source(channels: [unreadGeneral])
        ..historyComplete = false;
      final run = start(source);
      flush(async, run);
      wait(async, const Duration(minutes: 3));
      expect(source.historyChecks, greaterThan(2));
      expect(source.inputsReads, 0);

      source.historyComplete = true;
      wait(async, const Duration(minutes: 5));
      expect(source.inputsReads, 1);
      expect(run.store.carried, isTrue);
    });
  });

  test('mutes that moved are not sent again by the next start, and the '
      'carryover runs from the saved list', () async {
    relay
      ..put(channelRow('general', at: 1, unread: true))
      ..put(channelRow('quiet', at: 1));
    final source = _Source(mutes: {'quiet'}, channels: [unreadGeneral])
      ..confirmed = false;
    // The first start moves the mutes, then quits before carrying.
    final early = start(source);
    await trigger(early);
    expect(early.store.mutesMoved, isTrue);
    expect(early.store.carried, isFalse);
    expect(posts(), [
      [mute('quiet')],
    ]);
    early.store.dispose();

    // The next start boots from the saved list, mutes moved, not carried.
    final saved = storage.saved!;
    expect(flags.flags, const ActivityFlags(mutesMoved: true));
    expect(saved.rows, hasLength(2));
    relay.requests.clear();
    source.confirmed = true;
    final next = start(source);
    await next.store.loaded;
    expect(next.store.state.rows, hasLength(2));
    await next.carryover.run();
    expect(relay.requests, isEmpty, reason: 'the list has not answered');
    await trigger(next);
    expect(relay.requests.first.url.queryParameters, contains('since'));
    expect(posts(), [
      [carry('general')],
    ]);
    expect(next.store.carried, isTrue);
  });

  test('a carryover saved in an earlier start lets marks go at once', () async {
    flags = MemoryActivityFlagStorage(
      const ActivityFlags(mutesMoved: true, carried: true),
    );
    relay.put(channelRow('general', at: 1, unread: true));
    final run = start(_Source(channels: [unreadGeneral]));
    await run.store.sync();
    expect(
      await run.store.send([ReadIntent.markThrough('general', hex('1'))]),
      [IntentOutcome.applied],
    );
    await run.carryover.run();
    expect(posts(), [
      [markThrough('general')],
    ]);
  });

  test('flags that can\'t be read run no carryover, as they may say it has '
      'run, and hold no marks', () async {
    flags = MemoryActivityFlagStorage(null);
    relay
      ..put(channelRow('general', at: 1, unread: true))
      ..put(channelRow('quiet', at: 1));
    final run = start(_Source(mutes: {'quiet'}, channels: [unreadGeneral]));
    await trigger(run);
    expect(relay.intents, isEmpty);
    expect(
      await run.store.send([ReadIntent.markThrough('general', hex('1'))]),
      [IntentOutcome.applied],
    );
    expect(posts(), [
      [markThrough('general')],
    ]);
    expect([run.store.mutesMoved, run.store.carried], [false, false]);
    expect(flags.saves, 0);
  });

  test('incomplete unread history holds the carryover, then after '
      '$carryEvidenceAttempts attempts it carries what it shows', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1, unread: true));
      final source = _Source(channels: [unreadGeneral])
        ..historyComplete = false;
      final run = start(source);
      flush(async, run);
      expect(posts(), isEmpty);
      expect(source.historyChecks, 1);
      // Each attempt backs off longer, up to 5 minutes.
      wait(async, const Duration(minutes: 20));
      expect(source.historyChecks, carryEvidenceAttempts);
      expect(posts(), [
        [carry('general')],
      ]);
      expect(run.store.carried, isTrue);
    });
  });

  test('with NIP-RS storing nothing, the carryover needs no history and '
      'carries nothing', () async {
    relay.put(channelRow('general', at: 1, unread: true));
    final source = _Source(channels: [unreadGeneral], contexts: {})
      ..historyComplete = false;
    final run = start(source);
    await trigger(run);
    // Nothing stored: unread only for lack of state, never carried.
    expect(posts(), isEmpty);
    expect(run.store.carried, isTrue);
  });

  test('access changing while a carry is held leaves the carryover open, and '
      'the next list answer carries again', () async {
    relay.put(channelRow('general', at: 1, unread: true));
    final run = start(_Source(channels: [unreadGeneral]));
    await run.store.sync();
    relay.hold = Completer<void>();
    unawaited(run.carryover.run());
    await pumpEventQueue();
    expect(posts(), hasLength(1));
    run.store.clear();
    relay.hold!.complete();
    relay.hold = null;
    await pumpEventQueue();
    expect(run.store.carried, isFalse);

    // The carry waits for the next list answer, then goes again.
    await run.store.sync();
    await pumpEventQueue();
    expect(run.store.carried, isTrue);
    expect(posts(), [
      [carry('general')],
      [carry('general')],
    ]);
  });

  test('a one-time step backs off from 2 s, doubling to 5 minutes, with '
      'jitter', () {
    Duration backoff(int failures, double random) =>
        oneTimeBackoff(failures, _Fixed(random));
    expect(backoff(0, 0), const Duration(seconds: 1));
    expect(backoff(0, 1), const Duration(seconds: 2));
    expect(backoff(1, 1), const Duration(seconds: 4));
    expect(backoff(30, 1), const Duration(minutes: 5));
    expect(backoff(30, 0), const Duration(seconds: 150));
  });
}

/// Why a shared carry vector is skipped: a channel the relay lists has
/// unread threads, so its outcome turns on thread carry. Null when it runs.
String? _threadCarry(Map<dynamic, dynamic> vector) {
  final listed = {
    for (final row in vector['rows'] as List) (row as Map)['channel_id'],
  };
  final threads = (vector['channels'] as List).any(
    (channel) =>
        listed.contains((channel as Map)['id']) &&
        (channel['threads'] as List).isNotEmpty,
  );
  return threads ? 'thread carry is follow-up 200-1' : null;
}
