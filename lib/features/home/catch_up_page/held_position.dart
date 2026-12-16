part of '../catch_up_page.dart';

/// Keeps the card at the top of the screen where it is when cards above it
/// arrive, leave or change height. Wraps the feed's card list.
class _HeldFeedPosition extends SingleChildRenderObjectWidget {
  const _HeldFeedPosition({required this.rowAt, required Widget sliver})
    : super(child: sliver);

  /// The card at a list index with its place in the sort order, or null past
  /// the end.
  final _FeedRow? Function(int index) rowAt;

  @override
  _RenderHeldFeedPosition createRenderObject(BuildContext context) =>
      _RenderHeldFeedPosition(rowAt);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeldFeedPosition renderObject,
  ) => renderObject.rowAt = rowAt;
}

class _RenderHeldFeedPosition extends RenderProxySliver {
  _RenderHeldFeedPosition(this.rowAt);

  _FeedRow? Function(int index) rowAt;

  // The first card showing at the last layout, the card after it, and where
  // it sat in the feed.
  _FeedRow? _held;
  _FeedRow? _heldNext;
  double _heldOffset = 0;

  @override
  void performLayout() {
    super.performLayout();
    final list = child;
    if (list is! RenderSliverMultiBoxAdaptor) return;
    final correction = geometry?.scrollOffsetCorrection;
    if (correction != null) {
      // The list moved its cards by this much and the viewport follows.
      _heldOffset += correction;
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
      }
    }
    if (moved != null && moved.abs() > precisionErrorTolerance) {
      // Scroll by as much as the held card moved; the viewport lays out again.
      _heldOffset += moved;
      geometry = SliverGeometry(scrollOffsetCorrection: moved);
      return;
    }
    _held = first;
    _heldNext = firstNext;
    _heldOffset = firstOffset;
  }
}

/// Match the feed's newest-first order within a section. Keep the old
/// position for ties and when the preview is the only row in its section.
int _previewIndex(List<_FeedRow> rows, CatchUpEntry entry, int fallback) {
  var lower = 0;
  var upper = rows.length;
  for (final (i, row) in rows.indexed) {
    if (row.section != entry.section) continue;
    if (row.at > entry.at) lower = i + 1;
    if (row.at < entry.at) {
      upper = i;
      break;
    }
  }
  return fallback.clamp(lower, upper);
}
