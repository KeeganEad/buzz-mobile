part of '../channel_detail_page.dart';

/// Space kept between the header and a landed-on message's top.
const _landingTopMargin = Grid.xs;

/// A new navigation can jump once. Scrolling cancels pending placement
/// and releases the pin until the next navigation.
({ObjectRef<bool> didJump, ObjectRef<bool> pinned}) _useInitialMessageRefs(
  Object? messageTarget,
) {
  final didJump = useRef(false);
  final pinned = useRef(false);
  useEffect(() {
    didJump.value = pinned.value = false;
    return null;
  }, [messageTarget]);
  return (didJump: didJump, pinned: pinned);
}

/// Lands the page on its initial message, with its top just under the
/// header, in one jump. Returns the message to highlight for a moment once it
/// is there.
///
/// The jump puts the next older row's bottom edge under the header, so it
/// needs no measuring. Near the newest end the list stops at its end, leaving
/// the message above the composer. The list keeps a slot before the oldest
/// message even when no loader is showing, so the anchor cannot disappear.
/// Decided: even short channels may shift to show the link below the header.
/// Resolve the neighboring index by message ID before each layout until scroll.
_Landing _useInitialMessageLanding(
  BuildContext context, {
  required Object? target,
  required String? messageId,
  required int? index,
  required bool opensThread,
  required ItemScrollController controller,
  required ObjectRef<bool> didJump,
  required ObjectRef<bool> pinned,
  required VoidCallback onPlaced,
  required double Function() headerHeight,
  required bool headerYielded,
}) {
  // A landscape keyboard can hide the header, leaving only the status bar.
  final statusBar = MediaQuery.viewPaddingOf(context).top;
  double top() => headerYielded ? statusBar : headerHeight();
  double landingOffset() => top() + _landingTopMargin;
  final landed = useState<Object?>(null);
  final offset = useRef<double? Function()>(() => null)
    ..value = () => pinned.value ? landingOffset() : null;
  final physics = useMemoized(() => _LandingPhysics(offset));
  useEffect(() {
    if (opensThread || index == null || didJump.value) return null;
    var cancelled = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (cancelled ||
          !context.mounted ||
          !controller.isAttached ||
          didJump.value) {
        return;
      }
      didJump.value = true;
      // In the reversed list, alignment 1 puts the older row's bottom at
      // the viewport top. Scroll pixels then measure the target's top directly.
      // The jump synchronously sends scroll updates. Arm the resize
      // correction only after those updates have been delivered.
      controller.jumpTo(
        index: index + 1,
        alignment: 1,
        pixelOffset: landingOffset(),
      );
      pinned.value = true;
      onPlaced();
      landed.value = target;
    });
    return () => cancelled = true;
  }, [target, index, opensThread]);
  final highlight = useLandingHighlight(
    context,
    messageId,
    ready: landed.value == target,
  );
  return (
    highlightedMessageId: highlight.messageId,
    tint: highlight.tint,
    physics: physics,
    anchorIndex: () => pinned.value && index != null ? index + 1 : null,
  );
}

/// The message to tint, its tint, and the timeline's scroll physics.
typedef _Landing = ({
  String? highlightedMessageId,
  Animation<Decoration> tint,
  ScrollPhysics physics,
  int? Function() anchorIndex,
});

/// Keep the target below the header from the first layout until a scroll.
/// Clamping against the current extents also follows a growing composer.
class _LandingPhysics extends ScrollPhysics {
  const _LandingPhysics(this.offset, {super.parent});

  final ObjectRef<double? Function()> offset;

  @override
  _LandingPhysics applyTo(ScrollPhysics? ancestor) =>
      _LandingPhysics(offset, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final pixels = offset.value();
    if (pixels != null) {
      return pixels.clamp(
        newPosition.minScrollExtent,
        newPosition.maxScrollExtent,
      );
    }
    return super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
  }
}

/// A linked short history can sit above the composer with space to spare.
/// Count only message rows, excluding the older-history slot.
bool _allRowsVisible(
  Iterable<ItemPosition> positions,
  int count,
  double bottom,
  double top,
) {
  if (positions.length < count) return false;
  return positions
          .where(
            (row) =>
                row.index < count &&
                row.itemLeadingEdge >= bottom - 0.01 &&
                row.itemTrailingEdge <= top + 0.01,
          )
          .length ==
      count;
}
