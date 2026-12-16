part of '../catch_up_page.dart';

/// Keeps the card at the top of the screen where it is when cards above it
/// arrive, leave or change height. Wraps the feed's card list.
class _HeldFeedPosition extends SingleChildRenderObjectWidget {
  const _HeldFeedPosition({required this.idAt, required Widget sliver})
    : super(child: sliver);

  /// The id of the card at a list index, or null past the end.
  final String? Function(int index) idAt;

  @override
  _RenderHeldFeedPosition createRenderObject(BuildContext context) =>
      _RenderHeldFeedPosition(idAt);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeldFeedPosition renderObject,
  ) => renderObject.idAt = idAt;
}

class _RenderHeldFeedPosition extends RenderProxySliver {
  _RenderHeldFeedPosition(this.idAt);

  String? Function(int index) idAt;

  // The first card showing at the last layout, the card after it, and where
  // it sat in the feed.
  String? _held;
  String? _heldNext;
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
    String? first;
    String? firstNext;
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
      final id = idAt(index);
      if (id == null) continue;
      final inFeed = constraints.precedingScrollExtent + offset;
      // Follow the held card only while the same card comes after it. When
      // it moved within the feed, as when a reply re-sorts it, the cards
      // around it did not, so stay put and hold the new top card instead.
      if (id == _held && idAt(index + 1) == _heldNext) {
        moved = inFeed - _heldOffset;
      }
      // The card across the top edge is the last one that starts above it.
      if (first == null || offset <= top) {
        first = id;
        firstNext = idAt(index + 1);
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
