import 'dart:math' show min;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'ios_navigation_bar.dart';
import 'duo_toolbar.dart';

/// The shared top-edge treatment, independent of a header's controls.
///
/// iOS uses the native soft edge and Android uses a solid surface.
/// The child remains interactive and
/// supplies its own safe-area padding.
class NavigationBackdrop extends StatelessWidget {
  const NavigationBackdrop({
    super.key,
    required this.child,
    this.active = true,
    this.prefersSoftTopEdge = false,
    this.suppressNativeView = false,
    this.fade = false,
    this.fadeFrom,
  });

  /// Lets content scroll under the whole header with no surface: the page
  /// color is strongest behind the status bar and title and fades to clear
  /// at the bottom, so glass controls and chips sit over the content.
  final bool fade;

  /// How far down a [fade] stays strong before clearing: the bottom of the
  /// header's title row, so only the row below it (such as chips) fades.
  /// Without it, the fade starts 60% of the way down.
  final double? fadeFrom;

  final Widget child;

  /// Activates the header surface; UIKit owns native scroll-edge visibility.
  final bool active;

  /// Use the top-level navigation edge without an always-on material tint.
  final bool prefersSoftTopEdge;

  /// Flutter backdrop transitions cannot composite over a native platform view.
  final bool suppressNativeView;

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.iOS && !suppressNativeView) {
      return Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: IosNavigationBar(
                  title: '',
                  centerTitleInPane:
                      DuoToolbarScope.maybeOf(context)?.strip != null,
                  backdropOnly: true,
                  prefersSoftTopEdge: prefersSoftTopEdge,
                  alwaysFrosted: !prefersSoftTopEdge,
                ),
              ),
            ),
          ),
          child,
        ],
      );
    }
    if (fade) {
      // Keep the controls mounted when scrolling crosses the top edge.
      // Replacing their parent would restart the profile image load.
      // Top-level pages sit on the surface color. A nearer Scaffold can be
      // another page's, in another theme, so don't read it.
      final page = context.colors.surface;
      final statusInset = MediaQuery.paddingOf(context).top;
      return Stack(
        children: [
          if (active)
            Positioned.fill(
              child: IgnorePointer(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final height = constraints.maxHeight;
                    final status = height > 0
                        ? (statusInset / height).clamp(0.0, 0.5)
                        : 0.0;
                    // Always leave a short band to fade across, so a header
                    // with nothing below its title doesn't end in a hard edge.
                    final from = fadeFrom;
                    final solid = from == null || height <= 0
                        ? 0.6
                        : (min(from, height - Grid.xs) / height).clamp(
                            status,
                            1.0,
                          );
                    return DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: [0, status, solid, 1],
                          colors: [
                            page,
                            page.withValues(alpha: 0.95),
                            page.withValues(alpha: 0.75),
                            page.withValues(alpha: 0),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          child,
        ],
      );
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      return ClipRect(
        child: ColoredBox(
          color: active ? context.colors.surface : Colors.transparent,
          child: child,
        ),
      );
    }
    return ClipRect(
      child: BackdropFilter(
        enabled: active,
        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: ColoredBox(
          color: active
              ? context.colors.surface.withValues(alpha: 0.45)
              : Colors.transparent,
          child: child,
        ),
      ),
    );
  }
}
