import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../features/age_gate/age_signal_provider.dart';
import '../../features/channels/channels_provider.dart';
import '../auth/auth.dart';
import '../relay/relay.dart';
import 'background_refresh.dart';

/// Lets iOS refresh the app in the background. Listen to it from app start:
/// iOS may launch the app in the background just for a refresh, and no later
/// frame may come to rebuild the widget that listens.
///
/// Runs the refresh the app already does when its session connects, in an app
/// iOS resumed in the background with its channel list loaded. It only reads:
/// what the app queued to send goes out as it does on any connect.
final backgroundRefreshProvider = Provider<void>((ref) {
  if (defaultTargetPlatform != TargetPlatform.iOS) return;
  final refresh = ref.read(backgroundRefreshRunProvider);
  ref.onDispose(detachBackgroundRefresh);
  unawaited(attachBackgroundRefresh(refresh));
});

/// The refresh [backgroundRefreshProvider] hands iOS's tasks to, wired to the
/// app's session and channel list.
final backgroundRefreshRunProvider = Provider<BackgroundRefresh>((ref) {
  // The session's connections before this run's connect, so its refresh can
  // tell whether that connect made a new one.
  var connectionsBefore = 0;
  final run = BackgroundRefresh(
    holdSession: (maxHold) {
      final session = ref.read(relaySessionProvider.notifier);
      final release = session.holdForBackgroundWork(maxHold, keepSocket: false);
      return ({disconnect = false}) {
        // What a cut-off run's own list read would still send has no one
        // waiting for it, so it stops with the run.
        if (ref.exists(channelsProvider)) {
          ref
              .read(channelsProvider.notifier)
              .endBackgroundRun(retire: disconnect && session.backgrounded);
        }
        release(disconnect: disconnect);
      };
    },
    prepare: () async {
      // Only an app that has been opened and has its list loaded refreshes.
      // A launch in the background can load the list without opening, as the
      // icon badge does. Checked before the sign-in reads, which such a launch
      // may find failing or locked.
      if (!ref.exists(appLifecycleProvider) ||
          !ref.read(appLifecycleProvider.notifier).beenInForeground ||
          !ref.exists(channelsProvider) ||
          !ref.read(channelsProvider.notifier).hasList) {
        return false;
      }
      final auth = await ref.read(authProvider.future);
      await ref.read(activeCommunityProvider.future);
      if (auth.status != AuthStatus.authenticated) return false;
      // The app never connects an age-restricted session.
      return ref.read(ageSignalProvider) != AgeSignalState.restricted;
    },
    connect: (timeout) {
      final channels = ref.read(channelsProvider.notifier);
      connectionsBefore = channels.connections;
      channels.beginBackgroundRun();
      return ref
          .read(relaySessionProvider.notifier)
          .connectForBackgroundWork(
            timeout: timeout,
            onConnect: channels.noteBackgroundRunConnecting,
          );
    },
    refresh: (stopped) => _refreshList(ref, connectionsBefore, stopped),
  );
  // Opening the app ends a run: the refresh the app does on open takes over.
  ref.listen(appForegroundProvider, (_, foreground) {
    if (foreground) run.appOpened();
  });
  return run;
});

/// Waits for the background list reads and their unread catch-up, and
/// returns whether both succeeded. The cached list and the last connection's
/// settled unread history are already there.
Future<bool> _refreshList(
  Ref ref,
  int connectionsBefore,
  bool Function() stopped,
) async {
  await ref.read(channelsProvider.future);
  if (stopped()) return false;
  final channels = ref.read(channelsProvider.notifier);
  final listed = await channels.settleListForBackgroundWork(
    connectionsBefore,
    stopped: stopped,
  );
  if (!listed || stopped()) return false;
  await channels.waitForUnreadCatchUp();
  return !ref.read(unreadHistoryIncompleteProvider);
}
