part of 'channels_provider.dart';

/// How many roster tags a list read parses before it lets the event loop run.
///
/// A large community's rosters hold over a hundred thousand tags. Parsed in
/// one go they hold the UI isolate long enough to lose a tap, so
/// [_readRosters] stops every this many tags. Rosters that fit in one slice
/// are parsed with no pause.
const _rosterSlice = 8000;

/// The slice [_readRosters] uses. Tests lower it to pause small rosters.
@visibleForTesting
int debugRosterSlice = _rosterSlice;

/// Lets the event loop run between two slices of [_readRosters]. Tests hold
/// it to act between slices.
@visibleForTesting
Future<void> Function() debugRosterPause = () =>
    Future<void>.delayed(Duration.zero);

/// What a list read takes from the membership snapshots it fetched.
class _Rosters {
  /// Each channel's members, in its snapshot's order.
  final members = <String, List<ChannelMember>>{};

  /// Each channel's count of distinct members, whatever their keys' case.
  final memberCounts = <String, int>{};
}

/// Waits for [reads] while [_readRosters] parses [events] in slices, and
/// returns both.
///
/// [reads] must already have sent its requests, so the first slice never
/// delays them. Once this returns or throws, the parse stops at its next
/// pause: a failed read leaves no work running. A parse error is observed
/// from the start and surfaces here, once.
Future<(T, _Rosters)> _withRosters<T>(
  List<NostrEvent> events,
  bool Function() retired,
  Future<T> reads,
) async {
  var ended = false;
  final rosters = _readRosters(events, () => ended || retired())..ignore();
  try {
    return (await reads, await rosters);
  } finally {
    ended = true;
  }
}

/// Parses kind:39002 membership snapshots, one per channel, a slice at a
/// time.
///
/// It reads only [events], so nothing that lands between two slices can
/// change the result, and the caller installs it in one go.
///
/// It stops at the first pause after [retired] turns true. The read it
/// serves can then never write, so the partial result goes unused.
Future<_Rosters> _readRosters(
  List<NostrEvent> events,
  bool Function() retired,
) async {
  final rosters = _Rosters();
  var budget = debugRosterSlice;
  for (final event in events) {
    final channelId = event.getTagValue('d');
    if (channelId == null) continue;
    final joinedAt = DateTime.fromMillisecondsSinceEpoch(
      event.createdAt * 1000,
      isUtc: true,
    );
    final members = <ChannelMember>[];
    final distinct = <String>{};
    for (final tag in event.tags) {
      if (budget-- == 0) {
        await debugRosterPause();
        if (retired()) return rosters;
        budget = debugRosterSlice - 1;
      }
      // NIP-29 member tags: `["p", <pubkey>, <relay>, <role>]`.
      if (tag.length < 2 || tag[0] != 'p') continue;
      members.add(
        ChannelMember(
          pubkey: tag[1],
          role: tag.length >= 4 ? tag[3] : 'member',
          joinedAt: joinedAt,
        ),
      );
      distinct.add(tag[1].toLowerCase());
    }
    rosters.members[channelId] = List.unmodifiable(members);
    rosters.memberCounts[channelId] = distinct.length;
  }
  return rosters;
}

/// Read access to the rosters the channel list loaded. In this part to keep
/// `channels_provider.dart` under the file-size ceiling.
extension ChannelRosterCache on ChannelsNotifier {
  /// Every cached roster, by channel id: what [cachedMembersForChannel]
  /// reads. Unmodifiable, and replaced by a new map whenever a roster is
  /// cached, so a value derived from it stays valid while the map is the same
  /// object.
  Map<String, List<ChannelMember>> get cachedMemberRosters =>
      _memberSnapshotsByChannelId;
}

/// Membership in private backing rooms, including rooms hidden from the list.
final channelViewerIsMemberProvider = Provider.autoDispose.family<bool, String>(
  (ref, channelId) {
    ref.watch(channelsProvider);
    final pubkey = ref.watch(myPubkeyProvider);
    return pubkey != null &&
        ref
            .read(channelsProvider.notifier)
            .cachedMembersForChannel(channelId)
            .any((member) => member.pubkey == pubkey);
  },
);

/// Null means the room membership has not been learned yet.
final huddleHistoryMembershipProvider = Provider.autoDispose
    .family<bool?, String>((ref, channelId) {
      ref.watch(channelsProvider);
      final pubkey = ref.watch(myPubkeyProvider);
      final notifier = ref.read(channelsProvider.notifier);
      final members = notifier._memberSnapshotsByChannelId[channelId];
      if (pubkey == null || !notifier._hasAuthoritativeMemberships) return null;
      if (members == null) return false;
      return members.any((member) => member.pubkey == pubkey);
    });

/// Portraits for inventory shortcuts reuse the directory's existing roster.
final pinMemberSnapshotProvider = Provider.autoDispose
    .family<List<ChannelMember>, String>((ref, channelId) {
      ref.watch(channelsProvider);
      return ref
          .read(channelsProvider.notifier)
          .cachedMembersForChannel(channelId);
    });
