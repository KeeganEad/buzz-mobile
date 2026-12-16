part of '../channel_detail_page.dart';

const _openerHighlightDuration = Duration(seconds: 3);
const _openerHighlightDelay = Duration(milliseconds: 50);
const _openerHighlightTransition = Duration(milliseconds: 300);
const _openerHighlightOpacity = 0.12;

/// Tints the thread opener a Messages row landed on for a moment, as the
/// thread page does for a reply, once the route settles and the opener is
/// [ready]. A later landing ([openerId] null) ends it.
Animation<double> _useOpenerHighlight(
  BuildContext context,
  String? openerId, {
  required bool ready,
}) {
  final routeAnimation = ModalRoute.of(context)?.animation;
  final reducedMotion = reduceMotionOf(context);
  final controller = useAnimationController(
    duration: _openerHighlightTransition,
  );
  // Each landing shows once, even if the opener leaves and rejoins the list.
  final shown = useRef<String?>(null);
  useEffect(() {
    if (openerId == null) {
      shown.value = null;
      controller.value = 0;
      return null;
    }
    if (!ready || shown.value == openerId) return null;
    var disposed = false;
    Timer? revealTimer;
    Timer? dismissTimer;

    void animateTo(double target) => reducedMotion
        ? controller.value = target
        : controller.animateTo(target, curve: Curves.easeOutCubic).ignore();

    void reveal() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (disposed) return;
        revealTimer = Timer(_openerHighlightDelay, () {
          if (disposed) return;
          shown.value = openerId;
          animateTo(1);
          dismissTimer = Timer(_openerHighlightDuration, () => animateTo(0));
        });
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
      revealTimer?.cancel();
      dismissTimer?.cancel();
      controller.stop();
      // A tint cut short ends here rather than staying on.
      if (context.mounted) controller.value = 0;
    };
  }, [openerId, ready, reducedMotion, routeAnimation]);
  return controller;
}

/// A message row's background: transparent, or for the highlighted opener
/// the landing tint at [tint]'s strength. A fading tint rebuilds only this
/// [Material], not the row.
class _MessageRowMaterial extends StatelessWidget {
  const _MessageRowMaterial({
    required this.tint,
    required this.borderRadius,
    required this.child,
  });

  final Animation<double>? tint;
  final BorderRadius borderRadius;
  final Widget child;

  Widget _material(Color color, Widget child) => Material(
    color: color,
    borderRadius: borderRadius,
    // The media carousel intentionally continues through the list's trailing
    // gutter. InkWell still clips its ink to [borderRadius], while leaving
    // overflowing message content visible.
    clipBehavior: Clip.none,
    child: child,
  );

  @override
  Widget build(BuildContext context) {
    final tint = this.tint;
    if (tint == null) return _material(Colors.transparent, child);
    return AnimatedBuilder(
      animation: tint,
      child: child,
      builder: (context, child) => _material(
        tint.value == 0
            ? Colors.transparent
            : context.colors.primary.withValues(
                alpha: _openerHighlightOpacity * tint.value,
              ),
        child!,
      ),
    );
  }
}
