import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/push/push_avatar_cache.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:buzz/shared/push/push_wake_avatars.dart';
import 'package:buzz/shared/push/push_wake_resolver.dart';
import 'package:buzz/shared/push/push_wake_runner.dart';
import 'package:buzz/shared/push/shown_message_store.dart';
import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:uuid/uuid.dart';

/// The present, as every part of a wake journey sees it.
final pushWakeClock = DateTime.utc(2026, 11, 15, 12);

/// Communities on fake relays, and a wake that reads them as the headless
/// handler does. Only the network boundary is fake: the relays answer
/// `POST /query` over a [MockClient]. The resolver, its shown-message store
/// (real files in [directory]) and the eligibility rules are the real ones.
class PushWakeFixture {
  PushWakeFixture(this.directory);

  final Directory directory;
  final relays = <FakePushRelay>[];

  late final http.Client client = MockClient(
    (request) => relays
        .firstWhere((relay) => relay.host == request.url.host)
        .handle(request),
  );

  /// Withholds the avatar cache directory until completed, as slow storage
  /// would.
  Completer<void>? cacheHold;

  /// The caches directory the app keeps media and saved avatars in.
  Directory get caches => Directory('${directory.path}/caches');

  /// The community's avatar cache, which sits under [caches].
  Directory avatarDirectory(Community community) =>
      PushAvatarCache.directoryFor(caches, community.id, community.pubkey!);

  /// How many times a wake has opened an avatar cache.
  int cacheReads = 0;

  /// Withholds the enrollment state's answer to whether any relay offers
  /// group mentions until completed, as slow storage would. Signals
  /// [enrollmentRead] when asked.
  Completer<void>? enrollmentHold;
  final _enrollmentRead = StreamController<void>.broadcast(sync: true);

  /// Completes when the stage next asks the enrollment state.
  Future<void> get enrollmentRead => _enrollmentRead.stream.first;

  /// How many authorization requests wakes have made, for protected relays.
  int authorizationRequests = 0;

  /// One wake's authorization, as the headless handler keeps it: a protected
  /// relay's headers cost a request, and others none.
  PushWakeRelayAuthorization authorization() =>
      PushWakeRelayAuthorization((community) async {
        final relay = relays.firstWhere((r) => r.communityId == community.id);
        if (!relay.protected) return const {};
        authorizationRequests++;
        return const {FakePushRelay.identityHeader: 'assertion'};
      });

  late final avatars = PushWakeAvatars(
    cacheDirectory: (community) async {
      cacheReads++;
      await cacheHold?.future;
      return avatarDirectory(community);
    },
  );

  FakePushRelay addCommunity() {
    final relay = FakePushRelay._(relays.length);
    relays.add(relay);
    return relay;
  }

  /// A store as another isolate or process would open it: its own instance
  /// over the same files.
  ShownMessageStore openStore({DateTime? at}) =>
      DirectoryShownMessageStore(directory, now: () => at ?? pushWakeClock);

  Future<String?> _relayKey(Community community) async =>
      relays.firstWhere((r) => r.communityId == community.id).relayKey.public;

  /// As the relay advertises group mentions (NIP-11), and the phone recorded
  /// at enrollment.
  Future<bool> _groupMentions(Community community) async {
    final relay = relays.firstWhere((r) => r.communityId == community.id);
    if (relay.groupMentionsLookupStalls) await Completer<void>().future;
    return relay.groupMentions;
  }

  /// The group stage over these relays, as the headless handler wires it.
  PushWakeGroupStage groupStage({
    DateTime? at,
    ShownMessageStore? store,
    PushWakeTimeouts timeouts = const PushWakeTimeouts(),
    DateTime Function()? now,
    PushWakeRelayAuthorization? authorization,
  }) =>
      (budget, preempted) => findPushWakeGroupMentions(
        store: store ?? openStore(at: at),
        loadCommunities: () async => [for (final r in relays) r.community],
        relayHeaders: authorization?.reuse,
        relayMetadataKey: _relayKey,
        relayGroupMentions: _groupMentions,
        offered: () async {
          _enrollmentRead.add(null);
          await enrollmentHold?.future;
          return relays.any((r) => r.groupMentions);
        },
        avatars: avatars,
        httpClient: client,
        budget: budget,
        preempted: preempted,
        request: timeouts.request,
        metadata: timeouts.metadata,
        avatarTime: timeouts.avatars,
        now: now ?? () => at ?? pushWakeClock,
      );

