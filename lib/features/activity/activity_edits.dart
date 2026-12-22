import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/activity/feed_item.dart';
import '../../shared/channels/edit_authority.dart';
import '../../shared/channels/message_edits.dart';
import '../../shared/relay/relay.dart';

const _editableKinds = {EventKind.streamMessage, EventKind.streamMessageV2};

/// [item] as its row shows it: with the text and tags of its latest permitted
/// edit. Reads and watches that message's edits, and what judges them, only
/// while [visible]. A hidden row keeps what it last showed.
FeedItem useEditedFeedItem(
  WidgetRef ref,
  FeedItem item, {
  required bool visible,
}) {
  final id = item.id.toLowerCase();
  final channelId = _editableKinds.contains(item.kind) ? item.channelId : null;
  useEffect(
    () => visible && channelId != null
        ? ref.read(activityEditsProvider.notifier).show(id, channelId)
        : null,
    [id, channelId, visible],
  );
  final shown = useRef(item);
  // Without edits, [useEditAuthority] watches and requests nothing.
  final found = visible
      ? ref.watch(activityEditsProvider.select((edits) => edits[id])) ??
            const <NostrEvent>[]
      : const <NostrEvent>[];
  final events = useMemoized(
    () => found.isEmpty
        ? found
        : [
            NostrEvent(
              id: item.id,
              pubkey: item.pubkey,
              createdAt: item.createdAt,
              kind: item.kind,
              tags: item.tags,
              content: item.content,
              sig: '',
            ),
            ...found,
          ],
    [found, item],
  );
  final authority = useEditAuthority(ref, events);
  final edit = latestMessageEdits(
    events,
    const {},
    agentOwners: authority.owners,
    relayPubkey: authority.relayKey,
  )[id];
  if (!visible) return shown.value.id == item.id ? shown.value : item;
  return shown.value = edit == null
      ? item
      : FeedItem(
          id: item.id,
          kind: item.kind,
          pubkey: item.pubkey,
          content: edit.content,
          createdAt: item.createdAt,
          channelId: item.channelId,
          channelName: item.channelName,
          tags: edit.tags,
          category: item.category,
        );
}

final _editScopeProvider = Provider(
  (ref) => (
    ref.watch(relayConfigProvider.select((c) => (c.baseUrl, c.nsec))),
    ref.watch(myPubkeyProvider),
  ),
);

/// The undeleted edits of the messages Activity rows have shown, by lowercase
/// message id.
final activityEditsProvider =
    NotifierProvider<ActivityEditsNotifier, Map<String, List<NostrEvent>>>(
      ActivityEditsNotifier.new,
    );

/// Reads edits for the rows on screen, [_batch] messages per request across
/// channels. Each message is read once, and again after a reconnect or
/// [refresh]. Live edits and deletions apply in between.
class ActivityEditsNotifier extends Notifier<Map<String, List<NostrEvent>>> {
  static const _batch = 32;

  late Object _scope;

  /// The message each mounted, visible row shows.
  var _shown = <Object, String>{};
  final _messages =
      <String, ({String channelId, Map<String, NostrEvent> edits})>{};
  final _messageOfEdit = <String, String>{};
  final _deleted = <String>{};
  final _read = <String>{};

  /// Messages whose last read may have left out older edits.
  final _partial = <String>{};

  /// Messages the running reads failed to read.
  final _failed = <String>{};
  final _changed = <String>{};
  var _reading = false;

  @override
  Map<String, List<NostrEvent>> build() {
    _scope = ref.watch(_editScopeProvider);
    // A new map, so rows and reads of the previous community can't reach it.
    _shown = {};
    _messages.clear();
    _messageOfEdit.clear();
    _deleted.clear();
    _read.clear();
    _partial.clear();
    _failed.clear();
    _changed.clear();
    _reading = false;
    ref.onDispose(
      ref
          .watch(relaySessionProvider.notifier)
          .addLiveEventObserver(_onLiveEvent),
    );
    ref.listen(relaySessionProvider.select((s) => s.status), (_, status) {
      if (status == SessionStatus.connected) refresh();
    });
    return const {};
  }

  /// Reads the message's edits if they aren't current. Call the result when
  /// its row leaves the screen.
  VoidCallback show(String messageId, String channelId) {
    final shown = _shown;
    final row = Object();
    shown[row] = messageId;
    _messages.putIfAbsent(messageId, () => (channelId: channelId, edits: {}));
    // Rows built in one frame share a request.
    scheduleMicrotask(_readShown);
    return () => shown.remove(row);
  }

  /// Reads the shown messages again, and the others when they next show.
  /// Until a read succeeds, rows keep the text they have.
  void refresh() {
    _read.clear();
    scheduleMicrotask(_readShown);
  }

