part of '../thread_detail_page.dart';

double _threadTailAlignmentForViewport({
  required double fullHeight,
  required double bottomInset,
}) {
  // The Scaffold resizes the list around the keyboard, so [fullHeight] is
  // already the visible list height.
  final viewportHeight = fullHeight.clamp(1.0, double.infinity).toDouble();
  return (1 - bottomInset / viewportHeight).clamp(0.0, 1.0).toDouble();
}