  /// A wake at [at], [pushWakeClock] by default: main's ordinary pass, then,
  /// as the runner does once its passes found nothing, the group stage, which
  /// keeps [groupReserve] of the budget as the runner keeps its reserve.
  Future<PushWakeResult> wake({
    DateTime? at,
    ShownMessageStore? store,
    PushWakeTimeouts timeouts = const PushWakeTimeouts(),
    Future<List<Community>> Function()? loadCommunities,
    Future<String?> Function(Community community)? relayMetadataKey,
    Duration groupReserve = Duration.zero,
  }) async {
    final clock = Stopwatch()..start();
    final shown = store ?? openStore(at: at);
    final authorized = authorization();
    final ordinary = await resolvePushWake(
      store: shown,
      relayHeaders: authorized.headers,
      loadCommunities:
          loadCommunities ?? () async => [for (final r in relays) r.community],
      // By default the phone knows each relay's key, as it does once enrolled.
      relayMetadataKey: relayMetadataKey ?? _relayKey,
      avatars: avatars,
      httpClient: client,
      timeouts: timeouts,
      now: () => at ?? pushWakeClock,
    );
    final generic = timeouts.untilGeneric;
    return withPushWakeGroupMentions(
      ordinary,
      stage: groupStage(
        at: at,
        store: shown,
        timeouts: timeouts,
        authorization: authorized,
      ),
      budget: pushWakeGroupStageBudget(
        left: timeouts.total - clock.elapsed,
        untilGeneric: generic == null ? null : generic - clock.elapsed,
        reserve: groupReserve,
      ),
    );
  }

  /// A runner over these relays, as the headless handler builds it.
  PushWakeRunner runner({DateTime? at, ShownMessageStore? store}) {
    final shown = store ?? openStore(at: at);
    final authorized = authorization();
    return PushWakeRunner(
      (timeouts) => resolvePushWake(
        store: shown,
        relayHeaders: authorized.headers,
        loadCommunities: () async => [for (final r in relays) r.community],
        relayMetadataKey: _relayKey,
        avatars: avatars,
        httpClient: client,
        timeouts: timeouts,
        now: () => at ?? pushWakeClock,
      ),
      groupStage: groupStage(at: at, store: shown, authorization: authorized),
    );
  }
}

class FakeChannel {
  FakeChannel(this.id, this.name, {required this.isDm});
  final String id;
  final String name;
  final bool isDm;
}

class FakePerson {
  FakePerson(this.name) : keys = nostr.Keys.generate();
  final String name;
  final nostr.Keys keys;
  String get pubkey => keys.public;
}

class FakePushRelay {
  FakePushRelay._(this.index) : me = FakePerson('Me');

  final int index;
  final FakePerson me;

  /// The key the relay signs its channel metadata with (NIP-11 `self`).
  final nostr.Keys relayKey = nostr.Keys.generate();
  final events = <NostrEvent>[];
  final queries = <List<Map<String, dynamic>>>[];

  /// Whether the relay advertises group mentions (NIP-11
  /// `buzz-mentionable-groups`), as the phone recorded when it enrolled. Off,
  /// as on a relay that predates them, unless a journey turns it on.
  bool groupMentions = false;

  /// The phone's lookup of [groupMentions] never answers, as a record read
  /// that stalls.
  bool groupMentionsLookupStalls = false;
  final _channels = <FakeChannel>[];
  final _muted = <String>{};
  var _sequence = 0;

  /// Withholds answers until completed, as a slow relay would.
  Completer<void>? hold;

  /// Requires the account's federated identity, as an organization's relay
  /// does: a query without [identityHeader] is refused.
  bool protected = false;
  static const identityHeader = 'Nostr-Federated-Identity';

