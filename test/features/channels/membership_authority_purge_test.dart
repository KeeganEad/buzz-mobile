import 'dart:async';
import 'dart:io';

import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/mobile_huddle_controller.dart';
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
/// metadata names the authority, can't keep a removed user's messages. A
/// channel the authority hands to another key follows the same rule from the
/// handoff list on, and the relay's metadata alone never moves it: a change
/// nothing signed can neither purge a channel nor keep one.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // `change` is what the relay holds after the first read, given the
  // channel's list naming the viewer, a key the channel may move to, and a
  // way to sign lists. The channel starts with the authority signing, or, if
  // `ordinary`, with the relay, an owner and no authority. With `cold` the
  // phone starts again after the change, so it has never seen the channel's
  // signer move. `isMember` is whether the channel still lists the viewer,
  // and `purged` whether its saved messages are gone. `huddle` is whether a
  // huddle in the channel counts people (true), has no answer (false) or isn't
  // asked (null).
  for (final (name, ordinary, cold, change, isMember, purged, huddle)
      in <
        (
          String,
          bool,
          bool,
          void Function(_Relay, NostrEvent listing),
          bool,
          bool,
          bool?,
        )
      >[
        (
          'the authority drops the viewer',
          false,
          false,
          (r, listing) => r
            ..remove(listing)
            ..add(r.list(r.authority, withViewer: false)),
          false,
          true,
          null,
        ),
        (
          'an impostor still lists the viewer',
          false,
          false,
          (r, listing) => r
            ..remove(listing)
            ..add(r.list(r.authority, withViewer: false))
            ..add(r.list(nostr.Keys.generate(), withViewer: true)),
          false,
          true,
          null,
        ),
        (
          // A replica still serves the authority's older list, which names the
          // viewer. The handoff list, which doesn't, is the channel's membership
          // from then on.
          'a handoff drops the viewer',
          false,
          false,
          (r, listing) => r
            ..add(r.metadata(r.successor, at: 5))
            ..add(
              r.list(
                r.authority,
                withViewer: false,
                at: 10,
                names: r.successor.public,
              ),
            ),
          false,
          true,
          null,
        ),
        (
          'the relay\'s metadata names a new signer that nothing proves',
          false,
          false,
          (r, listing) => r.add(r.metadata(r.successor, at: 5)),
          true,
          false,
          null,
        ),
        (
          'the new signer lists the viewer with no handoff to show for it',
          false,
          false,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(r.list(r.successor, withViewer: true, at: 10)),
          false,
          false,
          null,
        ),
        // The new signer has published nothing: the list that handed the
        // channel to it is the membership, and the viewer is in it.
        (
          'a cold start after the creator\'s handoff the new authority has not answered',
          false,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(
              r.list(
                r.owner,
                withViewer: true,
                at: 10,
                names: r.successor.public,
              ),
            ),
          true,
          false,
          true,
        ),
        (
          'a cold start after the creator\'s upgrade the new authority has not answered',
          true,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(
              r.list(
                r.owner,
                withViewer: true,
                at: 10,
                names: r.successor.public,
              ),
            ),
          true,
          false,
          true,
        ),
        (
          'a cold start after a handoff by an authority that did not create the channel',
          false,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(
              r.list(
                r.authority,
                withViewer: true,
                at: 10,
                names: r.successor.public,
              ),
            ),
          // Unsettled, so not listed and not purged: a handoff's own words can't vouch for its
          // signer, so the channel waits for the new authority's list.
          false,
          false,
          false,
        ),
        (
          'a cold start after an upgrade by an owner who did not create the channel',
          true,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(
              r.list(
                r.authority,
                withViewer: true,
                at: 10,
                names: r.successor.public,
                owner: true,
              ),
            ),
          false,
          false,
          false,
        ),
        (
          'a cold start after a handoff to none the relay has not answered',
          false,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(null, at: 5))
            ..add(r.list(r.owner, withViewer: true, at: 10, names: 'none')),
          // Only the relay's own lists count once the channel is the relay's.
          false,
          false,
          false,
        ),
        (
          'a cold start after a creator\'s list that names another key than the metadata',
          false,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(
              r.list(
                r.owner,
                withViewer: true,
                at: 10,
                names: nostr.Keys.generate().public,
              ),
            ),
          false,
          false,
          false,
        ),
        (
          'a cold start with a forged list tagged none in an ordinary channel',
          true,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.list(null, withViewer: false, owner: true))
            ..add(
              r.list(
                nostr.Keys.generate(),
                withViewer: true,
                at: -1000,
                names: 'none',
              ),
            ),
          false,
          true,
          null,
        ),
        (
          'a cold start with a forged list tagged for an authority that has a newer list',
          false,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(r.list(r.successor, withViewer: false))
            ..add(
              r.list(
                nostr.Keys.generate(),
                withViewer: true,
                at: -1000,
                names: r.successor.public,
              ),
            ),
          false,
          true,
          null,
        ),
        (
          'a cold start with the creator\'s backdated handoff and a newer list from the authority',
          false,
          true,
          (r, listing) => r
            ..remove(listing)
            ..add(r.metadata(r.successor, at: 5))
            ..add(r.list(r.successor, withViewer: false))
            ..add(
              r.list(
                r.owner,
                withViewer: true,
                at: -1000,
                names: r.successor.public,
              ),
            ),
          false,
          true,
          null,
        ),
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
      final held = _Relay(relay);
      final listing = ordinary
          ? held.list(null, withViewer: true, owner: true)
          : held.list(held.authority, withViewer: true);
      relay.seed([held.metadata(ordinary ? null : held.authority), listing]);
      Future<void> connected(ProviderContainer container) async {
        final connected = Completer<void>();
        container.listen(relaySessionProvider, (_, state) {
          if (state.status == SessionStatus.connected &&
              !connected.isCompleted) {
            connected.complete();
          }
        }, fireImmediately: true);
        await connected.future;
      }

      ProviderContainer open(FakeRelay relay) {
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
        return container;
      }

      var container = open(relay);
      final channels = await container.read(channelsProvider.future);
      expect(channels.single.isMember, isTrue);
      final ticket = store.capture(_scope, _page);

      change(held, listing);
      if (cold) {
        // The phone is closed while the channel changes hands, then opened
        // again: a new session, with nothing known of who signed before.
        container.dispose();
        container = open(
          FakeRelay(
            keys: relay.keys,
            relayKeys: relay.relayKeys,
            membershipAuthority: true,
          )..seed(relay.stored),
        );
      }
      await connected(container);
      await container.read(channelsProvider.notifier).refresh();

      expect(
        container.read(channelsProvider).value!.where((c) => c.isMember),
        isMember ? hasLength(1) : isEmpty,
        reason: 'only the signer puts the viewer in the channel',
      );
      expect(store.isCurrent(ticket), !purged);
      // The roster read behind the huddle's head count is the same: people
      // when the channel answered, no answer (not zero) when it didn't.
      if (huddle != null) {
        final count = container.read(huddleHumanCountProvider)(_channel);
        if (huddle) {
          expect(await count, greaterThan(0));
        } else {
          await expectLater(count, throwsStateError);
        }
      }
    });
  }
}

