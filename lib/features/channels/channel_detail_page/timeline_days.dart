part of '../channel_detail_page.dart';

/// The day each timeline row sits under, by reversed index: the day's
/// timestamp, the reversed index where that day starts, and the rows that
/// start a day, keyed to the day they head.
({
  Map<int, int> dayTimestampByReversedIndex,
  Map<int, int> dayStartByReversedIndex,
  Map<int, int> dayHeaderTimestampByReversedIndex,
})
_timelineDays(List<List<MainTimelineEntry>> displayEntries) {
  final dayTimestampByReversedIndex = <int, int>{};
  final dayStartByReversedIndex = <int, int>{};
  final dayHeaderTimestampByReversedIndex = <int, int>{};
  var currentDayTimestamp = displayEntries.firstOrNull?.first.message.createdAt;
  var currentDayStartIndex = displayEntries.isEmpty
      ? -1
      : displayEntries.length - 1;
  for (
    var chronologicalIndex = 0;
    chronologicalIndex < displayEntries.length;
    chronologicalIndex += 1
  ) {
    final message = displayEntries[chronologicalIndex].first.message;
    // A membership group can span days; it sits under its first change's
    // day, so the next row compares against that same change.
    final previousMessage = chronologicalIndex > 0
        ? displayEntries[chronologicalIndex - 1].first.message
        : null;
    final startsDay =
        previousMessage == null ||
        !isSameDay(previousMessage.createdAt, message.createdAt);
    final reversedIndex = displayEntries.length - 1 - chronologicalIndex;
    if (startsDay) {
      currentDayTimestamp = message.createdAt;
      currentDayStartIndex = reversedIndex;
      dayHeaderTimestampByReversedIndex[reversedIndex] = message.createdAt;
    }
    final dayTimestamp = currentDayTimestamp;
    if (dayTimestamp != null) {
      dayTimestampByReversedIndex[reversedIndex] = dayTimestamp;
      dayStartByReversedIndex[reversedIndex] = currentDayStartIndex;
    }
  }
  return (
    dayTimestampByReversedIndex: dayTimestampByReversedIndex,
    dayStartByReversedIndex: dayStartByReversedIndex,
    dayHeaderTimestampByReversedIndex: dayHeaderTimestampByReversedIndex,
  );
}
