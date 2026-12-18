part of 'channels_provider.dart';

/// Callers waiting for a membership answer, per notifier and channel. Kept
/// outside the class so `channels_provider.dart` stays under its line cap.
final _membershipWaits = Expando<Map<String, List<Completer<Membership?>>>>();

/// Channels joined without a kind:39000 row that already had their one
/// retry, per notifier.
final _retriedWithoutMetadata = Expando<Set<String>>();

/// A wait for a channel's membership answer ([ChannelsNotifier.
/// settledMembership]). [cancel] unregisters it, so a caller that stops
/// waiting leaves nothing behind; [future] then never completes.
class MembershipWait {
  const MembershipWait(this.future, this.cancel);

  final Future<Membership?> future;
  final void Function() cancel;
}

/// Waiting for a channel's membership answer: the list owns the waiting, and
/// its retries, so a caller only awaits [settledMembership].
extension ChannelMembershipWaits on ChannelsNotifier {
  /// Whether a link to [channelId] must wait for the list's answer: the
  /// published read couldn't settle its membership (unchecked, or joined
  /// before its row could be read), and [row] isn't a member row kept from
  /// before. A directory row doesn't count.
  bool awaitsMembership(String channelId, Channel? row) =>
      membershipOf(channelId) == Membership.unconfirmed &&
      !(row?.isMember ?? false);

  /// Publishes this pass's outcomes. A channel joined without a kind:39000
  /// row has no row to open yet: the first time, it is published as
  /// unconfirmed, like an unchecked one, so the read is retried once for it.
  /// Still without a row after that, it is published joined (settled), so
  /// nothing waits or retries on it for good. Returns whether any is
  /// unconfirmed: the read is then incomplete and retried.
  bool _publishMemberships(Iterable<String> withMetadata) {
    final described = withMetadata.toSet();
    final retried = _retriedWithoutMetadata[this] ??= {};
    final published = <String, Membership>{};
    for (final MapEntry(key: channelId, value: membership)
        in _memberOutcomes.entries) {
      if (membership != Membership.joined || described.contains(channelId)) {
        retried.remove(channelId);
        published[channelId] = membership;
      } else {
        published[channelId] = retried.add(channelId)
            ? Membership.unconfirmed
            : membership;
      }
    }
    retried.retainAll(_memberOutcomes.keys);
    _publishedOutcomes = Map.unmodifiable(published);
    return _publishedOutcomes.containsValue(Membership.unconfirmed);
  }

  MembershipWait _awaitMembership(String channelId) {
    final membership = membershipOf(channelId);
    if (membership != Membership.unconfirmed) {
      return MembershipWait(Future.value(membership), () {});
    }
    final wait = Completer<Membership?>();
    final waits = _membershipWaits[this] ??= {};
    (waits[channelId] ??= []).add(wait);
    return MembershipWait(wait.future, () {
      final forChannel = waits[channelId];
      if (forChannel == null) return;
      forChannel.remove(wait);
      if (forChannel.isEmpty) waits.remove(channelId);
    });
  }

  /// How many waits are registered, for tests.
  @visibleForTesting
  int get debugMembershipWaitCount => [
    for (final waits
        in _membershipWaits[this]?.values ??
            const <List<Completer<Membership?>>>[])
      ...waits,
  ].length;

  /// Answers every wait the published list now settles.
  void _settleMembershipWaits() {
    final waits = _membershipWaits[this];
    if (waits == null || waits.isEmpty) return;
    for (final channelId in [...waits.keys]) {
      final membership = membershipOf(channelId);
      if (membership == Membership.unconfirmed) continue;
      for (final wait in waits.remove(channelId)!) {
        wait.complete(membership);
      }
    }
  }

  /// Ends every wait on a scope change with no answer (null), so nothing is
  /// left waiting on the previous scope, and forgets the one-retry marks.
  void _abandonMembershipWaits() {
    _retriedWithoutMetadata[this]?.clear();
    final waits = _membershipWaits[this];
    if (waits == null) return;
    final ended = [for (final forChannel in waits.values) ...forChannel];
    waits.clear();
    for (final wait in ended) {
      wait.complete(null);
    }
  }
}
