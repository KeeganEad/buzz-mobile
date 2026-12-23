import 'dart:async';
import 'package:file/memory.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart';
import 'package:buzz/shared/channels/channel_list_snapshot.dart';
import 'package:buzz/shared/channels/open_channel_directory_storage.dart';
import 'package:buzz/shared/channels/saved_message_store.dart';
import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:buzz/shared/outbox/text_outbox_store.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_mute_edits.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:buzz/shared/relay/media_disk_cache.dart';
import 'package:buzz/shared/relay/relay_provider.dart' show RelayConfig;
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/community/community_storage.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/push/android_push_authority.dart';
import 'package:buzz/shared/push/dev_push_lease.dart' show BuzzPushLeaseState;
import 'package:buzz/shared/push/push_avatar_cache.dart';
import 'package:buzz/shared/push/push_bridge.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:buzz/shared/push/foreground_shown_recorder.dart';
import 'package:buzz/shared/push/shown_message_store.dart';
import 'package:buzz/shared/relay/signed_event_relay.dart'
    show SignedEventUnacknowledged;
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/android_push_fakes.dart';
import 'community_storage_test.dart';

part 'community_push_cases.dart';

void main() => _CommunityTests().register();

class _CommunityTests {
  late FakeSecureStorage fakeSecure;
  late CommunityStorage communityStorage;
  late ProviderContainer container;
  late List<List<Community>> snapshots;
  late List<String> deactivatedCommunityIds;
  late List<int?> deactivationGenerations;
  late List<String> journaledCommunityIds;
  late int revocationTriggers;
  late CommunityPushLeaseRevocationTrigger revocationTrigger;
  late CommunityPushLeaseDeactivator deactivator;

