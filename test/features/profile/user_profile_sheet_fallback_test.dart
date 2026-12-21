import 'dart:async';
import 'package:buzz/features/profile/status_mention.dart';
import 'package:buzz/features/profile/user_profile_sheet.dart';
import 'package:buzz/features/profile/user_status.dart';
import 'package:buzz/features/profile/user_status_cache_provider.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class _RecordingCache extends UserCacheNotifier {
  final linked = <String>[];
  @override
  void requestLinked(Iterable<String> pubkeys) {
    linked.addAll(pubkeys);
    super.requestLinked(pubkeys);
  }
}

class _ProfileSession extends RelaySessionNotifier {
  final requests = <String>[];
  String? failSecondLookup;
  String? failPageContaining;
  void connectForTest() =>
      state = const SessionState(status: SessionStatus.connected);
  int statusLookups = 0;
  final status = Completer<List<NostrEvent>>();
  @override
  SessionState build() =>
      const SessionState(status: SessionStatus.disconnected);
  @override
  Future<void Function()> subscribe(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
  }) async => () {};

  @override
  Future<void Function()> subscribeWithStatus(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
    required void Function(RelaySubscriptionStatus status) onStatusChanged,
    bool resumeSince = true,
  }) async => () {};

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (filter.kinds.contains(0)) {
      requests.addAll(filter.authors!);
      if (filter.authors!.contains(failPageContaining)) {
        failPageContaining = null;
        throw TimeoutException('profile page');
      }
      final target = failSecondLookup;
      if (target != null &&
          filter.authors!.contains(target) &&
          requests.where((key) => key == target).length == 2) {
        throw StateError('offline');
      }
    }
    if (filter.kinds.contains(EventKind.userStatus)) {
      statusLookups++;
      return status.future;
    }
    return [];
  }
}

