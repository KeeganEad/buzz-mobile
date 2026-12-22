import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:math';

import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/read_state_snapshot.dart';
import 'package:buzz/shared/relay/relay_query_response.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_discovery_fetch.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/misc.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;

/// What the relay says when a `g` tag names a group that is not mentionable.
const groupTagRefusal = 'invalid: g tag must name a mentionable group';

/// `#t` of the mentions-of-me filter: the NIP-LM marker, then the opt-in
/// to the reader's groups (`live_mentions.reader_groups`).
const readerMentionsMarkers = ['buzz:mentions', 'buzz:mentions-groups'];

/// An in-memory relay behind the real [RelaySessionNotifier].
///
/// Only the process boundary is fake: the websocket (through the session's
/// socket factory) and the HTTP bridge (through its HTTP client). The session
/// still connects from `build()`, matches REQ/EOSE/OK/CLOSED, batches events,
/// backs off and replays live subscriptions. Replies arrive on microtasks, so
/// tests drive timers with `fakeAsync` or `tester.pump`, never real sleeps.
///
/// It is not a relay emulator: authorization, NIP-42 and JSON framing stay
/// with the relay and socket tests. A request it cannot answer faithfully is
/// recorded and fails the test at teardown, because app code often catches
/// relay errors and falls back.
class FakeRelay {
  /// [now] is the session's wall clock, so a test can model OS suspension:
  /// time passes while no timer runs. [elapsed] is its monotonic clock for
  /// durations, by default the test's fake time, which [now] does not move.
  ///
  /// [keys] signs the app user in as an existing identity, so a second relay
  /// can stand in for the same account after a restart.
  FakeRelay({
    DateTime Function()? now,
    Duration Function()? elapsed,
    nostr.Keys? keys,
  }) : _now = now,
       _elapsed = elapsed,
       keys = keys ?? nostr.Keys.generate() {
    addTearDown(() {
      expect(unanswerable, isEmpty, reason: 'requests FakeRelay cannot answer');
    });
  }

  /// Other destinations reachable by this same session on a community switch.
  final otherHosts = <String, FakeRelay>{};
  final nostr.Keys keys;
  final stored = <NostrEvent>[];
  final published = <NostrEvent>[];
  final reqs = <List<dynamic>>[];
  final queries = <List<Map<String, dynamic>>>[];
  final sockets = <FakeRelaySocket>[];

  /// The subscription ids clients closed, in order.
  final closes = <String>[];
  final unanswerable = <String>[];

  /// The groups the app user is in now, as the relay's membership cache holds
  /// them. The mentions-of-me filter (`#p` exactly the user, `#t` with both
  /// [readerMentionsMarkers]) returns the events that `p`-tag the user and
  /// those that `g`-tag one of these, stored and live, but only those the
  /// relay received while the user was in the group: joining starts the
  /// count, and leaving and joining again starts it afresh. Leaving stops its
  /// mentions from the next read or delivery.
  late final readerGroups = _ReaderGroups(() => _receipts);

  /// What the relay answers a read of its NIP-11 document with, and how many
  /// it has answered.
  int documentStatus = 200;

  /// While set, nothing reaches this relay, as with no network: a connection
  /// fails, and so does every HTTP request.
  bool unreachable = false;
  int documentReads = 0;

  /// More of the NIP-11 document, such as the extensions it offers.
  Map<String, Object?> document = const {};

  /// The order the relay received each event in, for [readerGroups].
  final _receivedAt = <String, int>{};
  var _receipts = 0;

  void _noteReceipt(NostrEvent event) =>
      _receivedAt.putIfAbsent(event.id, () => ++_receipts);

  /// Carries [other]'s receipts and group joins over, as the same relay seen
  /// again after the app restarts.
  void inheritReaderGroups(FakeRelay other) {
    _receivedAt.addAll(other._receivedAt);
    _receipts = max(_receipts, other._receipts);
    readerGroups._joinedAt.addAll(other.readerGroups._joinedAt);
  }

