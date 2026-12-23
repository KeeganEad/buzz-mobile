part of '../channel_detail_page.dart';

extension _ReadingDwell on _MessageList {
  void _readReached(
    WidgetRef ref,
    List<TimelineMessage> visible,
    bool atBottom,
    bool Function(String channelId, String? rootId) Function(
      Iterable<TimelineMessage>,
    )
    clearCovered,
  ) {
    final readState = ref.read(readStateProvider);
    final latest = entries.last.message;
    // Displaying a row ends its device-local unread before it is read.
    final endCatchUp = clearCovered(visible);
    final marks = readingMarks(
      readState: ref.read(readStateProvider),
      channelId: channelId,
      isDm: isDm,
      currentPubkey: currentPubkey,
      loaded: allMessages,
      visible: visible,
      bottom: atBottom ? latest : null,
      flat: flat,
      onCatchUp: endCatchUp,
      onRelayRead: relayReadRecorder(ref),
    );
    final notifier = ref.read(readStateProvider.notifier);
    // Reading to the bottom ends a manual "mark unread" on the channel.
    if (atBottom && readState.isForcedUnread(channelId)) {
      notifier.clearForcedUnread(channelId);
    }
    for (final mark in marks.entries) {
      notifier.markContextRead(mark.key, mark.value, fromReadingDwell: true);
    }
  }
}
