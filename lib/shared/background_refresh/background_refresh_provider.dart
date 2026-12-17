import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../features/age_gate/age_signal_provider.dart';
import '../../features/channels/channels_provider.dart';
import '../auth/auth.dart';
import '../channels/channel_list_snapshot.dart';
import '../relay/relay.dart';
import 'background_refresh.dart';

/// Lets iOS refresh the app in the background. Listen to it from app start:
/// iOS may launch the app in the background just for a refresh, and no later
/// frame may come to rebuild the widget that listens.
///
/// A grant refreshes the loaded or saved list over HTTP, including on a cold launch.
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
      // A locked keychain can leave sign-in pending for the whole grant.
      final AuthState auth;
      try {
        final pair = await (
          ref.read(authProvider.future),
          ref.read(activeCommunityProvider.future),
        ).wait.timeout(const Duration(seconds: 5));
        auth = pair.$1;
      } on TimeoutException {
        return false;
      }
      if (!ref.mounted ||
          auth.status != AuthStatus.authenticated ||
          ref.read(ageSignalProvider) == AgeSignalState.restricted) {
        return false;
      }
      if (ref.exists(channelsProvider)) {
        return ref.read(channelsProvider.notifier).hasLoaded;
      }
      // Leave the very first load to the foreground. Reading storage here
      // avoids building a list that would wait for a live connection.
      final pubkey = ref.read(myPubkeyProvider)?.toLowerCase();
      if (pubkey == null) return false;
      return ref
              .read(channelListSnapshotStorageProvider)
              ?.contains(pubkey, ref.read(relayConfigProvider).baseUrl) ??
          false;
    },
    refresh: (stopped) async {
      final channels = ref.read(channelsProvider.notifier);
      if (!channels.hasLoaded) return false;
      await ref.read(channelsProvider.future);
      return !stopped() && await channels.refreshForBackgroundRun(stopped);
    },
  );
  // Opening the app ends a run: the refresh the app does on open takes over.
  ref.onDispose(run.expire);
  ref.listen(appLifecycleProvider, (_, next) {
    if (next == AppLifecycleState.resumed) run.appOpened();
  });
  return run;
});
