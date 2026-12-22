import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable, listEquals, setEquals;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:buzz/shared/http/app_http_client.dart';

final relayInformationClientProvider = Provider<http.Client>((ref) {
  final client = newAppHttpClient();
  ref.onDispose(client.close);
  return client;
});

/// The parts of a relay's NIP-11 document the app reads.
class RelayInformation {
  /// NIP-11 `self`: the relay's signing key, or null when absent or invalid.
  final String? self;

  /// NIP-11 `supported_extensions`.
  final Set<String> extensions;

  /// The relay's read of "mentions of me" that also returns the events that
  /// `g`-tag a group the reader is in (NIP-LM `live_mentions.reader_groups`),
  /// or null when it does not advertise one.
  final ReaderGroupMentions? readerGroupMentions;

  const RelayInformation({
    this.self,
    this.extensions = const {},
    this.readerGroupMentions,
  });

  @override
  bool operator ==(Object other) =>
      other is RelayInformation &&
      other.self == self &&
      setEquals(other.extensions, extensions) &&
      other.readerGroupMentions == readerGroupMentions;

  @override
  int get hashCode => Object.hash(
    self,
    Object.hashAllUnordered(extensions),
    readerGroupMentions,
  );

  factory RelayInformation.fromJson(Object? info) {
    if (info is! Map) return const RelayInformation();
    final author = info['self'];
    final extensions = info['supported_extensions'] is List
        ? (info['supported_extensions'] as List).whereType<String>().toSet()
        : const <String>{};
    return RelayInformation(
      self: author is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(author)
          ? author
          : null,
      extensions: extensions,
      readerGroupMentions: extensions.contains(liveMentionsExtension)
          ? ReaderGroupMentions.fromJson(info['live_mentions'])
          : null,
    );
  }
}

/// The NIP-11 extension of a relay that serves live mention subscriptions
/// (NIP-LM).
const liveMentionsExtension = 'buzz-live-mentions';

/// How to ask a relay for the mentions of the reader, its groups' included:
/// one filter with `#p` exactly the reader, no `#g`, and both [markers] in
/// `#t`. The relay returns the events that `p`-tag the reader and those that
/// `g`-tag a group the reader is in now, live (a WebSocket REQ, alone in its
/// REQ) and as history (`POST /query`).
@immutable
class ReaderGroupMentions {
  /// `#t`: the NIP-LM marker, then the `reader_groups` marker.
  final List<String> markers;

  /// The kinds the filter may name: the NIP-LM `kinds` (read by `p`) and
  /// the `reader_groups` kinds (read by `g`).
  final Set<int> kinds;

  /// NIP-LM `max_history_limit`: the most a live REQ replays.
  final int maxHistoryLimit;

  const ReaderGroupMentions({
    required this.markers,
    required this.kinds,
    required this.maxHistoryLimit,
  });

  /// The `reader_groups` kinds when the descriptor lists none: the kinds
  /// whose `g` tags mention groups.
  static const groupKinds = {9, 40002, 40003, 45001, 45003};

  /// Reads the NIP-11 `live_mentions` descriptor: null unless it carries a
  /// `reader_groups` object. The markers are pinned by the contract (and
  /// desktop reads them the same way): a marker other than a `t` tag with
  /// `buzz:mentions` (NIP-LM) or `buzz:mentions-groups` (`reader_groups`)
  /// means the feature is unsupported, and mentions are read as main reads
  /// them. A descriptor that leaves a marker out means the pinned one.
  static ReaderGroupMentions? fromJson(Object? descriptor) {
    if (descriptor is! Map) return null;
    final groups = descriptor['reader_groups'];
    if (groups is! Map) return null;
    bool pinned(Object? value, String expected) =>
        value == null ||
        (value is Map && value['tag'] == 't' && value['value'] == expected);
    if (!pinned(descriptor['marker'], 'buzz:mentions') ||
        !pinned(groups['marker'], 'buzz:mentions-groups')) {
      return null;
    }

    Set<int>? kinds(Object? value) =>
        value is List ? value.whereType<int>().toSet() : null;
    final limit = descriptor['max_history_limit'];
    return ReaderGroupMentions(
      markers: const ['buzz:mentions', 'buzz:mentions-groups'],
      kinds: {
        ...?kinds(descriptor['kinds']),
        ...kinds(groups['kinds']) ?? groupKinds,
      },
      maxHistoryLimit: limit is int && limit > 0 ? limit : 200,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ReaderGroupMentions &&
      listEquals(other.markers, markers) &&
      setEquals(other.kinds, kinds) &&
      other.maxHistoryLimit == maxHistoryLimit;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(markers),
    Object.hashAllUnordered(kinds),
    maxHistoryLimit,
  );
}

/// NIP-11 `self` identifies the relay signer; `pubkey` is only a contact key.
final relayAuthorProvider = FutureProvider.autoDispose.family<String?, String>(
  (ref, relayUrl) async => (await fetchRelayInformation(
    ref.watch(relayInformationClientProvider),
    relayUrl,
  ))?.self,
);

/// Reads [relayUrl]'s NIP-11 document once, or null when it answers with an
/// error status. Throws when it can't be read or parsed. Not cached: each
/// caller decides how long an answer, or a failure, holds.
Future<RelayInformation?> fetchRelayInformation(
  http.Client client,
  String relayUrl,
) async {
  final source = Uri.parse(relayUrl);
  final uri = source.replace(
    scheme: switch (source.scheme) {
      'wss' => 'https',
      'ws' => 'http',
      final scheme => scheme,
    },
  );
  // Completed on every exit, so a dropped, refused or timed-out response
  // stops downloading on a shared session instead of staying in flight.
  final abort = Completer<void>();
  final bytes = <int>[];
  try {
    final request = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: abort.future,
    )..headers['Accept'] = 'application/nostr+json';
    final response = await client
        .send(request)
        .timeout(
          const Duration(seconds: 3),
          onTimeout: () {
            noteHttpDeadline(request);
            throw TimeoutException(
              'Future not completed',
              const Duration(seconds: 3),
            );
          },
        );
    if (response.statusCode != 200) return null;
    final chunks = StreamIterator(
      response.stream.timeout(const Duration(seconds: 3)),
    );
    try {
      await (() async {
        while (await chunks.moveNext()) {
          if (bytes.length + chunks.current.length > 256 * 1024) {
            throw const FormatException('Relay information exceeds size limit');
          }
          bytes.addAll(chunks.current);
        }
      })().timeout(const Duration(seconds: 3));
    } finally {
      await chunks.cancel();
    }
  } finally {
    if (!abort.isCompleted) abort.complete();
  }
  return RelayInformation.fromJson(jsonDecode(utf8.decode(bytes)));
}
