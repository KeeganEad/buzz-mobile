import 'package:buzz/shared/theme/expressive.dart';
import 'dart:math' as math;
import 'dart:ui' show SemanticsRole;

import 'package:flutter/material.dart';

import '../theme/buzz_icons.dart';
import '../theme/theme.dart';

/// How app popovers enter: a quick fade while scaling up from slightly small.
const appPopoverEnterDuration = Duration(milliseconds: 150);
const appPopoverEnterCurve = Curves.easeOutCubic;
const appPopoverStartScale = 0.96;
const _popoverExitDuration = Duration(milliseconds: 110);

/// Elevation shared by anchored menus and composer popover surfaces.
const appPopoverElevation = 8.0;

/// Returns the translucent surface color shared by app popovers.
Color appPopoverColor(BuildContext context) => context.buzz.surfacePopover;

/// Returns the shadow color shared by app popovers.
Color appPopoverShadowColor(BuildContext context) =>
    context.colors.shadow.withValues(alpha: 0.18);

/// Returns the grouped-container shape and shared popover hairline.
RoundedRectangleBorder appPopoverShape(BuildContext context) =>
    expressiveAndroid
    ? expressiveMenuShape
    : RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.popover),
        side: BorderSide(color: context.buzz.borderStandard),
      );

/// Space between a menu's edge and its rows, equal on every side so a
/// selected row's fill sits evenly inside the menu.
const double appMenuInset = Grid.half;

/// One menu row: an optional leading mark, a label, an optional trailing
/// mark such as a checkmark, and a fill when [selected]. Its corners follow
/// the menu's, inset by
/// [appMenuInset]. Show rows with [showAnchoredPopoverContent] and a
/// `menuPadding` of that inset.
class AppMenuRow extends StatelessWidget {
  const AppMenuRow({
    required this.label,
    required this.onTap,
    this.leading,
    this.trailing,
    this.selected = false,
    this.useSelectionCheckmark = false,
    super.key,
  });

  final String label;
  final Widget? leading;
  final Widget? trailing;
  final bool selected;

  /// Mark the current choice at the trailing edge instead of filling the row.
  final bool useSelectionCheckmark;

  final VoidCallback onTap;

  static const _radius = BorderRadius.all(
    Radius.circular(Radii.popover - appMenuInset),
  );

