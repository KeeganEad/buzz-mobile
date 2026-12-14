import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:nostr/nostr.dart' as nostr;

import '../community/community.dart';
import '../community/community_storage.dart';
import '../crypto/event_signing.dart' show verifySchnorrHex;
import '../relay/nostr_models.dart';
import '../relay/relay_call_error.dart' show RelayCall;
import '../relay/relay_client.dart' show RelayException;
import '../relay/relay_http_query_client.dart';
import '../relay/relay_provider.dart';
import '../relay/relay_query_response.dart';
import '../relay/relay_session.dart' show buildNip98AuthHeader;
import '../relay/thread_reference.dart' show isBroadcastReply;
import '../utils/string_utils.dart';
import 'notification_body.dart';
import 'push_subscription.dart';
import 'push_wake_avatars.dart';
import 'push_wake_eligibility.dart';
import 'shown_message_store.dart';

/// Most notifications one wake returns. The newest are kept, so a phone that
/// was offline for a day gets a screenful, not hundreds.
const pushWakeMaxNotifications = 20;

/// Most notifications one conversation gets from one wake. Android's
/// `MessagingStyle` keeps at most 25 messages and the shade is unreadable well
/// before that, so a busy conversation shows its newest 8 and the rest are
/// older than anything the user can see. Messages beyond the cap are still
/// recorded as shown, so a later wake does not bring them back.
const pushWakeMaxPerConversation = 8;

/// Most bytes a relay answer may have, as received and again once inflated.
/// Fifty events of the 64 KiB content limit fit with room to spare.
const pushWakeMaxResponseBytes = 4 * 1024 * 1024;

/// Events one page of a wake's message fetch asks for, per subscription.
const pushWakeMessagePageSize = 50;

/// Most pages one community's message fetch may take, however many events a
/// relay holds. A fetch that stops there leaves the community unfinished.
const pushWakeMaxMessagePages = 5;

/// How long the relay keeps a wake deliverable after its message was sent
/// (`EVENT_USEFUL_SECS` in the relay's push runtime). No wake is caused by an
/// older message.
const pushWakeDeliveryWindow = Duration(hours: 1);

/// How a notification is categorized, which is the Android channel the user
/// may have silenced. A message in a direct-message channel is a
/// [directMessage] even when it also mentions the user.
enum PushWakeCategory { directMessage, mention }

/// Where tapping a notification goes. These are the fields of the app's
/// message deep link.
class PushWakeTarget {
  const PushWakeTarget({
    required this.communityId,
    required this.channelId,
    required this.eventId,
    this.threadRootId,
  });

  final String communityId;
  final String channelId;
  final String eventId;
  final String? threadRootId;

  Map<String, String> toMap() => {
    'communityId': communityId,
    'channelId': channelId,
    'eventId': eventId,
    'threadRootId': ?threadRootId,
  };

  @override
  bool operator ==(Object other) =>
      other is PushWakeTarget &&
      other.communityId == communityId &&
      other.channelId == channelId &&
      other.eventId == eventId &&
      other.threadRootId == threadRootId;

  @override
  int get hashCode =>
      Object.hash(communityId, channelId, eventId, threadRootId);
}

/// One message to notify about.
class PushWakeNotification {
  const PushWakeNotification({
    required this.eventId,
    required this.createdAt,
    required this.title,
    required this.body,
    required this.conversationId,
    this.conversationTitle,
    required this.category,
    required this.target,
    this.sender,
    this.avatar,
  });

  final String eventId;
  final DateTime createdAt;

  /// The sender's name.
  final String title;

  /// Plain text from [notificationBody].
  final String body;

  /// Stable per conversation and community, for grouping.
  final String conversationId;

  /// `#name` for a channel, null for a direct message.
  final String? conversationTitle;
  final PushWakeCategory category;
  final PushWakeTarget target;

  /// The sender's pubkey, once named; it keys [avatar], so a sender's avatar
  /// is sent once however many of their messages a wake returns.
  final String? sender;

  /// The sender's profile picture as a small circular PNG, from the avatar
  /// cache the open app fills, or null when the sender has none there.
  final Uint8List? avatar;

  PushWakeNotification named({
    String? title,
    String? conversationTitle,
    String? sender,
    Uint8List? avatar,
  }) => PushWakeNotification(
    eventId: eventId,
    createdAt: createdAt,
    title: title ?? this.title,
    body: body,
    conversationId: conversationId,
    conversationTitle: conversationTitle,
    category: category,
    target: target,
    sender: sender ?? this.sender,
    avatar: avatar,
  );
}

/// What a wake found.
class PushWakeResult {
  const PushWakeResult({
    required this.notifications,
    this.failedCommunityIds = const [],
    this.interrupted = false,
    this.unreported = false,
    this.relayBusy = false,
  });

  /// Every eligible unshown message, newest first, within the caps.
  final List<PushWakeNotification> notifications;

  /// Communities whose messages could not be read in time. Their messages are
  /// not recorded as shown, so the next wake retries them.
  final List<String> failedCommunityIds;

