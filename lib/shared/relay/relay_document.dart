import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'relay.dart';
import 'relay_author_provider.dart';

/// The community's NIP-11 document as its profile discovery last read it, or
/// null until it has read one in this community. A relay that answers 404 or
/// 410 has none: an empty document, offering nothing. Discovery already downloads
/// the document on each connection, so what else needs from it (such as the
/// groups a relay routes) reads it here rather than asking the relay again.
/// A document read for another community never lands here, and switching
/// community forgets the answer until the new relay's own arrives.
class RelayDocumentNotifier extends Notifier<RelayInformation?> {
  late String _baseUrl;

  @override
  RelayInformation? build() {
    _baseUrl = ref.watch(
      relayConfigProvider.select((config) => config.baseUrl),
    );
    return null;
  }

  /// Keeps [document], read from [baseUrl], when that is still this
  /// community's relay. An answer that changes nothing notifies no one.
  void update(String baseUrl, Object? document) {
    if (baseUrl != _baseUrl) return;
    ref.read(relayDocumentReadFailedProvider.notifier).set(baseUrl, false);
    ref.read(relayDocumentLostProvider.notifier).set(baseUrl, false);
    final next = RelayInformation.fromJson(document);
    if (next != state) state = next;
  }
}

/// Whether the last read of this community's NIP-11 document failed (and
/// none has been read since): its answer is then not known, rather than
/// still on its way.
class RelayDocumentReadFailedNotifier extends Notifier<bool> {
  late String _baseUrl;

  @override
  bool build() {
    _baseUrl = ref.watch(
      relayConfigProvider.select((config) => config.baseUrl),
    );
    return false;
  }

  void set(String baseUrl, bool failed) {
    if (baseUrl == _baseUrl && state != failed) state = failed;
  }
}

/// Whether, after this community's document was read, a later read of it
/// answered 404 or 410 and none has been read since. The last
/// document read stands meanwhile.
final relayDocumentLostProvider =
    NotifierProvider<RelayDocumentReadFailedNotifier, bool>(
      RelayDocumentReadFailedNotifier.new,
    );

final relayDocumentReadFailedProvider =
    NotifierProvider<RelayDocumentReadFailedNotifier, bool>(
      RelayDocumentReadFailedNotifier.new,
    );

final relayDocumentProvider =
    NotifierProvider<RelayDocumentNotifier, RelayInformation?>(
      RelayDocumentNotifier.new,
    );