  @override
  Widget build(BuildContext context) {
    // Ink paints the selected fill beneath the press and focus highlight.
    final row = Ink(
      decoration: BoxDecoration(
        color: selected && !useSelectionCheckmark
            ? context.buzz.affordanceFloatingSelected
            : null,
        borderRadius: _radius,
      ),
      // At least a touch target tall, growing with large text.
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Grid.xl),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Grid.twelve,
            vertical: Grid.half,
          ),
          child: IconTheme.merge(
            data: IconThemeData(
              size: Grid.inventoryIconSize,
              color: context.colors.onSurface,
            ),
            child: Row(
              children: [
                if (leading != null) ...[
                  leading!,
                  const SizedBox(width: Grid.twelve),
                ],
                // The label wraps rather than hiding text at large sizes.
                Expanded(
                  child: Text(
                    label,
                    style:
                        (expressiveAndroid
                                ? context.textTheme.bodyLarge
                                : context.textTheme.labelLarge)
                            ?.copyWith(color: context.colors.onSurface),
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: Grid.twelve),
                  trailing!,
                ],
                if (selected && useSelectionCheckmark) ...[
                  const SizedBox(width: Grid.twelve),
                  const Icon(BuzzIcons.check),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    // Reads as a menu item, as Material's PopupMenuItem does, and says
    // which row is current.
    return MergeSemantics(
      child: Semantics(
        role: SemanticsRole.menuItem,
        enabled: true,
        button: true,
        selected: selected,
        child: InkWell(
          onTap: onTap,
          borderRadius: _radius,
          // A quiet rounded fill while pressed, no ripple.
          splashFactory: NoSplash.splashFactory,
          highlightColor: context.buzz.affordanceFloatingHover,
          child: row,
        ),
      ),
    );
  }
}

/// The horizontal edge a popover aligns to on its triggering control.
enum AnchoredPopoverAlignment {
  /// Aligns the popover's leading edge with the trigger's leading edge.
  start,

  /// Centers the popover horizontally on the trigger.
  center,

  /// Aligns the popover's trailing edge with the trigger's trailing edge.
  end,
}

/// Shows an anchored, cross-platform popup menu with the Activity controls'
/// sizing, motion, and safe-area placement.
Future<T?> showAnchoredPopover<T>({
  required BuildContext context,
  required List<PopupMenuEntry<T>> items,
  required double width,
  required AnchoredPopoverAlignment alignment,
  Color? color,
  ShapeBorder? shape,
  double elevation = appPopoverElevation,
  Color? shadowColor,
  Offset offset = Offset.zero,
  EdgeInsetsGeometry menuPadding = const EdgeInsets.all(appMenuInset),
  Clip clipBehavior = Clip.antiAlias,
  Key? surfaceKey,
}) => showAnchoredPopoverContent<T>(
  context: context,
  items: items,
  width: width,
  alignment: alignment,
  color: color,
  shape: shape,
  elevation: elevation,
  shadowColor: shadowColor,
  offset: offset,
  menuPadding: menuPadding,
  clipBehavior: clipBehavior,
  surfaceKey: surfaceKey,
);

Future<T?> showAnchoredPopoverContent<T>({
  required BuildContext context,
  double startScale = appPopoverStartScale,
  required List<Widget> items,
  required double width,
  required AnchoredPopoverAlignment alignment,
  Color? color,
  ShapeBorder? shape,
  double elevation = appPopoverElevation,
  Color? shadowColor,
  Offset offset = Offset.zero,
  EdgeInsetsGeometry menuPadding = EdgeInsets.zero,
  Clip clipBehavior = Clip.antiAlias,
  Key? surfaceKey,
}) async {
  final navigator = Navigator.of(context);
  final overlay = navigator.overlay;
  final triggerRenderObject = context.findRenderObject();
  final overlayRenderObject = overlay?.context.findRenderObject();
  if (triggerRenderObject is! RenderBox || overlayRenderObject is! RenderBox) {
    return Future<T?>.value();
  }

  final triggerRect = MatrixUtils.transformRect(
    triggerRenderObject.getTransformTo(overlayRenderObject),
    Offset.zero & triggerRenderObject.size,
  );
  final overlayRect = Offset.zero & overlayRenderObject.size;
  final mediaQuery = MediaQuery.of(context);

  final route = _AnchoredPopoverRoute<T>(
    startScale: startScale,
    position: RelativeRect.fromRect(triggerRect, overlayRect),
    items: items,
    width: width,
    alignment: alignment,
    offset: offset,
    color: color ?? appPopoverColor(context),
    shape: shape ?? appPopoverShape(context),
    elevation: expressiveAndroid && elevation == appPopoverElevation
        ? 3
        : elevation,
    shadowColor: shadowColor ?? appPopoverShadowColor(context),
    menuPadding: menuPadding,
    clipBehavior: clipBehavior,
    surfaceKey: surfaceKey,
    screenPadding: EdgeInsets.fromLTRB(
      math.max(Grid.xxs, mediaQuery.padding.left),
      math.max(Grid.xxs, mediaQuery.padding.top),
      math.max(Grid.xxs, mediaQuery.padding.right),
      math.max(Grid.xxs, mediaQuery.padding.bottom),
    ),
    reducedMotion: mediaQuery.disableAnimations,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
  );
  final result = await navigator.push<T>(route);
  return result;
}

class _AnchoredPopoverRoute<T> extends PopupRoute<T> {
  final double startScale;
  final RelativeRect position;
  final List<Widget> items;
  final double width;
  final AnchoredPopoverAlignment alignment;
  final Offset offset;
  final Color color;
  final ShapeBorder shape;
  final double elevation;
  final Color shadowColor;
  final EdgeInsetsGeometry menuPadding;
  final Clip clipBehavior;
  final Key? surfaceKey;
  final EdgeInsets screenPadding;
  final bool reducedMotion;
  final String _barrierLabel;

  _AnchoredPopoverRoute({
    required this.startScale,
    required this.position,
    required this.items,
    required this.width,
    required this.alignment,
    required this.offset,
    required this.color,
    required this.shape,
    required this.elevation,
    required this.shadowColor,
    required this.menuPadding,
    required this.clipBehavior,
    required this.surfaceKey,
    required this.screenPadding,
    required this.reducedMotion,
    required String barrierLabel,
  }) : _barrierLabel = barrierLabel;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => _barrierLabel;

  @override
  Duration get transitionDuration =>
      reducedMotion ? Duration.zero : appPopoverEnterDuration;

  @override
  Duration get reverseTransitionDuration =>
      reducedMotion ? Duration.zero : _popoverExitDuration;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final curvedAnimation = animation.drive(
      CurveTween(curve: appPopoverEnterCurve),
    );
    final scaleAnimation = Tween<double>(
      begin: startScale,
      end: 1,
    ).animate(curvedAnimation);
    final transformOrigin = switch (alignment) {
      AnchoredPopoverAlignment.start => Alignment.topLeft,
      AnchoredPopoverAlignment.center => Alignment.topCenter,
      AnchoredPopoverAlignment.end => Alignment.topRight,
    };

    return CustomSingleChildLayout(
      delegate: _AnchoredPopoverLayoutDelegate(
        position: position,
        alignment: alignment,
        offset: offset,
        screenPadding: screenPadding,
      ),
      child: FadeTransition(
        key: const ValueKey('activity-popover-fade'),
        opacity: curvedAnimation,
        child: ScaleTransition(
          key: const ValueKey('activity-popover-scale'),
          scale: scaleAnimation,
          alignment: transformOrigin,
          child: Material(
            key: surfaceKey,
            type: MaterialType.card,
            color: color,
            surfaceTintColor: Colors.transparent,
            elevation: elevation,
            shadowColor: shadowColor,
            shape: shape,
            clipBehavior: clipBehavior,
            child: SizedBox(
              width: width,
              child: Semantics(
                role: SemanticsRole.menu,
                scopesRoute: true,
                namesRoute: true,
                explicitChildNodes: true,
                child: SingleChildScrollView(
                  padding: menuPadding,
                  child: ListBody(children: items),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AnchoredPopoverLayoutDelegate extends SingleChildLayoutDelegate {
  final RelativeRect position;
  final AnchoredPopoverAlignment alignment;
  final Offset offset;
  final EdgeInsets screenPadding;

  const _AnchoredPopoverLayoutDelegate({
    required this.position,
    required this.alignment,
    required this.offset,
    required this.screenPadding,
  });

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints.loose(
      Size(
        constraints.maxWidth - screenPadding.horizontal,
        constraints.maxHeight - screenPadding.vertical,
      ),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final anchorBottom = size.height - position.bottom;
    final desiredX = switch (alignment) {
      AnchoredPopoverAlignment.start => position.left + offset.dx,
      AnchoredPopoverAlignment.center =>
        position.left +
            (size.width - position.left - position.right - childSize.width) /
                2 +
            offset.dx,
      AnchoredPopoverAlignment.end =>
        size.width - position.right - childSize.width + offset.dx,
    };
    final minX = screenPadding.left;
    final maxX = size.width - screenPadding.right - childSize.width;
    final x = desiredX.clamp(minX, maxX).toDouble();

    final belowY = anchorBottom + offset.dy;
    final aboveY = position.top - childSize.height - offset.dy;
    final maxY = size.height - screenPadding.bottom - childSize.height;
    final desiredY =
        belowY + childSize.height <= size.height - screenPadding.bottom
        ? belowY
        : aboveY;
    final y = desiredY.clamp(screenPadding.top, maxY).toDouble();

    return Offset(x, y);
  }

  @override
  bool shouldRelayout(_AnchoredPopoverLayoutDelegate oldDelegate) {
    return position != oldDelegate.position ||
        alignment != oldDelegate.alignment ||
        offset != oldDelegate.offset ||
        screenPadding != oldDelegate.screenPadding;
  }
}