  final _held = StreamController<String>.broadcast(sync: true);

  /// Completes when a request [what] keeps waiting arrives: `hold`, `silent`,
  /// `groups` ([groupsStall]) or `profiles` ([slowProfiles]). Ask before the
  /// request can arrive.
  Future<void> held(String what) =>
      _held.stream.firstWhere((entered) => entered == what);

  /// Never answers.
  bool silent = false;

  /// Refuses connections.
  bool unreachable = false;

  /// Refuses connections once it has answered this many queries.
  int? unreachableAfter;

  /// Answers every query with this body instead of the stored events, as a
  /// hostile relay would.
  http.Response Function()? hostileResponse;

  /// Never answers queries for profiles, as a metadata lookup slower than
  /// any budget.
  bool slowProfiles = false;

  /// Answers a request that asks about groups (`#g`, `#t` or group notices)
  /// with this status, as a relay that accepts only ordinary queries, or a
  /// busy one, would.
  int? groupStatus;

  /// Answers a request for group rosters (kind 39002) with this status.
  int? rosterStatus;

  /// Answers a later page of group mentions (`#g` with `until`) with this
  /// status.
  int? laterGroupPageStatus;

  /// Never answers a request that asks about groups.
  bool groupsStall = false;

  /// Never answers a group message read (`#g`), as a slow relay wouldn't in
  /// time. Signals `groupMessages`.
  bool groupMessagesStall = false;

  /// Never answers a roster read. Signals `rosters`.
  bool rostersStall = false;

  /// How long each group request takes to answer, as on a slow link.
  Duration groupDelay = Duration.zero;

  /// Leaves group metadata out of the group message read's answer, as a
  /// relay answering from a lagging replica might.
  bool groupMetadataMissing = false;

  /// Leaves group rosters (kind 39002) out of every answer, as a relay
  /// missing one would.
  bool withoutRosters = false;

  /// Whether [filters] ask about groups rather than messages to the user.
  static bool asksAboutGroups(List<Map<String, dynamic>> filters) =>
      filters.any(
        (f) =>
            f.containsKey('#g') ||
            f.containsKey('#t') ||
            ((f['kinds'] as List?)?.contains(
                  EventKind.memberAddedNotification,
                ) ??
                false),
      );

  /// Answers every filter as if it had no `authors`, as a relay that doesn't
  /// honour them would.
  bool ignoresAuthors = false;

  String get host => 'relay-$index.example.org';
  String get communityId => 'community-$index';

  Community get community => Community(
    id: communityId,
    name: 'Community $index',
    relayUrl: 'https://$host',
    pubkey: me.pubkey,
    nsec: me.keys.nsec,
    pushSubscriptionState: BuzzPushLeaseSubscriptionState.desired(
      desired: buildDesiredBuzzPushSubscriptions(
        myPubkey: me.pubkey,
        channelIds: [
          for (final channel in _channels)
            if (channel.isDm) channel.id,
        ],
        mutedChannelIds: _muted,
      ),
    ),
    addedAt: pushWakeClock,
  );

  FakeChannel dmChannel() => _addChannel(isDm: true);
  FakeChannel channel({bool forged = false, nostr.Keys? signedBy}) =>
      _addChannel(isDm: false, forged: forged, signedBy: signedBy);

  FakeChannel _addChannel({
    required bool isDm,
    bool forged = false,
    nostr.Keys? signedBy,
  }) {
    final id = const Uuid().v4();
    final channel = FakeChannel(id, 'room-${id.substring(0, 4)}', isDm: isDm);
    _channels.add(channel);
    final metadata = _sign(
      kind: 39000,
      tags: [
        ['d', id],
        ['name', channel.name],
      ],
      content: '',
      author: signedBy ?? relayKey,
    );
    events.add(forged ? _forge(metadata) : metadata);
    return channel;
  }

  void mute(FakeChannel channel) => _muted.add(channel.id);

