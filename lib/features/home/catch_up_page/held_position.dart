part of '../catch_up_page.dart';

/// Keeps the card at the top of the screen where it is when cards above it
/// arrive, leave or change height. Wraps the feed's card list.
class _HeldFeedPosition extends SingleChildRenderObjectWidget {
  const _HeldFeedPosition({required this.rows, required Widget sliver})
    : super(child: sliver);

  /// The feed in order. The list shows it from the second card on.
  final List<_FeedRow> rows;

  @override
  _RenderHeldFeedPosition createRenderObject(BuildContext context) =>
      _RenderHeldFeedPosition(rows);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeldFeedPosition renderObject,
  ) => renderObject.rows = rows;
}

class _RenderHeldFeedPosition extends RenderProxySliver {
  _RenderHeldFeedPosition(this.rows);

  List<_FeedRow> rows;

  // The first card showing at the last layout: the feed order it was in, its
  // index in that order, and where it sat in the feed.
  List<_FeedRow> _heldRows = const [];
  int _heldIndex = -1;
  double _heldOffset = 0;

  // Whether the held card, now at [index], kept its place in the sort order:
  // no card that stayed in the feed changed sides of it, other than a card
  // whose own time changed while the held card's did not. A new feed order
  // costs one pass over the feed.
  bool _keptPlace(int index) {
    if (identical(rows, _heldRows)) return true;
    final held = _heldRows[_heldIndex];
    final sameTime =
        rows[index].at == held.at && rows[index].section == held.section;
    final was = {
      for (final (i, row) in _heldRows.indexed)
        row.id: (i < _heldIndex, row.at),
    };
    for (final (i, row) in rows.indexed) {
      if (i == index) continue;
      final old = was[row.id];
      if (old == null) continue;
      final (before, at) = old;
      if (before != (i < index) && !(sameTime && at != row.at)) return false;
    }
    return true;
  }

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
      _heldIndex = -1;
      return;
    }
    final heldId = _heldIndex < 0 ? null : _heldRows[_heldIndex].id;
    var first = -1;
    var firstOffset = 0.0;
    int? found;
    double? moved;
    for (
      var card = list.firstChild;
      card != null;
      card = list.childAfter(card)
    ) {
      final data = card.parentData! as SliverMultiBoxAdaptorParentData;
      final offset = data.layoutOffset;
      // The feed's first card sits above the list.
      final index = data.index == null ? null : data.index! + 1;
      if (offset == null || index == null || index >= rows.length) continue;
      final inFeed = constraints.precedingScrollExtent + offset;
      // Follow the held card only while it keeps its place in the sort order.
      // When a reply re-sorts it, the cards around it did not move, so stay
      // put and hold the new top card.
      if (rows[index].id == heldId && _keptPlace(index)) {
        found = index;
        moved = inFeed - _heldOffset;
      }
      // The card across the top edge is the last one that starts above it.
      if (first < 0 || offset <= top) {
        first = index;
        firstOffset = inFeed;
      }
    }
    if (found != null &&
        moved != null &&
        moved.abs() > precisionErrorTolerance) {
      // Scroll by as much as the held card moved; the viewport lays out again.
      _heldRows = rows;
      _heldIndex = found;
      _heldOffset += moved;
      geometry = SliverGeometry(scrollOffsetCorrection: moved);
      return;
    }
    _heldRows = rows;
    _heldIndex = first;
    _heldOffset = firstOffset;
  }
}
