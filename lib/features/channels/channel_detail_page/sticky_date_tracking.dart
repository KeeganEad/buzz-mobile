part of '../channel_detail_page.dart';

typedef _StickyDate = ({StickyDateHeaderState state, int? dayTimestamp});

const _StickyDate _noStickyDate = (
  state: StickyDateHeaderState.hidden,
  dayTimestamp: null,
);

/// The date label docked under the header for the rows now on screen.
///
/// Indices are reversed list indices: 0 is the newest row. Returns null when
/// no row crosses the dock line, which the caller treats as "hide, unless
/// older rows are still loading".
_StickyDate? _stickyDateAt(
  Iterable<ItemPosition> rawPositions, {
  required int entryCount,
  required double viewportHeight,
  required double dockTop,
  required double labelHeight,
  required Map<int, int> dayTimestampByIndex,
  required Map<int, int> dayStartByIndex,
  required Map<int, int> dayHeaderIndices,
  required String Function(int dayTimestamp) label,
}) {
  if (viewportHeight <= 0 || entryCount == 0) return _noStickyDate;

  final positions = rawPositions
      .where(
        (position) =>
            position.index < entryCount &&
            position.itemLeadingEdge < 1 &&
            position.itemTrailingEdge > 0,
      )
      .toList();
  if (positions.isEmpty) return null;

  double physicalTop(ItemPosition position) =>
      viewportHeight * (1 - position.itemTrailingEdge);
  double physicalBottom(ItemPosition position) =>
      viewportHeight * (1 - position.itemLeadingEdge);

  final positionAtDock = positions
      .where(
        (position) =>
            physicalTop(position) <= dockTop &&
            physicalBottom(position) > dockTop,
      )
      .firstOrNull;
  if (positionAtDock == null) return null;

  final activeDayTimestamp = dayTimestampByIndex[positionAtDock.index];
  final activeDayStartIndex = dayStartByIndex[positionAtDock.index];
  if (activeDayTimestamp == null || activeDayStartIndex == null) {
    return _noStickyDate;
  }

  // The label only docks once its day's in-feed divider has scrolled up to
  // the dock line; before that the divider itself shows the date.
  final activeHeaderPosition = positions
      .where((position) => position.index == activeDayStartIndex)
      .firstOrNull;
  final oldestVisibleIndex = positions
      .map((position) => position.index)
      .reduce((a, b) => a > b ? a : b);
  final activeHeaderHasCrossed = activeHeaderPosition != null
      ? physicalTop(activeHeaderPosition) <= dockTop
      : activeDayStartIndex > oldestVisibleIndex;
  if (!activeHeaderHasCrossed) return _noStickyDate;

  // The next day's divider pushes the docked label up as it arrives.
  double? nextHeaderTop;
  for (final position in positions) {
    if (!dayHeaderIndices.containsKey(position.index) ||
        position.index >= activeDayStartIndex) {
      continue;
    }
    final top = physicalTop(position);
    if (top <= dockTop || (nextHeaderTop != null && top >= nextHeaderTop)) {
      continue;
    }
    nextHeaderTop = top;
  }

  final rawTranslateY = nextHeaderTop == null
      ? 0.0
      : min(0.0, nextHeaderTop - dockTop - labelHeight - 5);
  final translateY = rawTranslateY.clamp(-(labelHeight + 5), 0.0).toDouble();
  return (
    state: StickyDateHeaderState(
      label: label(activeDayTimestamp),
      translateY: (translateY * 2).round() / 2,
    ),
    dayTimestamp: activeDayTimestamp,
  );
}