  /// Whether the wake can't say which communities it missed: a pass failed
  /// before it could look anywhere, or a run ended without looking for a
  /// wake that joined it. [failedCommunityIds] may then name some and never
  /// names them all.
  final bool interrupted;

  /// Whether a claim was still running when the wake stopped waiting for it.
  /// If it wins, its message is recorded as shown but was never returned, so
  /// no later wake finds it, and the caller shows its generic notification
  /// beside any others. Unlike [incomplete], a retry can't recover it.
  final bool unreported;

  /// Whether a relay turned away a community's read because it was busy
  /// (HTTP 503). That community's messages may be waiting even when other
  /// communities returned notifications, so the caller keeps its generic
  /// notification beside them until a later wake reads it.
  final bool relayBusy;

  /// Whether the wake could not look everywhere. With no [notifications] the
  /// caller shows its generic notification, so the wake is never silent.
  bool get incomplete => interrupted || failedCommunityIds.isNotEmpty;
}

/// The messages the user dismissed along with the generic notification.
///
/// The native handler's generic notification stands for the messages a wake
/// could not read. Once the user dismisses it, the wake that reads them
/// records them as shown and notifies for none: see [resolvePushWake].
class PushWakeDismissal {
  const PushWakeDismissal({
    required this.through,
    this.communityIds = const {},
  });

  /// When the dismissed notification was first posted, by this phone's
  /// clock. It stood for messages created up to then.
  final DateTime through;

  /// The communities the notification was waiting on. Empty when it could
  /// not say which, and it then stood for every community's messages.
  final Set<String> communityIds;

  /// Whether the notification stood for a message of [communityId] created
  /// at [createdAt], which is the sender's time.
  bool covers(String communityId, DateTime createdAt) =>
      !createdAt.isAfter(through) &&
      (communityIds.isEmpty || communityIds.contains(communityId));
}

/// The messages a wake records as shown and notifies for none of.
///
/// Either the user [dismissed] the generic notification that stood for
/// them, or the open app took that notification over in their community
/// and was showing them ([seenThrough]): see [resolvePushWake].
class PushWakeWithheld {
  const PushWakeWithheld({this.dismissed, this.seenThrough = const {}});

  /// What the user dismissed with the generic notification, or null when
  /// they dismissed none.
  final PushWakeDismissal? dismissed;

  /// By community id, when the app last reported that it was on screen and
  /// connected to that community while a generic notification waited for
  /// it, by this phone's clock. The app was showing every message of the
  /// community created up to then.
  final Map<String, DateTime> seenThrough;

  /// Whether a message of [communityId] created at [createdAt], which is
  /// the sender's time, is one the user dismissed or the app was showing.
  bool covers(String communityId, DateTime createdAt) {
    if (dismissed?.covers(communityId, createdAt) ?? false) return true;
    final seen = seenThrough[communityId];
    return seen != null && !createdAt.isAfter(seen);
  }
}

/// Sorts newest first and applies [pushWakeMaxPerConversation] and
/// [pushWakeMaxNotifications].
List<PushWakeNotification> capPushWakeNotifications(
  Iterable<PushWakeNotification> notifications,
) {
  final newestFirst = notifications.toList()
    ..sort(
      (a, b) => a.createdAt != b.createdAt
          ? b.createdAt.compareTo(a.createdAt)
          : a.eventId.compareTo(b.eventId),
    );
  final perConversation = <String, int>{};
  final kept = <PushWakeNotification>[];
  for (final notification in newestFirst) {
    final count = perConversation.update(
      notification.conversationId,
      (count) => count + 1,
      ifAbsent: () => 1,
    );
    if (count > pushWakeMaxPerConversation) continue;
    kept.add(notification);
    if (kept.length == pushWakeMaxNotifications) break;
  }
  return kept;
}

/// Time limits of a wake. The native watchdog ends the work at about 8 s
/// whatever Dart does, so the whole wake stays well inside that, and one slow
/// relay can't use the budget the others need.
class PushWakeTimeouts {
  const PushWakeTimeouts({
    this.request = const Duration(seconds: 3),
    this.metadata = const Duration(milliseconds: 1500),
    this.total = const Duration(seconds: 5),
    this.avatars = const Duration(milliseconds: 300),
    this.untilGeneric,
    this.reserve = Duration.zero,
  });

  /// Longest one HTTP request to a relay may take, including its body.
  final Duration request;

  /// Longest the lookup of sender and channel names may take. It comes after
  /// the messages are fetched and recorded, so [request] plus this stays
  /// inside [total], and a slow lookup costs only the names.
  final Duration metadata;

  /// Longest the whole wake may take, from the moment it starts, reading the
  /// community list included. At this point it returns what it has, after a
  /// short grace for claims already running.
  final Duration total;

  /// Longest a community's read of its saved avatars may take. Short, so
  /// slow storage costs only the pictures. It is also cut to end
  /// [pushWakeAnswerMargin] before [untilGeneric], and to leave [reserve] of
  /// [total], and skipped when that leaves nothing.
  final Duration avatars;

