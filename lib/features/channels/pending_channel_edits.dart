import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/relay/relay.dart';
import 'channel.dart';
import 'channels_provider.dart';

/// A rename, description change, archive, unarchive or delete this client has
/// sent and shows before the relay list reflects it (see VISION_MOBILE.md,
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

  /// The relay's publish time for the channel's metadata when this edit's
  /// write went out. Relay metadata newer than this supersedes the edit.
  /// Only relay-signed times are compared, never the phone's clock.
  DateTime? _baseline;

  /// Whether the relay accepted the write. Until then the edit always shows.
  bool _accepted = false;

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

  /// Whether the relay list entry [relay] (null when the list lacks the
  /// channel) settles this edit: relay metadata published after this edit's
  /// write went out, or, when no earlier edit for the channel is still held
  /// ([first]), the edit's own values. A later edit's values can match the
  /// relay only because an earlier edit hasn't shown yet (an Undo before its
  /// archive's republish), so only the first edit checks values.
  bool _settledBy(Channel? relay, {required bool first}) {
    if (relay == null) return true;
    if (_newer(relay.metadataAt, _baseline)) return true;
    if (!first || deleted) return false;
    if (archived case final archived?) return relay.isArchived == archived;
    return (name == null || relay.name == name) &&
        (description == null || relay.description == description);
  }
}

bool _newer(DateTime? time, DateTime? than) =>
    time != null && than != null && time.isAfter(than);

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

/// Edits sent from this client that the relay list doesn't reflect yet, by
/// channel.
///
/// The relay-backed list in [channelsProvider] stays as the relay last
/// reported it. Screens show it through [listedChannelsProvider], which puts
/// these edits on top. A write that fails only removes its edit, so whatever
/// the relay reported meanwhile (such as a rename from another device) shows
/// instead of the value from before the edit. An accepted edit stays until
/// the list shows its result or newer relay metadata for the channel, or the
/// app restarts.
///
/// Edits, their write queues and failed drafts belong to one relay and
/// signer, and are dropped when either changes.
class PendingChannelEdits
    extends Notifier<Map<String, List<PendingChannelEdit>>> {
  /// Delays before each confirmation fetch while an accepted edit waits for
  /// the list. After the last, held edits wait for a refresh that happens
  /// anyway (reconnect, resume, live metadata).
  @visibleForTesting
  static const confirmationDelays = [
    Duration(seconds: 30),
    Duration(seconds: 60),
    Duration(seconds: 120),
  ];

  /// The latest write queued for each channel, so writes for one channel
  /// reach the relay in the order they were made (an archive, then its Undo).
  final _queues = <String, Future<void>>{};
  final _failedDrafts = <String, ChannelDetailsDraft>{};
  Timer? _confirmation;
  int _confirmationAttempt = 0;
  int _scope = 0;

  @override
  Map<String, List<PendingChannelEdit>> build() {
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    ref.watch(myPubkeyProvider);
    _scope++;
    _queues.clear();
    _failedDrafts.clear();
    _stopConfirming();
    ref.onDispose(_stopConfirming);
    ref.listen(channelsProvider, (_, next) {
      if (next.value case final channels?) _reconcile(channels);
    });
    // Confirmation reads pause while disconnected; reconnecting resumes them.
    ref.listen(relaySessionProvider.select((s) => s.status), (_, status) {
      if (status == SessionStatus.connected &&
          _confirmation == null &&
          _holdsAccepted) {
        _scheduleConfirmation();
      }
    });
    return const {};
  }

  /// Shows [edit] for [channelId] at once, then runs [write] after any earlier
  /// write for that channel has settled. A failed write removes its edit and
  /// propagates; an accepted one keeps showing until the list reflects it.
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
          edit._baseline = _relayChannel(channelId)?.metadataAt;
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
        // A later accepted save supersedes a rejected save's text.
        if (edit.name != null || edit.description != null) {
          _failedDrafts.remove(channelId);
        }
        _accept(edit);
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

  /// Keeps a rejected save's text so the editor can offer it again.
  void keepFailedDraft(String channelId, ChannelDetailsDraft draft) {
    if (ref.mounted) _failedDrafts[channelId] = draft;
  }

  /// The rejected save's text for [channelId], if any, handed over once.
  ChannelDetailsDraft? takeFailedDraft(String channelId) =>
      _failedDrafts.remove(channelId);

  Channel? _relayChannel(String channelId) {
    final channels = ref.read(channelsProvider).value;
    if (channels == null) return null;
    for (final channel in channels) {
      if (channel.id == channelId) return channel;
    }
    return null;
  }

  void _accept(PendingChannelEdit edit) {
    edit._accepted = true;
    if (ref.read(channelsProvider).value case final channels?) {
      _reconcile(channels);
    }
    if (_holdsAccepted) {
      // A best-effort refresh; a failure keeps the edit for the next one.
      unawaited(ref.read(channelsProvider.notifier).refresh());
      _confirmationAttempt = 0;
      _scheduleConfirmation();
    }
  }

  bool get _holdsAccepted =>
      state.values.any((edits) => edits.any((edit) => edit._accepted));

  /// Drops accepted edits the relay [channels] list now reflects. An earlier
  /// edit settled by newer metadata moves later edits' baselines up to it, so
  /// an archive's own republish doesn't count as superseding its Undo.
  void _reconcile(List<Channel> channels) {
    if (state.isEmpty) return;
    final byId = {for (final channel in channels) channel.id: channel};
    var changed = false;
    final next = <String, List<PendingChannelEdit>>{};
    for (final MapEntry(key: channelId, value: edits) in state.entries) {
      final relay = byId[channelId];
      final kept = <PendingChannelEdit>[];
      DateTime? settledAt;
      for (final edit in edits) {
        if (settledAt != null && !_newer(edit._baseline, settledAt)) {
          edit._baseline = settledAt;
        }
        if (edit._accepted && edit._settledBy(relay, first: kept.isEmpty)) {
          changed = true;
          settledAt = relay?.metadataAt ?? settledAt;
        } else {
          kept.add(edit);
        }
      }
      if (kept.isNotEmpty) next[channelId] = kept;
    }
    if (changed) state = next;
    if (!_holdsAccepted) _stopConfirming();
  }

  void _scheduleConfirmation() {
    _confirmation?.cancel();
    if (_confirmationAttempt >= confirmationDelays.length) return;
    final scope = _scope;
    _confirmation = Timer(confirmationDelays[_confirmationAttempt++], () async {
      if (scope != _scope || !ref.mounted || !_holdsAccepted) return;
      if (ref.read(relaySessionProvider).status != SessionStatus.connected) {
        // Offline reads can't succeed, so this one doesn't count.
        _confirmationAttempt--;
        _confirmation = null;
        return;
      }
      try {
        // Unlike refresh, reports a refused or failed read, so a held edit
        // isn't judged against a list that didn't reload.
        final channels = await ref.read(channelsProvider.notifier).fetchFresh();
        if (scope != _scope || !ref.mounted) return;
        // A replica can still answer with older metadata, so a successful
        // read releases only the edits it shows settled.
        _reconcile(channels);
      } catch (error) {
        debugPrint('[PendingChannelEdits] confirmation fetch failed: $error');
      }
      if (scope == _scope && ref.mounted && _holdsAccepted) {
        _scheduleConfirmation();
      }
    });
  }

  void _stopConfirming() {
    _confirmation?.cancel();
    _confirmation = null;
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
/// and archived state from the relay list's entry when the list has one, then
/// this client's pending edits on top. The rest comes from [channel], which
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
  final base = listed == null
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