  final _rejections =
      <
        ({bool Function(NostrEvent) match, String message, Future<void>? after})
      >[];
  final _requests = <bool Function(NostrEvent)>[];
  final _refusals =
      <({bool Function(Map<String, dynamic>) match, String message})>[];
  final _standingRefusals =
      <({bool Function(Map<String, dynamic>) match, String message})>[];
  final _stalls = <({bool Function(Map<String, dynamic>) match, int after})>[];
  final _queryFailures =
      <
        ({
          bool Function(Map<String, dynamic>) match,
          String body,
          Future<void>? after,
        })
      >[];
  Completer<void>? _okHold;
  Completer<void>? _echoHold;
  Completer<void>? _reqHold;
  bool Function(Map<String, dynamic> filter)? _reqHoldMatch;
  Completer<void>? _authHold;
  Completer<void>? _queryHold;
  bool Function(Map<String, dynamic>)? _holdMatching;
  List<NostrEvent>? _replica;
  final _queryDelays =
      <
        ({bool Function(Map<String, dynamic>) match, Completer<void> release})
      >[];
  final DateTime Function()? _now;
  final Duration Function()? _elapsed;

  String get pubkey => keys.public;

  late final session = RelaySessionNotifier(
    socketFactory: _openSocket,
    httpClient: MockClient(
      (request) => (otherHosts[request.url.host] ?? this)._handleHttp(request),
    ),
    // The production decoder runs in an isolate, whose result `fakeAsync`
    // cannot deliver. Parse inline with the same function instead.
    queryDecoder: (response) async => parseRelayQueryEvents(
      response.bodyBytes,
      response.headers['content-type'],
    ),
    snapshotDecoder: (input) async => validateReadStateSnapshot(input),
    now: _now,
    elapsed:
        _elapsed ??
        () => Duration(microseconds: clock.now().microsecondsSinceEpoch),
    random: _MidpointRandom(),
  );

  List<Override> get overrides => [
    relaySessionProvider.overrideWith(() => session),
    relayConfigProvider.overrideWith(() => _FixedRelayConfig(keys.nsec)),
    authProvider.overrideWith(_SignedInAuth.new),
    documentOverride,
  ];

  /// The relay's NIP-11 document comes from this relay too, as from a real
  /// one: without it, nothing would know the relay has no group read.
  Override get documentOverride =>
      verifiedProfileHttpClientProvider.overrideWithValue(
        MockClient(
          (request) =>
              (otherHosts[request.url.host] ?? this)._handleHttp(request),
        ),
      );

  /// Answers the next REQ with a filter [match] accepts with CLOSED [message]
  /// instead of admitting it.
  void refuseReq(
    bool Function(Map<String, dynamic> filter) match,
    String message,
  ) => _refusals.add((match: match, message: message));

  /// Answers every REQ with a filter [match] accepts with CLOSED [message]
  /// until the returned callback is called, as the relay refuses a reader
  /// who is not a member of the channel.
  void Function() refuseReqs(
    bool Function(Map<String, dynamic> filter) match,
    String message,
  ) {
    final rule = (match: match, message: message);
    _standingRefusals.add(rule);
    return () => _standingRefusals.remove(rule);
  }

  /// Sends only the first [after] stored events of the next REQ with a
  /// filter [match] accepts, and never its EOSE, as a relay stalled partway
  /// through a replay. The test then drops the connection or moves on.
  void stallReplay(
    bool Function(Map<String, dynamic> filter) match, {
    required int after,
  }) => _stalls.add((match: match, after: after));

  /// Stores history without notifying live subscriptions.
  /// Closes the live subscriptions a filter [match] accepts with CLOSED
  /// [message], as a relay does when it drops an admitted REQ.
  void closeLive(
    bool Function(Map<String, dynamic> filter) match,
    String message,
  ) {
    for (final socket in sockets) {
      for (final entry in socket._live.entries.toList()) {
        if (!entry.value.any(match)) continue;
        socket._live.remove(entry.key);
        scheduleMicrotask(() => socket._reply(['CLOSED', entry.key, message]));
      }
    }
  }

  /// Fails the next HTTP query with a filter [match] accepts, answering 503
  /// with [body], once [after] completes when given.
  void failQuery(
    bool Function(Map<String, dynamic> filter) match, {
    String body = 'unavailable',
    Future<void>? after,
  }) => _queryFailures.add((match: match, body: body, after: after));

  void seed(Iterable<NostrEvent> events) {
    events.forEach(_noteReceipt);
    stored.addAll(events);
  }

  /// Another client published [event]: store it and fan it out.
  void deliver(NostrEvent event) {
    _noteReceipt(event);
    stored.add(event);
    _fanOut(event);
  }

  /// Signs an event as [author] (default: a fresh member, not the app user).
  NostrEvent sign({
    required int kind,
    required List<List<String>> tags,
    String content = '',
    int? createdAt,
    nostr.Keys? author,
  }) {
    final event = nostr.Event.from(
      kind: kind,
      tags: tags,
      content: content,
      createdAt: createdAt,
      secretKey: (author ?? nostr.Keys.generate()).secret,
      verify: false,
    );
    return NostrEvent.fromJson(event.toMap());
  }

