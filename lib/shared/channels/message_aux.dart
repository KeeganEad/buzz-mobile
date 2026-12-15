import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../features/channels/channel_messages_provider.dart'
    show readChannelMessageAux;
import '../home/home_feed_snapshot_storage.dart';
import '../relay/relay.dart';
import 'thread_events.dart';

/// A message whose reactions and edits a card or row reads.
typedef MessageAuxTarget = ({String channelId, String messageId});

// Cards built in one frame share a relay read. Providers for individual IDs
// retain their results while mounted when another card gains a message.
class RelayReadBatch {
  RelayReadBatch(this.fetch);
  final Future<List<NostrEvent>> Function(List<String>) fetch;
  final _pending = <String, Completer<List<NostrEvent>>>{};

  Future<List<NostrEvent>> read(String id) {
    if (_pending.isEmpty) scheduleMicrotask(_flush);
    return _pending.putIfAbsent(id, Completer<List<NostrEvent>>.new).future;
  }

  Future<void> _flush() async {
    final pending = Map.of(_pending);
    _pending.clear();
    final ids = pending.keys.toList();
    for (var i = 0; i < ids.length; i += 32) {
      final batch = ids.skip(i).take(32).toList();
      try {
        final events = await fetch(batch);
        for (final id in batch) {
          pending[id]!.complete(events);
        }
      } catch (error, stack) {
        for (final id in batch) {
          pending[id]!.completeError(error, stack);
        }
      }
    }
  }
}

final _auxBatchProvider = Provider.autoDispose.family<RelayReadBatch, String>((
  ref,
  channelId,
) {
  final session = ref.watch(relaySessionProvider.notifier);
  return RelayReadBatch(
    (ids) => readChannelMessageAux(session, channelId, ids, includeEdits: true),
  );
});

final messageAuxHistoryProvider = FutureProvider.autoDispose
    .family<List<NostrEvent>, MessageAuxTarget>((ref, target) async {
      ref.watch(relayConfigProvider);
      ref.watch(myPubkeyProvider);
      if (ref.read(relaySessionProvider).status != SessionStatus.connected) {
        ref.watch(
          relaySessionProvider.select(
            (s) => s.status == SessionStatus.connected,
          ),
        );
        return const [];
      }
      final index = ref.watch(_messageAuxIndexProvider);
      final snapshotScope = ref.read(homeFeedSnapshotScopeProvider);
      final keep = ref.keepAlive();
      index.reading++;
      try {
        final batch = await ref
            .watch(_auxBatchProvider(target.channelId))
            .read(target.messageId);
        final targeted = {
          for (final event in batch)
            if ((event.kind == EventKind.reaction ||
                    event.kind == EventKind.streamMessageEdit) &&
                event.tags.any(
                  (t) =>
                      t.length >= 2 &&
                      t.first == 'e' &&
                      t[1] == target.messageId,
                ))
              event.id: event,
        };
        for (final id in targeted.keys) {
          index.auxTargets[id] = target;
        }
        // Whichever surface finds the edit, Home's saved copy is stale.
        if (snapshotScope != null &&
            ref.mounted &&
            ref.read(homeFeedSnapshotScopeProvider) == snapshotScope &&
            targeted.values.any(
              (event) => event.kind == EventKind.streamMessageEdit,
            )) {
          pruneHomeFeedTargets(ref, {target.messageId});
        }
        return [
          ...targeted.values,
          for (final event in [...batch, ...index.pendingDeletes.values])
            if ((event.kind == EventKind.deletion ||
                    event.kind == EventKind.nip29DeleteEvent) &&
                (event.channelId == null ||
                    event.channelId == target.channelId) &&
                event.tags.any(
                  (t) =>
                      t.length >= 2 &&
                      t.first == 'e' &&
                      targeted.containsKey(t[1]),
                ))
              event,
        ];
      } catch (_) {
        keep.close();
        rethrow;
      } finally {
        if (--index.reading == 0) index.pendingDeletes.clear();
      }
    });

typedef MessageAuxObserver =
    void Function() Function(void Function(NostrEvent));
final messageAuxObserverProvider = Provider<MessageAuxObserver>(
  (ref) => ref.watch(relaySessionProvider.notifier).addLiveEventObserver,
);

/// One observer routes live changes only to messages requested in this session.
class _MessageAuxIndex {
  final messages = <String, MessageAuxTarget>{};
  final auxTargets = <String, MessageAuxTarget>{};
  final updates = <MessageAuxTarget, void Function(NostrEvent)>{};

  // A delete can arrive after a history request starts but before its
  // reaction IDs are indexed. Keep these only until the reads complete.
  final pendingDeletes = <String, NostrEvent>{};
  int reading = 0;

  void observe(NostrEvent event) {
    final deletion =
        event.kind == EventKind.deletion ||
        event.kind == EventKind.nip29DeleteEvent;
    if (!deletion &&
        event.kind != EventKind.reaction &&
        event.kind != EventKind.streamMessageEdit) {
      return;
    }
    if (deletion && reading > 0) pendingDeletes[event.id] = event;
    final targets = <MessageAuxTarget>{};
    for (final tag in event.tags) {
      if (tag.length < 2 || tag.first != 'e') continue;
      final target = messages[tag[1]] ?? auxTargets[tag[1]];
      if (target == null ||
          (event.channelId != null && target.channelId != event.channelId)) {
        continue;
      }
      targets.add(target);
      if (!deletion) auxTargets[event.id] = target;
    }
    for (final target in targets) {
      updates[target]?.call(event);
    }
  }
}

final _messageAuxIndexProvider = Provider((ref) {
  ref.watch(relayConfigProvider);
  ref.watch(myPubkeyProvider);
  final index = _MessageAuxIndex();
  ref.onDispose(ref.watch(messageAuxObserverProvider)(index.observe));
  return index;
});

class _MessageLiveAux extends Notifier<Map<String, NostrEvent>> {
  _MessageLiveAux(this.target);
  final MessageAuxTarget target;

  @override
  Map<String, NostrEvent> build() {
    final index = ref.watch(_messageAuxIndexProvider);
    index.messages[target.messageId] = target;
    index.updates[target] = (event) {
      if (!state.containsKey(event.id)) state = {...state, event.id: event};
    };
    ref.onDispose(() => index.updates.remove(target));
    return const {};
  }
}

final messageLiveAuxProvider =
    NotifierProvider.family<
      _MessageLiveAux,
      Map<String, NostrEvent>,
      MessageAuxTarget
    >(_MessageLiveAux.new);

final messageAuxProvider = Provider.autoDispose
    .family<List<NostrEvent>, MessageAuxTarget>((ref, target) {
      final history =
          ref.watch(messageAuxHistoryProvider(target)).value ??
          const <NostrEvent>[];
      final live = ref.watch(messageLiveAuxProvider(target)).values;
      return mergeThreadEvents(history, live);
    });
