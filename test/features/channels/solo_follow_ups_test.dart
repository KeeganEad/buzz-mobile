import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'dart:async';
import 'package:buzz/shared/settings/follow_up_behavior.dart';
import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';
import 'package:buzz/shared/crypto/nip44.dart';
import 'package:buzz/features/channels/solo_queue_store.dart';
import 'package:buzz/features/channels/composer_send_origin.dart';
import 'package:buzz/features/channels/queued_follow_up_row.dart';
import 'package:buzz/features/channels/agent_activity/observer_models.dart';
import 'package:buzz/features/channels/agent_activity/observer_subscription.dart';
import 'package:buzz/features/channels/solo_follow_ups.dart';
import 'package:buzz/shared/me/me_sync.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const compactKey = '1234567890abcdef';

class _Profiles extends UserCacheNotifier {
  int checks = 0;
  var verified = Completer<bool>();
  @override
  Map<String, UserProfile> build() => const {
    'smith': UserProfile(pubkey: 'smith', displayName: 'Bo Smith'),
    compactKey: UserProfile(pubkey: compactKey, displayName: '12345678…cdef'),
  };
  @override
  Future<bool> refresh(List<String> pubkeys, {Set<String>? skipped}) async {
    checks++;
    return verified.future;
  }
}

class _Sync extends Fake implements MeSync {
  @override
  final key = Uint8List(32);
}

class _Activity extends ObserverRelayNotifier {
  @override
  ObserverRelayState build() => const ObserverRelayState.initial();

  void start(String channel) => complete(channel, 4, kind: 'turn_started');

  void complete(String channel, int seq, {String kind = 'turn_completed'}) {
    state = ObserverRelayState(
      connection: ObserverConnectionState.open,
      framesByAgent: {
        'agent': [
          ObserverFrame(
            seq: seq,
            timestamp: DateTime.now()
                .toUtc()
                .add(Duration(seconds: seq))
                .toIso8601String(),
            kind: kind,
            channelId: channel,
          ),
        ],
      },
    );
  }
}

