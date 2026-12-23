import 'package:flutter/widgets.dart';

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
