import 'dart:async';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_flags.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_activity_storage.dart';

void main() {
  late MemoryActivityStorage storage;
  late MemoryActivityFlagStorage flags;
  setUp(() {
    flags = MemoryActivityFlagStorage();
    storage = MemoryActivityStorage();
  });
  ActivityStore open() {
    final store = ActivityStore(
      read: ({since, before}) async => const ActivityPage(
        rows: [],
        removed: [],
        marker: '1.1',
        totals: ActivityTotals(
          channel: 0,
          dm: 0,
          solo: 0,
          thread: 0,
          mention: 0,
        ),
      ),
      flags: flags,
      storage: storage,
    );
    addTearDown(store.dispose);
    return store;
  }

  test('the one-time flags are kept apart from the list: an access change, a '
      'close and a lost list leave them', () async {
    storage = MemoryActivityStorage(SavedActivity(rows: [], marker: '1.0'));
    final older = open();
    await older.loaded;
    expect(
      [older.flagsKnown, older.mutesMoved, older.carried],
      [true, false, false],
    );

    await older.sync();
    expect(await older.settleMutes(), isTrue);
    expect(flags.flags, const ActivityFlags(mutesMoved: true));
    expect(await older.settleCarryover(), isTrue);
    expect([older.mutesMoved, older.carried], [true, true]);
    expect(flags.flags, _allFlags);

    // As when the relay goes dark: cleared and closed in one turn.
    older
      ..clear()
      ..dispose();
    await pumpEventQueue();
    expect(storage.saved, isNull);
    expect(flags.flags, _allFlags);

    // The caches directory lost the list; the flags stay.
    storage = MemoryActivityStorage();
    final restarted = open();
    await restarted.loaded;
    expect(restarted.state.status, ActivityStatus.empty);
    expect([restarted.mutesMoved, restarted.carried], [true, true]);
  });

  test('the flags are known and saved before the saved list loads, whatever '
      'it holds', () async {
    flags = MemoryActivityFlagStorage(const ActivityFlags(mutesMoved: true));
    storage = _SlowLoadStorage(null);
    final store = open();
    expect([store.mutesMoved, store.carried], [true, false]);
    expect(await store.settleCarryover(), isTrue);
    expect(flags.flags, _allFlags);
    (storage as _SlowLoadStorage).release();
    await store.loaded;
    expect(storage.saves, 0);
    expect(flags.flags, _allFlags);
  });

  test('a flag remains unset until '
      'a save succeeds', () async {
    flags.failSaves = (value) => value.carried;
    final store = open();
    await store.sync();
    expect(await store.settleMutes(), isTrue);
    expect(await store.settleCarryover(), isFalse);
    expect([store.mutesMoved, store.carried], [true, false]);
    expect(flags.flags, const ActivityFlags(mutesMoved: true));

    flags.failSaves = null;
    expect(await store.settleCarryover(), isTrue);
    expect(store.carried, isTrue);
    expect(flags.flags, _allFlags);
  });

  test('flags that can\'t be read are unknown, not a first start, and never '
      'saved over', () async {
    flags = MemoryActivityFlagStorage(null);
    final store = open();
    await store.loaded;
    expect(
      [store.flagsKnown, store.mutesMoved, store.carried],
      [false, false, false],
    );
    // Never written over: what is saved may say the carryover has run.
    expect(
      [await store.settleMutes(), await store.settleCarryover()],
      [false, false],
    );
    expect(flags.saves, 0);
    expect([store.mutesMoved, store.carried], [false, false]);
  });
}

class _SlowLoadStorage extends MemoryActivityStorage {
  _SlowLoadStorage(super.saved) : _held = saved;

  final SavedActivity? _held;
  final _gate = Completer<void>();

  void release() => _gate.complete();

  @override
  Future<SavedActivity?> load() async {
    await _gate.future;
    return closed ? null : _held;
  }
}

const _allFlags = ActivityFlags(mutesMoved: true, carried: true);
