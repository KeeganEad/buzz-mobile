import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// Desktop Buzz design-system roles, for the chrome Material doesn't name.
///
/// Values come from buzz-app's `src/shared/design-system/styles/tokens.css`,
/// keyed by the desktop role each field mirrors. The accent defaults to
/// citrus, desktop's default family.
@immutable
class BuzzTokens extends ThemeExtension<BuzzTokens> {
  const BuzzTokens({
    required this.surfaceApp,
    required this.affordanceSubtle,
    required this.affordanceSubtleHover,
    required this.affordanceSelected,
    required this.affordanceFloatingHover,
    required this.affordanceFloatingSelected,
    required this.surfaceNavigationSelected,
    required this.textNavigationSelected,
    required this.textNavigation,
    required this.borderStandard,
    required this.surfacePopover,
    required this.statusOffline,
    required this.textSubtle,
    required this.textMetadata,
    required this.glassChrome,
    required this.glassFloating,
    required this.rimLit,
    required this.shadowFloating,
  });

  /// `--bg-app`: the quiet gray behind chrome such as the tab bar.
  final Color surfaceApp;

  /// `--affordance-subtle`: quiet compact controls such as chips.
  final Color affordanceSubtle;

  /// `--affordance-subtle-hover`: their pressed and hovered fill.
  final Color affordanceSubtleHover;

  /// `--affordance-selected`: a selected neutral control.
  final Color affordanceSelected;

  /// `--affordance-floating-hover`: a pressed row on a floating surface such
  /// as a menu, one step up from the surface in either mode.
  final Color affordanceFloatingHover;

  /// `--affordance-floating-selected`: the current choice on a floating
  /// surface such as a menu.
  final Color affordanceFloatingSelected;

  /// `--surface-sidebar-selected`: the accent's strong step, marking the
  /// current navigation destination.
  final Color surfaceNavigationSelected;

  /// `--text-sidebar-selected`: the accent's ink on that fill.
  final Color textNavigationSelected;

  /// `--text-navigation`: unselected navigation labels and glyphs.
  final Color textNavigation;

  /// `--border-standard`.
  final Color borderStandard;

  /// `--surface-popover`: menus and popovers. White in light; in dark a
  /// raised gray so the menu separates from the black page.
  final Color surfacePopover;

  /// `--status-offline`: the presence dot for someone offline.
  final Color statusOffline;

  /// `--text-subtle`.
  final Color textSubtle;

  /// `--text-metadata`.
  final Color textMetadata;

  /// Frosted glass for chrome that sits right on the content, such as the
  /// tab bar: a tint (35% white in light, 35% dark in dark) over a light,
  /// slightly saturated blur, so what scrolls under it stays faintly
  /// readable as soft shapes rather than smearing to a solid fill. Pair it with
  /// [frostChrome].
  final Color glassChrome;

  /// Frost blur as a Gaussian sigma (CSS `blur(12px)`).
  static const double blurChrome = 12;

  /// The full frost filter for [glassChrome]: [blurChrome] plus a 140%
  /// saturation lift so colors under the glass stay vivid, not muddy.
  static final ui.ImageFilter frostChrome = ui.ImageFilter.compose(
    outer: const ui.ColorFilter.matrix(_saturate140),
    inner: ui.ImageFilter.blur(sigmaX: blurChrome, sigmaY: blurChrome),
  );

  static const List<double> _saturate140 = [
    1.3149, -0.2863, -0.0289, 0, 0, //
    -0.0851, 1.1137, -0.0289, 0, 0, //
    -0.0851, -0.2863, 1.3711, 0, 0, //
    0, 0, 0, 1, 0, //
  ];

  /// `--bg-glass-secondary`: a floating material, mostly opaque so what it
  /// covers is never legible through it. Pair it with [blurFloating].
  final Color glassFloating;

  /// `--rim-lit`: the faint light edge that defines a glass shape.
  final Color rimLit;

  /// Lift for chrome that floats over content: stacked layers that double
  /// in offset and blur, so the shadow fades out without a visible edge.
  final List<BoxShadow> shadowFloating;

  /// `--blur-lg`, as a Gaussian sigma.
  static const double blurFloating = 16;

  static List<BoxShadow> _stacked(Color color, double alpha) => [
    for (final step in const [1.0, 2.0, 4.0, 8.0, 16.0])
      BoxShadow(
        color: color.withValues(alpha: alpha),
        offset: Offset(0, step / 2),
        blurRadius: step,
      ),
  ];

