/// How closely the viewer already relates to the people a search lists, from
/// the channel list and the rosters it loaded. Main Search ranks people by
/// this band before the name match, as desktop search does (buzz-app
/// `src/features/profiles/relationships.ts`).
library;

import 'package:flutter/foundation.dart';

import '../channels/channel.dart';
import '../channels/channel_management_provider.dart' show ChannelMember;

/// The one other participant of a listed DM.
const peopleBandDm = 0;

/// Any participant of a listed DM.
const peopleBandGroupDm = 1;

/// In the cached roster of a joined, live channel. Band 2 is desktop's
/// messageable agents, which main Search does not list from local sources.
const peopleBandSharedChannel = 3;

/// Everyone else.
const peopleBandNone = 4;

/// Most participant and roster entries one [peopleBands] call reads.
const peopleBandsEntryLimit = 20000;

/// How many times [peopleBands] has run, so a test can pin that a search
/// reuses the bands it has rather than reading every roster again.
@visibleForTesting
int debugPeopleBandsBuilt = 0;

/// The band of each person the viewer relates to. Lower is closer.
class PeopleBands {
  const PeopleBands._(this._bands);

  /// Nobody is related: every person is in [peopleBandNone].
  static const none = PeopleBands._({});

  /// Bands below [peopleBandNone], by lowercase public key.
  final Map<String, int> _bands;

  /// The band of [pubkey], in any letter case.
  int of(String pubkey) => _bands[pubkey.toLowerCase()] ?? peopleBandNone;
}

/// Whether [before] and [after] give the same [peopleBands] over the same
/// rosters: the same channels in the same order, each of the same kind,
/// joined and live as before, with the same participants. Linear in the
/// channels, and it reads no roster, so it is far cheaper than a rebuild.
bool sameBandChannels(List<Channel> before, List<Channel> after) {
  if (identical(before, after)) return true;
  if (before.length != after.length) return false;
  for (var i = 0; i < before.length; i++) {
    final was = before[i];
    final now = after[i];
    // A list change keeps the objects of the channels it did not touch.
    if (identical(was, now)) continue;
    if (was.id != now.id ||
        was.isDm != now.isDm ||
        was.isMember != now.isMember ||
        was.isArchived != now.isArchived ||
        !listEquals(was.participantPubkeys, now.participantPubkeys)) {
      return false;
    }
  }
  return true;
}

/// The viewer's relationship bands from the listed [channels] and the
/// [rosters] cached for them, by channel id.
///
/// DMs are read first, then joined, live channels in list order. At most
/// [peopleBandsEntryLimit] entries are read, so the cost is bounded however
/// large the rosters are: people only in rosters past the limit stay in
/// [peopleBandNone], and a DM is cut only after that many DM participants.
PeopleBands peopleBands({
  required List<Channel> channels,
  required Map<String, List<ChannelMember>> rosters,
  required String? viewer,
}) {
  debugPeopleBandsBuilt++;
  final self = viewer?.toLowerCase();
  final bands = <String, int>{};
  var read = 0;
  void lift(String pubkey, int band) {
    final known = bands[pubkey];
    if (known == null || band < known) bands[pubkey] = band;
  }

  for (final channel in channels) {
    if (!channel.isDm) continue;
    // The metadata names a DM's participants; its roster covers a DM whose
    // metadata names none.
    final others = <String>{};
    final roster = rosters[channel.id] ?? const <ChannelMember>[];
    for (final pubkey in channel.participantPubkeys.followedBy(
      roster.map((member) => member.pubkey),
    )) {
      if (++read > peopleBandsEntryLimit) return PeopleBands._(bands);
      final key = pubkey.toLowerCase();
      if (key != self) others.add(key);
    }
    final band = others.length == 1 ? peopleBandDm : peopleBandGroupDm;
    for (final key in others) {
      lift(key, band);
    }
  }
  for (final channel in channels) {
    if (channel.isDm || !channel.isMember || channel.isArchived) continue;
    for (final member in rosters[channel.id] ?? const <ChannelMember>[]) {
      if (++read > peopleBandsEntryLimit) return PeopleBands._(bands);
      final key = member.pubkey.toLowerCase();
      if (key != self) lift(key, peopleBandSharedChannel);
    }
  }
  return PeopleBands._(bands);
}
