part of '../channel_detail_page.dart';

extension _ReadingDwell on _MessageList {
  void _readReached(
    WidgetRef ref,
    List<TimelineMessage> visible,
    bool atBottom,
    void Function(String scope) Function(Iterable<TimelineMessage>)
    clearCovered,
    ObjectRef<String?> sentThrough,
  ) {
    final readState = ref.read(readStateProvider);
    final latest = entries.last.message;
    // Displaying a row ends its device-local unread before it is read.
    final endCatchUp = clearCovered(visible);
    final record = relayReadRecorder(ref);
    final preview = atBottom && record != null
        ? unreadChannelPreview(ref, channelId)
        : null;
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
      relayUnreadPreview: preview == sentThrough.value ? null : preview,
      onRelayRead: record == null
          ? null
          : (marks) {
              record(marks);
              if (marks.first.type == ReadIntentType.markThrough) {
                sentThrough.value = marks.first.messageId;
              }
            },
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
