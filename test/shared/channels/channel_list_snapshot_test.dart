import 'dart:async';
import 'package:file/file.dart' as fs;
import 'dart:io';
import 'package:file/local.dart';
import 'package:file/memory.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/shared/relay/relay_provider.dart' show RelayConfig;
import 'package:buzz/shared/channels/channel_list_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _pubkey = 'ABCDEF';
const _relay = 'https://relay.example';

final _channel = Channel(
  id: 'dm-1',
  name: 'DM',
  channelType: 'dm',
  labels: const ['buzz.solo'],
  visibility: 'private',
  description: '',
  topic: 'topic',
  purpose: 'purpose',
  createdBy: 'creator',
  createdAt: DateTime.utc(2026, 1, 2),
  memberCount: 2,
  lastMessageAt: DateTime.utc(2026, 1, 3),
  archivedAt: DateTime.utc(2026, 1, 4),
  participants: const ['Alice'],
  participantPubkeys: const ['alice'],
  isMember: true,
  ttlSeconds: 60,
  ttlDeadline: DateTime.utc(2026, 1, 5),
);

ChannelListSnapshot _snapshot([List<Channel>? channels]) => ChannelListSnapshot(
  channels: [
    for (final c in channels ?? [_channel]) c.toJson(),
  ],
  hiddenDmIds: const {'dm-2'},
  verifiedHuddleIds: const {'huddle-room'},
);

