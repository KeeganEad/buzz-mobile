part of 'channels_provider.dart';

/// Callers waiting for a membership answer, per notifier and channel. Kept
/// outside the class so `channels_provider.dart` stays under its line cap.
final _membershipWaits = Expando<Map<String, List<Completer<Membership?>>>>();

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
  /// row has no row to open yet, so it is published as unconfirmed, like an
  /// unchecked one. Returns whether any is unconfirmed: the read is then
  /// incomplete and retried.
  bool _publishMemberships(Iterable<String> withMetadata) {
    final described = withMetadata.toSet();
    _publishedOutcomes = Map.unmodifiable({
      for (final MapEntry(key: channelId, value: membership)
          in _memberOutcomes.entries)
        channelId:
            membership == Membership.joined && !described.contains(channelId)
            ? Membership.unconfirmed
            : membership,
    });
    return _publishedOutcomes.containsValue(Membership.unconfirmed);
  }

  Future<Membership?> _awaitMembership(String channelId) {
    final membership = membershipOf(channelId);
    if (membership != Membership.unconfirmed) return Future.value(membership);
    final wait = Completer<Membership?>();
    ((_membershipWaits[this] ??= {})[channelId] ??= []).add(wait);
    return wait.future;
  }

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

  /// Abandons every wait: its answer would belong to the previous scope.
  void _abandonMembershipWaits() => _membershipWaits[this]?.clear();
}
