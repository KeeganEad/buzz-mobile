part of 'push_wake_resolver.dart';

/// The optional group mention stage of a push wake (see [PushWakeGroups]).
///
/// The ordinary wake ([resolvePushWake]) is main's, untouched. Only once its
/// result is final and empty for the whole wake (every pass done, nothing
/// shown, nothing failed, busy or unreported) does [withPushWakeGroupMentions]
/// run this stage, under its own deadline, which ends before the native
/// handler's generic notification and leaves the runner's reserve for a
/// rerun. A wake that joins while it runs preempts it outright. Its
/// notifications are tagged [PushWakeNotification.group], so every final cap
/// keeps ordinary notifications first.

/// One wake's relay authorization. The ordinary passes fetch each
/// community's headers through [headers], exactly as without it; the group
/// stage only [reuse]s what they fetched for the same account and relay, so
/// it never starts an authorization request of its own.
class PushWakeRelayAuthorization {
  PushWakeRelayAuthorization(this._fetch);

  final Future<Map<String, String>> Function(Community community) _fetch;
  final _latest = <String, Future<Map<String, String>>>{};

  static String _key(Community community) =>
      '${community.relayUrl}\n'
      '${community.pubkey ?? pubkeyFromNsec(community.nsec)}';

  /// [community]'s headers, fetched now, as the ordinary passes fetch them.
  Future<Map<String, String>> headers(Community community) =>
      _latest[_key(community)] = _fetch(community);

  /// The headers [headers] last fetched for [community]'s account and relay,
  /// or null when it fetched none.
  Future<Map<String, String>>? reuse(Community community) =>
      _latest[_key(community)];
}

/// The most time the group stage takes. Firebase delivers a service's pushes
/// one at a time, so whatever the stage spends delays the start of the next
/// push's ordinary read; main's ordinary wake answers in about half a second,
/// and the generic notification shows at two. 600 ms holds that delay to
/// little more than one ordinary wake, well inside the generic instant, and
/// fits a warm stage's two round trips (notices beside the remembered
/// groups' messages, then rosters) on a relay answering in 250 ms.
const pushWakeGroupStageMax = Duration(milliseconds: 600);

/// How long the group stage may take with [left] of the run's budget: at
/// most [pushWakeGroupStageMax], up to [reserve] and its
/// [pushWakeAnswerMargin] before the run's end, so a rerun keeps the time
/// main gives it, even after the generic notification, and, while the generic notification
/// is still to come ([untilGeneric]), ending [pushWakeAnswerMargin] before
/// it. Zero or less skips the stage.
Duration pushWakeGroupStageBudget({
  required Duration left,
  Duration? untilGeneric,
  Duration reserve = Duration.zero,
}) {
  // As the avatar read does: a reserve keeps its answer margin too.
  var budget = reserve == Duration.zero
      ? left
      : left - reserve - pushWakeAnswerMargin;
  if (pushWakeGroupStageMax < budget) budget = pushWakeGroupStageMax;
  if (untilGeneric != null && untilGeneric > Duration.zero) {
    final beforeGeneric = untilGeneric - pushWakeAnswerMargin;
    if (beforeGeneric < budget) budget = beforeGeneric;
  }
  return budget.isNegative ? Duration.zero : budget;
}

/// [ordinary] with the group stage's notifications added, when [ordinary] is
/// final and empty and [budget] leaves time; otherwise [ordinary] as it is.
/// [stage] runs within [budget] and stops when [preempted] completes. What it
/// claimed is returned even then, and a claim it stopped waiting for is
/// reported as [PushWakeResult.unreported].
Future<PushWakeResult> withPushWakeGroupMentions(
  PushWakeResult ordinary, {
  required PushWakeGroupStage? stage,
  required Duration budget,
  Future<void>? preempted,
}) async {
  if (stage == null ||
      budget <= Duration.zero ||
      ordinary.notifications.isNotEmpty ||
      ordinary.incomplete ||
      ordinary.unreported ||
      ordinary.relayBusy) {
    return ordinary;
  }
  final PushWakeResult found;
  try {
    found = await stage(budget, preempted);
  } on Object {
    return ordinary;
  }
  return PushWakeResult(
    notifications: capPushWakeNotifications([
      ...ordinary.notifications,
      ...found.notifications,
    ]),
    failedCommunityIds: ordinary.failedCommunityIds,
    interrupted: ordinary.interrupted,
    unreported: ordinary.unreported || found.unreported,
    relayBusy: ordinary.relayBusy,
  );
}

