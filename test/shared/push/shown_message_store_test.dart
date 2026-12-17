import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:buzz/shared/push/shown_message_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

String _id(int n) => n.toRadixString(16).padLeft(64, '0');

String _name(DateTime time, int n) =>
    '${(time.millisecondsSinceEpoch ~/ 1000).toString().padLeft(12, '0')}-${_id(n)}';

/// Every `Directory(path)` the store makes lists [stuck] as a file whose
/// delete fails, as an undeletable file would, and adds the name of each
/// entry it lists to [listed].
final class _StuckOverrides extends IOOverrides {
  _StuckOverrides([this.stuck = '-']);
  final String stuck;
  final listed = <String>[];
  @override
  Directory createDirectory(String path) =>
      _ListingDirectory(super.createDirectory(path), stuck, listed);
}

class _ListingDirectory implements Directory {
  _ListingDirectory(this._real, this._stuck, this._listed);
  final Directory _real;
  final String _stuck;
  final List<String> _listed;
  @override
  String get path => _real.path;
  @override
  Future<bool> exists() => _real.exists();
  @override
  Future<Directory> create({bool recursive = false}) async {
    await _real.create(recursive: recursive);
    return this;
  }

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    final all = await _real
        .list(recursive: recursive, followLinks: followLinks)
        .toList();
    _listed.addAll(all.map((e) => e.uri.pathSegments.last));
    // The stuck marker first, whatever order the filesystem lists in.
    for (final e in all) {
      if (e is File && e.path.endsWith(_stuck)) yield _StuckFile(e);
    }
    for (final e in all) {
      if (!(e is File && e.path.endsWith(_stuck))) yield e;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StuckFile implements File {
  _StuckFile(this._real);
  final File _real;
  @override
  String get path => _real.path;
  @override
  Uri get uri => _real.uri;
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      throw PathAccessException(
        path,
        const OSError('Operation not permitted', 1),
        'Cannot delete file',
      );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  final now = DateTime.utc(2026, 11, 15, 12);
  ShownMessageStore open() =>
      DirectoryShownMessageStore(directory, now: () => now);

  setUp(() => directory = Directory.systemTemp.createTempSync('shown-'));
  tearDown(() => directory.deleteSync(recursive: true));

  test(
    'a group memory write compares with what is there under its lock',
    () async {
      final store = open();
      await store.writeGroupMemory('community', 'old');
      // Another isolate holds the lock while it writes a newer record.
      final lock = File(
        '${directory.listSync().whereType<Directory>().single.path}'
        '/group-memory.lock',
      )..createSync();
      String? seen;
      final writing = store.writeGroupMemory(
        'community',
        'mine',
        replaces: (current) {
          seen = current;
          return current == 'old';
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(seen, isNull, reason: 'waits for the lock');
      // The other isolate's own write, done while it holds the lock.
      File(
        lock.path.replaceFirst('group-memory.lock', 'group-memory.json'),
      ).writeAsStringSync('newer');
      lock.deleteSync();
      await writing;

      expect(seen, 'newer');
      expect(await store.readGroupMemory('community'), 'newer');
    },
  );

  test('a group memory writer whose lock was taken over writes nothing, and '
      'leaves the new holder\'s lock', () async {
    final root = directory.path;
    await open().writeGroupMemory('community', 'old');
    final community = directory.listSync().whereType<Directory>().single.path;
    final lock = File('$community/group-memory.lock');
    final memory = File('$community/group-memory.json');

    // A stalls just before its rename, holding the lock past its age.
    final stalled = Completer<void>();
    final resume = Completer<void>();
    DirectoryShownMessageStore.debugBeforeGroupMemoryRename = () async {
      DirectoryShownMessageStore.debugBeforeGroupMemoryRename = null;
      stalled.complete();
      await resume.future;
    };
    addTearDown(
      () => DirectoryShownMessageStore.debugBeforeGroupMemoryRename = null,
    );
    final a = open().writeGroupMemory('community', 'A');
    await stalled.future;
    lock.setLastModifiedSync(
      DateTime.now().subtract(const Duration(seconds: 10)),
    );

    // B, in another isolate, takes the lock over and holds it.
    final b = Isolate.run(_takeOverGroupMemory(root, community));
    while (!File('$community/b-holds').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final bToken = lock.readAsStringSync();

    // A resumes: its token is gone, so it writes nothing, and B's lock stays.
    resume.complete();
    await a;
    expect(memory.readAsStringSync(), 'old');
    expect(lock.readAsStringSync(), bToken);

    File('$community/b-go').createSync();
    await b;
    expect(memory.readAsStringSync(), 'B');
    expect(lock.existsSync(), isFalse);
  });

  test('of concurrent claims for one message exactly one wins', () async {
    final at = now.subtract(const Duration(minutes: 1));
    final results = await Future.wait([
      for (var i = 0; i < 20; i++) open().claim('community', _id(1), at),
    ]);
    expect(results.where((won) => won), hasLength(1));
  });

  test('claims for a future-dated message from clocks a second apart race '
      'to one winner', () async {
    final future = now.add(const Duration(hours: 1));
    final results = await Future.wait([
      for (var i = 0; i < 20; i++)
        DirectoryShownMessageStore(
          directory,
          now: () => now.add(Duration(seconds: i)),
        ).claim('community', _id(1), future),
    ]);
    expect(results.where((won) => won), hasLength(1));
  });

  test('a won claim whose bookkeeping fails is still shown, once', () async {
    // A directory where the watermark file belongs makes writing it fail, as
    // a full disk would, after the claim itself is won.
    final at = now.subtract(const Duration(minutes: 1));
    final seconds = (at.millisecondsSinceEpoch ~/ 1000).toString();
    final community = sha256.convert('community'.codeUnits).toString();
    Directory(
      '${directory.path}/$community/w/w-${seconds.padLeft(12, '0')}-${_id(1)}',
    ).createSync(recursive: true);

    expect(await open().claim('community', _id(1), at), isTrue);
    expect(await open().claim('community', _id(1), at), isFalse);
  });

  test('history is rejected, reordering and future dates are not', () async {
    final store = open();
    Future<bool> claim(int n, Duration age) =>
        store.claim('community', _id(n), now.subtract(age));

    expect(await claim(1, const Duration(minutes: 1)), isTrue);
    expect(await claim(1, const Duration(minutes: 1)), isFalse);
    // Handled out of order, within the window.
    expect(await claim(2, const Duration(minutes: 10)), isTrue);
    // Older than the window before the newest shown message.
    expect(await claim(3, const Duration(minutes: 30)), isFalse);
    // A message dated in the future is recorded as of now, so it can't hold
    // back later ones.
    expect(await claim(4, const Duration(days: -365)), isTrue);
    expect(await claim(5, const Duration(minutes: 1)), isTrue);
    expect((await store.newestShown('community'))?.at, now);
    // Communities don't share a record.
    expect((await store.newestShown('another'))?.at, isNull);
    expect(await open().claim('another', _id(1), now), isTrue);
  });

  test('a message pruned from the record is not claimed again', () async {
    final store = open();
    Future<bool> claim(int n, Duration age) =>
        store.claim('community', _id(n), now.subtract(age));

    expect(await claim(1, const Duration(minutes: 20)), isTrue);
    expect(await claim(2, const Duration(minutes: 1)), isTrue);
    // The first marker is now older than the window and has been deleted.
    expect(await claim(1, const Duration(minutes: 20)), isFalse);

    // A message dated in the future is kept as long as the fetch window can
    // still return it, not only as long as the present it was capped to.
    expect(await claim(6, const Duration(minutes: -10)), isTrue);
    final later = now.add(const Duration(minutes: 20));
    final afterwards = DirectoryShownMessageStore(directory, now: () => later);
    expect(
      await afterwards.claim(
        'community',
        _id(7),
        later.subtract(const Duration(minutes: 1)),
      ),
      isTrue,
    );
    expect(
      await afterwards.claim(
        'community',
        _id(6),
        now.add(const Duration(minutes: 10)),
      ),
      isFalse,
    );
  });

  group('a message claimed again', () {
    DirectoryShownMessageStore at(Duration offset) =>
        DirectoryShownMessageStore(directory, now: () => now.add(offset));
    final ahead = now.add(const Duration(minutes: 12));
    final unseen = now.subtract(const Duration(minutes: 10));

    for (final replay in const [Duration(minutes: 6), Duration(minutes: 13)]) {
      test('${replay.inMinutes} minutes later does not move the watermark '
          'past an older message', () async {
        expect(
          await at(Duration.zero).claim('community', _id(1), ahead),
          isTrue,
        );
        // As a wake does, read the watermark before claiming.
        final wake = at(replay);
        expect((await wake.newestShown('community'))?.at, now);
        expect(await wake.claim('community', _id(1), ahead), isFalse);
        expect((await at(replay).newestShown('community'))?.at, now);
        expect(await at(replay).claim('community', _id(2), unseen), isTrue);
      });
    }

    for (final replay in const [Duration(minutes: 6), Duration(minutes: 13)]) {
      test('${replay.inMinutes} minutes after a store written before '
          'watermarks had their own directory claimed it writes nothing and '
          'does not move the watermark', () async {
        final community = Directory(
          '${directory.path}/${sha256.convert('community'.codeUnits)}',
        )..createSync();
        File('${community.path}/c-${_name(ahead, 1)}').createSync();
        File('${community.path}/w-${_name(now, 1)}').createSync();
        Set<String> files() => {
          for (final entry in directory.listSync(recursive: true))
            if (entry is File) entry.path,
        };
        final before = files();
        final wake = at(replay);
        expect((await wake.newestShown('community'))?.at, now);
        expect(await wake.claim('community', _id(1), ahead), isFalse);
        expect(files(), before);
        final next = at(replay);
        expect((await next.newestShown('community'))?.at, now);
        expect(await next.claim('community', _id(2), unseen), isTrue);
      });
    }

    test(
      'after the app recorded it does not move the watermark again',
      () async {
        await at(Duration.zero).recordShown('community', _id(1), ahead);
        for (final replay in const [
          Duration.zero,
          Duration(minutes: 6),
          Duration(minutes: 13),
        ]) {
          final wake = at(replay);
          await wake.newestShown('community');
          expect(await wake.claim('community', _id(1), ahead), isFalse);
          expect((await at(replay).newestShown('community'))?.at, now);
        }
      },
    );

    test(
      'leaves an ordinary message two files, as a won claim lists them',
      () async {
        const count = 20;
        for (var n = 1; n <= count; n++) {
          final sent = now.subtract(Duration(seconds: n));
          expect(await open().claim('community', _id(n), sent), isTrue);
          expect(await open().claim('community', _id(n), sent), isFalse);
        }
        final files = [
          for (final entry in directory.listSync(recursive: true))
            if (entry is File) entry,
        ];
        expect(files, hasLength(2 * count));
      },
    );
  });

  group('a claim lost at or below the watermark read at wake start', () {
    final recorded = now.subtract(const Duration(minutes: 5));
    Iterable<String> files() => [
      for (final entry in directory.listSync(recursive: true))
        if (entry is File) entry.uri.pathSegments.last,
    ];
    Future<void> setUpRecord() async {
      expect(await open().claim('community', _id(1), now), isTrue);
      await open().recordShown('community', _id(2), recorded);
    }

    test('writes nothing more', () async {
      await setUpRecord();
      final wake = open();
      expect((await wake.newestShown('community'))?.at, now);
      expect(await wake.claim('community', _id(2), recorded), isFalse);
      expect(files(), hasLength(3));
    });

    test('still writes its watermark with no watermark read', () async {
      await setUpRecord();
      expect(await open().claim('community', _id(2), recorded), isFalse);
      expect(
        files().where((name) => name == 'w-${_name(recorded, 2)}'),
        hasLength(1),
      );
    });

    test('in one community does not skip a claim in another', () async {
      await setUpRecord();
      final other = now.subtract(const Duration(minutes: 1));
      final wake = open();
      expect(await wake.claim('another', _id(3), now), isTrue);
      await wake.recordShown('another', _id(4), other);
      expect((await wake.newestShown('community'))?.at, now);
      expect(await wake.claim('another', _id(4), other), isFalse);
      expect(
        files().where((name) => name == 'w-${_name(other, 4)}'),
        hasLength(1),
      );
    });

    test('above the watermark still writes its watermark', () async {
      await setUpRecord();
      final later = now.add(const Duration(minutes: 1));
      final wake = DirectoryShownMessageStore(directory, now: () => later);
      expect((await wake.newestShown('community'))?.at, now);
      await wake.recordShown('community', _id(3), later);
      expect(await wake.claim('community', _id(3), later), isFalse);
      expect((await wake.newestShown('community'))?.at, later);
    });
  });

  group('stale records', () {
    // Older than any wake reads, so no read can reach them.
    final stale = now.subtract(const Duration(minutes: 90));
    Iterable<String> files() => [
      for (final entry in directory.listSync(recursive: true))
        if (entry is File) entry.uri.pathSegments.last,
    ];
    int left(Iterable<int> ids) =>
        files().where((name) => ids.any((n) => name.endsWith(_id(n)))).length;

    test('are pruned on the next wake when every claim lost', () async {
      final store = open();
      expect(
        await store.claim(
          'community',
          _id(1),
          now.subtract(const Duration(minutes: 1)),
        ),
        isTrue,
      );
      // Received in the app after the wake, long after it was sent.
      await store.recordShown('community', _id(2), stale);
      expect(
        await store.claim(
          'community',
          _id(1),
          now.subtract(const Duration(minutes: 1)),
        ),
        isFalse,
      );
      expect(left([2]), 1);

      await open().newestShown('community');
      expect(left([2]), 0);
    });

    test('are pruned a bounded number at a time', () async {
      final store = open();
      expect(
        await store.claim(
          'community',
          _id(1),
          now.subtract(const Duration(minutes: 1)),
        ),
        isTrue,
      );
      final ids = [for (var n = 2; n < 302; n++) n];
      for (final n in ids) {
        await store.recordShown('community', _id(n), stale);
      }

      await open().newestShown('community');
      expect(left(ids), 300 - DirectoryShownMessageStore.maxPrunedPerWake);
      await open().newestShown('community');
      expect(left(ids), 0);
    });

    for (final watermark in [true, false]) {
      test('left by a long foreground session are pruned over later wakes and '
          'not listed by won claims, with${watermark ? '' : ' no'} watermark '
          'before them', () async {
        const budget = DirectoryShownMessageStore.maxPrunedPerWake;
        final store = open();
        if (watermark) {
          expect(
            await store.claim(
              'community',
              _id(1),
              now.subtract(const Duration(minutes: 1)),
            ),
            isTrue,
          );
        }
        // Received in the app over the hours before the next wake.
        final ids = [for (var n = 2; n < 2 + 3 * budget; n++) n];
        for (final n in ids) {
          await store.recordShown(
            'community',
            _id(n),
            now.add(Duration(seconds: 15 * n)),
          );
        }
        final later = now.add(const Duration(hours: 5));
        final wake = DirectoryShownMessageStore(directory, now: () => later);
        await wake.newestShown('community');
        // With a watermark before them, the next fetch still reaches back to
        // them, so they stay; with none, no read can reach them any more, so
        // the wake starts pruning them, a budget at a time.
        final kept = watermark ? 3 * budget : 2 * budget;
        expect(left(ids), kept);
        final overrides = _StuckOverrides();
        final won = await IOOverrides.runWithIOOverrides(
          () => Future.wait([
            for (var n = 0; n < 20; n++)
              wake.claim(
                'community',
                _id(10000 + n),
                later.subtract(Duration(seconds: n)),
              ),
          ]),
          overrides,
        );
        expect(won, everyElement(isTrue));
        expect(
          overrides.listed.where((name) => name.startsWith('c-')),
          isEmpty,
        );
        expect(left(ids), kept);
        // A recorded message not yet pruned still stops a claim.
        final unpruned = ids.firstWhere(
          (n) => files().any((name) => name.endsWith(_id(n))),
        );
        expect(
          await wake.claim(
            'community',
            _id(unpruned),
            now.add(Duration(seconds: 15 * unpruned)),
          ),
          isFalse,
        );
        for (var i = 0; i < 4 && left(ids) > 0; i++) {
          await DirectoryShownMessageStore(
            directory,
            now: () => later,
          ).newestShown('community');
        }
        expect(left(ids), 0);
      });
    }

    test('in a store written before watermarks had their own directory still '
        'count', () async {
      final community = Directory(
        '${directory.path}/${sha256.convert('community'.codeUnits)}',
      )..createSync();
      final newest = now.subtract(const Duration(minutes: 1));
      final replayed = now.subtract(const Duration(minutes: 10));
      for (final name in [
        'c-${_name(newest, 1)}',
        'w-${_name(newest, 1)}',
        'c-${_name(replayed, 2)}',
        'w-${_name(replayed, 2)}',
      ]) {
        File('${community.path}/$name').createSync();
      }
      final history = now.subtract(const Duration(minutes: 31));
      // With no wake start before it, a claim lists them itself.
      expect(await open().claim('community', _id(3), history), isFalse);

      final wake = open();
      expect((await wake.newestShown('community'))?.at, newest);
      expect(await wake.claim('community', _id(2), replayed), isFalse);
      expect(await wake.claim('community', _id(4), history), isFalse);
      expect(await wake.claim('community', _id(5), now), isTrue);
    });

    test('recorded by the app with no wake are trimmed to the newest, a '
        'bounded number at a time', () async {
      const kept = DirectoryShownMessageStore.maxRecorded;
      const budget = DirectoryShownMessageStore.maxPrunedPerWake;
      final community = Directory(
        '${directory.path}/${sha256.convert('community'.codeUnits)}',
      );
      Directory('${community.path}/w').createSync(recursive: true);
      File('${community.path}/w/w-${_name(stale, 1)}').createSync();
      File('${community.path}/a-${_name(stale, 1)}').createSync();
      final ids = [for (var n = 2; n < 2 + kept + 600; n++) n];
      for (final n in ids) {
        File(
          '${community.path}/c-${_name(now.add(Duration(seconds: n)), n)}',
        ).createSync();
      }
      final store = DirectoryShownMessageStore(directory, now: () => now);
      var before = left(ids);
      while (before > kept) {
        await store.trimRecorded('community');
        final after = left(ids);
        expect(before - after, lessThanOrEqualTo(budget));
        expect(after, lessThan(before));
        before = after;
      }
      expect(left(ids), kept);
      expect(left(ids.skip(600)), kept);
      expect(left([1]), 2);
    });

    test('a long session of group-only records in the app stays bounded, '
        'sidecars included', () async {
      const kept = DirectoryShownMessageStore.maxGroupOnlyRecorded;
      final store = open();
      for (var n = 1; n <= kept + 700; n++) {
        await store.recordShown(
          'community',
          _id(n),
          now.subtract(Duration(milliseconds: (kept + 700 - n) * 100)),
          groupOnly: true,
        );
      }
      final trimmer = DirectoryShownMessageStore(directory, now: () => now);
      for (var i = 0; i < 4; i++) {
        await trimmer.trimRecorded('community');
      }
      int count(String kind) =>
          Directory(
                '${directory.path}/${sha256.convert('community'.codeUnits)}',
              )
              .listSync()
              .where((e) => e.uri.pathSegments.last.startsWith('$kind-'))
              .length;
      expect(count('c'), kept);
      expect(count('o'), kept);
    });

    // The ordinary records one short of their cap, the oldest a DM from ten
    // minutes ago, all others newer.
    Future<DateTime> ordinaryAtCap(ShownMessageStore store) async {
      const kept = DirectoryShownMessageStore.maxRecorded;
      final dm = now.subtract(const Duration(minutes: 10));
      await store.recordShown('community', _id(1), dm);
      for (var n = 2; n < kept; n++) {
        await store.recordShown(
          'community',
          _id(n),
          now.subtract(Duration(milliseconds: (kept - n) * 200)),
        );
      }
      return dm;
    }

    test('a group-only claim whose deletion fails stays group-only, and the '
        'old DM stays recorded', () async {
      const groupCap = DirectoryShownMessageStore.maxGroupOnlyRecorded;
      final store = open();
      final dm = await ordinaryAtCap(store);
      // One group-only record over their cap, the oldest of which can't be
      // deleted.
      for (var n = 0; n <= groupCap; n++) {
        await store.recordShown(
          'community',
          _id(100000 + n),
          // The first, the one that can't be deleted, distinctly the oldest.
          n == 0
              ? now.subtract(const Duration(minutes: 6))
              : now.subtract(Duration(minutes: 5, milliseconds: n * 10)),
          groupOnly: true,
        );
      }
      DirectoryShownMessageStore.debugDeleteFails = (file) =>
          file.uri.pathSegments.last.startsWith('c-') &&
          file.path.endsWith(_id(100000));
      addTearDown(() => DirectoryShownMessageStore.debugDeleteFails = null);
      final trimmer = DirectoryShownMessageStore(directory, now: () => now);
      await trimmer.trimRecorded('community');
      // One more message seen in the app brings the ordinary ones to the cap.
      await store.recordShown('community', _id(9999), now);
      await trimmer.trimRecorded('community');

      expect(await store.isShown('community', _id(1), dm), isTrue);
    });

    test('a wake\'s cleanup keeps a group-only marker while its claim is '
        'still there', () async {
      final old = now.subtract(const Duration(hours: 3));
      expect(
        await open().claim(
          'community',
          _id(7000),
          old,
          groupMention: true,
          groupOnly: true,
        ),
        isTrue,
      );
      DirectoryShownMessageStore.debugDeleteFails = (file) =>
          file.uri.pathSegments.last.startsWith('c-') &&
          file.path.endsWith(_id(7000));
      addTearDown(() => DirectoryShownMessageStore.debugDeleteFails = null);
      final markers = Directory(
        '${directory.path}/${sha256.convert('community'.codeUnits)}',
      );
      bool has(String kind) => markers.listSync().any(
        (e) =>
            e.uri.pathSegments.last.startsWith('$kind-') &&
            e.path.endsWith(_id(7000)),
      );

      // A wake's cleanup: both are past every read's reach.
      await open().newestShown('community');
      expect(has('c'), isTrue);
      expect(has('o'), isTrue);

      // Once the claim goes, so does the marker.
      DirectoryShownMessageStore.debugDeleteFails = null;
      await open().newestShown('community');
      await open().newestShown('community');
      expect(has('c'), isFalse);
      expect(has('o'), isFalse);
    });

    test('a group-only claim that loses never strips the marker the winner '
        'relies on', () async {
      final store = open();
      final dm = await ordinaryAtCap(store);
      final at = now.subtract(const Duration(minutes: 1));
      // A writes its `o` marker and stalls; B, seeing it, wins the claim.
      final stalled = Completer<void>();
      final resume = Completer<void>();
      DirectoryShownMessageStore.debugBetweenGroupMarkers = () async {
        DirectoryShownMessageStore.debugBetweenGroupMarkers = null;
        stalled.complete();
        await resume.future;
      };
      addTearDown(
        () => DirectoryShownMessageStore.debugBetweenGroupMarkers = null,
      );
      final a = store.claim(
        'community',
        _id(5000),
        at,
        groupMention: true,
        groupOnly: true,
      );
      await stalled.future;
      expect(
        await DirectoryShownMessageStore(directory, now: () => now).claim(
          'community',
          _id(5000),
          at,
          groupMention: true,
          groupOnly: true,
        ),
        isTrue,
      );
      resume.complete();
      expect(await a, isFalse);
      // One more message seen in the app; the trim still counts B's claim as
      // group-only.
      await store.recordShown('community', _id(9999), now);
      await DirectoryShownMessageStore(
        directory,
        now: () => now,
      ).trimRecorded('community');

      expect(await store.isShown('community', _id(1), dm), isTrue);
    });

    test('group-only claims never take an ordinary record\'s place', () async {
      const kept = DirectoryShownMessageStore.maxRecorded;
      final store = open();
      // One short of the bound, the oldest a DM from ten minutes ago.
      final dm = now.subtract(const Duration(minutes: 10));
      await store.recordShown('community', _id(1), dm);
      for (var n = 2; n < kept; n++) {
        await store.recordShown(
          'community',
          _id(n),
          // All newer than the DM.
          now.subtract(Duration(milliseconds: (kept - n) * 200)),
        );
      }
      // A background group claim, then one more message seen in the app.
      final held = Completer<void>();
      DirectoryShownMessageStore.debugBeforeGroupBookkeeping = () =>
          held.future;
      addTearDown(() {
        DirectoryShownMessageStore.debugBeforeGroupBookkeeping = null;
        if (!held.isCompleted) held.complete();
      });
      expect(
        await store.claim(
          'community',
          _id(kept + 1),
          now.subtract(const Duration(minutes: 1)),
          groupMention: true,
          groupOnly: true,
        ),
        isTrue,
      );
      // Before the claim's bookkeeping, which is held, finishes.
      await store.recordShown('community', _id(kept + 2), now);
      await DirectoryShownMessageStore(
        directory,
        now: () => now,
      ).trimRecorded('community');

      expect(await store.isShown('community', _id(1), dm), isTrue);
      expect(await store.claim('community', _id(1), dm), isFalse);
    });

    test('are pruned past one that cannot be deleted', () async {
      final store = open();
      expect(
        await store.claim(
          'community',
          _id(1),
          now.subtract(const Duration(minutes: 1)),
        ),
        isTrue,
      );
      final ids = [for (var n = 2; n < 14; n++) n];
      for (final n in ids) {
        await store.recordShown(
          'community',
          _id(n),
          stale.subtract(Duration(seconds: n)),
        );
      }
      await IOOverrides.runWithIOOverrides(
        () => open().newestShown('community'),
        _StuckOverrides(_id(2)),
      );
      expect(left(ids), 1);
      expect(left([2]), 1);
    });

    test('past one that cannot be deleted still keep a won claim to its '
        'window', () async {
      expect(await open().claim('community', _id(1), now), isTrue);
      await open().recordShown('community', _id(2), stale);
      // Older than the window: shown and pruned before, now fetched again.
      final won = await IOOverrides.runWithIOOverrides(
        () => open().claim(
          'community',
          _id(3),
          now.subtract(const Duration(minutes: 31)),
        ),
        _StuckOverrides(_id(2)),
      );
      expect(won, isFalse);
    });
  });

  group('group mentions', () {
    Iterable<String> files() => [
      for (final entry in directory.listSync(recursive: true))
        if (entry is File) entry.uri.pathSegments.last,
    ];

    test('in a community that shows only them are pruned on every wake, '
        'once no read can reach them', () async {
      final enrolled = now.subtract(const Duration(hours: 3));
      await DirectoryShownMessageStore(
        directory,
        now: () => enrolled,
      ).recordBaseline('community', enrolled);
      // Group mentions shown over the hours since, each as it arrived.
      for (var n = 1; n <= 12; n++) {
        final at = enrolled.add(Duration(minutes: 15 * n));
        expect(
          await DirectoryShownMessageStore(
            directory,
            now: () => at,
          ).claim('community', _id(n), at, groupMention: true),
          isTrue,
        );
      }

      await open().newestShown('community');

      final claims = files().where((name) => name.startsWith('c-')).toList()
        ..sort();
      // Only what a read can still reach: within the hour and its reorder
      // window. The newest group mention is kept for the group start, and the
      // floor stays.
      expect(claims, [
        for (var n = 7; n <= 12; n++)
          'c-${_name(enrolled.add(Duration(minutes: 15 * n)), n)}',
      ]);
      expect(files().where((name) => name.startsWith('g-')), hasLength(2));
      expect((await open().groupProgress('community')).floor, enrolled);
    });

    test('one no ordinary read can return follows the group reads alone; '
        'one it can stays while the ordinary read reaches it', () async {
      // One ordinary message long ago, so the ordinary read starts there.
      final long = now.subtract(const Duration(hours: 4));
      expect(
        await DirectoryShownMessageStore(
          directory,
          now: () => long,
        ).claim('community', _id(1), long),
        isTrue,
      );
      final shown = now.subtract(const Duration(hours: 2));
      final store = DirectoryShownMessageStore(directory, now: () => shown);
      expect(
        await store.claim(
          'community',
          _id(2),
          shown,
          groupMention: true,
          groupOnly: true,
        ),
        isTrue,
      );
      expect(
        await store.claim('community', _id(3), shown, groupMention: true),
        isTrue,
      );

      await open().newestShown('community');

      final claims = files().where((name) => name.startsWith('c-')).toSet();
      expect(claims, {'c-${_name(long, 1)}', 'c-${_name(shown, 3)}'});
      expect(files().where((name) => name.startsWith('o-')), isEmpty);
    });

    test('a floor written while the clock ran fast is retired with its '
        'baseline', () async {
      final fast = now.add(const Duration(hours: 2));
      await DirectoryShownMessageStore(
        directory,
        now: () => fast,
      ).recordBaseline('community', fast);

      expect((await open().groupProgress('community')).floor, isNull);
      expect(files().where((name) => name.startsWith('f-')), isEmpty);
      expect(await open().newestShown('community'), isNull);
    });
  });

  group('baseline', () {
    test('is the newest time of a community with no record', () async {
      final store = open();
      final enrolled = now.subtract(const Duration(hours: 2));
      await store.recordBaseline('community', enrolled);
      expect((await store.newestShown('community'))?.at, enrolled);
      // Communities don't share a record.
      expect((await store.newestShown('another'))?.at, isNull);
    });

    test('is recorded as of now when dated in the future', () async {
      final store = open();
      await store.recordBaseline('community', now.add(const Duration(days: 1)));
      expect((await store.newestShown('community'))?.at, now);
    });

    test('changes nothing once a community has a record', () async {
      final store = open();
      final shown = now.subtract(const Duration(minutes: 30));
      expect(await store.claim('community', _id(1), shown), isTrue);

      await store.recordBaseline('community', now);
      expect((await store.newestShown('community'))?.at, shown);

      // Nor does enrolling again move an earlier baseline.
      final first = now.subtract(const Duration(hours: 3));
      await store.recordBaseline('another', first);
      await store.recordBaseline('another', now);
      expect((await store.newestShown('another'))?.at, first);
    });

    test('is passed by a later claim, and keeps the reorder window', () async {
      final store = open();
      await store.recordBaseline(
        'community',
        now.subtract(const Duration(hours: 2)),
      );
      expect(
        await store.claim(
          'community',
          _id(1),
          now.subtract(const Duration(minutes: 1)),
        ),
        isTrue,
      );
      expect(await store.newestShown('community'), (
        at: now.subtract(const Duration(minutes: 1)),
        baseline: false,
      ));
      // The baseline is old history now, so it no longer holds a message back.
      expect(
        await store.claim(
          'community',
          _id(2),
          now.subtract(const Duration(hours: 2)),
        ),
        isFalse,
      );
    });

    test('does not hold back a message sent after it', () async {
      final store = open();
      final enrolled = now.subtract(const Duration(hours: 2));
      await store.recordBaseline('community', enrolled);
      expect(
        await store.claim(
          'community',
          _id(1),
          enrolled.add(const Duration(minutes: 1)),
        ),
        isTrue,
      );
    });

    test('is reported until a message as new as it is shown', () async {
      final store = open();
      final enrolled = now.subtract(const Duration(hours: 2));
      await store.recordBaseline('community', enrolled);
      expect(await store.newestShown('community'), (
        at: enrolled,
        baseline: true,
      ));
      // A message from the same second counts as shown.
      expect(await store.claim('community', _id(1), enrolled), isTrue);
      expect(await store.newestShown('community'), (
        at: enrolled,
        baseline: false,
      ));
    });

    test(
      'restarts when push is turned back on, and keeps what was shown',
      () async {
        final store = open();
        final shown = now.subtract(const Duration(minutes: 1));
        await store.recordBaseline(
          'community',
          now.subtract(const Duration(days: 3)),
        );
        expect(await store.claim('community', _id(1), shown), isTrue);

        await store.recordBaseline('community', now, restart: true);
        expect(await store.newestShown('community'), (at: now, baseline: true));
        // Turned off and on again within the window, the message shown before
        // is still not shown again.
        expect(await store.claim('community', _id(1), shown), isFalse);
        // A restart dated in the future is recorded as of now.
        await store.recordBaseline(
          'community',
          now.add(const Duration(days: 1)),
          restart: true,
        );
        expect((await store.newestShown('community'))?.at, now);
      },
    );

    test('written while the clock ran fast is dropped once it is corrected, '
        'and keeps what was shown', () async {
      final shown = now.subtract(const Duration(minutes: 5));
      expect(await open().claim('community', _id(1), shown), isTrue);
      final fast = now.add(const Duration(minutes: 40));
      await DirectoryShownMessageStore(
        directory,
        now: () => fast,
      ).recordBaseline('community', fast, restart: true);

      final store = open();
      expect(await store.newestShown('community'), (
        at: shown,
        baseline: false,
      ));
      expect(
        await store.claim(
          'community',
          _id(2),
          now.subtract(const Duration(minutes: 1)),
        ),
        isTrue,
      );
      expect(await store.claim('community', _id(1), shown), isFalse);
      // Once real time passes where it was, it doesn't come back.
      final later = DirectoryShownMessageStore(
        directory,
        now: () => fast.add(const Duration(minutes: 10)),
      );
      expect(await later.newestShown('community'), (
        at: now.subtract(const Duration(minutes: 1)),
        baseline: false,
      ));
    });

    group(
      'restarted while the clock ran a few seconds fast, then corrected',
      () {
        Future<void> restartAhead() =>
            DirectoryShownMessageStore(
              directory,
              now: () => now.add(const Duration(seconds: 3)),
            ).recordBaseline(
              'community',
              now.add(const Duration(seconds: 3)),
              restart: true,
            );

        test('does not bring back the earlier baseline', () async {
          await open().recordBaseline(
            'community',
            now.subtract(const Duration(days: 2)),
          );
          await restartAhead();
          expect(await open().newestShown('community'), isNull);
        });

        test('falls back to what was shown', () async {
          final shown = now.subtract(const Duration(days: 2, minutes: 5));
          expect(await open().claim('community', _id(1), shown), isTrue);
          await open().recordBaseline(
            'community',
            now.subtract(const Duration(days: 2)),
            restart: true,
          );
          await restartAhead();
          expect(await open().newestShown('community'), (
            at: shown,
            baseline: false,
          ));
        });
      },
    );

    test('concurrent with claims never loses a claim or the record', () async {
      final enrolled = now.subtract(const Duration(hours: 2));
      final shown = now.subtract(const Duration(minutes: 1));
      final results = await Future.wait([
        for (var i = 0; i < 10; i++)
          open().recordBaseline('community', enrolled).then((_) => true),
        for (var i = 0; i < 10; i++) open().claim('community', _id(1), shown),
      ]);
      // Of the claims for one message, exactly one wins.
      expect(results.skip(10).where((won) => won), hasLength(1));
      // The record is never behind the message that was shown.
      expect(
        (await open().newestShown('community'))!.at.isBefore(shown),
        isFalse,
      );
    });
    test('restarted while the clock ran fast keeps the record of what was '
        'shown, through a wake that reaches no relay', () async {
      final shown = now.subtract(const Duration(minutes: 14));
      expect(await open().claim('community', _id(1), shown), isTrue);
      final fast = now.add(const Duration(seconds: 90));
      final ahead = DirectoryShownMessageStore(directory, now: () => fast);
      await ahead.recordBaseline('community', fast, restart: true);
      // A wake while the clock is still fast, whose fetch then fails.
      expect(await ahead.newestShown('community'), (at: fast, baseline: true));

      final store = open();
      expect(await store.newestShown('community'), (
        at: shown,
        baseline: false,
      ));
      expect(await store.claim('community', _id(1), shown), isFalse);
      expect(await open().newestShown('community'), (
        at: shown,
        baseline: false,
      ));
    });

    test('read while the clock ran fast does not let a later claim in the '
        'same wake prune a restart written meanwhile', () async {
      var clock = now.add(const Duration(minutes: 16));
      final wake = DirectoryShownMessageStore(directory, now: () => clock);
      await wake.recordBaseline('community', clock);
      expect(await wake.newestShown('community'), (at: clock, baseline: true));
      clock = now;
      await open().recordBaseline('community', now, restart: true);
      expect(
        await wake.claim(
          'community',
          _id(1),
          now.add(const Duration(minutes: 2)),
        ),
        isTrue,
      );

      final overrides = _StuckOverrides();
      final newest = await IOOverrides.runWithIOOverrides(
        () => open().newestShown('community'),
        overrides,
      );
      expect(newest, (at: now, baseline: false));
      final baseline = sha256.convert('baseline'.codeUnits).toString();
      // The restart's baseline, and the floor written beside it.
      expect(overrides.listed.where((name) => name.endsWith(baseline)), [
        'f-${_name(now, 0).replaceFirst(_id(0), baseline)}',
        'w-${_name(now, 0).replaceFirst(_id(0), baseline)}',
      ]);
    });

    test('restarted when the earlier baseline cannot be retired fails and '
        'writes no new one', () async {
      final enrolled = now.subtract(const Duration(days: 2));
      await open().recordBaseline('community', enrolled);
      final baseline = sha256.convert('baseline'.codeUnits).toString();
      await expectLater(
        IOOverrides.runWithIOOverrides(
          () => open().recordBaseline('community', now, restart: true),
          _StuckOverrides(baseline),
        ),
        throwsA(isA<PathAccessException>()),
      );
      expect(await open().newestShown('community'), (
        at: enrolled,
        baseline: true,
      ));
    });
  });
}

/// B's write, for another isolate: it takes the group memory lock over and
/// holds it until `b-go` appears. Built here so the closure sent carries only
/// these two paths.
Future<void> Function() _takeOverGroupMemory(String root, String community) =>
    () async {
      DirectoryShownMessageStore.debugBeforeGroupMemoryRename = () async {
        File('$community/b-holds').createSync();
        while (!File('$community/b-go').existsSync()) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      };
      await DirectoryShownMessageStore(
        Directory(root),
      ).writeGroupMemory('community', 'B');
    };
