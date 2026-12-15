import 'dart:async';
import 'dart:math' as math;

import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

/// How long a landed-on message stays tinted before it starts to fade.
const landingHighlightHold = Duration(milliseconds: 1500);

/// How long the tint takes to appear.
const landingHighlightFadeIn = Duration(milliseconds: 200);

/// How long the tint takes to fade. Long enough that the eye catches the
/// fade even when it missed the tint arriving.
const landingHighlightFadeOut = Duration(milliseconds: 1200);

/// Tint strength at its peak, over the theme's primary color.
const landingHighlightOpacity = 0.24;

/// Reduce Motion, from Android's animation setting or iOS's own.
bool _reducesMotion(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context) ||
    View.of(context).platformDispatcher.accessibilityFeatures.reduceMotion;

/// A row's tint while no landing highlights it: colorless, so it paints
/// nothing. Shared and stopped, so idle rows hold no ticker or listener.
@visibleForTesting
const landingHighlightIdle = AlwaysStoppedAnimation<Decoration>(
  BoxDecoration(),
);

/// The message to highlight for a moment once a page lands on [messageId]
/// (after the page's route has finished arriving and the target is [ready]),
/// and the tint for the row showing it.
///
/// [LandingHighlightState.messageId] is set while the tint is up, including
/// its fade. Put [LandingHighlightState.tint] in a [LandingHighlightScope]
/// above the rows, and wrap each row's content in [LandingHighlight]. The
/// page holds the only animation, created the first time it lands, so a page
/// opened with no target animates nothing.
LandingHighlightState useLandingHighlight(
  BuildContext context,
  String? messageId, {
  required bool ready,
}) {
  final routeAnimation = ModalRoute.of(context)?.animation;
  final reducedMotion = _reducesMotion(context);
  final vsync = useSingleTickerProvider();
  final tinted = useState<String?>(null);
  final animation = useRef<_LandingAnimation?>(null);
  useEffect(
    () =>
        () => animation.value?.dispose(),
    const [],
  );
  useEffect(() {
    if (messageId == null || !ready) return null;
    var disposed = false;
    Timer? dismissTimer;

    void reveal() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (disposed) return;
        final controller = (animation.value ??= _LandingAnimation(
          vsync,
        )).controller;
        // Reduce Motion paints the tint whole the frame it starts and ends.
        if (reducedMotion) {
          controller.value = 1;
        } else {
          unawaited(controller.forward(from: 0));
        }
        tinted.value = messageId;
        dismissTimer = Timer(
          landingHighlightHold +
              (reducedMotion ? Duration.zero : landingHighlightFadeIn),
          () {
            if (disposed) return;
            if (reducedMotion) {
              controller.value = 0;
              tinted.value = null;
              return;
            }
            unawaited(
              controller.reverse().then((_) {
                if (!disposed) tinted.value = null;
              }),
            );
          },
        );
      });
    }

    void handleRouteStatus(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      routeAnimation?.removeStatusListener(handleRouteStatus);
      reveal();
    }

    if (routeAnimation == null ||
        routeAnimation.status == AnimationStatus.completed) {
      reveal();
    } else {
      routeAnimation.addStatusListener(handleRouteStatus);
    }
    return () {
      disposed = true;
      routeAnimation?.removeStatusListener(handleRouteStatus);
      dismissTimer?.cancel();
      // A retarget back to this message must not show the old tint's frame.
      animation.value?.controller.value = 0;
    };
  }, [messageId, ready, reducedMotion, routeAnimation]);
  final created = animation.value;
  final color = context.colors.primary;
  final tint = useMemoized<Animation<Decoration>>(
    () => created == null
        ? landingHighlightIdle
        : DecorationTween(
            begin: BoxDecoration(
              color: color.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(Radii.md),
            ),
            end: BoxDecoration(
              color: color.withValues(alpha: landingHighlightOpacity),
              borderRadius: BorderRadius.circular(Radii.md),
            ),
          ).animate(created.curve),
    [created, color],
  );
  return (
    // A retarget leaves the old id until the next tint, so mask it at once.
    messageId: ready && tinted.value == messageId ? messageId : null,
    tint: tint,
  );
}

