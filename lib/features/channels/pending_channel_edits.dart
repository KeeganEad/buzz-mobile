import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/relay/relay.dart';
import 'channel.dart';
import 'channels_provider.dart';

/// A rename, description change, archive, unarchive or delete this client has
/// sent and shows before the relay accepts it (see VISION_MOBILE.md,
/// "Responsive UI").
///
/// Each edit is its own object, so the write that added it removes exactly
/// that edit when it fails, even when a later edit for the same conversation
/// is still pending.
final class PendingChannelEdit {
  PendingChannelEdit.details({this.name, this.description})
    : archived = null,
      deleted = false;
  PendingChannelEdit.archive({required bool this.archived})
    : name = null,
      description = null,
      deleted = false;
  PendingChannelEdit.delete()
    : name = null,
      description = null,
      archived = null,
      deleted = true;

  final String? name;
  final String? description;
  final bool? archived;
  final bool deleted;

  /// [channel] as this edit shows it, or null when the edit removes it.
  Channel? applyTo(Channel channel) {
    if (deleted) return null;
    if (archived case final archived?) {
      return channel.copyWith(
        archivedAt: archived ? channel.archivedAt ?? DateTime.now() : null,
      );
    }
    return channel.copyWith(name: name, description: description);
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

/// The fields a rejected save changed, offered again when the editor reopens.
/// A field it left alone is null, so the retry takes that field's current
/// value (such as a rename from another device).
typedef ChannelDetailsDraft = ({String? name, String? description});

/// Edits sent from this client that the relay hasn't accepted yet, by channel.
///
/// The relay-backed list in [channelsProvider] stays as the relay last
/// reported it, with accepted edits written into it on OK
/// ([ChannelsNotifierEdits]). Screens show it through
/// [listedChannelsProvider], which puts these edits on top. A write that
/// fails only removes its edit, so whatever the relay reported meanwhile
/// (such as a rename from another device) shows instead of the value from
/// before the edit. An accepted edit moves into [channelsProvider] in the
/// same step, so nothing flashes.
///
/// Edits, their write queues and failed drafts belong to one relay and
/// signer, and are dropped when either changes.
class PendingChannelEdits
    extends Notifier<Map<String, List<PendingChannelEdit>>> {
  /// The latest write queued for each channel, so writes for one channel
  /// reach the relay in the order they were made (an archive, then its Undo).
  final _queues = <String, Future<void>>{};
  final _failedDrafts = <String, ({int scope, ChannelDetailsDraft draft})>{};
  int _scope = 0;

  /// The current relay and signer, to hand back to [keepFailedDraft] so a
  /// draft from a save started under another one is dropped.
  int get scope => _scope;

  @override
  Map<String, List<PendingChannelEdit>> build() {
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    ref.watch(myPubkeyProvider);
    _scope++;
    _queues.clear();
    _failedDrafts.clear();
    return const {};
  }

  /// Shows [edit] for [channelId] at once, then runs [write] after any earlier
  /// write for that channel has settled. A failed write removes its edit and
  /// propagates; an accepted one moves into [channelsProvider].
  Future<void> run(
    String channelId,
    PendingChannelEdit edit,
    Future<void> Function() write,
  ) {
    final scope = _scope;
    state = {
      ...state,
      channelId: [...?state[channelId], edit],
    };
    final previous = _queues[channelId] ?? Future<void>.value();
    final next = previous
        .catchError((Object _) {})
        .then((_) {
          // A write queued before a relay or signer switch is never sent after it.
          if (scope != _scope || !ref.mounted) {
            throw ActiveCommunityChangedError(
              'The community or identity changed before this write was sent.',
            );
          }
          return write();
        })
        .catchError((Object error, StackTrace stackTrace) {
          // A write that fails after a switch belongs to the scope the user left.
          if (scope != _scope || !ref.mounted) {
            Error.throwWithStackTrace(
              ActiveCommunityChangedError(
                'The community or identity changed while this write was sent.',
              ),
              stackTrace,
            );
          }
          Error.throwWithStackTrace(error, stackTrace);
        });
    final settled = next.then(
      (_) {
        if (scope != _scope || !ref.mounted) return;
        _supersedeFailedDraft(channelId, edit);
        ref
            .read(channelsProvider.notifier)
            .noteConfirmedEdit(
              channelId,
              name: edit.name,
              description: edit.description,
              archived: edit.archived,
              deleted: edit.deleted,
            );
        _remove(channelId, edit);
        // As before this edit was instant, the list reloads after the write.
        // Shortly after an own edit, list reads go to the writer, so this one
        // can't bring the old value back.
        unawaited(ref.read(channelsProvider.notifier).refresh());
      },
      onError: (Object _) {
        if (scope == _scope && ref.mounted) _remove(channelId, edit);
      },
    );
    _queues[channelId] = settled;
    unawaited(
      settled.whenComplete(() {
        if (identical(_queues[channelId], settled)) _queues.remove(channelId);
      }),
    );
    return next;
  }

  /// Keeps a rejected save's text so the editor can offer it again, when the
  /// save started in the current [scope].
  void keepFailedDraft(
    String channelId,
    ChannelDetailsDraft draft, {
    required int scope,
  }) {
    if (ref.mounted && scope == _scope) {
      _failedDrafts[channelId] = (scope: scope, draft: draft);
    }
  }

  /// The rejected save's text for [channelId], if any, handed over once.
  ChannelDetailsDraft? takeFailedDraft(String channelId) {
    final kept = _failedDrafts.remove(channelId);
    return kept?.scope == _scope ? kept?.draft : null;
  }

  /// A later accepted save supersedes the fields of a rejected save's text it
  /// set; the rest stays for the editor.
  void _supersedeFailedDraft(String channelId, PendingChannelEdit edit) {
    final kept = _failedDrafts[channelId];
    if (kept == null) return;
    final rest = (
      name: edit.name == null ? kept.draft.name : null,
      description: edit.description == null ? kept.draft.description : null,
    );
    if (rest.name == null && rest.description == null) {
      _failedDrafts.remove(channelId);
    } else {
      _failedDrafts[channelId] = (scope: kept.scope, draft: rest);
    }
  }

  void _remove(String channelId, PendingChannelEdit edit) {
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

/// [channel] as a screen opened on it shows it now: its name, description
/// and archived state from the relay list's entry when the list has it as
/// joined (an unjoined entry comes from the saved directory and may be older
/// than [channel]), then this client's pending edits on top. The rest comes from [channel], which
/// may know more than the list (such as a DM that just grew). A screen
/// holding a snapshot uses this so a rejected edit or another device's change
/// replaces what the snapshot captured.
Channel watchShownChannel(WidgetRef ref, Channel channel) {
  final listed = ref.watch(
    channelsProvider.select((channels) {
      for (final listed in channels.value ?? const <Channel>[]) {
        if (listed.id == channel.id) return listed;
      }
      return null;
    }),
  );
  final base = listed == null || !listed.isMember
      ? channel
      : channel.copyWith(
          name: listed.name,
          description: listed.description,
          archivedAt: listed.archivedAt,
        );
  return applyPendingChannelEdits(
        base,
        ref.watch(pendingChannelEditsProvider.select((e) => e[channel.id])),
      ) ??
      base;
}