  /// How long after this pass starts the native handler shows its generic
  /// notification, or null when it shows none. A notification that answers
  /// after that posts silently beside it, so the avatar read ends
  /// [pushWakeAnswerMargin] before it, and is skipped from then on for the
  /// rest of the run, even once it is past (negative).
  final Duration? untilGeneric;

  /// The part of [total] the avatar read leaves, so a wake that joined the
  /// run still gets its pass (see `PushWakeRunner.minimumPass`).
  final Duration reserve;
}

/// The time an answer needs to reach the native handler, which the avatar
/// read leaves before the generic notification and before [PushWakeTimeouts]'s
/// reserve.
const pushWakeAnswerMargin = Duration(milliseconds: 100);

/// Reads the configured communities and returns every eligible message not
/// yet shown, claiming each in [store] before returning it.
///
/// It does what the iOS notification extension's resolver does, for a wake
/// that carries no content: sign in to each relay, fetch what is newer than
/// the last shown message, apply the subscription's eligibility rules
/// (self-authored, muted channels, hellthreads) and build title, body and
/// target for each message. [relayHeaders] supplies the headers a community's
/// relay needs beyond the request signature, such as the account assertion an
/// organization relay requires. [relayMetadataKey] says which key a community's
/// relay signs its channel metadata with (NIP-11 `self`); channel titles come
/// only from that key's events, so a community whose key it doesn't know (or
/// that has none) gets no titles. With [avatars], each notification also gets
/// its sender's profile picture when the open app has saved it.
///
/// With [claimOnly] it claims the same messages and returns none of them, so
/// it looks up no names or avatars: see [claimUnshownPushMessages].
///
/// With [withheld] it claims the messages a dismissed generic notification
/// stood for, and those the open app was showing when it took one over
/// (see [PushWakeWithheld.covers]), and does not return them, so the user
/// is not notified for what they dismissed or saw in the app. The rest are
/// returned as usual.
///
/// Once [cancelled] answers true the run sends no further request and
/// claims no further message, so an answer that arrives afterwards is
/// dropped. A community it had not finished is reported as failed. A claim
/// already started is not undone.
///
/// With [offload], the work whose cost grows with a relay's answer runs
/// through it: inflating and parsing each response, and choosing the fetched
/// messages a wake notifies for, with their signature checks. Each is handed
/// over as a function that holds plain data only, so it can run on another
/// isolate. Requests, their signatures and claims stay with the caller.
/// Without it everything runs in line, as a wake's background engine wants,
/// having no frame to hold up.
///
/// It runs headless, with no UI and no Riverpod state, so it is safe to run
/// in a background engine. Callers run it one at a time per process; see
/// `PushWakeRunner`.
Future<PushWakeResult> resolvePushWake({
  required ShownMessageStore store,
  Future<List<Community>> Function()? loadCommunities,
  http.Client? httpClient,
  Future<Map<String, String>> Function(Community community)? relayHeaders,
  Future<String?> Function(Community community)? relayMetadataKey,
  PushWakeAvatars? avatars,
  PushWakeTimeouts timeouts = const PushWakeTimeouts(),
  DateTime Function()? now,
  bool claimOnly = false,
  PushWakeWithheld? withheld,
  bool Function()? cancelled,
  PushWakeOffload? offload,
}) async {
  final clock = now ?? DateTime.now;
  // The budget starts here, so reading the community list spends it too.
  final run = _WakeRun(cancelled);
  final deadline = Completer<void>();
  final timer = Timer(timeouts.total, deadline.complete);
  final client = RelayHttpQueryClient(client: httpClient);
  try {
    final communities = await Future.any<List<Community>?>([
      (loadCommunities ?? CommunityStorage().loadAll)(),
      deadline.future.then((_) => null),
    ]);
    // Not even the list could be read, so no community was looked at.
    if (communities == null) {
      return const PushWakeResult(notifications: [], interrupted: true);
    }
    final eligible = [
      for (final community in communities)
        if (community.pushNotificationsEnabled &&
            (community.nsec?.isNotEmpty ?? false) &&
            community.pushSubscriptionState.authoritative.isNotEmpty)
          community,
    ];
    final tasks = [
      for (final community in eligible)
        _resolveCommunity(
          community,
          run: run,
          store: store,
          client: client,
          relayHeaders: relayHeaders,
          relayMetadataKey: relayMetadataKey,
          avatars: avatars,
          timeouts: timeouts,
          clock: clock,
          claimOnly: claimOnly,
          withheld: withheld,
          offload: offload,
        ).catchError((Object error) {
          run.failed.add(community.id);
          if (error is RelayException && error.statusCode == 503) {
            run.relayBusy = true;
          }
        }),
    ];
    await Future.any([Future.wait(tasks), deadline.future]);
    // From here no task may start claiming. A claim already running gets a
    // short grace to finish, so its message is returned, but a stalled one
    // (storage that never answers) can't hold back the other communities.
    run.closed = true;
    await Future.wait(
      run.claims,
    ).timeout(_claimGrace, onTimeout: () => const []);
    // Read with the claimed snapshot below, with no await between: a claim
    // that finishes after this point is not returned, so it is unreported.
    // A message with nothing to show would not be returned anyway. Its body
    // is formatted only here, so claims that answer in time never pay for it.
    // A run that returns nothing by design has nothing to lose track of,
    // and neither has a message that is withheld.
    final unreported =
        !claimOnly &&
        run.claiming.entries.any(
          (claim) =>
              !(withheld?.covers(claim.key, _createdAt(claim.value)) ??
                  false) &&
              notificationBody(claim.value.content).isNotEmpty,
        );
    for (final community in eligible) {
      if (!run.done.contains(community.id)) run.failed.add(community.id);
    }
    // A community still working was cut short. What it claimed is already
    // recorded as shown, so it is returned, with short keys for titles.
    for (final claimed in run.claimed.values) {
      run.notifications.addAll(claimed);
    }
    return PushWakeResult(
      notifications: capPushWakeNotifications(run.notifications),
      failedCommunityIds: run.failed.toSet().toList()..sort(),
      unreported: unreported,
      relayBusy: run.relayBusy,
    );
  } finally {
    timer.cancel();
    // The caller may be in a long-lived process, and a request that outlived
    // the budget must not keep holding the connection.
    client.close();
  }
}

