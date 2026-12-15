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
import 'package:buzz/shared/relay/buzz_v1/activity_mute_follower.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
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

  @override
  bool get evidenceReady {
    historyChecks++;
    return historyComplete;
  }

  @override
  Set<String>? muted() => mutes;

  @override
  CarryInputs inputs() => CarryInputs(
    contexts: contexts,
    overridden: overridden,
    channels: channels,
  );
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
    debugSimulateProcessRestart();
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

  Map<String, Object?> carry(String channel, {String? root}) => {
    'type': 'carry_unread',
    'target': {'channel_id': channel, 'root_id': ?root},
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

  group('shared carry vectors', () {
    for (final vector in vectors['carry'] as List) {
      final name = (vector as Map)['name'];
      test(name, () async {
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
                unreadThreads: {
                  for (final thread in channel['threads'] as List)
                    (thread as Map)['root'] as String:
                        thread['unread_count'] as int,
                },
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

  test('the carries are worked out after NIP-RS settles, not from what it '
      'showed before', () async {
    relay.put(channelRow('general', at: 1, unread: true));
    final source = _Source(channels: [unreadGeneral]);
    final run = start(source, settled: false);
    await trigger(run);
    unawaited(run.carryover.run());
    await pumpEventQueue();

    // Settling NIP-RS reads general.
    source.channels = [];
    run.settled.value = true;
    await run.carryover.run();
    await pumpEventQueue();
    expect(posts(), isEmpty);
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
    debugSimulateProcessRestart();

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

  test('a thread the client lists unread is carried only when the relay '
      'lists it and it has a read position', () async {
    final listed = hex('a');
    final unlisted = hex('b');
    final unstored = hex('c');
    relay
      ..put(channelRow('general', at: 1))
      ..put(threadRow(listed, 'general', at: 1))
      ..put(threadRow(unstored, 'other', at: 1))
      ..put(channelRow('other', at: 1));
    final source = _Source(
      contexts: {'general': 5},
      channels: [
        CarryChannel(
          id: 'general',
          dm: false,
          unreadThreads: {listed: 2, unlisted: 1},
        ),
        CarryChannel(id: 'other', dm: false, unreadThreads: {unstored: 1}),
      ],
    );
    final run = start(source);
    await trigger(run);
    expect(posts(), [
      [carry('general', root: listed)],
    ]);
  });

  group('mute follower', () {
    ({ActivityStore store, ActivityMuteFollower follower}) follow(
      _Source source,
    ) {
      final run = start(source);
      final follower = ActivityMuteFollower(
        store: run.store,
        muted: source.muted,
        random: _Fixed(0.5),
      );
      addTearDown(follower.dispose);
      return (store: run.store, follower: follower);
    }

    test('after mutes moved, a mute or unmute here goes as set_state; one '
        'made before they moved waits for them', () async {
      relay.put(channelRow('general', at: 1));
      final source = _Source();
      final run = follow(source);
      await run.store.sync();

      source.mutes = {'general'};
      run.follower.follow();
      await pumpEventQueue();
      expect(posts(), isEmpty, reason: 'mutes have not moved');

      run.store.settleMutes();
      run.follower.follow();
      await pumpEventQueue();
      source.mutes = {};
      run.follower.follow();
      await pumpEventQueue();
      expect(posts(), [
        [mute('general')],
        [mute('general', muted: false)],
      ]);
    });

    test('a mute whose send came back unknown is sent again with its current '
        'state, even after it was changed back', () {
      fakeAsync((async) {
        relay.put(channelRow('general', at: 1));
        final source = _Source();
        final run = follow(source);
        unawaited(run.store.sync());
        run.store.settleMutes();
        async.flushMicrotasks();

        // Every send of the mute, resends included, comes back unknown.
        for (var i = 0; i < 4; i++) {
          relay.queued.add(answer(['unknown']));
        }
        source.mutes = {'general'};
        run.follower.follow();
        // The queue's resend waits: 0.5, 1 and 2 s.
        wait(async, const Duration(milliseconds: 3600));
        expect(sent(), [for (var i = 0; i < 4; i++) mute('general')]);

        // Changed back before the follower tries again: the unknown mute
        // may have landed, so the unmute still goes.
        source.mutes = {};
        run.follower.follow();
        wait(async, const Duration(seconds: 2));
        expect(sent().last, mute('general', muted: false));

        final count = sent().length;
        run.follower.follow();
        wait(async, const Duration(minutes: 10));
        expect(sent(), hasLength(count), reason: 'known now: nothing more');
      });
    });
  });
}
