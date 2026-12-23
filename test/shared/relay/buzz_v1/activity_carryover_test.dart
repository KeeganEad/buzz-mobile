import 'package:buzz/shared/outbox/text_outbox_store.dart'
    show outboxDirectoryLookupProvider;
import 'package:sqlite3/sqlite3.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart'
    show activityMaxIntents, ReadIntent, IntentOutcome;
import 'dart:async';
import 'package:buzz/shared/theme/theme_provider.dart' show savedPrefsProvider;
import 'package:hooks_riverpod/hooks_riverpod.dart' show ProviderContainer;

import 'package:shared_preferences/shared_preferences.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_mute_edits.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:buzz/shared/read_state/read_state_format.dart';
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

class _Fixed extends Fake implements math.Random {
  _Fixed(this.value);

  final double value;

  @override
  double nextDouble() => value;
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
  late SharedPreferences prefs;
  late Directory root;
  ActivityMuteEdits reopen() =>
      ActivityMuteEdits(prefs, 'scope', () async => root);

  /// The saved record, as each start finds it.
  var storage = MemoryActivityStorage();
  final vectors =
      jsonDecode(File(_vectorsPath).readAsStringSync()) as Map<String, dynamic>;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('activity-edits-');
    addTearDown(() => root.deleteSync(recursive: true));
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    storage = MemoryActivityStorage();
    flags = MemoryActivityFlagStorage();
    relay = FakeBuzzV1Relay(pubkey: _keys.public);
  });

  /// One start: a store over the saved record, waiting for its carryover as
  /// the app's does, and the carryover over it.
  _Run start(
    CarryoverSource source, {
    bool settled = true,
    ActivityFlagStorage? savedFlags,
    ActivityMuteEdits? writer,
    void Function()? onRead,
    Future<void> Function()? afterApply,
  }) {
    final client = BuzzV1Client(
      relayOrigin: Uri.parse(_relayUrl),
      nsec: _keys.nsec,
      pubkey: _keys.public,
      http: RelayHttpQueryClient(client: relay.client),
    );
    final gate = ValueNotifier(settled);
    final store = ActivityStore(
      read: client.activity,
      onRead: onRead,

      // Each start reads what the last one saved.
      storage: storage = MemoryActivityStorage(storage.saved),
      flags: savedFlags ?? flags,
      muteEdits: writer ?? reopen(),

      random: _Fixed(0),
    );
    final carryover = ActivityCarryover(
      send: (writes) async {
        final response = await client.readState(writes);
        if (afterApply != null) await afterApply();
        return response.outcomes;
      },
      store: store,
      source: source,
      settled: gate,
      random: _Fixed(0.5),
    );
    carryover.carryStateAdvertised = true;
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

  Map<String, Object?> explicitMute(String channel, {bool muted = true}) => {
    'type': 'set_state',
    'target': {'channel_id': channel},
    'state': muted ? 'muted' : 'default',
  };

  Map<String, Object?> mute(String channel, {bool muted = true}) =>
      ReadIntent.carryState(channel, muted: muted).toWire();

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
                unreadThreads: {
                  for (final thread in channel['threads'] as List)
                    if (thread['unread_count'] as int > 0)
                      thread['root'] as String,
                },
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

        // The shared vectors describe the targets using the legacy verb.
        // A mobile import requires the protected verb for those same rows.
        final mutes = [
          for (final intent in vector['expect_mutes'] as List)
            {...intent as Map, 'type': 'carry_state'},
        ];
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

  for (final duringSave in [false, true]) {
    test(
      'unmute during ${duringSave ? "flag save" : "mute POST"} precedes unread carry',
      () async {
        relay
          ..put(channelRow('general', at: 1))
          ..put(channelRow('other', at: 1));
        final source = _Source(mutes: {'general'}, channels: [unreadGeneral]);
        final run = start(source);
        await run.store.sync();
        final hold = Completer<void>();
        if (duringSave) {
          flags.saving = hold.future;
        } else {
          relay.hold = hold;
        }
        final pass = run.carryover.run();
        await pumpEventQueue();
        expect(posts(), [
          [mute('general')],
        ]);
        source.mutes = {'other'};
        relay.hold = null;
        hold.complete();
        await pass;
        expect(posts(), [
          [mute('general')],
          [mute('other'), mute('general', muted: false)],
          [carry('general')],
        ]);
      },
    );
  }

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

  test('broken edit does not strand saved or new taps', () async {
    const key = 'buzz-v1-mute-edits.v1:scope';
    await prefs.setStringList(key, [
      '{"first":true}',
      '{broken',
      '{"second":false}',
    ]);
    flags.flags = const ActivityFlags(mutesMoved: true, carried: true);
    final run = start(_Source());
    run.store.muteEdits!.record('third', true);
    await trigger(run);
    expect(sent(), [
      explicitMute('first'),
      explicitMute('second', muted: false),
      explicitMute('third'),
    ]);
    expect(prefs.containsKey(key), isFalse);
  });

  test('restart during mute POST remembers the later unmute', () async {
    relay.put(channelRow('general', at: 1));
    final source = _Source(mutes: {'general'});
    final run = start(source);
    await run.store.sync();
    final hold = relay.hold = Completer<void>();
    final pass = run.carryover.run();
    await pumpEventQueue();
    expect(sent(), [mute('general')]);
    run.carryover.dispose();
    run.store.dispose();
    relay.hold = null;
    hold.complete();
    await pass;
    source.mutes = {};
    await trigger(start(source));
    expect(sent(), [
      mute('general'),
      mute('general'),
      mute('general', muted: false),
    ]);
  });

  for (final edit in [false, true]) {
    test(
      'access loss during ${edit ? "edit" : "import"} keeps the mute pending',
      () async {
        relay.put(channelRow('general', at: 1));
        if (edit) {
          flags.flags = const ActivityFlags(mutesMoved: true, carried: true);
        }
        final run = start(_Source(mutes: {'general'}));
        await run.store.sync();
        final writer = run.store.muteEdits!;
        if (edit) {
          writer.record('general', true);
        }
        final hold = relay.hold = Completer<void>();
        final pass = run.carryover.run();
        await pumpEventQueue();
        expect(sent(), [edit ? explicitMute('general') : mute('general')]);
        run.store.clear();
        relay.hold = null;
        hold.complete();
        await pass;
        if (edit) {
          expect((await writer.firstSaved())?.channelId, 'general');
        } else {
          expect(flags.flags!.journal['pending'], {'general': true});
        }
      },
    );
  }

  test('an unknown outcome is sent again with the same operands; one that '
      'stays unknown backs off', () {
    fakeAsync((async) {
      relay.put(channelRow('general', at: 1, unread: true));
      final run = start(_Source(channels: [unreadGeneral]));
      unawaited(run.store.sync());
      async.flushMicrotasks();
      // Use enough failures to pass the fourth retry.
      for (var i = 0; i < 12; i++) {
        relay.queued.add(answer(['unknown']));
      }
      unawaited(run.carryover.run());
      async.flushMicrotasks();
      final attempts = sent().length;
      run.carryover.evidenceChanged();
      async.flushMicrotasks();
      expect(sent(), hasLength(attempts));
      wait(async, const Duration(seconds: 24));
      expect(sent(), everyElement(carry('general')));
      expect(sent().length, greaterThan(4));
      expect(run.store.carried, isFalse);

      relay.queued.clear();
      wait(async, const Duration(minutes: 6));
      expect(run.store.carried, isTrue);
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
      'undone here meanwhile is reversed, one made meanwhile goes, and a '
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
      if (settled['channel_id'] != 'news') {
        expect(after, contains(jsonEncode(mute('news'))));
      }
      expect(after, contains(jsonEncode(mute('news', muted: false))));
      expect(after, contains(jsonEncode(mute('later'))));
      final known = settled['channel_id'] as String;
      expect(after, isNot(contains(jsonEncode(mute(known)))));
      for (final owed in {'quiet', 'done'}.difference({known})) {
        expect(after, contains(jsonEncode(mute(owed))));
      }
      expect(run.store.mutesMoved, isTrue);
    });
  });

  test(
    'only the current import batch is at risk while awaiting a reply',
    () async {
      final ids = {for (var i = 0; i <= activityMaxIntents; i++) 'room$i'};
      for (final id in ids) {
        relay.put(channelRow(id, at: 1));
      }
      final source = _Source(mutes: ids, contexts: {});
      final run = start(source);
      await run.store.sync();
      final held = relay.hold = Completer<void>();
      final work = run.carryover.run();
      await pumpEventQueue();
      final batch = flags.flags!.journal['pending'] as Map;
      expect(batch, hasLength(activityMaxIntents));
      source.mutes = batch.keys.cast<String>().toSet();
      held.complete();
      await work;
      expect(posts(), hasLength(1));
      expect(run.store.carried, isTrue);
    },
  );

  test('a carried flag that fails to save sends no '
      'carry again; the save is tried again after a backoff', () {
    fakeAsync((async) {
      flags.failSaves = (value) => value.carried;
      relay.put(channelRow('general', at: 1, unread: true));
      final run = start(_Source(channels: [unreadGeneral]));
      flush(async, run);
      expect(posts(), [
        [carry('general')],
      ]);
      expect(flags.flags!.mutesMoved, isTrue);
      expect(run.store.carried, isFalse);

      // The write works the next time: nothing is carried again.
      flags.failSaves = null;
      wait(async, oneTimeBackoff(0, _Fixed(0.5)));
      expect(flags.flags!.carried, isTrue);
      expect(flags.flags!.mutesMoved, isTrue);
      expect(flags.flags!.journal, isEmpty);
      expect(run.store.carried, isTrue);
      expect(posts(), [
        [carry('general')],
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
      expect(flags.flags!.mutesMoved, isFalse);

      flags.failSaves = null;
      wait(async, oneTimeBackoff(0, _Fixed(0.5)));
      expect(posts(), [
        [mute('quiet')],
        [carry('general')],
      ]);
      expect(flags.flags!.carried, isTrue);
      expect(flags.flags!.mutesMoved, isTrue);
      expect(flags.flags!.journal, isEmpty);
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
      'carryover sees the refreshed list in the read callback', () async {
    relay.put(channelRow('quiet', at: 1));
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
    await pumpEventQueue();
    early.store.dispose();

    // The next start boots from the saved list, mutes moved, not carried.
    final saved = storage.saved!;
    expect(flags.flags!.mutesMoved, isTrue);
    expect(saved.rows, hasLength(1));
    relay.put(channelRow('general', at: 2, unread: true));
    relay.requests.clear();
    source.confirmed = true;
    late final _Run next;
    late Future<void> migration;
    next = start(
      source,
      onRead: () {
        migration = next.carryover.run();
      },
    );
    await next.store.loaded;
    expect(next.store.state.rows, hasLength(1));
    await next.carryover.run();
    expect(relay.requests, isEmpty, reason: 'the list has not answered');
    await next.store.sync();
    await migration;
    expect(relay.requests.first.url.queryParameters, contains('since'));
    expect(posts(), [
      [carry('general')],
    ]);
    expect(next.store.carried, isTrue);
  });

  test('completed migration stays final without legacy mute data', () async {
    relay.put(channelRow('general', at: 1));
    final first = start(_Source(mutes: {'general'}));
    await trigger(first);
    expect(first.store.carried, isTrue);
    first.carryover.dispose();
    first.store.dispose();

    final next = start(_Source(mutes: null));
    await trigger(next);
    expect(next.store.carried, isTrue);
    expect(posts(), [
      [mute('general')],
    ]);
  });

  test('flags that can\'t be read run no carryover, as they may say it has '
      'run', () async {
    flags = MemoryActivityFlagStorage(null);
    relay.put(channelRow('general', at: 1, unread: true));
    final run = start(_Source(channels: [unreadGeneral]));
    await trigger(run);
    expect(posts(), isEmpty);
    run.store.dispose();
    expect(flags.saves, 0);
  });

  test('history remains retryable until it completes', () {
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
      expect(source.historyChecks, greaterThan(10));
      expect(run.store.carried, isFalse);
      expect(posts(), isEmpty);
      source.historyComplete = true;
      wait(async, const Duration(minutes: 6));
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

  for (final mode in ['clear', 'carry', 'mute', 'edit']) {
    test(
      'a pending write survives list refusal within its session ($mode)',
      () async {
        relay.put(channelRow('general', at: 1, unread: true));
        final source = _Source(
          mutes: mode == 'mute' ? {'general'} : {},
          channels: [unreadGeneral],
        );
        final run = start(source);
        await run.store.sync();
        if (mode == 'edit') await run.carryover.run();
        final before = posts().length;
        final gate = relay.hold = Completer<void>();
        if (mode == 'edit') run.store.muteEdits!.record('general', false);
        final work = run.carryover.run();
        await pumpEventQueue();
        expect(posts(), hasLength(before + 1));
        if (mode == 'clear') {
          run.store.clear();
        } else {
          run.store.requestFailed(const BuzzV1Exception(403));
        }
        if (mode == 'edit') run.store.muteEdits!.record('general', true);
        gate.complete();
        relay.hold = null;
        await work;
        await pumpEventQueue();
        expect(posts(), hasLength(before + 1));
        await trigger(run);
        expect(run.store.carried, isTrue);
        expect(posts().skip(before + 1), [
          if (mode == 'clear') [carry('general')],
          if (mode == 'edit') [explicitMute('general')],
        ]);
      },
    );
  }

  test(
    'restart reverses only our mute and carries the newly visible unread',
    () async {
      relay
        ..put(channelRow('general', at: 1))
        ..put(channelRow('prior', at: 1)..['state'] = 'muted');
      final source = _Source(
        mutes: {'general', 'prior'},
        channels: [unreadGeneral],
      )..confirmed = false;
      final first = start(source);
      await trigger(first);
      await pumpEventQueue();
      first.store.dispose();
      source
        ..mutes = {}
        ..confirmed = true;
      final next = start(source);
      await trigger(next);
      expect(posts(), [
        [mute('general')],
        [mute('general', muted: false)],
        [carry('general')],
      ]);
      expect(next.store.carried, isTrue);
    },
  );

  test(
    'early explicit unmute of an already muted row survives restart',
    () async {
      relay.put(channelRow('general', at: 1)..['state'] = 'muted');
      final source = _Source(mutes: {'general'})..historyComplete = false;
      final first = start(source);
      await trigger(first);
      expect(first.store.carried, isFalse);
      source.mutes = {};
      first.store.muteEdits!.record('general', false);
      expect(await first.store.muteEdits!.flush(), isTrue);
      expect(sent(), isEmpty);
      first.carryover.dispose();
      first.store.dispose();
      final next = start(_Source());
      await trigger(next);
      expect(next.store.carried, isTrue);
      expect(sent(), [explicitMute('general', muted: false)]);
    },
  );

  test('invalid protected import waits for support across restart', () async {
    relay.put(channelRow('general', at: 1));
    relay.put(channelRow('quiet', at: 1));
    final source = _Source(mutes: {'quiet'}, channels: [unreadGeneral]);
    final first = start(source);
    first.carryover.carryStateAdvertised = true;
    await first.store.sync();
    relay.queued.add(answer(['invalid']));
    await first.carryover.run();
    final protected = mute('quiet');
    expect(sent(), [protected]);
    expect(first.store.carried, isFalse);
    expect(flags.flags!.journal['carryState'], true);
    first.carryover.dispose();
    first.store.dispose();

    final next = start(source);
    next.carryover.carryStateAdvertised = false;
    await trigger(next);
    expect(sent(), [protected, carry('general')]);
    expect(next.store.carried, isFalse);
    next.carryover.carryStateAdvertised = true;
    source.mutes = null;
    final mark = ReadIntent.markUnread('general');
    next.store.muteEdits!.recordMarks([mark]);
    await next.carryover.run();
    expect(sent(), [protected, carry('general')]);
    source.mutes = {'quiet'};
    await next.carryover.run();
    expect(sent(), [protected, carry('general'), protected, mark.toWire()]);
    expect(next.store.carried, isTrue);
  });

  test(
    'visible unreads and marks proceed once before delayed mute import',
    () async {
      relay
        ..put(channelRow('general', at: 1))
        ..put(channelRow('news', at: 1))
        ..put(channelRow('quiet', at: 1));
      final source = _Source(
        mutes: {'news', 'quiet'},
        channels: [
          unreadGeneral,
          const CarryChannel(id: 'news', dm: false, rowUnread: true),
        ],
        contexts: {'general': 5, 'news': 5},
      );
      final first = start(source);
      first.carryover.carryStateAdvertised = false;
      await trigger(first);
      expect(sent(), [carry('general')]);
      expect(flags.flags!.journal['plan'], isEmpty);
      expect(first.store.carried, isFalse);
      first.carryover.dispose();
      first.store.dispose();

      source.mutes = {'quiet'};
      final next = start(source);
      next.carryover.carryStateAdvertised = false;
      final mark = ReadIntent.markUnread('general');
      next.store.muteEdits!.recordMarks([mark]);
      await trigger(next);
      await next.carryover.run();
      expect(sent(), [carry('general'), mark.toWire()]);
      next.carryover.carryStateAdvertised = true;
      await next.carryover.run();
      expect(source.inputsReads, 1);
      expect(sent(), [carry('general'), mark.toWire(), mute('quiet')]);
      expect(next.store.carried, isTrue);
    },
  );

  for (final protected in [false, true]) {
    test(
      'list lost during last unread and restart (protected: $protected)',
      () async {
        relay
          ..put(channelRow('general', at: 1))
          ..put(channelRow('quiet', at: 1));
        final source = _Source(mutes: {'quiet'}, channels: [unreadGeneral]);
        final first = start(
          source,
          afterApply: () async {
            if ((sent().last as Map)['type'] == 'carry_unread') {
              source.mutes = null;
            }
          },
        );
        first.carryover.carryStateAdvertised = protected;
        final mark = ReadIntent.markUnread('general');
        first.store.muteEdits!.recordMarks([mark]);
        await trigger(first);
        final expected = [
          if (protected) mute('quiet'),
          carry('general'),
          mark.toWire(),
        ];
        expect(sent(), expected);
        first.carryover.dispose();
        first.store.dispose();

        final next = start(source);
        next.carryover.carryStateAdvertised = protected;
        final read = ReadIntent.markThrough('general', 'a' * 64);
        next.store.muteEdits!.recordMarks([read]);
        await trigger(next);
        expect(sent(), [...expected, read.toWire()]);

        next.carryover.carryStateAdvertised = true;
        await next.carryover.run();
        expect(sent(), [...expected, read.toWire()]);
        source.mutes = {'quiet'};
        await next.carryover.run();
        expect(sent(), [
          ...expected,
          read.toWire(),
          if (!protected) mute('quiet'),
        ]);
      },
    );
  }

  test('an unsaved empty plan cannot release queued marks', () async {
    relay.put(channelRow('quiet', at: 1));
    final source = _Source(mutes: {'quiet'});
    flags.failSaves = (value) => value.journal.containsKey('plan');
    final first = start(source);
    first.carryover.carryStateAdvertised = false;
    final mark = ReadIntent.markUnread('general');
    first.store.muteEdits!.recordMarks([mark]);
    await trigger(first);
    expect(sent(), isEmpty);
    first.carryover.dispose();
    first.store.dispose();
    flags.failSaves = null;
    source.mutes = null;
    final next = start(source);
    next.carryover.carryStateAdvertised = false;
    await trigger(next);
    expect(sent(), [mark.toWire()]);
  });

  test('a support gap rebuilds unsent imports from current mutes', () async {
    relay.put(channelRow('general', at: 1));
    relay.put(channelRow('other', at: 1));
    final source = _Source(mutes: {'general'});
    final first = start(source);
    first.carryover.carryStateAdvertised = false;
    await trigger(first);
    expect(sent(), isEmpty);
    expect(first.store.carried, isFalse);
    source.mutes = {'other'};
    first.carryover.carryStateAdvertised = true;
    await first.carryover.run();
    expect(sent(), [mute('other')]);
  });

  test(
    'passive reversals stay protected but explicit taps use set_state',
    () async {
      relay.put(channelRow('general', at: 1));
      final source = _Source(mutes: {'general'})..confirmed = false;
      final run = start(source);
      run.carryover.carryStateAdvertised = true;
      await trigger(run);
      source.mutes = {};
      await run.carryover.run();
      expect(sent(), [
        {...explicitMute('general'), 'type': 'carry_state'},
        {...explicitMute('general', muted: false), 'type': 'carry_state'},
      ]);
      run.store.muteEdits!.record('general', false);
      source.confirmed = true;
      await run.carryover.run();
      await pumpEventQueue();
      await run.carryover.run();
      expect(sent().last, explicitMute('general', muted: false));
    },
  );

  test('a late unmute during the final save applies separately', () async {
    relay.put(channelRow('general', at: 1));
    final source = _Source(mutes: {'general'}, channels: [unreadGeneral])
      ..confirmed = false;
    final run = start(source);
    await trigger(run);
    final hold = Completer<void>();
    flags.completing = hold.future;
    source.confirmed = true;
    final pass = run.carryover.run();
    await pumpEventQueue();
    source.mutes = {};
    run.store.muteEdits!.record('general', false);
    hold.complete();
    await pass;
    expect(posts(), [
      [mute('general')],
      [explicitMute('general', muted: false)],
    ]);
  });

  test(
    'restart after unmute during completion sends only the later edit',
    () async {
      relay.put(channelRow('general', at: 1));
      final source = _Source(mutes: {'general'}, channels: [unreadGeneral])
        ..confirmed = false;
      final run = start(source);
      await trigger(run);
      final hold = Completer<void>();
      flags.completing = hold.future;
      source.confirmed = true;
      final pass = run.carryover.run();
      await pumpEventQueue();
      source.mutes = {};
      run.store.muteEdits!.record('general', false);
      run.carryover.dispose();
      run.store.dispose();
      hold.complete();
      await pass;
      final next = start(source);
      await trigger(next);
      expect(next.store.carried, isTrue);
      expect(posts(), [
        [mute('general')],
        [explicitMute('general', muted: false)],
      ]);
    },
  );

  test(
    'changes after the cutoff keep their order without rescanning history',
    () async {
      relay.put(channelRow('general', at: 1));
      final source = _Source(mutes: {'general'}, channels: [unreadGeneral]);
      final run = start(source);
      final hold = Completer<void>();
      flags.completing = hold.future;
      final work = trigger(run);
      await pumpEventQueue();
      expect(flags.flags!.journal['plan'], isEmpty);
      source.mutes = {};
      run.store.muteEdits!.record('general', false);
      unawaited(run.carryover.run());
      source.mutes = {'general'};
      run.store.muteEdits!.record('general', true);
      unawaited(run.carryover.run());
      hold.complete();
      await work;
      expect(run.store.carried, isTrue);
      expect(source.inputsReads, 1);
      expect(posts(), [
        [mute('general')],
        [explicitMute('general', muted: false)],
        [explicitMute('general')],
      ]);
    },
  );

  test(
    'a mute arriving during a plan save is durable before dispatch',
    () async {
      flags.flags = const ActivityFlags(mutesMoved: true);
      final source = _Source();
      final run = start(source);
      await run.store.sync();
      final save = Completer<void>();
      final post = Completer<void>();
      flags.saving = save.future;
      relay.hold = post;
      final work = run.carryover.run();
      await pumpEventQueue();
      source.mutes = {'general'};
      run.store.muteEdits!.record('general', true);
      unawaited(run.carryover.run());
      save.complete();
      await pumpEventQueue();
      final persisted = await reopen().firstSaved();
      final dispatched = posts();
      post.complete();
      await work;
      expect(dispatched, [
        [explicitMute('general')],
      ]);
      expect(persisted?.channelId, 'general');
      expect(persisted?.muted, isTrue);
    },
  );

  test(
    'a durable unmute keeps the cutoff after the first plan save fails',
    () async {
      relay.put(channelRow('general', at: 1, unread: true));
      flags.failSaves = (value) => value.journal.containsKey('plan');
      final first = start(
        _Source(mutes: {'general'}, channels: [unreadGeneral]),
      );
      await trigger(first);
      expect(sent(), [mute('general')]);
      expect(flags.flags!.journal, isNot(contains('plan')));
      final edits = first.store.muteEdits!;
      edits.record('general', false);
      expect((await edits.firstSaved())?.muted, isFalse);
      first.carryover.dispose();
      first.store.dispose();
      flags.failSaves = null;
      final next = start(_Source(mutes: {}, channels: [unreadGeneral]));
      await trigger(next);
      expect(sent(), [mute('general'), explicitMute('general', muted: false)]);
      expect(next.store.carried, isTrue);
    },
  );

  test('a saved edit keeps recording when the first plan save fails', () async {
    relay.put(channelRow('general', at: 1));
    flags.failSaves = (value) => value.journal.containsKey('plan');
    final source = _Source(channels: [unreadGeneral]);
    final first = start(source);
    final edits = first.store.muteEdits!;
    final earlier = ReadIntent.markThrough('general', 'a' * 64);
    final thread = ReadIntent.markThrough(
      'general',
      'b' * 64,
      rootId: 'c' * 64,
    );
    edits.recordMarks([earlier, thread]);
    await trigger(first);
    expect(first.store.carried, isFalse);
    expect(flags.flags!.journal, isNot(contains('plan')));
    final later = ReadIntent.markThrough('general', 'd' * 64);
    edits.recordMarks([later]);
    edits.record('general', true);
    expect((await edits.firstSaved())?.messageId, thread.messageId);
    first.carryover.dispose();
    first.store.dispose();
    expect(sent(), isEmpty);

    // The user unmutes before the reader reconnects to rebuild the plan.
    final container = ProviderContainer(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        outboxDirectoryLookupProvider.overrideWithValue(() async => root),
      ],
    );
    addTearDown(container.dispose);
    final writer = container.read(activityMuteEditsProvider('scope'));
    writer.record('general', false);
    flags.failSaves = null;
    final next = start(_Source(mutes: {}), writer: writer);
    await trigger(next);
    expect(sent(), [
      carry('general'),
      thread.toWire(),
      later.toWire(),
      explicitMute('general'),
      explicitMute('general', muted: false),
    ]);
    expect(next.store.carried, isTrue);
    expect(writer.hasWork, isFalse);
    expect(await reopen().firstSaved(), isNull);
  });

  test('returning retries the final mute save without replaying it', () async {
    final writer = reopen();
    relay.put(channelRow('general', at: 1));
    final first = start(_Source(mutes: {}), writer: writer);
    await trigger(first);
    final disk = sqlite3.open(root.listSync().single.path);
    addTearDown(disk.close);
    disk.execute(
      "CREATE TRIGGER refuse BEFORE DELETE ON edits BEGIN SELECT RAISE(ABORT, 'refused'); END",
    );
    writer.record('general', true);
    await pumpEventQueue();
    expect(sent(), [explicitMute('general')]);
    expect(disk.select('SELECT id FROM edits'), isNotEmpty);
    first.carryover.dispose();
    first.store.dispose();

    disk.execute('DROP TRIGGER refuse');
    final next = start(_Source(mutes: {}), writer: writer);
    await trigger(next);
    expect(disk.select('SELECT id FROM edits'), isEmpty);
    expect(writer.hasWork, isFalse);
    next.carryover.dispose();
    next.store.dispose();

    // A later desktop unmute must survive a cold start.
    relay.put(channelRow('general', at: 2));
    await trigger(start(_Source(mutes: {})));
    expect(sent(), [explicitMute('general')]);
  });

  test('opposite edits survive a switch during the final save', () async {
    relay.put(channelRow('general', at: 1));
    final source = _Source(mutes: {'general'});
    final first = start(source);
    final hold = Completer<void>();
    flags.completing = hold.future;
    final work = trigger(first);
    await pumpEventQueue();
    final edits = first.store.muteEdits!;
    edits.record('general', false);
    edits.record('general', true);
    await pumpEventQueue();
    first.carryover.dispose();
    first.store.dispose();
    hold.complete();
    await work;
    final next = start(_Source(mutes: null));
    await trigger(next);
    expect(next.store.carried, isTrue);
    expect(sent(), [
      mute('general'),
      explicitMute('general', muted: false),
      explicitMute('general'),
    ]);
    next.carryover.dispose();
    next.store.dispose();
    relay.put(channelRow('general', at: 2)..['state'] = 'muted');
    await trigger(start(_Source(mutes: {})));
    expect(sent(), hasLength(3));
  });

  test(
    'the next batch waits for a saved checkpoint and a fresh gate',
    () async {
      final ids = [for (var i = 0; i < 101; i++) 'channel-$i'];
      flags = MemoryActivityFlagStorage(
        ActivityFlags(mutesMoved: true, progress: jsonEncode({'plan': ids})),
      );
      final writer = reopen();
      final marks = [
        ReadIntent.markThrough(ids.first, 'a' * 64),
        ReadIntent.markRead(ids.last, 'b' * 64, rootId: 'c' * 64),
        ReadIntent.markUnread(ids.first),
      ];
      writer.recordMarks(marks);
      await writer.firstSaved();
      // A restart before the first transfer must retain every action.
      final run = start(_Source());
      await run.store.sync();
      final hold = relay.hold = Completer<void>();
      final pass = run.carryover.run();
      await pumpEventQueue();
      expect(posts().single, hasLength(100));
      run.settled.value = false;
      relay.hold = null;
      hold.complete();
      await pumpEventQueue();
      expect(flags.flags!.journal['plan'], [ids.last]);
      expect(posts(), hasLength(1));
      await pass;
      run.settled.value = true;
      await run.carryover.run();
      expect(posts().skip(1), [
        [carry(ids.last)],
        [marks.first.toWire(), marks[1].toWire()],
        [marks.last.toWire()],
      ]);
      expect(await reopen().firstSaved(), isNull);
      expect(run.store.carried, isTrue);
    },
  );

  test(
    'after restart and drain a later edit cannot restore the cutoff',
    () async {
      final writer = reopen();
      writer.record('general', true);
      expect(await writer.freeze(['general']), isTrue);
      final restored = reopen();
      final batch = await restored.savedBatch();
      expect(restored.cutoff, ['general']);
      expect(
        await restored.checkpointBatch(batch, [IntentOutcome.applied]),
        isTrue,
      );
      restored.record('later', false);
      expect(await restored.flush(), isTrue);
      final next = reopen();
      expect((await next.savedBatch()).single.channelId, 'later');
      expect(next.cutoff, isNull);
    },
  );

  test('a frozen cutoff survives a corrupt edit and an early tap', () async {
    const key = 'buzz-v1-mute-edits.v1:scope';
    await prefs.setStringList(key, ['cutoff:["general"]', '{broken']);
    final writer = reopen();
    writer.record('general', false);
    expect(await writer.flush(), isTrue);
    final restored = reopen();
    expect((await restored.firstSaved())?.muted, isFalse);
    expect(restored.cutoff, ['general']);
  });

  test(
    'a malformed legacy entry preserves valid edits and later taps',
    () async {
      const key = 'buzz-v1-mute-edits.v1:scope';
      await prefs.setStringList(key, [
        '{"first":true}',
        '{',
        'mark:{}',
        'cutoff:[1]',
        '{"second":false}',
      ]);
      await prefs.setString('$key/1', 'unreadable');
      final writer = reopen();
      writer.record('third', true);
      expect(await writer.flush(), isTrue);
      expect(prefs.containsKey(key), isFalse);
      final db = sqlite3.open(root.listSync().single.path);
      addTearDown(db.close);
      db.execute('BEGIN');
      for (var i = 0; i <= activityMaxIntents; i++) {
        db.execute('INSERT INTO edits(action) VALUES (?)', [
          i == 0 ? '{' : '{"type":"future","target":{"channel_id":"first"}}',
        ]);
      }
      db.execute('COMMIT');
      writer.record('fourth', false);
      expect(await writer.flush(), isTrue);
      expect(
        db.select('SELECT id FROM quarantined_edits'),
        hasLength(activityMaxIntents + 1),
      );
      expect((await reopen().savedBatch()).map((e) => e.toWire()), [
        const ReadIntent.setState('first', muted: true).toWire(),
        const ReadIntent.setState('second', muted: false).toWire(),
        const ReadIntent.setState('third', muted: true).toWire(),
        const ReadIntent.setState('fourth', muted: false).toWire(),
      ]);
    },
  );

  for (final supported in [false, true]) {
    test(
      'restart preserves earlier retries and mute order (support $supported)',
      () async {
        final writer = reopen();
        writer.record('general', false);
        final sent = await writer.savedBatch();
        await writer.checkpointBatch(sent, [IntentOutcome.unknown]);
        writer.record('general', true, pending: true);
        writer.recordMarks([ReadIntent.markRead('general', 'later')]);
        expect(await writer.flush(), isTrue);

        final retry = reopen();
        final first = await retry.savedBatch();
        expect(
          first.single.toWire(),
          const ReadIntent.setState('general', muted: false).toWire(),
        );
        await retry.checkpointBatch(first, [IntentOutcome.applied]);
        expect(await retry.savedBatch(), isEmpty);
        expect(retry.hasWork, isTrue);
        retry.resolveDiscovery(supported);
        expect(await retry.flush(), isTrue);

        final restored = reopen();
        // A later loss of support cannot undo an earlier confirmation.
        restored.resolveDiscovery(false);
        restored.resolveDiscovery(true);
        if (supported) {
          final mute = await restored.savedBatch();
          expect(
            mute.single.toWire(),
            const ReadIntent.setState('general', muted: true).toWire(),
          );
          await restored.checkpointBatch(mute, [IntentOutcome.applied]);
        }
        expect((await restored.savedBatch()).single.messageId, 'later');
      },
    );
  }

  test(
    'batch mentions, retry unknowns before opposite actions and import once',
    () async {
      const key = 'buzz-v1-mute-edits.v1:scope';
      final legacy = [
        'mark:${jsonEncode(ReadIntent.markRead('room', 'old').toWire())}',
      ];
      await prefs.setStringList(key, legacy);
      final writer = reopen();
      writer.recordMarks([
        for (var i = 1; i < 100; i++) ReadIntent.markRead('room', 'm$i'),
        ReadIntent.markUnread('room'),
        ReadIntent.markThrough('room', 'later'),
      ]);
      final batch = await writer.savedBatch();
      expect(batch, hasLength(100));
      expect(batch.first.messageId, 'old');
      expect(prefs.containsKey(key), isFalse);
      await writer.checkpointBatch(
        batch,
        List.filled(100, IntentOutcome.applied)..[31] = IntentOutcome.unknown,
      );
      // Simulate a crash before the old preference was removed.
      await prefs.setStringList(key, legacy);
      final retry = reopen();
      for (final expected in ['m31', null, 'later']) {
        final next = await retry.savedBatch();
        expect(next.single.messageId, expected);
        expect(
          await retry.checkpointBatch(next, [IntentOutcome.applied]),
          isTrue,
        );
      }
      expect(retry.hasWork, isFalse);
    },
  );

  test('a failed channel holds its next mark across restart', () async {
    final previous = debugRunBuzzV1Decode;
    debugRunBuzzV1Decode = Isolate.run;
    addTearDown(() => debugRunBuzzV1Decode = previous);
    final writer = reopen();
    final reads = [
      for (var i = 0; i < 101; i++)
        ReadIntent.markThrough('channel$i', 'a' * 64),
    ];
    writer.recordMarks([...reads, ReadIntent.markUnread('channel0')]);
    final stale = await writer.savedBatch();
    final batch = await writer.savedBatch();
    expect(
      batch.map((e) => e.toWire()),
      reads.take(100).map((e) => e.toWire()),
    );
    expect(
      await writer.checkpointBatch(
        stale,
        List.filled(stale.length, IntentOutcome.applied),
      ),
      isFalse,
    );
    await writer.checkpointBatch(batch, [
      IntentOutcome.unknown,
      ...List.filled(99, IntentOutcome.applied),
    ]);
    final restored = reopen();
    final retry = await restored.savedBatch();
    expect(retry.map((e) => e.toWire()), [
      reads.first.toWire(),
      reads.last.toWire(),
    ]);
    await restored.checkpointBatch(retry, [
      IntentOutcome.applied,
      IntentOutcome.applied,
    ]);
    final tail = await restored.savedBatch();
    expect(tail.map((e) => e.toWire()), [
      ReadIntent.markUnread('channel0').toWire(),
    ]);
    await restored.checkpointBatch(tail, [IntentOutcome.applied]);
    expect(await reopen().firstSaved(), isNull);

    final backlog = [
      for (var i = 0; i < 1101; i++) ReadIntent.markThrough('room$i', 'b' * 64),
    ];
    restored.recordMarks(backlog);
    await restored.firstSaved();
    final resumed = reopen();
    final sent = <String>[];
    while (resumed.hasWork) {
      final page = await resumed.savedBatch();
      expect(page.length, inInclusiveRange(1, activityMaxIntents));
      sent.addAll(page.map((e) => e.channelId));
      expect(
        await resumed.checkpointBatch(
          page,
          List.filled(page.length, IntentOutcome.applied),
        ),
        isTrue,
      );
    }
    expect(sent, backlog.map((e) => e.channelId));
    resumed.recordAutomaticMarks(backlog);
    await resumed.firstSaved();
    final full = reopen();
    full.recordAutomaticMarks([ReadIntent.markThrough('overflow', 'c' * 64)]);
    full.recordMarks([const ReadIntent.markUnread('manual')]);
    final kept = <String>[];
    while (full.hasWork) {
      final group = await full.savedBatch();
      expect(group, isNotEmpty);
      kept.addAll(group.map((e) => e.channelId));
      expect(
        await full.checkpointBatch(
          group,
          List.filled(group.length, IntentOutcome.applied),
        ),
        isTrue,
      );
    }
    expect(kept, [
      ...backlog.take(ActivityMuteEdits.automaticLimit).map((e) => e.channelId),
      'manual',
    ]);
    full.recordAutomaticMarks([backlog.last]);
    expect((await full.firstSaved())?.channelId, backlog.last.channelId);
  });

  test('an offline open and dwell save one read after disk recovery', () async {
    var available = false;
    final recovered = Completer<void>();
    final writer = ActivityMuteEdits(prefs, 'scope', () async {
      if (!available) return null;
      recovered.complete();
      return root;
    });
    const read = ReadIntent.markThrough('channel', 'message');
    writer.recordAutomaticMarks([read]);
    expect(await writer.flush(), isFalse);
    available = true;
    writer.recordAutomaticMarks([read]);
    await pumpEventQueue();
    expect(recovered.isCompleted, isTrue);
    await writer.flush();
    expect((await reopen().savedBatch()).map((e) => e.toWire()), [
      read.toWire(),
    ]);
  });

  test(
    'a reopen after submission survives a delayed acknowledgement',
    () async {
      flags.flags = const ActivityFlags(mutesMoved: true, carried: true);
      final writer = reopen();
      final applied = Completer<void>();
      final release = Completer<void>();
      final run = start(
        _Source(),
        writer: writer,
        afterApply: () async {
          if (applied.isCompleted) return;
          applied.complete();
          await release.future;
        },
      );
      final read = ReadIntent.markThrough('general', 'a' * 64);
      relay.put(channelRow('general', at: 1));
      await run.store.sync();
      writer.recordAutomaticMarks([read]);
      final pass = run.carryover.run();
      await applied.future;
      expect(posts().single, [read.toWire()]);
      // Another device marks unread while the first response is in flight.
      relay.put(channelRow('general', at: 1, unread: true));
      writer.recordAutomaticMarks([read]);
      writer.recordAutomaticMarks([read]);
      release.complete();
      await pass;
      expect(posts(), [
        [read.toWire()],
        [read.toWire()],
      ]);
      expect(await reopen().firstSaved(), isNull);
    },
  );

  test(
    'offline repeated reads keep space and respect manual barriers',
    () async {
      final writer = reopen();
      const read = ReadIntent.markThrough('channel', 'message');
      const thread = ReadIntent.markThrough(
        'channel',
        'message',
        rootId: 'root',
      );
      const other = ReadIntent.markThrough('other', 'message');
      for (var i = 0; i < ActivityMuteEdits.automaticLimit; i++) {
        writer.recordAutomaticMarks([read]);
      }
      writer.recordAutomaticMarks([other]);
      await writer.firstSaved();
      final next = reopen();
      next.recordAutomaticMarks([other, other, thread, thread]);
      next.recordMarks([thread, const ReadIntent.markUnread('channel')]);
      next.recordAutomaticMarks([thread]);
      next.record('channel', true);
      next.recordAutomaticMarks([thread]);
      final batch = await next.savedBatch();
      expect(
        batch.map((e) => e.toWire()),
        [read, other, thread, thread].map((e) => e.toWire()),
      );
      await next.checkpointBatch(
        batch,
        List.filled(batch.length, IntentOutcome.unknown),
      );
      final retry = reopen();
      for (final expected in [
        batch,
        [const ReadIntent.markUnread('channel')],
        [thread],
        [const ReadIntent.setState('channel', muted: true)],
        [thread],
      ]) {
        final saved = await retry.savedBatch();
        expect(saved.map((e) => e.toWire()), expected.map((e) => e.toWire()));
        await retry.checkpointBatch(
          saved,
          List.filled(saved.length, IntentOutcome.applied),
        );
      }
      expect(await retry.firstSaved(), isNull);
      retry.recordAutomaticMarks([thread]);
      expect((await retry.firstSaved())?.toWire(), thread.toWire());
    },
  );

  for (final removal in ['before', 'after']) {
    test(
      'discarding a pending mute $removal a repeat keeps both reads',
      () async {
        const read = ReadIntent.markThrough('channel', 'message');
        final writer = reopen();
        writer.recordAutomaticMarks([read]);
        writer.record('channel', true, pending: true);
        expect(await writer.flush(), isTrue);

        // Discovery drops the mute while the first read is still unsent.
        final next = reopen();
        if (removal == 'before') next.resolveDiscovery(false);
        next.recordAutomaticMarks([read]);
        if (removal == 'after') next.resolveDiscovery(false);
        expect(await next.flush(), isTrue);

        final batch = await reopen().savedBatch();
        expect(batch.map((edit) => edit.toWire()), [
          read.toWire(),
          read.toWire(),
        ]);
      },
    );
  }

  test('restart during backoff skips an acknowledged carry', () async {
    relay
      ..put(channelRow('general', at: 1, unread: true))
      ..put(threadRow(hex('a'), 'general', at: 1))
      ..put(threadRow(hex('b'), 'general', at: 1));
    final source = _Source(
      channels: [
        CarryChannel(
          id: 'general',
          dm: false,
          rowUnread: true,
          unreadThreads: {hex('a'), hex('b')},
        ),
      ],
    );
    final run = start(
      source,
      savedFlags: PrefsActivityFlagStorage(prefs, 'scope'),
    );
    await run.store.sync();
    await pumpEventQueue();
    // Only the second thread lacks a known outcome when the app closes.
    relay.queued.add(answer(['applied', 'applied', 'unknown']));
    for (var i = 0; i < 3; i++) {
      relay.queued.add(answer(['unknown']));
    }
    unawaited(run.carryover.run());
    await pumpEventQueue();
    final settled = posts().first.first;
    expect(run.store.carried, isFalse);
    expect((posts().first.last as Map)['target'], {
      'channel_id': 'general',
      'root_id': hex('b'),
    });
    run.carryover.dispose();
    run.store.dispose();
    final journal = PrefsActivityFlagStorage(prefs, 'scope').load()!.journal;
    expect(journal.containsKey('baseline'), isFalse);
    expect(journal['plan'], ['general:${hex('b')}']);
    relay.queued.clear();
    final next = start(
      source,
      savedFlags: PrefsActivityFlagStorage(prefs, 'scope'),
    );
    await trigger(next);
    await pumpEventQueue();
    expect(next.store.carried, isTrue);
    expect(posts().last, [posts().first.last]);
    expect(sent().where((v) => jsonEncode(v) == jsonEncode(settled)).length, 1);
  });

  test('restart during backoff skips an acknowledged mute', () async {
    relay
      ..put(channelRow('quiet', at: 1))
      ..put(channelRow('news', at: 1));
    relay.put(channelRow('later', at: 1));
    final source = _Source(mutes: {'quiet', 'news', 'done'}, contexts: {});
    relay.put(channelRow('done', at: 1));
    final run = start(source);
    await run.store.sync();
    await pumpEventQueue();
    // The first answer settles one mute; the rest stay unknown.
    relay.queued.add(answer(['unknown', 'unknown', 'applied']));
    for (var i = 0; i < 3; i++) {
      relay.queued.add(answer(['unknown', 'unknown']));
    }
    unawaited(run.carryover.run());
    await pumpEventQueue();
    final settled = posts().first.last;
    run.carryover.dispose();
    run.store.dispose();
    relay.queued.clear();
    final next = start(source);
    await trigger(next);
    await pumpEventQueue();
    expect(next.store.carried, isTrue);
    expect(sent().where((v) => jsonEncode(v) == jsonEncode(settled)).length, 1);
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