/// How long claims already running get to finish once the wake's budget is
/// spent. Bounded, so a claim that never answers can't hold the wake.
const _claimGrace = Duration(milliseconds: 250);

/// Time limits of [claimUnshownPushMessages]. The app runs it while it is
/// open, where the limit a push handler works within does not apply, so a
/// slow network gets longer than a wake would give it.
const pushWakeCatchUpTimeouts = PushWakeTimeouts(
  request: Duration(seconds: 8),
  total: Duration(seconds: 20),
);

/// Runs a step of work for [resolvePushWake] and answers with its result.
/// The step holds plain data only, so it may run on another isolate.
typedef PushWakeOffload = Future<T> Function<T>(T Function() work);

/// Runs the parsing and signature checks of [claimUnshownPushMessages] off
/// the UI isolate. Tests run them in place, since fake time never delivers
/// another isolate's result.
@visibleForTesting
PushWakeOffload debugRunPushCatchUpWork = Isolate.run;

/// Records every message of [community] a wake would notify for as shown,
/// and notifies for none.
///
/// The open app runs it once it is on screen and connected to the
/// community's relay. From then on it shows what is unread there, so the
/// messages an earlier wake could not read must not notify later. It claims
/// exactly what [resolvePushWake] would for this community alone, from the
/// same record, and skips what only a notification needs: names and avatars.
/// [httpClient] carries whatever the relay needs beyond the request
/// signature, and is closed when the run ends.
///
/// The app is showing the community only while it stays on screen and
/// connected to it. The caller makes [cancelled] answer true once that ends,
/// and from then on nothing more is asked of the relay or recorded: a
/// message that arrives after the app was left still has a wake to notify
/// for it. A request already sent ends when the caller closes [httpClient].
///
/// It runs on the UI isolate, as the user opens the app. So each response
/// is inflated and parsed on another isolate, and so are the choice of the
/// fetched messages and their signature checks: at most
/// [pushWakeMaxMessagePages] responses of [pushWakeMaxResponseBytes] each,
/// holding [pushWakeMessagePageSize] messages for each subscription. What
/// stays on the UI isolate is one request signature for each page and one
/// file for each message recorded.
///
/// Returns whether the community was read to the end. False leaves the
/// messages it did not reach unclaimed, for a later call or wake. A community
/// no wake reads (push off, or nothing subscribed) has nothing to claim and
/// counts as read.
Future<bool> claimUnshownPushMessages({
  required Community community,
  required ShownMessageStore store,
  http.Client? httpClient,
  PushWakeTimeouts timeouts = pushWakeCatchUpTimeouts,
  DateTime Function()? now,
  bool Function()? cancelled,
}) async {
  final result = await resolvePushWake(
    store: store,
    loadCommunities: () async => [community],
    httpClient: httpClient,
    timeouts: timeouts,
    now: now,
    claimOnly: true,
    cancelled: cancelled,
    offload: debugRunPushCatchUpWork,
  );
  return !result.incomplete;
}

class _WakeRun {
  _WakeRun(this._cancelled);

  /// Answers true once the caller has called the run off.
  final bool Function()? _cancelled;

  final notifications = <PushWakeNotification>[];
  final failed = <String>[];
  final done = <String>{};
  final claims = <Future<void>>[];

  /// The message each community is claiming now, until its claim answers.
  /// A community claims one message at a time.
  final claiming = <String, NostrEvent>{};