void main() {
  test(
    'Solo queue checks unresolved and longer names before delivery',
    () async {
      final row = <String, dynamic>{'text': 'ask @Bo Smith and @Sam'};
      saveQueueMentions(row, [(start: 4, end: 7, pubkey: 'short')]);
      expect(QueueNames([], loading: true).forRow(row), isNull);
      final names = QueueNames([
        ('short', 'Bo'),
        ('long', 'Bo Smith'),
        ('one', 'Sam'),
        ('two', 'Sam'),
      ], loading: false);
      expect(names.forRow(row), {'long', 'one', 'two'});
      row['text'] = 'ask @Bo Smith and @unknown';
      expect(names.forRow(row), {'long'});
      row['text'] =
          'Example `ping @Sam now` and [ask @Sam now](https://example.org)';
      expect(names.forRow(row), isEmpty);
      row['text'] = 'ask @Helper @Carol today';
      saveQueueMentions(row, [
        (start: 4, end: 11, pubkey: 'helper'),
        (start: 12, end: 18, pubkey: 'carol'),
      ]);
      moveQueueMentions(
        row,
        'ask @Carol today',
        const TextSelection(baseOffset: 4, extentOffset: 12),
        const TextSelection.collapsed(offset: 4),
        const [],
      );
      expect(queueMentions(row), [(start: 4, end: 10, pubkey: 'carol')]);
      final partial = QueueNames(
        [('helper', 'Helper'), ('carol', '')],
        loading: false,
        aliases: const [('carol', 'Different label')],
      );
      expect(partial.forRow({'text': 'ask @Carol'}), contains('carol'));
      expect(
        partial.forRow({
          'text': '[ping @Carol]\n\n[ping @carol]: https://example.org',
        }),
        contains('carol'),
      );
      final oldLabel = <String, dynamic>{
        'text': 'ask @Helper Smith today',
        'queueLabels': {'carol': 'Alpha'},
      };
      partial.forRow(oldLabel);
      expect(partial.unlocated(oldLabel), contains('carol'));
      expect(partial.forRow({'text': 'dev@example.org'}), isEmpty);
      for (final literal in [
        'ping @',
        'ping @ today',
        'ping [x](@Carol) now',
        '[ping @Carol now][site]\n\n[site]: https://example.org',
        '`ping @Carol now`',
        '``ping @Carol now``',
        '~~~\nping @Carol now\n~~~',
        '[ping @Carol now](https://example.org)',
      ]) {
        expect(partial.forRow({'text': literal}), isEmpty, reason: literal);
        expect(
          partial.forRow({'text': '$literal\nask @Carol'}),
          contains('carol'),
        );
      }
      expect(partial.forRow({'text': 'ask @Helper'}), {'helper'});
      const original = 'Please ask @Bo Smith today';
      const replacement = 'Consult @Bo Smith tomorrow';
      row['text'] = original;
      saveQueueMentions(row, [(start: 11, end: 20, pubkey: 'smith')]);
      moveQueueMentions(
        row,
        replacement,
        TextSelection(baseOffset: 0, extentOffset: original.length),
        TextSelection.collapsed(offset: replacement.length),
        const [],
      );
      row['text'] = replacement;
      expect(queueMentions(row), isEmpty);
      final incomplete = QueueNames([
        ('bo', 'Bo'),
        ('smith', ''),
      ], loading: false);
      expect(incomplete.forRow(row), {'bo', 'smith'});
      expect(names.forRow(row), {'long'});
      expect(incomplete.forRow({'text': 'Consult @Bo.'}), {'bo'});
      expect(
        incomplete.forRow({'text': '``Consult @Bo Smith tomorrow``'}),
        isEmpty,
      );
      expect(
        incomplete.forRow({
          'text': '[Consult @Bo Smith tomorrow](https://example.org)',
        }),
        isEmpty,
      );
      final reference = <String, dynamic>{
        'text': '[ping @Bo Smith]\n\n[ping @Bo smith]: https://example.org',
      };
      expect({
        ...incomplete.forRow(reference)!,
        ...incomplete.unlocated(reference),
      }, contains('smith'));
      final withAlias = QueueNames(
        [('bo', 'Bo')],
        loading: false,
        aliases: const [('outside', 'Bo Smith')],
      );
      expect(withAlias.forRow(row), {'bo', 'outside'});
      saveQueueMentions(row, [(start: 8, end: 11, pubkey: 'bo')]);
      expect(incomplete.forRow(row), {'bo', 'smith'});
      final collision = QueueNames(
        [('bo', 'Bo'), ('smith', '')],
        loading: false,
        aliases: const [('outside', 'Bo.Smith Jr')],
      );
      for (final prefix in ['Consult ', 'word ' * 250]) {
        final draft = <String, dynamic>{
          'text': '$prefix@Bo.Smith Jr',
          'queueLabels': {'smith': 'Bo.Smith'},
        };
        final done = Completer<void>();
        final keys = collision.forRow(draft, onReady: done.complete);
        if (keys == null) await done.future;
        expect(collision.forRow(draft), {'bo', 'smith', 'outside'});
      }
      expect(incomplete.forRow({'text': 'Consult @Bo++'}), {'smith'});
      final upgraded = <String, dynamic>{
        'text': 'Consult @Bo Smith tomorrow',
        'mentions': <String>[],
      };
      final upgradedSources = <QueueRow>[
        {
          'text': '@Bo Smith second',
          'mentions': ['smith', 'scout'],
        },
        {
          'text': '@Carol third',
          'mentions': ['carol'],
        },
      ];
      await prepareQueueNames(upgradedSources);
      rememberQueueNames(upgraded, upgradedSources);
      final roster = QueueNames([
        ('bo', 'Bo'),
        ('smith', ''),
        ('carol', ''),
        ('scout', 'Scout'),
      ], loading: false);
      expect(roster.forRow(upgraded), {'bo', 'smith'});
      final directory = QueueNames(
        [('bo', 'Bo'), ('carol', ''), ('design', 'Design @Ops')],
        loading: false,
        aliases: const [('helper', 'Helper')],
      );
      expect(directory.forRow({'text': 'ask @Helper'}), {'helper'});
      expect(directory.forRow({'text': 'ask @Design @Ops.'}), {'design'});
      expect(
        directory.forRow({
          'text': 'ask @Bo today',
          'mentions': ['bo', 'carol'],
          'queueLabels': {'carol': 'Carol'},
          'reservedRanges': [
            [4, 7, 'bo'],
          ],
        }),
        {'bo'},
      );
      for (final punctuation in ['.', '/', '+', '-']) {
        expect(
          incomplete.forRow({'text': 'ask @Bo${punctuation}Smith today'}),
          contains('smith'),
        );
      }
      final both = QueueNames(
        [('smith', ''), ('jr', '')],
        loading: false,
        aliases: const [('smith', 'Scout'), ('jr', 'Helper')],
      );
      expect(
        both.forRow({
          'text': 'Consult @Bo Smith Jr',
          'queueLabels': {'smith': 'Bo Smith', 'jr': 'Bo Smith Jr'},
        }),
        {'jr', 'smith'},
      );
      final hold = <String, dynamic>{
        'text': 'ask @Helper today',
        'queueLabels': {'carol': 'Carol', 'smith': 'Helper Smith'},
      };
      for (final current in [
        QueueNames([
          ('helper', 'Helper'),
          ('carol', ''),
          ('smith', ''),
        ], loading: false),
        QueueNames(
          [('carol', ''), ('smith', '')],
          loading: false,
          aliases: const [('helper', 'Helper')],
        ),
      ]) {
        hold['text'] = 'ask @Helper today';
        expect(current.forRow(hold), {'helper'});
        expect(current.unlocated(hold), {'carol', 'smith'});
        hold['text'] = 'ask @Helper';
        expect(current.forRow(hold), {'helper'});
        expect(
          current.unlocated(hold),
          current.known.contains('helper')
              ? isEmpty
              : equals({'carol', 'smith'}),
        );
        hold['text'] = 'ask @Helper Jones';
        expect(current.forRow(hold), {'helper'});
        expect(current.unlocated(hold), {'carol', 'smith'});
      }
      expect(
        partial.forRow({
          'text': 'ping [@Helper] now\n\n[@HELPER]: https://example.org',
        }),
        {'helper'},
      );
      expect(
        partial.forRow({
          'text': "ask @Helper's",
          'reservedRanges': [
            [4, 11, 'helper'],
          ],
          'bindings': [
            {'pubkey': 'helper', 'start': 4, 'end': 11},
          ],
        }),
        isEmpty,
      );
      for (final name in ['Helper.Bot', 'Design @Ops', 'Helper Smith.']) {
        final draft = <String, dynamic>{
          'text': 'ask @$name',
          'reservedRanges': [
            [4, 5 + name.length, 'full'],
          ],
          'queueLabels': {'full': name, 'carol': 'Carol'},
        };
        final lookup = QueueNames([
          ('short', name == 'Design @Ops' ? 'Design' : 'Helper'),
          ('full', ''),
          ('carol', ''),
        ], loading: false);
        expect(lookup.forRow(draft), contains('full'));
        expect(lookup.unlocated(draft), isEmpty);
      }
      final partialRoster = QueueNames([
        ('a', ''),
        ('h', 'Helper'),
      ], loading: false);
      expect(
        partialRoster.forRow({
          'agent': 'a',
          'mentions': ['a'],
          'queueLabels': {'a': 'Alpha'},
          'text': 'ask @Helper Smith today',
        }),
        contains('a'),
      );
      expect(
        QueueNames(
          [('h', '')],
          loading: false,
        ).forRow({'text': '[@Helper]\n\n[@helper]: https://example.org'}),
        contains('h'),
      );
      expect(
        both.forRow({
          'text': 'Consult @Bo Smith Jr',
          'queueLabels': {'jr': 'Bo Smith Jr'},
        }),
        containsAll(['jr', 'smith']),
      );
      for (final label in ['Helper.Bot', 'Design @Ops']) {
        final lookup = QueueNames([
          ('ops', 'Ops'),
          ('h', 'Helper'),
          ('full', ''),
        ], loading: false);
        expect(
          lookup.forRow({
            'text': 'ask @$label',
            'queueLabels': {'full': label},
          }),
          {'full'},
        );
      }
      final renamed = QueueNames([
        ('a', 'Former'),
        ('b', 'Helper'),
      ], loading: false);
      expect(
        renamed.forRow({
          'text': 'ask @Helper today',
          'reservedRanges': [
            [4, 11, 'a'],
          ],
        }),
        {'b'},
      );
      final longCode = <String, dynamic>{'text': 'edit'};
      final legacyRow = <String, dynamic>{
        'text': '${'code ' * 4000} @First',
        'mentions': ['one'],
      };
      await prepareQueueNames([legacyRow]);
      final restoredNames = <String, dynamic>{};
      rememberQueueNames(restoredNames, [legacyRow]);
      expect(jsonEncode(restoredNames), contains('first'));
      legacyRow['text'] = '@Second';
      await prepareQueueNames([legacyRow]);
      rememberQueueNames(restoredNames, [legacyRow]);
      expect(jsonEncode(restoredNames), contains('second'));
      final longCodeSources = <QueueRow>[
        {
          'text': '```\n${List.generate(4980, (i) => '@Foo$i').join(' ')}\n```',
          'mentions': List.generate(20, (i) => 'agent$i'),
        },
      ];
      await prepareQueueNames(longCodeSources);
      rememberQueueNames(longCode, longCodeSources);
      expect(jsonEncode(longCode).length, lessThan(100));
      final ready = Completer<void>();
      row['text'] = '`ping @Sam now` ' * 100 + 'ask @Bo Smith';
      expect(names.forRow(row, onReady: ready.complete), isNull);
      expect(names.forRow(row), isNull);
      await ready.future;
      expect(names.forRow(row), {'long'});
      final results = List.generate(8, (_) => Completer<void>());
      final holds = [
        for (final _ in results) {'text': '`x` ' * 254 + '@Sam'},
      ];
      for (final (i, hold) in holds.indexed) {
        expect(names.forRow(hold, onReady: results[i].complete), isNull);
      }
      await Future.wait(results.map((r) => r.future));
      for (final hold in holds) {
        expect(names.forRow(hold), {'one', 'two'});
      }
      names.forRow(
        {'text': '@Sam ' * 300},
        editing: true,
        onReady: () => fail('disposed'),
      );
      names.dispose();
    },
  );
  test(
    'migrates the old queue and restores large edits with independent encrypted rows',
    () async {
      final key = Uint8List(32);
      const scope = 'account/community/chat';
      final legacy = {
        'text': 'legacy',
        'mentions': [],
        'media': [],
        'agent': 'agent',
      };
      SharedPreferences.setMockInitialValues({
        'solo-follow-ups.v1.$scope': nip44Encrypt(key, jsonEncode([legacy])),
      });
      final prefs = await SharedPreferences.getInstance();
      final directory = await Directory.systemTemp.createTemp('solo-queue');
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/queue.sqlite';
      final blockedPath = '${directory.path}/blocked';
      await Directory(blockedPath).create();
      final recovering = SoloQueueStore(
        'recover',
        prefs,
        () => key,
        null,
        path: blockedPath,
      );
      await expectLater(recovering.ready, throwsA(anything));
      expect(recovering.restoreFailed, isTrue);
      expect(await recovering.readyForOrderedOutbox(), isFalse);
      await Directory(blockedPath).delete();
      await recovering.ensureReady();
      expect(recovering.restoreFailed, isFalse);
      expect(await recovering.readyForOrderedOutbox(), isTrue);
      recovering.dispose();
      final container = ProviderContainer(
        overrides: [queueDatabasePath.overrideWithValue(path)],
      );
      addTearDown(container.dispose);
      final db = container.read(queueDatabase);
      final store = SoloQueueStore(scope, prefs, () => key, db, path: path);
      await store.ready;
      expect(store.rows.single, legacy);
      store.editing = {...legacy, 'text': '😀' * 20000};
      await store.save();
      expect(prefs.containsKey(store.oldKey), isFalse);
      final before =
          (jsonDecode(db.select('SELECT ids FROM queue_order').single['ids'])
              as List);
      expect(before, hasLength(2));
      expect(
        SoloQueueStore(scope, prefs, () => key, db).editing!['text'],
        '😀' * 20000,
      );
      store.editing!['text'] = 'changed';
      await store.save();
      final after =
          (jsonDecode(db.select('SELECT ids FROM queue_order').single['ids'])
              as List);
      expect(after.first, before.first);
      expect(after.last, isNot(before.last));
      final reopened = SoloQueueStore(scope, prefs, () => key, db);
      expect(reopened.rows.single, {
        ...legacy,
        'queueId': store.rows.single['queueId'],
      });
      expect(reopened.editing!['position'], 1);
      expect(reopened.editing!['text'], 'changed');
      reopened.editing = null;
      reopened.rows.insert(0, {...legacy, 'held': true, 'text': 'unfinished'});
      await reopened.save();
      // Older readers deliver every non-edit entry in this index.
      final ids = jsonDecode(
        db.select('SELECT ids FROM queue_order WHERE scope=?', [
              scope,
            ]).single['ids']
            as String,
      );
      expect(ids, [before.first]);
      expect(
        SoloQueueStore(scope, prefs, () => key, db).rows.map((r) => r['text']),
        ['unfinished', 'legacy'],
      );
      reopened.rows.insert(0, {...legacy, 'text': 'independent'});
      await reopened.save();
      // An older writer delivered only the independent predecessor.
      db.execute('UPDATE queue_order SET ids=? WHERE scope=?', [
        jsonEncode(ids),
        scope,
      ]);
      expect(
        SoloQueueStore(scope, prefs, () => key, db).rows.map((r) => r['text']),
        ['unfinished', 'legacy'],
      );

      reopened.rows.insert(0, {...legacy, 'text': 'independent'});
      reopened.rows.insert(3, {...legacy, 'text': 'another', 'held': true});
      reopened.editing = {...legacy, 'position': 2};
      await reopened.save();
      db.execute('UPDATE queue_order SET ids=? WHERE scope=?', [
        jsonEncode(ids),
        scope,
      ]);
      final reduced = SoloQueueStore(scope, prefs, () => key, db);
      expect(reduced.editing!['position'], 0);
      expect(reduced.rows.map((r) => r['text']), [
        'unfinished',
        'another',
        'legacy',
      ]);
      reduced.dispose();
      reopened.rows
        ..clear()
        ..add({...legacy, 'text': 'B'});
      reopened.editing = {...legacy, 'text': 'A revised', 'position': 0};
      await reopened.save();
      // The old client sees B alone and writes its active edit in queue_order.
      final oldEdit = jsonEncode({
        'edit': true,
        'row': {...legacy, 'text': 'B revised', 'position': 0},
      });
      db.execute('UPDATE queue_records SET chunks=? WHERE scope=? AND id=?', [
        jsonEncode([nip44Encrypt(key, base64Encode(utf8.encode(oldEdit)))]),
        scope,
        reopened.records[jsonEncode({'row': reopened.rows.single})],
      ]);
      final both = SoloQueueStore(scope, prefs, () => key, db);
      await both.save();
      both.dispose();
      final recovered = SoloQueueStore(scope, prefs, () => key, db);
      expect(recovered.editing!['text'], 'B revised');
      expect(recovered.rows.single['text'], 'A revised');
      expect(recovered.rows.single['held'], true);
      expect(recovered.editing!['position'], 1);
      expect(db.select('SELECT ids FROM queue_order').single['ids'], '[]');
      // The previous build moves an unpositioned edit to the end.
      recovered.rows
        ..clear()
        ..add({...legacy, 'text': 'B1'})
        ..add({...legacy, 'text': 'B2'});
      recovered.editing = {...legacy, 'text': 'A revised', 'position': 0};
      await recovered.save();
      recovered.dispose();
      final oldIds =
          jsonDecode(db.select('SELECT ids FROM queue_order').single['ids'])
              as List;
      final b1 = jsonEncode({
        'edit': true,
        'row': {...legacy, 'text': 'B1 revised'},
      });
      db.execute('UPDATE queue_records SET chunks=? WHERE scope=? AND id=?', [
        jsonEncode([nip44Encrypt(key, base64Encode(utf8.encode(b1)))]),
        scope,
        oldIds.first,
      ]);
      db.execute('UPDATE queue_order SET ids=? WHERE scope=?', [
        jsonEncode(oldIds.reversed.toList()),
        scope,
      ]);
      final resumed = SoloQueueStore(scope, prefs, () => key, db);
      expect(resumed.rows.first['text'], 'A revised');
      expect(
        resumed.editing!['position'],
        lessThanOrEqualTo(resumed.rows.indexWhere((r) => r['text'] == 'B2')),
      );
      resumed.dispose();
    },
  );
  for (final reject in [true, false]) {
    test(
      'Cancel preserves only committed online submissions (reject=$reject)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final db = container.read(queueDatabase);
        SoloQueueStore reopen() =>
            SoloQueueStore('online', prefs, () => Uint8List(32), db);
        final store = reopen();
        store.rows.add({'text': 'cancel me'});
        await store.save();
        final row = <String, dynamic>{'text': 'online'};
        store.submitting.add(row);
        store.rows.add(row);
        if (reject) {
          db.execute(
            "CREATE TEMP TRIGGER reject_online BEFORE INSERT ON queue_records BEGIN SELECT RAISE(ABORT, 'reject'); END",
          );
        }
        final write = store.save(submission: row);
        final checked = reject ? expectLater(write, throwsA(anything)) : write;
        final cleanup = store.pending.then(
          (_) => db.execute('DROP TRIGGER IF EXISTS reject_online'),
        );
        store.rows.removeAt(0);
        final cancel = store.save();
        await Future.wait([checked, cleanup, cancel]);
        expect(reopen().rows.map((row) => row['text']), [
          if (!reject) 'online',
        ]);
      },
    );
  }

  for (final reject in [true, false]) {
    test(
      'Solo replacement and overlapping Cancel preserve the editor on failure reject=$reject',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final db = container.read(queueDatabase);
        SoloQueueStore reopen() =>
            SoloQueueStore('replace', prefs, () => Uint8List(32), db);
        final store = reopen();
        final editor = <String, dynamic>{
          'text': 'changed',
          'position': 1,
          'draftId': 'id',
        };
        store.editing = editor;
        store.rows.add({'text': 'cancel'});
        await store.save();
        final replacement = <String, dynamic>{'text': 'sent', 'draftId': 'id'};
        store.editing = null;
        store.submitting.add(replacement);
        store.replacements[replacement] = editor;
        store.rows.add(replacement);
        if (reject) {
          db.execute(
            "CREATE TEMP TRIGGER reject_edit BEFORE INSERT ON queue_records BEGIN SELECT RAISE(ABORT, 'reject'); END",
          );
        }
        final write = store.save(submission: replacement);
        final checked = reject ? expectLater(write, throwsA(anything)) : write;
        final cleanup = store.pending.then(
          (_) => db.execute('DROP TRIGGER IF EXISTS reject_edit'),
        );
        store.rows.removeAt(0);
        await Future.wait([checked, cleanup, store.save()]);
        final restored = reopen();
        expect(restored.committedDraftIds, {'id'});
        expect(restored.rows.map((row) => row['text']), [if (!reject) 'sent']);
        expect(restored.editing?['text'], reject ? 'changed' : null);
        if (reject) expect(restored.editing?['position'], 0);
      },
    );
  }

  test(
    'Solo downgrade matches duplicate survivors around holds and open edits',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final db = container.read(queueDatabase);
      SoloQueueStore reopen() =>
          SoloQueueStore('duplicate', prefs, () => Uint8List(32), db);
      final store = reopen();
      store.rows.addAll([
        {'text': 'B'},
        {'text': 'A1', 'held': true},
        {'text': 'A2'},
        {'text': 'B'},
      ]);
      store.editing = {'text': 'A draft', 'position': 1};
      await store.save();
      final ids =
          jsonDecode(db.select('SELECT ids FROM queue_order').single['ids'])
              as List;
      db.execute('UPDATE queue_order SET ids=?', [
        jsonEncode(ids.skip(1).toList()),
      ]);
      final restored = reopen();
      expect(restored.rows.first['text'], 'A1');
      expect(restored.editing!['position'], 0);
      store.editing = null;
      store.rows
        ..clear()
        ..addAll([
          {'text': 'B'},
          {'text': 'prerequisite'},
          {'text': 'hold', 'held': true},
          {'text': 'later'},
        ]);
      await store.save();
      final order =
          jsonDecode(db.select('SELECT ids FROM queue_order').single['ids'])
              as List;
      db.execute('UPDATE queue_order SET ids=?', [
        jsonEncode([...order, order.first]),
      ]);
      final appended = reopen();
      expect(appended.rows.map((r) => r['text']), [
        'B',
        'prerequisite',
        'hold',
        'later',
        'B',
      ]);
      appended.dispose();
      final edit = jsonEncode({
        'edit': true,
        'row': {'text': 'later revised'},
      });
      db.execute('INSERT INTO queue_records(scope,id,chunks) VALUES(?,?,?)', [
        'duplicate',
        'older',
        jsonEncode([
          nip44Encrypt(Uint8List(32), base64Encode(utf8.encode(edit))),
        ]),
      ]);
      db.execute('UPDATE queue_order SET ids=?', [
        jsonEncode([...order.take(2), 'older']),
      ]);
      db.execute('UPDATE queue_order SET ids=?', [
        jsonEncode([order[1], order[2], 'older']),
      ]);
      final appendedEdit = reopen();
      expect(appendedEdit.editing!['position'], 3);
      appendedEdit.dispose();
      db.execute('UPDATE queue_order SET ids=?', [
        jsonEncode([...order.take(2), 'older']),
      ]);
      final opened = reopen();
      expect(opened.editing!['position'], 3);
      opened.dispose();
      db.execute('UPDATE queue_order SET ids=?', [
        jsonEncode([order[1], 'older']),
      ]);
      final drained = reopen();
      expect(drained.editing!['position'], 2);
      drained.dispose();
      // Two original rows are gone. The edit belongs before the hold,
      // even though main appended it after the last visible row.
      final moved = jsonEncode({
        'edit': true,
        'row': {...store.rows[1], 'text': 'prerequisite revised'},
      });
      db.execute('UPDATE queue_records SET chunks=? WHERE id=?', [
        jsonEncode([
          nip44Encrypt(Uint8List(32), base64Encode(utf8.encode(moved))),
        ]),
        'older',
      ]);
      db.execute('UPDATE queue_order SET ids=?', [
        jsonEncode([order.last, 'older']),
      ]);
      final early = reopen();
      expect(early.editing!['position'], 0);
      expect(early.rows.first['text'], 'hold');
      early.dispose();
      restored.dispose();
      store.dispose();
    },
  );
  testWidgets(
    'unrelated frames skip the composer and overlapping rows stay ordered',
    (tester) async {
      SharedPreferences.setMockInitialValues({'solo-queue-follow-ups': true});
      final prefs = await SharedPreferences.getInstance();
      final profiles = _Profiles();
      final activity = _Activity();
      final container = ProviderContainer(
        overrides: [
          userCacheProvider.overrideWith(() => profiles),
          savedPrefsProvider.overrideWithValue(prefs),
          meSyncProvider.overrideWithValue(_Sync()),
          observerRelayProvider.overrideWith(() => activity),
        ],
      );
      addTearDown(container.dispose);
      var builds = 0;
      late Future<void> Function(String, List<String>) submitMessage;
      final sent = <String>[];
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: SoloFollowUps(
                scope: 'ordered',
                queueNames: QueueNames(
                  [
                    (compactKey, '12345678…cdef'),
                    ('idle', 'Helper'),
                    ('short', 'Bo'),
                    ('smith', ''),
                    ('carol', 'Carol'),
                  ],
                  loading: false,
                  aliases: const [(compactKey, 'Scout')],
                ),
                channelId: 'chat',
                agent: 'agent',
                agents: const {'agent', 'c', 'd'},
                connected: true,
                busy: false,
                busyAgents: const {'agent'},
                composer:
                    (submit, [text, queue, onEditChanged, removeEmptyEdit]) {
                      builds++;
                      submitMessage = (text, keys) => submit(text, keys);
                      return queue ?? const SizedBox();
                    },
                send: (text, keys, {mediaTags = const []}) async {
                  if (text == 'legacy') {
                    expect(keys, ['saved']);
                    expect(ComposerSendOrigin.implicitAgents, ['saved']);
                  }
                  sent.add(text);
                  ComposerSendOrigin.didInsertLocalMessage();
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final before = builds;
      activity.complete('elsewhere', 1);
      await tester.pumpAndSettle();
      expect(builds, before);
      final store = container.read(soloQueueStore('ordered'));
      expect(await store.readyForOrderedOutbox({'agent'}), isFalse);
      expect(await store.readyForOrderedOutbox({'carol'}), isTrue);
      store.rows.add({
        'held': true,
        'text': 'ask @Bo Smith tomorrow',
        'mentions': ['agent'],
        'agent': 'agent',
        'media': [],
      });
      store.changed();
      for (var i = 0; i < 12; i++) {
        await tester.pump();
      }
      expect(profiles.checks, 1);
      expect(await store.readyForOrderedOutbox({compactKey}), isFalse);
      profiles.verified.complete(false);
      await tester.pumpAndSettle();
      expect(await store.readyForOrderedOutbox({compactKey}), isFalse);
      profiles.verified = Completer<bool>();
      store.retryNames();
      await tester.pumpAndSettle();
      expect(profiles.checks, 2);
      var wakes = 0;
      void released() => wakes++;
      store.releaseListeners.add(released);
      profiles.verified.complete(true);
      await tester.pumpAndSettle();
      expect(await store.readyForOrderedOutbox({compactKey}), isTrue);
      expect(profiles.checks, 2);
      expect(wakes, greaterThan(0));
      store.releaseListeners.remove(released);
      final settled = builds;
      for (var i = 0; i < 12; i++) {
        await tester.pump();
      }
      expect(builds, settled);
      await container.read(followUpBehavior.notifier).setQueued(false);
      final restore = Completer<void>();
      store.ready = restore.future;
      var enqueued = false;
      final retry = ComposerSendOrigin.withOfflineOutbox(
        'recovered',
        () async {
          enqueued = true;
        },
        () => fail('No committed row'),
        () => submitMessage('retry', ['agent']),
        retry: true,
      );
      await tester.pump();
      expect(enqueued, isFalse);
      final failed = expectLater(retry, throwsStateError);
      restore.completeError(StateError('restore failed'));
      await failed;
      expect(enqueued, isFalse);
      await ComposerSendOrigin.withOfflineOutbox(
        'plain-only',
        () async {
          enqueued = true;
        },
        () => fail('not in Solo'),
        () => submitMessage('regular', ['agent']),
        retry: true,
      );
      expect(enqueued, isTrue);
      await container.read(followUpBehavior.notifier).setQueued(true);
      String? marker;
      await ComposerSendOrigin.withOfflineOutbox(
        'plain-new',
        () async {
          expect(marker, 'ordered-');
        },
        () => fail('not in Solo'),
        () => submitMessage('fresh', ['agent']),
        retry: false,
        reserve: (prefix) async {
          marker = prefix;
          return 'ordered-new';
        },
      );
      expect(marker, 'ordered-');
      store.ready = Future.value();
      marker = null;
      await ComposerSendOrigin.withOfflineOutbox(
        'plain-next',
        () async {
          expect(marker, 'ordered-');
        },
        () => fail('must follow fresh'),
        () => submitMessage('next', ['agent']),
        retry: false,
        behindRecovery: true,
        reserve: (prefix) async {
          marker = prefix;
          return 'ordered-next';
        },
      );
      expect(store.rows.single['held'], true);
      store.rows.clear();
      await ComposerSendOrigin.withOfflineOutbox(
        'solo-retry',
        () async => fail('busy recipient'),
        () {},
        () => submitMessage('busy retry', ['agent', 'other']),
        retry: true,
      );
      expect(store.rows.single['text'], 'busy retry');
      store.rows.clear();
      await store.save();
      store.rows.add({
        'text': 'uncertain',
        'mentions': ['x'],
        'agent': 'x',
        'media': [],
        'unconfirmed': true,
      });
      for (final keys in [
        ['agent', 'b'],
        ['b', 'c'],
        ['d'],
      ]) {
        store.rows.add({
          'text': keys.join(','),
          'mentions': keys,
          if (keys.first != 'agent') 'agents': keys,
          'media': [],
          'agent': keys.first,
        });
      }
      store.changed();
      await tester.pumpAndSettle();
      expect(sent, ['d']);
      await tester.pump(const Duration(seconds: 9));
      await tester.pumpAndSettle();
      expect(sent, ['d']);
      store.rows.add({
        'text': 'legacy',
        'mentions': [],
        'agent': 'saved',
        'media': [],
      });
      store.changed();
      await tester.pumpAndSettle();
      expect(sent, ['d', 'legacy']);
      await submitMessage('external', ['b']);
      await submitMessage('same', ['x']);
      await submitMessage('independent', ['free']);
      await tester.pumpAndSettle();
      expect(sent, ['d', 'legacy', 'independent']);
      expect(
        store.rows.map((row) => row['text']),
        containsAll(['same', 'external']),
      );
      store.rows.clear();
      for (final name in ['first', 'second']) {
        store.rows.add({
          'text': name,
          'agent': 'idle',
          'mentions': ['idle'],
          'media': [],
          'held': name == 'first',
        });
      }
      store.changed();
      await tester.pumpAndSettle();
      store.preparingEdit = true;
      enqueued = false;
      await ComposerSendOrigin.withOfflineOutbox(
        'plain-carol',
        () async {
          enqueued = true;
        },
        () => fail('unrelated recipient should use the outbox'),
        () => submitMessage('independent', ['carol']),
        retry: false,
      );
      expect(enqueued, isTrue);
      store.preparingEdit = false;
      await tester.tap(find.text('first'));
      await tester.pumpAndSettle();
      expect(sent, isNot(contains('second')));
      final db = container.read(queueDatabase);
      void rejectIndex() => db.execute(
        "CREATE TEMP TRIGGER reject_index BEFORE INSERT ON queue_order BEGIN SELECT RAISE(ABORT, 'reject'); END",
      );
      final gate = Completer<void>();
      store.pending = gate.future;
      rejectIndex();
      await tester.tap(find.text('Keep queued'));
      await tester.pump();
      await tester.tap(find.text('second'));
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();
      db.execute('DROP TRIGGER reject_index');
      expect(store.editing?['text'], 'first');
      expect(store.rows.single['text'], 'second');
      expect(store.error, contains('save this edit'));
      store.rows.add({
        'text': 'independent retry',
        'mentions': ['carol'],
        'agent': 'carol',
        'media': [],
      });
      await tester.tap(find.text('Keep queued'));
      await tester.pumpAndSettle();
      expect(store.error, isNull);
      expect(sent.last, 'independent retry');
      rejectIndex();
      await tester.tap(find.byTooltip('Queued message options').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel').first);
      await tester.pumpAndSettle();
      db.execute('DROP TRIGGER reject_index');
      expect(store.rows.map((row) => row['text']), ['first', 'second']);
      expect(await store.readyForOrderedOutbox(), isFalse);
      final afterFailure = SoloQueueStore(
        'ordered',
        prefs,
        () => Uint8List(32),
        db,
      );
      expect(afterFailure.rows.map((row) => row['text']), ['first', 'second']);
      afterFailure.dispose();
      expect(sent, isNot(contains('second')));
      store.rows.insert(0, {
        'text': 'other',
        'agent': 'other',
        'mentions': ['other'],
        'media': [],
        'held': true,
      });
      store.changed();
      await tester.pumpAndSettle();
      await tester.tap(find.text('first'));
      await tester.pumpAndSettle();
      store.rows.first.remove('held');
      store.changed();
      await tester.pumpAndSettle();
      expect(sent.last, 'other');
      await tester.tap(find.text('Keep queued'));
      await tester.pumpAndSettle();
      expect(store.rows.map((r) => r['text']), ['first', 'second']);
      store.rows.first.addAll({
        'text': 'ask @Helper',
        'reserved': ['scout'],
      });
      store.changed();
      await tester.pumpAndSettle();
      await tester.tap(find.text('second'));
      while (store.preparingEdit) {
        await tester.runAsync(() => Future<void>(() {}));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      store.failEdit(store.editing!, 'Failed Keep');
      await submitMessage('revised second', ['idle']);
      expect(store.error, isNull);
      await tester.pumpAndSettle();
      expect(sent, isNot(contains('revised second')));
      store.rows.first['text'] = 'Example `ping @Helper now`';
      store.changed();
      await tester.pumpAndSettle();
      expect(sent.last, 'revised second');
      // Once Helper's profile is available, a legacy unlocated key only
      // counts when the remaining draft still names that agent.
      store.rows.first.addAll({
        'text': 'ask @unknown',
        'reserved': ['scout', 'idle'],
        'reservedUnknown': ['idle'],
        'implicit': ['scout'],
      });
      store.rows.add({
        'text': 'after refresh',
        'mentions': ['idle'],
        'agent': 'idle',
        'media': [],
      });
      store.changed();
      await tester.pump(const Duration(seconds: 9));
      await tester.pumpAndSettle();
      expect(sent.last, 'after refresh');
      store.rows.first.addAll({
        'text': 'Consult @Bo Smith tomorrow',
        'reserved': ['scout', 'short'],
        'reservedUnknown': [],
      });
      store.changed();
      await tester.pumpAndSettle();
      const chip = '@Bo Smith second';
      await ComposerSendOrigin.withDraft(
        chip,
        [
          {'start': 0, 'end': 9, 'pubkey': 'smith', 'label': 'Bo Smith'},
        ],
        chip,
        () => submitMessage(chip, ['smith']),
        schedulingRanges: [
          [0, 9, 'smith'],
        ],
      );
      expect(store.rows.last['text'], chip);
      await tester.pumpAndSettle();
      expect(sent, isNot(contains(chip)));
      store.rows.removeWhere((r) => r['text'] == chip);
      const email = 'Send to dev@example.org';
      store.rows.addAll([
        {'text': email, 'agent': 'smith', 'mentions': [], 'media': []},
        {
          'text': 'Independent',
          'agent': 'carol',
          'mentions': ['carol'],
          'media': [],
        },
      ]);
      store.changed();
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(sent.last, 'Independent');
      expect(sent, isNot(contains(email)));
      store.rows.first['text'] = 'Consult tomorrow';
      store.changed();
      await tester.pumpAndSettle();
      expect(sent.last, email);
    },
  );

  testWidgets(
    'completion or expired agent activity releases one follow-up at a time',
    (tester) async {
      SharedPreferences.setMockInitialValues({'solo-queue-follow-ups': true});
      final prefs = await SharedPreferences.getInstance();
      final activity = _Activity();
      final container = ProviderContainer(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          meSyncProvider.overrideWithValue(_Sync()),
          observerRelayProvider.overrideWith(() => activity),
        ],
      );
      addTearDown(container.dispose);
      final origins = <Rect?>[];
      final sent = <String>[];
      final destinations = <String>[];
      var number = 0;
      Future<void> showAgent(String agent) => tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: ThemeData(platform: TargetPlatform.iOS),
            home: Scaffold(
              body: SoloFollowUps(
                scope: 'identity/chat',
                channelId: 'chat',
                agent: agent,
                connected: true,
                busy: false,
                composer:
                    (submit, [text, queue, onEditChanged, removeEmptyEdit]) =>
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ?queue,
                            if (text == '' && removeEmptyEdit != null)
                              TextButton(
                                onPressed: removeEmptyEdit,
                                child: const Text('Remove queued message'),
                              ),
                            if (text != null)
                              TextFormField(
                                initialValue: text,
                                onChanged: onEditChanged,
                                onFieldSubmitted: (v) => submit(v, []),
                              )
                            else
                              TextButton(
                                onPressed: () =>
                                    submit('message ${++number}', []),
                                child: const Text('Submit'),
                              ),
                          ],
                        ),
                send: (text, mentions, {mediaTags = const []}) async {
                  origins.add(ComposerSendOrigin.current);
                  ComposerSendOrigin.didInsertLocalMessage();
                  sent.add(text);
                  destinations.add(agent);
                },
              ),
            ),
          ),
        ),
      );
      await showAgent('agent');
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('Submit'));
        await tester.pumpAndSettle();
      }
      expect(sent, ['message 1']);
      expect(find.bySemanticsLabel('Queued follow-ups'), findsOneWidget);
      final queue = find.descendant(
        of: find.bySemanticsLabel('Queued follow-ups'),
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(queue).position;
      expect(position.maxScrollExtent, 0);
      expect(position.physics.shouldAcceptUserOffset(position), isFalse);
      final drag = await tester.startGesture(tester.getCenter(queue));
      await drag.moveBy(const Offset(0, 40));
      await tester.pump();
      expect(position.pixels, 0);
      await drag.up();
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 240);
      addTearDown(tester.view.reset);
      await tester.pumpAndSettle();
      final overflow = tester.state<ScrollableState>(queue).position;
      expect(overflow.maxScrollExtent, greaterThan(0));
      await tester.drag(queue, const Offset(0, -60));
      await tester.pumpAndSettle();
      expect(overflow.pixels, greaterThan(0));
      tester.view.reset();
      await tester.pumpAndSettle();
      activity.complete('other', 1);
      await tester.pumpAndSettle();
      expect(sent, ['message 1']);
      final pill = tester.widget<QueuedFollowUpRow>(
        find.byType(QueuedFollowUpRow).first,
      );
      final expectedOrigin = tester.getRect(find.byKey(pill.surfaceKey!));
      activity.complete('chat', 2);
      await tester.pump();
      await tester.pump();
      expect(find.text('Sending…'), findsNothing);
      final controls = find.descendant(
        of: find.byType(QueuedFollowUpRow).first,
        matching: find.byType(AnimatedOpacity),
      );
      expect(tester.widget<AnimatedOpacity>(controls).opacity, 0);
      await tester.pumpAndSettle();
      expect(sent, ['message 1', 'message 2']);
      expect(origins.last, expectedOrigin);
      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
      expect(sent, ['message 1', 'message 2', 'message 3']);
      expect(find.bySemanticsLabel('Queued follow-ups'), findsNothing);

      activity.start('chat');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('message 4'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextFormField>(find.byType(TextFormField)).initialValue,
        'message 4',
      );
      expect(find.text('Editing queued message'), findsNothing);
      expect(find.text('Cancel'), findsNothing);
      expect(find.bySemanticsLabel('Queued follow-ups'), findsNothing);
      await tester.enterText(find.byType(TextFormField), 'Requeued follow-up');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('Requeued follow-up'), findsOneWidget);
      await tester.tap(find.byTooltip('Queued message options'));
      await tester.pumpAndSettle();
      expect(
        tester.getCenter(find.text('Send now')).dy,
        lessThan(tester.getCenter(find.text('Edit')).dy),
      );
      expect(
        tester.getCenter(find.text('Edit')).dy,
        lessThan(tester.getCenter(find.text('Cancel')).dy),
      );
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      activity.complete('chat', 5);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'Edited follow-up');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Queued follow-ups'), findsNothing);
      expect(sent.last, 'Edited follow-up');
      activity.start('chat');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Queued message options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Queued follow-ups'), findsNothing);
      expect(sent.last, 'Edited follow-up');
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Queued message options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send now'));
      await tester.pumpAndSettle();
      expect(sent.last, 'message 6');
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      activity.complete('chat', 8, kind: 'turn_liveness');
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 20));
      expect(sent.last, 'message 6');
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(sent.last, 'message 7');
      expect(find.bySemanticsLabel('Queued follow-ups'), findsNothing);
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      await showAgent('second');
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
      expect(sent.last, 'message 9');
      await tester.tap(find.text('message 8'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextFormField),
        'edited for first agent',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
      expect(sent.last, 'message 9');
      expect(find.text('edited for first agent'), findsOneWidget);
      await showAgent('agent');
      activity.complete('chat', 10);
      await tester.pumpAndSettle();
      expect(sent.last, 'edited for first agent');
      expect(destinations.last, 'agent');
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('message 10'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '');
      await tester.pumpAndSettle();
      final removingStore = container.read(soloQueueStore('identity/chat'));
      final gate = Completer<void>();
      final db = container.read(queueDatabase);
      db.execute(
        "CREATE TEMP TRIGGER reject_remove BEFORE INSERT ON queue_order BEGIN SELECT RAISE(ABORT, 'reject'); END",
      );
      await tester.tap(find.text('Remove queued message'));
      await tester.pumpAndSettle();
      db.execute('DROP TRIGGER reject_remove');
      expect(removingStore.editing, isNotNull);
      expect(removingStore.error, contains('remove queued message'));
      removingStore.failEdit(removingStore.editing!, 'Failed Keep');
      removingStore.pending = gate.future;
      await tester.tap(find.text('Remove queued message'));
      await tester.pump();
      await tester.enterText(find.byType(TextFormField), 'new typing');
      gate.complete();
      await tester.pumpAndSettle();
      await removingStore.pending;
      expect(removingStore.error, isNull);
      final reopened = SoloQueueStore(
        'identity/chat',
        prefs,
        () => Uint8List(32),
        container.read(queueDatabase),
      );
      expect(reopened.editing?['text'], 'new typing');
      reopened.dispose();
      await tester.enterText(find.byType(TextFormField), '');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove queued message'));
      await tester.pumpAndSettle();
      expect(find.text('Submit'), findsOneWidget);
      expect(find.bySemanticsLabel('Queued follow-ups'), findsNothing);
      expect(sent.last, 'edited for first agent');
      await prefs.setBool('solo-queue-follow-ups', false);
      container.invalidate(followUpBehavior);
      await tester.pumpAndSettle();
      final pendingSubmit = tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Submit'))
          .onPressed!;
      await showAgent('second');
      pendingSubmit();
      await tester.pumpAndSettle();
      expect(sent.last, 'message 11');
      expect(destinations.last, 'agent');
    },
  );
}
