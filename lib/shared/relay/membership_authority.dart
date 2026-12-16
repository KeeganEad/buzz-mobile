import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'membership_chain.dart';
import 'nostr_models.dart';
import 'relay_session.dart';
import 'relay_signer.dart';

/// A channel's current member list, and whether its signer is settled.
///
/// [list] is null when no list the chain accepts was found. [settled] is
/// false while the relay's metadata names a signer the chain hasn't been able
/// to follow to: a change nothing signed has proved, so a caller must not act
/// on the channel having no list.
typedef ChannelRoster = ({NostrEvent? list, bool settled});

/// Most signer changes one read follows. A channel that moved further is
/// unsettled for that read, and settles on the next.
const _maxHops = 16;

/// What walking a channel's chain read: every list, and whether the walk
/// ended where a signer had no handoff to show (the current one), not at the
/// bound.
typedef ChainRead = ({List<NostrEvent> seen, bool complete});

/// Who may sign a channel's kind:39002 on the active relay. The one owner of
/// that rule, so every member list read agrees.
///
/// On a relay without NIP-MA that is always the relay. On one with it, a
/// channel starts with the signer its relay-signed kind:39000 names (its one
/// well-formed authority, or the relay), and from then on moves only through
/// signed lists (NIP-MA, Changing authorities):
///
/// - The signer's own list that names the next authority, or `none` for the
///   relay, hands the channel on. The relay's lists never move it.
/// - While the relay signs, an owner's list that names an authority upgrades
///   the channel. The owner holds `owner` in the newest list the relay
///   signed; with none read yet, only the channel's creator may.
/// - Any other key's list, an outgoing authority's, and one not newer than
///   the newest accepted list count for nothing.
///
/// Metadata that names a different signer doesn't move it; it makes the
/// read look for the signed list that did, and leaves the channel unsettled
/// if there is none.
///
/// This differs from NIP-MA's reader on purpose: that reader pins a key from
/// outside the relay. Mobile reads discovery from the relay, so its owner
/// check rests on the relay's lists, and a creator, which only the relay
/// names, is trusted just until a list names the owners. It also keeps its
/// chain in memory for the session: no `valid_until`, no durable newest
/// list, and no lists set aside for being in the future.
class RosterTrust {
  RosterTrust._(this.relay, this.supported, this._chains);

  /// The key that signs the relay's own events (NIP-11 `self`).
  final String relay;

  /// The relay lists [membershipAuthorityExtension] in NIP-11. Without it a
  /// channel's list is always the relay's, whatever its metadata says.
  final bool supported;
  final ChannelChains _chains;

  /// The channels whose signer, or whose next possible step, changed.
  Stream<String> get changes => _chains.changes;

  /// The signer [channelId] is at, if its chain has been seeded: without
  /// NIP-MA always the relay.
  String? knownSigner(String channelId) =>
      supported ? _chains.signer(channelId) : relay;

  /// The key that signs [channelId]'s kind:39002, given its [metadata]: the
  /// kind:39000 the relay signed, or null when none is known. Metadata from
  /// any other key, or of another channel, names no one. It seeds a channel
  /// the chain has not seen and never moves one it has.
  String signerFor(String channelId, NostrEvent? metadata) {
    if (!supported) return relay;
    if (_isRelayMetadata(channelId, metadata)) {
      _chains.seed(
        channelId,
        metadataMembershipAuthority(metadata) ?? relay,
        creator: metadata!.getTagValue('P'),
      );
    }
    return _chains.signer(channelId) ?? relay;
  }

  bool _isRelayMetadata(String channelId, NostrEvent? metadata) =>
      metadata != null &&
      metadata.kind == 39000 &&
      metadata.pubkey == relay &&
      metadata.getTagValue('d') == channelId;

  /// Whether the relay's [metadata] names a signer other than the one the
  /// chain is at: the relay moved the channel and no list read yet shows how.
  bool contradicts(String channelId, NostrEvent? metadata) {
    final signer = _chains.signer(channelId);
    if (!supported ||
        signer == null ||
        !_isRelayMetadata(channelId, metadata)) {
      return false;
    }
    final tag = authorityTagOf(metadata!);
    if (!tag.wellFormed) return false;
    final named = tag.value == null || tag.value == 'none' ? relay : tag.value;
    return named != signer;
  }

  /// The keys whose kind:39002 for [channelId] may be its next step: its
  /// signer and, while the relay signs, the keys that may upgrade it.
  Set<String> authorsFor(String channelId) =>
      supported ? _chains.watched(relay, channelId) : {relay};

