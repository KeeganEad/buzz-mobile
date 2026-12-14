import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../community/community.dart';
import '../hosted/builderlab_account.dart';
import '../http/app_http_client.dart';
import '../hosted/hosted_relay_auth.dart';
import '../hosted/organization_environment.dart';
import '../relay/media_disk_cache.dart' show resolveMediaCacheRoot;
import '../relay/relay_provider.dart';
import 'android_push_authority.dart';
import 'push_lease_revocation_outbox.dart' show canonicalBuzzPushRelayOrigin;
import 'push_avatar_cache.dart';
import 'push_wake_avatars.dart';
import 'push_wake_resolver.dart';
import 'push_wake_runner.dart';
import 'shown_message_store.dart';

/// The channel the native wake handler runs a wake over. The handler starts
/// this engine, waits for [wakeReadyMethod], then asks for each wake with
/// [wakeMethod] and posts the notifications of the answer.
const androidPushWakeChannel = MethodChannel('buzz/push_wake');
const wakeReadyMethod = 'ready';
const wakeMethod = 'wake';

/// The time the native handler has left for a wake's lookup, which it sends
/// as `remainingMillis`, or null when it sends none.
Duration? wakeRemaining(Object? arguments) {
  final millis = arguments is Map ? arguments['remainingMillis'] : null;
  return millis is int ? Duration(milliseconds: millis < 0 ? 0 : millis) : null;
}

/// How long until the native handler shows its generic notification, as it
/// sends it in `genericMillis`, or null when it will show none.
Duration? wakeUntilGeneric(Object? arguments) {
  final millis = arguments is Map ? arguments['genericMillis'] : null;
  return millis is int ? Duration(milliseconds: millis < 0 ? 0 : millis) : null;
}

/// What the user dismissed with the handler's generic notification, as the
/// handler sends it: `dismissedThroughMillis` is when that notification was
/// first posted, and `dismissedCommunityIds` the communities it was waiting
/// on, empty when it could not say which. Null when the user dismissed
/// none, and for arguments that are not that shape, so a wake never
/// withholds a notification on a guess.
PushWakeDismissal? wakeDismissal(Object? arguments) {
  if (arguments is! Map) return null;
  final millis = arguments['dismissedThroughMillis'];
  final ids = arguments['dismissedCommunityIds'];
  if (millis is! int || ids is! List || ids.any((id) => id is! String)) {
    return null;
  }
  return PushWakeDismissal(
    through: DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true),
    communityIds: ids.cast<String>().toSet(),
  );
}

/// When the app last took the handler's generic notification over in each
/// community, as the handler sends it in `seenThroughMillis`, by community
/// id: the time of the app's report that it was on screen and connected
/// there. Empty when the handler sends none, and for a value that is not
/// that shape, so a wake never withholds a notification on a guess.
Map<String, DateTime> wakeSeenThrough(Object? arguments) {
  final seen = arguments is Map ? arguments['seenThroughMillis'] : null;
  if (seen is! Map ||
      seen.entries.any(
        (entry) => entry.key is! String || entry.value is! int,
      )) {
    return const {};
  }
  return {
    for (final entry in seen.entries)
      entry.key as String: DateTime.fromMillisecondsSinceEpoch(
        entry.value as int,
        isUtc: true,
      ),
  };
}

/// What the handler tells a wake not to notify for: [wakeDismissal] and
/// [wakeSeenThrough]. Null when it names neither.
PushWakeWithheld? wakeWithheld(Object? arguments) {
  final dismissed = wakeDismissal(arguments);
  final seenThrough = wakeSeenThrough(arguments);
  if (dismissed == null && seenThrough.isEmpty) return null;
  return PushWakeWithheld(dismissed: dismissed, seenThrough: seenThrough);
}

/// What a wake sends the native handler.
///
/// The handler may ask for another wake while one runs. [PushWakeRunner] folds
/// it into the run in progress, so only the call that started the run gets
/// the notifications, once. A call that joined it gets [joinedWake], which
/// tells the handler to post nothing for it.
const joinedWake = <String, Object?>{'joined': true};

/// Each notification with a sender names them by `senderKey`, scoped to the
/// community, and each sender's avatar is sent once, in `avatars` under that
/// key, so the handler keeps same-named senders apart and decodes an avatar
/// once.
///
/// `failedCommunityIds` names the communities the wake could not read, which
/// the handler's generic notification then waits on. It is empty beside a
/// true `incomplete` when the wake can't say which communities it missed.
/// That includes a run that was cut short ([PushWakeResult.interrupted])
/// after a pass that named some: a wake that joined it was never looked up,
/// and its message may be in a community that pass read, so the names would
/// stand for less than the run missed.
Map<String, Object?> pushWakeChannelPayload(PushWakeResult result) {
  final avatars = <String, Uint8List>{};
  String? senderKey(PushWakeNotification notification) {
    final sender = notification.sender;
    if (sender == null) return null;
    final key = '${notification.target.communityId}:$sender';
    final avatar = notification.avatar;
    if (avatar != null) avatars[key] = avatar;
    return key;
  }

  final notifications = [
    for (final notification in result.notifications)
      {
        'eventId': notification.eventId,
        'createdAtMillis': notification.createdAt.millisecondsSinceEpoch,
        'title': notification.title,
        'body': notification.body,
        'conversationId': notification.conversationId,
        'conversationTitle': ?notification.conversationTitle,
        'category': notification.category.name,
        'target': notification.target.toMap(),
        'senderKey': ?senderKey(notification),
      },
  ];
  return {
    'notifications': notifications,
    if (avatars.isNotEmpty) 'avatars': avatars,
    'incomplete': result.incomplete,
    'failedCommunityIds': result.interrupted
        ? const <String>[]
        : result.failedCommunityIds,
    'unreported': result.unreported,
    'relayBusy': result.relayBusy,
  };
}