  /// The next published event that [match]es is answered `OK false` and is
  /// neither stored nor fanned out. The answer waits for [after], as a relay
  /// that is slow to refuse would.
  void rejectNext(
    String message, {
    bool Function(NostrEvent)? match,
    Future<void>? after,
  }) => _rejections.add((
    match: match ?? (_) => true,
    message: message,
    after: after,
  ));

  /// Published events that [match] are stored as requests, the way a relay
  /// answers a membership change in a channel with a membership authority
  /// (NIP-MA): `OK true "pending: ..."`.
  void storeAsRequests(bool Function(NostrEvent) match) => _requests.add(match);

  /// Withholds OK for accepted events until the completer completes.
  Completer<void> holdOk() => _okHold = Completer<void>();

  /// Withholds live fan-out of accepted events until the completer completes.
  /// The relay dispatches after commit, so echo and OK have no fixed order.
  Completer<void> holdEcho() => _echoHold = Completer<void>();

  /// Holds new REQs until the completer completes, as a relay's access checks
  /// would: they read stored events, start live fan-out and reach EOSE only
  /// once admitted. Events committed meanwhile reach them only through replay.
  /// With [match], only the REQs with a filter it accepts are held.
  Completer<void> holdReq([bool Function(Map<String, dynamic> filter)? match]) {
    _reqHoldMatch = match;
    return _reqHold = Completer<void>();
  }

  /// Answers the next HTTP query a filter [match] accepts from the relay's
  /// state as of now, but delivers the answer only once the completer
  /// completes: a slow response, which may describe what has changed since.
  Completer<void> delayQuery(bool Function(Map<String, dynamic> filter) match) {
    final release = Completer<void>();
    _queryDelays.add((match: match, release: release));
    return release;
  }

  /// From now on, HTTP queries that do not ask for `consistency: strong` are
  /// answered from the events stored at this moment, as a lagging replica
  /// would, until [catchUpReplica]. A strong query reads the writer.
  /// Unless [reqs], a REQ's replay is current all the same, as when another
  /// replica answers it.
  void lagReplica({bool reqs = true}) {
    _replica = List.of(stored);
    _reqsLag = reqs;
  }

  bool _reqsLag = true;

  /// The replica has caught up with everything stored.
  void catchUpReplica() => _replica = null;

  /// Holds HTTP queries until the completer completes, as a slow relay would.
  Completer<void> holdQuery({bool Function(Map<String, dynamic>)? matching}) {
    _holdMatching = matching;
    return _queryHold = Completer<void>();
  }

  /// Keeps the next connection unauthenticated until the completer completes.
  /// Like the relay, it answers a REQ sent before AUTH with CLOSED.
  Completer<void> holdAuth() => _authHold = Completer<void>();

  /// REQs the relay rejected because they arrived before AUTH.
  final reqsBeforeAuth = <List<dynamic>>[];

  /// Filters of the live subscriptions open on the current connection.
  Iterable<List<Map<String, dynamic>>> get liveFilters =>
      sockets.isEmpty ? const [] : sockets.last._live.values;

  /// Drops the current connection, as a network loss would. Its live
  /// subscriptions and queued replies die with it; stored history survives.
  void drop([Object? error]) => sockets.last.drop(error);

  RelaySocket _openSocket({
    required String wsUrl,
    required String? nsec,
    required void Function(List<dynamic> message) onMessage,
    required void Function() onConnected,
    required void Function(Object? error) onDisconnected,
  }) {
    final target = otherHosts[Uri.parse(wsUrl).host] ?? this;
    final socket = FakeRelaySocket._(
      target,
      onMessage: onMessage,
      onConnected: onConnected,
      onDisconnected: onDisconnected,
    );
    target.sockets.add(socket);
    return socket;
  }