/// Runs the group stage within its budget, stopping when the future, if any,
/// completes. See [findPushWakeGroupMentions].
typedef PushWakeGroupStage =
    Future<PushWakeResult> Function(Duration budget, Future<void>? preempted);

/// Longest one group stage request may take, the names lookup included.
const pushWakeGroupRequest = Duration(seconds: 3);

/// The group mentions of the configured communities whose relays offer them
/// ([relayGroupMentions]) and publish their key ([relayMetadataKey]), read,
/// judged, claimed and named within [budget], stopping at [preempted]. Each
/// community's reads are its own requests:
/// 1. the viewer's join and leave notices, those since the last read less the
///    reorder window when its groups are remembered;
/// 2. its groups' metadata with each mention lease's `#g` messages from the
///    group start (see [ShownMessageStore.groupProgress]), paged;
/// 3. the named groups' metadata and rosters, for messages neither shown nor
///    judged before.
/// A read that fails or runs out of time finds nothing. What a community
/// learns (its groups, messages judged quiet, or unknown for a retry) is kept
/// beside its shown-message record.
Future<PushWakeResult> findPushWakeGroupMentions({
  required ShownMessageStore store,
  Future<List<Community>> Function()? loadCommunities,
  http.Client? httpClient,
  Future<Map<String, String>>? Function(Community community)? relayHeaders,
  Future<String?> Function(Community community)? relayMetadataKey,
  Future<bool> Function(Community community)? relayGroupMentions,
  Future<bool> Function()? offered,
  PushWakeAvatars? avatars,
  required Duration budget,
  Future<void>? preempted,
  Duration request = pushWakeGroupRequest,
  Duration metadata = const Duration(milliseconds: 1500),
  Duration avatarTime = const Duration(milliseconds: 300),
  DateTime Function()? now,
}) async {
  if (relayGroupMentions == null || relayMetadataKey == null) {
    return const PushWakeResult(notifications: []);
  }
  final clock = Stopwatch()..start();
  final stop = Completer<void>();
  final timer = Timer(budget, () {
    if (!stop.isCompleted) stop.complete();
  });
  unawaited(
    preempted?.then((_) {
      if (!stop.isCompleted) stop.complete();
    }),
  );
  final stage = _GroupStage(
    clock: clock,
    budget: budget,
    stop: stop,
    request: request,
    metadata: metadata,
    avatarTime: avatarTime,
    now: now ?? DateTime.now,
  );
  final client = RelayHttpQueryClient(client: httpClient);
  try {
    // First, whether any relay offers group mentions, from what enrollment
    // recorded: when none does, the stage does nothing at all, reading no
    // community, store or authorization. Asked inside the stage's budget and
    // preemption, so a read that stalls never holds a joining wake.
    if (offered != null) {
      final any = await stage.before(Future.sync(offered));
      if (any != true) return const PushWakeResult(notifications: []);
    }
    final communities = await stage.before(
      (loadCommunities ?? CommunityStorage().loadAll)(),
    );
    if (communities == null) return const PushWakeResult(notifications: []);
    final tasks = [
      for (final community in communities)
        if (community.pushNotificationsEnabled &&
            (community.nsec?.isNotEmpty ?? false) &&
            community.pushSubscriptionState.authoritative.isNotEmpty)
          _groupCommunity(
            community,
            stage: stage,
            store: store,
            client: client,
            relayHeaders: relayHeaders,
            relayMetadataKey: relayMetadataKey,
            relayGroupMentions: relayGroupMentions,
            avatars: avatars,
          ).catchError((Object _) {}),
    ];
    await Future.any([Future.wait(tasks), stop.future]);
    return PushWakeResult(
      notifications: capPushWakeNotifications(stage.found),
      // A claim still running when the stage stopped may yet record its
      // message as shown, never returned.
      unreported: stage.claiming.isNotEmpty,
    );
  } finally {
    timer.cancel();
    client.close();
  }
}

