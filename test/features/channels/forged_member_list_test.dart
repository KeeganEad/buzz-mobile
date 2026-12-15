import 'dart:async';

import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/mobile_huddle_controller.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/fake_relay.dart';

const _channelId = '66666666-6666-4666-8666-666666666666';
final _teammate = 'b' * 64;

/// Every read of a channel's member list, other than the channel list (see
/// the forged member list journey). Each starts from the list of the key that
/// signs the channel's lists, which names only the teammate, and newer lists
/// signed by others that say otherwise; only the signer's list may decide the
/// outcome. An ordinary channel's signer is the relay. In a channel with a
/// membership authority (NIP-MA) it is that authority, and a newer list from
/// the relay is as good as forged.
void main() {
  for (final authority in [false, true]) {
    for (final (name, forgedMembers, check)
        in <
          (
            String,
            List<String> Function(FakeRelay),
            Future<void> Function(ProviderContainer, FakeRelay, String signer),
          )
        >[
          (
            'the members sheet lists only who the signer says',
            (relay) => [relay.pubkey, _teammate],
            (container, _, _) async {
              final provider = channelMembersProvider(_channelId);
              container.listen(provider, (_, _) {});
              final members = await container.read(provider.future);
              expect(members.map((m) => m.pubkey), [_teammate]);
            },
          ),
          (
            'a huddle stays open while the signer lists a person',
            (_) => [],
            (container, _, _) async {
              final count = await container.read(huddleHumanCountProvider)(
                _channelId,
              );
              expect(count, 1);
            },
          ),
          (
            'a created channel is not found through a forged list',
            (relay) => [relay.pubkey],
            (container, _, _) async {
              final channel = await container
                  .read(channelActionsProvider)
                  .findJoinedChannel(_channelId);
              expect(channel, isNull);
            },
          ),
          (
            'a join is not confirmed by a forged list',
            (relay) => [relay.pubkey],
            (container, relay, _) async {
              await expectLater(
                container.read(channelActionsProvider).recheckJoin(_channelId),
                throwsA(isA<ChannelJoinUnconfirmed>()),
              );
              // The channel list would also refuse it, so prove the
              // confirmation itself never saw a join: it asked every time.
              final strongReads = relay.queries.where(
                (filters) => filters.any(
                  (f) =>
                      f['consistency'] == 'strong' &&
                      (f['kinds'] as List).contains(39002),
                ),
              );
              expect(strongReads, hasLength(4));
            },
          ),
          (
            'the live member list subscription hears only the signer',
            (_) => [],
            (container, relay, signer) async {
              container.listen(
                channelMembershipUpdateProvider(_channelId),
                (_, _) {},
              );
              List<Object?> authors() => [
                for (final filters in relay.liveFilters)
                  for (final filter in filters)
                    if ((filter['kinds'] as List).contains(39002))
                      filter['authors'],
              ];
              for (var i = 0; i < 50 && authors().isEmpty; i++) {
                await Future<void>.delayed(Duration.zero);
              }
              expect(authors(), [
                [signer],
              ]);
            },
          ),
        ]) {
      test(
        authority ? '$name, in a channel with an authority' : name,
        () async {
          final relay = FakeRelay(membershipAuthority: authority);
          final manager = nostr.Keys.generate();
          final impostor = nostr.Keys.generate();
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          relay.seed([
            relay.sign(
              kind: 39000,
              createdAt: now - 60,
              tags: [
                ['d', _channelId],
                ['name', 'channel'],
                ['t', 'stream'],
                if (authority) ['membership_authority', manager.public],
              ],
            ),
            // The signer's list, which decides.
            relay.sign(
              kind: 39002,
              author: authority ? manager : null,
              createdAt: now - 60,
              tags: [
                ['d', _channelId],
                ['p', _teammate, '', 'member'],
              ],
            ),
            // A newer list from the relay is forged once an authority signs.
            if (authority)
              relay.sign(
                kind: 39002,
                createdAt: now - 30,
                tags: [
                  ['d', _channelId],
                  for (final pubkey in forgedMembers(relay))
                    ['p', pubkey, '', 'member'],
                ],
              ),
            relay.sign(
              kind: 39002,
              author: impostor,
              createdAt: now,
              tags: [
                ['d', _channelId],
                for (final pubkey in forgedMembers(relay))
                  ['p', pubkey, '', 'member'],
              ],
            ),
          ]);
          final container = ProviderContainer(overrides: relay.overrides);
          addTearDown(container.dispose);
          final connected = Completer<void>();
          container.listen(relaySessionProvider, (_, state) {
            if (state.status == SessionStatus.connected &&
                !connected.isCompleted) {
              connected.complete();
            }
          }, fireImmediately: true);
          await connected.future;
          await check(
            container,
            relay,
            authority ? manager.public : relay.relayKeys.public,
          );
        },
      );
    }
  }
}
