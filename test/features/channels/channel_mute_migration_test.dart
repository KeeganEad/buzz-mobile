import 'package:buzz/shared/relay/relay.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sidebar_sync_fixture.dart';

void main() {
  for (final writer in [false, true]) {
    test(
      'migration waits for a readable mute head (writer: $writer)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final relay = SidebarRelay();
        final container = ProviderContainer(
          overrides: [
            relayConfigProvider.overrideWith(() => _Config(relay.keys.nsec)),
            relaySessionProvider.overrideWith(() => relay.session),
          ],
        );
        addTearDown(container.dispose);
        container.read(relaySessionProvider);
        relay.stored.add(
          relay.event('channel-mutes', {'version': 99, 'channels': {}}, 10),
        );
        final m = ChannelMutesManager(
          pubkey: relay.pubkey,
          relayUrl: 'https://relay.example',
          prefs: await SharedPreferences.getInstance(),
          crypto: ChannelMutesCrypto(relay.keys.nsec, relay.pubkey),
          relaySession: relay.session,
          signedEventRelay: relay.signer,
          remoteEnabled: true,
          onChanged: () {},
        );
        addTearDown(m.dispose);
        await m.initialize();
        expect(m.relayLoaded, isFalse);
        // A lagging replica can still return a readable, older head.
        relay.stored.clear();
        relay.stored.add(
          relay.event('channel-mutes', {'version': 1, 'channels': {}}, 9),
        );
        m.refreshFromRelay();
        await pumpEventQueue();
        expect(m.relayLoaded, isFalse);
        relay.stored.add(
          relay.event('channel-mutes', {'version': 1, 'channels': {}}, 11),
        );
        if (writer) {
          fakeAsync((clock) {
            m.muteChannel('general');
            clock.elapse(const Duration(seconds: 6));
            expect(m.confirmedMutes.channelIds, contains('general'));
            expect(m.relayLoaded, isTrue);
          });
          relay.emit(relay.stored.last);
        }
        m.refreshFromRelay();
        await pumpEventQueue();
        expect(m.relayLoaded, isTrue);
      },
    );
  }
}

class _Config extends RelayConfigNotifier {
  _Config(this.nsec);
  final String nsec;
  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example', nsec: nsec);
}
