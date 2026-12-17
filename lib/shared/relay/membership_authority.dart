import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'nostr_models.dart';
import 'relay_author_provider.dart';
import 'relay_provider.dart';

/// The NIP-11 `supported_extensions` entry of a relay that lets a channel name
/// a membership authority (NIP-MA).
const membershipAuthorityExtension = 'buzz-membership-authority';

/// Whether the active relay lists [membershipAuthorityExtension] in NIP-11.
///
/// A document that can't be read is an error, which every reader takes as "not
/// supported": a relay that manages every list itself shows no authority. Not
/// kept past its last reader, so a failed read is asked again, and not retried
/// in the background.
final relayMembershipAuthoritySupportProvider =
    FutureProvider.autoDispose<bool>((ref) async {
      final relay = ref.watch(relayConfigProvider.select((c) => c.baseUrl));
      final info = await ref.watch(relayInformationProvider(relay).future);
      final extensions = info?['supported_extensions'];
      return extensions is List &&
          extensions.contains(membershipAuthorityExtension);
    }, retry: (_, _) => null);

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

/// A list's `membership_authority` value, once read. Boxed so that "no tag" is
/// remembered too.
final _authorities = Expando<({String? value})>();

/// The value of [list]'s first `membership_authority` tag, or null when it has
/// none, as [NostrEvent.getTagValue] reads it. Read once per list: a list
/// [readMembershipAuthorities] has seen costs nothing here.
String? membershipAuthorityOf(NostrEvent list) => (_authorities[list] ??= (
  value: list.getTagValue('membership_authority'),
)).value;

/// Reads the `membership_authority` tag of each of [lists] not yet read,
/// calling [pause] every [slice] tags, so a large roster without the tag isn't
/// scanned in one go. Later [membershipAuthorityOf] calls for them are free.
Future<void> readMembershipAuthorities(
  Iterable<NostrEvent> lists, {
  required int slice,
  required Future<void> Function() pause,
}) async {
  var scanned = 0;
  for (final list in lists) {
    if (_authorities[list] != null) continue;
    String? value;
    for (final tag in list.tags) {
      if (++scanned % slice == 0) await pause();
      if (tag.isNotEmpty &&
          tag[0] == 'membership_authority' &&
          tag.length > 1) {
        value = tag[1];
        break;
      }
    }
    _authorities[list] = (value: value);
  }
}

/// The list that counts for [channelId] among [lists], or null if the channel
/// has none. See [pickMemberLists].
NostrEvent? pickMemberList(String channelId, Iterable<NostrEvent> lists) =>
    pickMemberLists(
      lists.where((list) => list.getTagValue('d') == channelId),
    ).firstOrNull;
