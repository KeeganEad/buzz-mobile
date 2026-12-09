import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/push/generic_notification_handoff.dart';
import 'package:buzz/shared/relay/relay_provider.dart';
import 'package:buzz/shared/relay/relay_session.dart';
import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../helpers/fake_relay.dart';

const _channel = MethodChannel('buzz/push');

/// Longer than the session keeps its connection in the background.
const _pastBackgroundGrace = Duration(seconds: 6);

/// Longer than the session waits before its first reconnect.
const _pastReconnect = Duration(seconds: 2);

/// Runs what is ready to run: microtasks, and the zero-length timers the
/// providers rebuild on.
void _settle(FakeAsync async) => async.elapse(Duration.zero);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  setUp(
    () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
  );
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    debugDefaultTargetPlatformOverride = null;
    Env.debugPushGatewayUrlOverride = 'https://push.example';
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  /// The app with [active] as its community, connected to a fake relay, and
  /// every call it makes on the push channel. The channel answers a report
  /// with [answer]'s result.
  ({
    FakeRelay relay,
    List<List<Object?>> calls,
    SessionStatus Function() status,
    void Function(Community) switchTo,
    void Function() dispose,
  })
  launch(
    FakeAsync async,
    Community Function(FakeRelay) active, {
    required Object? Function() answer,
  }) {
    final relay = FakeRelay(now: () => clock.now());
    final calls = <List<Object?>>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add([call.method, call.arguments]);
      return answer();
    });
    var community = active(relay);
    // The relay config and the session's connection follow the active
    // community, as in the app.
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => relay.session),
        authProvider.overrideWith(_SignedIn.new),
        activeCommunityProvider.overrideWith((ref) async => community),
      ],
    );
    // The rest of the app keeps the session alive whatever this provider does.
    container.listen(relaySessionProvider, (_, _) {});
    final subscription = container.listen(
      genericNotificationHandoffProvider,
      (_, _) {},
    );
    _settle(async);
    return (
      relay: relay,
      calls: calls,
      status: () => container.read(relaySessionProvider).status,
      switchTo: (next) {
        community = next;
        container.invalidate(activeCommunityProvider);
        _settle(async);
      },
      dispose: () {
        subscription.close();
        container.dispose();
      },
    );
  }

  Community communityOn(FakeRelay relay, String name) => Community.create(
    name: name,
    relayUrl: 'https://$name.example.org',
    nsec: relay.keys.nsec,
  );

  List<Object?> seen(Community community) => [
    'communitySeenInForeground',
    {'communityId': community.id},
  ];

  test('tells iOS each time the app is on screen and connected to a '
      'community, and never from the background', () {
    fakeAsync((async) {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      late final Community first;
      // What iOS answers: true once it took the report, false when it finds
      // the app is not on screen, or an error.
      Object? Function() answer = () => true;
      final app = launch(
        async,
        (relay) => first = communityOn(relay, 'first'),
        answer: () => answer(),
      );
      final session = app.relay.session;
      final expected = <List<Object?>>[];
      // The states arrive one step at a time, as the engine sends them.
      void moveThrough(List<AppLifecycleState> states) {
        states.forEach(binding.handleAppLifecycleStateChanged);
        _settle(async);
      }

      void leaveApp() => moveThrough(const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]);
      void returnToApp() => moveThrough(const [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      void glanceAway() => moveThrough(const [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);

      void reconnect() {
        app.relay.drop();
        async.elapse(_pastReconnect);
        expect(app.status(), SessionStatus.connected);
      }

      // Launch: one report once the relay accepts the connection.
      expect(app.calls, expected..add(seen(first)));

      // Pulling down Control Center and back is not a return to the app.
      glanceAway();
      expect(app.calls, expected);

      // Each new connection reports once.
      reconnect();
      expect(app.calls, expected..add(seen(first)));

      // In the background nothing is reported, although the connection is
      // still open at first...
      leaveApp();
      expect(app.status(), SessionStatus.connected);
      async.elapse(_pastBackgroundGrace);
      expect(app.status(), SessionStatus.disconnected);
      // ...and is opened again to send a notification reply.
      final release = session.holdForBackgroundWork(const Duration(minutes: 1));
      session.connectForBackgroundWork(timeout: const Duration(seconds: 5));
      async.elapse(const Duration(seconds: 1));
      expect(app.status(), SessionStatus.connected);
      expect(app.calls, expected);

      // Returning with that connection still open reports, without waiting
      // for a new one.
      returnToApp();
      expect(app.calls, expected..add(seen(first)));
      release();

      // Returning after the connection was closed reports once it is back.
      leaveApp();
      async.elapse(_pastBackgroundGrace);
      returnToApp();
      expect(app.status(), SessionStatus.connected);
      expect(app.calls, expected..add(seen(first)));

      // iOS finds the app is not on screen, as after a launch in the
      // background: the report is repeated each time the app is resumed
      // until iOS takes it, and not again after that.
      answer = () => false;
      reconnect();
      expect(app.calls, expected..add(seen(first)));
      glanceAway();
      expect(app.calls, expected..add(seen(first)));
      answer = () => true;
      glanceAway();
      expect(app.calls, expected..add(seen(first)));
      glanceAway();
      expect(app.calls, expected);

      // A report iOS fails is not repeated; the next connection reports.
      answer = () => throw PlatformException(code: 'unavailable');
      reconnect();
      expect(app.calls, expected..add(seen(first)));
      glanceAway();
      expect(app.calls, expected);
      answer = () => true;

      // Switching community reports the new one, and only once its own
      // relay accepts the connection.
      final second = communityOn(app.relay, 'second');
      final accepting = app.relay.holdAuth();
      app.switchTo(second);
      expect(app.calls, expected);
      accepting.complete();
      _settle(async);
      expect(app.calls, expected..add(seen(second)));

      app.dispose();
    });
  });

  test('reports nothing where no generic notification is handed over', () {
    final cases = <String, void Function()>{
      'on Android': () =>
          debugDefaultTargetPlatformOverride = TargetPlatform.android,
      'in a build without a push gateway': () {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        Env.debugPushGatewayUrlOverride = '';
      },
    };
    for (final MapEntry(key: name, value: configure) in cases.entries) {
      fakeAsync((async) {
        configure();
        final app = launch(
          async,
          (relay) => communityOn(relay, 'first'),
          answer: () => true,
        );

        expect(app.status(), SessionStatus.connected);
        expect(app.calls, isEmpty, reason: name);

        app.dispose();
      });
      debugDefaultTargetPlatformOverride = null;
      Env.debugPushGatewayUrlOverride = 'https://push.example';
    }
  });
}

class _SignedIn extends AuthNotifier {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated);
}
