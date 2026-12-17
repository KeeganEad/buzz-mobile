import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'nostr_models.dart';

/// The NIP-11 `supported_extensions` entry of a relay that lets a channel name
/// a membership authority (NIP-MA).
const membershipAuthorityExtension = 'buzz-membership-authority';

/// Whether the relay at a base URL lists [membershipAuthorityExtension] in its
/// NIP-11 document: null until a document has been read for it.
///
/// Fed by the community's existing NIP-11 discovery, like the GIF capability,
/// so it costs no request of its own. Settings may ask for one lookup when it
/// has a manager to show and nothing is known yet; nothing retries.
final membershipAuthoritySupportProvider =
    NotifierProvider.family<MembershipAuthoritySupport, bool?, Uri>(
      (_) => MembershipAuthoritySupport(),
    );

class MembershipAuthoritySupport extends Notifier<bool?> {
  @override
  bool? build() => null;

  /// Takes [document], a NIP-11 document as read (anything not a JSON object
  /// counts as no support).
  void update(Object? document) {
    final extensions = document is Map
        ? document['supported_extensions']
        : null;
    state =
        extensions is List && extensions.contains(membershipAuthorityExtension);
  }

  /// A lookup that failed: unknown becomes "not supported", so settings stops
  /// holding room for a manager. A later document still updates it.
  void markUnreadable() => state ??= false;
}

/// Whether [a] is a newer list than [b], as NIP-01 picks a replaceable event:
/// the later `created_at`, then the lower id.
bool _newer(NostrEvent a, NostrEvent b) =>
    a.createdAt > b.createdAt ||
    (a.createdAt == b.createdAt && a.id.compareTo(b.id) < 0);

/// The kind:39002 list that counts for each channel in [lists], which may span
/// many channels. The one place that rule lives; every member list read uses
/// it.
///
/// A relay with NIP-MA answers a read that names no `authors` with every list
/// it holds for a channel: its own and the authority's. The mobile app trusts
/// the relay to serve them in good order, so whoever signed a list, the newest
/// one for a channel is its current membership: an owner's upgrade list is
/// newer than the relay's, a new authority's first list newer than the
/// upgrade or handoff list before it, and the relay signs a newer one after a
/// handoff to no authority. Nothing here checks a signature.
///
/// A handoff list naming no authority is never the membership: the relay
/// signs a newer list of its own in the same step (NIP-MA). When it is the
/// newest list someone can read, the relay is keeping its own from them, as
/// it does from a member it has since removed, so the channel has no list
/// for them. An older list doesn't stand in.
///
/// A list's `valid_until` tag is not read: mobile applies no expiry, so the
/// newest list counts whether or not that time has passed. Channels come
/// back in the order their newest list first appears.
List<NostrEvent> pickMemberLists(Iterable<NostrEvent> lists) {
  final newest = <String, NostrEvent>{};
  for (final list in lists) {
    final channelId = list.getTagValue('d');
    if (list.kind != 39002 || channelId == null) continue;
    final current = newest[channelId];
    if (current == null || _newer(list, current)) newest[channelId] = list;
  }
  return [
    for (final list in newest.values)
      if (membershipAuthorityOf(list) != 'none') list,
  ];
}

/// Whether a newer list may have replaced [list] without naming its reader:
/// its `membership_authority` names a key other than its own signer, as an
/// owner's upgrade list or an authority's handoff list does. The relay's lists
/// carry no tag and an authority's own lists name it, so neither needs a
/// second look.
bool mayBeSuperseded(NostrEvent list) {
  final authority = list.membershipAuthority;
  return authority != null && authority != list.pubkey;
}