  /// A group with its relay-signed metadata and roster. The app user is in
  /// it when [joinedAt] is given (its join notice is then), is added again
  /// at [readdedAt] while still in it, and leaves it at [leftAt]. With
  /// [leaveNoticeLost] it has left, but the relay published only the new
  /// roster, not the leave notice. [mentionable] groups carry the relay's `["t", "mentionable"]`
  /// label and bare `["mentionable"]` flag; a [labelOnly] one carries the
  /// label alone, as an older channel may.
  String group(
    String handle, {
    bool mentionable = true,
    bool labelOnly = false,
    DateTime? joinedAt,
    DateTime? readdedAt,
    DateTime? leftAt,
    bool leaveNoticeLost = false,
    List<String> others = const [],
  }) {
    final id = const Uuid().v4();
    int seconds(DateTime at) => at.millisecondsSinceEpoch ~/ 1000;
    List<List<String>> notice() => [
      ['p', me.pubkey],
      ['h', id],
      ['t', 'group'],
    ];
    events
      ..add(
        _sign(
          kind: 39000,
          tags: [
            ['d', id],
            ['name', handle],
            ['t', 'group'],
            if (mentionable || labelOnly) ['t', 'mentionable'],
            ['handle', handle],
            if (mentionable) ['mentionable'],
          ],
          content: '',
          author: relayKey,
        ),
      )
      ..add(
        _sign(
          kind: 39002,
          tags: [
            ['d', id],
            ['t', 'group'],
            if (joinedAt != null && leftAt == null && !leaveNoticeLost)
              ['p', me.pubkey],
            for (final pubkey in others) ['p', pubkey],
          ],
          content: '',
          author: relayKey,
        ),
      );
    if (joinedAt != null) {
      events.add(
        _sign(
          kind: EventKind.memberAddedNotification,
          tags: notice(),
          content: '',
          author: relayKey,
          createdAt: seconds(joinedAt),
        ),
      );
    }
    if (readdedAt != null) {
      events.add(
        _sign(
          kind: EventKind.memberAddedNotification,
          tags: notice(),
          content: '',
          author: relayKey,
          createdAt: seconds(readdedAt),
        ),
      );
    }
    if (leftAt != null) {
      events.add(
        _sign(
          kind: EventKind.memberRemovedNotification,
          tags: notice(),
          content: '',
          author: relayKey,
          createdAt: seconds(leftAt),
        ),
      );
    }
    return id;
  }

  /// A person with a profile. A [forged] profile carries a signature that
  /// isn't its author's, as an untrusted relay could serve.
  FakePerson person(String name, {bool forged = false, String? picture}) {
    final person = FakePerson(name);
    final profile = _sign(
      kind: 0,
      tags: const [],
      content: jsonEncode({'display_name': name, 'picture': ?picture}),
      author: person.keys,
    );
    events.add(forged ? _forge(profile) : profile);
    return person;
  }

  NostrEvent _forge(NostrEvent event) => NostrEvent.fromJson({
    ...event.toJson(),
    'sig': nostr.Event.from(
      kind: 1,
      tags: const [],
      content: 'someone else',
      secretKey: nostr.Keys.generate().secret,
      verify: false,
    ).sig,
  });

  /// Stores a message that arrived `age` before now (default: each message a
  /// second after the previous one, ending a few minutes ago).
  NostrEvent message(
    FakeChannel channel,
    FakePerson author,
    String content, {
    FakePerson? mention,
    List<String> extraMentions = const [],
    List<List<String>> extraTags = const [],
    Duration? age,
    DateTime? at,
  }) {
    final createdAt =
        at ??
        pushWakeClock
            .subtract(age ?? const Duration(minutes: 5))
            .add(Duration(seconds: _sequence++));
    final event = _sign(
      kind: EventKind.streamMessage,
      tags: [
        ['h', channel.id],
        if (mention != null) ['p', mention.pubkey],
        for (final pubkey in extraMentions) ['p', pubkey],
        ...extraTags,
      ],
      content: content,
      author: author.keys,
      createdAt: createdAt.millisecondsSinceEpoch ~/ 1000,
    );
    events.add(event);
    return event;
  }

