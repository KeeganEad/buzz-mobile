import 'dart:async';

import 'package:buzz/features/age_gate/age_signal_provider.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/unread_badge/unread_badge_provider.dart';
import 'package:buzz/features/profile/profile_provider.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/shared/background_refresh/background_refresh.dart';
import 'package:buzz/shared/background_refresh/background_refresh_provider.dart';
import 'package:buzz/shared/channels/channel_list_snapshot.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';

const _channel = '11111111-1111-4111-8111-111111111111';
const _added = '22222222-2222-4222-8222-222222222222';

/// What iOS does when it launches a terminated Buzz in the background for a
/// pending refresh: the process starts with no scene, finds the channel list
/// an earlier process saved, and starts what the app starts with no frame.
/// The refresh arrives from native as the app starts.
class _Launch {
  _Launch(this.relay, this.prefs, {required this.saved});

  /// A launch whose relay has a channel, and which has a saved list when
  /// [saved].
  static Future<_Launch> of(
    SharedPreferences prefs, {
    bool saved = true,
  }) async {
    final relay = FakeRelay(
      lifecycleState: () => WidgetsBinding.instance.lifecycleState,
      // The test's fake time, so a grace period that elapses is noticed on
      // an open.
      now: () => clock.now(),
    );
    relay.seed([
      relay.sign(
        kind: 39002,
        tags: [
          ['d', _channel],
          ['p', relay.pubkey],
        ],
      ),
      relay.sign(
        kind: 39000,
        tags: [
          ['d', _channel],
          ['name', 'general'],
          ['t', 'stream'],
          ['public'],
        ],
      ),
    ]);
    if (saved) {
      final storage = ChannelListSnapshotStorage(prefs);
      await storage.write(
        storage.capture(relay.pubkey, 'https://relay.test'),
        ChannelListSnapshot(
          channels: [
            Channel(
              id: _channel,
              name: 'general',
              channelType: 'stream',
              visibility: 'open',
              description: '',
              createdBy: relay.pubkey,
              createdAt: DateTime.utc(2026),
              memberCount: 1,
              isMember: true,
            ).toJson(),
          ],
          hiddenDmIds: {},
        ),
      );
    }
    return _Launch(relay, prefs, saved: saved);
  }

  final FakeRelay relay;
  final SharedPreferences prefs;
  final bool saved;
  late final ProviderContainer container;
  late final BackgroundRefresh background;
  BackgroundRefreshOutcome? outcome;

