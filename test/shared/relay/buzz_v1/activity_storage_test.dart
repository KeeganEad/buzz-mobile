import 'dart:convert';
import 'dart:io';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_buzz_v1_relay.dart';

ActivityRow _row(String id, {required int at}) =>
    parseActivityRow(channelRow(id, at: at, unread: true))!;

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

    await removeOrphanActivityLists(root, {kept});
    expect(locked.existsSync(), isTrue);

    expect(activityStorageFile(root, key).existsSync(), isFalse);
    expect(activityStorageFile(root, other).existsSync(), isFalse);
    expect(activityStorageFile(root, kept).existsSync(), isTrue);
    await removeOrphanActivityLists(
      Directory('${root.path}/missing'),
      const {},
    );
  });
}
