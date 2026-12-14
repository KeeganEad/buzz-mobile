import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, defaultTargetPlatform;
import 'package:flutter/widgets.dart' show AppLifecycleState, TargetPlatform;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;

import '../community/community_provider.dart';
import '../hosted/hosted_relay_auth.dart';
import '../relay/app_lifecycle_provider.dart';
import '../relay/relay_provider.dart';
import '../relay/relay_session.dart';
import 'foreground_shown_recorder.dart';
import 'push_bridge.dart';
import 'push_wake_resolver.dart';

/// Hands the generic notification over to the app: "You have a new message."
/// on iOS, "New activity" on Android.
///
/// The platform shows that notification when a push arrives and its relay
/// can't be reached. Once the app is in the foreground and connected to that
/// relay, the app shows what is unread there, so the notification has nothing
/// left to say. This tells the platform each time that happens, through
/// [reportCommunitySeenInForeground]: once per connection, and once per return
/// to the foreground with the connection still open.
///
/// On Android it first asks, with [genericNotificationPending], whether a
/// notification or the record one left behind is waiting on the community.
/// When none is, there is nothing to hand over and it stops there: most
/// connections cost one call to the platform and no request to the relay.
/// Otherwise it records the community's unshown messages as shown, with
/// [claimUnshownPushMessages], so the next wake does not notify for messages
/// the app is already showing. It reports only once that read the community:
/// until then the notification stays, and the next connection or return to
/// the foreground tries again. iOS needs neither step, since it compares each
/// message with the time of the report.
///
/// The catch-up is part of the hand-off and nothing more. It does not make
/// up for a wake that was never delivered, which leaves no notification.
///
/// The catch-up records messages only while the app is showing them. Once
/// the app leaves the foreground, loses the connection or switches
/// community, it sends nothing more to the relay and records nothing more,
/// and the request it was waiting for is ended: a message that arrives from
/// then on is for a wake to notify. Android is also asked before anything is
/// read, and when it finds the app is not on screen nothing is read or
/// recorded.
///
/// It reports the active community, the only one the app connects to. Nothing
/// is reported in the background, although the connection outlives the
/// foreground by a grace period and reopens for background work such as a
/// notification reply: the app is not showing anything then.
///
/// The platform has the last word on whether the app is on screen. When it
/// answers that it is not, to the report or to the question Android is asked
/// first, the hand-off is repeated the next time the app is resumed.
final genericNotificationHandoffProvider = Provider.autoDispose<void>((ref) {
  final android = defaultTargetPlatform == TargetPlatform.android;
  if (!Env.pushGatewayConfigured ||
      (!android && defaultTargetPlatform != TargetPlatform.iOS)) {
    return;
  }
  final communityId = ref.watch(
    activeCommunityProvider.select((community) => community.value?.id),
  );
  if (communityId == null || communityId.isEmpty) return;
  if (!ref.watch(appForegroundProvider)) return;
  // The session follows the active community: a switch rebuilds it as
  // disconnected, so a connection seen here is to [communityId]'s relay.
  final connected = ref.watch(
    relaySessionProvider.select(
      (session) => session.status == SessionStatus.connected,
    ),
  );
  if (!connected) return;

  // A change of community, connection or foreground state rebuilds this
  // provider and starts again.
  var current = true;
  // The client of a catch-up that is reading the relay.
  http.Client? reading;
  ref.onDispose(() {
    current = false;
    // The catch-up sends nothing more once it is no longer current. This
    // ends the request it is waiting for.
    reading?.close();
  });

  // Whether the platform found the app is not on screen, and so turned the
  // last hand-off down.
  var declined = false;

  /// Whether Android has something to hand over for the community and the
  /// wake's record now holds everything unshown there.
  Future<bool> caughtUp() async {
    // Read before the first await, while this provider is still current.
    final community = ref.read(activeCommunityProvider).value;
    if (community == null || community.id != communityId) return false;
    final openStore = ref.read(shownMessageStoreOpenerProvider);
    // The app's own client for this relay, which signs in to an organization
    // relay as the session just did. The catch-up closes the one it is given.
    final newClient = ref.read(hostedHttpClientFactoryProvider);
    final pending = await genericNotificationPending(communityId);
    // Android finds the app is not on screen, so the app is showing nothing
    // and nothing is recorded as shown.
    if (pending == null) declined = true;
    if (pending != true) return false;
    // The app left the foreground, lost the connection or switched community
    // while Android answered.
    if (!current) return false;
    final store = await openStore();
    if (!current) return false;
    final client = reading = newClient();
    final bool read;
    try {
      read = await claimUnshownPushMessages(
        community: community,
        store: store,
        httpClient: client,
        cancelled: () => !current,
      );
    } finally {
      if (identical(reading, client)) reading = null;
    }
    if (!read && current) {
      debugPrint('Generic notification hand-off could not read the relay');
    }
    return read;
  }

  Future<void> report() async {
    declined = false;
    try {
      if (android) {
        if (!await caughtUp()) return;
        // The app left the foreground, lost the connection or switched
        // community meanwhile, so it is no longer showing this one.
        if (!current) return;
      }
      declined = !await reportCommunitySeenInForeground(communityId);
    } catch (error) {
      // The notifications stay until the next connection reports again.
      debugPrint('Generic notification hand-off failed: $error');
    }
  }

  ref.listen(appLifecycleProvider, (_, next) {
    if (declined && next == AppLifecycleState.resumed) unawaited(report());
  });
  unawaited(report());
});
