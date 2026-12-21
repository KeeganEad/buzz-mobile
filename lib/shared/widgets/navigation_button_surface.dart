import 'package:buzz/shared/theme/expressive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'concentric_sheet_surface.dart';
import 'outer_shadow.dart';
import 'mobile_tab_footer_backdrop.dart';

/// Native iOS glass with an opaque Material capsule on other platforms.
class NavigationButtonSurface extends StatelessWidget {
  const NavigationButtonSurface({
    required this.child,
    this.capsule = false,
    this.floating = false,
    this.backgroundColor,
    super.key,
  });

  /// Lifts the Material surface off the content it floats over, as the
  /// bottom bar does; iOS glass separates itself.
  final bool floating;

  final Widget child;

  /// Optional Material background; native iOS glass retains its own treatment.
  final Color? backgroundColor;

  /// Uses fully rounded ends instead of device-concentric corners.
  final bool capsule;

  @override
  Widget build(BuildContext context) {
    if (NavigationGlassGroup.maybeOf(context)) return child;
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      if (floating && defaultTargetPlatform == TargetPlatform.android) {
        if (expressiveToolbar) {
          final side = context.navigationControlStroke;
          return Material(
            color: toolbarSurface(context),
            surfaceTintColor: Colors.transparent,
            shape: capsule
                ? StadiumBorder(side: side)
                : CircleBorder(side: side),
            clipBehavior: Clip.antiAlias,
            child: child,
          );
        }
        final dark = context.theme.brightness == Brightness.dark;
        return OuterShadow(
          shape: const StadiumBorder(),
          shadows: [
            BoxShadow(
              color: context.colors.shadow.withValues(alpha: .10),
              blurRadius: 20,
              offset: const Offset(0, 8),
            ),
          ],
          child: Material(
            color: backgroundColor ?? context.colors.surface,
            shape: StadiumBorder(
              side: BorderSide(
                color: context.colors.outlineVariant.withValues(
                  alpha: dark ? .20 : .38,
                ),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: child,
          ),
        );
      }
      final tokens = context.buzz;
      final shape = StadiumBorder(
        side: floating
            ? BorderSide(color: tokens.rimLit)
            : headerButtonStroke(context, fill: backgroundColor),
      );
      if (!floating) {
        return Material(
          // Desktop's quiet app gray, shared with the header controls.
          color:
              backgroundColor ?? lightHeaderFill(context) ?? tokens.surfaceApp,
          shape: shape,
          clipBehavior: Clip.antiAlias,
          child: child,
        );
      }
      // Frosted glass: a light tint over a heavy saturated blur, a lit
      // rim, and a smooth stacked lift.
      return OuterShadow(
        shape: const StadiumBorder(),
        shadows: tokens.shadowFloating,
        child: ClipPath(
          clipper: const ShapeBorderClipper(shape: StadiumBorder()),
          child: BackdropFilter(
            filter: BuzzTokens.frostChrome,
            child: Material(
              color: backgroundColor ?? tokens.glassChrome,
              shape: shape,
              clipBehavior: Clip.antiAlias,
              child: child,
            ),
          ),
        ),
      );
    }
    return ConcentricSheetSurface(
      enabled: true,
      usesGlass: true,
      capsule: capsule,
      providesSheetSurface: false,
      padding: EdgeInsets.zero,
      minimumRadius: Radii.navigationCapsule,
      contentClipRadius: capsule ? 9999 : Radii.navigationCapsule,
      child: child,
    );
  }
}

/// Uses the shared native navigation glass instead of a separate surface.
class NavigationGlassGroup extends InheritedWidget {
  const NavigationGlassGroup({
    super.key,
    required super.child,
    this.diameter = 56,
  });

  final double diameter;

  static double diameterOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<NavigationGlassGroup>()
          ?.diameter ??
      56;

  static bool maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NavigationGlassGroup>() !=
      null;

  @override
  bool updateShouldNotify(NavigationGlassGroup oldWidget) =>
      diameter != oldWidget.diameter;
}