  NostrEvent _sign({
    required int kind,
    required List<List<String>> tags,
    required String content,
    required nostr.Keys author,
    int? createdAt,
  }) => NostrEvent.fromJson(
    nostr.Event.from(
      kind: kind,
      tags: tags,
      content: content,
      createdAt: createdAt,
      secretKey: author.secret,
      verify: false,
    ).toMap(),
  );

  Future<http.Response> handle(http.Request request) async {
    if (unreachable || queries.length >= (unreachableAfter ?? 1 << 30)) {
      throw const SocketException('connection refused');
    }
    if (request.method != 'POST' ||
        request.url.path != '/query' ||
        request.headers['Authorization'] == null) {
      return http.Response('unanswerable', 501);
    }
    final filters = (jsonDecode(request.body) as List)
        .cast<Map<String, dynamic>>();
    queries.add(filters);
    if (protected && request.headers[identityHeader] == null) {
      return http.Response('identity required', 401);
    }
    if (silent) {
      _held.add('silent');
      await Completer<void>().future;
    }
    if (hold case final hold?) {
      _held.add('hold');
      await hold.future;
    }
    if (asksAboutGroups(filters)) {
      if (groupDelay > Duration.zero) await Future<void>.delayed(groupDelay);
      if (groupsStall) {
        _held.add('groups');
        await Completer<void>().future;
      }
      final rosters = filters.any(
        (f) => (f['kinds'] as List?)?.contains(39002) ?? false,
      );
      if (rostersStall && rosters) {
        _held.add('rosters');
        await Completer<void>().future;
      }
      if (groupMessagesStall && filters.any((f) => f.containsKey('#g'))) {
        _held.add('groupMessages');
        await Completer<void>().future;
      }
      final laterPage = filters.any(
        (f) => f.containsKey('#g') && f.containsKey('until'),
      );
      final status =
          (rosters ? rosterStatus : null) ??
          (laterPage ? laterGroupPageStatus : null) ??
          groupStatus;
      if (status != null) return http.Response('refused', status);
    }
    final hostile = hostileResponse;
    if (hostile != null) return hostile();
    if (slowProfiles &&
        filters.any((f) => (f['kinds'] as List?)?.contains(0) ?? false)) {
      _held.add('profiles');
      await Completer<void>().future;
    }
    final result = <String, NostrEvent>{};
    for (final filter in filters) {
      final matches =
          events
              .where((e) => !(withoutRosters && e.kind == 39002))
              .where(
                (e) =>
                    !(groupMetadataMissing &&
                        e.kind == 39000 &&
                        filters.any((f) => f.containsKey('#g'))),
              )
              .where((e) => _matches(filter, e))
              .toList()
            ..sort(
              (a, b) => a.createdAt != b.createdAt
                  ? b.createdAt.compareTo(a.createdAt)
                  : a.id.compareTo(b.id),
            );
      for (final event in matches.take(filter['limit'] as int)) {
        result[event.id] = event;
      }
    }
    return http.Response(
      jsonEncode([for (final e in result.values) e.toJson()]),
      200,
      headers: {'content-type': 'application/json'},
    );
  }

  bool _matches(Map<String, dynamic> filter, NostrEvent event) {
    bool allows(String key, Object value) =>
        (filter[key] as List?)?.contains(value) ?? true;
    if ((!ignoresAuthors && !allows('authors', event.pubkey)) ||
        !allows('kinds', event.kind)) {
      return false;
    }
    final since = filter['since'] as int?;
    if (since != null && event.createdAt < since) return false;
    final until = filter['until'] as int?;
    if (until != null && event.createdAt > until) return false;
    for (final MapEntry(:key, :value) in filter.entries) {
      if (!key.startsWith('#')) continue;
      final wanted = (value as List).cast<String>();
      if (!event.tags.any(
        (tag) =>
            tag.length > 1 &&
            tag[0] == key.substring(1) &&
            wanted.contains(tag[1]),
      )) {
        return false;
      }
    }
    return true;
  }
}

/// A store whose claims take [delay], as slow storage would, and whose
/// [newestShown] waits for [newestGate].
class SlowShownMessageStore implements ShownMessageStore {
  SlowShownMessageStore(this._inner, this.delay, {this.newestGate});

