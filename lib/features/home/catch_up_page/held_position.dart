part of '../catch_up_page.dart';

/// Keeps the card at the top of the screen where it is when cards above it
/// arrive, leave or change height. Wraps the feed's card list.
class _HeldFeedPosition extends SingleChildRenderObjectWidget {
  const _HeldFeedPosition({
    required this.previewId,
    required this.rowAt,
    required this.containsId,
    required Widget sliver,
  }) : super(child: sliver);

  final String? previewId;
  final bool Function(String) containsId;

  /// The card at a list index with its place in the sort order, or null past
  /// the end.
  final _FeedRow? Function(int index) rowAt;

  @override
  _RenderHeldFeedPosition createRenderObject(BuildContext context) =>
      _RenderHeldFeedPosition(rowAt, containsId, previewId);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeldFeedPosition renderObject,
  ) {
    renderObject.previewId = previewId;
    renderObject.rowAt = rowAt;
    renderObject.containsId = containsId;
  }
}

class _RenderHeldFeedPosition extends RenderProxySliver {
  _RenderHeldFeedPosition(this.rowAt, this.containsId, this.previewId);
  String? previewId;
  bool Function(String) containsId;

  _FeedRow? Function(int index) rowAt;

  // The first card showing at the last layout, the card after it, and where
  // it sat in the feed.
  _FeedRow? _held;
  _FeedRow? _heldNext;
  double _heldOffset = 0;
  int _heldIndex = 0;
  double _heldHeight = 0;
  // Keep the selected row's extent even after intervening rows push it
  // out of the sliver cache.
  ({String id, double height})? _preview;
  bool _previewCached = false;

  @override
  void performLayout() {
    // Correct before layout can evict a short card following a tall
    // preview. The top card itself or its predecessor may have gone.
    final above = _preview;
    final sliver = child;
    final firstData = sliver is RenderSliverMultiBoxAdaptor
        ? sliver.firstChild?.parentData as SliverMultiBoxAdaptorParentData?
        : null;
    // If the preview was already evicted, Flutter can move the first
    // visible child into its vacant slot without a layout offset. Preserve
    // the surviving child's position even if selection changed during exit.
    if (_held != null &&
        _heldIndex > 1 &&
        firstData?.index == _heldIndex - 1 &&
        firstData!.layoutOffset == null &&
        rowAt(_heldIndex - 1) == _held) {
      firstData.layoutOffset = _heldOffset - constraints.precedingScrollExtent;
    }
    double? removedHeight;
    if (_held != null &&
        _heldNext != null &&
        rowAt(_heldIndex) == _heldNext &&
        !containsId(_held!.id)) {
      removedHeight = _heldHeight;
    } else if (_held != null &&
        above != null &&
        // Flutter reuses the removed slot's offset when it was cached.
        // The first slot also resets to zero even if the preview was evicted.
        (_previewCached || firstData?.index == 0) &&
        _heldIndex > 0 &&
        rowAt(_heldIndex - 1) == _held &&
        !containsId(above.id)) {
      removedHeight = above.height;
    }
    if (removedHeight != null) {
      final delta = math.max(
        -constraints.scrollOffset - constraints.precedingScrollExtent,
        -removedHeight,
      );
      _held = null;
      _heldNext = null;
      _preview = null;
      if (delta.abs() > precisionErrorTolerance) {
        geometry = SliverGeometry(scrollOffsetCorrection: delta);
        return;
      }
    }
    if (_preview?.id != previewId) _preview = null;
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
    var firstIndex = 0;
    var firstHeight = 0.0;
    _previewCached = false;
    double? previewStart;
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
      // The first card can shrink before Flutter evicts it in this layout.
      // Its successor's offset still measures the remaining height, even
      // when the third card has already reached the top.
      if (index == 1 && previewId != null && rowAt(0)?.id == previewId) {
        previewStart = 0;
      }
      if (previewStart != null) {
        _preview = (id: previewId!, height: offset - previewStart);
        previewStart = null;
      }
      if (row.id == previewId) {
        _previewCached = true;
        previewStart = offset;
      }
      // Follow the held card only while it and the card after it keep their
      // place in the sort order. When a reply re-sorts either of them, the
      // cards around them did not move, so stay put and hold the new top card.
      if (row == _held && rowAt(index + 1) == _heldNext) {
        moved = inFeed - _heldOffset;
      }
      // The card across the top edge is the last one that starts above it.
      if (first == null || offset <= top) {
        // If the next row is outside the viewport, bring its start
        // into view instead of scrolling past unseen cards.
        firstHeight = top - offset;
        first = row;
        firstNext = rowAt(index + 1);
        firstOffset = inFeed;
        firstIndex = index;
      } else if (index == firstIndex + 1 &&
          offset < top + constraints.remainingPaintExtent) {
        firstHeight = inFeed - firstOffset;
      }
    }
    if (moved != null && moved.abs() > precisionErrorTolerance) {
      // Scroll by as much as the held card moved; the viewport lays out again.
      _heldOffset += moved;
      geometry = SliverGeometry(scrollOffsetCorrection: moved);
      return;
    }
    _heldIndex = firstIndex;
    _heldHeight = firstHeight;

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
