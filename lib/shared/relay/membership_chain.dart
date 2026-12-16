import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'nostr_models.dart';
import 'relay_provider.dart';

/// The newest member list a channel's chain accepted: its place in NIP-01's
/// order, who signed it and who holds `owner` in it.
@immutable
class _Head {
  const _Head(this.createdAt, this.id, this.signer, this.owners, this.entry);

  _Head.of(NostrEvent list, {bool entry = false})
    : this(list.createdAt, list.id, list.pubkey, {
        for (final member in membersFromEvent(list))
          if (member.role == 'owner') member.pubkey,
      }, entry);

  final int createdAt;
  final String id;
  final String signer;
  final Set<String> owners;

  /// Taken as the membership a silent signer inherited, not signed by the
  /// signer (see [ChannelChains.follow]). The signer's own lists replace it.
  final bool entry;

  /// NIP-01's order: a later `created_at`, or the same one and a lower id.
  bool isOlderThan(NostrEvent list) =>
      list.createdAt > createdAt ||
      (list.createdAt == createdAt && list.id.compareTo(id) < 0);
}

class _Chain {
  _Chain(this.signer, this.creator);

  /// The key whose lists count now: the relay, or the channel's authority.
  String signer;
  _Head? head;

  /// Who created the channel, as far as the relay has said. It may upgrade a
  /// channel no list has been read for.
  String? creator;
}

/// Who signs each channel's kind:39002 on one relay, and the newest list
/// that moved or kept it (NIP-MA, Changing authorities).
///
/// A channel's authority changes only through a signed list, so the chain
/// moves only on a list it can check: its signer's handoff (to a key, or
/// `none` for the relay), or, while the relay signs, an owner's upgrade. The
/// relay's own kind:39000 only seeds a channel the chain has never seen. The
/// rule has one owner: read it through `RosterTrust`.
class ChannelChains {
  final _chains = <String, _Chain>{};
  final _changes = StreamController<String>.broadcast();

  /// The channels whose signer, or the keys worth listening to for the next
  /// step, changed.
  Stream<String> get changes => _changes.stream;

  void dispose() => unawaited(_changes.close());

  /// The signer [channelId] is at, or null before it has been seeded.
  String? signer(String channelId) => _chains[channelId]?.signer;

  /// The id of the newest list [channelId]'s chain accepted.
  String? headId(String channelId) => _chains[channelId]?.head?.id;

  /// Whether [channelId]'s membership is unknown (see [follow]): it is seeded
  /// but no list has been accepted for it yet, or the relay signs it again
  /// (after a handoff to `none`) and the newest list is still the handoff
  /// list. NIP-MA (Handoff) has the relay sign its first list in the same
  /// step as that handoff, so one it hasn't shown this reader is one that
  /// doesn't list them, and a viewer it dropped can't read it. The handoff
  /// list, which the relay serves for good, can't speak for them.
  bool needsEntry(String relay, String channelId) {
    final chain = _chains[channelId];
    if (chain == null) return false;
    final head = chain.head;
    return head == null || (chain.signer == relay && head.signer != relay);
  }

  /// Whether [channelId]'s membership may still be replaced by a list its
  /// signer hasn't published, or one the client hasn't read: no list yet, only
  /// the creator's entry (see [follow]), or a newest list signed by another
  /// key than the signer now. That is a handoff or upgrade, which the relay
  /// serves for good and a `#p` read keeps returning while it names the
  /// viewer, even after the signer's own list drops them. A read looks for the
  /// signer's own list while this holds.
  bool provisional(String channelId) {
    final chain = _chains[channelId];
    if (chain == null) return false;
    final head = chain.head;
    return head == null || head.entry || head.signer != chain.signer;
  }

  /// Starts [channelId] at [signer], the key its relay-signed metadata names
  /// (the relay when it names none). Only the first call counts: from then on
  /// the signer moves through lists. Always records the [creator].
  void seed(String channelId, String signer, {String? creator}) {
    final chain = _chains[channelId];
    if (chain == null) {
      _chains[channelId] = _Chain(signer, creator);
      return;
    }
    if (chain.creator != null || creator == null) return;
    chain.creator = creator;
  }