/// The lists that count for [pubkey] among [named], lists that name them (a
/// `#p` read): the newest per channel ([pickMemberLists]), with each one that
/// [mayBeSuperseded] checked against the channel's newest list, which
/// [fetchNewest] reads by `d`. A channel whose newest list is another list
/// that leaves [pubkey] out is dropped; that list's tags are scanned with
/// [listNames], drawing on [budget]. When the newest is the `#p` list itself,
/// nothing is scanned.
Future<List<NostrEvent>> confirmMemberLists(
  Iterable<NostrEvent> named,
  String pubkey, {
  required Future<List<NostrEvent>> Function(Set<String> channelIds)
  fetchNewest,
  required TagBudget budget,
}) async {
  final picked = pickMemberLists(named);
  final recheck = {
    for (final list in picked)
      if (mayBeSuperseded(list)) ?list.getTagValue('d'),
  };
  if (recheck.isEmpty) return picked;
  final candidates = {for (final list in picked) list.id};
  final newest = await fetchNewest(recheck);
  return [
    for (final list in pickMemberLists([...picked, ...newest]))
      if (!recheck.contains(list.getTagValue('d')) ||
          candidates.contains(list.id) ||
          await listNames(list, pubkey, budget))
        list,
  ];
}

/// Each of [channelIds]' newest kind:39002, whoever signed it, read by `d`.
///
/// One query per [perRequest] channels, asking for two lists per channel; the
/// relay answers newest first, so a channel that appears at all appears with
/// its newest list. Only when an answer comes back full are the channels it
/// left out asked again, each on its own for two lists (so a tie on
/// `created_at` is still settled by NIP-01's lower id), ten to a request.
/// [query] is called for each request just before it is sent, so a caller
/// can check its refresh is still current each time.
Future<List<NostrEvent>> readNewestMemberLists(
  Iterable<String> channelIds,
  Future<List<NostrEvent>> Function(List<NostrFilter> filters) query, {
  bool strong = false,
  int perRequest = 100,
}) async {
  final extensions = strong
      ? const <String, Object?>{'consistency': 'strong'}
      : const <String, Object?>{};
  NostrFilter filter(List<String> ids, int limit) => NostrFilter(
    kinds: const [39002],
    tags: {'#d': ids},
    limit: limit,
    extensions: extensions,
  );
  List<List<T>> chunks<T>(List<T> items, int size) => [
    for (var start = 0; start < items.length; start += size)
      items.sublist(
        start,
        start + size > items.length ? items.length : start + size,
      ),
  ];

  Future<List<NostrEvent>> batch(List<String> ids) async {
    final limit = ids.length * 2;
    final events = await query([filter(ids, limit)]);
    if (events.length < limit) return events;
    final seen = {for (final event in events) event.getTagValue('d')};
    final missing = [
      for (final id in ids)
        if (!seen.contains(id)) id,
    ];
    final more = [
      for (final group in chunks(missing, 10))
        query([
          for (final id in group) filter([id], 2),
        ]),
    ];
    return [...events, for (final found in await Future.wait(more)) ...found];
  }

  final reads = [
    for (final ids in chunks(channelIds.toList(), perRequest)) batch(ids),
  ];
  return [for (final events in await Future.wait(reads)) ...events];
}

/// The value of [list]'s first `membership_authority` tag, or null when it has
/// none. Free for a list decoded from a relay answer
/// ([NostrEvent.membershipAuthority]).
String? membershipAuthorityOf(NostrEvent list) => list.membershipAuthority;

/// How many tags a scan reads before it lets the event loop run, shared by
/// every scan that draws on it: one budget for a whole refresh, so many
/// rosters together still pause every [slice] tags.
class TagBudget {
  TagBudget({required this.slice, required this.pause});
  final int slice;
  final Future<void> Function() pause;
  int _read = 0;

  /// Counts one tag; true when the slice is spent and the scan should
  /// [pause]. Synchronous, so a tag within the slice costs no continuation.
  bool spend() => ++_read % slice == 0;
}

/// Whether [list] names [pubkey] in a `p` tag. Scans the tags without building
/// member entries, drawing on [budget]; stops at the first match.
Future<bool> listNames(NostrEvent list, String pubkey, TagBudget budget) async {
  for (final tag in list.tags) {
    if (budget.spend()) await budget.pause();
    if (tag.length >= 2 && tag[0] == 'p' && tag[1] == pubkey) return true;
  }
  return false;
}

/// The list that counts for [channelId] among [lists], or null if the channel
/// has none. See [pickMemberLists].
NostrEvent? pickMemberList(String channelId, Iterable<NostrEvent> lists) =>
    pickMemberLists(
      lists.where((list) => list.getTagValue('d') == channelId),
    ).firstOrNull;