/// The lists and metadata of one managed channel, and the keys signing them.
class _Relay {
  _Relay(this.relay);

  final FakeRelay relay;
  final authority = nostr.Keys.generate();
  // The channel's creator, which its metadata names and which an upgrade or
  // handoff it signed may vouch for.
  final owner = nostr.Keys.generate();
  final successor = nostr.Keys.generate();
  final _base = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  void add(NostrEvent event) => relay.stored.add(event);
  void remove(NostrEvent event) => relay.stored.remove(event);

  /// A list signed by [author] (the relay when null), [at] seconds after the
  /// first. With [names] it carries that `membership_authority`; with [owner]
  /// it makes the owner key an owner.
  NostrEvent list(
    nostr.Keys? author, {
    required bool withViewer,
    int at = 0,
    String? names,
    bool owner = false,
  }) => relay.sign(
    kind: 39002,
    author: author,
    createdAt: _base + at,
    tags: [
      ['d', _channel],
      if (withViewer) ['p', relay.pubkey],
      ['p', 'b' * 64],
      if (owner) ['p', this.owner.public, '', 'owner'],
      if (names != null) ['membership_authority', names],
    ],
  );

  /// The metadata the relay signs once [authority] holds the channel (none
  /// when null).
  NostrEvent metadata(nostr.Keys? authority, {int at = 0}) => relay.sign(
    kind: 39000,
    createdAt: _base + at,
    tags: [
      ['d', _channel],
      ['name', 'managed'],
      ['t', 'stream'],
      ['private'],
      ['P', owner.public],
      if (authority != null) ['membership_authority', authority.public],
    ],
  );
}
