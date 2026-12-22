import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/relay.dart';
import '../relay/relay_author_provider.dart';
import '../relay/relay_document.dart';
import '../verified_profiles/verified_profile_directory.dart';

/// How this community's relay reads the mentions of the reader, its groups'
/// included (NIP-11 `live_mentions.reader_groups`), or null while its
/// document is unread or advertises none. Mentions are then read as main
/// reads them, by `#p` alone. The document is the one profile discovery
/// reads on each connection, so this makes no request of its own.
final readerGroupMentionsProvider = Provider<ReaderGroupMentions?>((ref) {
  // Watched so discovery reads the document on each connection.
  ref.watch(verifiedProfilesProvider.notifier).requestRelayDocument();
  return ref.watch(
    relayDocumentProvider.select((info) => info?.readerGroupMentions),
  );
});

extension ReaderGroupMentionsFilter on ReaderGroupMentions {
  /// The filter for the mentions of [reader] among [kinds], those the relay
  /// takes kept: `#p` exactly the reader, both markers in `#t`, no `#g`.
  /// Every event it returns mentions the reader, through a `p` tag or a group
  /// the reader is in now. A WebSocket REQ must carry it alone.
  NostrFilter filter(
    String reader, {
    required Iterable<int> kinds,
    required int limit,
    int? since,
    int? until,
  }) => NostrFilter(
    kinds: [
      for (final kind in kinds)
        if (this.kinds.contains(kind)) kind,
    ],
    tags: {
      '#p': [reader],
      '#t': markers,
    },
    limit: limit,
    since: since,
    until: until,
  );
}