  final ShownMessageStore _inner;
  final Duration delay;
  final Future<void>? newestGate;

  @override
  Future<ShownRecordNewest?> newestShown(String community) async {
    await newestGate;
    return _inner.newestShown(community);
  }

  @override
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  }) => _inner.recordBaseline(community, at, restart: restart);

  @override
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) async {
    await Future<void>.delayed(delay);
    return _inner.claim(
      community,
      eventId,
      createdAt,
      groupMention: groupMention,
    );
  }

  @override
  Future<bool> isShown(String community, String eventId, DateTime createdAt) =>
      _inner.isShown(community, eventId, createdAt);

  @override
  Future<ShownGroupProgress> groupProgress(String community) =>
      _inner.groupProgress(community);

  @override
  Future<String?> readGroupMemory(String community) =>
      _inner.readGroupMemory(community);

  @override
  Future<void> writeGroupMemory(
    String community,
    String memory, {
    bool Function(String? current)? replaces,
  }) => _inner.writeGroupMemory(community, memory, replaces: replaces);

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) => _inner.recordShown(
    community,
    eventId,
    createdAt,
    groupMention: groupMention,
  );
}

/// A store that holds the claim for [eventId] until [release] completes, then
/// records it, as when storage stalls on one message past the wake's end.
class HeldClaimShownMessageStore implements ShownMessageStore {
  HeldClaimShownMessageStore(this._inner, this.eventId, this.release);

  final ShownMessageStore _inner;
  final String eventId;
  final Future<void> release;

  /// Whether the resolver has started the held claim.
  bool entered = false;

  /// Completes once the held claim has been recorded.
  Future<bool> get recorded => _recorded.future;
  final _recorded = Completer<bool>();

  @override
  Future<ShownRecordNewest?> newestShown(String community) =>
      _inner.newestShown(community);

  @override
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  }) => _inner.recordBaseline(community, at, restart: restart);

  @override
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) async {
    if (eventId != this.eventId) {
      return _inner.claim(
        community,
        eventId,
        createdAt,
        groupMention: groupMention,
      );
    }
    entered = true;
    await release;
    final won = await _inner.claim(
      community,
      eventId,
      createdAt,
      groupMention: groupMention,
    );
    _recorded.complete(won);
    return won;
  }

  @override
  Future<bool> isShown(String community, String eventId, DateTime createdAt) =>
      _inner.isShown(community, eventId, createdAt);

  @override
  Future<ShownGroupProgress> groupProgress(String community) =>
      _inner.groupProgress(community);

  @override
  Future<String?> readGroupMemory(String community) =>
      _inner.readGroupMemory(community);

  @override
  Future<void> writeGroupMemory(
    String community,
    String memory, {
    bool Function(String? current)? replaces,
  }) => _inner.writeGroupMemory(community, memory, replaces: replaces);

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) => _inner.recordShown(
    community,
    eventId,
    createdAt,
    groupMention: groupMention,
  );
}

/// A store whose claims for [community] fail after [succeed] of them, as when
/// storage fills midway through a wake.
class FailingShownMessageStore implements ShownMessageStore {
  FailingShownMessageStore(this._inner, this.community, {this.succeed = 0});

  final ShownMessageStore _inner;
  final String community;
  int succeed;

  @override
  Future<ShownRecordNewest?> newestShown(String community) =>
      _inner.newestShown(community);

  @override
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  }) => _inner.recordBaseline(community, at, restart: restart);

  @override
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) {
    if (community == this.community && succeed-- <= 0) {
      throw const FileSystemException('No space left on device');
    }
    return _inner.claim(
      community,
      eventId,
      createdAt,
      groupMention: groupMention,
    );
  }

  @override
  Future<bool> isShown(String community, String eventId, DateTime createdAt) =>
      _inner.isShown(community, eventId, createdAt);

  @override
  Future<ShownGroupProgress> groupProgress(String community) =>
      _inner.groupProgress(community);

  @override
  Future<String?> readGroupMemory(String community) =>
      _inner.readGroupMemory(community);

  @override
  Future<void> writeGroupMemory(
    String community,
    String memory, {
    bool Function(String? current)? replaces,
  }) => _inner.writeGroupMemory(community, memory, replaces: replaces);

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) => _inner.recordShown(
    community,
    eventId,
    createdAt,
    groupMention: groupMention,
  );
}

