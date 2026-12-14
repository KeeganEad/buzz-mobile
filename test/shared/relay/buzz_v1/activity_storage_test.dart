import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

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

  FileActivityStorage open({int? maxRows, int? maxBytes}) =>
      FileActivityStorage(
        Future.value(file()),
        maxRows: maxRows ?? maxActivitySavedRows,
        maxBytes: maxBytes ?? maxActivitySavedBytes,
      );

  /// Every save, load and clear asked before it has run.
  Future<void> settle(FileActivityStorage storage) => storage.load();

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
    expect(await file().readAsString(), isNot(contains('hello')));
    expect(File('${file().path}.pending').existsSync(), isFalse);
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

  test('a list longer than the bound keeps its most recent rows', () async {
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
    final loaded = await open().load();
    expect(loaded!.rows.map((row) => row.id), ['newest', 'newer']);
  });

  test('the bound holds a full 20-page fill', () {
    expect(maxActivitySavedRows, activityFillPages * activityPageLimit);
  });

  test('a list too large for the file leaves no file, older copy '
      'included', () async {
    final small = open()
      ..save(SavedActivity(rows: [_row('a', at: 1)], marker: '1.0'));
    await settle(small);
    expect(file().existsSync(), isTrue);

    final storage = open(maxBytes: 200)
      ..save(
        SavedActivity(
          rows: [for (var i = 0; i < 5; i++) _row('c$i', at: i)],
          marker: '2.0',
        ),
      );
    await settle(storage);
    expect(file().existsSync(), isFalse);
  });

  test('an unreadable, older or oversized file means no saved list and is '
      'removed', () async {
    await file().parent.create(recursive: true);
    for (final raw in [
      'not json',
      jsonEncode({'v': 0, 'marker': '1.0', 'rows': []}),
      jsonEncode({'v': 1, 'rows': []}),
    ]) {
      await file().writeAsString(raw);
      expect(await open().load(), isNull, reason: raw);
      expect(file().existsSync(), isFalse, reason: raw);
    }
    await file().writeAsString(
      jsonEncode({'v': 1, 'marker': '1.0', 'rows': []}),
    );
    expect(await open(maxBytes: 10).load(), isNull);
    expect(file().existsSync(), isFalse);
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

  test('closed while a save encodes, it writes nothing', () async {
    final runner = debugRunBuzzV1Decode;
    addTearDown(() => debugRunBuzzV1Decode = runner);
    late FileActivityStorage storage;
    debugRunBuzzV1Decode = <T>(T Function() work) async {
      storage.close();
      return work();
    };
    storage = open()..save(SavedActivity(rows: const [], marker: '1.0'));
    await settle(storage);
    expect(file().existsSync(), isFalse);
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
      final storage = FileActivityStorage(place.future);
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
    final storage = FileActivityStorage(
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

  test('a write never takes over another store\'s pending file', () async {
    final other = File('${file().path}.pending');
    await other.parent.create(recursive: true);
    await other.writeAsString('half written');
    final storage = open();
    storage.save(SavedActivity(rows: const [], marker: '1.0'));
    await settle(storage);
    expect(await other.readAsString(), 'half written');
    expect((await open().load())!.marker, '1.0');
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

  test('a save with changes merges only them into the file, after a load or '
      'a write, without reading the whole list', () async {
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

    // After a clear the file holds nothing to merge into, and a save asked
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
      final storage = FileActivityStorage(
        Future.value(activityStorageFile(root, long)),
      )..save(SavedActivity(rows: const [], marker: '1.0'));
      expect((await storage.load())!.marker, '1.0');
    },
  );

  test('a write that fails leaves no pending file behind', () async {
    // A directory where the file goes: the rename over it fails.
    await Directory(file().path).create(recursive: true);
    final storage = open();
    storage.save(SavedActivity(rows: const [], marker: '1.0'));
    await settle(storage);
    expect(file().parent.listSync().map((entry) => entry.path), [file().path]);
  });

  test('with no file, nothing is read or written', () async {
    final storage = FileActivityStorage(Future.value(null))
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

    // A kept list's save still being written beside it stays.
    final writing = File('${activityStorageFile(root, kept).path}.0.pending');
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