void main() {
  final scout = 'a' * 64;
  testWidgets(
    'failed profile batch retries on reconnect without another mount',
    (tester) async {
      final session = _ProfileSession()..failSecondLookup = scout;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [relaySessionProvider.overrideWith(() => session)],
          child: MaterialApp(
            home: Scaffold(body: UserProfileSheet(pubkey: scout)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 100));
      expect(session.requests, [scout, scout]);
      session.connectForTest();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 100));
      expect(session.requests, [scout, scout, scout]);
      session.status.complete([]);
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'a timed-out second page of status mentions retries on reconnect',
    (tester) async {
      final session = _ProfileSession()..status.complete([]);
      final cache = _RecordingCache();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            relaySessionProvider.overrideWith(() => session),
            userCacheProvider.overrideWith(() => cache),
          ],
          child: MaterialApp(
            home: Scaffold(body: UserProfileSheet(pubkey: scout)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 100));
      final keys = [
        for (var i = 1; i <= 2000; i++) i.toRadixString(16).padLeft(64, '0'),
      ];
      session.requests.clear();
      cache.linked.clear();
      session.failPageContaining = keys.last;
      ProviderScope.containerOf(
            tester.element(find.byType(UserProfileSheet)),
            listen: false,
          )
          .read(userStatusCacheProvider.notifier)
          .updateStatus(
            scout,
            UserStatus(
              text: 'Working together',
              emoji: '',
              updatedAt: 1,
              renderTags: [
                for (final key in keys) ['p', key],
              ],
            ),
          );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(cache.linked, keys);
      expect(session.requests.length, 2000);
      session.requests.clear();
      session.connectForTest();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 100));
      expect(session.requests.length, 1000);
      expect(session.requests, keys.skip(1000));
    },
  );

  testWidgets('opening a warm profile restores evicted verification', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          relaySessionProvider.overrideWith(
            () => _ProfileSession()..status.complete([]),
          ),
        ],
        child: const MaterialApp(home: Scaffold(body: SizedBox())),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(Scaffold)),
      listen: false,
    );
    container
        .read(userCacheProvider.notifier)
        .put(UserProfile(pubkey: scout, displayName: 'Scout'));
    final directory = container.read(verifiedProfilesProvider.notifier);
    directory.track([
      scout,
      for (var i = 0; i < 1100; i++) i.toRadixString(16).padLeft(64, '0'),
    ]);
    expect(directory.needsTracking(scout), isTrue);
    unawaited(
      showUserProfileSheet(tester.element(find.byType(Scaffold)), scout),
    );
    await tester.pumpAndSettle();
    expect(directory.needsTracking(scout), isFalse);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      platform == TargetPlatform.iOS
          ? 'fallback shares lookups and a failed refresh retries on reconnect'
          : 'compact profile clears Android navigation and refreshes returning mentions',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 640);
        tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
          bottom: 48,
        );
        addTearDown(tester.view.reset);
        const channel = MethodChannel('buzz/profile_sheet');
        final messenger = tester.binding.defaultBinaryMessenger;
        final session = _ProfileSession();
        final mentioned = 'b' * 64;
        final later = 'c' * 64;
        var attempted = false;
        var handleReads = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'present') {
            attempted = true;
            expect(session.requests, [scout]);
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(session.statusLookups, 1);
          }
          return call.method == 'prepare';
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              relaySessionProvider.overrideWith(() => session),
              statusMentionProvider('someone').overrideWith((ref) {
                handleReads++;
                return null;
              }),
            ],
            child: MaterialApp(
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showUserProfileSheet(
                    context,
                    scout,
                    contextualActions: (_) => const SizedBox(height: 320),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        final statuses = ProviderScope.containerOf(
          tester.element(find.text('Open')),
          listen: false,
        ).read(userStatusCacheProvider.notifier);
        void mention(String key, [String? second]) => statuses.updateStatus(
          scout,
          UserStatus(
            text: 'Working with a teammate',
            emoji: '',
            updatedAt: 1,
            renderTags: [
              ['p', key],
              if (second != null) ['p', second],
            ],
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump();
        mention(mentioned);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 60));
        expect(session.requests.where((key) => key == mentioned), hasLength(1));
        mention(later);
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 60));
        expect(session.requests.where((key) => key == later), hasLength(1));
        expect(session.statusLookups, 1);
        session.status.complete([]);
        await tester.pumpAndSettle();
        expect(find.byType(UserProfileSheet), findsOneWidget);
        expect(attempted, platform == TargetPlatform.iOS);
        expect(session.requests.where((key) => key == scout), hasLength(2));
        if (platform == TargetPlatform.iOS) {
          Navigator.of(tester.element(find.byType(UserProfileSheet))).pop();
          await tester.pumpAndSettle();
          session.requests.clear();
          session.failSecondLookup = scout;
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 150));
          await tester.pumpAndSettle();
          expect(session.requests.where((key) => key == scout), hasLength(2));
          expect(session.requests.where((key) => key == later), hasLength(1));
          // A large malformed status must not evict the pending retry for
          // the profile owner. Valid mentions still refresh in the same edit.
          final start = session.requests.length;
          statuses.updateStatus(
            scout,
            UserStatus(
              text: 'Working with teammates',
              emoji: '',
              updatedAt: 2,
              renderTags: [
                for (var i = 0; i < 2000; i++)
                  [i.isEven ? 'p' : 'mention', 'invalid-$i'],
                ['p', 'z' * 64],
                ['mention', mentioned.toUpperCase()],
                ['p', later],
              ],
            ),
          );
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 100));
          final refreshed = session.requests.skip(start).toList();
          session.connectForTest();
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 100));
          expect(session.requests.where((key) => key == scout), hasLength(3));
          expect(refreshed, unorderedEquals([mentioned, later]));
        }
        if (platform == TargetPlatform.android) {
          mention(mentioned);
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            session.requests.where((key) => key == mentioned),
            hasLength(2),
          );
          statuses.updateStatus(scout, null);
          await tester.pumpAndSettle();
          mention(mentioned);
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            session.requests.where((key) => key == mentioned),
            hasLength(3),
          );
          // A previous miss should not hide a new profile when editing
          // the list, even for someone who stays in the status.
          for (final (first, second, expected) in [
            (mentioned, later, [mentioned, later]),
            (later, mentioned, [later, mentioned]),
            (later, mentioned, <String>[]),
            (mentioned, null, [mentioned]),
          ]) {
            final start = session.requests.length;
            mention(first, second);
            await tester.pumpAndSettle();
            await tester.pump(const Duration(milliseconds: 100));
            expect(session.requests.skip(start), unorderedEquals(expected));
          }
          void setTags(List<List<String>> tags) => statuses.updateStatus(
            scout,
            UserStatus(
              text: 'With @someone',
              emoji: '',
              updatedAt: 3,
              renderTags: tags,
            ),
          );
          setTags([
            ['p', 'invalid'],
          ]);
          await tester.pumpAndSettle();
          expect(handleReads, 0);
          setTags([]);
          await tester.pumpAndSettle();
          expect(handleReads, 1);
          mention(scout);
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 100));
          expect(session.requests.where((key) => key == scout), hasLength(2));
          final sheet = find.byType(DraggableScrollableSheet);
          final surface = find
              .ancestor(of: sheet, matching: find.byType(ColoredBox))
              .first;
          final panel = find
              .descendant(of: sheet, matching: find.byType(Material))
              .first;
          expect(tester.getBottomRight(surface).dy, 640);
          expect(
            tester.widget<ColoredBox>(surface).color,
            tester.widget<Material>(panel).color,
          );
          expect(tester.getBottomRight(sheet).dy, lessThanOrEqualTo(592));
        }
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }
}
