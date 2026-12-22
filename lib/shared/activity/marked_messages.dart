import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/relay.dart';
import 'feed_item.dart';
import 'solo_preview_invalidations.dart';

/// A local message mark can point outside Activity's feed. Keep the message
/// the reader actually saw, without opening a timeline or persisting content.
final markedMessagesProvider =
    NotifierProvider<MarkedMessages, Map<String, FeedItem>>(MarkedMessages.new);

class MarkedMessages extends Notifier<Map<String, FeedItem>> {
  final _savedAt = <String, int>{};
  bool current(String id, SoloPreviewInvalidations changes) {
    final revision = changes.revision(id);
    return revision >= 0 && _savedAt[id] == revision;
  }

  @override
  Map<String, FeedItem> build() {
    ref.watch(myPubkeyProvider);
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    _savedAt.clear();
    return const {};
  }

  void remember(FeedItem item, {int? revision}) {
    final next = {...state}..remove(item.id);
    if (next.length >= 128) {
      _savedAt.remove(next.keys.first);
      next.remove(next.keys.first);
    }
    _savedAt[item.id] =
        revision ??
        ref.read(soloPreviewInvalidationsProvider.notifier).revision(item.id);
    state = next..[item.id] = item;
  }
}