  static final light = BuzzTokens(
    surfaceApp: const Color(0xFFF1F1F2), // neutral-quiet-hover
    affordanceSubtle: const Color(0xFFF5F5F6), // neutral-2
    affordanceSubtleHover: const Color(0xFFF1F1F2), // neutral-quiet-hover
    affordanceSelected: const Color(0xFFE8E8E8), // neutral-3
    affordanceFloatingHover: const Color(0xFFF5F5F6), // neutral-2
    affordanceFloatingSelected: const Color(0xFFDADADA), // neutral-4
    surfaceNavigationSelected: const Color(0xFFBEDA36), // citrus-9
    textNavigationSelected: const Color(0xFF000000), // citrus-contrast
    textNavigation: const Color(0xFF404040), // neutral-navigation-text
    borderStandard: const Color(0xFFE8E8E8), // neutral-3
    surfacePopover: const Color(0xFFFFFFFF), // neutral-1
    statusOffline: const Color(0xFF808080), // neutral-8
    textSubtle: const Color(0xFF525252), // neutral-10
    textMetadata: const Color(0xFF5F5F5F), // neutral-9
    glassChrome: const Color(0x59FFFFFF), // frosted, 35% tint
    glassFloating: const Color(0xC7FFFFFF), // glass-4
    rimLit: const Color(0x73FFFFFF),
    shadowFloating: _stacked(const Color(0xFF000000), .035),
  );

  static final dark = BuzzTokens(
    surfaceApp: const Color(0xFF101010), // neutral-2
    affordanceSubtle: const Color(0xFF101010), // neutral-2
    affordanceSubtleHover: const Color(0xFF2E2E2E), // neutral-quiet-hover
    affordanceSelected: const Color(0xFF1A1A1A), // neutral-3
    affordanceFloatingHover: const Color(0xFF333333), // neutral-5
    affordanceFloatingSelected: const Color(0xFF404040), // neutral-6
    surfaceNavigationSelected: const Color(0xFFBEDA36), // citrus-9
    textNavigationSelected: const Color(0xFF000000), // citrus-contrast
    textNavigation: const Color(0xFFC7C7C7), // neutral-11
    borderStandard: const Color(0xFF333333), // neutral-5 in dark
    surfacePopover: const Color(0xFF282828), // neutral-raised
    statusOffline: const Color(0xFFA4A4A4), // neutral-10
    textSubtle: const Color(0xFFA4A4A4), // neutral-10
    textMetadata: const Color(0xFF808080), // neutral-9
    glassChrome: const Color(0x591C1C1C), // frosted, 35% tint
    glassFloating: const Color(0xC71C1C1C), // glass-4
    rimLit: const Color(0x2EFFFFFF),
    shadowFloating: _stacked(const Color(0xFF000000), .14),
  );

  static BuzzTokens of(BuildContext context) =>
      Theme.of(context).extension<BuzzTokens>() ??
      (Theme.of(context).brightness == Brightness.dark ? dark : light);

  @override
  BuzzTokens copyWith() => this;

  @override
  BuzzTokens lerp(covariant BuzzTokens? other, double t) {
    if (other == null) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    return BuzzTokens(
      surfaceApp: l(surfaceApp, other.surfaceApp),
      affordanceSubtle: l(affordanceSubtle, other.affordanceSubtle),
      affordanceSubtleHover: l(
        affordanceSubtleHover,
        other.affordanceSubtleHover,
      ),
      affordanceSelected: l(affordanceSelected, other.affordanceSelected),
      affordanceFloatingHover: l(
        affordanceFloatingHover,
        other.affordanceFloatingHover,
      ),
      affordanceFloatingSelected: l(
        affordanceFloatingSelected,
        other.affordanceFloatingSelected,
      ),
      surfaceNavigationSelected: l(
        surfaceNavigationSelected,
        other.surfaceNavigationSelected,
      ),
      textNavigationSelected: l(
        textNavigationSelected,
        other.textNavigationSelected,
      ),
      textNavigation: l(textNavigation, other.textNavigation),
      borderStandard: l(borderStandard, other.borderStandard),
      surfacePopover: l(surfacePopover, other.surfacePopover),
      statusOffline: l(statusOffline, other.statusOffline),
      textSubtle: l(textSubtle, other.textSubtle),
      textMetadata: l(textMetadata, other.textMetadata),
      glassChrome: l(glassChrome, other.glassChrome),
      glassFloating: l(glassFloating, other.glassFloating),
      rimLit: l(rimLit, other.rimLit),
      shadowFloating: BoxShadow.lerpList(
        shadowFloating,
        other.shadowFloating,
        t,
      )!,
    );
  }
}

extension BuzzTokensContext on BuildContext {
  BuzzTokens get buzz => BuzzTokens.of(this);
}