/// Answers the native handler's wake requests from a [PushWakeRunner].
class PushWakeChannelHandler {
  PushWakeChannelHandler(this._runner);

  final PushWakeRunner _runner;
  Future<PushWakeResult>? _latest;

  /// Runs a wake, or joins the one in progress, within [remaining] when the
  /// handler sends it. A new run notifies for nothing [withheld] covers.
  Future<Map<String, Object?>> wake({
    Duration? remaining,
    Duration? untilGeneric,
    PushWakeWithheld? withheld,
  }) {
    final run = _runner.wake(
      remaining: remaining,
      untilGeneric: untilGeneric,
      withheld: withheld,
    );
    // The runner hands every caller of one run the same future.
    if (identical(run, _latest)) return run.then((_) => joinedWake);
    _latest = run;
    return run.then(pushWakeChannelPayload);
  }
}

/// Entry point of the background engine the native wake handler starts.
///
/// It runs headless: no UI and no Riverpod state. The foreground app never
/// runs this, since the handler does nothing while the app is in the
/// foreground.
Future<void> runAndroidPushWake() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  // Each wake runs in a new engine, and a Cronet engine opened in it would
  // outlive it.
  useDartIoHttpOnly();
  final store = await openShownMessageStore();
  final relayHeaders = _headlessRelayHeaders();
  final handler = PushWakeChannelHandler(
    PushWakeRunner(
      (timeouts, withheld) => resolvePushWake(
        store: store,
        relayHeaders: relayHeaders,
        relayMetadataKey: _enrolledRelayMetadataKey(),
        avatars: _savedAvatars(),
        timeouts: timeouts,
        withheld: withheld,
      ),
    ),
  );
  androidPushWakeChannel.setMethodCallHandler(
    (call) => switch (call.method) {
      wakeMethod => handler.wake(
        remaining: wakeRemaining(call.arguments),
        untilGeneric: wakeUntilGeneric(call.arguments),
        withheld: wakeWithheld(call.arguments),
      ),
      _ => throw MissingPluginException('Unknown ${call.method}'),
    },
  );
  await androidPushWakeChannel.invokeMethod<void>(wakeReadyMethod);
}

/// Headers for the relays that require the account's federated identity
/// (NIP-FI), read the way the foreground app reads them. The wake is a
/// background caller: it mints its own assertion, never records a failure for
/// the foreground to show, and sends none when it can't get one, so the relay
/// decides.
Future<Map<String, String>> Function(Community) _headlessRelayHeaders() {
  final organizationOrigin = OrganizationEnvironment.origin;
  // The foreground app owns these session records; a wake only reads them.
  final auth = HostedRelayAuth(
    BuilderlabAccountClient(readOnlySession: true),
    organization: organizationOrigin == null
        ? null
        : BuilderlabAccountClient(
            accountOrigin: organizationOrigin,
            readOnlySession: true,
          ),
  );
  return (community) => auth.headers(
    RelayConfig(baseUrl: community.relayUrl, nsec: community.nsec),
    background: true,
  );
}

/// The key each community's relay signs its channel metadata with, as the
/// foreground app learned it when it last enrolled for that relay. Null for a
/// relay it hasn't enrolled for, or one that advertised none, so the wake
/// shows no relay-signed channel titles for it. A build with no push gateway
/// never enrolls, so it knows none.
///
/// The stored state is read once per wake, on the first lookup, and every
/// community's key comes from that one read.
Future<String?> Function(Community) _enrolledRelayMetadataKey() {
  if (!Env.pushGatewayConfigured) return (_) async => null;
  final store = SecureAndroidPushStateStore.readOnly();
  final gatewayUrl = Uri.parse(Env.pushGatewayUrl);
  Future<Map<String, String>>? keys;
  return (community) async {
    final String origin;
    try {
      origin = canonicalBuzzPushRelayOrigin(community.relayUrl);
    } on FormatException {
      // A relay URL with no origin never had a grant.
      return null;
    }
    keys ??= readAndroidPushRelayMetadataKeys(store, gatewayUrl: gatewayUrl);
    return (await keys!)[origin];
  };
}

/// The avatars the open app saved, under the community's directory in the
/// app's caches, which removing the community deletes (see
/// `MediaDiskCache.removeOrphans`).
PushWakeAvatars _savedAvatars() {
  Future<Directory?>? root;
  return PushWakeAvatars(
    cacheDirectory: (community) async {
      final signer =
          (pubkeyFromNsec(community.nsec?.trim()) ?? community.pubkey)
              ?.toLowerCase();
      if (signer == null) return null;
      final caches = await (root ??= resolveMediaCacheRoot());
      if (caches == null) return null;
      return PushAvatarCache.directoryFor(caches, community.id, signer);
    },
  );
}