  /// What each community running now has claimed so far, which is returned if
  /// the wake ends before the community does.
  final claimed = <String, List<PushWakeNotification>>{};
  bool closed = false;
  bool relayBusy = false;
  final _clock = Stopwatch()..start();

  /// Whether the caller called the run off. It then asks and records
  /// nothing more.
  bool get cancelled => _cancelled?.call() ?? false;

  /// Whether the wake's budget is spent, by [PushWakeTimeouts.total] or
  /// because the wake already stopped waiting for its tasks, or the run was
  /// called off.
  bool expired(PushWakeTimeouts timeouts) =>
      closed || cancelled || _clock.elapsed >= timeouts.total;

  /// What is left of the budget, never negative.
  Duration remaining(PushWakeTimeouts timeouts) {
    final left = timeouts.total - _clock.elapsed;
    return left.isNegative ? Duration.zero : left;
  }

  /// How long an avatar read may take now: at most
  /// [PushWakeTimeouts.avatars], ending [pushWakeAnswerMargin] before the
  /// advertised generic notification, and leaving the reserve and its margin.
  /// Zero or less skips the read, so from the margin before the advertised
  /// generic notification onward no pass reads avatars: the real timer may
  /// fire a little after it.
  Duration avatarTime(PushWakeTimeouts timeouts) {
    final elapsed = _clock.elapsed;
    var left = timeouts.avatars;
    Duration lower(Duration other) => other < left ? other : left;
    // No reserve (a single wake) needs no margin for one.
    left = lower(
      timeouts.reserve == Duration.zero
          ? timeouts.total - elapsed
          : timeouts.total - elapsed - timeouts.reserve - pushWakeAnswerMargin,
    );
    final generic = timeouts.untilGeneric;
    if (generic != null) {
      left = lower(generic - elapsed - pushWakeAnswerMargin);
    }
    return left;
  }
}

