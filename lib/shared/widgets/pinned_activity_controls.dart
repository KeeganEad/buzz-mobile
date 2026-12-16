import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show OrdinalSortKey;

import 'package:flutter_hooks/flutter_hooks.dart';
import '../theme/theme.dart';
import 'duo_toolbar.dart';
import 'ios_navigation_bar.dart';
import 'ios_scroll_to_top.dart';
import 'navigation_backdrop.dart';

/// Space to the first line box, allowing for the heading’s own leading.
const inboxHeadingGap = Grid.md - Grid.quarter;

bool usesPinnedInboxToolbar(BuildContext context) =>
    defaultTargetPlatform == TargetPlatform.iOS &&
    MediaQuery.sizeOf(context).shortestSide < 600;

Widget _statusEdge(double top) => IgnorePointer(
  child: NavigationBackdrop(
    fade: true,
    suppressNativeView: true,
    fadeFrom: top - Grid.xs,
    child: SizedBox(height: top, width: double.infinity),
  ),
);

/// Both feeds send scroll depth to UIKit without rebuilding their rows.
class ActivityScrollScaffold extends HookWidget {
  const ActivityScrollScaffold({
    super.key,
    required this.backgroundColor,
    required this.body,
    required this.toolbar,
  });
  final Color backgroundColor;
  final Widget body;
  final Widget toolbar;

  @override
  Widget build(BuildContext context) {
    final offset = useValueNotifier(0.0);
    return IosScrollToTop(
      child: IosNavigationScrollScope(
        offset: offset,
        child: NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0 &&
                notification.metrics.axis == Axis.vertical) {
              offset.value = notification.metrics.pixels;
            }
            return false;
          },
          child: Scaffold(
            backgroundColor: backgroundColor,
            // UIKit paints the soft edge beyond the bar's bounds. Keep it
            // outside the sliver and its clip, as on Messages.
            body: usesPinnedInboxToolbar(context)
                ? Stack(
                    fit: StackFit.expand,
                    children: [
                      Semantics(
                        container: true,
                        explicitChildNodes: true,
                        sortKey: const OrdinalSortKey(1),
                        child: Padding(
                          padding: duoContentInsetsOf(context),
                          child: body,
                        ),
                      ),
                      Semantics(
                        container: true,
                        explicitChildNodes: true,
                        sortKey: const OrdinalSortKey(0),
                        child: _FixedDuringSwipe(
                          child: Stack(
                            key: const ValueKey('inbox-toolbar-overlay'),
                            clipBehavior: Clip.none,
                            children: [toolbar],
                          ),
                        ),
                      ),
                    ],
                  )
                : body,
          ),
        ),
      ),
    );
  }
}

/// Keep the iPhone toolbar pinned while the segments scroll with each feed.
List<Widget> activityHeaderSlivers(
  BuildContext context, {
  required double top,
  required Widget segments,
  Widget? scrollingToolbar,
  double? toolbarHeight,
}) {
  if (scrollingToolbar != null && usesPinnedInboxToolbar(context)) {
    return [
      SliverToBoxAdapter(child: SizedBox(height: toolbarHeight!)),
      SliverToBoxAdapter(child: _FixedDuringSwipe(child: segments)),
    ];
  }
  return [
    PinnedHeaderSliver(child: _statusEdge(top)),
    if (scrollingToolbar != null)
      SliverToBoxAdapter(
        child: SizedBox(
          height: (toolbarHeight! - top).clamp(0.0, double.infinity),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // The native bar already includes the status inset.
              Positioned.fill(
                top: -top,
                child: Stack(
                  children: [
                    _FixedDuringSwipe(
                      child: Stack(children: [scrollingToolbar]),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    SliverToBoxAdapter(child: _FixedDuringSwipe(child: segments)),
  ];
}

/// Cancels the page translation for header content only. Vertical scrolling remains independent.
class InboxPageOffset extends InheritedWidget {
  const InboxPageOffset({
    super.key,
    required super.child,
    required this.progress,
    required this.index,
    required this.distance,
  });
  final Animation<double> progress;
  final int index;
  // The page includes the Duo rail inset, even when the labels exclude it.
  final double distance;
  @override
  bool updateShouldNotify(InboxPageOffset oldWidget) =>
      oldWidget.progress != progress ||
      oldWidget.index != index ||
      oldWidget.distance != distance;
}

class _FixedDuringSwipe extends StatelessWidget {
  const _FixedDuringSwipe({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final page = context.dependOnInheritedWidgetOfExactType<InboxPageOffset>();
    if (page == null) return child;
    return AnimatedBuilder(
      animation: page.progress,
      child: child,
      builder: (context, child) {
        final dx =
            (page.progress.value - page.index) *
            (Directionality.of(context) == TextDirection.ltr ? 1 : -1);
        return Transform.translate(
          offset: Offset(dx * page.distance, 0),
          child: child,
        );
      },
    );
  }
}
