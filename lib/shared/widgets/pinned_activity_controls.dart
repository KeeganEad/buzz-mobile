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

Widget _statusEdge(double top) => IgnorePointer(
  child: NavigationBackdrop(
    fade: true,
    suppressNativeView: true,
    fadeFrom: top - Grid.xs,
    child: SizedBox(height: top, width: double.infinity),
  ),
);

// The pinned toolbar is a sibling of the viewport, outside Scrollable.of.
class _PinnedFeed extends InheritedWidget {
  const _PinnedFeed(this.scrolling, {required super.child});
  final ValueNotifier<bool> scrolling;

  @override
  bool updateShouldNotify(_PinnedFeed oldWidget) =>
      scrolling != oldWidget.scrolling;
}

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

  static ValueNotifier<bool>? pinnedScrollingOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_PinnedFeed>()?.scrolling;

  @override
  Widget build(BuildContext context) {
    final page = context.dependOnInheritedWidgetOfExactType<InboxPageOffset>();
    final offset = useValueNotifier(0.0);
    final scrolling = useValueNotifier(false);
    return IosScrollToTop(
      child: IosNavigationScrollScope(
        offset: offset,
        child: NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0 &&
                notification.metrics.axis == Axis.vertical) {
              if (notification is ScrollStartNotification) {
                scrolling.value = true;
              }
              if (notification is ScrollEndNotification) {
                scrolling.value = false;
              }
              offset.value = notification.metrics.pixels;
            }
            return false;
          },
          child: Scaffold(
            backgroundColor: page?.paintsCanvas == true
                ? Colors.transparent
                : backgroundColor,
            // UIKit paints the soft edge beyond the bar's bounds. Keep it
            // outside the sliver and its clip, as on Messages.
            body: usesPhoneHomeToolbar(context)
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
                            children: [_PinnedFeed(scrolling, child: toolbar)],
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
  if (scrollingToolbar != null && usesPhoneHomeToolbar(context)) {
    return [
      SliverToBoxAdapter(child: SizedBox(height: toolbarHeight!)),
      SliverToBoxAdapter(child: _FixedDuringSwipe(child: segments)),
    ];
  }
  // The Duo row shares vertical space with the status indicators. Keep
  // it inside the painted toolbar sliver and below the pinned fade.
  final header =
      scrollingToolbar != null && defaultTargetPlatform == TargetPlatform.iOS
      ? IosNavigationMetrics.of(
          context,
        ).portraitHeaderFor(MediaQuery.sizeOf(context))
      : null;
  final edge = header == null ? top : header.top.clamp(0.0, top);
  return [
    PinnedHeaderSliver(
      // Only the short edge contributes to scroll extent. Paint the full
      // status inset beside the row without pushing the toolbar down.
      child: header == null || edge == top
          ? _statusEdge(edge)
          : _FixedDuringSwipe(
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  SizedBox(height: edge, width: double.infinity),
                  Positioned(
                    left: header.left,
                    top: 0,
                    width: header.width,
                    child: _statusEdge(edge),
                  ),
                  if (header.left > 0)
                    Positioned(
                      left: 0,
                      top: 0,
                      width: header.left,
                      child: _statusEdge(top),
                    ),
                  if (header.right < MediaQuery.sizeOf(context).width)
                    Positioned(
                      left: header.right,
                      top: 0,
                      right: 0,
                      child: _statusEdge(top),
                    ),
                ],
              ),
            ),
    ),
    if (scrollingToolbar != null)
      SliverToBoxAdapter(
        child: SizedBox(
          height: (toolbarHeight! - edge).clamp(0.0, double.infinity),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // The native bar already includes the status inset.
              Positioned.fill(
                top: -edge,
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
    required this.paintsCanvas,
  });
  final Animation<double> progress;
  final int index;
  // The page includes the Duo rail inset, even when the labels exclude it.
  final double distance;
  final bool paintsCanvas;
  @override
  bool updateShouldNotify(InboxPageOffset oldWidget) =>
      oldWidget.progress != progress ||
      oldWidget.index != index ||
      oldWidget.distance != distance ||
      oldWidget.paintsCanvas != paintsCanvas;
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
