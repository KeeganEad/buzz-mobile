part of '../channel_detail_page.dart';

/// Where the first jump puts the initial message, before its height is known.
const _provisionalLandingAlignment = 0.35;

/// Runs each time the landing's item-position listener runs, so tests can
/// check it stops listening once the row is measured.
@visibleForTesting
VoidCallback? debugOnLandingMeasure;

/// Whether the page has jumped to its initial message, the index it last
/// placed it at (releasing also ends a pending jump), and a count that
/// supersedes pending placements. A new [messageTarget] resets all three.
({ObjectRef<bool> didJump, ObjectRef<int?> anchor, ObjectRef<int> placement})
_useInitialMessageRefs(Object? messageTarget) {
  final didJump = useRef(false);
  final anchor = useRef<int?>(null);
  final placement = useRef(0);
  useEffect(() {
    didJump.value = false;
    anchor.value = null;
    placement.value++;
    return null;
  }, [messageTarget]);
  return (didJump: didJump, anchor: anchor, placement: placement);
}

/// Lands the page on its initial message. Returns the message to highlight for
/// a moment once it is there, and whether to hide the timeline meanwhile.
///
/// A row already laid out is measured and placed in one jump. Otherwise the
/// first jump lays it out before its height is known, and the measured jump
/// follows in the next frame, with the timeline hidden until then so the
/// reader never sees the row move; keep the timeline under a [_Concealed]
/// either way, so hiding never remounts it. A placement that can no longer
/// finish, because the target moved or went away first, stops hiding it.
/// Pages and live posts move the target's [index], so it is re-placed at the
/// same spot until [anchor] is released. [onPlaced] runs with each placement.
_Landing _useInitialMessageLanding(
  BuildContext context, {
  required Object? target,
  required String? messageId,
  required int? index,
  required int itemCount,
  required bool opensThread,
  required ItemScrollController controller,
  required ItemPositionsListener positions,
  required ObjectRef<bool> didJump,
  required ObjectRef<int?> anchor,
  required ObjectRef<int> placement,
  required VoidCallback onPlaced,
  required double Function() viewportHeight,
  required double Function() headerHeight,
  required bool headerYielded,
  required double Function() bottom,
}) {
  // A landscape keyboard can hide the header, leaving only the status bar.
  final statusBar = MediaQuery.viewPaddingOf(context).top;
  double top() => headerYielded ? statusBar : headerHeight();
  // Where the row's bottom landed, as a share of the viewport up from its
  // bottom. The list pads item 0 by [bottom], so its alignment differs.
  final landedAt = useRef<double?>(null);
  final landed = useState<Object?>(null);
  // The placement whose measured jump is pending, keeping the timeline hidden.
  final measuring = useState<int?>(null);
  useEffect(() {
    landedAt.value = null;
    return null;
  }, [target]);
  bool laidOut(int index) =>
      positions.itemPositions.value.any((p) => p.index == index);
  double alignmentFor(int index, double at) {
    final height = viewportHeight();
    return index == 0 && height > 0 ? at - bottom() / height : at;
  }

  useEffect(() {
    final placed = anchor.value;
    if (opensThread ||
        index == null ||
        (didJump.value && (placed == null || placed == index))) {
      return null;
    }
    final generation = ++placement.value;
    bool superseded() =>
        generation != placement.value ||
        !context.mounted ||
        !controller.isAttached;
    void release() {
      if (context.mounted && measuring.value == generation) {
        measuring.value = null;
      }
    }

    // Jumps to the measured spot; false while the row isn't laid out.
    bool placeMeasured() {
      final alignment = landingAlignment(
        positions,
        index,
        itemCount: itemCount,
        viewportHeight: viewportHeight(),
        top: top(),
        bottom: bottom(),
        padding: (start: bottom(), end: headerHeight()),
        reversed: true,
      );
      if (alignment == null) return false;
      final height = viewportHeight();
      landedAt.value = index == 0 ? alignment + bottom() / height : alignment;
      controller.jumpTo(index: index, alignment: alignment);
      landed.value = target;
      measuring.value = null;
      return true;
    }

    VoidCallback? measure;
    // The list publishes this frame's positions in a post-frame callback
    // added after this one, and until then an index can still describe the
    // row that held it before, so read them once those callbacks are done.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => scheduleMicrotask(() {
        if (superseded() || (didJump.value && anchor.value == null)) return;
        didJump.value = true;
        anchor.value = index;
        if (landedAt.value case final at?) {
          controller.jumpTo(index: index, alignment: alignmentFor(index, at));
          onPlaced();
          return;
        }
        if (placeMeasured()) {
          onPlaced();
          return;
        }
        controller.jumpTo(
          index: index,
          alignment: _provisionalLandingAlignment,
        );
        onPlaced();
        measuring.value = generation;
        // Positions arrive in a post-frame callback, so it can jump right away.
        measure = () {
          debugOnLandingMeasure?.call();
          if (!laidOut(index)) return;
          positions.itemPositions.removeListener(measure!);
          measure = null;
          release();
          if (superseded()) return;
          // A reader who scrolled meanwhile released the target.
          if (anchor.value == index && !placeMeasured()) landed.value = target;
        };
        positions.itemPositions.addListener(measure!);
      }),
    );
    return () {
      final listener = measure;
      if (listener == null) return;
      positions.itemPositions.removeListener(listener);
      // The target moved or went away before it was measured, so stop hiding
      // the timeline; a placement that follows hides it again in that frame.
      WidgetsBinding.instance.addPostFrameCallback((_) => release());
    };
  }, [target, index]);
  // A row not yet laid out first shows at the provisional spot, so hide it.
  final unplaced =
      !opensThread &&
      index != null &&
      !didJump.value &&
      landedAt.value == null &&
      !laidOut(index);
  final highlight = useLandingHighlight(
    context,
    messageId,
    ready: landed.value == target,
  );
  return (
    highlightedMessageId: highlight.messageId,
    tint: highlight.tint,
    concealed: messageId != null && (unplaced || measuring.value != null),
  );
}

/// The message to tint and its tint, and whether to hide the timeline.
typedef _Landing = ({
  String? highlightedMessageId,
  Animation<Decoration> tint,
  bool concealed,
});

/// Gives the timeline its landing tint, and hides it, out of reach of touch
/// too, while the landing places its initial message.
class _Concealed extends StatelessWidget {
  const _Concealed({required this.landing, required this.child});

  final _Landing landing;
  final Widget child;

  @override
  Widget build(BuildContext context) => LandingHighlightScope(
    tint: landing.tint,
    child: IgnorePointer(
      ignoring: landing.concealed,
      child: Opacity(opacity: landing.concealed ? 0 : 1, child: child),
    ),
  );
}