  /// [authorsFor] once [channelId]'s signer is settled: read from its
  /// relay-signed metadata, and followed to wherever the relay says it moved,
  /// so a listener starts with the keys that can say what happens next.
  Future<Set<String>> watchedAuthors(
    RelaySessionNotifier session,
    String channelId,
  ) async {
    if (supported) {
      final metadata = (await readRelayChannelMetadata(session, relay, [
        channelId,
      ]))[channelId];
      signerFor(channelId, metadata);
      if (contradicts(channelId, metadata)) {
        await readChain(session, channelId);
      }
    }
    return authorsFor(channelId);
  }

  /// Feeds [lists] to [channelId]'s chain, oldest first, and returns those
  /// that counted. A list that counted may have moved the signer.
  List<NostrEvent> follow(String channelId, Iterable<NostrEvent> lists) {
    final own = [
      for (final list in lists)
        if (list.kind == 39002 && list.getTagValue('d') == channelId) list,
    ];
    if (!supported) {
      return [
        for (final list in own)
          if (isMemberListSignedBy(list, relay)) list,
      ];
    }
    own.sort(
      (a, b) => a.createdAt != b.createdAt
          ? a.createdAt.compareTo(b.createdAt)
          : b.id.compareTo(a.id),
    );
    return [
      for (final list in own)
        if (_counts(channelId, list)) list,
    ];
  }

  // A channel with no metadata to seed it still has the relay's list, as an
  // ordinary one does; nothing else is trusted for it.
  bool _counts(String channelId, NostrEvent list) =>
      _chains.signer(channelId) == null
      ? list.pubkey == relay
      : _chains.follow(relay, channelId, list);

  /// Whether [channelId] has a signer but no accepted list yet, so its
  /// membership is not known: it can't be called empty or left.
  bool needsEntry(String channelId) =>
      supported && _chains.needsEntry(relay, channelId);

  /// Whether [channelId]'s membership may be replaced by a list its signer
  /// has yet to publish, or hasn't been read since a handoff or upgrade, so a
  /// read must look for it.
  bool provisional(String channelId) =>
      supported && _chains.provisional(channelId);

  /// The lists in [lists] that are [channelId]'s current one: what [follow]
  /// accepts, minus the ones a newer accepted list replaced.
  List<NostrEvent> current(String channelId, Iterable<NostrEvent> lists) {
    final counted = follow(channelId, lists);
    if (needsEntry(channelId)) return const [];
    final head = supported ? _chains.headId(channelId) : null;
    return head == null
        ? counted
        : [
            for (final list in counted)
              if (list.id == head) list,
          ];
  }

  /// Walks [channelId]'s chain from the signer this client knows: reads the
  /// lists of the keys that may sign its next step, follows them, and does
  /// it again from the new signer after each move, until a signer shows no
  /// handoff. A client that missed several handoffs ends at the current
  /// signer, since the relay keeps serving each handoff list. Only signed
  /// handoffs move it. Every move needs a newer list, so [_maxHops] is the
  /// bound; a walk that reaches it is not [ChainRead.complete].
  ///
  /// A chain seeded from metadata that names a signer who hasn't published
  /// has no list yet. It reads the signer's lists and the channel creator's:
  /// the creator's list that names the signer is the membership until the
  /// signer publishes, and the signer's own list replaces it. No other key's
  /// list is taken, so a channel can stay without one ([needsEntry]), which a
  /// caller must not read as empty.
  Future<ChainRead> readChain(
    RelaySessionNotifier session,
    String channelId, {
    bool strong = false,
  }) async {
    final seen = <String, NostrEvent>{};
    var complete = false;
    for (var hop = 0; hop < _maxHops; hop++) {
      final signer = knownSigner(channelId);
      final authors = supported ? _chains.readable(relay, channelId) : {relay};
      final events = [
        for (final event in await _fetchLists(
          session,
          channelId,
          authors,
          strong: strong,
        ))
          if (authors.contains(event.pubkey)) event,
      ];
      for (final event in events) {
        seen[event.id] = event;
      }
      follow(channelId, events);
      if (knownSigner(channelId) == signer) {
        complete = true;
        break;
      }
    }
    return (seen: seen.values.toList(), complete: complete);
  }

  /// [channelId]'s current member list. Reads its relay-signed metadata
  /// unless [metadata] is given, then the chain.
  Future<ChannelRoster> readRoster(
    RelaySessionNotifier session,
    String channelId, {
    bool strong = false,
    NostrEvent? metadata,
  }) async {
    if (!supported) {
      final lists = await _fetchLists(session, channelId, {
        relay,
      }, strong: strong);
      return (list: _newest(follow(channelId, lists)), settled: true);
    }
    metadata ??= (await readRelayChannelMetadata(session, relay, [
      channelId,
    ], strong: strong))[channelId];
    signerFor(channelId, metadata);
    final walk = await readChain(session, channelId, strong: strong);
    return (
      list: _newest(current(channelId, walk.seen)),
      settled:
          walk.complete &&
          !contradicts(channelId, metadata) &&
          !needsEntry(channelId),
    );
  }

