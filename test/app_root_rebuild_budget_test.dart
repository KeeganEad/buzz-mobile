import 'package:buzz/app.dart';
import 'package:buzz/features/age_gate/age_signal_provider.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

// An App rebuild rebuilds every route, including an open chat. A resume
// changes the lifecycle and then the session status, so the app root must
// only hold those providers, not rebuild on them.
void main() {
  testWidgets('resume and reconnect do not rebuild the app root', (
    tester,
  ) async {
    final keys = nostr.Keys.generate();
    final session = _Session();
    final lifecycle = _Lifecycle();
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        authProvider.overrideWith(_SignedIn.new),
        ageSignalProvider.overrideWith(_Allowed.new),
        relayConfigProvider.overrideWith(() => _Config(keys.nsec)),
        myPubkeyProvider.overrideWithValue(keys.public),
        appLifecycleProvider.overrideWith(() => lifecycle),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(_NoChannels.new),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const App()),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump();
    }

    var appBuilds = 0;
    final previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is App) appBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previous);

    lifecycle.set(AppLifecycleState.inactive);
    await tester.pump();
    lifecycle.set(AppLifecycleState.resumed);
    await tester.pump();
    session.set(SessionStatus.reconnecting);
    await tester.pump();
    session.set(SessionStatus.connected);
    await tester.pump();

    // Both providers stay held, so the socket and observer stay alive.
    expect(container.exists(relaySessionProvider), isTrue);
    expect(container.exists(appLifecycleProvider), isTrue);
    expect(appBuilds, 0);

    debugOnRebuildDirtyWidget = previous;
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
  });
}

class _Session extends RelaySessionNotifier {
  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  void set(SessionStatus status) => state = SessionState(status: status);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async => const [];

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async => const [];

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
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async => event;
}

class _Lifecycle extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;

  void set(AppLifecycleState next) => state = next;
}

class _SignedIn extends AuthNotifier {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated);
}

class _Allowed extends AgeSignalNotifier {
  @override
  AgeSignalState build() => AgeSignalState.allowed;
  @override
  Future<void> request() async {}
}

class _Config extends RelayConfigNotifier {
  _Config(this.nsec);

  final String nsec;

  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example', nsec: nsec);
}

class _NoChannels extends ChannelsNotifier {
  @override
  bool get hasLoaded => true;

  @override
  Future<List<Channel>> build() async => const [];
}
