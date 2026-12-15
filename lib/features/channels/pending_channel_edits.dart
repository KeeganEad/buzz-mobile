import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'channel.dart';
import 'channels_provider.dart';

/// A rename, archive, unarchive or delete this client has sent and shows
/// before the relay confirms it (see VISION_MOBILE.md, "Responsive UI").
///
/// Each edit is its own object, so the write that added it removes exactly
/// that edit when it settles, even when a later edit for the same
/// conversation is still pending.
final class PendingChannelEdit {
  PendingChannelEdit.rename(String this.name)
    : archived = null,
      deleted = false;
  PendingChannelEdit.archive({required bool this.archived})
    : name = null,
      deleted = false;
  PendingChannelEdit.delete() : name = null, archived = null, deleted = true;

  final String? name;
  final bool? archived;
  final bool deleted;

  /// [channel] as this edit shows it, or null when the edit removes it.
  Channel? applyTo(Channel channel) {
    if (deleted) return null;
    if (name case final name?) return channel.copyWith(name: name);
    if (archived case final archived?) {
      return channel.copyWith(
        archivedAt: archived ? channel.archivedAt ?? DateTime.now() : null,
      );
    }
    return channel;
  }
}

/// [channel] with its pending [edits] applied in the order they were sent, or
/// null when one of them deletes it.
Channel? applyPendingChannelEdits(
  Channel channel,
  List<PendingChannelEdit>? edits,
) {
  Channel? shown = channel;
  for (final edit in edits ?? const <PendingChannelEdit>[]) {
    shown = edit.applyTo(shown!);
    if (shown == null) return null;
  }
  return shown;
}

/// Edits sent from this client that the relay hasn't settled yet, by channel.
///
/// The relay-backed list in [channelsProvider] stays as the relay last
/// reported it. Screens show it through [listedChannelsProvider], which puts
/// these edits on top. A write that fails only removes its edit, so whatever
/// the relay reported meanwhile (such as a rename from another device) shows
/// instead of the value from before the edit.
class PendingChannelEdits
    extends Notifier<Map<String, List<PendingChannelEdit>>> {
  /// The latest write queued for each channel, so writes for one channel
  /// reach the relay in the order they were made (an archive, then its Undo).
  final _queues = <String, Future<void>>{};

  @override
  Map<String, List<PendingChannelEdit>> build() {
    // Edits belong to the community and identity that made them.
    ref.watch(channelsProvider.notifier);
    _queues.clear();
    return const {};
  }

  /// Shows [edit] for [channelId] at once, then runs [write] after any earlier
  /// write for that channel has settled. The edit is removed when [write]
  /// settles, whether it succeeds or fails; a failure propagates.
  Future<void> run(
    String channelId,
    PendingChannelEdit edit,
    Future<void> Function() write,
  ) {
    state = {
      ...state,
      channelId: [...?state[channelId], edit],
    };
    final previous = _queues[channelId] ?? Future<void>.value();
    final next = previous
        .catchError((Object _) {})
        .then((_) => write())
        .whenComplete(() => _remove(channelId, edit));
    final settled = next.catchError((Object _) {});
    _queues[channelId] = settled;
    unawaited(
      settled.whenComplete(() {
        if (identical(_queues[channelId], settled)) _queues.remove(channelId);
      }),
    );
    return next;
  }

  void _remove(String channelId, PendingChannelEdit edit) {
    if (!ref.mounted) return;
    final edits = state[channelId];
    if (edits == null || !edits.any((e) => identical(e, edit))) return;
    final rest = [
      for (final e in edits)
        if (!identical(e, edit)) e,
    ];
    state = {
      for (final entry in state.entries)
        if (entry.key != channelId) entry.key: entry.value,
      if (rest.isNotEmpty) channelId: rest,
    };
  }
}

final pendingChannelEditsProvider =
    NotifierProvider<
      PendingChannelEdits,
      Map<String, List<PendingChannelEdit>>
    >(PendingChannelEdits.new);

/// The channel list as screens show it: [channelsProvider] with this client's
/// [pendingChannelEditsProvider] applied. Unedited channels keep their
/// identity, so rows that didn't change don't rebuild.
final listedChannelsProvider = Provider<AsyncValue<List<Channel>>>((ref) {
  final channels = ref.watch(channelsProvider);
  final edits = ref.watch(pendingChannelEditsProvider);
  if (edits.isEmpty) return channels;
  return channels.whenData(
    (list) => [
      for (final channel in list)
        ?applyPendingChannelEdits(channel, edits[channel.id]),
    ],
  );
});