  Future<void> _readShown() async {
    if (_reading) return;
    _failed.clear();
    final shown = _shown;
    bool current() =>
        ref.mounted &&
        identical(shown, _shown) &&
        ref.read(_editScopeProvider) == _scope;
    while (current() &&
        ref.read(relaySessionProvider).status == SessionStatus.connected) {
      final ids = shown.values
          .toSet()
          .difference(_read)
          .difference(_failed)
          .take(_batch)
          .toList();
      if (ids.isEmpty) return;
      _reading = true;
      _read.addAll(ids);
      try {
        await _readEdits(ids, current);
      } catch (error) {
        debugPrint('[Activity] reading edits failed: $error');
        // Read again on the next refresh, reconnect or shown row. A refresh
        // during this read has cleared [_read], so those ids go again now.
        if (current()) _failed.addAll(ids.where(_read.remove).toList());
      } finally {
        if (identical(shown, _shown)) _reading = false;
      }
    }
  }

  Future<void> _readEdits(List<String> ids, bool Function() current) async {
    final session = ref.read(relaySessionProvider.notifier);
    final channels = {for (final id in ids) _messages[id]!.channelId}.toList();
    final known = {for (final id in ids) ..._messages[id]!.edits.keys};
    final page = await session.queryRelay([
      NostrFilter(
        kinds: const [EventKind.streamMessageEdit],
        tags: {'#e': ids, '#h': channels},
        limit: NostrFilters.channelAuxLimit,
      ),
    ]);
    // The relay leaves deleted edits out, so ask only about known ones it no
    // longer returned: they may have been deleted while disconnected.
    final missing = known.difference({for (final edit in page) edit.id});
    var deletions = const <NostrEvent>[];
    if (missing.isNotEmpty && current()) {
      NostrFilter naming(Map<String, List<String>> channel) => NostrFilter(
        kinds: const [EventKind.deletion, EventKind.nip29DeleteEvent],
        tags: {'#e': missing.toList(), ...channel},
        limit: NostrFilters.channelAuxLimit,
      );
      // A deletion can be stored with no channel.
      deletions = await session.queryRelay([
        naming({'#h': channels}),
        naming(const {}),
      ]);
    }
    if (!current()) return;
    _publish({
      for (final edit in page) ?_add(edit),
      for (final deletion in deletions) ..._delete(deletion),
    });
    _partial.removeAll(ids);
    if (page.length < NostrFilters.channelAuxLimit) return;
    // A full page holds the newest edits. A message without one may have
    // older ones, so it stays unread. The others may too, which matters once
    // an edit they show is deleted.
    final found = {
      for (final edit in page)
        if (!_deleted.contains(edit.id)) editTargetId(edit.tags),
    };
    final rest = ids.toSet().difference(found);
    if (rest.length < ids.length) _read.removeAll(rest);
    _partial.addAll(ids);
  }

  void _onLiveEvent(NostrEvent event) {
    final changed = switch (event.kind) {
      EventKind.streamMessageEdit => [?_add(event)],
      EventKind.deletion || EventKind.nip29DeleteEvent => _delete(event),
      _ => const <String>[],
    };
    if (changed.isEmpty) return;
    // The session delivers a flush in one go, so it publishes once.
    if (_changed.isEmpty) {
      scheduleMicrotask(() {
        final changed = _changed.toSet();
        _changed.clear();
        if (ref.mounted) _publish(changed);
      });
    }
    _changed.addAll(changed);
  }

  /// Keeps [edit] if it is new and for a known message, which it returns.
  String? _add(NostrEvent edit) {
    final id = editTargetId(edit.tags);
    final message = _messages[id];
    if (id == null ||
        message == null ||
        message.channelId != edit.channelId ||
        message.edits.containsKey(edit.id) ||
        _deleted.contains(edit.id)) {
      return null;
    }
    message.edits[edit.id] = edit;
    _messageOfEdit[edit.id] = id;
    return id;
  }

  /// Drops the known edits [deletion] targets and returns their messages.
  List<String> _delete(NostrEvent deletion) {
    final edits = deletedEventIds([deletion]);
    // A read under way or another subscription can still bring them.
    _deleted.addAll(edits);
    final changed = <String>[];
    for (final edit in edits) {
      final id = _messageOfEdit.remove(edit);
      if (id == null) continue;
      _messages[id]!.edits.remove(edit);
      changed.add(id);
      if (_partial.contains(id) && _read.remove(id)) {
        scheduleMicrotask(_readShown);
      }
    }
    return changed;
  }

  void _publish(Iterable<String> changed) {
    if (changed.isEmpty) return;
    state = {
      ...state,
      for (final id in changed)
        if (_messages[id] case final message?) id: [...message.edits.values],
    };
  }
}