  void _receive(FakeRelaySocket socket, List<dynamic> message) {
    switch (message.first) {
      case 'REQ':
        final subId = message[1] as String;
        if (!socket._authenticated) {
          reqsBeforeAuth.add(message);
          scheduleMicrotask(
            () => socket._reply([
              'CLOSED',
              subId,
              'auth-required: not authenticated',
            ]),
          );
          return;
        }
        reqs.add(message);
        final filters = message.skip(2).cast<Map<String, dynamic>>().toList();
        void admit() {
          final refusal = _refusals.indexWhere((r) => filters.any(r.match));
          final standing = _standingRefusals
              .where((r) => filters.any(r.match))
              .firstOrNull;
          if (refusal >= 0 || standing != null) {
            final reason = refusal >= 0
                ? _refusals.removeAt(refusal).message
                : standing!.message;
            scheduleMicrotask(() => socket._reply(['CLOSED', subId, reason]));
            return;
          }
          if (!socket._authenticated) return;
          // A WebSocket REQ reads a replica, as an HTTP query without
          // `consistency: strong` does; the relay's member notices come from
          // the writer, which is where they are made.
          final notices = filters.any(
            (f) =>
                (f['kinds'] as List?)?.any(
                  (kind) => kind == 44100 || kind == 44101,
                ) ==
                true,
          );
          // NIP-LM: a marked filter is the only filter of its REQ.
          if (filters.length > 1 &&
              filters.any(
                (f) => (f['#t'] as List?)?.contains('buzz:mentions') == true,
              )) {
            unanswerable.add('marked filter beside another in one REQ');
            return;
          }
          final history = _query(
            filters,
            from: notices || !_reqsLag ? null : _replica,
          );
          if (history == null) return;
          socket._live[subId] = filters;
          final stall = _stalls.indexWhere((d) => filters.any(d.match));
          final stallAfter = stall < 0 ? null : _stalls.removeAt(stall).after;
          scheduleMicrotask(() {
            for (final (index, event) in history.indexed) {
              if (index == stallAfter) return;
              socket._reply(['EVENT', subId, event.toJson()]);
            }
            socket._reply(['EOSE', subId]);
          });
        }

        final hold = _reqHold;
        final held =
            hold != null &&
            (_reqHoldMatch == null || filters.any(_reqHoldMatch!));
        held ? hold.future.then((_) => admit()) : admit();
      case 'CLOSE':
        closes.add(message[1] as String);
        socket._live.remove(message[1]);
      case 'EVENT':
        _publish(
          socket,
          NostrEvent.fromJson(message[1] as Map<String, dynamic>),
        );
      default:
        unanswerable.add('${message.first} frame');
    }
  }

  /// Called with every event a client publishes, before the relay answers:
  /// a test uses it to apply the event's effect, as a real relay would.
  void Function(NostrEvent event)? onPublish;

  void _publish(FakeRelaySocket socket, NostrEvent event) {
    published.add(event);
    onPublish?.call(event);
    final index = _rejections.indexWhere((r) => r.match(event));
    if (index >= 0) {
      final (:message, :after, match: _) = _rejections.removeAt(index);
      scheduleMicrotask(() async {
        await after;
        socket._reply(['OK', event.id, false, message]);
      });
      return;
    }
    stored.add(event);
    final okHold = _okHold?.future;
    final echoHold = _echoHold?.future;
    final message = _requests.any((match) => match(event))
        ? 'pending: stored for the membership authority'
        : '';
    Future<void> ok() async {
      await okHold;
      socket._reply(['OK', event.id, true, message]);
    }

    Future<void> echo() async {
      await echoHold;
      _fanOut(event);
    }

    scheduleMicrotask(ok);
    scheduleMicrotask(echo);
  }

  void _fanOut(NostrEvent event) {
    for (final socket in sockets) {
      for (final MapEntry(key: subId, value: filters) in socket._live.entries) {
        if (filters.any((f) => _matches(f, event, live: true))) {
          socket._reply(['EVENT', subId, event.toJson()]);
        }
      }
    }
  }

  /// Stored events for [filters], or null after recording why it cannot
  /// answer. Each filter applies its own limit before the union, as the
  /// relay does.
  List<NostrEvent>? _query(
    List<Map<String, dynamic>> filters, {
    List<NostrEvent>? from,
  }) {
    if (!_answerable(filters)) return null;
    final result = <String, NostrEvent>{};
    for (final filter in filters) {
      final limit = filter['limit'] as int?;
      // Buzz offset pagination: `page` N (from 1) skips N-1 pages of `limit`.
      final page = filter['page'] as int?;
      final matches =
          (from ?? stored).where((e) => _matches(filter, e)).toList()
            ..sort(_newestFirst);
      final skipped = page == null || limit == null
          ? matches
          : matches.skip((page - 1) * limit);
      for (final event in limit == null ? skipped : skipped.take(limit)) {
        result[event.id] = event;
      }
    }
    return result.values.toList()..sort(_newestFirst);
  }

