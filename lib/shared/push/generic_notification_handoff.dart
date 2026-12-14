import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, defaultTargetPlatform;
import 'package:flutter/widgets.dart' show AppLifecycleState, TargetPlatform;
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../community/community_provider.dart';
import '../relay/app_lifecycle_provider.dart';
import '../relay/relay_provider.dart';
import '../relay/relay_session.dart';
import 'push_bridge.dart';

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
/// The report is all the app does, on both platforms: one call to the
/// platform, and no request to the relay. iOS keeps the time of the report,
/// and does not replace a generic notification with a message created by
/// then. Android keeps no time, and the report withholds no message from a
/// later wake.
///
/// It reports the active community, the only one the app connects to. Nothing
/// is reported in the background, although the connection outlives the
/// foreground by a grace period and reopens for background work such as a
/// notification reply: the app is not showing anything then.
///
/// The platform has the last word on whether the app is on screen. When it
/// answers that it is not, the report is repeated the next time the app is
/// resumed.
final genericNotificationHandoffProvider = Provider.autoDispose<void>((ref) {
  if (!Env.pushGatewayConfigured ||
      (defaultTargetPlatform != TargetPlatform.iOS &&
          defaultTargetPlatform != TargetPlatform.android)) {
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

  // Whether the platform found the app is not on screen, and so turned the
  // last report down. A change of community, connection or foreground state
  // rebuilds this provider and starts again.
  var declined = false;
  Future<void> report() async {
    declined = false;
    try {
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
