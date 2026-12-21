import 'package:flutter/material.dart';
import '../theme/theme.dart';
import '../theme/expressive.dart';

Color segmentFill(BuildContext context) {
  final fill = context.theme.brightness == Brightness.light
      ? context.buzz.affordanceSubtle
      : context.buzz.surfacePopover;
  return context.colors.surface == fill
      ? context.colors.surfaceContainerHighest
      : fill;
}

BorderRadius segmentCorners(bool first, bool last) => BorderRadius.vertical(
  top: Radius.circular(first ? Radii.control : Radii.xs),
  bottom: Radius.circular(last ? Radii.control : Radii.xs),
);

Widget segmentedRow(
  BuildContext context,
  int index,
  int count,
  Widget child, {
  double inset = Grid.xs,
  Color? fill,
}) {
  if (!expressiveAndroid) return child;
  return Padding(
    padding: EdgeInsets.fromLTRB(
      inset,
      0,
      inset,
      index == count - 1 ? 0 : Grid.quarter,
    ),
    child: Material(
      color: fill ?? segmentFill(context),
      clipBehavior: Clip.antiAlias,
      borderRadius: segmentCorners(index == 0, index == count - 1),
      child: fill == null ? SegmentAvatarSurface(child: child) : child,
    ),
  );
}

/// Keep neutral avatar fills distinct from light grouped rows.
class SegmentAvatarSurface extends InheritedWidget {
  const SegmentAvatarSurface({super.key, required super.child});
  static Color? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SegmentAvatarSurface>() != null
      ? fill(context)
      : null;

  static Color? fill(BuildContext context) =>
      context.theme.brightness == Brightness.light
      ? context.buzz.affordanceSelected
      : null;
  @override
  bool updateShouldNotify(SegmentAvatarSurface oldWidget) => false;
}