  /// Whether [_matches] implements every key in [filters]; records why not.
  /// Checked before matching, so an empty store cannot hide it.
  bool _answerable(List<Map<String, dynamic>> filters) {
    final unknown = {
      for (final filter in filters)
        ...filter.keys.where(
          (key) => !_filterKeys.contains(key) && !key.startsWith('#'),
        ),
    };
    if (unknown.isNotEmpty) {
      unanswerable.add('filter keys ${unknown.toList()}');
      return false;
    }
    for (final filter in filters) {
      final markers = (filter['#t'] as List?)?.cast<String>() ?? const [];
      if (!markers.contains(readerMentionsMarkers.last)) continue;
      // The relay takes the groups opt-in only beside the NIP-LM marker, for
      // exactly the authenticated reader, with no `#g` or `#h`.
      if (!markers.contains(readerMentionsMarkers.first) ||
          filter['#g'] != null ||
          filter['#h'] != null ||
          !listEquals(filter['#p'] as List?, [pubkey])) {
        unanswerable.add('mentions filter $filter');
        return false;
      }
    }
    return true;
  }

  /// NIP-01 matching for a filter [_answerable] accepted.
  bool _matches(
    Map<String, dynamic> filter,
    NostrEvent event, {
    bool live = false,
  }) {
    if (!live && filter['limit'] == 0) return false;
    bool allows(String key, Object value) =>
        (filter[key] as List?)?.contains(value) ?? true;
    if (!allows('ids', event.id) ||
        !allows('authors', event.pubkey) ||
        !allows('kinds', event.kind)) {
      return false;
    }
    final since = filter['since'] as int?;
    final until = filter['until'] as int?;
    if (since != null && event.createdAt < since) return false;
    if (until != null && event.createdAt > until) return false;
    // Buzz pagination: strictly after the cursor in `created_at DESC, id ASC`.
    final beforeId = filter['before_id'] as String?;
    if (beforeId != null &&
        event.createdAt == until &&
        event.id.compareTo(beforeId) <= 0) {
      return false;
    }
    if (!_reachesGroupState(filter, event)) return false;
    final markers = (filter['#t'] as List?)?.cast<String>() ?? const [];
    if (markers.contains(readerMentionsMarkers.last)) {
      // The markers are stripped: what is left is mentions of the reader.
      return event.tags.any(
        (tag) =>
            tag.length > 1 &&
            ((tag[0] == 'p' && tag[1] == pubkey) ||
                (tag[0] == 'g' &&
                    readerGroups.receivedWhileIn(
                      tag[1],
                      _receivedAt[event.id],
                    ))),
      );
    }
    for (final MapEntry(:key, :value) in filter.entries) {
      if (!key.startsWith('#')) continue;
      final name = key.substring(1);
      final wanted = (value as List).cast<String>();
      if (!event.tags.any(
        (tag) => tag.length > 1 && tag[0] == name && wanted.contains(tag[1]),
      )) {
        return false;
      }
    }
    return true;
  }

  /// `POST /profiles/search`: stored kind:0 profiles whose `name` or
  /// `display_name` contains the query, ignoring case, newest first.
  http.Response _searchProfiles(Map<String, dynamic> body) {
    final query = (body['query'] as String).toLowerCase();
    final limit = body['limit'] as int;
    bool names(NostrEvent event) {
      try {
        final profile = jsonDecode(event.content);
        if (profile is! Map) return false;
        return [
          profile['name'],
          profile['display_name'],
        ].any((name) => name is String && name.toLowerCase().contains(query));
      } on FormatException {
        return false;
      }
    }

    final found = [
      for (final event in stored)
        if (event.kind == 0 && names(event)) event,
    ]..sort(_newestFirst);
    return http.Response(
      jsonEncode([for (final e in found.take(limit)) e.toJson()]),
      200,
    );
  }

  /// A group's state (kind:39000-39003) and membership notices
  /// (kind:44100/44101) reach only a filter that opts in to groups
  /// (`#t: ["group"]`, or `["mentionable"]` for group metadata) or names
  /// the group (`#d`), as on the relay (NIP-CL named-only channels).
  static bool _reachesGroupState(
    Map<String, dynamic> filter,
    NostrEvent event,
  ) {
    final kind = event.kind;
    if (!(kind >= 39000 && kind <= 39003) && kind != 44100 && kind != 44101) {
      return true;
    }
    final type = event.tags
        .where((tag) => tag.length >= 2 && tag[0] == 't')
        .map((tag) => tag[1])
        .firstOrNull;
    if (type != 'group') return true;
    final types = (filter['#t'] as List?)?.cast<String>() ?? const [];
    if (types.contains('group') ||
        (kind == 39000 && types.contains('mentionable'))) {
      return true;
    }
    final named = (filter['#d'] as List?)?.cast<String>() ?? const [];
    return named.contains(event.getTagValue('d'));
  }

