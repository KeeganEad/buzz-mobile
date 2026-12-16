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

  // The first card showing at the last layout, and where it sat in the feed.
  String? _held;
  double _heldOffset = 0;

  @override
  void performLayout() {
    super.performLayout();
    final list = child;
    if (list is! RenderSliverMultiBoxAdaptor ||
        geometry?.scrollOffsetCorrection != null) {
      return;
    }
    final top = constraints.scrollOffset;
    if (top <= 0) {
      // The list starts on screen, so new cards arrive in view.
      _held = null;
      return;
    }
    String? first;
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
      if (id == _held) moved = inFeed - _heldOffset;
      // The card across the top edge is the last one that starts above it.
      if (first == null || offset <= top) {
        first = id;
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
    _heldOffset = firstOffset;
  }
}
