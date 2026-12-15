import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'nostr_models.dart';
import 'relay_provider.dart';
import 'relay_session.dart';
import 'relay_signer.dart';

/// The member list signer each channel's relay-signed metadata settled, on
/// the active relay: its authority, or the relay when it names none. NIP-MA
/// fixes a channel's authority when the channel is created, so a later 39000
/// can't change it.
final _channelSignersProvider = Provider<Map<String, String>>((ref) {
  ref.watch(relayConfigProvider.select((c) => c.baseUrl));
  return {};
});

/// Who may sign a channel's kind:39002 on the active relay. The one owner of
/// that rule, so every member list read agrees.
///
/// A channel's list is signed by its membership authority when the relay
/// supports NIP-MA and the channel's relay-signed kind:39000 names exactly one
/// well-formed authority; otherwise by the relay. A list from any other key
/// never counts, including the relay's once the metadata names an authority.
class RosterTrust {
  RosterTrust._(this.relay, this.supported, this._signers);

  /// The key that signs the relay's own events (NIP-11 `self`).
  final String relay;

  /// The relay lists [membershipAuthorityExtension] in NIP-11. Without it a
  /// channel's list is always the relay's, whatever its metadata says.
  final bool supported;
  final Map<String, String> _signers;

  /// The signer [channelId]'s metadata has settled before, if any: without
  /// NIP-MA always the relay.
  String? knownSigner(String channelId) =>
      supported ? _signers[channelId] : relay;

  /// The key that signs [channelId]'s kind:39002, given its [metadata]: the
  /// kind:39000 the relay signed, or null when none is known. Metadata
  /// from any other key, or of another channel, names no one. The first
  /// signer a channel's metadata settles is kept.
  String signerFor(String channelId, NostrEvent? metadata) {
    if (!supported) return relay;
    if (metadata != null &&
        metadata.pubkey == relay &&
        metadata.getTagValue('d') == channelId) {
      _signers.putIfAbsent(
        channelId,
        () => metadataMembershipAuthority(metadata) ?? relay,
      );
    }
    return _signers[channelId] ?? relay;
  }
}

/// The active relay's signer rule. Fails, without keeping the failure, when
/// the relay's NIP-11 document can't be read: nothing can then tell a real
/// member list from a forged one, so a membership read must not act on it.
Future<RosterTrust> readRosterTrust(Ref ref) async {
  final relay = await readRelaySigner(ref);
  final supported = await readForgettingFailure(
    ref,
    relayMembershipAuthoritySupportProvider,
  );
  return RosterTrust._(relay, supported, ref.read(_channelSignersProvider));
}

/// Largest number of channels asked about in one metadata read.
const _metadataBatch = 100;

/// The newest kind:39000 the relay signed for each of [ids]. A channel the
/// relay returns nothing for is absent.
Future<Map<String, NostrEvent>> readRelayChannelMetadata(
  RelaySessionNotifier session,
  String relay,
  Iterable<String> ids, {
  bool strong = false,
}) async {
  final wanted = ids.toSet().toList();
  final latest = <String, NostrEvent>{};
  for (var i = 0; i < wanted.length; i += _metadataBatch) {
    final batch = wanted.skip(i).take(_metadataBatch).toList();
    final events = await session.queryRelay([
      NostrFilter(
        kinds: const [39000],
        authors: [relay],
        tags: {'#d': batch},
        // Room for a stale revision per channel, which a relay may still hold
        // from before it kept only the newest.
        limit: batch.length * 2,
        // Reads the writer pool, so a channel just created or joined is there.
        extensions: {if (strong) 'consistency': 'strong'},
      ),
    ]);
    for (final event in events) {
      final id = event.getTagValue('d');
      if (event.kind != 39000 || event.pubkey != relay || id == null) continue;
      if (!batch.contains(id)) continue;
      final current = latest[id];
      if (current == null || event.createdAt > current.createdAt) {
        latest[id] = event;
      }
    }
  }
  return latest;
}

/// The key that signs [channelId]'s kind:39002 on the active relay. Asks for
/// the channel's metadata only when the relay supports NIP-MA, and not
/// then either for a channel whose authority is already known.
Future<String> readRosterSigner(
  Ref ref,
  RelaySessionNotifier session,
  String channelId, {
  bool strong = false,
}) async {
  final trust = await readRosterTrust(ref);
  if (!trust.supported) return trust.relay;
  final known = trust.knownSigner(channelId);
  if (known != null) return known;
  final metadata = await readRelayChannelMetadata(session, trust.relay, [
    channelId,
  ], strong: strong);
  return trust.signerFor(channelId, metadata[channelId]);
}

/// Member lists a read accepted, and the channels whose lists it refused.
typedef MemberLists = ({List<NostrEvent> lists, Set<String> withheld});

/// Keeps the kind:39002 events in [candidates] that their channel's signer
/// signed.
///
/// Without NIP-MA that is the relay, and nothing is withheld. With it, each
/// channel's signer comes from its relay-signed metadata, read here for the
/// channels whose signer isn't known yet. A list from another key is
/// dropped, and so is one whose channel has no metadata to say who signs it
/// (unless the relay signed it, as it does for an ordinary channel).
///
/// `withheld` holds the channels whose signer couldn't be settled and that
/// had a list from some other key dropped: that list may be the real one, so
/// a caller must not purge such a channel. Once the signer is known, a list
/// from another key is plainly not the channel's and withholds nothing.
Future<MemberLists> acceptMemberLists(
  RelaySessionNotifier session,
  RosterTrust trust,
  Iterable<NostrEvent> candidates, {
  bool strong = false,
}) async {
  final lists = [
    for (final event in candidates)
      if (event.kind == 39002 && event.getTagValue('d') != null) event,
  ];
  if (!trust.supported) {
    return (
      lists: [
        for (final event in lists)
          if (isMemberListSignedBy(event, trust.relay)) event,
      ],
      withheld: const <String>{},
    );
  }
  final metadata = await readRelayChannelMetadata(session, trust.relay, [
    for (final event in lists)
      if (trust.knownSigner(event.getTagValue('d')!) == null)
        event.getTagValue('d')!,
  ], strong: strong);
  final accepted = <NostrEvent>[];
  final withheld = <String>{};
  for (final event in lists) {
    final id = event.getTagValue('d')!;
    final settled = trust.knownSigner(id) != null || metadata[id] != null;
    if (isMemberListSignedBy(event, trust.signerFor(id, metadata[id]))) {
      accepted.add(event);
    } else if (!settled) {
      withheld.add(id);
    }
  }
  return (lists: accepted, withheld: withheld);
}