  Future<http.Response> _handleHttp(http.Request request) async {
    if (unreachable) throw const SocketException('no network');
    const community = 'abcdabcd-eeee-abcd-abcd-abcdefabcdef';
    if (request.method == 'GET' &&
        (request.url.path == '/' || request.url.path.isEmpty)) {
      documentReads++;
      if (documentStatus != 200) {
        return http.Response('unavailable', documentStatus);
      }
      return http.Response(
        jsonEncode({
          'read_state_snapshot': {'version': 1, 'community_id': community},
          ...document,
        }),
        200,
      );
    }
    if (request.method == 'POST' &&
        request.url.path == '/profiles/search' &&
        request.headers['Authorization'] != null) {
      return _searchProfiles(jsonDecode(request.body) as Map<String, dynamic>);
    }
    if (request.method != 'POST' ||
        request.url.path != '/query' ||
        request.headers['Authorization'] == null) {
      unanswerable.add('${request.method} ${request.url.path}');
      return http.Response('unanswerable', 501);
    }
    final filters = (jsonDecode(request.body) as List)
        .cast<Map<String, dynamic>>();
    queries.add(filters);
    final hold = _queryHold;
    if (hold != null &&
        (_holdMatching == null || filters.any(_holdMatching!))) {
      await hold.future;
      if (identical(_queryHold, hold)) _queryHold = null;
    }
    final failure = _queryFailures.indexWhere((f) => filters.any(f.match));
    if (failure >= 0) {
      final (:body, :after, match: _) = _queryFailures.removeAt(failure);
      if (after != null) await after;
      return http.Response(body, 503);
    }
    if (filters.length == 1 && filters.single['read_state_snapshot'] == 1) {
      // Recorded, not `expect`ed: this runs inside a `pump`, where the test
      // framework rejects a nested expectation.
      final filter = filters.single;
      final kinds = filter['kinds'];
      final authors = filter['authors'];
      if (filter.length != 3 ||
          kinds is! List ||
          kinds.length != 1 ||
          kinds.single != 30078 ||
          authors is! List ||
          authors.length != 1 ||
          authors.single != pubkey) {
        unanswerable.add('read_state_snapshot filter $filter');
        return http.Response('unanswerable', 501);
      }
      // Atomic snapshots retain one NIP-33 head per coordinate, including
      // unrelated own kind-30078 state, without a time or result-count cap.
      final heads = <String, NostrEvent>{};
      final own =
          stored.where((e) => e.kind == 30078 && e.pubkey == pubkey).toList()
            ..sort(_newestFirst);
      for (final event in own) {
        heads.putIfAbsent(event.getTagValue('d') ?? '', () => event);
      }
      return http.Response(
        jsonEncode({
          'read_state_snapshot': 1,
          'complete': true,
          'community_id': community,
          'pubkey': pubkey,
          'snapshot_id': 'a' * 64,
          'events': [for (final e in heads.values) e.toJson()],
        }),
        200,
      );
    }
    final events = filters.length == 1 && filters.single['top_level'] == true
        ? _channelWindow(filters.single)
        : filters.length == 1 && filters.single.containsKey('thread_cursor')
        ? _threadPage(filters.single)
        : filters.length == 1 && filters.single['resolve_thread_roots'] == true
        ? _threadRoots(filters.single)
        : _query(
            filters,
            from: filters.any((f) => f['consistency'] == 'strong')
                ? null
                : _replica,
          );
    if (events == null) return http.Response('unanswerable', 501);
    final response = http.Response(
      jsonEncode([for (final e in events) e.toJson()]),
      200,
    );
    final delay = _queryDelays.indexWhere((d) => filters.any(d.match));
    if (delay >= 0) await _queryDelays.removeAt(delay).release.future;
    return response;
  }