/// What [useLandingHighlight] returns.
typedef LandingHighlightState = ({
  String? messageId,
  Animation<Decoration> tint,
});

/// The page's landing animation: quick to appear, then an even fade the eye
/// can follow out.
class _LandingAnimation {
  _LandingAnimation(TickerProvider vsync)
    : controller = AnimationController(
        vsync: vsync,
        duration: landingHighlightFadeIn,
        reverseDuration: landingHighlightFadeOut,
      ) {
    curve = CurvedAnimation(
      parent: controller,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.linear,
    );
  }

  final AnimationController controller;
  late final CurvedAnimation curve;

  void dispose() {
    curve.dispose();
    controller.dispose();
  }
}

/// Gives the [LandingHighlight]s below it the page's landing tint.
class LandingHighlightScope extends InheritedWidget {
  const LandingHighlightScope({
    super.key,
    required this.tint,
    required super.child,
  });

  final Animation<Decoration> tint;

  // Rows read the tint only when their highlight flag changes, which
  // rebuilds them anyway, so nothing depends on this widget.
  @override
  bool updateShouldNotify(LandingHighlightScope oldWidget) => false;
}

/// Tints [child] with the nearest [LandingHighlightScope]'s tint while
/// [highlighted], so a reader who just landed on a message can find it.
///
/// Its subtree is the same either way, so the tint starting or ending never
/// remounts [child].
class LandingHighlight extends StatelessWidget {
  const LandingHighlight({
    super.key,
    required this.highlighted,
    required this.child,
  });

  final bool highlighted;
  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBoxTransition(
    decoration: highlighted
        ? context
                  .getInheritedWidgetOfExactType<LandingHighlightScope>()
                  ?.tint ??
              landingHighlightIdle
        : landingHighlightIdle,
    child: child,
  );
}

/// Space kept between the header and the top of a landed-on message too tall
/// to fit, so its first line isn't flush against the header.
const _tallLandingMargin = Grid.xs;

/// Where a landed-on row goes: centred between the header and the composer,
/// or with its top just under the header when it is too tall to fit, so the
/// reader always sees where it starts. Near either end of the list it goes
/// as far as the list can scroll, so it never springs back. Reads the row's
/// height, and how far the list can move, from the last layout's
/// [ItemPosition]s.
///
/// Returns the alignment for [ItemScrollController.jumpTo], or null while the
/// row isn't laid out. [top] and [bottom] are the pixels the header and the
/// composer cover. [padding] is the list's own padding at its start (where
/// item 0 sits) and its end, along its scroll direction. In a [reversed]
/// list an alignment places the row's bottom, measured up from the
/// viewport's bottom, so a tall row's is negative.
double? landingAlignment(
  ItemPositionsListener positions,
  int index, {
  required int itemCount,
  required double viewportHeight,
  required double top,
  required double bottom,
  required ({double start, double end}) padding,
  required bool reversed,
}) {
  final laidOut = positions.itemPositions.value;
  ItemPosition? at(int i) => laidOut.where((p) => p.index == i).firstOrNull;
  final position = at(index);
  if (position == null || viewportHeight <= 0) return null;
  final leading = position.itemLeadingEdge * viewportHeight;
  final rowHeight =
      (position.itemTrailingEdge - position.itemLeadingEdge).abs() *
      viewportHeight;
  final visible = viewportHeight - top - bottom;
  final rowTop = rowHeight <= visible
      ? top + (visible - rowHeight) / 2
      : top + _tallLandingMargin;
  var shift =
      (reversed ? viewportHeight - rowTop - rowHeight : rowTop) - leading;
  // Moving rows toward the list's start stops when its last item meets the
  // end padding; moving them toward its end stops when item 0 meets the
  // start padding. An item that isn't laid out is far enough away.
  if (at(itemCount - 1) case final last?) {
    shift = math.max(
      shift,
      viewportHeight - padding.end - last.itemTrailingEdge * viewportHeight,
    );
  }
  if (at(0) case final first?) {
    shift = math.min(
      shift,
      padding.start - first.itemLeadingEdge * viewportHeight,
    );
  }
  // The list adds its start padding before item 0 when it is the one placed.
  final placed = leading + shift - (index == 0 ? padding.start : 0);
  return placed / viewportHeight;
}
