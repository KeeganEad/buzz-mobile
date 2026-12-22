part of '../catch_up_page.dart';

/// Only the open card and cards finishing an exit can outlive the feed.
/// Keep a copy at tap time in case reading wins the race to the next frame.
class _RetainedUpdates extends ChangeNotifier {
  final _opened = <String, CatchUpEntry>{};
  Set<String> _liveIds = const {};
  List<_FeedRow> _previous = const [];
  String? _selection;

  bool contains(String id) => _liveIds.contains(id) || _opened.containsKey(id);

  // Start the clock when selection moves, even if the read arrives later.
  // Never collapse a live card (including new activity with the same id).
  bool isRead(String id) => !_liveIds.contains(id);

  void open(CatchUpEntry entry) {
    _opened[entry.id] = entry;
    notifyListeners();
  }

  void release(String id) {
    if (_opened.remove(id) != null) notifyListeners();
  }

  bool selected(CatchUpEntry entry, String? id) =>
      id != null && (entry.messageId == id || entry.marks.containsKey(id));

  List<_FeedRow> merge(List<_FeedRow> live, String? selection, WidgetRef ref) {
    if (selection != _selection) {
      _selection = selection;
      // Selection can also come from the adjacent conversation.
      if (selection != null) {
        final index = ref.read(_feedIndexProvider);
        for (final row in live) {
          final entry = index[row.id];
          if (entry != null && selected(entry, selection)) {
            _opened[entry.id] = entry;
            break;
          }
        }
      }
    }
    // The live feed stops watching a card after a read. Continue to honor
    // confirmed deletions for its preview until selection or the exit ends.
    if (_opened.isNotEmpty) {
      final directory = ref.watch(channelsProvider.notifier);
      bool deleted(CatchUpEntry entry) {
        bool removed(String id) =>
            directory.isUnreadDeleted(id, channelId: entry.channel.id);
        return removed(entry.messageId) ||
            entry.marks.keys.any(removed) ||
            entry.channelMessages.any((message) => removed(message.id));
      }

      // Two deletions can arrive on successive frames during an exit.
      // A boolean would stay true and suppress the second notification.
      final deletedId = ref.watch(
        channelsProvider.select(
          (_) => _opened.values.where(deleted).firstOrNull?.id,
        ),
      );
      if (deletedId != null) {
        _opened.removeWhere((_, entry) => deleted(entry));
      }
    }
    _liveIds = live.map((row) => row.id).toSet();
    if (_opened.keys.every(_liveIds.contains)) return _previous = live;

    // Fill surviving slots from the live feed in its current order. Keep
    // departing cards in place even when a card above finishes its exit.
    final rows = <_FeedRow>[];
    var next = 0;
    for (final row in _previous) {
      if (_liveIds.contains(row.id)) {
        rows.add(live[next++]);
      } else if (_opened.containsKey(row.id)) {
        rows.add(row);
      }
    }
    rows.addAll(live.skip(next));
    return _previous = rows;
  }
}
