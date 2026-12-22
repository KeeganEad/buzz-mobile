part of '../activity_page.dart';

enum _ReadAction { swipe, menu }

/// A selection is held until the next tap. Explicit reads leave immediately.
typedef _HeldActivity = ({InboxItem item, _ReadAction? action});

Map<InboxItem, _HeldActivity> _retainActivityRows(
  Map<String, _HeldActivity> opened,
  List<InboxItem> visibleItems,
  Map<String, Channel> channelById,
  ChannelsNotifier directory,
) {
  if (opened.isEmpty) return const {};
  // Never retain the preview of a message known to have been deleted.
  opened.removeWhere(
    (_, held) => held.item.groupItems.any(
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
  List<Channel> manual,
  Map<String, Channel> channels, {
  required Object visit,
  required MagneticStack stack,
  required bool segmented,
  required bool joinsFeed,
  required bool animate,
  required void Function(Channel) clear,
}) {
  final pending = useListenable(
    useValueNotifier<Map<String, ({int index, bool swipe})>>(const {}, [visit]),
  );
  final live = {for (final channel in manual) channel.id};
  final leaving = {
    for (final id in pending.value.keys)
      if (animate && !live.contains(id) && channels.containsKey(id)) id,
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
    shown.insert(index.clamp(0, shown.length), channels[id]!);
  }

  Widget row(int index, Channel channel) {
    final id = channel.id;
    void read({required bool swipe}) {
      // Clearing a manual mark removes its row immediately, so the
      // feed must retain the feedback even for a magnetic swipe.
      if (animate) {
        pending.value = {...pending.value, id: (index: index, swipe: swipe)};
      }
      clear(channel);
    }

    final tile = ListTile(
      title: Text(channel.name),
      subtitle: const Text('Marked unread'),
      onTap: () =>
          openConversation(context, ConversationTarget(channel: channel)),
      trailing: IconButton(
        tooltip: 'Mark read',
        icon: const Icon(Icons.done),
        onPressed: () => read(swipe: false),
      ),
    );
    if (leaving.contains(id)) {
      return _explicitReadExit(
        context,
        exits[id]!,
        tile,
        swiped: pending.value[id]!.swipe,
      );
    }
    return InboxReadSwipe(
      key: ValueKey(id),
      id: 'manual-$id',
      stack: stack,
      position: index,
      section: 'Unread',
      segmentRadius: segmented
          ? segmentCorners(index == 0, index == shown.length - 1 && !joinsFeed)
          : null,
      segmentColor: segmented ? _activityRowColor(context) : null,
      fadeOnRead: true,
      onAction: () => read(swipe: true),
      child: tile,
    );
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
