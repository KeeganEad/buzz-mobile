import 'dart:io';

import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/shared/channels/saved_message_store.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';

const _channel = '11111111-1111-4111-8111-111111111111';
const _scope = (communityId: 'community', pubkey: 'me');
const _page = (channelId: _channel, rootId: '');

/// A saved channel is purged from disk when the writer pool says the user is
/// no longer in it. In a channel with a membership authority, only the
/// authority's list says so: a list from another key, once the channel's
/// metadata names the authority, can't keep a removed user's messages.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (name, impostorList, purged) in [
    ('the authority drops the viewer', false, true),
    ('an impostor still lists the viewer', true, true),
  ]) {
    test('saved messages of a managed channel: $name', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final directory = await Directory.systemTemp.createTemp('buzz-nip-ma');
      addTearDown(() => directory.delete(recursive: true));
      final store = SavedMessageStore(
        root: () async => directory,
        diagnostics: const NoopDiagnosticReporter(),
      );
      final relay = FakeRelay(membershipAuthority: true);
      final authority = nostr.Keys.generate();
      NostrEvent list(nostr.Keys? author, {required bool withViewer}) =>
          relay.sign(
            kind: 39002,
            author: author,
            tags: [
              ['d', _channel],
              if (withViewer) ['p', relay.pubkey],
              ['p', 'b' * 64],
            ],
          );
      final listing = list(authority, withViewer: true);
      relay.seed([
        relay.sign(
          kind: 39000,
          tags: [
            ['d', _channel],
            ['name', 'managed'],
            ['t', 'stream'],
            ['private'],
            ['membership_authority', authority.public],
          ],
        ),
        listing,
      ]);
      final container = ProviderContainer(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          savedMessageScopeProvider.overrideWithValue(_scope),
          savedMessageStoreProvider.overrideWithValue(store),
        ],
      );
      addTearDown(container.dispose);
      container.listen(channelsProvider, (_, _) {});
      final channels = await container.read(channelsProvider.future);
      expect(channels.single.isMember, isTrue);
      final ticket = store.capture(_scope, _page);

      // The authority takes the viewer off its list, which the relay then
      // omits from a read for the viewer's lists.
      relay.stored
        ..remove(listing)
        ..add(list(authority, withViewer: false));
      if (impostorList) {
        relay.stored.add(list(nostr.Keys.generate(), withViewer: true));
      }
      await container.read(channelsProvider.notifier).refresh();

      expect(
        container.read(channelsProvider).value!.where((c) => c.isMember),
        isEmpty,
        reason: 'only the authority puts the viewer in the channel',
      );
      expect(store.isCurrent(ticket), !purged);
    });
  }
}
