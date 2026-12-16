import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/relay/relay.dart';
import 'package:http/http.dart' as http;

/// A connected relay whose profile search finds [people] by name, as the
/// New DM and Add members pickers search. Keys in [agents] are relay
/// directory agents (kind:10100) that answer anyone. A query in [answers]
/// or [failures] gets that answer or failure instead, and one in [holds]
/// waits for the test first. A held search its caller aborts stops there, as
/// a request in flight does. A test that rate limits the relay supplies the
/// session's [rateLimit].
class RecipientDirectorySession extends RelaySessionNotifier {
  RecipientDirectorySession(
    this.people, {
    this.agents = const {},
    this.pictures = const {},
    this.rateLimit,
  }) : super(rateLimitGate: rateLimit);

  /// The session's pause while the relay rate limits it, which the session
  /// reports through [RelaySessionHeldReads.holdsReads].
  final RelayRateLimitGate? rateLimit;

  /// Display names by public key.
  final Map<String, String> people;
  final Set<String> agents;

  /// Profile picture URLs by public key.
  final Map<String, String> pictures;
  final searches = <String>[];

  /// The whole answer to a query, returned as given: the relay matches more
  /// than a display name (the kind:0 `name`, or any field on NIP-50).
  final answers = <String, List<NostrEvent>>{};

  /// The HTTP status a query's search fails with.
  final failures = <String, int>{};

  /// A query's search stays in flight until the test completes this. It then
  /// answers or fails as it would have.
  final holds = <String, Completer<void>>{};

  /// The queries whose search the caller aborted while it was held. Each
  /// failed with [http.RequestAbortedException], as the transport fails an
  /// aborted request.
  final aborted = <String>[];

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> searchProfiles(
    String query, {
    int limit = 50,
    Duration timeout = const Duration(seconds: 8),
    Future<void>? abort,
  }) async {
    searches.add(query);
    if (holds[query] case final hold?) {
      final stopped = await Future.any([
        hold.future.then((_) => false),
        ?abort?.then((_) => true),
      ]);
      if (stopped) {
        aborted.add(query);
        throw http.RequestAbortedException();
      }
    }
    if (failures[query] case final status?) throw RelayException(status, '');
    if (answers[query] case final answer?) return answer;
    final needle = query.trim().toLowerCase();
    return [
      for (final MapEntry(:key, :value) in people.entries)
        if (value.toLowerCase().contains(needle))
          NostrEvent(
            id: '$key-profile',
            pubkey: key,
            createdAt: 1700000000,
            kind: 0,
            tags: const [],
            content: jsonEncode({
              'display_name': value,
              'picture': ?pictures[key],
            }),
            sig: 'sig',
          ),
    ];
  }

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async => const [];

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async => [
    if (filter.kinds.contains(10100))
      for (final key in agents)
        NostrEvent(
          id: '$key-agent',
          pubkey: key,
          createdAt: 1700000000,
          kind: 10100,
          tags: const [],
          content: jsonEncode({
            'display_name': people[key],
            'respond_to': 'anyone',
          }),
          sig: 'sig',
        ),
  ];

  @override
  Future<void Function()> subscribeWithStatus(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
    required void Function(RelaySubscriptionStatus) onStatusChanged,
    bool resumeSince = true,
  }) => subscribe(filter, onEvent, onClosed: onClosed);

  @override
  Future<void Function()> subscribe(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
  }) async => () {};
}
