import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/relay/app_lifecycle_provider.dart';
import 'package:buzz/shared/relay/relay_session.dart';

void main() {
  // (state the platform reported before the provider was built, session in
  // the background) -> (lifecycle, foreground, resumes told to the session).
  final cases = <(AppLifecycleState?, bool, AppLifecycleState, bool, int)>[
    (null, false, AppLifecycleState.resumed, true, 0),
    (AppLifecycleState.resumed, false, AppLifecycleState.resumed, true, 0),
    // A session that started in the background, with the scene now in front:
    // this is its first foreground.
    (AppLifecycleState.resumed, true, AppLifecycleState.resumed, true, 1),
    (AppLifecycleState.inactive, true, AppLifecycleState.inactive, true, 0),
    (AppLifecycleState.hidden, false, AppLifecycleState.hidden, false, 0),
    (AppLifecycleState.paused, true, AppLifecycleState.paused, false, 0),
    (AppLifecycleState.detached, true, AppLifecycleState.detached, false, 0),
  ];
  for (final (seed, backgrounded, lifecycle, foreground, resumes) in cases) {
    testWidgets('starts from $seed with the session '
        '${backgrounded ? 'in the background' : 'in front'}', (tester) async {
      if (seed != null) tester.binding.handleAppLifecycleStateChanged(seed);
      final session = _RecordingSession(backgrounded: backgrounded);
      final container = ProviderContainer(
        overrides: [relaySessionProvider.overrideWith(() => session)],
      );
      addTearDown(container.dispose);
      container.read(relaySessionProvider);

      expect(container.read(appLifecycleProvider), lifecycle);
      expect(container.read(appForegroundProvider), foreground);
      await tester.pump();
      expect(session.resumes, resumes);
    });
  }

  testWidgets('the first foreground after a launch in the background is one '
      'resume, published before the session hears it', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    final session = _RecordingSession(backgrounded: true);
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    container.read(appForegroundProvider);
    // Listeners such as read state's retry act on each published `resumed`.
    final published = <AppLifecycleState>[];
    container.listen(appLifecycleProvider, (_, next) => published.add(next));

    // The scene comes to the front: iOS reports `inactive`, then `resumed`.
    // From `detached`, the binding turns that `inactive` into `resumed` then
    // `inactive`.
    Future<void> platformReports(AppLifecycleState state) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.lifecycle.name,
        SystemChannels.lifecycle.codec.encodeMessage(state.toString()),
        (_) {},
      );
      await tester.pump();
    }

    await platformReports(AppLifecycleState.inactive);
    expect(session.resumes, 0);
    expect(container.read(appForegroundProvider), isFalse);

    await platformReports(AppLifecycleState.resumed);
    expect(container.read(appForegroundProvider), isTrue);
    expect(session.resumes, 1);
    expect(session.lifecycleAtResume, AppLifecycleState.resumed);
    expect(published, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
  });
}

class _RecordingSession extends RelaySessionNotifier {
  _RecordingSession({required bool backgrounded})
    : _backgrounded = backgrounded;

  bool _backgrounded;
  int resumes = 0;

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  bool get backgrounded => _backgrounded;

  AppLifecycleState? lifecycleAtResume;

  @override
  void onAppResumed() {
    lifecycleAtResume = ref.read(appLifecycleProvider);
    resumes++;
    _backgrounded = false;
  }

  @override
  void onAppPaused() => _backgrounded = true;

  @override
  void onNetworkChanged() {}
}
