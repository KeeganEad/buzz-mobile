import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../features/activity/activity_provider.dart';
import '../../features/age_gate/age_signal_provider.dart';
import '../../features/channels/channel_mutes/channel_mutes_provider.dart';
import '../../features/channels/channel_sections/channel_sections_provider.dart';
import '../../features/channels/channel_sort/channel_sort_provider.dart';
import '../../features/channels/channel_stars/channel_stars_provider.dart';
import '../../features/channels/channels_provider.dart';
import '../auth/auth.dart';
import '../channels/channel_list_snapshot.dart';
import '../relay/relay.dart';
import 'background_refresh.dart';

/// Lets iOS refresh the app in the background. Listen to it from app start:
/// iOS may launch the app in the background just for a refresh, and no later
/// frame may come to rebuild the widget that listens.
///
/// Runs only the refresh the app already does when its session connects. A
/// background launch has no screen to start the providers that do it, so this
/// starts them. It leaves out everything that publishes or marks something
/// read: presence, the observer, the outbox and the Solo unread seeding.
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
  return BackgroundRefresh(
    holdSession: (maxHold) =>
        ref.read(relaySessionProvider.notifier).holdForBackgroundWork(maxHold),
    prepare: () async {
      // The session is rebuilt when either finishes loading, which forgets
      // that it is in the background, so wait for both first.
      final auth = await ref.read(authProvider.future);
      await ref.read(activeCommunityProvider.future);
      if (auth.status != AuthStatus.authenticated) return false;
      // The app never connects an age-restricted session.
      if (ref.read(ageSignalProvider) == AgeSignalState.restricted) {
        return false;
      }
      // A first list load is left for the app's first open: one that a grant
      // ended unfinished would hold that open up. Checked without building the
      // session or the list, so a run that skips connects and loads nothing.
      if (!_hasList(ref)) return false;
      final session = ref.read(relaySessionProvider.notifier);
      // A launch in the background got no event saying so. Tell the session,
      // so it disconnects after the hold like it does after any background.
      if (!session.backgrounded && !ref.read(appForegroundProvider)) {
        session.onAppPaused();
      }
      ref.read(appLifecycleProvider);
      ref.read(activityProvider);
      ref.read(channelMutesProvider);
      ref.read(channelSectionsProvider);
      ref.read(channelStarsProvider);
      ref.read(channelSortProvider);
      return true;
    },
    connect: (timeout) {
      connectionsBefore = ref.read(channelsProvider.notifier).connections;
      return ref
          .read(relaySessionProvider.notifier)
          .connectForBackgroundWork(timeout: timeout);
    },
    refresh: (stopped) async {
      await ref.read(channelsProvider.future);
      if (stopped()) return false;
      final channels = ref.read(channelsProvider.notifier);
      // The cached list and the last connection's settled unread history are
      // already there, so wait for this connection's read and its catch-up.
      final listed = await channels.readListForBackgroundWork(
        connectionsBefore,
        stopped: stopped,
      );
      if (!listed || stopped()) return false;
      await channels.waitForUnreadCatchUp();
      return !ref.read(unreadHistoryIncompleteProvider);
    },
  );
});

/// Whether a channel list is loaded or saved for the current identity and
/// relay. Reads the saved copy directly when the list was never built.
bool _hasList(Ref ref) {
  if (ref.exists(channelsProvider)) {
    return ref.read(channelsProvider.notifier).hasList;
  }
  final pubkey = ref.read(myPubkeyProvider)?.toLowerCase();
  if (pubkey == null) return false;
  final storage = ref.read(channelListSnapshotStorageProvider);
  return storage?.read(pubkey, ref.read(relayConfigProvider).baseUrl) != null;
}
