import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'fake_buzz_v1_relay.dart';

ActivityRow _row(String id, {required int at}) =>
    parseActivityRow(channelRow(id, at: at, unread: true))!;

/// Rows that throw when read: a save with changes must not touch them.
class _UnreadableRows extends MapBase<String, ActivityRow> {
  @override
  ActivityRow? operator [](Object? key) => throw StateError('read');
  @override
  void operator []=(String key, ActivityRow value) => throw StateError('read');
  @override
  void clear() => throw StateError('read');
  @override
  Iterable<String> get keys => throw StateError('read');
  @override
  ActivityRow? remove(Object? key) => throw StateError('read');
}

void main() {
  late Directory root;
  const key = 'buzz.activity.v2:abc:https%3A%2F%2Frelay.example.org';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('activity_storage');
    addTearDown(() => root.delete(recursive: true));
  });

  File file() => activityStorageFile(root, key);

  SqliteActivityStorage open({int? maxRows, int? maxPages}) =>
      SqliteActivityStorage(
        Future.value(file()),
        maxRows: maxRows ?? maxActivitySavedRows,
        maxPages: maxPages ?? maxActivitySavedPages,
      );

  /// The rows the database holds, read straight from it.
  int savedRows() {
    final db = sqlite3.open(file().path);
    try {
      return db.select('SELECT count(*) AS n FROM rows').single['n'] as int;
    } finally {
      db.close();
    }
  }

  /// Every save, load and clear asked before it has run.
  Future<void> settle(SqliteActivityStorage storage) => storage.load();

  /// Waits until the file holds [marker], read by another storage so the
  /// writer's own state is left as its write left it.
  Future<void> written(String marker) async {
    for (var i = 0; i < 200; i++) {
      if ((await open().load())?.marker == marker) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('the file never held $marker');
  }

  test('a saved list loads again, with no message text', () async {
    final storage = open();
    storage.save(
      SavedActivity(
        rows: [_row('general', at: 2), _row('random', at: 1)],
        marker: '9.0',
        totals: const ActivityTotals(
          channel: 2,
          dm: 0,
          solo: 0,
          thread: 0,
          mention: 0,
        ),
      ),
    );
    await settle(storage);
    final loaded = await open().load();

    expect(loaded!.marker, '9.0');
    expect(loaded.rows.map((row) => row.key), [
      'channel:general',
      'channel:random',
    ]);
    expect(loaded.totals!.channel, 2);
    expect(
      utf8.decode(await file().readAsBytes(), allowMalformed: true),
      isNot(contains('hello')),
    );
  });

  test('encoding and decoding run off the UI isolate, and a save replaced '
      'before it starts is never encoded', () async {
    final runner = debugRunBuzzV1Decode;
    addTearDown(() => debugRunBuzzV1Decode = runner);
    var runs = 0;
    debugRunBuzzV1Decode = <T>(T Function() work) async {
      runs++;
      return work();
    };
    final storage = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'))
      ..save(SavedActivity(rows: [_row('a', at: 2)], marker: '2.0'));
    // One encode, then the load that waits for it decodes.
    expect((await storage.load())!.marker, '2.0');
    expect(runs, 2);
  });

  test('a list longer than the bound loads its most recent rows', () async {
    final storage = open(maxRows: 2)
      ..save(
        SavedActivity(
          rows: [
            _row('old', at: 1),
            _row('newest', at: 3),
            _row('newer', at: 2),
          ],
          marker: '9.0',
        ),
      );
    await settle(storage);
    final loaded = await open(maxRows: 2).load();
    expect(loaded!.rows.map((row) => row.id), ['newest', 'newer']);
  });

  test('a load only reads: rows past the bound stay for a write to trim, '
      'and a file it may not write still loads', () async {
    final storage = open()
      ..save(
        SavedActivity(
          rows: [for (var i = 1; i <= 5; i++) _row('r$i', at: i)],
          marker: '1.0',
        ),
      );
    await settle(storage);
    await Process.run('chmod', ['444', file().path]);
    addTearDown(() => Process.run('chmod', ['644', file().path]));
    final loaded = (await open(maxRows: 3).load())!;
    expect(loaded.rows.map((row) => row.id), ['r5', 'r4', 'r3']);
    expect(savedRows(), 5);
  });

  test('rows past the bound a load left out go at the next write, so a '
      'removal the list reads never lets one back in', () async {
    final storage = open()
      ..save(
        SavedActivity(
          rows: [for (var i = 1; i <= 5; i++) _row('r$i', at: i)],
          marker: '1.0',
        ),
      );
    await settle(storage);
    final bounded = open(maxRows: 3);
    final loaded = (await bounded.load())!;
    expect(loaded.rows.map((row) => row.id), ['r5', 'r4', 'r3']);
    // The relay removes two of the rows the list holds.
    bounded.save(
      SavedActivity(rows: [_row('r3', at: 3)], marker: '2.0'),
      changes: const ActivityChanges(removed: ['channel:r5', 'channel:r4']),
    );
    await bounded.idle;
    expect((await open().load())!.rows.map((row) => row.id), ['r3']);
  });

  test('rows tied at the bound: the load keeps the same rows it leaves in '
      'the database', () async {
    final storage = open(maxRows: 2)
      ..save(
        SavedActivity(
          rows: [
            for (final id in ['d', 'b', 'a', 'c']) _row(id, at: 5),
          ],
          marker: '1.0',
        ),
      );
    final loaded = (await storage.load())!;
    final db = sqlite3.open(file().path);
    addTearDown(db.close);
    expect(
      {for (final row in db.select('SELECT id FROM rows')) row['id']},
      {for (final row in loaded.rows) row.id},
    );
  });

  test('a row added and then removed at the bound leaves the bound, not one '
      'fewer: the database keeps what the list holds', () async {
    final rows = [_row('a', at: 1), _row('b', at: 2), _row('c', at: 3)];
    final storage = open(maxRows: 3)
      ..save(SavedActivity(rows: rows, marker: '1.0'));
    // Loaded, as at a start: only the first write after it trims.
    await storage.load();
    storage.save(
      SavedActivity(rows: [...rows, _row('d', at: 4)], marker: '2.0'),
      changes: ActivityChanges(upserts: [_row('d', at: 4)]),
    );
    await written('2.0');
    storage.save(
      SavedActivity(rows: rows, marker: '3.0'),
      changes: const ActivityChanges(removed: ['channel:d']),
    );
    final loaded = (await open(maxRows: 3).load())!;
    expect(loaded.rows.map((row) => row.id), unorderedEquals(['a', 'b', 'c']));
  });

  test('the bound holds a full 20-page fill', () {
    expect(maxActivitySavedRows, activityFillPages * activityPageLimit);
  });

  test('a write the file refuses as full keeps the list it last committed, '
      'and saving waits until a clear', () async {
    final storage = open(maxPages: 8)
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(storage);
    final big = [for (var i = 0; i < 500; i++) _row('c$i', at: i + 2)];
    storage.save(
      SavedActivity(rows: [_row('a', at: 1), ...big], marker: '2.0'),
      changes: ActivityChanges(upserts: big),
    );
    await storage.idle;
    final kept = (await open().load())!;
    expect(kept.marker, '1.0');
    expect(kept.rows.single.id, 'a');

    // Small enough to fit, but the list behind it wasn't saved: skipped,
    // with nothing sent to the other isolate.
    final runner = debugRunBuzzV1Decode;
    addTearDown(() => debugRunBuzzV1Decode = runner);
    var runs = 0;
    debugRunBuzzV1Decode = <T>(T Function() work) async {
      runs++;
      return work();
    };
    storage.save(
      SavedActivity(
        rows: [_row('a', at: 1), ...big, _row('b', at: 9)],
        marker: '3.0',
      ),
      changes: ActivityChanges(upserts: [_row('b', at: 9)]),
    );
    await storage.idle;
    expect(runs, 0);
    expect((await open().load())!.marker, '1.0');

    storage
      ..clear()
      ..save(SavedActivity(rows: [_row('b', at: 9)], marker: '4.0'));
    expect((await storage.load())!.marker, '4.0');
  });

  test('after a refusal, the first save past the cooldown tries again, as a '
      'whole save', () async {
    var now = DateTime.utc(2026, 12, 14);
    await withClock(Clock(() => now), () async {
      final storage = open(maxPages: 8)
        ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
      await settle(storage);
      final big = [for (var i = 0; i < 500; i++) _row('c$i', at: i + 2)];
      storage.save(
        SavedActivity(rows: [_row('a', at: 1), ...big], marker: '2.0'),
        changes: ActivityChanges(upserts: big),
      );
      await storage.idle;
      expect((await open().load())!.marker, '1.0');

      // Inside the cooldown: skipped, as every change would be.
      now = now.add(const Duration(minutes: 9));
      final b = _row('b', at: 600);
      storage.save(
        SavedActivity(rows: [_row('a', at: 1), b], marker: '3.0'),
        changes: ActivityChanges(upserts: [b]),
      );
      await storage.idle;
      expect((await open().load())!.marker, '1.0');

      // Past it, the disk has room again: the next save writes the whole
      // list, the change it skipped included.
      now = now.add(const Duration(minutes: 2));
      final d = _row('d', at: 601);
      storage.save(
        SavedActivity(rows: [_row('a', at: 1), b, d], marker: '4.0'),
        changes: ActivityChanges(upserts: [d]),
      );
      await storage.idle;
      final saved = (await open().load())!;
      expect(saved.marker, '4.0');
      expect(saved.rows.map((row) => row.id).toSet(), {'a', 'b', 'd'});
    });
  });

  test(
    'a whole write the file refuses keeps the list it last committed',
    () async {
      final storage = open(maxPages: 8)
        ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
      await settle(storage);
      storage.save(
        SavedActivity(
          rows: [for (var i = 0; i < 500; i++) _row('c$i', at: i)],
          marker: '2.0',
        ),
      );
      await storage.idle;
      final kept = (await open().load())!;
      expect(kept.marker, '1.0');
      expect(kept.rows.single.id, 'a');
    },
  );

  test('an unreadable database, or a row this client never wrote, means no '
      'saved list and is removed', () async {
    await file().parent.create(recursive: true);
    await file().writeAsString('not a database');
    expect(await open().load(), isNull);
    expect(file().existsSync(), isFalse);

    final storage = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(storage);
    final db = sqlite3.open(file().path);
    db.execute("UPDATE rows SET kind = 'nope'");
    db.close();
    expect(await open().load(), isNull);
    expect(file().existsSync(), isFalse);
  });

  test('the one-time flags are saved with a list, kept by a save with '
      'changes, and saved alone with no list', () async {
    final storage = open()
      ..save(
        SavedActivity(rows: [_row('a', at: 1)], marker: '1.0', carried: true),
      );
    await settle(storage);
    var loaded = (await open().load())!;
    expect(
      [loaded.mutesMoved, loaded.carried, loaded.healed],
      [false, true, false],
    );

    expect((await storage.load())!.marker, '1.0');
    storage.save(
      SavedActivity.keyed(
        _UnreadableRows(),
        marker: '2.0',
        mutesMoved: true,
        carried: true,
        healed: true,
      ),
      changes: ActivityChanges.none,
    );
    await written('2.0');
    loaded = (await open().load())!;
    expect(
      [loaded.mutesMoved, loaded.carried, loaded.healed],
      [true, true, true],
    );
    expect(loaded.rows.single.id, 'a');

    storage
      ..clear()
      ..save(
        const SavedActivity.flags(
          mutesMoved: true,
          carried: true,
          healed: false,
        ),
      );
    await settle(storage);
    loaded = (await open().load())!;
    expect(loaded.marker, isNull);
    expect(loaded.rows, isEmpty);
    expect(
      [loaded.mutesMoved, loaded.carried, loaded.healed],
      [true, true, false],
    );
  });

  test('a save with changes over flags alone writes the whole list', () async {
    final flags = open()
      ..save(const SavedActivity.flags(carried: true, healed: false));
    await settle(flags);
    final storage = open();
    expect((await storage.load())!.marker, isNull);
    storage.save(
      SavedActivity(
        rows: [_row('a', at: 1), _row('b', at: 2)],
        marker: '2.0',
        carried: true,
      ),
      changes: ActivityChanges(upserts: [_row('b', at: 2)]),
    );
    final loaded = (await storage.load())!;
    expect(loaded.rows.map((row) => row.id), unorderedEquals(['a', 'b']));
    expect(loaded.carried, isTrue);
  });

  test('a database of another layout means no saved list, and the next '
      'whole save replaces it', () async {
    await file().parent.create(recursive: true);
    final db = sqlite3.open(file().path);
    db
      ..execute('CREATE TABLE rows (x)')
      ..userVersion = 9;
    db.close();
    final storage = open();
    expect(await storage.load(), isNull);
    storage.save(
      SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'),
      changes: ActivityChanges(upserts: [_row('a', at: 1)]),
    );
    expect((await storage.load())!.rows.single.id, 'a');
  });

  test('saves run in order; one replaced before it starts is skipped, and '
      'a save after clear is kept', () async {
    final storage = open()
      ..save(SavedActivity(rows: const [], marker: '1.0'))
      ..save(SavedActivity(rows: const [], marker: '2.0'));
    expect((await storage.load())!.marker, '2.0');

    storage
      ..save(SavedActivity(rows: const [], marker: '3.0'))
      ..clear();
    await settle(storage);
    expect(file().existsSync(), isFalse);

    storage
      ..clear()
      ..save(SavedActivity(rows: const [], marker: '4.0'));
    expect((await storage.load())!.marker, '4.0');
  });

  test('a closed storage loads nothing and leaves no file behind', () async {
    final storage = open()
      ..save(SavedActivity(rows: const [], marker: '1.0'))
      ..close();
    await settle(storage);
    expect(file().existsSync(), isFalse);
    expect(await storage.load(), isNull);
  });

  test('a clear asked before close still deletes the list', () async {
    final storage = open()..save(SavedActivity(rows: const [], marker: '1.0'));
    await settle(storage);
    storage
      ..clear()
      ..close();
    // A load on the closed storage runs after the clear asked before it.
    await settle(storage);
    expect(file().existsSync(), isFalse);
  });

  test('two stores for one list never touch each other\'s write', () async {
    final closing = open();
    final next = open();
    closing.save(SavedActivity(rows: const [], marker: '1.0'));
    next.save(SavedActivity(rows: const [], marker: '2.0'));
    closing.close();
    await settle(next);
    await settle(closing);
    expect((await open().load())!.marker, '2.0');
  });

  test('a caches directory slow to answer skips only what asks meanwhile', () {
    fakeAsync((async) {
      final place = Completer<File?>();
      final storage = SqliteActivityStorage(place.future);
      SavedActivity? loaded = SavedActivity(rows: const [], marker: 'x');
      storage.load().then((value) => loaded = value);
      async.elapse(const Duration(seconds: 3));
      expect(loaded, isNull);
      place.complete(null);
      async.flushMicrotasks();
    });
  });

  test('an operation that gave up on a slow caches directory leaves the '
      'next one free to use it', () async {
    final place = Completer<File?>();
    final storage = SqliteActivityStorage(
      place.future,
      openTimeout: const Duration(milliseconds: 20),
    );
    storage.save(SavedActivity(rows: const [], marker: '1.0'));
    await settle(storage);
    place.complete(file());
    storage.save(SavedActivity(rows: const [], marker: '2.0'));
    await settle(storage);
    expect((await open().load())!.marker, '2.0');
  });

  test('saves and loads cross to another isolate', () async {
    final inPlace = debugRunBuzzV1Decode;
    debugRunBuzzV1Decode = Isolate.run;
    addTearDown(() => debugRunBuzzV1Decode = inPlace);
    final storage = open();
    storage.save(SavedActivity(rows: [_row('general', at: 2)], marker: '1.0'));
    await settle(storage);
    storage.save(
      SavedActivity(rows: [_row('general', at: 3)], marker: '2.0'),
      changes: ActivityChanges(upserts: [_row('general', at: 3)]),
    );
    await settle(storage);
    final loaded = await open().load();
    expect(loaded!.marker, '2.0');
    expect(loaded.rows.single.at, 3);
  });

  test('a save with changes writes only them, after a load or a write, '
      'without reading the whole list', () async {
    final first = open()
      ..save(
        SavedActivity(
          rows: [_row('a', at: 1), _row('b', at: 1), _row('c', at: 1)],
          marker: '1.0',
        ),
      );
    await settle(first);
    final storage = open();
    expect((await storage.load())!.marker, '1.0');

    storage.save(
      SavedActivity.keyed(_UnreadableRows(), marker: '2.0'),
      changes: ActivityChanges(
        upserts: [_row('b', at: 2)],
        removed: ['channel:c'],
      ),
    );
    await written('2.0');
    storage.save(
      SavedActivity.keyed(_UnreadableRows(), marker: '3.0'),
      changes: ActivityChanges(upserts: [_row('d', at: 3)]),
    );
    final loaded = (await storage.load())!;
    expect(loaded.marker, '3.0');
    expect(
      {for (final row in loaded.rows) row.id: row.at},
      {'a': 1, 'b': 2, 'd': 3},
    );
  });

  test('changes that find no saved list write the whole list, and saves '
      'asked while one waits fold into it', () async {
    final storage = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(storage);
    file().deleteSync();
    storage
      ..save(
        SavedActivity(
          rows: [_row('a', at: 1), _row('b', at: 2)],
          marker: '2.0',
        ),
        changes: ActivityChanges(upserts: [_row('b', at: 2)]),
      )
      ..save(
        SavedActivity(
          rows: [_row('b', at: 2), _row('c', at: 3)],
          marker: '3.0',
        ),
        changes: ActivityChanges(
          upserts: [_row('c', at: 3)],
          removed: ['channel:a'],
        ),
      );
    final loaded = (await storage.load())!;
    expect(loaded.marker, '3.0');
    expect(loaded.rows.map((row) => row.id), unorderedEquals(['b', 'c']));

    // After a clear there is nothing to merge into, and a save asked
    // before the clear is never written over the one asked after it.
    storage
      ..save(
        SavedActivity(rows: [_row('x', at: 4)], marker: '4.0'),
        changes: ActivityChanges(upserts: [_row('x', at: 4)]),
      )
      ..clear()
      ..save(
        SavedActivity(rows: [_row('d', at: 5)], marker: '5.0'),
        changes: ActivityChanges(upserts: [_row('d', at: 5)]),
      );
    expect((await storage.load())!.rows.single.id, 'd');
  });

  test(
    'a long relay address still has a file name a file system takes',
    () async {
      final long = activityStorageKey(
        'abc',
        'https://relay.example.org/${'x' * 300}',
      );
      final storage = SqliteActivityStorage(
        Future.value(activityStorageFile(root, long)),
      )..save(SavedActivity(rows: const [], marker: '1.0'));
      expect((await storage.load())!.marker, '1.0');
    },
  );

  test('after a write that fails, the next save writes the whole list, '
      'not only its own changes', () async {
    final storage = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(storage);
    await Process.run('chmod', ['444', file().path]);
    storage.save(
      SavedActivity(rows: [_row('a', at: 1), _row('b', at: 2)], marker: '2.0'),
      changes: ActivityChanges(upserts: [_row('b', at: 2)]),
    );
    await storage.idle;
    await Process.run('chmod', ['644', file().path]);
    storage.save(
      SavedActivity(
        rows: [_row('a', at: 1), _row('b', at: 2), _row('c', at: 3)],
        marker: '3.0',
      ),
      changes: ActivityChanges(upserts: [_row('c', at: 3)]),
    );
    final loaded = (await storage.load())!;
    expect(loaded.marker, '3.0');
    expect(loaded.rows.map((row) => row.id), unorderedEquals(['a', 'b', 'c']));
  });

  test('a merge into an unreadable database writes the whole list at '
      'once', () async {
    final storage = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(storage);
    await file().writeAsString('not a database');
    storage.save(
      SavedActivity(rows: [_row('a', at: 1), _row('b', at: 2)], marker: '2.0'),
      changes: ActivityChanges(upserts: [_row('b', at: 2)]),
    );
    await storage.idle;
    final loaded = (await open().load())!;
    expect(loaded.rows.map((row) => row.id), unorderedEquals(['a', 'b']));
  });

  test('a list grown past the bound and a quarter in one run is trimmed '
      'back to the bound as it saves', () async {
    final storage = open(maxRows: 2)
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(storage);
    final more = [for (var i = 2; i <= 5; i++) _row('r$i', at: i)];
    storage.save(
      SavedActivity(rows: [_row('a', at: 1), ...more], marker: '2.0'),
      changes: ActivityChanges(upserts: more),
    );
    await storage.idle;
    expect(savedRows(), 2);
  });

  // Channel ids as short as most relays send, and as long as a row may
  // carry (128 characters).
  for (final (name, channel) in <(String, String Function(int))>[
    ('short', (i) => 'channel-${i % 500}'),
    (
      '128-character',
      (i) => '${'c' * 124}${(i % 500).toString().padLeft(4, '0')}',
    ),
  ]) {
    test('a list grown far past the bound stays inside the page bound and in '
        'step, so later saves still write only their changes ($name channel '
        'ids)', () async {
      ActivityRow wide(int i) => parseActivityRow({
        ...threadRow(
          i.toRadixString(16).padLeft(64, '0'),
          channel(i),
          at: i,
          unread: i.isEven,
        ),
        'preview': {
          'id': (i + 1).toRadixString(16).padLeft(64, '0'),
          'pubkey': 'a' * 64,
          'created_at': i,
        },
      })!;
      int pages() {
        final db = sqlite3.open(file().path);
        try {
          return db.select('PRAGMA page_count').single.values.single! as int;
        } finally {
          db.close();
        }
      }

      final storage = open()
        ..save(
          SavedActivity(
            rows: [for (var i = 1; i <= maxActivitySavedRows; i++) wide(i)],
            marker: '1.0',
          ),
        );
      await settle(storage);
      // 7,000 more rows in one run, as changes: a whole write would read the
      // rows and throw.
      for (var run = 0; run < 7; run++) {
        storage.save(
          SavedActivity.keyed(_UnreadableRows(), marker: '2.$run'),
          changes: ActivityChanges(
            upserts: [
              for (var i = 1; i <= 1000; i++)
                wide(maxActivitySavedRows + run * 1000 + i),
            ],
          ),
        );
      }
      await storage.idle;
      final grown = (await open().load())!;
      expect(grown.marker, '2.6');
      expect(grown.rows, hasLength(maxActivitySavedRows));
      expect(grown.rows.every((row) => row.at > 7000), isTrue);
      expect(pages(), lessThanOrEqualTo(maxActivitySavedPages));

      // A whole save of all 17,000, as a fill of a list held that long.
      storage.save(
        SavedActivity(
          rows: [for (var i = 1; i <= 17000; i++) wide(i)],
          marker: '3.0',
        ),
      );
      final filled = (await storage.load())!;
      expect(filled.marker, '3.0');
      expect(filled.rows, hasLength(maxActivitySavedRows));
      expect(pages(), lessThanOrEqualTo(maxActivitySavedPages));
    });
  }

  test('a load builds its rows a slice at a time, letting the event loop '
      'run between slices', () async {
    final storage = SqliteActivityStorage(Future.value(file()), loadSlice: 2)
      ..save(
        SavedActivity(
          rows: [for (var i = 1; i <= 6; i++) _row('r$i', at: i)],
          marker: '1.0',
        ),
      );
    await storage.idle;
    var turns = 0;
    final ticker = Timer.periodic(Duration.zero, (_) => turns++);
    addTearDown(ticker.cancel);
    final loaded = (await storage.load())!;
    final during = turns;
    expect(loaded.rows, hasLength(6));
    expect(during, greaterThanOrEqualTo(2));
  });

  test('the newest-first order reads from an index, not a sort', () async {
    final storage = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(storage);
    final db = sqlite3.open(file().path);
    addTearDown(db.close);
    final plan = db
        .select(
          'EXPLAIN QUERY PLAN SELECT key FROM rows ORDER BY at DESC, key '
          'LIMIT -1 OFFSET 1',
        )
        .map((row) => row['detail'] as String)
        .join('; ');
    expect(plan, isNot(contains('TEMP B-TREE')));
  });

  test('a store opened for the same list waits for a closed one\'s write, '
      'so that write never lands under it', () async {
    final runner = debugRunBuzzV1Decode;
    addTearDown(() => debugRunBuzzV1Decode = runner);
    final gate = Completer<void>();
    var first = true;
    debugRunBuzzV1Decode = <T>(T Function() work) async {
      if (first) {
        first = false;
        await gate.future;
      }
      return work();
    };
    final closing = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await pumpEventQueue();
    closing.close();
    final next = open();
    final loading = next.load();
    next.save(SavedActivity(rows: [_row('b', at: 2)], marker: '2.0'));
    gate.complete();
    // The closed store's write created the list and removed it again.
    expect(await loading, isNull);
    await next.idle;
    expect((await open().load())!.marker, '2.0');
  });

  test('closed while a whole save it creates is written, the list is '
      'removed, as cleanup may have swept it meanwhile', () async {
    final runner = debugRunBuzzV1Decode;
    addTearDown(() => debugRunBuzzV1Decode = runner);
    late SqliteActivityStorage storage;
    debugRunBuzzV1Decode = <T>(T Function() work) async {
      storage.close();
      return work();
    };
    storage = open()..save(SavedActivity(rows: const [], marker: '1.0'));
    await storage.idle;
    expect(file().existsSync(), isFalse);
  });

  test('a store waits out another store\'s write to the same list rather '
      'than lose the saved copy', () async {
    final inPlace = debugRunBuzzV1Decode;
    debugRunBuzzV1Decode = Isolate.run;
    addTearDown(() => debugRunBuzzV1Decode = inPlace);
    final storage = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await storage.idle;
    final writer = sqlite3.open(file().path)..execute('BEGIN EXCLUSIVE');
    final loading = open().load();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    writer
      ..execute('COMMIT')
      ..close();
    expect((await loading)!.rows.single.id, 'a');
  });

  test(
    'a lock sqlite\'s own busy wait gives up on is waited out too',
    () async {
      final storage = open()
        ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
      await storage.idle;
      // As where sqlite's busy wait doesn't cover a statement: it fails busy
      // at once.
      debugActivityBusyTimeout = Duration.zero;
      addTearDown(() => debugActivityBusyTimeout = const Duration(seconds: 5));
      // Another connection, on its own thread, holds the lock for 200 ms.
      final locked = ReceivePort();
      await Isolate.spawn(_holdLock, (file().path, locked.sendPort, 200));
      await locked.first;
      expect((await open().load())!.rows.single.id, 'a');
    },
  );

  test(
    'sqlite\'s own busy wait never runs past the time left to wait',
    () async {
      final storage = open()
        ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
      await storage.idle;
      debugActivityBusyTimeout = const Duration(seconds: 10);
      debugActivityBusyLimit = const Duration(milliseconds: 300);
      addTearDown(() {
        debugActivityBusyTimeout = const Duration(seconds: 5);
        debugActivityBusyLimit = const Duration(seconds: 5);
      });
      final locked = ReceivePort();
      addTearDown(locked.close);
      final told = StreamIterator(locked);
      await Isolate.spawn(_holdLock, (file().path, locked.sendPort, 3000));
      await told.moveNext();
      final waited = Stopwatch()..start();
      expect(await open().load(), isNull);
      expect(waited.elapsed, lessThan(const Duration(seconds: 2)));
      // The lock's holder lets go before the directory is removed.
      await told.moveNext();
    },
  );

  test('a write that fails is logged and the next load reads none', () async {
    // A directory where the database goes: sqlite can't open it.
    await Directory(file().path).create(recursive: true);
    final storage = open();
    storage.save(SavedActivity(rows: const [], marker: '1.0'));
    expect(await storage.load(), isNull);
  });

  test('with no file, nothing is read or written', () async {
    final storage = SqliteActivityStorage(Future.value(null))
      ..save(SavedActivity(rows: const [], marker: '1.0'));
    expect(await storage.load(), isNull);
  });

  test('cleanup removes every saved list but the retained ones, and a file '
      'that fails to delete does not stop the rest', () async {
    const other = 'buzz.activity.v2:def:https%3A%2F%2Frelay.example.org';
    const kept = 'buzz.activity.v2:keep:https%3A%2F%2Frelay.example.org';
    for (final name in [key, other, kept]) {
      final file = activityStorageFile(root, name);
      await file.parent.create(recursive: true);
      await file.writeAsString('{}');
    }
    // An entry that can't be deleted: a locked directory with a file in it.
    final locked = Directory('${activityStorageDirectory(root).path}/locked');
    await File('${locked.path}/inner').create(recursive: true);
    await Process.run('chmod', ['555', locked.path]);
    addTearDown(() => Process.run('chmod', ['755', locked.path]));

    // A kept list's rollback journal beside it stays.
    final writing = File('${activityStorageFile(root, kept).path}-journal');
    await writing.writeAsString('{}');

    await removeOrphanActivityLists(root, {kept});
    expect(locked.existsSync(), isTrue);
    expect(writing.existsSync(), isTrue);

    expect(activityStorageFile(root, key).existsSync(), isFalse);
    expect(activityStorageFile(root, other).existsSync(), isFalse);
    expect(activityStorageFile(root, kept).existsSync(), isTrue);
    await removeOrphanActivityLists(
      Directory('${root.path}/missing'),
      const {},
    );
  });
}

/// Holds the database's write lock for the given milliseconds, telling
/// [args]' port once it has it and again once it has let go.
void _holdLock((String, SendPort, int) args) {
  final (path, port, milliseconds) = args;
  final db = sqlite3.open(path)..execute('BEGIN EXCLUSIVE');
  port.send(null);
  sleep(Duration(milliseconds: milliseconds));
  db
    ..execute('COMMIT')
    ..close();
  port.send(null);
}
