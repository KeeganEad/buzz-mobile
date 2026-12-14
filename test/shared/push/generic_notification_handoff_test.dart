import 'dart:async';
import 'dart:io';

import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/push/foreground_shown_recorder.dart';
import 'package:buzz/shared/push/generic_notification_handoff.dart';
import 'package:buzz/shared/push/shown_message_store.dart';
import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:buzz/shared/relay/relay_provider.dart';
import 'package:buzz/shared/relay/relay_session.dart';
import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart' show Override;
import 'package:http/http.dart'
    show BaseClient, BaseRequest, Client, StreamedResponse;

import '../../helpers/fake_relay.dart';
import '../../helpers/push_wake_fixture.dart';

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
  /// with [answer]'s result, and the question Android is asked first, whether
  /// a generic notification is waiting on the community, with [pending]'s.
  /// The lifecycle states arrive one step at a time, as the engine sends them.
  ({
    FakeRelay relay,
    List<List<Object?>> calls,
    SessionStatus Function() status,
    void Function(Community) switchTo,
    void Function() leaveApp,
    void Function() returnToApp,
    void Function() glanceAway,
    void Function() reconnect,
    void Function() dispose,
  })
  launch(
    FakeAsync async,
    Community Function(FakeRelay) active, {
    required Object? Function() answer,
    FutureOr<Object?> Function()? pending,
    List<Override> overrides = const [],
  }) {
    final relay = FakeRelay(now: () => clock.now());
    final calls = <List<Object?>>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add([call.method, call.arguments]);
      if (call.method == 'genericNotificationPending') {
        return await (pending ?? () => true)();
      }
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
        ...overrides,
      ],
    );
    // The rest of the app keeps the session alive whatever this provider does.
    container.listen(relaySessionProvider, (_, _) {});
    final subscription = container.listen(
      genericNotificationHandoffProvider,
      (_, _) {},
    );
    _settle(async);
    SessionStatus status() => container.read(relaySessionProvider).status;
    void moveThrough(List<AppLifecycleState> states) {
      states.forEach(binding.handleAppLifecycleStateChanged);
      _settle(async);
    }

    return (
      relay: relay,
      calls: calls,
      status: status,
      switchTo: (next) {
        community = next;
        container.invalidate(activeCommunityProvider);
        _settle(async);
      },
      leaveApp: () => moveThrough(const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]),
      returnToApp: () => moveThrough(const [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]),
      glanceAway: () => moveThrough(const [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]),
      reconnect: () {
        relay.drop();
        // The session waits longer each time a connection drops soon after
        // it opened, up to half a minute.
        for (var waits = 0; waits < 16; waits++) {
          async.elapse(_pastReconnect);
          if (status() == SessionStatus.connected) break;
        }
        expect(status(), SessionStatus.connected);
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

  List<Object?> asked(Community community) => [
    'genericNotificationPending',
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
      final (:leaveApp, :returnToApp, :glanceAway, :reconnect) = (
        leaveApp: app.leaveApp,
        returnToApp: app.returnToApp,
        glanceAway: app.glanceAway,
        reconnect: app.reconnect,
      );

      // Launch: one report once the relay accepts the connection. iOS is not
      // asked first whether a notification is waiting.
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

  test('on Android, reads the relay and tells Android only while a generic '
      'notification waits on the community, and tells it only once the '
      'relay was read', () {
    fakeAsync((async) {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      // The relay's HTTP side, which a wake and the app's catch-up read. The
      // times are real ones: the catch-up looks back from the real clock.
      final wakes = PushWakeFixture(Directory('unused'));
      final http = wakes.addCommunity();
      final dm = http.dmChannel();
      final friend = http.person('Friend');
      NostrEvent arrive(String text) => http.message(
        dm,
        friend,
        text,
        at: DateTime.now().subtract(const Duration(minutes: 1)),
      );
      final missed = arrive('with the relay out of reach');
      final community = http.community;
      final shown = _MemoryShownStore();
      // What Android answers when asked whether "New activity", or the record
      // one left behind, is waiting on the community: null when it finds the
      // app is not on screen.
      FutureOr<Object?> Function() pending = () => false;
      // The client of each catch-up, newest last.
      final clients = <_RelayClient>[];
      // What the wake's record held each time Android was told, and what
      // Android answers: true once it took the report, false when it finds
      // the app is not on screen.
      final shownWhenTold = <Set<String>>[];
      var taken = true;
      final app = launch(
        async,
        (_) => community,
        answer: () {
          shownWhenTold.add(shown.ids.toSet());
          return taken;
        },
        pending: () => pending(),
        overrides: [
          shownMessageStoreOpenerProvider.overrideWithValue(() async => shown),
          hostedHttpClientFactoryProvider.overrideWithValue(({
            HttpTraffic traffic = HttpTraffic.api,
          }) {
            clients.add(_RelayClient(wakes.client));
            return clients.last;
          }),
        ],
      );
      final expected = <List<Object?>>[];

      // Launch with no generic notification waiting: Android is asked, and
      // that is all. The relay is not read, nothing is recorded as shown and
      // Android is told nothing. The same on a new connection and on a
      // return to the app.
      expect(app.calls, expected..add(asked(community)));
      app.reconnect();
      expect(app.calls, expected..add(asked(community)));
      app.leaveApp();
      app.returnToApp();
      expect(app.calls, expected..add(asked(community)));
      expect(http.queries, isEmpty);
      expect(shown.ids, isEmpty);

      // A wake could not read the relay for the missed message, and left
      // "New activity" in its place. On the next connection the message is
      // recorded as shown, so no later wake notifies for it, and only then
      // is Android told.
      pending = () => true;
      app.reconnect();
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );
      expect(shownWhenTold.last, {missed.id});
      // Names and avatars are for notifications, and it posts none.
      expect(http.queries, hasLength(1));

      // The socket reconnects while the relay's HTTP side is out of reach:
      // the messages can't be read, so Android is not told and its
      // notification stays. Nothing tries again until the next connection.
      http.unreachable = true;
      app.reconnect();
      app.glanceAway();
      expect(app.calls, expected..add(asked(community)));
      http.unreachable = false;
      final second = arrive('while the app could not read the relay');
      app.reconnect();
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );
      expect(shownWhenTold.last, {missed.id, second.id});

      // The app is left while the relay is still answering. The app is no
      // longer showing the community, so its request is ended, the answer
      // that arrives all the same is not recorded, and Android is not told.
      // A wake still has that message to notify for. Nothing is read in the
      // background.
      final third = arrive('as the app was left');
      var queried = http.queries.length;
      final answering = http.hold = Completer<void>();
      app.reconnect();
      expect(http.queries, hasLength(++queried));
      expect(clients.last.closed, isFalse);
      app.leaveApp();
      expect(clients.last.closed, isTrue);
      answering.complete();
      http.hold = null;
      _settle(async);
      expect(shown.ids, isNot(contains(third.id)));
      expect(app.calls, expected..add(asked(community)));
      async.elapse(_pastBackgroundGrace);
      expect(http.queries, hasLength(queried));

      // Coming back reads again and tells Android.
      app.returnToApp();
      expect(app.status(), SessionStatus.connected);
      expect(http.queries, hasLength(++queried));
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );
      expect(shownWhenTold.last, contains(third.id));

      // The app is left before Android has said whether anything is
      // waiting: the relay is not read and Android is not told.
      final deciding = Completer<Object?>();
      pending = () => deciding.future;
      app.reconnect();
      app.leaveApp();
      deciding.complete(true);
      pending = () => true;
      _settle(async);
      expect(app.calls, expected..add(asked(community)));
      expect(http.queries, hasLength(queried));
      app.returnToApp();
      expect(http.queries, hasLength(++queried));
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );

      // Android finds the app is not on screen, and says so when it is
      // asked: the relay is not read, nothing is recorded as shown and
      // Android is told nothing. The question is repeated each time the app
      // is resumed, and the rest follows once Android answers it.
      final fourth = arrive('before Android found the app on screen');
      pending = () => null;
      app.reconnect();
      expect(app.calls, expected..add(asked(community)));
      app.glanceAway();
      expect(app.calls, expected..add(asked(community)));
      expect(http.queries, hasLength(queried));
      expect(shown.ids, isNot(contains(fourth.id)));
      pending = () => true;
      app.glanceAway();
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );
      expect(shownWhenTold.last, contains(fourth.id));
      app.glanceAway();
      expect(app.calls, expected);

      // Android finds that only once the relay was read, and turns the
      // report down: the question, the catch-up and the report are repeated
      // each time the app is resumed until Android takes it, and not again
      // after that.
      taken = false;
      app.reconnect();
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );
      app.glanceAway();
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );
      taken = true;
      app.glanceAway();
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );
      app.glanceAway();
      expect(app.calls, expected);

      // A question Android fails to answer reads nothing and is not
      // repeated; the next connection asks again.
      queried = http.queries.length;
      pending = () => throw PlatformException(code: 'unavailable');
      app.reconnect();
      app.glanceAway();
      expect(app.calls, expected..add(asked(community)));
      expect(http.queries, hasLength(queried));
      pending = () => true;
      app.reconnect();
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(seen(community)),
      );

      // The community is switched while the relay is still answering. The
      // request to the relay that was left is ended and its answer is not
      // recorded. The new community gets its own question, catch-up and
      // report.
      final fifth = arrive('as the community was switched');
      queried = http.queries.length;
      final switching = http.hold = Completer<void>();
      app.reconnect();
      expect(http.queries, hasLength(++queried));
      final reading = clients.last;
      final elsewhere = wakes.addCommunity();
      app.switchTo(elsewhere.community);
      expect(reading.closed, isTrue);
      switching.complete();
      http.hold = null;
      _settle(async);
      expect(shown.ids, isNot(contains(fifth.id)));
      expect(http.queries, hasLength(queried));
      expect(elsewhere.queries, hasLength(1));
      expect(
        app.calls,
        expected
          ..add(asked(community))
          ..add(asked(elsewhere.community))
          ..add(seen(elsewhere.community)),
      );

      app.dispose();
    });
  });

  test('reports nothing where no generic notification is handed over', () {
    final cases = <String, void Function()>{
      'on a platform with no generic notification': () =>
          debugDefaultTargetPlatformOverride = TargetPlatform.macOS,
      for (final platform in [TargetPlatform.iOS, TargetPlatform.android])
        'on ${platform.name} in a build without a push gateway': () {
          debugDefaultTargetPlatformOverride = platform;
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

/// A catch-up's client for the relay, which says whether it was closed.
class _RelayClient extends BaseClient {
  _RelayClient(this._relay);

  final Client _relay;
  bool closed = false;

  @override
  Future<StreamedResponse> send(BaseRequest request) => _relay.send(request);

  @override
  void close() => closed = true;
}

/// The record wakes and the app share, kept in memory: real files would not
/// answer under fake time.
class _MemoryShownStore implements ShownMessageStore {
  final ids = <String>{};

  @override
  Future<ShownRecordNewest?> newestShown(String community) async => null;

  @override
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  }) async {}

  @override
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt,
  ) async => ids.add(eventId);

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt,
  ) async => ids.add(eventId);
}