  /// Starts the process in the background. [badge] is the icon badge, which
  /// reads the channel list. [auth] replaces sign-in.
  void start(
    FakeAsync async,
    TestWidgetsFlutterBinding binding, {
    bool badge = true,
    bool inactive = false,
    AuthNotifier Function()? auth,
  }) {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    if (!inactive) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    }
    container = ProviderContainer(
      // As the app's root scope retries.
      retry: relayProviderRetry,
      overrides: [
        ...relay.overridesWith(auth: auth),
        savedPrefsProvider.overrideWithValue(prefs),
        ageSignalProvider.overrideWith(_AgeSignal.new),
        activeCommunityProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    background = container.read(backgroundRefreshRunProvider);
    // Signed in, the app starts the session, presence and the badge.
    container.listen(relaySessionProvider, (_, _) {});
    container.listen(presenceProvider, (_, _) {});
    if (badge) container.listen(unreadBadgeProvider, (_, _) {});
  }

  /// Native hands over the task, [elapsed] into its time.
  void run(FakeAsync async, {Duration elapsed = Duration.zero}) {
    outcome = null;
    unawaited(
      background.run(elapsed: elapsed).then((value) => outcome = value),
    );
    async.elapse(const Duration(milliseconds: 50));
  }

  /// Someone adds the reader to a channel, and the relay says so live.
  void addChannel() {
    relay.seed([
      relay.sign(
        kind: 39002,
        tags: [
          ['d', _added],
          ['p', relay.pubkey],
        ],
      ),
      relay.sign(
        kind: 39000,
        tags: [
          ['d', _added],
          ['name', 'added'],
          ['t', 'stream'],
          ['public'],
        ],
      ),
    ]);
    relay.deliver(
      relay.sign(
        kind: EventKind.memberAddedNotification,
        tags: [
          ['p', relay.pubkey],
          ['h', _added],
        ],
      ),
    );
  }

  /// The user opens the app.
  void open(TestWidgetsFlutterBinding binding) {
    if (binding.lifecycleState == AppLifecycleState.detached) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    }
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  SessionStatus get status => container.read(relaySessionProvider).status;

  bool isMembershipRead(Map<String, dynamic> f) =>
      f.containsKey('#p') && f['kinds'].contains(39002) && f['until'] == null;

  int get membershipReads =>
      relay.queries.expand((filters) => filters).where(isMembershipRead).length;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  });
  tearDown(
    () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
  );

  for (final (badge, inactive) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    test(
      'a cold grant updates the saved list before the first open (badge $badge, inactive $inactive)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final launch = await _Launch.of(prefs);
        fakeAsync((async) {
          launch.start(async, binding, badge: badge, inactive: inactive);
          launch.addChannel();
          launch.run(async);
          expect(launch.outcome, BackgroundRefreshOutcome.completed);
          expect(launch.membershipReads, 1);
          expect(launch.status, SessionStatus.disconnected);
          final saved = ChannelListSnapshotStorage(
            prefs,
          ).read(launch.relay.pubkey, 'https://relay.test');
          expect(
            saved!.channels.map((c) => c['name']),
            unorderedEquals(['general', 'added']),
          );
          launch.open(binding);
          async.elapse(const Duration(milliseconds: 300));
          expect(launch.status, SessionStatus.connected);
          expect(launch.membershipReads, 2);
        });
      },
    );
  }

  for (final inactive in [false, true]) {
    test(
      'a foreground read wins while the cold membership page is pending (inactive $inactive)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final launch = await _Launch.of(prefs);
        fakeAsync((async) {
          launch.start(async, binding, inactive: inactive);
          var held = false;
          final pending = launch.relay.holdQuery(
            match: (filter) {
              if (held || !launch.isMembershipRead(filter)) return false;
              return held = true;
            },
          );
          launch.run(async);
          expect(held, isTrue);
          launch.addChannel();
          final auth = launch.relay.holdAuth();
          launch.open(binding);
          async.elapse(const Duration(milliseconds: 300));
          expect(launch.outcome, BackgroundRefreshOutcome.opened);
          pending.complete();
          async.elapse(const Duration(milliseconds: 100));
          expect(launch.membershipReads, 1);
          auth.complete();
          async.elapse(const Duration(milliseconds: 300));
          expect(launch.membershipReads, 2);
          expect(
            launch.container
                .read(channelsProvider)
                .requireValue
                .map((c) => c.name),
            unorderedEquals(['general', 'added']),
          );
        });
      },
    );
  }
  test(
    'a grant leaves a notification connection’s pending list read in charge',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final launch = await _Launch.of(prefs);
      fakeAsync((async) {
        launch.start(async, binding);
        async.flushMicrotasks();
        // The reply reads memberships over HTTP and metadata over the live connection.
        final pending = launch.relay.holdReq();
        final session = launch.relay.session;
        final release = session.holdForBackgroundWork(
          const Duration(seconds: 20),
        );
        unawaited(
          session.connectForBackgroundWork(timeout: const Duration(seconds: 5)),
        );
        async.elapse(const Duration(milliseconds: 300));
        expect(launch.membershipReads, 1);
        launch.addChannel();
        launch.run(async);
        final during = launch.membershipReads;
        pending.complete();
        async.elapse(const Duration(seconds: 3));
        release();
        final channels = launch.container.read(channelsProvider).requireValue;
        final saved = ChannelListSnapshotStorage(
          prefs,
        ).read(launch.relay.pubkey, 'https://relay.test')!;
        expect(
          saved.channels.map((c) => c['name']),
          unorderedEquals(channels.map((c) => c.name)),
        );
        expect(channels.map((c) => c.name), contains('general'));
        expect(during, 1);
        expect(launch.outcome, BackgroundRefreshOutcome.incomplete);
      });
    },
  );

  test(
    'an invalid saved list is ineligible and the foreground can still load',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final launch = await _Launch.of(prefs, saved: false);
      await prefs.setString(
        ChannelListSnapshotStorage.key(
          launch.relay.pubkey,
          'https://relay.test',
        ),
        '{',
      );
      fakeAsync((async) {
        launch.start(async, binding, badge: false);
        launch.run(async);
        expect(launch.membershipReads, 0);
        expect(launch.outcome, BackgroundRefreshOutcome.incomplete);
        launch.open(binding);
        async.elapse(const Duration(milliseconds: 300));
        expect(
          launch.container.read(channelsProvider).requireValue.single.name,
          'general',
        );
      });
    },
  );

  test(
    'the first foreground load works after a grant without a saved list',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final launch = await _Launch.of(prefs, saved: false);
      fakeAsync((async) {
        launch.start(async, binding);
        launch.run(async);
        expect(launch.outcome, BackgroundRefreshOutcome.signedOut);
        launch.open(binding);
        async.elapse(const Duration(milliseconds: 300));
        expect(
          launch.container.read(channelsProvider).requireValue.single.name,
          'general',
        );
      });
    },
  );

  test('a background refresh on a cold launch gives up on sign-in state that '
      'will not load, well before its deadline', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final launch = await _Launch.of(prefs);
    fakeAsync((async) {
      // A locked keychain: reading the sign-in state never returns.
      launch.start(async, binding, auth: _LockedAuth.new);
      launch.run(async);
      expect(launch.outcome, isNull);
      async.elapse(const Duration(seconds: 6));
      expect(launch.outcome, BackgroundRefreshOutcome.signedOut);
      expect(launch.relay.sockets, isEmpty);
      expect(launch.relay.queries, isEmpty);
    });
  });
}

class _AgeSignal extends AgeSignalNotifier {
  @override
  AgeSignalState build() => AgeSignalState.allowed;

  @override
  Future<void> request() async {}
}

/// Sign-in state the keychain will not give while the device is locked.
class _LockedAuth extends _GatedAuth {
  _LockedAuth() : super(Completer<void>().future);
}

/// Sign-in that settles when [_gate] completes.
class _GatedAuth extends AuthNotifier {
  _GatedAuth(this._gate);

  final Future<void> _gate;

  @override
  Future<AuthState> build() async {
    await _gate;
    return const AuthState(status: AuthStatus.authenticated);
  }
}
