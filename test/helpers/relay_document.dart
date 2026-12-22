import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_document.dart';
import 'package:hooks_riverpod/misc.dart' show Override;

class _FixedRelayDocument extends RelayDocumentNotifier {
  _FixedRelayDocument(this.document);
  final Future<RelayInformation> Function() document;

  @override
  RelayInformation? build() {
    // A document that fails to load leaves none, as a failed read does.
    final baseUrl = ref.read(relayConfigProvider).baseUrl;
    document().then(
      (info) {
        if (ref.mounted) state = info;
      },
      onError: (_) {
        if (ref.mounted) {
          ref.read(relayDocumentReadFailedProvider.notifier).set(baseUrl, true);
        }
      },
    );
    return super.build();
  }

  /// The document is the test's: what profile discovery reads from the
  /// test relay does not replace it.
  @override
  void update(String baseUrl, Object? document) {}
}

/// The community's NIP-11 document as [document] gives it, once it does:
/// until then, no document has been read. Asked again for each launch.
Override relayDocumentOverride(Future<RelayInformation> Function() document) =>
    relayDocumentProvider.overrideWith(() => _FixedRelayDocument(document));

/// A relay's `live_mentions.reader_groups`, as block/buzz's NIP-LM gives it:
/// the mentions-of-me filter returns the events that `g`-tag a group the
/// reader is in as well as those that `p`-tag the reader.
const readerGroupsDescriptor = {
  'version': 1,
  'marker': {'tag': 't', 'value': 'buzz:mentions'},
  'kinds': [9, 40003, 40007, 46010],
  'max_p_values': 256,
  'max_subscriptions_per_connection': 4,
  'max_history_limit': 200,
  'reader_groups': {
    'marker': {'tag': 't', 'value': 'buzz:mentions-groups'},
    'kinds': [9, 40002, 40003, 45001, 45003],
  },
};

/// [readerGroupsDescriptor] as the app reads it.
final readerGroupMentions = ReaderGroupMentions.fromJson(
  readerGroupsDescriptor,
)!;
