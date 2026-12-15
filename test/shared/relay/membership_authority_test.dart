import 'dart:async';

import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/fake_relay.dart';

const _channel = '11111111-1111-4111-8111-111111111111';

/// Who signs a channel's member list (NIP-MA): the one rule every member list
/// read shares.
void main() {
  late FakeRelay relay;
  late ProviderContainer container;
  final authority = nostr.Keys.generate();
  final other = nostr.Keys.generate();

  Future<RosterTrust> trust({bool supported = true}) async {
    relay = FakeRelay(membershipAuthority: supported);
    container = ProviderContainer(overrides: relay.overrides);
    addTearDown(container.dispose);
    final connected = Completer<void>();
    container.listen(relaySessionProvider, (_, state) {
      if (state.status == SessionStatus.connected && !connected.isCompleted) {
        connected.complete();
      }
    }, fireImmediately: true);
    await connected.future;
    return readRosterTrust(container.read(Provider((ref) => ref)));
  }

  NostrEvent metadata(
    List<String> authorities, {
    nostr.Keys? author,
    String channel = _channel,
  }) => relay.sign(
    kind: 39000,
    author: author,
    tags: [
      ['d', channel],
      ['t', 'stream'],
      for (final key in authorities) ['membership_authority', key],
    ],
  );

  NostrEvent list(nostr.Keys? author, {String channel = _channel}) =>
      relay.sign(
        kind: 39002,
        author: author,
        tags: [
          ['d', channel],
          ['p', relay.pubkey],
        ],
      );

  // The signer is the relay unless the relay supports NIP-MA and its own
  // metadata names exactly one well-formed authority.
  group('the signer of a channel\'s member list', () {
    for (final (name, supported, authors, signedByRelay, named) in [
      ('is the named authority', true, [authority.public], true, true),
      (
        'is the relay when the relay lacks NIP-MA',
        false,
        [authority.public],
        true,
        false,
      ),
      ('is the relay when none is named', true, <String>[], true, false),
      (
        'is the relay when two are named',
        true,
        [authority.public, other.public],
        true,
        false,
      ),
      (
        'is the relay when the key is malformed',
        true,
        ['not-a-key'],
        true,
        false,
      ),
      (
        'is the relay when someone else wrote the metadata',
        true,
        [authority.public],
        false,
        false,
      ),
    ]) {
      test(name, () async {
        final roster = await trust(supported: supported);
        final event = metadata(authors, author: signedByRelay ? null : other);
        expect(
          roster.signerFor(_channel, event),
          named ? authority.public : relay.relayKeys.public,
        );
      });
    }

    test('stays the first authority a channel named', () async {
      final roster = await trust();
      expect(
        roster.signerFor(_channel, metadata([authority.public])),
        authority.public,
      );
      // Later metadata that names another, or none, or isn't known, can't
      // move it.
      for (final later in [
        metadata([other.public]),
        metadata([]),
        null,
      ]) {
        expect(roster.signerFor(_channel, later), authority.public);
      }
      expect(roster.signerFor('another channel', null), relay.relayKeys.public);
    });

    test('stays the relay for a channel created without one', () async {
      final roster = await trust();
      expect(roster.signerFor(_channel, metadata([])), relay.relayKeys.public);
      // Settled, so no further metadata read is needed, and later metadata
      // naming an authority can't take the list from the relay.
      expect(roster.knownSigner(_channel), relay.relayKeys.public);
      expect(
        roster.signerFor(_channel, metadata([authority.public])),
        relay.relayKeys.public,
      );
    });
  });

  // A read keeps a list only from its channel's signer. It withholds a
  // channel only when no metadata settles that signer and the refused list
  // could be the real one, so a caller never purges on that; once the signer
  // is known, another key's list is plainly not the channel's.
  group('member lists a read accepts', () {
    for (final (name, supported, withMetadata, signer, accepted, withheld) in [
      (
        'the authority\'s with its metadata',
        true,
        true,
        authority,
        true,
        false,
      ),
      (
        'the authority\'s without metadata to name it',
        true,
        false,
        authority,
        false,
        true,
      ),
      (
        'the relay\'s without metadata, as for an ordinary channel',
        true,
        false,
        null,
        true,
        false,
      ),
      (
        'the relay\'s once the metadata names an authority',
        true,
        true,
        null,
        false,
        false,
      ),
      ('an impostor\'s with metadata', true, true, other, false, false),
      ('an impostor\'s without metadata', true, false, other, false, true),
      (
        'the authority\'s on a relay without NIP-MA',
        false,
        true,
        authority,
        false,
        false,
      ),
    ]) {
      test(name, () async {
        final roster = await trust(supported: supported);
        if (withMetadata) {
          relay.seed([
            metadata([authority.public]),
          ]);
        }
        final lists = await acceptMemberLists(relay.session, roster, [
          list(signer),
        ]);
        expect(lists.lists, hasLength(accepted ? 1 : 0));
        expect(lists.withheld, withheld ? {_channel} : isEmpty);
      });
    }
  });
}