Future<void> _resolveCommunity(
  Community community, {
  required _WakeRun run,
  required ShownMessageStore store,
  required RelayHttpQueryClient client,
  required Future<Map<String, String>> Function(Community community)?
  relayHeaders,
  required Future<String?> Function(Community community)? relayMetadataKey,
  required PushWakeAvatars? avatars,
  required PushWakeTimeouts timeouts,
  required DateTime Function() clock,
  required bool claimOnly,
  required PushWakeWithheld? withheld,
  required PushWakeOffload? offload,
}) async {
  final nsec = community.nsec!;
  final mine = (community.pubkey ?? pubkeyFromNsec(nsec))?.toLowerCase();
  if (mine == null) throw StateError('Community has no usable key');
  final subscriptions = community.pushSubscriptionState.authoritative;
  final config = RelayConfig(baseUrl: community.relayUrl, nsec: nsec);
  final url = Uri.parse(config.baseUrl).resolve('/query');
  // Organization relays refuse a request without the account's federated
  // identity header, so it is read once for the wake, under its deadline.
  final extraHeaders = await relayHeaders?.call(community) ?? const {};

  Future<List<NostrEvent>> query(
    List<Map<String, dynamic>> filters, {
    required Duration timeout,
  }) async {
    // Whatever a request is allowed, it ends with the wake: once the budget
    // is spent, or the run is called off, nothing is sent.
    final left = run.remaining(timeouts);
    if (run.expired(timeouts) || left == Duration.zero) {
      throw TimeoutException('The wake has ended');
    }
    final body = utf8.encode(jsonEncode(filters));
    final request = http.Request('POST', url)
      ..headers.addAll({
        'Authorization': buildNip98AuthHeader(
          method: 'POST',
          url: url.toString(),
          bodyBytes: body,
          nsec: nsec,
          pubkey: mine,
        ),
        'Content-Type': 'application/json',
        'Accept-Encoding': 'gzip',
        ...extraHeaders,
      })
      ..bodyBytes = body;
    // An untrusted relay can't make the wake buffer or inflate more than the
    // cap, however small its compressed answer is.
    final response = await client.sendBounded(
      request,
      maxBytes: pushWakeMaxResponseBytes,
      timeout: timeout < left ? timeout : left,
      call: RelayCall.query,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw RelayException(response.statusCode, '');
    }
    // An answer to a run that was called off meanwhile is dropped as it
    // is, so nothing is spent on parsing it.
    if (run.cancelled) throw TimeoutException('The wake has ended');
    final parse = _parseResponse(
      response.bodyBytes,
      response.headers['content-type'],
    );
    final events = offload == null ? parse() : await offload(parse);
    // A relay answers each filter's `limit` at most. More is not a relay to
    // spend signature checks on.
    if (events.length > filters.fold(0, (n, f) => n + (f['limit'] as int))) {
      throw const FormatException('Relay returned more events than asked');
    }
    return events;
  }

  final newest = await store.newestShown(community.id);
  final now = clock();
  // A community without a record has no history to bound the fetch, and the
  // message that caused this wake is recent, so look back one reorder window
  // only. Enrolling starts the record at the time push was set up, so a wake
  // that comes long after still reaches back towards it, but no further than
  // the relay keeps a wake deliverable: the message that caused a wake is
  // never older than that, and only a shown message moves the record, so a
  // community whose messages never notify would otherwise read everything
  // since enrollment on every wake.
  final from = switch (newest) {
    null => now,
    (at: final at, baseline: false) => at,
    (at: final at, baseline: true) =>
      at.isAfter(now.subtract(pushWakeDeliveryWindow))
          ? at
          : now.subtract(pushWakeDeliveryWindow),
  };
  final since =
      from.millisecondsSinceEpoch ~/ 1000 - shownMessageReorderWindow.inSeconds;
  // Reads every subscription's messages since [since], newest first, a page
  // at a time. A relay answers a filter's newest `limit` events, so when
  // messages that can't notify (already shown, muted, or my own) fill a page,
  // an eligible one may sit behind them: a subscription whose page came back
  // full is read again below the oldest event it returned.
  Future<({List<NostrEvent> events, bool complete})> fetchMessages() async {
    final found = <String, NostrEvent>{};
    // The newest second each subscription still has to read, once a page of
    // it has filled. Subscriptions that came back short are done.
    final until = <int, int?>{
      for (var i = 0; i < subscriptions.length; i++) i: null,
    };
    var limit = pushWakeMessagePageSize;
    var pages = 0;
    var complete = true;
    while (until.isNotEmpty) {
      if (pages == pushWakeMaxMessagePages) {
        return (events: found.values.toList(), complete: false);
      }
      final List<NostrEvent> page;
      try {
        page = await query([
          for (final MapEntry(key: i, value: latest) in until.entries)
            {
              ...subscriptions[i].filter.toJson(),
              'since': since,
              'until': ?latest,
              'limit': limit,
              // A wake is for a message that has just arrived, which a lagging
              // replica may not have yet.
              'consistency': 'strong',
            },
        ], timeout: timeouts.request);
      } on Object catch (error) {
        // A page too big to take is asked for again with half the events.
        if (error is RelayResponseTooLarge && limit > 1) {
          limit ~/= 2;
          continue;
        }
        // The first page failing is the community failing. A later one only
        // leaves it unfinished, and the newest messages it did read still
        // show.
        if (pages == 0) rethrow;
        return (events: found.values.toList(), complete: false);
      }
      pages++;
      for (final event in page) {
        found[event.id] = event;
      }
      for (final i in until.keys.toList()) {
        // A subscription's page is what the relay answered for its filter:
        // the events at or below its `until` that match it. Events another
        // filter brought back can match it too (a DM that mentions me), but
        // they say nothing about where its own page ended.
        final latest = until[i];
        final filter = subscriptions[i].filter;
        final times = {
          for (final event in page)
            if (pushFilterMatches(filter, event) &&
                (latest == null || event.createdAt <= latest))
              event.id: event.createdAt,
        }.values.toList()..sort((a, b) => b.compareTo(a));
        if (times.length < limit) {
          until.remove(i);
          continue;
        }
        // `until` includes its second, so the next page starts at the oldest
        // second this one reached, and events found twice are kept once.
        final next = times[limit - 1];
        // A whole page inside one second: the next would repeat it, so the
        // subscription stops here, unfinished.
        if (next == latest) {
          until.remove(i);
          complete = false;
          continue;
        }
        until[i] = next;
      }
    }
    return (events: found.values.toList(), complete: complete);
  }

  // The relay's metadata key is read alongside the message fetch, and the
  // names step uses it only if it has arrived by then: it never waits for it.
  // A read that fails or hasn't finished means no key, so the channel title
  // falls back and the sender names don't depend on it.
  String? relayKey;
  if (relayMetadataKey != null) {
    unawaited(
      Future.sync(() => relayMetadataKey(community)).then<void>(
        (key) => relayKey = key?.toLowerCase(),
        onError: (Object _) {},
      ),
    );
  }
  final fetch = await fetchMessages();
  // A run called off while the relay answered records none of the answer,
  // so no signature in it is checked.
  if (run.cancelled) throw TimeoutException('The wake has ended');
  final select = _selectMessages(fetch.events, subscriptions, mine);
  final selected = offload == null ? select() : await offload(select);
  // Called off while the signatures were checked: nothing is recorded, and
  // the community is not read, even when nothing in the answer would have
  // been recorded.
  if (run.cancelled) throw TimeoutException('The wake has ended');

  if (run.closed) return;
  final work = () async {
    // Claim first, so a message already shown costs no further requests: the
    // fetch overlaps the last shown messages by the reorder window, so most
    // wakes see messages they have already shown.
    final claimed = run.claimed[community.id] = <PushWakeNotification>[];
    final senders = <String, String>{};
    var complete = fetch.complete;
    for (final (:event, :category) in selected) {
      // Stop at the deadline. Messages not yet claimed stay unclaimed, so the
      // next wake gets them, and the ones already claimed are still returned.
      if (run.expired(timeouts)) {
        complete = false;
        break;
      }
      final createdAt = _createdAt(event);
      // A claim that fails (storage full, say) ends this community's run.
      // The messages claimed before it are returned, since they are already
      // recorded as shown, and the community is reported as incomplete.
      final bool won;
      run.claiming[community.id] = event;
      try {
        won = await store.claim(community.id, event.id, createdAt);
      } on Object {
        complete = false;
        break;
      } finally {
        // Nothing awaits between here and adding the message to `claimed`,
        // so a claim the wake has stopped waiting for is still counted.
        run.claiming.remove(community.id);
      }
      // A claim-only run returns nothing, so with no notification to name
      // the steps below ask the relay for nothing more.
      if (!won || claimOnly) continue;
      // A message the user dismissed with the generic notification, or
      // that the app was showing when it took one over, is recorded like
      // any other, and not returned.
      if (withheld?.covers(community.id, createdAt) ?? false) continue;
      final body = notificationBody(event.content);
      // A message with no text (only markup) has nothing to show, but it is
      // recorded so it is not looked at again.
      if (body.isEmpty) continue;
      final channelId = event.channelId!;
      final sender = senders[event.id] = event.pubkey.toLowerCase();
      claimed.add(
        PushWakeNotification(
          eventId: event.id,
          // Set now, so a wake cut short before naming still keys the sender.
          sender: sender,
          createdAt: createdAt,
          title: shortPubkey(event.pubkey),
          body: body,
          conversationId: '${community.id}:$channelId',
          category: category,
          target: PushWakeTarget(
            communityId: community.id,
            channelId: channelId,
            eventId: event.id,
            // A reply opens its direct parent's thread, as the in-app inbox
            // does, and a broadcast reply is a top-level message.
            threadRootId: isBroadcastReply(event.tags)
                ? null
                : event.threadReference.parentId,
          ),
        ),
      );
    }
    // Names are presentation, and only the messages that will show need
    // them. A failed or slow lookup leaves a short key as the title instead of
    // hiding a message that is already recorded as shown.
    final kept = capPushWakeNotifications(claimed);
    var names = <String, String>{};
    var pictures = <String, String>{};
    var channels = <String, String>{};
    final metadataBudget = timeouts.metadata < run.remaining(timeouts)
        ? timeouts.metadata
        : run.remaining(timeouts);
    if (kept.isNotEmpty && metadataBudget > Duration.zero) {
      // Only a mention shows a channel title.
      final titleKey =
          kept.any((n) => n.category != PushWakeCategory.directMessage)
          ? relayKey
          : null;
      try {
        final people = {for (final n in kept) senders[n.eventId]!}.toList();
        final channelIds = {for (final n in kept) n.target.channelId}.toList();
        // A channel's kind 39000 is signed by the relay, so its titles are
        // asked of the relay's own key only. Without that key there is
        // nobody to trust for them, and the profile lookup goes alone.
        final metadata = await query([
          {
            'kinds': [EventKind.profile],
            'authors': people,
            'limit': people.length,
          },
          if (titleKey != null)
            {
              'kinds': [39000],
              'authors': [titleKey],
              '#d': channelIds,
              'limit': channelIds.length,
            },
        ], timeout: metadataBudget);
        // A relay can't put words in a person's mouth: a profile must be
        // signed by its author. A channel's title must be signed by the
        // relay's key, whatever the relay answered the filter with.
        final verified = metadata
            .where(
              (event) =>
                  _hasValidIdAndSignature(event) &&
                  (event.kind != 39000 ||
                      event.pubkey.toLowerCase() == titleKey),
            )
            .toList();
        final profiles = _profiles(verified);
        names = {
          for (final MapEntry(:key, :value) in profiles.entries)
            if (value.name != null) key: value.name!,
        };
        pictures = {
          for (final MapEntry(:key, :value) in profiles.entries)
            if (value.picture != null) key: value.picture!,
        };
        channels = _channelNames(verified);
      } on Object {
        // Keep the fallback labels.
      }
    }
    PushWakeNotification named(PushWakeNotification n, Uint8List? avatar) =>
        n.named(
          title: names[senders[n.eventId]],
          conversationTitle: n.category == PushWakeCategory.directMessage
              ? null
              : channels[n.target.channelId],
          sender: senders[n.eventId],
          avatar: avatar,
        );
    // The names are recorded, and the community counts as read, before the
    // avatars: a wake that ends during the read returns them with letters,
    // and reports the community complete.
    run.claimed[community.id] = [for (final n in kept) named(n, null)];
    if (complete) run.done.add(community.id);
    // Avatars are only read from the cache, newest sender first, and for at
    // most [PushWakeTimeouts.avatars], so a picture never holds a
    // notification up.
    Map<String, Uint8List>? thumbnails;
    final left = run.avatarTime(timeouts);
    if (avatars != null &&
        pictures.isNotEmpty &&
        !run.expired(timeouts) &&
        left > Duration.zero) {
      thumbnails =
          await cachedPushAvatars(
                pictures: {
                  for (final n in kept)
                    senders[n.eventId]!: ?pictures[senders[n.eventId]],
                },
                avatars: avatars,
                community: community,
              )
              .then<Map<String, Uint8List>?>((c) => c)
              .timeout(left, onTimeout: () => null);
    }
    // A wake that already ended has returned the names recorded above.
    if (run.closed) return;
    run.notifications.addAll([
      for (final n in kept) named(n, thumbnails?[senders[n.eventId]]),
    ]);
    run.claimed.remove(community.id);
  }();
  // The wake waits for this without its error, which reaches the community's
  // own handler through the await below, so one community can't discard the
  // others' notifications.
  run.claims.add(work.then((_) {}, onError: (Object _) {}));
  await work;
}

