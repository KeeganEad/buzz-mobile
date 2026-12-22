import 'ios_composition_layer.dart';
import '../theme/theme.dart';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Theme;

/// Presents a full-screen utility page with the same bottom-up motion as Search.
class BottomUpPageRoute<T> extends PageRouteBuilder<T> {
  BottomUpPageRoute({
    required WidgetBuilder builder,
    required bool reducedMotion,
    this.platformBackGestures = false,
  }) : super(
         opaque:
             platformBackGestures ||
             defaultTargetPlatform == TargetPlatform.iOS,
         allowSnapshotting: false,
         transitionDuration: reducedMotion
             ? Duration.zero
             : defaultTargetPlatform == TargetPlatform.iOS
             ? CupertinoRouteTransitionMixin.kTransitionDuration
             : const Duration(milliseconds: 260),
         reverseTransitionDuration: reducedMotion
             ? Duration.zero
             : defaultTargetPlatform == TargetPlatform.iOS
             ? CupertinoRouteTransitionMixin.kTransitionDuration
             : const Duration(milliseconds: 220),
         pageBuilder: (context, animation, secondaryAnimation) =>
             IosCompositionLayer(
               color: context.colors.surface,
               child: builder(context),
             ),
         transitionsBuilder: (context, animation, secondaryAnimation, child) =>
             reducedMotion
             ? child
             : defaultTargetPlatform == TargetPlatform.iOS
             ? CupertinoFullscreenDialogTransition(
                 primaryRouteAnimation: animation,
                 secondaryRouteAnimation: secondaryAnimation,
                 linearTransition: false,
                 child: child,
               )
             : SlideTransition(
                 position: animation.drive(
                   Tween(
                     begin: const Offset(0, 1),
                     end: Offset.zero,
                   ).chain(CurveTween(curve: Curves.easeOutCubic)),
                 ),
                 child: child,
               ),
       );

  /// Keeps the platform's interactive Back (the iOS edge swipe and Android's
  /// predictive Back preview) on an opaque page. Opening, and closing by a
  /// button or a plain Back press, still use the bottom-up slide.
  final bool platformBackGestures;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (!platformBackGestures) {
      return super.buildTransitions(
        context,
        animation,
        secondaryAnimation,
        child,
      );
    }
    // The platform transition stays mounted for its gesture handlers and only
    // moves the page while a Back gesture drives the route. The tree keeps one
    // shape in both modes, so the page keeps its state when a gesture starts.
    final dragging = popGestureInProgress;
    return Theme.of(context).pageTransitionsTheme.buildTransitions<T>(
      this,
      context,
      dragging ? animation : kAlwaysCompleteAnimation,
      secondaryAnimation,
      super.buildTransitions(
        context,
        dragging ? kAlwaysCompleteAnimation : animation,
        kAlwaysDismissedAnimation,
        child,
      ),
    );
  }

  static final _coveringSheets = Expando<ValueNotifier<int>>();

  /// Tracks sheet coverage through disposal, including the reverse transition.
  static ValueListenable<int> sheetsAbove(ModalRoute<dynamic> route) =>
      _coveringSheets[route] ??= ValueNotifier(0);

  static final _retained = Expando<int>();

  static bool hasRetainedControls(ModalRoute<dynamic>? route) =>
      route != null && (_retained[route] ?? 0) > 0;

  /// Keep the presenting route's controls mounted through a modal's exit.
  static VoidCallback retainControlsForSheet(ModalRoute<dynamic> route) {
    final count = _coveringSheets[route] ??= ValueNotifier(0);
    count.value++;
    _retained[route] = (_retained[route] ?? 0) + 1;
    return () {
      _retained[route] = _retained[route]! - 1;
      count.value--;
    };
  }

  ModalRoute<dynamic>? _coveredRoute;

  void _setCoveredRoute(ModalRoute<dynamic>? route) {
    if (identical(route, _coveredRoute)) return;
    final previous = _coveredRoute;
    if (previous != null) _coveringSheets[previous]!.value--;
    _coveredRoute = route;
    if (route != null) {
      (_coveringSheets[route] ??= ValueNotifier(0)).value++;
    }
  }

  @override
  void didChangePrevious(Route<dynamic>? previousRoute) {
    super.didChangePrevious(previousRoute);
    _setCoveredRoute(previousRoute is ModalRoute ? previousRoute : null);
  }

  @override
  void dispose() {
    _setCoveredRoute(null);
    super.dispose();
  }
}