  /// The keys a reader should listen to for [channelId]'s next step: its
  /// signer, and while the relay signs, whoever may upgrade it.
  Set<String> watched(String relay, String channelId) {
    final chain = _chains[channelId];
    if (chain == null) return {relay};
    return {
      chain.signer,
      if (chain.signer == relay) ...[
        ...?chain.head?.owners,
        ?(chain.head == null ? chain.creator : null),
      ],
    };
  }

  /// The keys whose lists may hold [channelId]'s current membership: those
  /// to listen to, and the key that signed the newest accepted list. That one
  /// is not the signer after a handoff or upgrade, whose list stays the
  /// membership until the next signer publishes.
  ///
  /// A chain seeded at an authority that has published nothing also reads the
  /// channel's creator, whose list may have handed the channel to it.
  Set<String> readable(String relay, String channelId) {
    final chain = _chains[channelId];
    return {
      ...watched(relay, channelId),
      ?chain?.head?.signer,
      if (chain != null &&
          chain.signer != relay &&
          (chain.head == null || chain.head!.entry))
        ?chain.creator,
    };
  }

  /// Whether [list], a kind:39002 for [channelId], counts: it is the newest
  /// list the chain accepted, or it becomes that now. A list that counts may
  /// move the signer.
  bool follow(String relay, String channelId, NostrEvent list) {
    final chain = _chains[channelId];
    if (chain == null) return false;
    final head = chain.head;
    if (head != null && list.id == head.id) return true;
    final tag = authorityTagOf(list);
    if (!tag.wellFormed) return false;
    final fromSigner = list.pubkey == chain.signer;
    final fromRelay = list.pubkey == relay;
    // A chain seeded at an authority that has published nothing has no list
    // of its own, and the list that handed the channel to it is the
    // membership until its first. Mobile trusts what the relay signed (the
    // metadata that names the authority, and its creator) but not a list's
    // own words, so only the channel's creator, which the relay's metadata
    // names, may vouch for it: its list that names the seeded authority is
    // the entry, the newest one winning. Any other key's handoff leaves the
    // channel without a head until the authority publishes. A chain seeded at
    // the relay has no entry at all: only the relay's own lists count. An
    // entry doesn't move the signer, and the authority's lists replace it.
    final entry = head == null || head.entry;
    if (entry &&
        !fromSigner &&
        chain.signer != relay &&
        chain.creator != null &&
        list.pubkey == chain.creator &&
        tag.value == chain.signer &&
        (head == null || head.isOlderThan(list))) {
      final before = watched(relay, channelId);
      chain.head = _Head.of(list, entry: true);
      if (!setEquals(before, watched(relay, channelId))) {
        _changes.add(channelId);
      }
      return true;
    }
    // The relay is trusted with its own lists, and signs several in a second.
    final newer =
        head == null ||
        (fromSigner && fromRelay
            ? list.createdAt >= head.createdAt
            : head.isOlderThan(list));
    if (!newer) return false;
    final next = tag.value;
    String? moveTo;
    if (fromSigner) {
      // The relay can't move a channel on its own say-so: its lists carry no
      // authority. Only the key that holds the channel can hand it on.
      if (!fromRelay && next != null) moveTo = next == 'none' ? relay : next;
    } else if (chain.signer == relay &&
        next != null &&
        next != 'none' &&
        _mayUpgrade(chain, list.pubkey)) {
      moveTo = next;
    } else {
      return false;
    }
    final before = watched(relay, channelId);
    chain.head = _Head.of(list);
    if (fromRelay && list.getTagValue('P') != null) {
      chain.creator = list.getTagValue('P');
    }
    if (moveTo != null && moveTo != chain.signer) chain.signer = moveTo;
    if (!setEquals(before, watched(relay, channelId))) {
      _changes.add(channelId);
    }
    return true;
  }

  /// Whether [key] may sign an upgrade: it holds `owner` in the newest list
  /// the relay signed, or created a channel no list has been read for.
  bool _mayUpgrade(_Chain chain, String key) {
    final head = chain.head;
    return head == null ? chain.creator == key : head.owners.contains(key);
  }
}

/// The chains of the active relay's channels, kept for the session.
final channelChainsProvider = Provider<ChannelChains>((ref) {
  ref.watch(relayConfigProvider.select((c) => c.baseUrl));
  final chains = ChannelChains();
  ref.onDispose(chains.dispose);
  return chains;
});
