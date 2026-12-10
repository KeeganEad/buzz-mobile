part of '../thread_detail_page.dart';

/// The message to highlight for a moment once the page lands on
/// [initialMessageId], after the route settles and the target is [ready].
String? _useLandingHighlight(
  BuildContext context,
  String? initialMessageId, {
  required bool ready,
}) {
  final routeAnimation = ModalRoute.of(context)?.animation;
  final reducedLandingHighlightMotion = MediaQuery.disableAnimationsOf(context);
  final highlightedMessageId = useState<String?>(null);
  useEffect(() {
    final messageId = initialMessageId;
    if (messageId == null || !ready) {
      return null;
    }
    var disposed = false;
    Timer? revealTimer;
    Timer? dismissTimer;

    void revealHighlight() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (disposed) return;
        revealTimer = Timer(_landingHighlightDelay, () {
          if (disposed) return;
          highlightedMessageId.value = messageId;
          dismissTimer = Timer(
            _landingHighlightDuration +
                (reducedLandingHighlightMotion
                    ? Duration.zero
                    : _landingHighlightTransitionDuration),
            () {
              if (!disposed) highlightedMessageId.value = null;
            },
          );
        });
      });
    }

    void handleRouteStatus(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      routeAnimation?.removeStatusListener(handleRouteStatus);
      revealHighlight();
    }

    if (routeAnimation == null ||
        routeAnimation.status == AnimationStatus.completed) {
      revealHighlight();
    } else {
      routeAnimation.addStatusListener(handleRouteStatus);
    }

    return () {
      disposed = true;
      routeAnimation?.removeStatusListener(handleRouteStatus);
      revealTimer?.cancel();
      dismissTimer?.cancel();
    };
  }, [initialMessageId, ready, reducedLandingHighlightMotion, routeAnimation]);
  return highlightedMessageId.value;
}