  /// The NIP-CW top-level channel window: one page of top-level rows plus its
  /// kind:39006 bounds. Thread summaries and aux events are not synthesized
  /// yet; a journey that needs them adds them here.
  List<NostrEvent>? _channelWindow(Map<String, dynamic> filter) {
    final channel = ((filter['#h'] as List).single as String).toLowerCase();
    final beforeId = filter['before_id'] as String?;
    final until = filter['until'] as int?;
    final limit = filter['limit'] as int;
    final base = {
      for (final MapEntry(:key, :value) in filter.entries)
        if (!_windowKeys.contains(key)) key: value,
    };
    if (!_answerable([base])) return null;
    final rows = <NostrEvent>[];
    for (final event in stored) {
      if (!_matches(base, event) || event.threadReference.parentId != null) {
        continue;
      }
      // Rows strictly after the cursor in `created_at DESC, id ASC` order.
      if (until != null &&
          beforeId != null &&
          !(event.createdAt < until ||
              (event.createdAt == until && event.id.compareTo(beforeId) > 0))) {
        continue;
      }
      rows.add(event);
    }
    rows.sort(_newestFirst);
    final page = rows.take(limit).toList();
    final hasMore = rows.length > limit;
    final pageIds = {for (final row in page) row.id};
    final summaries = filter['include_summaries'] == true
        ? stored.where(
            (e) =>
                e.kind == EventKind.channelThreadSummary &&
                e.channelId?.toLowerCase() == channel &&
                pageIds.contains(e.getTagValue('e')),
          )
        : const <NostrEvent>[];
    final cursor = until == null || beforeId == null
        ? 'head'
        : '$until:${beforeId.toLowerCase()}';
    return [
      ...page,
      ...summaries,
      NostrEvent(
        id: 'bounds-$channel-$cursor',
        pubkey: 'relay',
        createdAt: 0,
        kind: EventKind.channelWindowBounds,
        tags: [
          ['d', '$channel:$cursor'],
        ],
        content: jsonEncode({
          'has_more': hasMore,
          'next_cursor': hasMore
              ? {'created_at': page.last.createdAt, 'id': page.last.id}
              : null,
        }),
        sig: 'sig',
      ),
    ];
  }

  /// The thread owners of deletion targets (`resolve_thread_roots`): the relay
  /// answers a kind:39005 summary per target that is a reply, and nothing for
  /// a top-level post. Reply summaries are not synthesized yet.
  List<NostrEvent>? _threadRoots(Map<String, dynamic> filter) {
    final channel = (filter['#h'] as List).single as String;
    final ids = (filter['ids'] as List).cast<String>();
    final replies = stored.where(
      (e) =>
          ids.contains(e.id) &&
          e.channelId == channel &&
          e.threadReference.parentId != null,
    );
    if (replies.isNotEmpty) {
      unanswerable.add('resolve_thread_roots for replies');
      return null;
    }
    return const [];
  }

  /// Insertion-complete thread reply page (`thread_cursor`, `thread_cursor_id`,
  /// `depth_limit`, optional `include_aux`), ordered by `(created_at ASC, id ASC)`.
  List<NostrEvent>? _threadPage(Map<String, dynamic> filter) {
    final channel = ((filter['#h'] as List).single as String).toLowerCase();
    final rootId = (filter['#e'] as List).single as String;
    final cursorTs = filter['thread_cursor'] as int;
    final cursorId = (filter['thread_cursor_id'] as String?) ?? '';
    final limit = filter['limit'] as int?;
    final base = {
      for (final MapEntry(:key, :value) in filter.entries)
        if (!_threadPageKeys.contains(key)) key: value,
    };
    if (!_answerable([base])) return null;
    final rows = <NostrEvent>[];
    for (final event in stored) {
      if (!_matches(base, event)) continue;
      final ref = event.threadReference;
      if (ref.parentId == null || ref.rootId != rootId) continue;
      if (event.kind == EventKind.reaction ||
          event.kind == EventKind.deletion) {
        continue;
      }
      final afterCursor =
          event.createdAt > cursorTs ||
          (event.createdAt == cursorTs && event.id.compareTo(cursorId) > 0);
      if (!afterCursor) continue;
      rows.add(event);
    }
    rows.sort(
      (a, b) => a.createdAt != b.createdAt
          ? a.createdAt.compareTo(b.createdAt)
          : a.id.compareTo(b.id),
    );
    final page = limit == null ? rows : rows.take(limit).toList();
    if (filter['include_aux'] != true) return page;
    final targets = {rootId, for (final row in page) row.id};
    final aux = stored.where(
      (event) =>
          event.channelId?.toLowerCase() == channel &&
          (event.kind == EventKind.reaction ||
              event.kind == EventKind.streamMessageEdit ||
              event.kind == EventKind.deletion ||
              event.kind == EventKind.nip29DeleteEvent) &&
          event.tags.any(
            (tag) =>
                tag.length > 1 && tag[0] == 'e' && targets.contains(tag[1]),
          ),
    );
    return [...page, ...aux];
  }
}

