import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// Keeps manual sync available without adding a loading gap to the feed.
class SilentRefresh extends HookWidget {
  const SilentRefresh({
    required this.onRefresh,
    required this.child,
    super.key,
  });

  final RefreshCallback onRefresh;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final status = useRef<RefreshIndicatorStatus?>(null);
    return RefreshIndicator.noSpinner(
      onRefresh: onRefresh,
      semanticsLabel: 'Pull to refresh',
      onStatusChange: (value) => status.value = value,
      // A fling reaching the top must not arm a refresh.
      notificationPredicate: (event) =>
          defaultScrollNotificationPredicate(event) &&
          !(status.value == RefreshIndicatorStatus.drag &&
              (event is ScrollUpdateNotification && event.dragDetails == null ||
                  event is OverscrollNotification &&
                      event.dragDetails == null)),
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          overscroll: false,
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
        ),
        child: child,
      ),
    );
  }
}
