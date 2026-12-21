import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';
import 'buzz_navigation_metrics.dart';
import 'ios_glass_navigation_button.dart';
import 'native_route_controls.dart';
import 'navigation_button_group.dart';

/// A round icon control for top-level page headers: native glass on iOS and
/// the shared navigation button style on Android, at one size.
///
/// Next to another one in a header's actions, it joins it in one
/// [NavigationButtonGroup] pill.
class NavigationIconButton extends HookWidget implements NavigationGroupable {
  const NavigationIconButton({
    required this.icon,
    required this.materialIcon,
    required this.semanticLabel,
    required this.onPressed,
    this.overlay,
    this.androidBackgroundColor,
    super.key,
  });

  /// The native glyph on iOS.
  final IosGlassNavigationIcon icon;

  /// The glyph on Android.
  final IconData materialIcon;
  final Color? androidBackgroundColor;
  final String semanticLabel;
  final VoidCallback? onPressed;

  /// Drawn over the glyph without taking taps, such as an unread dot.
  final Widget? overlay;

  @override
  NavigationGroupItem get groupItem => NavigationGroupItem(
    icon: icon,
    materialIcon: materialIcon,
    semanticLabel: semanticLabel,
    onPressed: onPressed,
    overlay: overlay,
  );

  @override
  Widget build(BuildContext context) {
    final overlay = this.overlay;
    final button = _buildButton(context);
    final content = overlay == null
        ? button
        : Stack(
            alignment: Alignment.center,
            children: [
              button,
              Positioned.fill(child: IgnorePointer(child: overlay)),
            ],
          );
    if (defaultTargetPlatform != TargetPlatform.iOS) return content;
    // Native glass can't show under a covering route, so it goes offstage
    // there, holding its place: unpainted, the native view leaves the screen
    // but stays alive. Re-creating it as the route pops can empty iOS's
    // accessibility tree.
    return SizedBox.square(
      dimension: buzzNavigationActionSize,
      child: Offstage(
        offstage: !useNativeRouteControlsVisible(context),
        child: content,
      ),
    );
  }

  Widget _buildButton(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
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
      style: androidNavigationButtonStyle(context).copyWith(
        backgroundColor: androidBackgroundColor == null
            ? null
            : WidgetStatePropertyAll(androidBackgroundColor),
      ),
      icon: Icon(materialIcon),
      onPressed: onPressed,
    );
  }
}