void main() {
  late SharedPreferences prefs;
  late ChannelListSnapshotStorage storage;
  late _SnapshotStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _SnapshotStore();
    SharedPreferencesStorePlatform.instance = store;
    prefs = await SharedPreferences.getInstance();
    storage = ChannelListSnapshotStorage(
      prefs,
      files: UnreadFiles(MemoryFileSystem().directory('/unread')),
    );
  });

  test('round-trips every channel field and hidden DMs', () async {
    final token = storage.capture(_pubkey, _relay);
    expect(await storage.write(token, _snapshot()), isTrue);

    final restored = storage.read(_pubkey, _relay)!;
    final channel = Channel.fromJson(restored.channels.single);
    expect(channel.toJson(), _channel.toJson());
    expect(channel.isArchived, isTrue);
    expect(channel.isEphemeral, isTrue);
    expect(restored.hiddenDmIds, {'dm-2'});
    expect(restored.verifiedHuddleIds, {'huddle-room'});
  });

  test('scopes by identity and relay, folding websocket origins', () async {
    await storage.write(storage.capture(_pubkey, _relay), _snapshot());

    for (final relay in [
      'wss://RELAY.example/',
      'wss://relay.example:443',
      ' https://RELAY.example/ ',
    ]) {
      expect(storage.read('abcdef', relay), isNotNull);
    }
    expect(storage.read(_pubkey, 'wss://relay.example:8443'), isNull);
    expect(
      ChannelListSnapshotStorage.key(_pubkey, 'ws://relay.example:80'),
      ChannelListSnapshotStorage.key(_pubkey, 'http://relay.example'),
    );
    expect(storage.read('other', _relay), isNull);
    expect(storage.read(_pubkey, 'https://other.example'), isNull);
  });

  test('escaped relay paths have idempotent writer and cleanup keys', () async {
    for (final relay in [
      'wss://relay.example/a%2Fb',
      'wss://relay.example/a%2fb/',
      'wss://RELAY.example:443/a%20b',
    ]) {
      final canonical = RelayConfig(baseUrl: relay).baseUrl;
      expect(
        ChannelListSnapshotStorage.key(_pubkey, relay),
        ChannelListSnapshotStorage.key(_pubkey, canonical),
      );
      final token = storage.capture(_pubkey, canonical);
      await storage.write(token, _snapshot());
      await storage.removeOrphans({
        ChannelListSnapshotStorage.key(_pubkey, relay),
      });
      expect(storage.read(_pubkey, canonical), isNotNull);
      expect(await storage.write(token, _snapshot()), isTrue);
    }
  });

  test(
    'unchanged snapshots skip disk writes, failed writes remain retryable',
    () async {
      final token = storage.capture(_pubkey, _relay);
      expect(await storage.write(token, _snapshot()), isTrue);
      expect(
        await ChannelListSnapshotStorage(prefs).write(token, _snapshot()),
        isTrue,
      );
      expect(store.writes, 1);
      final changed = ChannelListSnapshot(channels: [], hiddenDmIds: {});
      for (final failure in ['false', 'throw']) {
        store.failure = failure;
        final result = storage.write(token, changed);
        if (failure == 'throw') {
          await expectLater(result, throwsStateError);
        } else {
          expect(await result, isFalse);
        }
        store.failure = null;
        final beforeRetry = store.writes;
        expect(
          await ChannelListSnapshotStorage(prefs).write(token, changed),
          isTrue,
        );
        expect(store.writes, beforeRetry + 1);
        expect(await storage.write(token, _snapshot()), isTrue);
      }
    },
  );

  test(
    'a cold file reader sees the last write and removal wins a queued save',
    () async {
      final root = await Directory.systemTemp.createTemp('unread-files-');
      addTearDown(() => root.delete(recursive: true));
      final directory = const LocalFileSystem().directory(root.path);
      final files = UnreadFiles(directory);
      final writer = ChannelListSnapshotStorage(prefs, files: files);
      final token = writer.capture(_pubkey, _relay);
      await writer.write(token, _snapshot());
      final before = store.writes;
      await Future.wait([
        writer.writeHighlights(token, '{"first":[]}'),
        writer.writeHighlights(token, '{"last":[]}'),
      ]);
      expect(store.writes, before);
      final cold = ChannelListSnapshotStorage(
        prefs,
        files: UnreadFiles(directory),
      );
      expect(await cold.readHighlights(token), {'last': []});
      final writing = writer.writeHighlights(token, '{"late":[]}');
      await writer.remove(_pubkey, _relay);
      await writing;
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test(
    'a busy cache keeps only the newest pending save and lets other scopes read',
    () async {
      final root = MemoryFileSystem().directory('/cache')..createSync();
      final gate = _SlowDirectory(root);
      final files = UnreadFiles(gate);
      final first = files.write('a', 'first');
      await gate.started.future;
      final second = files.write('a', 'second');
      final latest = files.write('a', 'latest');
      try {
        await files
            .write('b', 'independent')
            .timeout(const Duration(seconds: 2));
        expect(await files.read('b'), 'independent');
      } finally {
        gate.resume.complete();
        await Future.wait([first, second, latest]);
      }
      expect(await files.read('a'), 'latest');
      expect(gate.creates, 3);
    },
  );

  test(
    'a failed orphan scan does not prevent sign-out and retries on the next sweep',
    () async {
      final root = MemoryFileSystem().directory('/cache')..createSync();
      final gate = _SlowDirectory(root)..failScan = true;
      await root.childFile('orphan').writeAsString('old');
      final snapshots = ChannelListSnapshotStorage(
        prefs,
        files: UnreadFiles(gate),
      );
      await snapshots.removeOrphans({});
      expect(await root.list().toList(), hasLength(1));
      gate.failScan = false;
      await snapshots.removeOrphans({});
      expect(await root.list().toList(), isEmpty);
    },
  );

  test('removal retires tokens captured before it, on any instance', () async {
    final stale = storage.capture(_pubkey, _relay);
    await storage.write(stale, _snapshot());
    const raw = '{"alpha":[]}';
    expect(await storage.writeHighlights(stale, raw), isTrue);
    final writes = store.writes;
    expect(await storage.writeHighlights(stale, raw), isTrue);
    expect(store.writes, writes);
    expect(
      await storage.readHighlights(storage.capture(_pubkey, _relay)),
      contains('alpha'),
    );
    expect(
      await storage.readHighlights(storage.capture('other', _relay)),
      isEmpty,
    );
    await storage.removeOrphans({
      ChannelListSnapshotStorage.key(_pubkey, _relay),
    });
    expect(
      await storage.readHighlights(storage.capture(_pubkey, _relay)),
      contains('alpha'),
    );

    await ChannelListSnapshotStorage(
      prefs,
      files: storage.files,
    ).remove(_pubkey, _relay);

    expect(storage.read(_pubkey, _relay), isNull);
    expect(await storage.write(stale, _snapshot()), isFalse);
    expect(storage.read(_pubkey, _relay), isNull);
    final fresh = storage.capture(_pubkey, _relay);
    expect(await storage.write(fresh, _snapshot()), isTrue);
    expect(await storage.writeHighlights(stale, raw), isFalse);
    expect(
      await storage.readHighlights(storage.capture(_pubkey, _relay)),
      isEmpty,
    );
    expect(await storage.writeHighlights(fresh, raw), isTrue);
    await storage.removeOrphans({});
    expect(
      await storage.readHighlights(storage.capture(_pubkey, _relay)),
      isEmpty,
    );
  });

  test('corrupt, unsupported and oversized data is discarded', () async {
    final key = ChannelListSnapshotStorage.key(_pubkey, _relay);
    final tooMany = List.filled(maxChannelListSnapshotChannels + 1, '{}');
    for (final raw in [
      'not json',
      '{"v":2,"channels":[],"hidden_dm_ids":[]}',
      '{"v":1,"channels":[${tooMany.join(',')}],"hidden_dm_ids":[]}',
      // Fits in UTF-16 code units, exceeds the cap in UTF-8 bytes.
      '{"v":1,"channels":[],"hidden_dm_ids":'
          '["${'é' * (maxChannelListSnapshotBytes ~/ 2 + 1)}"]}',
    ]) {
      await prefs.setString(key, raw);
      expect(storage.read(_pubkey, _relay), isNull);
      expect(prefs.containsKey(key), isFalse);
    }

    await storage.write(storage.capture(_pubkey, _relay), _snapshot());
    final oversized = [
      for (var i = 0; i <= maxChannelListSnapshotChannels; i++) _channel,
    ];
    expect(
      await storage.write(
        storage.capture(_pubkey, _relay),
        _snapshot(oversized),
      ),
      isFalse,
    );
    expect(storage.read(_pubkey, _relay), isNull);
  });
}

class _SnapshotStore extends InMemorySharedPreferencesStore {
  _SnapshotStore() : super.empty();
  int writes = 0;
  String? failure;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    writes++;
    if (failure == 'false') return false;
    if (failure == 'throw') throw StateError('disk failure');
    return super.setValue(type, key, value);
  }
}

class _SlowDirectory implements fs.Directory {
  _SlowDirectory(this.root);
  final fs.Directory root;
  final started = Completer<void>();
  final resume = Completer<void>();
  int creates = 0;
  bool failScan = false;
  @override
  Future<fs.Directory> create({bool recursive = false}) async {
    if (++creates == 1) {
      started.complete();
      await resume.future;
    }
    return root.create(recursive: recursive);
  }

  @override
  fs.File childFile(String name) => root.childFile(name);
  @override
  Future<bool> exists() => root.exists();
  @override
  Stream<fs.FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => failScan
      ? Stream.error(const FileSystemException('scan failed'))
      : root.list(followLinks: followLinks);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