/// The socket the session talks to; [FakeRelay] owns both ends.
class FakeRelaySocket extends RelaySocket {
  FakeRelaySocket._(
    this._relay, {
    required super.onMessage,
    required super.onConnected,
    required super.onDisconnected,
  }) : _onMessage = onMessage,
       _onConnected = onConnected,
       _onDisconnected = onDisconnected,
       super(wsUrl: 'wss://relay.test', nsec: null);

  final FakeRelay _relay;
  final void Function(List<dynamic> message) _onMessage;
  final void Function() _onConnected;
  final void Function(Object? error) _onDisconnected;
  final _live = <String, List<Map<String, dynamic>>>{};
  bool _open = false;
  bool _authenticated = false;

  @override
  Future<void> connect() async {
    if (_relay.unreachable) {
      _onDisconnected(const SocketException('no network'));
      return;
    }
    _open = true;
    final hold = _relay._authHold;
    _relay._authHold = null;
    if (hold != null) await hold.future;
    if (!_open) return;
    _authenticated = true;
    _onConnected();
  }

  @override
  void send(List<dynamic> payload) {
    if (_open) _relay._receive(this, payload);
  }

  @override
  Future<void> disconnect() async => dispose();

  @override
  void dispose() {
    _open = false;
    _authenticated = false;
    _live.clear();
  }

  /// Whether the session still holds this socket open.
  bool get isOpen => _open;

  /// Reports a close that arrives after the session let go of the socket, as
  /// a real socket's can.
  void closeLate([Object? error]) => _onDisconnected(error);

  void drop(Object? error) {
    if (!_open) return;
    dispose();
    _onDisconnected(error);
  }

  void _reply(List<dynamic> message) {
    if (_open) _onMessage(message);
  }
}

const _filterKeys = {
  'ids',
  'authors',
  'kinds',
  'since',
  'until',
  'limit',
  'before_id',
  'page',
  // `strong` reads the writer pool; the fake answers it from its one store, and
  // a lagging replica only when a test asks (see `lagReplica`).
  'consistency',
};
const _windowKeys = {
  'top_level',
  'include_summaries',
  'include_aux',
  'before_id',
  'until',
  'limit',
};
const _threadPageKeys = {
  'thread_cursor',
  'thread_cursor_id',
  'depth_limit',
  'include_aux',
  'limit',
};

int _newestFirst(NostrEvent a, NostrEvent b) => a.createdAt != b.createdAt
    ? b.createdAt.compareTo(a.createdAt)
    : a.id.compareTo(b.id);

/// Always draws the midpoint, so reconnect jitter is exactly the backoff and
/// tests can elapse a known delay.
class _MidpointRandom implements Random {
  @override
  double nextDouble() => 0.5;

  @override
  bool nextBool() => false;

  @override
  int nextInt(int max) => max ~/ 2;
}

class _FixedRelayConfig extends RelayConfigNotifier {
  _FixedRelayConfig(this._nsec);

  final String _nsec;

  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.test', nsec: _nsec);
}

class _SignedInAuth extends AuthNotifier {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated);
}

/// The groups the app user is in, each with when it joined (in the relay's
/// receipt order), for [FakeRelay.readerGroups].
class _ReaderGroups extends SetBase<String> {
  _ReaderGroups(this._now);
  final int Function() _now;
  final _joinedAt = <String, int>{};

  /// Whether the user is in [group] and the relay received an event at
  /// [receivedAt] since the user joined it. An event the relay was handed
  /// without [FakeRelay.seed] or [FakeRelay.deliver] counts as received now.
  bool receivedWhileIn(String group, int? receivedAt) {
    final joined = _joinedAt[group];
    return joined != null && (receivedAt == null || receivedAt > joined);
  }

  @override
  bool add(String value) {
    if (_joinedAt.containsKey(value)) return false;
    _joinedAt[value] = _now();
    return true;
  }

  @override
  bool contains(Object? element) => _joinedAt.containsKey(element);

  @override
  Iterator<String> get iterator => _joinedAt.keys.iterator;

  @override
  int get length => _joinedAt.length;

  @override
  String? lookup(Object? element) =>
      _joinedAt.containsKey(element) ? element as String : null;

  @override
  bool remove(Object? value) => _joinedAt.remove(value) != null;

  @override
  Set<String> toSet() => _joinedAt.keys.toSet();
}
