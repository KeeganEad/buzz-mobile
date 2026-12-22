part of '../activity_page.dart';

enum _ReadAction { swipe, menu }

/// A selection is held until the next tap. Explicit reads leave immediately.
typedef _HeldActivity = ({InboxItem item, _ReadAction? action, bool preview});

Map<InboxItem, _HeldActivity> _retainActivityRows(
  Map<String, _HeldActivity> opened,
  List<InboxItem> visibleItems,
  Set<String> previewIds,
  Set<String> unavailable,
  Map<String, Channel> channelById,
  ChannelsNotifier directory,
) {
  if (opened.isEmpty) return const {};
  // Never retain the preview of a message known to have been deleted.
  opened.removeWhere(
    (_, held) =>
        (held.preview &&
            (!previewIds.contains(held.item.id) ||
                unavailable.contains(held.item.id))) ||
        held.item.groupItems.any(
          (event) =>
              directory.isUnreadDeleted(event.id, channelId: event.channelId),
        ),
  );
  // Prefer current content when an unread group merges into history.
  final live = {
    for (final row in visibleItems)
      for (final event in row.groupItems) event.id: row,
  };
  final retained = <InboxItem, _HeldActivity>{};
  for (final entry in opened.entries) {
    final original = entry.value.item;
    if (!channelById.containsKey(original.item.channelId)) continue;
    final row = live[entry.key] ?? live[original.id] ?? original;
    if (retained.containsKey(row)) continue;
    retained[row] = entry.value;
    if (!live.containsKey(row.id)) visibleItems.add(row);
  }
  if (retained.isNotEmpty) {
    int timestamp(InboxItem row) =>
        (retained[row]?.item ?? row).latestActivityAt;
    visibleItems.sort((a, b) => timestamp(b).compareTo(timestamp(a)));
  }
  return retained;
}

/// Rows marked unread by hand have no feed item. Keep just the cleared
/// channel's position while the real unread inventory updates immediately.
({List<Widget> rows, Animation<double>? headingExit}) _useManualRows(
  BuildContext context,
  List<_ManualTarget> manual,
  Map<String, Channel> channels, {
  required Object visit,
  required bool segmented,
  required bool joinsFeed,
  required bool animate,
  required void Function(_ManualTarget) clear,
  required Widget Function(_ManualTarget, int, BorderRadius?, VoidCallback)
  tile,
}) {
  final pending = useListenable(
    useValueNotifier<
      Map<String, ({int index, bool swipe, _ManualTarget mark})>
    >(const {}, [visit]),
  );
  final live = {for (final mark in manual) mark.key};
  final leaving = {
    for (final id in pending.value.keys)
      if (animate &&
          !live.contains(id) &&
          channels.containsKey(pending.value[id]!.mark.channel.id))
        id,
  };
  final exits = useUnreadExits(
    context,
    visit: visit,
    leaving: pending.value.keys,
    immediate: pending.value.keys.toSet(),
    reduce: !animate,
    onComplete: (id) => pending.value = {...pending.value}..remove(id),
  );
  final shown = [...manual];
  for (final id in leaving) {
    final index = pending.value[id]!.index;
    shown.insert(index.clamp(0, shown.length), pending.value[id]!.mark);
  }

  Widget row(int index, _ManualTarget mark) {
    final id = mark.key;
    void read({required bool swipe}) {
      // Clearing a manual mark removes its row immediately, so the
      // feed must retain the feedback even for a magnetic swipe.
      if (animate) {
        pending.value = {
          ...pending.value,
          id: (index: index, swipe: swipe, mark: mark),
        };
      }
      clear(mark);
    }

    final radius = segmented
        ? segmentCorners(index == 0, index == shown.length - 1 && !joinsFeed)
        : null;
    final content = tile(mark, index, radius, () => read(swipe: true));
    // The exit supplies its own confirmation. Drop the live swipe backing.
    final child = KeyedSubtree(
      key: ValueKey(id),
      child: leaving.contains(id) && content is InboxReadSwipe
          ? content.child
          : content,
    );
    if (leaving.contains(id)) {
      return _explicitReadExit(
        context,
        exits[id]!,
        child,
        swiped: pending.value[id]!.swipe,
      );
    }
    return child;
  }

  return (
    rows: [for (final (index, channel) in shown.indexed) row(index, channel)],
    headingExit: manual.isEmpty && leaving.isNotEmpty
        ? exits[leaving.last]
        : null,
  );
}

Widget _explicitReadExit(
  BuildContext context,
  Animation<double> exit,
  Widget row, {
  required bool swiped,
}) => ExcludeSemantics(
  child: IgnorePointer(
    child: UnreadExit(
      animation: exit,
      confirmation: swiped
          ? Padding(
              padding: const EdgeInsetsDirectional.only(end: Grid.sm),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: InboxReadSwipe.completedRead(context),
              ),
            )
          : null,
      child: row,
    ),
  ),
);