DateTime _createdAt(NostrEvent event) =>
    DateTime.fromMillisecondsSinceEpoch(event.createdAt * 1000, isUtc: true);

// The two steps below are built here, each in a scope that holds its
// arguments and nothing else. A closure made inside [_resolveCommunity]
// would carry that function's variables with it, among them the client and
// the store, which can't be sent to another isolate.

/// Inflates and parses a relay's answer to a query, within
/// [pushWakeMaxResponseBytes].
List<NostrEvent> Function() _parseResponse(
  Uint8List bytes,
  String? contentType,
) =>
    () => parseRelayQueryEvents(
      bytes,
      contentType,
      maxInflatedBytes: pushWakeMaxResponseBytes,
    );

/// Chooses the fetched [events] a wake notifies for: not sent by [mine],
/// selected by one of [subscriptions], in a channel, and carrying a valid id
/// and signature. They come oldest first, the order they are claimed in.
List<({NostrEvent event, PushWakeCategory category})> Function()
_selectMessages(
  List<NostrEvent> events,
  List<BuzzPushSubscription> subscriptions,
  String mine,
) => () {
  final selected = <({NostrEvent event, PushWakeCategory category})>[];
  for (final event in events) {
    if (event.pubkey.toLowerCase() == mine) continue;
    final matching = [
      for (final subscription in subscriptions)
        if (pushSubscriptionMatches(subscription, event)) subscription,
    ];
    // Verify last, so events this wake discards cost no signature check.
    if (matching.isEmpty ||
        event.channelId == null ||
        !_hasValidIdAndSignature(event)) {
      continue;
    }
    selected.add((
      event: event,
      category: matching.any((s) => s.filter.hTags != null)
          ? PushWakeCategory.directMessage
          : PushWakeCategory.mention,
    ));
  }
  // Claim oldest first. Each claim can advance the store's watermark, and a
  // claim below the watermark's reorder window is rejected, so claiming a
  // newer message first would reject older unshown ones fetched in the same
  // wake.
  selected.sort(
    (a, b) => a.event.createdAt != b.event.createdAt
        ? a.event.createdAt.compareTo(b.event.createdAt)
        : a.event.id.compareTo(b.event.id),
  );
  return selected;
};

