import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../features/activity/activity_provider.dart';
import '../../../features/activity/inbox_item.dart';
import '../../../features/activity/inbox_local_state_provider.dart';
import '../../../features/activity/inbox_read_state.dart';
import '../../read_state/observed_unread_event.dart';
import '../../activity/feed_item.dart';
import '../../read_state/read_state_format.dart';
import '../../read_state/read_state_provider.dart';
import 'activity_carryover.dart';

bool hasInboxOverrides(Ref ref) =>
    ref.read(inboxLocalStateProvider.notifier).carryBaselines.isNotEmpty;

/// One budget per account binding. Membership changes can replace the
/// pending read even without a reconnect. Never restart the clock for them.
class CarryInboxWait {
  Timer? _deadline;
  Future<void>? _pending;

  // A replacement can succeed for DMs and fail for mentions, or vice versa.
  // Keep the original snapshot only until the one-time plan consumes it.
  (String?, HomeFeedResponse)? _held;

  void reset() {
    _held = null;
    _cancelWake();
  }

  List<InboxItem> takeRows(Ref ref) {
    final snapshot = _held;
    reset();
    if (snapshot != null &&
        snapshot.$1 != null &&
        snapshot.$1 == ref.read(activityProvider.notifier).carryScope) {
      return ref.read(carryInboxItemsProvider(snapshot.$2));
    }
    return ref.read(inboxItemsProvider);
  }

  void _cancelWake() {
    _deadline?.cancel();
    _deadline = null;
    _pending = null;
  }

  bool ready(Ref ref, void Function()? onReady) {
    if (!ref.exists(activityProvider) && !hasInboxOverrides(ref)) return true;
    final feed = ref.read(activityProvider);
    final held = feed.asData?.value;
    if (!feed.isLoading ||
        (held != null &&
            held.complete &&
            ref.read(activityProvider.notifier).coversCurrentDms(held))) {
      _cancelWake();
      return true;
    }
    // Never substitute an empty feed for a first result. Only bound the
    // extra wait when there is already a result we can carry.
    if (held != null) {
      _held ??= (ref.read(activityProvider.notifier).carryScope, held);
      _deadline ??= Timer(const Duration(seconds: 8), () => onReady?.call());
      if (!_deadline!.isActive) return true;
    }
    if (onReady != null) {
      final future = ref.read(activityProvider.future);
      if (_pending != future) {
        _pending = future;
        void wake() => Timer.run(() {
          if (_pending == future && _deadline?.isActive != false) onReady();
        });
        unawaited(
          future.then<void>((_) => wake(), onError: (Object _) => wake()),
        );
      }
    }
    return false;
  }
}

/// One pass over the listed Activity rows, then each channel's admitted
/// replies. Both sources can show the same thread.
class ThreadCarry {
  ThreadCarry(Ref ref, this.read, CarryInboxWait wait) {
    if (!ref.exists(activityProvider) && !hasInboxOverrides(ref)) return;
    final local = ref.read(inboxLocalStateProvider);
    final baselines = ref.read(inboxLocalStateProvider.notifier).carryBaselines;
    for (final item in wait.takeRows(ref)) {
      final channel = item.item.channelId;
      if (channel == null) continue;
      late final raw = inboxItemReadAt(
        item,
        markerOf: (key) => read.contexts[key],
      );
      late final legacyRoot = item.conversationId.startsWith('dm:')
          ? null
          : item.threadRootId;
      for (final id in groupedInboxItemIds(item)) {
        final baseline = baselines[id];
        if (baseline == null || raw > baseline) continue;
        final scope = local.unreadScopes[id];
        final root = scope == null
            ? legacyRoot
            : scope.startsWith(threadContextPrefix)
            ? scope.substring(threadContextPrefix.length)
            : null;
        if (root != null) {
          _add(channel, root);
        } else if (scope == null || scope == channel) {
          reopened.add(channel);
        }
      }
      for (final event in item.groupItems) {
        if (event.channelId != channel) continue;
        if (!isThreadReply(event.tags)) {
          if (item.conversationId == 'dm:$channel' &&
              read.contexts.containsKey(channel) &&
              !isInboxEventRead(event, markerOf: read.effectiveTimestamp)) {
            _unreadDms.add(channel);
          }
        }
        // A reply also sent to the channel has a separate thread row.
        // Its inbox read check only covers the channel and message.
        final root = threadReferenceOf(event.tags).rootId;
        if (root != null &&
            _stored(channel, root) &&
            (read.effectiveTimestamp(threadContextKey(root)) ?? 0) <
                event.createdAt &&
            (read.effectiveTimestamp(threadActivityContextKey(root)) ?? 0) <
                event.createdAt &&
            !isInboxEventRead(event, markerOf: read.effectiveTimestamp)) {
          _add(channel, root);
        }
      }
    }
  }

  final ReadStateState read;
  final _unreadDms = <String>{};
  final reopened = <String>{};
  final roots = <String, Set<String>>{};

  // Hidden DMs leave the directory, but Activity retains addressed mentions.
  List<CarryChannel> hiddenMentions(Set<String> hidden) => [
    for (final id in hidden)
      if (_unreadDms.contains(id) ||
          reopened.contains(id) ||
          roots.containsKey(id))
        CarryChannel(
          id: id,
          dm: true,
          rowUnread: _unreadDms.contains(id),
          reopened: reopened.contains(id),
          unreadThreads: roots[id] ?? const {},
        ),
  ];

  void _add(String channel, String root) => (roots[channel] ??= {}).add(root);

  bool _stored(String channel, String root) =>
      read.contexts.containsKey(channel) ||
      read.contexts.containsKey(threadContextKey(root)) ||
      read.contexts.containsKey(threadActivityContextKey(root));

  void observe(String channel, Map<String, ObservedUnreadEvent>? events) {
    if (events == null) return;
    final through = read.effectiveTimestamp(channel);
    for (final event in events.values) {
      if (through != null && event.createdAt <= through) continue;
      final root = event.rootId;
      if (root == null ||
          roots[channel]?.contains(root) == true ||
          !_stored(channel, root)) {
        continue;
      }
      final at = observedUnreadEventReadAt(
        event,
        channel,
        read.effectiveTimestamp,
      );
      if (at == null || at < event.createdAt) _add(channel, root);
    }
  }
}
