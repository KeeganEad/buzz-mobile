part of '../catch_up_page.dart';

/// Keeps the card at the top of the screen where it is when cards above it
/// arrive, leave or change height. Wraps the feed's card list.
class _HeldFeedPosition extends SingleChildRenderObjectWidget {
  const _HeldFeedPosition({
    required this.rowAt,
    required this.containsId,
    required Widget sliver,
  }) : super(child: sliver);

  final bool Function(String) containsId;

  /// The card at a list index with its place in the sort order, or null past
  /// the end.
  final _FeedRow? Function(int index) rowAt;

  @override
  _RenderHeldFeedPosition createRenderObject(BuildContext context) =>
      _RenderHeldFeedPosition(rowAt, containsId);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeldFeedPosition renderObject,
  ) {
    renderObject.rowAt = rowAt;
    renderObject.containsId = containsId;
  }
}

class _RenderHeldFeedPosition extends RenderProxySliver {
  _RenderHeldFeedPosition(this.rowAt, this.containsId);
  bool Function(String) containsId;

  _FeedRow? Function(int index) rowAt;

  // The first card showing at the last layout, the card after it, and where
  // it sat in the feed.
  _FeedRow? _held;
  _FeedRow? _heldNext;
  double _heldOffset = 0;
  int _heldIndex = 0;
  double? _nextOffset;

  @override
  void performLayout() {
    // An immediate removal can put the next visible card outside the
    // layout cache. Follow it before the list discards its old geometry.
    if (_held != null &&
        _nextOffset != null &&
        rowAt(_heldIndex) == _heldNext &&
        !containsId(_held!.id)) {
      final delta = math.max(
        -constraints.scrollOffset - constraints.precedingScrollExtent,
        _heldOffset - _nextOffset!,
      );
      _held = null;
      _heldNext = null;
      _nextOffset = null;
      if (delta.abs() > precisionErrorTolerance) {
        geometry = SliverGeometry(scrollOffsetCorrection: delta);
        return;
      }
    }
    super.performLayout();
    final list = child;
    if (list is! RenderSliverMultiBoxAdaptor) return;
    final correction = geometry?.scrollOffsetCorrection;
    if (correction != null) {
      // The list moved its cards by this much and the viewport follows.
      _heldOffset += correction;
      if (_nextOffset != null) _nextOffset = _nextOffset! + correction;
      return;
    }
    final top = constraints.scrollOffset;
    if (top <= 0) {
      // The list starts on screen, so new cards arrive in view.
      _held = null;
      _heldNext = null;
      return;
    }
    _FeedRow? first;
    _FeedRow? firstNext;
    var firstOffset = 0.0;
    var firstIndex = 0;
    double? nextOffset;
    double? moved;
    for (
      var card = list.firstChild;
      card != null;
      card = list.childAfter(card)
    ) {
      final data = card.parentData! as SliverMultiBoxAdaptorParentData;
      final offset = data.layoutOffset;
      final index = data.index;
      if (offset == null || index == null) continue;
      final row = rowAt(index);
      if (row == null) continue;
      final inFeed = constraints.precedingScrollExtent + offset;
      // Follow the held card only while it and the card after it keep their
      // place in the sort order. When a reply re-sorts either of them, the
      // cards around them did not move, so stay put and hold the new top card.
      if (row == _held && rowAt(index + 1) == _heldNext) {
        moved = inFeed - _heldOffset;
      }
      // The card across the top edge is the last one that starts above it.
      if (first == null || offset <= top) {
        first = row;
        firstNext = rowAt(index + 1);
        firstOffset = inFeed;
        firstIndex = index;
      } else if (index == firstIndex + 1 &&
          offset < top + constraints.remainingPaintExtent) {
        nextOffset = inFeed;
      }
    }
    if (moved != null && moved.abs() > precisionErrorTolerance) {
      // Scroll by as much as the held card moved; the viewport lays out again.
      _heldOffset += moved;
      if (_nextOffset != null) _nextOffset = _nextOffset! + moved;
      geometry = SliverGeometry(scrollOffsetCorrection: moved);
      return;
    }
    _heldIndex = firstIndex;
    _nextOffset = nextOffset;
    _held = first;
    _heldNext = firstNext;
    _heldOffset = firstOffset;
  }
}

/// Use the live section and time order. For same-second rows, preserve
/// the preview's position relative to surviving neighbors.
int _previewIndex(
  List<_FeedRow> rows,
  CatchUpEntry entry,
  int fallback,
  List<_FeedRow> previous,
) {
  final old = previous.indexWhere((row) => row.id == entry.id);
  final before = previous
      .take(old < 0 ? fallback : old)
      .map((row) => row.id)
      .toSet();
  var lower = 0;
  for (final (i, row) in rows.indexed) {
    final section = row.section.compareTo(entry.section);
    final comparison = section == 0 ? entry.at.compareTo(row.at) : section;
    if (comparison > 0) return fallback.clamp(lower, i);
    if (comparison < 0 || before.contains(row.id)) {
      lower = i + 1;
    } else if (previous.any((oldRow) => oldRow.id == row.id)) {
      return fallback.clamp(lower, i);
    }
  }
  return fallback.clamp(lower, rows.length);
}
