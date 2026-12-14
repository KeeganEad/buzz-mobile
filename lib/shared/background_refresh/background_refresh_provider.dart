import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../features/activity/activity_provider.dart';
import '../../features/age_gate/age_signal_provider.dart';
import '../../features/channels/channel_mutes/channel_mutes_provider.dart';
import '../../features/channels/channel_sections/channel_sections_provider.dart';
import '../../features/channels/channel_sort/channel_sort_provider.dart';
import '../../features/channels/channel_stars/channel_stars_provider.dart';
import '../../features/channels/agent_activity/observer_subscription.dart';
import '../../features/channels/channels_provider.dart';
import '../../features/channels/me/me_unread_provider.dart';
import '../../features/channels/text_outbox_provider.dart';
import '../auth/auth.dart';
import '../channels/channel_list_snapshot.dart';
import '../outbox/text_outbox_store.dart';
import '../read_state/read_state_provider.dart';
import '../relay/relay.dart';
import 'background_refresh.dart';

/// Lets iOS refresh the app in the background. Listen to it from app start:
/// iOS may launch the app in the background just for a refresh, and no later
/// frame may come to rebuild the widget that listens.
///
/// Runs the refresh the app already does when its session connects, and sends
/// what is queued: unsent messages, pending sidebar edits and read marks. A
/// background launch has no screen to start the providers that do it, so this
/// starts them. It leaves out presence, which would show the user as active.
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
      if (ref.read(textOutboxSupportedProvider)) {
        ref.read(textOutboxRunnerProvider);
      }
      ref.read(observerRelayProvider);
      ref.read(meUnreadChannelIdsProvider);
      return true;
    },
    connect: (timeout) {
      connectionsBefore = ref.read(channelsProvider.notifier).connections;
      return ref
          .read(relaySessionProvider.notifier)
          .connectForBackgroundWork(timeout: timeout);
    },
    refresh: (stopped) async {
      // Started first so the writes go out while the list is read.
      final sent = _sendQueuedWrites(ref, stopped);
      final refreshed = await _refreshList(ref, connectionsBefore, stopped);
      return await sent && refreshed;
    },
  );
  // Opening the app ends a run: the refresh the app does on open takes over.
  ref.listen(appForegroundProvider, (_, foreground) {
    if (foreground) run.appOpened();
  });
  return run;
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

/// Publishes pending read marks now, since read state otherwise waits a few
/// seconds after a connect, and waits until the outbox has no unsent message.
/// Returns false only when the run stopped first. A message the outbox gave
/// up on counts as sent: no later grant would send it either.
Future<bool> _sendQueuedWrites(Ref ref, bool Function() stopped) async {
  Future<void> sendMarks() async {
    try {
      await ref.read(readStateProvider.notifier).flush();
    } catch (error) {
      debugPrint('[BackgroundRefresh] read marks unsent: ${error.runtimeType}');
    }
  }

  final marks = sendMarks();
  final scope = ref.read(textOutboxSupportedProvider)
      ? ref.read(textOutboxScopeProvider)
      : null;
  if (scope != null) {
    final store = ref.read(textOutboxStoreProvider);
    var changed = Completer<void>();
    final changes = store.changes.listen((_) {
      if (!changed.isCompleted) changed.complete();
    });
    try {
      while (true) {
        if (stopped()) return false;
        changed = Completer<void>();
        final messages = await store.list(scope);
        if (!messages.any((m) => m.status == TextOutboxStatus.pending)) break;
        // The outbox's retry may not report a change, so look again anyway.
        await Future.any([
          changed.future,
          Future<void>.delayed(const Duration(seconds: 1)),
        ]);
      }
    } finally {
      unawaited(changes.cancel());
    }
  }
  await marks;
  return !stopped();
}
