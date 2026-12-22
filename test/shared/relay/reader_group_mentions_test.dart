import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relay_document.dart';

/// NIP-11 `live_mentions.reader_groups`: the markers are pinned by the
/// contract, so any other marker leaves the feature off and mentions are
/// read as main reads them.
void main() {
  Map<String, Object?> descriptor({
    Object? marker = const {'tag': 't', 'value': 'buzz:mentions'},
    Object? groupsMarker = const {'tag': 't', 'value': 'buzz:mentions-groups'},
  }) => {
    ...readerGroupsDescriptor,
    'marker': marker,
    'reader_groups': {
      ...readerGroupsDescriptor['reader_groups']! as Map,
      'marker': groupsMarker,
    },
  };

  test('reader groups are supported only with the pinned markers', () {
    for (final (name, json, supported) in [
      ('the descriptor as the relay gives it', readerGroupsDescriptor, true),
      ('markers left out', descriptor(marker: null, groupsMarker: null), true),
      (
        'a custom reader_groups marker',
        descriptor(groupsMarker: const {'tag': 't', 'value': 'acme:groups'}),
        false,
      ),
      (
        'a custom NIP-LM marker',
        descriptor(marker: const {'tag': 't', 'value': 'acme:mentions'}),
        false,
      ),
      (
        'a marker on another tag',
        descriptor(
          groupsMarker: const {'tag': 'l', 'value': 'buzz:mentions-groups'},
        ),
        false,
      ),
      (
        'no reader_groups',
        {...readerGroupsDescriptor}..remove('reader_groups'),
        false,
      ),
    ]) {
      final parsed = ReaderGroupMentions.fromJson(json);
      expect(parsed != null, supported, reason: name);
      if (parsed != null) {
        expect(parsed.markers, ['buzz:mentions', 'buzz:mentions-groups']);
      }
    }
  });

  test('the relay document reads them only beside buzz-live-mentions', () {
    Map<String, Object?> document(List<String> extensions) => {
      'supported_extensions': extensions,
      'live_mentions': readerGroupsDescriptor,
    };
    expect(
      RelayInformation.fromJson(
        document(['buzz-live-mentions']),
      ).readerGroupMentions,
      readerGroupMentions,
    );
    expect(RelayInformation.fromJson(document([])).readerGroupMentions, isNull);
  });
}
