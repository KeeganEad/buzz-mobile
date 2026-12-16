import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/relay/relay.dart';
import 'channel.dart';

/// Where a kind:39000 revision sits in the relay's order for its channel.
typedef ChannelMetadataRevision = ({int createdAt, String id});

/// Whether [a] replaces [b]: a later timestamp, or the lower event id on a
/// tie, as the relay orders parameterized-replaceable events.
bool isNewerChannelRevision(
  ChannelMetadataRevision a,
  ChannelMetadataRevision b,
) =>
    a.createdAt > b.createdAt ||
    (a.createdAt == b.createdAt && a.id.compareTo(b.id) < 0);

ChannelMetadataRevision channelRevisionOf(NostrEvent event) =>
    (createdAt: event.createdAt, id: event.id);

/// The name, description and archived state every screen shows for one
/// channel, before this client's pending edits.
@immutable
final class ChannelMetadataValue {
  const ChannelMetadataValue({
    required this.revision,
    required this.name,
    required this.description,
    this.archivedAt,
  });

  factory ChannelMetadataValue.fromEvent(NostrEvent event) {
    final data = ChannelData.fromEvent(event);
    return ChannelMetadataValue(
      revision: channelRevisionOf(event),
      name: data.name,
      description: data.description,
      // As in the channel list: metadata carries only the archived flag, so
      // the revision's time stands in for when it was archived.
      archivedAt: data.isArchived
          ? DateTime.fromMillisecondsSinceEpoch(
              event.createdAt * 1000,
              isUtc: true,
            )
          : null,
    );
  }

  /// The relay revision these values come from, kept when this client's
  /// accepted edits are written in.
  final ChannelMetadataRevision revision;
  final String name;
  final String description;
  final DateTime? archivedAt;

  bool get isArchived => archivedAt != null;

  /// [channel] showing these values; [channel] itself when it already does.
  Channel applyTo(Channel channel) =>
      channel.name == name &&
          channel.description == description &&
          channel.archivedAt == archivedAt
      ? channel
      : channel.copyWith(
          name: name,
          description: description,
          archivedAt: archivedAt,
        );
}

/// One shared value per channel for the current relay and signer, so the
/// list, directory rows, details, chat header and settings never disagree
/// (see VISION_MOBILE.md, "Responsive UI").
///
/// Fed only real kind:39000 revisions, from member, directory, details and
/// open reads; a revision replaces the value only when it is strictly newer
/// in the relay's order. An edit the relay accepted is written into the value
/// while it still holds the revision the edit was sent over, keeping that
/// revision, so a lagging replica's copy of it, which is not newer, can't
/// bring the old value back. A revision read meanwhile already holds the edit
/// or a newer change and is never overwritten.
class ChannelMetadataValues
    extends Notifier<Map<String, ChannelMetadataValue>> {
  int _scope = 0;
  final _readers = <String, int>{};

  /// The current relay and signer, to hand back to [offer] so a read started
  /// under another one is dropped.
  int get scope => _scope;

  @override
  Map<String, ChannelMetadataValue> build() {
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    ref.watch(myPubkeyProvider);
    _scope++;
    return const {};
  }

  /// Takes each channel's revision in [events] that is newer than its value.
  /// A [scope] from before a relay or signer switch drops them all.
  void offer(Iterable<NostrEvent> events, {int? scope}) {
    if (!ref.mounted || (scope != null && scope != _scope)) return;
    Map<String, ChannelMetadataValue>? next;
    for (final event in events) {
      if (event.kind != 39000) continue;
      final id = event.getTagValue('d');
      if (id == null) continue;
      final held = (next ?? state)[id]?.revision;
      if (held != null &&
          !isNewerChannelRevision(channelRevisionOf(event), held)) {
        continue;
      }
      (next ??= {...state})[id] = ChannelMetadataValue.fromEvent(event);
    }
    if (next != null) state = next;
  }

  /// Writes an edit the relay accepted into [channelId]'s value, when the
  /// value still holds the revision of [sentOver], the value when the edit
  /// was sent. Fields left null keep theirs.
  void fold(
    String channelId,
    ChannelMetadataValue? sentOver, {
    String? name,
    String? description,
    bool? archived,
    required DateTime now,
  }) {
    final held = state[channelId];
    if (!ref.mounted ||
        held == null ||
        sentOver == null ||
        held.revision != sentOver.revision) {
      return;
    }
    final folded = ChannelMetadataValue(
      revision: held.revision,
      name: name ?? held.name,
      description: description ?? held.description,
      archivedAt: switch (archived) {
        true => held.archivedAt ?? now,
        false => null,
        null => held.archivedAt,
      },
    );
    if (folded.name == held.name &&
        folded.description == held.description &&
        folded.archivedAt == held.archivedAt) {
      return;
    }
    state = {...state, channelId: folded};
  }

  /// Drops the values of channels outside [held] that no screen shows.
  void retain(Set<String> held) {
    bool kept(String id) => held.contains(id) || _readers.containsKey(id);
    if (state.keys.every(kept)) return;
    state = {
      for (final entry in state.entries)
        if (kept(entry.key)) entry.key: entry.value,
    };
  }

  void _addReader(String channelId) =>
      _readers.update(channelId, (count) => count + 1, ifAbsent: () => 1);

  void _removeReader(String channelId) {
    final count = _readers[channelId];
    if (count == null) return;
    if (count <= 1) {
      _readers.remove(channelId);
    } else {
      _readers[channelId] = count - 1;
    }
  }
}

final channelMetadataValuesProvider =
    NotifierProvider<ChannelMetadataValues, Map<String, ChannelMetadataValue>>(
      ChannelMetadataValues.new,
    );

/// [channelId]'s shared value. A screen watching it keeps the value held
/// after the channel leaves the list.
final channelMetadataValueProvider = Provider.autoDispose
    .family<ChannelMetadataValue?, String>((ref, channelId) {
      final values = ref.read(channelMetadataValuesProvider.notifier);
      values._addReader(channelId);
      ref.onDispose(() => values._removeReader(channelId));
      return ref.watch(
        channelMetadataValuesProvider.select((values) => values[channelId]),
      );
    });

/// [channel] showing its shared value, without pending edits.
Channel watchChannelMetadata(WidgetRef ref, Channel channel) =>
    ref.watch(channelMetadataValueProvider(channel.id))?.applyTo(channel) ??
    channel;
