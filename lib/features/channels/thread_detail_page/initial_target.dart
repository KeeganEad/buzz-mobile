part of '../thread_detail_page.dart';

/// Where to scroll, during layout, so a linked row stays in place as the
/// keyboard shrinks the list, or moves the least to clear the composer.
/// As the list grows again, it keeps the row below a header that returns.
///
/// [row] is from the last layout, at [oldPosition]'s pixels. The list holds
/// the row it last jumped to at its [anchor]'s share of the viewport, so that
/// share of a resize already moves every row. Null leaves the list alone.
double? _linkedReplyPlacement({
  required ScrollMetrics oldPosition,
  required ScrollMetrics newPosition,
  required ItemPosition? row,
  required double anchor,
  required double top,
  required double bottomInset,
  required bool followsKeyboard,
}) {
  final oldHeight = oldPosition.viewportDimension;
  final newHeight = newPosition.viewportDimension;
  // A jump in the same layout already placed the list.
  if (row == null ||
      newHeight == oldHeight ||
      newPosition.pixels != oldPosition.pixels) {
    return null;
  }
  final rowTop = row.itemLeadingEdge * oldHeight;
  if (newHeight > oldHeight) {
    // A row placed under a hidden header moves down only by its anchor's
    // share of the growth, which can leave it under the returning header.
    final grownTop = rowTop + anchor * (newHeight - oldHeight);
    return grownTop < top ? oldPosition.pixels + grownTop - top : null;
  }
  // Only the composer's own keyboard lifts the row.
  if (!followsKeyboard) return null;
  final rowHeight = (row.itemTrailingEdge - row.itemLeadingEdge) * oldHeight;
  final composerTop = newHeight - bottomInset;
  // Like the settle placement below, leave a row that cannot fit between the
  // header and the composer.
  if (rowHeight > composerTop - top) return null;
  final placedTop = math.max(
    top,
    math.min(rowTop, composerTop - Grid.xs - rowHeight),
  );
  return oldPosition.pixels +
      rowTop -
      anchor * (oldHeight - newHeight) -
      placedTop;
}

// A linked row the keyboard covered before its first layout can still be
// underneath the composer once the IME settles.
void _useKeepLinkedReplyVisible({
  required bool enabled,
  required int? target,
  required double Function() heightOf,
  required double Function() topOf,
  required double Function() bottomInsetOf,
  required ItemScrollController controller,
  required ItemPositionsListener positions,
  required ObjectRef<bool> userScrolled,
}) {
  final context = useContext();
  final placed = useRef(false);
  useEffect(() {
    if (placed.value || !enabled || target == null) return null;
    var cancelled = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (cancelled || !context.mounted || !controller.isAttached) return;
      // A reader who scrolled keeps their place from then on.
      if (userScrolled.value) {
        placed.value = true;
        return;
      }
      final (height, top, bottomInset) = (heightOf(), topOf(), bottomInsetOf());
      if (height <= 0) return;
      final position = positions.itemPositions.value
          .where((p) => p.index == target)
          .firstOrNull;
      final bottom = height - bottomInset - Grid.xs;
      placed.value = true;
      // Moving a row that cannot fit between the header and the composer
      // would show only its edge, and would put its neighbours where they
      // are read without being seen.
      if (position == null ||
          position.itemTrailingEdge * height <= bottom ||
          (position.itemTrailingEdge - position.itemLeadingEdge) * height >
              height - bottomInset - top) {
        return;
      }
      // Move the row the least: its bottom just above the composer.
      final rowHeight =
          (position.itemTrailingEdge - position.itemLeadingEdge) * height;
      final rowTop = bottom - rowHeight > top ? bottom - rowHeight : top;
      controller.jumpTo(
        index: target,
        alignment: (rowTop / height).clamp(0.0, 1.0),
      );
    });
    return () => cancelled = true;
  }, [enabled, target]);
}

/// Marks the initial target ready once it is laid out, after [place] has
/// moved it to where the reader looks for it (its height is known by then).
/// [place] returns whether it jumped; readiness then waits for the jump's
/// layout, so whatever reads the target's position next sees the new spot.
/// A reader who dragged meanwhile keeps their place.
void _useInitialTargetReady(
  BuildContext context,
  int? targetIndex,
  ItemPositionsListener itemPositionsListener,
  ValueNotifier<bool> initialTargetReadyForHighlight,
  ValueNotifier<bool> initialViewportReady, {
  required ObjectRef<bool> userScrolled,
  required bool Function(int index) place,
}) {
  useEffect(() {
    if (targetIndex == null || initialTargetReadyForHighlight.value) {
      return null;
    }
    final positions = itemPositionsListener.itemPositions;
    var cancelled = false;
    var completionScheduled = false;
    void markReady() {
      if (cancelled || !context.mounted) return;
      initialTargetReadyForHighlight.value = true;
      initialViewportReady.value = true;
    }

    void afterPlaced() {
      positions.removeListener(afterPlaced);
      markReady();
    }

    void markReadyAfterTargetLayout() {
      if (completionScheduled ||
          !positions.value.any((position) => position.index == targetIndex)) {
        return;
      }
      completionScheduled = true;
      positions.removeListener(markReadyAfterTargetLayout);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (cancelled || !context.mounted) return;
        if (!userScrolled.value && place(targetIndex)) {
          positions.addListener(afterPlaced);
        } else {
          markReady();
        }
      });
    }

    positions.addListener(markReadyAfterTargetLayout);
    markReadyAfterTargetLayout();
    return () {
      cancelled = true;
      positions
        ..removeListener(markReadyAfterTargetLayout)
        ..removeListener(afterPlaced);
    };
  }, [targetIndex, initialTargetReadyForHighlight.value]);
}
