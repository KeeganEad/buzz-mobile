import 'dart:async';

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

  /// A lookup that failed: unknown becomes "not supported". A later document
  /// still updates it.
  void markUnreadable() => state ??= false;

  bool _lookedUp = false;

  /// Asks [fetch] for the relay's NIP-11 document once, ever, while support is
  /// unknown. Reopening settings asks nothing more.
  void lookUpOnce(Future<Object?> Function() fetch) {
    if (_lookedUp || state != null) return;
    _lookedUp = true;
    fetch().then(update, onError: (_) => markUnreadable());
  }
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

/// The value of [list]'s first `membership_authority` tag, or null when it has
/// none. Free for a list decoded from a relay answer
/// ([NostrEvent.membershipAuthority]).
String? membershipAuthorityOf(NostrEvent list) => list.membershipAuthority;

/// Whether a newer list may have replaced [list] without naming its reader:
/// its `membership_authority` names a key other than its own signer, as an
/// owner's upgrade list or an authority's handoff list does. The relay's lists
/// carry no tag and an authority's own lists name it, so neither needs a
/// second look.
bool mayBeSuperseded(NostrEvent list) {
  final authority = list.membershipAuthority;
  return authority != null && authority != list.pubkey;
}

/// One relay request for member lists. Null when it failed in a way the read
/// can live with (a timeout): the channels it asked about keep the list that
/// named the reader, and nothing is purged on its account.
typedef MemberListQuery =
    Future<List<NostrEvent>?> Function(List<NostrFilter> filters);

/// What [readNewestMemberLists] found, and which channels it couldn't ask.
typedef NewestMemberLists = ({List<NostrEvent> lists, Set<String> failed});

/// The lists that count for [pubkey] among [named], lists that name them (a
/// `#p` read): the newest per channel ([pickMemberLists]), with each one that
/// [mayBeSuperseded] checked against the channel's newest list, which
/// [fetchNewest] reads by `d`. A channel whose newest list is another list
/// that leaves [pubkey] out is dropped, and [onReplaced] hears which `#p` list
/// was replaced, or [onKept] that it still counts; that newest list's tags are
/// scanned with [listNames], drawing on [budget]. When the newest is the `#p`
/// list itself, nothing is scanned. A `#p` list in [knownReplaced] is dropped
/// without asking again unless [recheckKnown] (the writer's read, which checks
/// every one). A channel [fetchNewest] couldn't ask about keeps its `#p` list,
/// unless that list was already found replaced: a failed check never brings a
/// confirmed removal back.
Future<List<NostrEvent>> confirmMemberLists(
  Iterable<NostrEvent> named,
  String pubkey, {
  required Future<NewestMemberLists> Function(Set<String> channelIds)
  fetchNewest,
  required TagBudget budget,
  Set<String> knownReplaced = const {},
  bool recheckKnown = false,
  void Function(String channelId, String listId)? onReplaced,
  void Function(String channelId)? onKept,
}) async {
  final picked = [
    for (final list in pickMemberLists(named))
      if (recheckKnown || !knownReplaced.contains(list.id)) list,
  ];
  final candidates = {
    for (final list in picked)
      if (mayBeSuperseded(list)) ?list.getTagValue('d'): list,
  };
  if (candidates.isEmpty) return picked;
  final newest = await fetchNewest(candidates.keys.toSet());
  final kept = <NostrEvent>[];
  for (final list in pickMemberLists([...picked, ...newest.lists])) {
    final channelId = list.getTagValue('d');
    final candidate = candidates[channelId];
    if (candidate == null) {
      kept.add(list);
    } else if (newest.failed.contains(channelId)) {
      if (!knownReplaced.contains(candidate.id)) kept.add(candidate);
    } else if (candidate.id == list.id ||
        await listNames(list, pubkey, budget)) {
      kept.add(list);
      onKept?.call(channelId!);
    } else {
      onReplaced?.call(channelId!, candidate.id);
    }
  }
  return kept;
}

/// Each of [channelIds]' newest kind:39002, whoever signed it, read by `d`.
///
/// One query per [perRequest] channels; the relay answers newest first, so a
/// channel that appears at all appears with its newest list. A single channel
/// asks for one list; a batch for two per channel, and only when its answer
/// comes back full are the channels it left out asked again, one list each,
/// ten to a request. Every request goes through [query], which may check that
/// the read is still current before sending. At most [maxFiltersInFlight]
/// filters are out at once across batches and retries, since each takes a
/// relay permit on a strong read. A request that fails leaves its channels in
/// `failed` rather than failing the read.
Future<NewestMemberLists> readNewestMemberLists(
  Iterable<String> channelIds,
  MemberListQuery query, {
  bool strong = false,
  int perRequest = 100,
  int maxFiltersInFlight = 10,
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
  final pool = _FilterPool(maxFiltersInFlight);
  final failed = <String>{};

  Future<List<NostrEvent>> ask(List<String> ids, List<NostrFilter> filters) =>
      pool.run(filters.length, () async {
        final events = await query(filters);
        if (events == null) failed.addAll(ids);
        return events ?? const [];
      });

  Future<List<NostrEvent>> batch(List<String> ids) async {
    final limit = ids.length == 1 ? 1 : ids.length * 2;
    final events = await ask(ids, [filter(ids, limit)]);
    if (ids.length == 1 || events.length < limit) return events;
    final seen = {for (final event in events) event.getTagValue('d')};
    final missing = [
      for (final id in ids)
        if (!seen.contains(id)) id,
    ];
    final more = [
      for (final group in chunks(missing, 10))
        ask(group, [
          for (final id in group) filter([id], 1),
        ]),
    ];
    return [...events, for (final found in await Future.wait(more)) ...found];
  }

  final reads = [
    for (final ids in chunks(channelIds.toList(), perRequest)) batch(ids),
  ];
  final lists = [for (final events in await Future.wait(reads)) ...events];
  return (lists: lists, failed: failed);
}

/// Runs work costing some number of filters, never more than [limit] filters
/// at once; work costing more than [limit] runs alone.
class _FilterPool {
  _FilterPool(this.limit);
  final int limit;
  int _inFlight = 0;
  final _waiting = <Completer<void>>[];

  Future<T> run<T>(int cost, Future<T> Function() work) async {
    while (_inFlight > 0 && _inFlight + cost > limit) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future;
    }
    _inFlight += cost;
    try {
      return await work();
    } finally {
      _inFlight -= cost;
      for (final turn in [..._waiting]) {
        turn.complete();
      }
      _waiting.clear();
    }
  }
}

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

/// [channelId]'s newest list among [lists] by NIP-01, a handoff to `none`
/// included (which [pickMemberList] counts as no list), or null if it has none.
NostrEvent? newestListFor(String channelId, Iterable<NostrEvent> lists) {
  NostrEvent? newest;
  for (final list in lists) {
    if (list.kind != 39002 || list.getTagValue('d') != channelId) continue;
    if (newest == null || _newer(list, newest)) newest = list;
  }
  return newest;
}

/// The list that counts for [channelId] among [lists], or null if the channel
/// has none. See [pickMemberLists].
NostrEvent? pickMemberList(String channelId, Iterable<NostrEvent> lists) =>
    pickMemberLists(
      lists.where((list) => list.getTagValue('d') == channelId),
    ).firstOrNull;