  ProviderContainer createContainer({
    List<Override> overrides = const [],
    CommunityPushLeaseRevocationEnqueuer? enqueueRevocation,
  }) {
    Future<void> writeSnapshot(List<Community> communities) async {
      snapshots.add(List.of(communities));
    }

    return ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(communityStorage),
        communitySnapshotWriterProvider.overrideWithValue(writeSnapshot),
        communityPushLeaseDeactivatorProvider.overrideWithValue(deactivator),
        communityPushLeaseRevocationEnqueuerProvider.overrideWithValue(
          enqueueRevocation ??
              (community) async {
                journaledCommunityIds.add(community.id);
                return true;
              },
        ),
        communityPushLeaseRevocationTriggerProvider.overrideWithValue(
          revocationTrigger,
        ),
        ...overrides,
      ],
    );
  }

  void register() {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUp(() => FlutterSecureStorage.setMockInitialValues({}));

    setUp(() {
      fakeSecure = FakeSecureStorage();
      communityStorage = CommunityStorage(secure: fakeSecure);
      snapshots = [];
      deactivatedCommunityIds = [];
      deactivationGenerations = [];
      journaledCommunityIds = [];
      revocationTriggers = 0;
      revocationTrigger = () async {
        revocationTriggers += 1;
      };
      deactivator = (community, {generation, deadline}) async {
        deactivatedCommunityIds.add(community.id);
        deactivationGenerations.add(generation);
      };
    });

    tearDown(() => container.dispose());

    group('CommunityListNotifier', registerListCases);

    test('switching and removing name the new member at once', () async {
      final reporter = _MemberRecorder();
      final one = nostr.Keys.generate();
      final two = nostr.Keys.generate();
      final ws1 = Community.create(
        name: 'One',
        relayUrl: 'https://one.example.com',
        nsec: one.nsec,
      );
      final ws2 = Community.create(
        name: 'Two',
        relayUrl: 'https://two.example.com',
        nsec: two.nsec,
      );
      await communityStorage.save(ws1);
      await communityStorage.save(ws2);
      container = createContainer(
        overrides: [diagnosticReporterProvider.overrideWithValue(reporter)],
      );
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      await notifier.switchCommunity(ws1.id);
      expect(reporter.member, one.public);
      await notifier.switchCommunity(ws2.id);
      expect(reporter.member, two.public);
      await notifier.removeCommunity(ws2.id);
      expect(reporter.member, one.public);
      await notifier.removeCommunity(ws1.id);
      expect(reporter.member, isNull);
    });

    test('switching names the member from storage, not a stale list', () async {
      final reporter = _MemberRecorder();
      container = createContainer(
        overrides: [diagnosticReporterProvider.overrideWithValue(reporter)],
      );
      await container.read(communityListProvider.future);
      final keys = nostr.Keys.generate();
      final saved = Community.create(
        name: 'Saved',
        relayUrl: 'https://saved.example.com',
        nsec: keys.nsec,
      );
      // Saved, but not yet in the provider's list, as while it reloads after
      // sign-in.
      await communityStorage.save(saved);

      await container
          .read(communityListProvider.notifier)
          .switchCommunity(saved.id);

      expect(reporter.member, keys.public);
    });

    test('a switch whose read fails changes nothing and can retry', () async {
      final storage = _FailingLoadStorage(fakeSecure);
      communityStorage = storage;
      final a = Community.create(
        name: 'A',
        relayUrl: 'https://a.example.com',
        nsec: nostr.Keys.generate().nsec,
      );
      final b = Community.create(
        name: 'B',
        relayUrl: 'https://b.example.com',
        nsec: nostr.Keys.generate().nsec,
      );
      await communityStorage.save(a);
      await communityStorage.save(b);
      container = createContainer();
      final notifier = container.read(communityListProvider.notifier);
      await container.read(communityListProvider.future);
      await notifier.switchCommunity(a.id);

      storage.failNextLoad = true;
      await expectLater(notifier.switchCommunity(b.id), throwsStateError);
      expect(await storage.loadActiveId(), a.id);

      await notifier.switchCommunity(b.id);
      expect(await storage.loadActiveId(), b.id);
      expect((await container.read(activeCommunityProvider.future))?.id, b.id);
    });

    group('activeCommunityProvider', () {
      test('returns null when no communities', () async {
        container = createContainer();
        final active = await container.read(activeCommunityProvider.future);
        expect(active, isNull);
      });

      test('returns community matching active ID', () async {
        final ws = Community.create(
          name: 'Test',
          relayUrl: 'https://test.example.com',
        );
        await communityStorage.save(ws);
        container = createContainer();
        await container.read(communityListProvider.future);
        final notifier = container.read(communityListProvider.notifier);
        await notifier.switchCommunity(ws.id);

        final active = await container.read(activeCommunityProvider.future);
        expect(active, isNotNull);
        expect(active!.id, ws.id);
        expect(active.name, 'Test');
      });

      test('falls back without persisting when active ID is missing', () async {
        final community = Community.create(
          name: 'Fallback',
          relayUrl: 'https://test.example.com',
        );
        await communityStorage.save(community);
        container = createContainer();

        final active = await container.read(activeCommunityProvider.future);
        expect(active?.id, community.id);
        expect(await communityStorage.loadActiveId(), isNull);
      });

      test('falls back to first community if active ID is invalid', () async {
        final ws = Community.create(
          name: 'Fallback',
          relayUrl: 'https://test.example.com',
        );
        await communityStorage.save(ws);
        container = createContainer();
        await container.read(communityListProvider.future);

        // Set an invalid active ID.
        await communityStorage.saveActiveId('nonexistent-id');

        // Re-read — should fall back.
        container.invalidate(activeCommunityProvider);
        final active = await container.read(activeCommunityProvider.future);
        expect(active, isNotNull);
        expect(active!.id, ws.id);
        expect(await communityStorage.loadActiveId(), 'nonexistent-id');
      });
    });
  }

  void registerListCases() {
    test('loads empty list initially', () async {
      container = createContainer();
      final communities = await container.read(communityListProvider.future);
      expect(communities, isEmpty);
      expect(snapshots, [isEmpty]);
    });

    test('exports migrated communities on startup', () async {
      final community = Community.create(
        name: 'Migrated',
        relayUrl: 'https://migrated.example.com',
        nsec: nostr.Keys.generate().nsec,
      );
      // Seed legacy storage to exercise the same migration path as an app
      // upgrade.
      fakeSecure['buzz_workspaces'] = jsonEncode([community.toJson()]);

      container = createContainer();
      await container.read(communityListProvider.future);

      expect(snapshots.single.single.id, community.id);
      expect(fakeSecure['buzz_workspaces'], isNull);
    });

    test('skips an unchanged snapshot after provider invalidation', () async {
      final community = Community.create(
        name: 'Stored',
        relayUrl: 'https://stored.example.com',
        nsec: nostr.Keys.generate().nsec,
      );
      await communityStorage.save(community);
      container = createContainer();

      await container.read(communityListProvider.future);
      container.invalidate(communityListProvider);
      await container.read(communityListProvider.future);

      expect(snapshots, hasLength(1));
    });

    registerPushCases();

    test('removeCommunity removes from list', () async {
      final ws = Community.create(
        name: 'Test',
        relayUrl: 'https://test.example.com',
      );
      await communityStorage.save(ws);
      container = createContainer();
      await container.read(communityListProvider.future);
      await container
          .read(communityListProvider.notifier)
          .removeCommunity(ws.id);

      final communities = await container.read(communityListProvider.future);
      expect(communities, isEmpty);
      expect(journaledCommunityIds, [ws.id]);
      expect(deactivatedCommunityIds, isEmpty);
      expect(revocationTriggers, 1);
    });

    test(
      'removal deletes the channel list snapshot and retires writers',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final keys = nostr.Keys.generate();
        final community = Community.create(
          name: 'Cached',
          relayUrl: 'wss://cached.example.com:443',
          pubkey: 'incorrect-declared-key',
          nsec: '  ${keys.nsec}  ',
        );
        final otherScope = Community.create(
          name: 'Other',
          relayUrl: 'https://other.example.com',
          nsec: keys.nsec,
        );
        final snapshots = ChannelListSnapshotStorage(prefs);
        const snapshot = ChannelListSnapshot(channels: [], hiddenDmIds: {});
        await communityStorage.save(community);
        await communityStorage.save(otherScope);
        // Use the actual provider writer origin, not the raw persisted URL.
        final writerRelay = RelayConfig(baseUrl: community.relayUrl).baseUrl;
        // A refresh captured its token before removal and writes after it.
        final inFlight = snapshots.capture(keys.public, writerRelay);
        await snapshots.write(inFlight, snapshot);
        await snapshots.write(
          snapshots.capture(keys.public, otherScope.relayUrl),
          snapshot,
        );
        final savedRoot = await Directory.systemTemp.createTemp('saved_root');
        addTearDown(() => savedRoot.delete(recursive: true));
        container = createContainer(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            savedMessageRootProvider.overrideWith((ref) async => savedRoot),
          ],
        );
        final notifier = container.read(communityListProvider.notifier);
        await container.read(communityListProvider.future);
        // Saved messages are scoped by the key the nsec signs with, not the
        // declared pubkey.
        final saved = container.read(savedMessageStoreProvider);
        final savedScope = (communityId: community.id, pubkey: keys.public);
        final otherSavedScope = (
          communityId: otherScope.id,
          pubkey: keys.public,
        );
        await _saveMessage(saved, savedScope, keys.secret);
        await _saveMessage(saved, otherSavedScope, keys.secret);
        final inFlightSave = saved.capture(savedScope, _savedPage);
        expect(await _readSaved(saved, savedScope), hasLength(1));

        await notifier.removeCommunity(community.id);

        expect(snapshots.read(keys.public, writerRelay), isNull);
        expect(await snapshots.write(inFlight, snapshot), isFalse);
        expect(snapshots.read(keys.public, writerRelay), isNull);
        expect(snapshots.read(keys.public, otherScope.relayUrl), isNotNull);
        await saved.save(inFlightSave, [
          _savedMessage(keys.secret),
        ], relayAuthor: null);
        expect(await _readSaved(saved, savedScope), isNull);
        expect(await _readSaved(saved, otherSavedScope), hasLength(1));
      },
    );

    test('startup does not wait for orphan disk deletes', () async {
      SharedPreferences.setMockInitialValues({});
      final store = _SnapshotStore();
      SharedPreferencesStorePlatform.instance = store;
      final prefs = await SharedPreferences.getInstance();
      final cache = ChannelListSnapshotStorage(prefs);
      const snapshot = ChannelListSnapshot(channels: [], hiddenDmIds: {});
      for (final id in ['orphan-a', 'orphan-b']) {
        await cache.write(
          cache.capture(id, 'https://orphan.example'),
          snapshot,
        );
      }
      final gate = store.removeGate = Completer<void>();
      container = createContainer(
        overrides: [savedPrefsProvider.overrideWithValue(prefs)],
      );
      expect(await container.read(communityListProvider.future), isEmpty);
      // All old deletions are submitted before new scopes can start writers.
      expect(store.removeAttempts, 2);
      final token = cache.capture('orphan-b', 'https://orphan.example');
      expect(await cache.write(token, snapshot), isTrue);
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(await cache.write(token, snapshot), isTrue);
      expect((await store.getAll()).values, [
        prefs.getString(
          ChannelListSnapshotStorage.key('orphan-b', 'https://orphan.example'),
        ),
      ]);
    });

    test(
      'startup and removal discard orphan snapshots and image caches',
      () async {
        final mediaRoot = await Directory.systemTemp.createTemp('media_root');
        addTearDown(() => mediaRoot.delete(recursive: true));
        Future<Directory> seedMedia(Directory directory) async {
          await File('${directory.path}/image').create(recursive: true);
          return directory;
        }

        Future<File> seedDirectory(String communityId, String signer) async {
          final file = OpenChannelDirectoryStorage.fileFor(
            mediaRoot,
            communityId,
            signer,
          );
          await file.create(recursive: true);
          return file;
        }

        // Media sweeps run in the background.
        Future<bool> eventuallyExists(FileSystemEntity directory) async {
          for (var i = 0; i < 50 && await directory.exists(); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          return directory.exists();
        }

        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final cache = ChannelListSnapshotStorage(prefs);
        const snapshot = ChannelListSnapshot(channels: [], hiddenDmIds: {});
        final oldKeys = nostr.Keys.generate();
        final community = Community.create(
          name: 'Stored',
          relayUrl: 'wss://cached.example.com:443',
          nsec: oldKeys.nsec,
        );
        await communityStorage.save(community);
        final oldToken = cache.capture(oldKeys.public, community.relayUrl);
        final restoredToken = cache.capture(
          'restored',
          'https://orphan.example',
        );
        await cache.write(oldToken, snapshot);
        await cache.write(restoredToken, snapshot);
        await prefs.setString('unrelated', 'keep');
        // Saved relay unreads, under the provider's https form of the relay.
        final oldActivity = activityStorageKey(
          oldKeys.public,
          RelayConfig(baseUrl: community.relayUrl).baseUrl,
        );
        final orphanActivity = activityStorageKey(
          'restored',
          'https://orphan.example',
        );
        Future<File> seedActivity(String key) async {
          final file = activityStorageFile(mediaRoot, key);
          await file.parent.create(recursive: true);
          await file.writeAsString('{}');
          return file;
        }

        Future<bool> eventuallyFileExists(File file) async {
          for (var i = 0; i < 100 && await file.exists(); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          return file.exists();
        }

        final outbox = Directory('${mediaRoot.path}/outbox');
        final unrelated = File('${outbox.path}/outbox.sqlite');
        await unrelated.create(recursive: true);
        final other = ActivityMuteEdits(
          prefs,
          orphanActivity,
          () async => outbox,
        );
        other.recordMarks([ReadIntent.markUnread('other')]);
        expect(await other.flush(), isTrue);
        final keptFiles = outbox.listSync().map((f) => f.path).toSet();
        final oldActivityFile = await seedActivity(oldActivity);
        final orphanActivityFile = await seedActivity(orphanActivity);
        final oldMedia = await seedMedia(
          MediaDiskCache.directoryFor(mediaRoot, community.id, oldKeys.public),
        );
        final oldAvatars = await seedMedia(
          PushAvatarCache.directoryFor(mediaRoot, community.id, oldKeys.public),
        );
        final orphanMedia = await seedMedia(
          MediaDiskCache.communityDirectory(mediaRoot, 'restored'),
        );
        final oldDirectory = await seedDirectory(community.id, oldKeys.public);
        container = createContainer(
          overrides: [
            outboxDirectoryLookupProvider.overrideWithValue(() async => outbox),
            savedPrefsProvider.overrideWithValue(prefs),
            mediaCacheRootProvider.overrideWith((ref) async => mediaRoot),
          ],
        );
        await container.read(communityListProvider.future);
        expect(cache.read(oldKeys.public, community.relayUrl), isNotNull);
        expect(cache.read('restored', 'https://orphan.example'), isNull);
        expect(await cache.write(restoredToken, snapshot), isFalse);
        final writer = container.read(activityMuteEditsProvider(oldActivity));
        writer.recordMarks([ReadIntent.markUnread('kept')]);
        expect(await writer.flush(), isTrue);
        expect(await eventuallyFileExists(orphanActivityFile), isFalse);
        expect(await oldActivityFile.exists(), isTrue);
        expect(await eventuallyExists(orphanMedia), isFalse);
        expect(await oldMedia.exists(), isTrue);
        expect(await oldAvatars.exists(), isTrue);
        expect(await oldDirectory.exists(), isTrue);

        await communityStorage.saveActiveId(community.id);
        await container
            .read(communityListProvider.notifier)
            .removeCommunity(community.id);
        writer.recordMarks([ReadIntent.markUnread('late')]);
        await writer.flush();
        expect(unrelated.existsSync(), isTrue);
        expect(outbox.listSync().map((f) => f.path).toSet(), keptFiles);
        expect(
          await container
              .read(activityMuteEditsProvider(oldActivity))
              .savedBatch(),
          isEmpty,
        );
        expect(await communityStorage.loadAll(), isEmpty);
        expect(prefs.getKeys(), {'unrelated'});
        expect(await cache.write(oldToken, snapshot), isFalse);
        expect(await eventuallyExists(oldMedia), isFalse);
        expect(await eventuallyExists(oldAvatars), isFalse);
        expect(await eventuallyExists(oldDirectory), isFalse);
        expect(await eventuallyFileExists(oldActivityFile), isFalse);
        expect(
          await eventuallyExists(
            MediaDiskCache.communityDirectory(mediaRoot, community.id),
          ),
          isFalse,
        );

        // A backup restored without secure community records is swept at startup.
        container.dispose();
        await prefs.setString(
          ChannelListSnapshotStorage.key('restored', 'https://orphan.example'),
          '{"v":1,"channels":[],"hidden_dm_ids":[]}',
        );
        container = createContainer(
          overrides: [savedPrefsProvider.overrideWithValue(prefs)],
        );
        await container.read(communityListProvider.future);
        expect(prefs.getKeys(), {'unrelated'});
      },
    );

    test(
      'removal does not wait for the caches root to drop saved relay unreads',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final mediaRoot = await Directory.systemTemp.createTemp('media_root');
        addTearDown(() => mediaRoot.delete(recursive: true));
        final keys = nostr.Keys.generate();
        final community = Community.create(
          name: 'Stored',
          relayUrl: 'wss://cached.example.com:443',
          nsec: keys.nsec,
        );
        await communityStorage.save(community);
        await communityStorage.saveActiveId(community.id);
        final activityFile = activityStorageFile(
          mediaRoot,
          activityStorageKey(
            keys.public,
            RelayConfig(baseUrl: community.relayUrl).baseUrl,
          ),
        );
        await activityFile.parent.create(recursive: true);
        await activityFile.writeAsString('{}');
        // The caches root resolves only after the removal, as when the
        // platform's path lookup is slow at sign-out.
        final root = Completer<Directory?>();
        container = createContainer(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            mediaCacheRootProvider.overrideWith((ref) => root.future),
          ],
        );
        await container.read(communityListProvider.future);

        await container
            .read(communityListProvider.notifier)
            .removeCommunity(community.id)
            .timeout(const Duration(seconds: 5));
        expect(await communityStorage.loadAll(), isEmpty);
        expect(await activityFile.exists(), isTrue);

        root.complete(mediaRoot);
        for (var i = 0; i < 100 && await activityFile.exists(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await activityFile.exists(), isFalse);
      },
    );

    test('startup and removal purge saved messages from disk', () async {
      final root = await Directory.systemTemp.createTemp('saved_root');
      addTearDown(() => root.delete(recursive: true));
      final oldKeys = nostr.Keys.generate();
      final community = Community.create(
        name: 'Stored',
        relayUrl: 'wss://cached.example.com:443',
        nsec: oldKeys.nsec,
      );
      await communityStorage.save(community);
      final oldSaved = (communityId: community.id, pubkey: oldKeys.public);
      final orphanSaved = (communityId: 'restored', pubkey: oldKeys.public);
      // A previous launch saved this account's messages and those of a
      // community removed while the app was not running.
      final launch = SavedMessageStore(
        root: () async => root,
        diagnostics: const NoopDiagnosticReporter(),
      );
      await _saveMessage(launch, oldSaved, oldKeys.secret);
      await _saveMessage(launch, orphanSaved, oldKeys.secret);
      late SavedMessageTicket removalInFlight;
      container = createContainer(
        overrides: [savedMessageRootProvider.overrideWith((ref) async => root)],
        enqueueRevocation: (_) async {
          // The active account is still published during revocation journaling.
          removalInFlight = container
              .read(savedMessageStoreProvider)
              .capture(oldSaved, _savedPage);
          return true;
        },
      );
      await container.read(communityListProvider.future);
      final saved = container.read(savedMessageStoreProvider);
      // The store's queue runs the startup sweep before these reads.
      expect(await _readSaved(saved, orphanSaved), isNull);
      expect(await _readSaved(saved, oldSaved), hasLength(1));

      await container.read(activeCommunityProvider.future);
      expect(container.read(savedMessageScopeProvider), oldSaved);

      // The active provider still holds the removed account when the list
      // publishes; the scope must already be gone.
      final scopesDuringRefresh = <SavedMessageScope?>[];
      container.listen(communityListProvider, (_, next) {
        if (next.value?.isEmpty == true &&
            container.read(activeCommunityProvider).value?.id == community.id) {
          scopesDuringRefresh.add(container.read(savedMessageScopeProvider));
        }
      });
      await container
          .read(communityListProvider.notifier)
          .removeCommunity(community.id);
      expect(scopesDuringRefresh, [isNull]);
      await saved.save(removalInFlight, [
        _savedMessage(oldKeys.secret),
      ], relayAuthor: null);
      expect(await _readSaved(saved, oldSaved), isNull);
      // No database or journal survives.
      expect(Directory('${root.path}/saved_messages').listSync(), isEmpty);
    });

    for (final failure in ['false', 'throw']) {
      test(
        'cache delete $failure cannot block sign-out; cleanup retries',
        () async {
          SharedPreferences.setMockInitialValues({});
          final store = _SnapshotStore();
          SharedPreferencesStorePlatform.instance = store;
          final prefs = await SharedPreferences.getInstance();
          final keys = nostr.Keys.generate();
          final community = Community.create(
            name: 'Cached',
            relayUrl: 'https://cache.example',
            nsec: keys.nsec,
          );
          await communityStorage.save(community);
          await communityStorage.saveActiveId(community.id);
          final cache = ChannelListSnapshotStorage(prefs);
          final token = cache.capture(keys.public, community.relayUrl);
          const snapshot = ChannelListSnapshot(channels: [], hiddenDmIds: {});
          await cache.write(token, snapshot);
          container = createContainer(
            overrides: [savedPrefsProvider.overrideWithValue(prefs)],
            enqueueRevocation: (community) async {
              expect(store.removeAttempts, greaterThan(0));
              journaledCommunityIds.add(community.id);
              return true;
            },
          );
          await container.read(communityListProvider.future);
          store.failure = failure;
          await container
              .read(communityListProvider.notifier)
              .removeCommunity(community.id);
          expect(await communityStorage.loadAll(), isEmpty);
          expect(await communityStorage.loadActiveId(), isNull);
          expect(journaledCommunityIds, [community.id]);
          expect(revocationTriggers, 1);
          expect(await cache.write(token, snapshot), isFalse);
          expect(
            (await store.getAll()).keys,
            isNotEmpty,
          ); // Disk deletion failed.
          store.failure = null;
          container.invalidate(communityListProvider);
          await container.read(communityListProvider.future);
          expect(await store.getAll(), isEmpty);
        },
      );
    }

    test(
      'failed unread cache sweep still signs out and triggers revocation',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final files = _FailingSweep();
        final community = Community.create(
          name: 'Test',
          relayUrl: 'https://test.example',
          nsec: nostr.Keys.generate().nsec,
        );
        await communityStorage.save(community);
        await communityStorage.saveActiveId(community.id);
        container = createContainer(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            channelListSnapshotStorageProvider.overrideWithValue(
              ChannelListSnapshotStorage(prefs, files: files),
            ),
          ],
        );
        await container.read(communityListProvider.future);
        files.fail = true;
        await container
            .read(communityListProvider.notifier)
            .removeCommunity(community.id);
        expect(files.failures, greaterThan(0));
        expect(await communityStorage.loadActiveId(), isNull);
        expect(await communityStorage.loadAll(), isEmpty);
        expect(journaledCommunityIds, [community.id]);
        expect(revocationTriggers, 1);
      },
    );

    test('remote tombstone attempt cannot block local removal', () async {
      final remoteAttempt = Completer<void>();
      revocationTrigger = () {
        revocationTriggers += 1;
        return remoteAttempt.future;
      };
      final community = Community.create(
        name: 'Test',
        relayUrl: 'https://test.example.com',
      );
      await communityStorage.save(community);
      container = createContainer();
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      await notifier.removeCommunity(community.id);

      expect(await communityStorage.loadAll(), isEmpty);
      expect(journaledCommunityIds, [community.id]);
      expect(revocationTriggers, 1);
      remoteAttempt.complete();
    });

    test('journal persistence failure keeps community credentials', () async {
      final community = Community.create(
        name: 'Test',
        relayUrl: 'https://test.example.com',
      );
      await communityStorage.save(community);
      container = ProviderContainer(
        overrides: [
          communityStorageProvider.overrideWithValue(communityStorage),
          communitySnapshotWriterProvider.overrideWithValue((_) async {}),
          communityPushLeaseRevocationEnqueuerProvider.overrideWithValue((
            _,
          ) async {
            throw StateError('secure storage unavailable');
          }),
          communityPushLeaseRevocationTriggerProvider.overrideWithValue(
            () async {},
          ),
        ],
      );
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);

      await expectLater(
        notifier.removeCommunity(community.id),
        throwsStateError,
      );

      expect(
        (await communityStorage.loadAll()).map((item) => item.id),
        contains(community.id),
      );
    });

    test(
      'waits for transition teardown before removing active community',
      () async {
        final ws1 = Community.create(
          name: 'One',
          relayUrl: 'https://one.example.com',
        );
        final ws2 = Community.create(
          name: 'Two',
          relayUrl: 'https://two.example.com',
        );
        await communityStorage.save(ws1);
        await communityStorage.save(ws2);
        container = createContainer();
        await container.read(communityListProvider.future);
        final notifier = container.read(communityListProvider.notifier);
        await notifier.switchCommunity(ws1.id);
        final teardown = Completer<void>();
        container
            .read(communityTransitionProvider)
            .register(() => teardown.future);

        final removing = notifier.removeCommunity(ws1.id);
        await Future<void>.delayed(Duration.zero);

        expect(await communityStorage.loadActiveId(), ws1.id);
        expect(
          (await communityStorage.loadAll()).map((community) => community.id),
          contains(ws1.id),
        );
        teardown.complete();
        await removing;
        expect(await communityStorage.loadActiveId(), ws2.id);
        expect(
          (await communityStorage.loadAll()).map((community) => community.id),
          isNot(contains(ws1.id)),
        );
      },
    );

    test('waits for transition teardown before updating active ID', () async {
      final ws1 = Community.create(
        name: 'One',
        relayUrl: 'https://one.example.com',
      );
      final ws2 = Community.create(
        name: 'Two',
        relayUrl: 'https://two.example.com',
      );
      await communityStorage.save(ws1);
      await communityStorage.save(ws2);
      container = createContainer();
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);
      await notifier.switchCommunity(ws1.id);
      final teardown = Completer<void>();
      container
          .read(communityTransitionProvider)
          .register(() => teardown.future);

      final switching = notifier.switchCommunity(ws2.id);
      await Future<void>.delayed(Duration.zero);

      expect(await communityStorage.loadActiveId(), ws1.id);
      teardown.complete();
      await switching;
      expect(await communityStorage.loadActiveId(), ws2.id);
    });

    test('overlapping transitions share one callback run', () async {
      container = createContainer();
      final coordinator = container.read(communityTransitionProvider);
      final teardown = Completer<void>();
      var calls = 0;
      coordinator.register(() {
        calls++;
        return teardown.future;
      });

      var firstCompleted = false;
      var secondCompleted = false;
      final first = coordinator.run().then((_) => firstCompleted = true);
      final second = coordinator.run().then((_) => secondCompleted = true);
      await Future<void>.delayed(Duration.zero);

      expect(calls, 1);
      expect(firstCompleted, isFalse);
      expect(secondCompleted, isFalse);
      teardown.complete();
      await Future.wait([first, second]);
      expect(firstCompleted, isTrue);
      expect(secondCompleted, isTrue);
    });

    test('a later transition starts a new callback run', () async {
      container = createContainer();
      final coordinator = container.read(communityTransitionProvider);
      var calls = 0;
      coordinator.register(() async => calls++);

      await coordinator.run();
      await coordinator.run();

      expect(calls, 2);
    });

    test(
      'transition callback failure does not block the active ID update',
      () async {
        final ws1 = Community.create(
          name: 'One',
          relayUrl: 'https://one.example.com',
        );
        final ws2 = Community.create(
          name: 'Two',
          relayUrl: 'https://two.example.com',
        );
        await communityStorage.save(ws1);
        await communityStorage.save(ws2);
        container = createContainer();
        await container.read(communityListProvider.future);
        final notifier = container.read(communityListProvider.notifier);
        await notifier.switchCommunity(ws1.id);
        container.read(communityTransitionProvider).register(() async {
          throw StateError('native cleanup failed');
        });

        await notifier.switchCommunity(ws2.id);

        expect(await communityStorage.loadActiveId(), ws2.id);
      },
    );

    test('switchCommunity updates active ID', () async {
      final ws1 = Community.create(
        name: 'One',
        relayUrl: 'https://one.example.com',
      );
      final ws2 = Community.create(
        name: 'Two',
        relayUrl: 'https://two.example.com',
      );

      await communityStorage.save(ws1);
      await communityStorage.save(ws2);
      container = createContainer();
      await container.read(communityListProvider.future);
      final notifier = container.read(communityListProvider.notifier);
      await notifier.switchCommunity(ws2.id);

      final activeId = await communityStorage.loadActiveId();
      expect(activeId, ws2.id);
    });
  }
}