bool _hasValidIdAndSignature(NostrEvent event) {
  try {
    final signed = nostr.Event.fromMap(event.toJson(), verify: false);
    return signed.getEventId() == event.id &&
        verifySchnorrHex(
          publicKey: event.pubkey,
          messageHex: event.id,
          signature: event.sig,
        );
  } on Object {
    return false;
  }
}

/// The name and picture each author's newest profile (kind 0) gives, by
/// pubkey. Both are untrusted text: the name is capped, and the picture is
/// only a key into the avatar cache.
Map<String, ({String? name, String? picture})> _profiles(
  List<NostrEvent> events,
) {
  final newest = <String, NostrEvent>{};
  for (final event in events) {
    if (event.kind != EventKind.profile) continue;
    final existing = newest[event.pubkey.toLowerCase()];
    if (existing == null || event.createdAt > existing.createdAt) {
      newest[event.pubkey.toLowerCase()] = event;
    }
  }
  final profiles = <String, ({String? name, String? picture})>{};
  for (final MapEntry(:key, :value) in newest.entries) {
    try {
      final meta = jsonDecode(value.content);
      if (meta is! Map) continue;
      final name = (meta['display_name'] ?? meta['name'])?.toString().trim();
      final picture = meta['picture'];
      profiles[key] = (
        name: name == null || name.isEmpty
            ? null
            : name.length > 100
            ? name.substring(0, 100)
            : name,
        picture: picture is String && picture.trim().isNotEmpty
            ? picture
            : null,
      );
    } on FormatException {
      continue;
    }
  }
  return profiles;
}

Map<String, String> _channelNames(List<NostrEvent> events) {
  final names = <String, String>{};
  for (final event in events) {
    if (event.kind != 39000) continue;
    final id = event.getTagValue('d');
    final name = event.getTagValue('name')?.trim();
    if (id == null || name == null || name.isEmpty) continue;
    final label = name.length > 100 ? name.substring(0, 100) : name;
    names[id] = label.startsWith('#') ? label : '#$label';
  }
  return names;
}