  Future<List<NostrEvent>> _fetchLists(
    RelaySessionNotifier session,
    String channelId,
    Set<String> authors, {
    required bool strong,
  }) async {
    final filter = NostrFilter(
      kinds: const [39002],
      authors: authors.toList(),
      tags: {
        '#d': [channelId],
      },
      // One list per key, which is all a relay keeps.
      limit: authors.length,
      extensions: {if (strong) 'consistency': 'strong'},
    );
    // Only the relay's HTTP query path honors a strong read.
    final events = strong
        ? await session.queryRelay([filter])
        : await session.fetchHistory(filter);
    return [
      for (final event in events)
        if (event.kind == 39002 && event.getTagValue('d') == channelId) event,
    ];
  }

  static NostrEvent? _newest(Iterable<NostrEvent> lists) {
    NostrEvent? newest;
    for (final list in lists) {
      if (newest == null ||
          list.createdAt > newest.createdAt ||
          (list.createdAt == newest.createdAt &&
              list.id.compareTo(newest.id) < 0)) {
        newest = list;
      }
    }
    return newest;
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
  return RosterTrust._(relay, supported, ref.read(channelChainsProvider));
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

/// [channelId]'s current member list on the active relay, following the
/// channel through any change of authority (see [RosterTrust]). Fails when the
/// relay can't be read.
Future<ChannelRoster> readChannelRoster(
  Ref ref,
  RelaySessionNotifier session,
  String channelId, {
  bool strong = false,
  NostrEvent? metadata,
}) async => (await readRosterTrust(
  ref,
)).readRoster(session, channelId, strong: strong, metadata: metadata);

/// Member lists a read accepted, and the channels whose lists it refused.
typedef MemberLists = ({List<NostrEvent> lists, Set<String> withheld});

/// Keeps the kind:39002 events in [candidates] that are their channel's
/// current list: the newest one its chain accepts.
///
/// Without NIP-MA that is the relay's, and nothing is withheld. With it, each
/// channel's chain starts from its relay-signed metadata, which is read here
/// for every channel, since it is also how a read learns that the relay has
/// moved one. A list from another key is dropped, and so is one from an outgoing
/// authority or older than the newest accepted. When the metadata names a
/// signer the chain isn't at, the channel's lists are read to find the
/// handoff or upgrade that moved it, which the candidates may not show: a
/// list that drops the viewer isn't among them. The chain moves only through
/// such a list.
///
/// `withheld` holds the channels whose signer isn't settled (no metadata to
/// seed it, or metadata that names a signer no list has proved) and that had
/// a list dropped: that list may be the real one, so a caller must not purge
/// such a channel. Once the signer is settled, a list from another key is
/// plainly not the channel's and withholds nothing.
Future<MemberLists> acceptMemberLists(
  RelaySessionNotifier session,
  RosterTrust trust,
  Iterable<NostrEvent> candidates, {
  bool strong = false,
}) async {
  final byChannel = <String, List<NostrEvent>>{};
  for (final event in candidates) {
    final id = event.getTagValue('d');
    if (event.kind == 39002 && id != null) {
      (byChannel[id] ??= []).add(event);
    }
  }
  if (!trust.supported) {
    return (
      lists: [
        for (final MapEntry(key: id, value: lists) in byChannel.entries)
          ...trust.follow(id, lists),
      ],
      withheld: const <String>{},
    );
  }
  // Every channel's metadata is read, not only new channels': a channel the
  // relay has moved since the last read still has a list from its old signer.
  final metadata = await readRelayChannelMetadata(
    session,
    trust.relay,
    byChannel.keys,
    strong: strong,
  );
  final accepted = <NostrEvent>[];
  final withheld = <String>{};
  for (final MapEntry(key: id, value: lists) in byChannel.entries) {
    trust.signerFor(id, metadata[id]);
    trust.follow(id, lists);
    // Metadata that names another signer means the channel has moved on, by
    // a handoff or upgrade the candidates may not show; and a chain with no
    // list of its signer yet needs it, which a read by `#p` never returns
    // once it leaves the viewer out, and which beats a creator's entry list;
    // and a newest list signed by an earlier key (a handoff or upgrade the
    // relay serves for good) is the viewer's only list until the signer's own
    // one is read, which the same `#p` read can't show once it drops them:
    // walk the chain.
    var complete = true;
    if (trust.contradicts(id, metadata[id]) || trust.provisional(id)) {
      complete = (await trust.readChain(session, id, strong: strong)).complete;
    }
    final current = trust.current(id, lists);
    accepted.addAll(current);
    final settled =
        complete &&
        trust.knownSigner(id) != null &&
        !trust.contradicts(id, metadata[id]) &&
        !trust.needsEntry(id);
    if (!settled && current.length < lists.length) withheld.add(id);
  }
  return (lists: accepted, withheld: withheld);
}