/// A store whose claims for [community] never answer after [succeed] of them,
/// as storage that hangs midway through a wake.
class StalledShownMessageStore implements ShownMessageStore {
  StalledShownMessageStore(this._inner, this.community, {this.succeed = 0});

  final ShownMessageStore _inner;
  final String community;
  int succeed;

  @override
  Future<ShownRecordNewest?> newestShown(String community) =>
      _inner.newestShown(community);

  @override
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  }) => _inner.recordBaseline(community, at, restart: restart);

  @override
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) {
    if (community == this.community && succeed-- <= 0) {
      return Completer<bool>().future;
    }
    return _inner.claim(
      community,
      eventId,
      createdAt,
      groupMention: groupMention,
    );
  }

  @override
  Future<bool> isShown(String community, String eventId, DateTime createdAt) =>
      _inner.isShown(community, eventId, createdAt);

  @override
  Future<ShownGroupProgress> groupProgress(String community) =>
      _inner.groupProgress(community);

  @override
  Future<String?> readGroupMemory(String community) =>
      _inner.readGroupMemory(community);

  @override
  Future<void> writeGroupMemory(
    String community,
    String memory, {
    bool Function(String? current)? replaces,
  }) => _inner.writeGroupMemory(community, memory, replaces: replaces);

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) => _inner.recordShown(
    community,
    eventId,
    createdAt,
    groupMention: groupMention,
  );
}

/// A store whose group memory reads never answer, as storage that stalls on
/// that one file.
class StalledGroupMemoryStore extends SlowShownMessageStore {
  StalledGroupMemoryStore(ShownMessageStore inner)
    : super(inner, Duration.zero);

  @override
  Future<String?> readGroupMemory(String community) =>
      Completer<String?>().future;
}

/// How [GroupRecordOverrides] answers reads of a group record.
enum GroupRecordReads {
  stall,
  fail,

  /// Reads answer; creating the group record never does.
  holdCreate,
}

/// Every `Directory(path)` made for a group record (the `groups`
/// subdirectory of a shown-message record) stalls or fails its reads, whether
/// it exists and its listing, as storage that stalls or fails would, and
/// counts them in [reads].
final class GroupRecordOverrides extends IOOverrides {
  GroupRecordOverrides(this.mode);
  final GroupRecordReads mode;
  int reads = 0;

  /// How many times creating the group record was held.
  int creates = 0;
  @override
  Directory createDirectory(String path) {
    final real = super.createDirectory(path);
    return path.endsWith('/groups') ? _GroupRecord(real, this) : real;
  }
}

class _GroupRecord implements Directory {
  _GroupRecord(this._real, this._overrides);
  final Directory _real;
  final GroupRecordOverrides _overrides;
  @override
  String get path => _real.path;
  @override
  Future<bool> exists() {
    _overrides.reads++;
    return switch (_overrides.mode) {
      GroupRecordReads.stall => Completer<bool>().future,
      GroupRecordReads.fail => Future.error(
        const FileSystemException('unreadable'),
      ),
      GroupRecordReads.holdCreate => _real.exists(),
    };
  }

  @override
  Future<Directory> create({bool recursive = false}) async {
    if (_overrides.mode == GroupRecordReads.holdCreate) {
      _overrides.creates++;
      await Completer<void>().future;
    }
    await _real.create(recursive: recursive);
    return this;
  }

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) {
    _overrides.reads++;
    return switch (_overrides.mode) {
      GroupRecordReads.stall => StreamController<FileSystemEntity>().stream,
      GroupRecordReads.fail => Stream.error(
        const FileSystemException('unreadable'),
      ),
      GroupRecordReads.holdCreate => _real.list(
        recursive: recursive,
        followLinks: followLinks,
      ),
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
