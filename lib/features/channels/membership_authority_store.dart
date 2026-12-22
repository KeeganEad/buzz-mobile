import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/relay/relay.dart';
import 'channel.dart';

/// A channel's NIP-MA membership authority as one copy of its kind:39000
/// carried it, with that event's own `created_at` and id. A null authority
/// is a removal; a null revision is a copy restored from disk.
typedef MembershipAuthorityCopy = ({
  String? authority,
  ({int createdAt, String id})? revision,
});

/// Whether revision [a] is newer than [b], as NIP-01 picks a replaceable
/// event: the higher `created_at`, then the lower id. Any revision is newer
/// than none.
bool isNewerMetadataRevision(
  ({int createdAt, String id})? a,
  ({int createdAt, String id})? b,
) =>
    a != null &&
    (b == null ||
        a.createdAt > b.createdAt ||
        (a.createdAt == b.createdAt && a.id.compareTo(b.id) < 0));

/// Whether [event] is [channelId]'s channel metadata: a kind:39000 whose `d`
/// is [channelId]. Only such an event may set or remove a channel's manager;
/// every path that caches or applies one asks here first.
bool isChannelMetadataFor(NostrEvent event, String channelId) =>
    event.kind == 39000 && event.getTagValue('d') == channelId;

/// Whether [MembershipAuthorityStore] keeps a channel of [channelType] with
/// [labels]. DMs and Solo chats have no manager settings shows.
bool keepsMembershipAuthority(String channelType, List<String> labels) =>
    channelType != 'dm' &&
    !(channelType == 'stream' && labels.contains('buzz.solo'));

class _PendingOpen {
  int readers = 0;
  MembershipAuthorityCopy? newest;
}

/// Keeps the newest signed manager or removal for joined and opened channels
/// in one relay and signing identity. Also keeps that small record for private
/// and unlisted channels the relay returned, since discovery drops those rows
/// even when the membership list failed. Other unopened channels can use the
/// held directory. The store never grants access or supplies a channel row.
class MembershipAuthorityStore {
  // Rows carry just this token so they cannot retain the whole store.
  final scope = Object();

  // A lookup can still fail or return a private channel. Until an open
  // or join succeeds, keep discoverable rows only for pending readers.
  final _pending = <String, _PendingOpen>{};

  VoidCallback beginOpen(String id) {
    if (tracks(id)) return () {};
    final pending = _pending.putIfAbsent(id, _PendingOpen.new);
    pending.readers++;
    return () {
      if (--pending.readers == 0) _pending.remove(id);
    };
  }

  bool wantsMetadata(String id) =>
      tracks(id) || (_pending.isNotEmpty && _pending.containsKey(id));

  void acceptMetadata(
    NostrEvent event,
    ChannelData data, {
    bool joined = false,
  }) {
    if (!isChannelMetadataFor(event, data.id)) return;
    final retain = joined || data.isUnlisted || data.visibility == 'private';
    if (!retain && !wantsMetadata(data.id)) return;
    if (!keepsMembershipAuthority(data.channelType, data.labels)) return;
    accept(data.id, (
      authority: data.membershipAuthority,
      revision: (createdAt: event.createdAt, id: event.id),
    ), onlyTracked: !retain);
  }

  // A null entry tracks an opened snapshot until its first signed revision.
  final _copies = <String, MembershipAuthorityCopy?>{};
  bool tracks(String id) => _copies.containsKey(id);
  final _listeners = <String, List<VoidCallback>>{};

  /// The newest copy accepted for [channelId], if any.
  MembershipAuthorityCopy? operator [](String channelId) => _copies[channelId];

  /// Keeps [copy] for [channelId] if its revision is newer than the one held.
  /// Tells [channelId]'s listeners only when the copy held changes.
  void accept(
    String channelId,
    MembershipAuthorityCopy copy, {
    bool onlyTracked = false,
  }) {
    final pending = _pending[channelId];
    if (pending != null) {
      if (isNewerMetadataRevision(copy.revision, pending.newest?.revision)) {
        pending.newest = copy;
      }
      if (onlyTracked) return;
      // Promote the winner once. Later releases cannot discard a real open.
      _pending.remove(channelId);
      copy = pending.newest ?? copy;
    }
    if (copy.revision == null ||
        !isNewerMetadataRevision(copy.revision, _copies[channelId]?.revision)) {
      return;
    }
    _copies[channelId] = copy;
    final listeners = _listeners[channelId];
    if (listeners == null) return;
    for (final listener in [...listeners]) {
      listener();
    }
  }

  /// With [onlyTracked], skip unvisited directory rows before allocating a copy.
  void acceptChannel(Channel channel, {bool onlyTracked = false}) {
    if (onlyTracked && !wantsMetadata(channel.id)) return;
    if (!identical(channel.authorityScope, scope)) return;
    if (channel.isDm || channel.isSolo) return;
    if (channel.metadataRevision == null && !onlyTracked) {
      _copies.putIfAbsent(channel.id, () => null);
    }
    final copy = (
      authority: channel.membershipAuthority,
      revision: channel.metadataRevision,
    );
    accept(channel.id, copy, onlyTracked: onlyTracked);
  }

  /// Calls [listener] after each newer copy for [channelId]. Returns a
  /// function that stops it.
  VoidCallback listen(String channelId, VoidCallback listener) {
    (_listeners[channelId] ??= []).add(listener);
    return () {
      final listeners = _listeners[channelId];
      listeners?.remove(listener);
      if (listeners?.isEmpty ?? false) _listeners.remove(channelId);
    };
  }
}

/// Each relay and signer has its own revision history and details cache.
/// Returning to that pair reuses both for the life of the container.
final membershipAuthorityStoresProvider =
    Provider.family<MembershipAuthorityStore, (String, String?)>(
      (ref, _) => MembershipAuthorityStore(),
    );

final membershipAuthorityStoreProvider = Provider<MembershipAuthorityStore>((
  ref,
) {
  final relay = ref.watch(
    relayConfigProvider.select((config) => config.baseUrl),
  );
  final signer = ref.watch(myPubkeyProvider);
  return ref.watch(membershipAuthorityStoresProvider((relay, signer)));
});
