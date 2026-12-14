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

/// The message to highlight for a moment once a page lands on [messageId]:
/// after the page's route has finished arriving and the target is [ready].
///
/// Returns [messageId] while the tint is up and null otherwise, so the row
/// showing it can wrap its content in [LandingHighlight].
String? useLandingHighlight(
  BuildContext context,
  String? messageId, {
  required bool ready,
}) {
  final routeAnimation = ModalRoute.of(context)?.animation;
  final reducedMotion = _reducesMotion(context);
  final highlighted = useState<String?>(null);
  useEffect(() {
    if (messageId == null || !ready) return null;
    var disposed = false;
    Timer? dismissTimer;

    void reveal() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (disposed) return;
        highlighted.value = messageId;
        dismissTimer = Timer(
          landingHighlightHold +
              (reducedMotion ? Duration.zero : landingHighlightFadeIn),
          () {
            if (!disposed) highlighted.value = null;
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
    };
  }, [messageId, ready, reducedMotion, routeAnimation]);
  // A retarget cancels the pending dismissal, so mask a stale id at once.
  return ready && highlighted.value == messageId ? messageId : null;
}

/// Tints [child] while [highlighted], fading in quickly and out slowly, so a
/// reader who just landed on a message can find it.
class LandingHighlight extends HookWidget {
  const LandingHighlight({
    super.key,
    required this.highlighted,
    required this.child,
  });

  final bool highlighted;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reducedMotion = _reducesMotion(context);
    final controller = useAnimationController(
      duration: landingHighlightFadeIn,
      reverseDuration: landingHighlightFadeOut,
    );
    // Quick to appear; the fade runs evenly so the eye can follow it out.
    final tint = useMemoized(
      () => CurvedAnimation(
        parent: controller,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.linear,
      ),
      [controller],
    );
    useEffect(() => tint.dispose, [tint]);
    final progress = useAnimation(tint);
    useEffect(() {
      if (reducedMotion) {
        controller.value = highlighted ? 1 : 0;
      } else if (highlighted) {
        unawaited(controller.forward());
      } else {
        unawaited(controller.reverse());
      }
      return null;
    }, [controller, highlighted, reducedMotion]);
    // The controller snaps only after this build, so Reduce Motion paints
    // straight from [highlighted] instead of the previous progress.
    final strength = reducedMotion ? (highlighted ? 1.0 : 0.0) : progress;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: strength == 0
            ? Colors.transparent
            : context.colors.primary.withValues(
                alpha: landingHighlightOpacity * strength,
              ),
        borderRadius: BorderRadius.circular(Radii.md),
      ),
      child: child,
    );
  }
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
