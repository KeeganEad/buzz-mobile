import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/push/push_avatar_cache.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:buzz/shared/push/push_wake_avatars.dart';
import 'package:buzz/shared/push/push_wake_resolver.dart';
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

  /// A wake at [at], [pushWakeClock] by default.
  Future<PushWakeResult> wake({
    DateTime? at,
    ShownMessageStore? store,
    PushWakeTimeouts timeouts = const PushWakeTimeouts(),
    Stopwatch Function() stopwatch = Stopwatch.new,
    Future<List<Community>> Function()? loadCommunities,
    Future<String?> Function(Community community)? relayMetadataKey,
  }) => resolvePushWake(
    store: store ?? openStore(at: at),
    loadCommunities:
        loadCommunities ?? () async => [for (final r in relays) r.community],
    // By default the phone knows each relay's key, as it does once enrolled.
    relayMetadataKey:
        relayMetadataKey ??
        (community) async => relays
            .firstWhere((relay) => relay.communityId == community.id)
            .relayKey
            .public,
    avatars: avatars,
    httpClient: client,
    timeouts: timeouts,
    now: () => at ?? pushWakeClock,
    stopwatch: stopwatch,
  );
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
  final _channels = <FakeChannel>[];
  final _muted = <String>{};
  var _sequence = 0;

  /// Withholds answers until completed, as a slow relay would. A mentions
  /// read waits for [mentionsHold] instead.
  Completer<void>? hold;

  /// Whether the phone's accepted lease opted into group push, every
  /// subscription carrying `groups`.
  bool groupsOptIn = false;

  /// Whether that lease also opted into preview eligibility, as a relay that
  /// refused the v2 lease would not record.
  bool groupsEligibility = true;

  /// The groups I'm in, which the relay resolves a mentions read against.
  final myGroups = <String>{'team'};

  /// The lease address an opted-in lease checks preview eligibility under.
  static final eligibilityInstallation = 'a' * 32;

  /// The events the relay queued a wake for on this installation, which
  /// preview eligibility returns; null for every event.
  Set<String>? queued;

  /// Answers preview eligibility with this instead.
  http.Response Function()? eligibleResponse;

  /// The bodies of the preview eligibility requests made.
  final eligibilityRequests = <Map<String, dynamic>>[];

  /// Withholds mentions answers, already chosen, until completed.
  Completer<void>? mentionsHold;

  /// Answers mentions reads with this instead.
  http.Response Function()? mentionsResponse;

  /// Never answers.
  bool silent = false;

  /// Refuses connections.
  bool unreachable = false;

  /// Refuses connections once it has answered this many queries.
  int? unreachableAfter;

  /// Whether every page of the message fetch after its first fails.
  bool laterPagesFail = false;

  /// Answers every query with this body instead of the stored events, as a
  /// hostile relay would.
  http.Response Function()? hostileResponse;

  /// Never answers queries for profiles, as a metadata lookup slower than
  /// any budget.
  bool slowProfiles = false;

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
    pushSubscriptionState: _subscriptionState(),
    addedAt: pushWakeClock,
  );

  BuzzPushLeaseSubscriptionState _subscriptionState() {
    final desired = buildDesiredBuzzPushSubscriptions(
      myPubkey: me.pubkey,
      channelIds: [
        for (final channel in _channels)
          if (channel.isDm) channel.id,
      ],
      mutedChannelIds: _muted,
    );
    final state = BuzzPushLeaseSubscriptionState.desired(desired: desired);
    if (!groupsOptIn) return state;
    return state.withAccepted(
      subscriptions: [for (final s in desired) s.withGroups()],
      generation: 1,
      // Group push comes with preview eligibility.
      groupsInstallationId: groupsEligibility ? eligibilityInstallation : null,
    );
  }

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
    if (request.method == 'POST' &&
        request.url.path == '/buzz/v1/push/eligible' &&
        request.headers['Authorization'] != null) {
      return _eligible(jsonDecode(request.body) as Map<String, dynamic>);
    }
    if (request.method != 'POST' ||
        request.url.path != '/query' ||
        request.headers['Authorization'] == null) {
      return http.Response('unanswerable', 501);
    }
    final filters = (jsonDecode(request.body) as List)
        .cast<Map<String, dynamic>>();
    queries.add(filters);
    if (filters.any(_isMentionsRead)) return _mentions(filters);
    if (laterPagesFail && filters.any((f) => f.containsKey('until'))) {
      throw const SocketException('connection refused');
    }
    if (silent) await Completer<void>().future;
    await hold?.future;
    final hostile = hostileResponse;
    if (hostile != null) return hostile();
    if (slowProfiles &&
        filters.any((f) => (f['kinds'] as List?)?.contains(0) ?? false)) {
      await Completer<void>().future;
    }
    final result = <String, NostrEvent>{};
    for (final filter in filters) {
      final matches = events.where((e) => _matches(filter, e)).toList()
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

  /// A message that mentions a group I'm in with `g` and names no `p`.
  NostrEvent groupMention(
    FakeChannel channel,
    FakePerson author,
    String text, {
    String group = 'team',
    Duration? age,
  }) => message(
    channel,
    author,
    text,
    age: age,
    extraTags: [
      ['g', group],
    ],
  );

  /// The relay's preview eligibility (`POST /buzz/v1/push/eligible`): the
  /// candidates, in order, that it queued a wake for on this installation.
  http.Response _eligible(Map<String, dynamic> body) {
    eligibilityRequests.add(body);
    final response = eligibleResponse;
    if (response != null) return response();
    final ids = (body['event_ids'] as List).cast<String>();
    if (body['installation_id'] != eligibilityInstallation ||
        ids.isEmpty ||
        ids.length > 64) {
      return http.Response('bad request', 400);
    }
    return http.Response(
      jsonEncode({
        'eligible_event_ids': [
          for (final id in ids)
            if (queued?.contains(id) ?? true) id,
        ],
      }),
      200,
      headers: {'content-type': 'application/json'},
    );
  }

  static bool _isMentionsRead(Map<String, dynamic> filter) =>
      (filter['#t'] as List?)?.contains('buzz:mentions-groups') ?? false;

  /// The kinds the relay's mentions read takes: NIP-LM's, and those whose `g`
  /// tags mention groups.
  static const _mentionsKinds = {
    9, 40002, 40003, 40007, 45001, 45003, 46010, //
  };

  /// The relay's read of mentions of me: events that tag me with `p` or a
  /// group I'm in with `g`. It takes only its own filter, alone, for the
  /// signed-in reader, and refuses one that names no kinds or others.
  Future<http.Response> _mentions(List<Map<String, dynamic>> filters) async {
    final filter = filters.single;
    final limit = filter['limit'];
    final since = filter['since'];
    final kinds = filter['kinds'];
    if (kinds is! List ||
        kinds.isEmpty ||
        !_mentionsKinds.containsAll(kinds) ||
        filter.keys.toSet().difference({
          'kinds',
          '#t',
          '#p',
          'since',
          'limit',
          'consistency',
        }).isNotEmpty ||
        jsonEncode(filter['#t']) !=
            jsonEncode(['buzz:mentions', 'buzz:mentions-groups']) ||
        jsonEncode(filter['#p']) != jsonEncode([me.pubkey]) ||
        limit is! int ||
        since is! int ||
        filter['consistency'] != 'strong') {
      return http.Response('bad mentions filter', 400);
    }
    bool mentionsMe(NostrEvent e) => e.tags.any(
      (t) =>
          t.length > 1 &&
          ((t[0] == 'p' && t[1] == me.pubkey) ||
              (t[0] == 'g' && myGroups.contains(t[1]))),
    );
    final answer =
        events
            .where(
              (e) =>
                  e.createdAt >= since &&
                  kinds.contains(e.kind) &&
                  mentionsMe(e),
            )
            .toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    await mentionsHold?.future;
    final response = mentionsResponse;
    if (response != null) return response();
    return http.Response(
      jsonEncode([for (final e in answer.take(limit)) e.toJson()]),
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
    Duration window = shownMessageReorderWindow,
    bool movesNewest = true,
  }) async {
    await Future<void>.delayed(delay);
    return _inner.claim(
      community,
      eventId,
      createdAt,
      window: window,
      movesNewest: movesNewest,
    );
  }

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt,
  ) => _inner.recordShown(community, eventId, createdAt);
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
    Duration window = shownMessageReorderWindow,
    bool movesNewest = true,
  }) async {
    if (eventId != this.eventId) {
      return _inner.claim(
        community,
        eventId,
        createdAt,
        window: window,
        movesNewest: movesNewest,
      );
    }
    entered = true;
    await release;
    final won = await _inner.claim(
      community,
      eventId,
      createdAt,
      window: window,
      movesNewest: movesNewest,
    );
    // A group mention is claimed again, in the group read's own record.
    if (!_recorded.isCompleted) _recorded.complete(won);
    return won;
  }

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt,
  ) => _inner.recordShown(community, eventId, createdAt);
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
    Duration window = shownMessageReorderWindow,
    bool movesNewest = true,
  }) {
    if (community == this.community && succeed-- <= 0) {
      throw const FileSystemException('No space left on device');
    }
    return _inner.claim(
      community,
      eventId,
      createdAt,
      window: window,
      movesNewest: movesNewest,
    );
  }

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt,
  ) => _inner.recordShown(community, eventId, createdAt);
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
    Duration window = shownMessageReorderWindow,
    bool movesNewest = true,
  }) {
    if (community == this.community && succeed-- <= 0) {
      return Completer<bool>().future;
    }
    return _inner.claim(
      community,
      eventId,
      createdAt,
      window: window,
      movesNewest: movesNewest,
    );
  }

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt,
  ) => _inner.recordShown(community, eventId, createdAt);
}
