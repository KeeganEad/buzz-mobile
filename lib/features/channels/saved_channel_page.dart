import 'dart:async';
import 'dart:isolate';

import 'package:flutter/scheduler.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/channels/saved_message_store.dart';
import '../../shared/relay/relay.dart';
import '../../shared/relay/relay_author_provider.dart';
import '../../shared/relay/channel_event_order.dart';
import '../../shared/relay/channel_window.dart';

typedef SavedChannelPreview = ({
  List<NostrEvent> events,
  Map<String, ChannelWindowThreadSummary> summaries,

  /// No edit or deletion has removed a row from the page since history
  /// saved it, so it has no hole between its rows.
  bool gapless,

  /// For a page a catch-up extended, the [savedMessagePreviewRevisionProvider]
  /// value it was read at. A later prune changes it, so a mounted preview
  /// stops being gapless. A prune leaves any other page gapless.
  Object? revision,
});

/// A disk page goes straight to the view. The live notifier can replace the
/// preview without ever folding its old rows into current relay history.
final savedChannelPreviewProvider = FutureProvider.autoDispose
    .family<SavedChannelPreview?, String>((ref, channelId) {
      // Read, not watched: a prune must not reload the rows on screen.
      final revision = ref.read(savedMessagePreviewRevisionProvider(channelId));
      return _readSavedPage(ref, (
        channelId: channelId,
        rootId: '',
      ), (saved) => _preparePreview(saved, revision));
    });

/// Replaced by every prune and invalidation of a channel's saved pages.
final savedMessagePreviewRevisionProvider = Provider.autoDispose
    .family<Object, String>((ref, channelId) => Object());

final savedThreadPreviewProvider = FutureProvider.autoDispose
    .family<List<NostrEvent>?, SavedMessagePage>((ref, page) {
      ref.watch(savedMessagePreviewRevisionProvider(page.channelId));
      return _readSavedPage(ref, page, (saved) => saved.events);
    });

void invalidateSavedMessagePreviews(Ref ref, String channelId) {
  ref.invalidate(savedChannelPreviewProvider(channelId));
  ref.invalidate(savedMessagePreviewRevisionProvider(channelId));
}

/// Retires the displayed thread pages as well as their old disk rows.
void pruneSavedMessageTargets(
  Ref ref,
  SavedMessageScope scope,
  String channelId,
  Set<String> targets, {
  bool edited = false,
}) {
  if (targets.isEmpty) return;
  ref
      .read(savedMessageStoreProvider)
      .removeChannelEvents(scope, channelId, targets, edited: edited);
  ref.invalidate(savedMessagePreviewRevisionProvider(channelId));
}

Future<T?> _readSavedPage<T>(
  Ref ref,
  SavedMessagePage page,
  FutureOr<T> Function(
    ({List<NostrEvent> events, bool gapless, bool extended}) saved,
  )
  prepare,
) async {
  final scope = ref.watch(savedMessageScopeProvider);
  if (scope == null) return null;
  final cache = ref.watch(savedMessageStoreProvider);
  var disposed = false;
  ref.onDispose(() => disposed = true);
  if (ref.read(relaySessionProvider).status == SessionStatus.connected) {
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  // A covered route can pause its listeners while the read finishes.
  // Retry retired tickets until this provider is disposed.
  while (!disposed) {
    final ticket = cache.capture(scope, page);
    final saved = await cache.readPage(ticket);
    if (disposed) return null;
    if (!cache.isCurrent(ticket)) continue;
    if (saved == null) return null;
    final preview = await prepare(saved);
    if (disposed) return null;
    if (cache.isCurrent(ticket)) return preview;
  }
  return null;
}

Future<SavedChannelPreview> _preparePreview(
  ({List<NostrEvent> events, bool gapless, bool extended}) saved,
  Object revision,
) async {
  final events = saved.events;
  // Built here: a copy back from the worker would be another object.
  final (rows, summaries) = await Isolate.run(() {
    final rows = <NostrEvent>[];
    final summaries = <String, ChannelWindowThreadSummary>{};
    for (final event in events) {
      if (event.kind == EventKind.channelThreadSummary) {
        // A malformed summary must not make its verified message unreadable.
        try {
          summaries[event.getTagValue('e')!] = parseChannelWindowThreadSummary(
            event,
          );
        } catch (_) {
          continue;
        }
      } else {
        rows.add(event);
      }
    }
    return (rows..sort(compareChannelTimelineEventsChronologically), summaries);
  });
  return (
    events: rows,
    summaries: summaries,
    gapless: saved.gapless,
    revision: saved.extended ? revision : null,
  );
}

final _savedMessageRelayAuthorProvider = FutureProvider<String?>((ref) async {
  final connected = ref.watch(
    relaySessionProvider.select(
      (state) => state.status == SessionStatus.connected,
    ),
  );
  if (!connected) return null;
  final origin = ref.watch(
    relayConfigProvider.select((config) => config.baseUrl),
  );
  try {
    return await ref.watch(relayAuthorProvider(origin).future);
  } catch (_) {
    return null;
  }
});

/// Persists only signed events that came from the completed relay read.
Future<void> saveMessagePage(
  Ref ref,
  SavedMessageStore store,
  SavedMessageTicket ticket,
  List<NostrEvent> events, {
  required bool Function() isCurrent,
  Future<List<NostrEvent>?> Function()? refreshEvents,
}) async {
  try {
    final root = await ref.read(savedMessageRootProvider.future);
    if (root == null || !isCurrent() || !store.isCurrent(ticket)) return;
    // Let the relay timeline paint before copying the page to the worker.
    await SchedulerBinding.instance.endOfFrame;
    if (!isCurrent() || !store.isCurrent(ticket)) return;
    final currentEvents = refreshEvents == null
        ? events
        : await refreshEvents();
    if (currentEvents == null) return;
    if (!isCurrent() || !store.isCurrent(ticket)) return;
    final author = currentEvents.isEmpty
        ? null
        : await ref.read(_savedMessageRelayAuthorProvider.future);
    if (!isCurrent() || !store.isCurrent(ticket)) return;
    await store.save(ticket, currentEvents, relayAuthor: author);
  } catch (_) {
    // Disk readiness and relay discovery are outside the live timeline path.
  }
}
