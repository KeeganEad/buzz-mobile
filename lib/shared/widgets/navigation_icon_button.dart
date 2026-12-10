import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';
import 'buzz_navigation_metrics.dart';
import 'ios_glass_navigation_button.dart';
import 'native_route_controls.dart';

/// A round icon control for top-level page headers: native glass on iOS and
/// the shared navigation button style on Android, at one size.
class NavigationIconButton extends HookWidget {
  const NavigationIconButton({
    required this.icon,
    required this.materialIcon,
    required this.semanticLabel,
    required this.onPressed,
    super.key,
  });

  /// The native glyph on iOS.
  final IosGlassNavigationIcon icon;

  /// The glyph on Android.
  final IconData materialIcon;
  final String semanticLabel;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      // Native glass can't sit under a covering route, so hold its place.
      if (!useNativeRouteControlsVisible(context)) {
        return const SizedBox.square(dimension: buzzNavigationActionSize);
      }
      return IosGlassNavigationButton(
        icon: icon,
        semanticLabel: semanticLabel,
        width: buzzNavigationActionSize,
        height: buzzNavigationActionSize,
        controlSize: buzzNavigationActionSize,
        foregroundColor: context.colors.onSurface,
        onPressed: onPressed,
      );
    }
    return IconButton(
      tooltip: semanticLabel,
      style: androidNavigationButtonStyle(context),
      icon: Icon(materialIcon),
      onPressed: onPressed,
    );
  }
}