/// A group read the stage cut off for lack of its own time: the relay didn't
/// fail.
class _StageCutoff implements Exception {
  const _StageCutoff();
}

class _GroupStage {
  _GroupStage({
    required this.clock,
    required this.budget,
    required this.stop,
    required this.request,
    required this.metadata,
    required this.avatarTime,
    required this.now,
  });

  final Stopwatch clock;
  final Duration budget;
  final Completer<void> stop;
  final Duration request;
  final Duration metadata;
  final Duration avatarTime;
  final DateTime Function() now;

  /// What every community claimed and named, tagged as group notifications.
  final found = <PushWakeNotification>[];

  /// The communities with a claim running now.
  final claiming = <String>{};

  bool get stopped => stop.isCompleted;

  Duration get left {
    final time = budget - clock.elapsed;
    return time.isNegative || stopped ? Duration.zero : time;
  }

  /// [work]'s answer, or null once the stage stops first.
  Future<T?> before<T>(Future<T> work) =>
      Future.any<T?>([work, stop.future.then((_) => null)]);
}

Future<void> _groupCommunity(
  Community community, {
  required _GroupStage stage,
  required ShownMessageStore store,
  required RelayHttpQueryClient client,
  required Future<Map<String, String>>? Function(Community community)?
  relayHeaders,
  required Future<String?> Function(Community community) relayMetadataKey,
  required Future<bool> Function(Community community) relayGroupMentions,
  required PushWakeAvatars? avatars,
}) async {
  final nsec = community.nsec!;
  final mine = (community.pubkey ?? pubkeyFromNsec(nsec))?.toLowerCase();
  if (mine == null) return;
  final leases = [
    for (final subscription in community.pushSubscriptionState.authoritative)
      if (pushWakeIsMentionLease(subscription, mine)) subscription,
  ];
  if (leases.isEmpty) return;
  // The capability and the key first, from the same record: a relay that
  // doesn't offer group mentions, or publishes no key to trust its group
  // state by, costs no store read and no authorization.
  final offer = await stage.before(
    Future.wait<Object?>([
      Future.sync(() => relayGroupMentions(community)),
      Future.sync(() => relayMetadataKey(community)),
    ]),
  );
  if (offer == null || offer[0] != true) return;
  final key = (offer[1] as String?)?.toLowerCase();
  if (key == null) return;
  // The authorization this wake's ordinary pass already fetched for the same
  // account and relay; without one, nothing is asked for.
  final Future<Map<String, String>> headers;
  if (relayHeaders == null) {
    headers = Future.value(const <String, String>{});
  } else if (relayHeaders(community) case final reused?) {
    headers = reused;
  } else {
    return;
  }
  // Then what it remembers and where its reads start, at once.
  final setup = await stage.before(
    Future.wait<Object?>([
      headers,
      store.readGroupMemory(community.id).catchError((Object _) => null),
      store.groupProgress(community.id),
    ]),
  );
  if (setup == null) return;
  final authority = PushWakeGroupAuthority(key, _hasValidIdAndSignature);
  final extraHeaders = setup[0] as Map<String, String>;
  final rememberedRaw = setup[1] as String?;
  final progress = setup[2] as ShownGroupProgress;
  final url = Uri.parse(
    RelayConfig(baseUrl: community.relayUrl, nsec: nsec).baseUrl,
  ).resolve('/query');

  Future<List<NostrEvent>> query(
    List<Map<String, dynamic>> filters, {
    Duration? timeout,
  }) async {
    final left = stage.left;
    if (left == Duration.zero) throw const _StageCutoff();
    final limit = timeout ?? stage.request;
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
    // Cut to the stage's own time, a timeout is the stage's, not the relay's.
    final cutoff = left < limit;
    final http.Response response;
    try {
      response = await client.sendBounded(
        request,
        maxBytes: pushWakeMaxResponseBytes,
        timeout: cutoff ? left : limit,
        call: RelayCall.query,
      );
    } on TimeoutException {
      if (cutoff) throw const _StageCutoff();
      rethrow;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw RelayException(response.statusCode, '');
    }
    final events = parseRelayQueryEvents(
      response.bodyBytes,
      response.headers['content-type'],
      maxInflatedBytes: pushWakeMaxResponseBytes,
    );
    if (events.length > filters.fold(0, (n, f) => n + (f['limit'] as int))) {
      throw const FormatException('Relay returned more events than asked');
    }
    return events;
  }

  final now = stage.now();
  int seconds(DateTime at) => at.millisecondsSinceEpoch ~/ 1000;
  final nowSeconds = seconds(now);
  final window = shownMessageReorderWindow.inSeconds;
  var memory = PushWakeGroupMemory.read(
    rememberedRaw,
    viewer: mine,
    key: key,
    now: nowSeconds,
  );
  // Saved after each step that succeeds, so a later step that fails keeps
  // the progress, and never over a record another wake wrote since: each
  // save writes the next revision, only over the exact revision this wake
  // last read or wrote, compared under the store's write lock. A timestamp
  // can't tell two saves in one second apart; a revision can.
  var revision = pushWakeGroupMemoryRevision(rememberedRaw);
  var saving = Future<void>.value();
  Future<void> remember() => saving = saving.then((_) async {
    final next = revision + 1;
    var replaced = false;
    await store
        .writeGroupMemory(
          community.id,
          memory.toJson(nowSeconds, revision: next),
          replaces: (raw) =>
              replaced = pushWakeGroupMemoryRevision(raw) == revision,
        )
        .catchError((Object _) {});
    // Once another wake's save lands, this one's are all refused.
    if (replaced) revision = next;
  });

  // One rule for where group reads start: at the oldest message not yet
  // resolved, which the scan's progress holds (less the reorder window), and
  // never earlier than the relay keeps a wake deliverable, nor than the time
  // push was last set up or turned back on. No shown message moves it, not
  // even the newest group mention, so a message waiting its retry, or left
  // unread by a read that stopped early, is read again.
  final since = [
    seconds(now.subtract(pushWakeDeliveryWindow)),
    if (progress.floor case final floor?) seconds(floor),
    if (memory.scannedTo case final scanned?) scanned - window,
  ].reduce(max);

  // Whether every read of group messages reached [since]. One that stopped
  // early (a later page failed, or the page cap) left older messages unread,
  // so the scan keeps the boundary it had.
  final scannedBefore = memory.scannedTo;
  var readToSince = true;
  Future<List<NostrEvent>> messagesNaming(PushWakeGroups groups) async {
    final read = await _readGroupMessages(
      query,
      since: since,
      sources: [
        for (final lease in leases)
          (
            query: pushWakeGroupQuery(lease, groups),
            matches: (NostrEvent event) =>
                pushWakeGroupQueryMatches(lease, event, groups),
          ),
      ],
      // Which of the groups are mentionable now.
      firstPage: [pushWakeGroupMetadataFilter(groups)],
    );
    if (!read.finished) readToSince = false;
    return read.events;
  }

  // The notices since the last read, less the reorder window, and, when the
  // viewer's groups are remembered, those groups' messages at the same time:
  // no round trip waits on another. A group joined since is read after.
  final known = PushWakeGroups(joined: memory.joined);
  final noticesRead = query([
    pushWakeGroupNoticeFilter(
      mine,
      since: memory.asOf == null ? null : memory.asOf! - window,
    ),
  ]);
  final knownRead = known.hasCandidates
      ? messagesNaming(known)
      : Future.value(const <NostrEvent>[]);
  // The rosters the last wake needed and couldn't read in time, beside the
  // first reads, so a slow relay doesn't need a round trip more than the
  // stage has. Membership is still judged from what this read returns.
  final pendingGroups = memory.pending;
  final Future<List<NostrEvent>>? pendingRead = pendingGroups.isEmpty
      ? null
      : query(pushWakeGroupReachFilters(pendingGroups));
  unawaited(pendingRead?.then((_) {}, onError: (Object _) {}));
  final first = await Future.wait([noticesRead, knownRead]);
  final joined = pushWakeGroupsFromNotices(
    first[0],
    authority,
    known: memory.joined,
  );
  memory = memory.copyWith(asOf: nowSeconds, joined: joined.joined);
  // Saved now, before any read that may not finish in time, so the next
  // wake reads only the notices since.
  await stage.before(remember());
  final fresh = PushWakeGroups(
    joined: {
      for (final MapEntry(:key, :value) in joined.joined.entries)
        if (!known.joined.containsKey(key)) key: value,
    },
  );
  final fetched = [
    for (final event in first[1])
      // Still the viewer's groups: one it left since counts for nothing.
      if (event.kind == 39000 || joined.names(event)) event,
    if (fresh.hasCandidates) ...await messagesNaming(fresh),
  ];
  if (!joined.hasCandidates) {
    memory = memory.copyWith(scannedTo: nowSeconds);
    return remember();
  }
  final groups = joined.withMetadata(fetched, authority);
  final described = pushWakeDescribedGroups(fetched, authority);
  // Whether [event] names a group the viewer was in, whose metadata the answer
  // left out: whether it is mentionable is unknown, so it is unresolved.
  bool undescribed(NostrEvent event) => event.tags.any(
    (tag) =>
        tag.length >= 2 &&
        tag[0] == 'g' &&
        (joined.joined[tag[1]] ?? 1 << 62) <= event.createdAt &&
        !described.contains(tag[1]),
  );
  final candidates =
      <({NostrEvent event, List<BuzzPushSubscription> leases})>[];
  // Messages waiting their retry after a failed roster read: not read again
  // yet, but not judged either, so the scan holds at them.
  final deferred = <NostrEvent>[];
  for (final event in fetched) {
    if (event.pubkey.toLowerCase() == mine || event.channelId == null) {
      continue;
    }
    // A message an ordinary lease selects is the ordinary wake's to show.
    if (community.pushSubscriptionState.authoritative.any(
      (subscription) => pushFilterMatches(subscription.filter, event),
    )) {
      continue;
    }
    // Judged already: no rosters read again for it.
    if (!memory.undecided(event.id, nowSeconds)) {
      if (!memory.quiet.containsKey(event.id)) deferred.add(event);
      continue;
    }
    final matching = [
      for (final lease in leases)
        if (pushWakeGroupMatches(lease, event, groups)) lease,
    ];
    if (!_hasValidIdAndSignature(event)) continue;
    if (matching.isEmpty) {
      // Not rejected on missing metadata: it holds the scan until a read
      // that has the metadata judges it.
      if (undescribed(event) &&
          leases.any((lease) => pushWakeGroupLeaseSelects(lease, event))) {
        deferred.add(event);
      }
      continue;
    }
    // A message already shown needs no rosters read again.
    final shown = await stage.before(
      store
          .isShown(
            community.id,
            event.id,
            DateTime.fromMillisecondsSinceEpoch(
              event.createdAt * 1000,
              isUtc: true,
            ),
          )
          .catchError((Object _) => false),
    );
    if (shown == null) return;
    if (shown) continue;
    candidates.add((event: event, leases: matching));
  }
  // The scan holds at its oldest message still to judge, a deferred one
  // included, so a wake that stops before judging it, or a later one before
  // its retry, reads it again.
  // Only as far as the reads reached: past the old boundary only when they
  // read back to [since].
  int? scannedTo(Iterable<NostrEvent> unjudged) {
    final judged = [
      ...unjudged,
      ...deferred,
    ].map((e) => e.createdAt).fold(nowSeconds, min);
    if (readToSince) return judged;
    return scannedBefore == null ? null : min(judged, scannedBefore);
  }

  memory = memory.copyWith(
    scannedTo: scannedTo([for (final c in candidates) c.event]),
  );
  await stage.before(remember());
  if (candidates.isEmpty) {
    if (memory.pending.isNotEmpty) {
      memory = memory.copyWith(pending: const {});
      await stage.before(remember());
    }
    return;
  }

  // Who each message reaches, from the named groups' newest metadata and
  // rosters, read once: the read started beside the first ones when it
  // covers them all. A read that fails waits its retry for each message.
  final needed = pushWakeMentionedGroups([for (final c in candidates) c.event]);
  final List<NostrEvent> records;
  try {
    records = await (pendingRead != null && pendingGroups.containsAll(needed)
        ? pendingRead
        : query(pushWakeGroupReachFilters(needed)));
  } on Object catch (error) {
    // Cut off by the stage's own time, or stopped: nothing failed, so the
    // next wake tries again at once, reading these rosters beside its first
    // reads. Only a failed read waits its retry.
    if (error is _StageCutoff || stage.stopped) {
      memory = memory.copyWith(pending: needed);
      await remember();
      return;
    }
    memory = memory.copyWith(
      unknown: {
        ...memory.unknown,
        for (final c in candidates)
          c.event.id: nowSeconds + pushWakeUnknownRetry.inSeconds,
      },
    );
    await remember();
    return;
  }
  final reach = pushWakeGroupReach(records, authority);
  final notify = <NostrEvent>[];
  final retried = <NostrEvent>[];
  final quiet = {...memory.quiet};
  final unknown = {...memory.unknown};
  // A judged message is remembered while any read can still reach it.
  final reachable = nowSeconds + pushWakeDeliveryWindow.inSeconds + window;
  for (final (:event, :leases) in candidates) {
    final verdicts = {
      for (final lease in leases)
        pushWakeGroupVerdict(lease, event, groups, reach, mine: mine),
    };
    if (verdicts.contains(PushWakeGroupVerdict.notify)) {
      notify.add(event);
    } else if (verdicts.contains(PushWakeGroupVerdict.unknown)) {
      unknown[event.id] = nowSeconds + pushWakeUnknownRetry.inSeconds;
      retried.add(event);
    } else {
      quiet[event.id] = reachable;
    }
  }
  // Every candidate is judged: to notify, it is claimed below, or left to a
  // later wake if the claim doesn't happen; quiet and unknown are remembered,
  // and the scan holds at an unknown one until its retry judges it.
  memory = memory.copyWith(
    quiet: quiet,
    unknown: unknown,
    scannedTo: scannedTo([...notify, ...retried]),
    pending: const {},
  );
  await stage.before(remember());

  // Claimed oldest first, as the ordinary wake claims, while the stage runs.
  notify.sort(
    (a, b) => a.createdAt != b.createdAt
        ? a.createdAt.compareTo(b.createdAt)
        : a.id.compareTo(b.id),
  );
  final claimed = <PushWakeNotification>[];
  final senders = <String, String>{};
  for (final event in notify) {
    if (stage.stopped) break;
    final createdAt = DateTime.fromMillisecondsSinceEpoch(
      event.createdAt * 1000,
      isUtc: true,
    );
    stage.claiming.add(community.id);
    final bool? won;
    try {
      won = await stage.before(
        store.claim(
          community.id,
          event.id,
          createdAt,
          // In the group mentions' own record: no ordinary lease selects it
          // (see above).
          groupMention: true,
        ),
      );
    } on Object {
      stage.claiming.remove(community.id);
      break;
    }
    // A claim the stage stopped waiting for stays counted as claiming, so the
    // wake reports it as unreported.
    if (won == null) return;
    stage.claiming.remove(community.id);
    if (!won) continue;
    final body = notificationBody(event.content);
    if (body.isEmpty) continue;
    final channelId = event.channelId!;
    final sender = senders[event.id] = event.pubkey.toLowerCase();
    final notification = PushWakeNotification(
      eventId: event.id,
      sender: sender,
      createdAt: createdAt,
      title: shortPubkey(event.pubkey),
      body: body,
      conversationId: '${community.id}:$channelId',
      category: PushWakeCategory.mention,
      target: PushWakeTarget(
        communityId: community.id,
        channelId: channelId,
        eventId: event.id,
        threadRootId: isBroadcastReply(event.tags)
            ? null
            : event.threadReference.parentId,
      ),
      group: true,
    );
    claimed.add(notification);
    // Recorded as shown, so it is returned whatever happens next, named by
    // its short key until the names arrive.
    stage.found.add(notification);
  }
  if (claimed.isEmpty) return;

  // The names of what it claimed, within what is left of the stage.
  final metadataBudget = stage.metadata < stage.left
      ? stage.metadata
      : stage.left;
  if (metadataBudget == Duration.zero) return;
  var names = <String, String>{};
  var pictures = <String, String>{};
  var channels = <String, String>{};
  try {
    final people = {for (final n in claimed) senders[n.eventId]!}.toList();
    final channelIds = {for (final n in claimed) n.target.channelId}.toList();
    final metadataEvents = await stage.before(
      query([
        {
          'kinds': [EventKind.profile],
          'authors': people,
          'limit': people.length,
        },
        {
          'kinds': [39000],
          'authors': [key],
          '#d': channelIds,
          'limit': channelIds.length,
        },
      ], timeout: metadataBudget),
    );
    if (metadataEvents == null) return;
    final verified = metadataEvents
        .where(
          (event) =>
              _hasValidIdAndSignature(event) &&
              (event.kind != 39000 || event.pubkey.toLowerCase() == key),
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
    return;
  }
  Map<String, Uint8List>? thumbnails;
  final avatarLeft = stage.avatarTime < stage.left
      ? stage.avatarTime
      : stage.left;
  if (avatars != null && pictures.isNotEmpty && avatarLeft > Duration.zero) {
    thumbnails =
        await cachedPushAvatars(
              pictures: {
                for (final n in claimed)
                  senders[n.eventId]!: ?pictures[senders[n.eventId]],
              },
              avatars: avatars,
              community: community,
            )
            .then<Map<String, Uint8List>?>((c) => c)
            .timeout(avatarLeft, onTimeout: () => null);
  }
  if (stage.stopped) return;
  for (final n in claimed) {
    final index = stage.found.indexOf(n);
    if (index < 0) continue;
    stage.found[index] = n.named(
      title: names[senders[n.eventId]],
      conversationTitle: channels[n.target.channelId],
      sender: senders[n.eventId],
      avatar: thumbnails?[senders[n.eventId]],
    );
  }
}

typedef _GroupSource = ({
  Map<String, dynamic> query,
  bool Function(NostrEvent event) matches,
});

/// [sources]' group messages since [since], newest first, a page at a time,
/// as the ordinary wake pages its leases, with [firstPage] on the first page
/// only. A later page that fails, or the page cap, ends the read with what it
/// has, and [finished] false: older messages since [since] are still unread.
Future<({List<NostrEvent> events, bool finished})> _readGroupMessages(
  Future<List<NostrEvent>> Function(List<Map<String, dynamic>> filters) query, {
  required int since,
  required List<_GroupSource> sources,
  List<Map<String, dynamic>> firstPage = const [],
}) async {
  final found = <String, NostrEvent>{};
  final until = <int, int?>{for (var i = 0; i < sources.length; i++) i: null};
  var limit = pushWakeMessagePageSize;
  var pages = 0;
  while (until.isNotEmpty && pages < pushWakeMaxMessagePages) {
    final List<NostrEvent> page;
    try {
      page = await query([
        for (final MapEntry(key: i, value: latest) in until.entries)
          {
            ...sources[i].query,
            'since': since,
            'until': ?latest,
            'limit': limit,
            'consistency': 'strong',
          },
        if (pages == 0) ...firstPage,
      ]);
    } on Object catch (error) {
      if (error is RelayResponseTooLarge && limit > 1) {
        limit ~/= 2;
        continue;
      }
      if (pages == 0) rethrow;
      break;
    }
    pages++;
    for (final event in page) {
      found[event.id] = event;
    }
    for (final i in until.keys.toList()) {
      final latest = until[i];
      final matches = sources[i].matches;
      final times = {
        for (final event in page)
          if (matches(event) && (latest == null || event.createdAt <= latest))
            event.id: event.createdAt,
      }.values.toList()..sort((a, b) => b.compareTo(a));
      if (times.length < limit) {
        until.remove(i);
        continue;
      }
      final next = times[limit - 1];
      if (next == latest) {
        until.remove(i);
        continue;
      }
      until[i] = next;
    }
  }
  return (events: found.values.toList(), finished: until.isEmpty);
}
