import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/thread_summary.dart';

/// Watches one thread in an already-active channel cache. Reading a cold
/// channel must never start a channel timeline or issue a relay query.
typedef WatchCachedThreadSummary =
    ThreadSummary? Function(WidgetRef ref, String channelId, String rootId);

/// The app wires the channel cache at the composition root.
final watchCachedThreadSummaryProvider = Provider<WatchCachedThreadSummary>(
  (ref) =>
      (_, _, _) => null,
);