class _SnapshotStore extends InMemorySharedPreferencesStore {
  _SnapshotStore() : super.empty();
  String? failure;
  int removeAttempts = 0;
  Completer<void>? removeGate;
  @override
  Future<bool> remove(String key) async {
    removeAttempts++;
    if (failure == 'false') return false;
    if (failure == 'throw') throw StateError('disk failure');
    final removed = super.remove(key);
    await removeGate?.future;
    return removed;
  }
}

const _savedPage = (channelId: 'saved-channel', rootId: '');

NostrEvent _savedMessage(String secret) => NostrEvent.fromJson(
  signNostrEvent(
    kind: EventKind.streamMessage,
    content: 'saved message',
    secretKey: secret,
    createdAt: 1700000000,
    tags: [
      ['h', _savedPage.channelId],
    ],
  ).toMap(),
);

Future<void> _saveMessage(
  SavedMessageStore store,
  SavedMessageScope scope,
  String secret,
) => store.save(store.capture(scope, _savedPage), [
  _savedMessage(secret),
], relayAuthor: null);

/// A fresh ticket reads the database itself, not a retired epoch.
Future<List<NostrEvent>?> _readSaved(
  SavedMessageStore store,
  SavedMessageScope scope,
) => store.read(store.capture(scope, _savedPage));

class _MemberRecorder extends NoopDiagnosticReporter {
  @override
  String? member = 'unset';

  @override
  void setMember(String? pubkey) => member = pubkey;
}

class _FailingLoadStorage extends CommunityStorage {
  _FailingLoadStorage(FlutterSecureStorage secure) : super(secure: secure);

  bool failNextLoad = false;

  @override
  Future<List<Community>> loadAll() {
    if (failNextLoad) {
      failNextLoad = false;
      throw StateError('keychain read failed');
    }
    return super.loadAll();
  }
}

class _FailingSweep extends UnreadFiles {
  _FailingSweep() : super(MemoryFileSystem().directory('/unread'));
  bool fail = false;
  int failures = 0;
  @override
  Future<void> removeOrphans(Set<String> keys) async {
    if (fail) {
      failures++;
      throw const FileSystemException('failed scan');
    }
    await super.removeOrphans(keys);
  }
}
