import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_buzz_v1_relay.dart';

/// Times the saved list at its 10,000-row bound with the real isolate,
/// and how long the calling isolate stalls meanwhile: a 1 ms timer on it
/// records its longest late tick, which counts any pause the other
/// isolate's work causes here (garbage collection included). Run with
/// `BUZZ_V1_BENCH=1 flutter test <this file>`; skipped otherwise.
void main() {
  late Directory root;
  const key = 'buzz.activity.v2:bench:https%3A%2F%2Frelay.example.org';
  const runs = 15;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('activity_bench');
    final inPlace = debugRunBuzzV1Decode;
    debugRunBuzzV1Decode = Isolate.run;
    addTearDown(() => debugRunBuzzV1Decode = inPlace);
    addTearDown(() => root.delete(recursive: true));
  });

  SqliteActivityStorage open() =>
      SqliteActivityStorage(Future.value(activityStorageFile(root, key)));

  ActivityRow row(int i, {int at = 0}) => parseActivityRow({
    ...threadRow(
      i.toRadixString(16).padLeft(64, '0'),
      'channel-${i % 500}',
      at: at == 0 ? i : at,
      unread: i.isEven,
    ),
    'preview': {
      'id': (i + 1).toRadixString(16).padLeft(64, '0'),
      'pubkey': 'a' * 64,
      'created_at': i,
    },
  })!;

  /// [work]'s wall time and the calling isolate's longest stall, in ms.
  Future<({double wall, double stall})> measure(
    Future<void> Function() work,
  ) async {
    final clock = Stopwatch()..start();
    var last = clock.elapsedMicroseconds;
    var worst = 0;
    final probe = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final now = clock.elapsedMicroseconds;
      if (now - last > worst) worst = now - last;
      last = now;
    });
    final start = clock.elapsedMicroseconds;
    await work();
    final wall = clock.elapsedMicroseconds - start;
    probe.cancel();
    return (wall: wall / 1000, stall: (worst - 1000).clamp(0, 1 << 30) / 1000);
  }

  double median(List<double> values) =>
      (List.of(values)..sort())[values.length ~/ 2];

  Future<void> report(String name, Future<void> Function(int run) work) async {
    final walls = <double>[];
    final stalls = <double>[];
    for (var i = 0; i < runs; i++) {
      final (:wall, :stall) = await measure(() => work(i));
      walls.add(wall);
      stalls.add(stall);
    }
    // ignore: avoid_print
    print(
      '$name: wall median ${median(walls).toStringAsFixed(1)} ms; '
      'calling-isolate stall median ${median(stalls).toStringAsFixed(1)} ms, '
      'max ${stalls.reduce((a, b) => a > b ? a : b).toStringAsFixed(1)} ms',
    );
  }

  test(
    'the saved list at 10,000 rows',
    () async {
      final rows = [for (var i = 1; i <= maxActivitySavedRows; i++) row(i)];
      final saved = SavedActivity(rows: rows, marker: '1.0');
      final storage = open();

      await report('whole save (a fill)', (_) async {
        storage.save(saved);
        await storage.idle;
      });
      await report('load at open', (_) async {
        final loaded = await open().load();
        expect(loaded!.byKey, hasLength(maxActivitySavedRows));
      });
      await report('marker-only save (first read of a launch)', (run) async {
        storage.save(
          SavedActivity.keyed(saved.byKey, marker: '2.$run'),
          changes: ActivityChanges.none,
        );
        await storage.idle;
      });
      await report('changed since read (50 rows)', (run) async {
        final upserts = [
          for (var i = 1; i <= 50; i++) row(i * 7, at: 100000 + run * 50 + i),
        ];
        storage.save(
          SavedActivity.keyed(saved.byKey, marker: '3.$run'),
          changes: ActivityChanges(upserts: upserts),
        );
        await storage.idle;
      });
    },
    skip: Platform.environment['BUZZ_V1_BENCH'] == null
        ? 'set BUZZ_V1_BENCH=1 to run'
        : false,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
