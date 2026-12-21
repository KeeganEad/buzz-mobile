import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/relay.dart';
import 'feed_item.dart';

/// A local message mark can point outside Activity's feed. Keep the message
/// the reader actually saw, without opening a timeline or persisting content.
final markedMessagesProvider =
    NotifierProvider<MarkedMessages, Map<String, FeedItem>>(MarkedMessages.new);

class MarkedMessages extends Notifier<Map<String, FeedItem>> {
  @override
  Map<String, FeedItem> build() {
    ref.watch(myPubkeyProvider);
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    return const {};
  }

  void remember(FeedItem item) {
    final next = {...state}..remove(item.id);
    if (next.length >= 128) next.remove(next.keys.first);
    state = next..[item.id] = item;
  }
}
