import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../features/activity/activity_provider.dart';
import '../../features/age_gate/age_signal_provider.dart';
import '../../features/channels/channels_provider.dart';
import '../auth/auth.dart';
import '../relay/relay.dart';
import 'background_refresh.dart';

/// Lets iOS refresh the app in the background. Listen to it from app start:
/// iOS may launch the app in the background just for a refresh, and no later
/// frame may come to rebuild the widget that listens.
///
/// A grant refreshes the loaded list over HTTP while the app is suspended.
final backgroundRefreshProvider = Provider<void>((ref) {
  if (defaultTargetPlatform != TargetPlatform.iOS) return;
  final refresh = ref.read(backgroundRefreshRunProvider);
  ref.onDispose(detachBackgroundRefresh);
  unawaited(attachBackgroundRefresh(refresh));
});

/// The refresh [backgroundRefreshProvider] hands iOS's tasks to, wired to the
/// app's session and channel list.
final backgroundRefreshRunProvider = Provider<BackgroundRefresh>((ref) {
  final run = BackgroundRefresh(
    prepare: () async {
      // Only an app that has been opened and has its list loaded refreshes.
      // A launch in the background can load the list without opening, as the
      // icon badge does. Checked before the sign-in reads, which such a launch
      // may find failing or locked.
      if (!ref.exists(appLifecycleProvider) ||
          !ref.read(appLifecycleProvider.notifier).beenInForeground ||
          !ref.exists(channelsProvider) ||
          !ref.read(channelsProvider.notifier).hasLoaded) {
        return false;
      }
      final auth = await ref.read(authProvider.future);
      await ref.read(activeCommunityProvider.future);
      if (auth.status != AuthStatus.authenticated) return false;
      // The app never connects an age-restricted session.
      return ref.read(ageSignalProvider) != AgeSignalState.restricted;
    },
    refresh: (stopped) => ref
        .read(channelsProvider.notifier)
        .refreshForBackgroundRun(
          stopped,
          refreshActivity: ref.exists(activityProvider)
              ? ref.read(activityProvider.notifier).refreshInBackground
              : null,
        ),
  );
  // Opening the app ends a run: the refresh the app does on open takes over.
  ref.onDispose(run.expire);
  ref.listen(appForegroundProvider, (_, foreground) {
    if (foreground) run.appOpened();
  });
  return run;
});
