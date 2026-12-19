import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../widgets/reduce_motion.dart';
import 'app_colors.dart';
import 'buzz_tokens.dart';
import 'color_scheme.dart';
import 'grid.dart';
import 'text_theme.dart';
import 'theme_extensions.dart';

/// Border radius constants matching desktop shadcn "New York" style.
/// Desktop uses --radius: 0.625rem (10px) as base:
///   lg = 10px, md = 8px, sm = 6px
class Radii {
  /// Current desktop --corner-control (1.25rem at the default scale).
  static const double control = 20.0;

  /// Capsule radius for 56-point navigation controls.
  static const double navigationCapsule = 28.0;

  /// Desktop --radius-chip: filter and quick-choice chips.
  static const double chip = 12.0;

  /// Desktop --corner-row: navigation and list rows.
  static const double row = 16.0;

  /// Small radius for compact UI elements.
  static const double xs = 4.0;
  static const double lg = 10.0;
  static const double md = 8.0;
  static const double sm = 6.0;

  /// Shared strong radius for grouped rows, fields, and utility containers.
  static const double container = 22.0;
  static const double card = container; // Backwards-compatible card alias.
  static const double popover = container;
  static const double dialog = 24.0; // desktop uses rounded-3xl for dialogs

  /// Fully rounds pills, circles, and other capsule shapes.
  static const double full = 999.0;
}

class AppTheme {
  static ThemeData light({
    ColorScheme? colorScheme,
    Gradient? topSectionGradient,
  }) {
    final scheme = colorScheme ?? lightColorScheme;
    final appColors = AppColors(
      success: const Color(0xFF218358), // Desktop green-11
      warning: const Color(0xFFAB6400), // Desktop amber-11
      accent: scheme.tertiary,
      huddleDrawerSurface: const Color(0xFF000000),
      huddleControlSurface: const Color(0xFF333333),
      onHuddleDrawer: const Color(0xFFFAFAFA),
      topSectionGradient: topSectionGradient,
    );

    return _buildTheme(
      scheme: scheme,
      appColors: appColors,
      brightness: Brightness.light,
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
    );
  }

  static ThemeData dark({
    ColorScheme? colorScheme,
    Gradient? topSectionGradient,
  }) {
    final scheme = colorScheme ?? darkColorScheme;
    final appColors = AppColors(
      success: const Color(0xFF3DD68C), // Desktop green-11
      warning: const Color(0xFFFFCA16), // Desktop amber-11
      accent: scheme.tertiary,
      huddleDrawerSurface: scheme.primaryContainer,
      huddleControlSurface: Color.alphaBlend(
        scheme.onPrimaryContainer.withValues(alpha: 0.18),
        scheme.primaryContainer,
      ),
      onHuddleDrawer: scheme.onPrimaryContainer,
      topSectionGradient: topSectionGradient,
    );

    return _buildTheme(
      scheme: scheme,
      appColors: appColors,
      brightness: Brightness.dark,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
    );
  }

  static ThemeData _buildTheme({
    required ColorScheme scheme,
    required AppColors appColors,
    required Brightness brightness,
    required Brightness statusBarIconBrightness,
    required Brightness statusBarBrightness,
  }) {
    final tokens = brightness == Brightness.dark
        ? BuzzTokens.dark
        : BuzzTokens.light;
    return ThemeData(
      useMaterial3: true,
      pageTransitionsTheme: const _PageTransitions(),
      colorScheme: scheme,
      splashFactory: NoSplash.splashFactory,
      scaffoldBackgroundColor: scheme.surface,
      extensions: [appColors, tokens],
      fontFamily: 'Inter',
      textTheme: textTheme,
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        foregroundColor: scheme.onSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleTextStyle: textTheme.titleMedium?.copyWith(
          color: scheme.onSurface,
        ),
        systemOverlayStyle: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: statusBarIconBrightness,
          statusBarBrightness: statusBarBrightness,
        ),
      ),

      // Bottom navigation: clean style, no indicator pill
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surface,
        elevation: 0,
        indicatorColor: Colors.transparent,
        iconTheme: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return IconThemeData(color: scheme.primary, size: 24);
          }
          return IconThemeData(color: scheme.onSurfaceVariant, size: 24);
        }),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return textTheme.labelSmall?.copyWith(
              color: scheme.primary,
              fontWeight: FontWeight.w600,
            );
          }
          return textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant);
        }),
      ),

      // Buttons: desktop uses rounded-md (8px), h-9 (36px), px-4 (16px)
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: neutralControlSurface(brightness),
          foregroundColor: scheme.onSurface,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          minimumSize: const Size(0, 44),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.control),
          ),
          textStyle: textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: neutralControlSurface(brightness),
          foregroundColor: scheme.onSurface,
          elevation: 0,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          minimumSize: const Size(0, 44),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.control),
          ),
          textStyle: textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          backgroundColor: neutralControlSurface(brightness),
          foregroundColor: scheme.onSurface,
          side: BorderSide(color: scheme.outline, width: 1),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          minimumSize: const Size(0, 44),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.control),
          ),
          textStyle: textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: scheme.onSurface,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          minimumSize: const Size(0, 44),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.control),
          ),
          textStyle: textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w500,
          ),
        ),
      ),

      // Cards: desktop uses rounded-lg (10px), flat, no elevation
      cardTheme: CardThemeData(
        color: scheme.surfaceContainerHighest,
        margin: EdgeInsets.zero,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.lg),
        ),
      ),

      // Inputs: desktop uses outlined style, rounded-md (8px), h-9 (36px)
      inputDecorationTheme: InputDecorationTheme(
        filled: false,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.control),
          borderSide: BorderSide(color: scheme.outline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.control),
          borderSide: BorderSide(color: scheme.outline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.control),
          borderSide: BorderSide(color: scheme.primary),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.control),
          borderSide: BorderSide(color: scheme.error),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.control),
          borderSide: BorderSide(color: scheme.error),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        isDense: true,
      ),

      // Dialogs: desktop uses rounded-3xl (24px), custom overlay
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.dialog),
          side: BorderSide(color: scheme.outline),
        ),
        titleTextStyle: textTheme.titleLarge?.copyWith(
          color: scheme.onSurface,
          fontSize: 20,
          fontWeight: FontWeight.w500,
          letterSpacing: -0.15,
        ),
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
      ),

      progressIndicatorTheme: ProgressIndicatorThemeData(
        strokeWidth: 2,
        color: scheme.primary,
        circularTrackColor: scheme.onSurfaceVariant.withValues(alpha: 0.2),
      ),

      listTileTheme: ListTileThemeData(
        titleTextStyle: textTheme.titleSmall?.copyWith(color: scheme.onSurface),
        subtitleTextStyle: textTheme.bodyMedium?.copyWith(
          color: scheme.secondary,
        ),
        iconColor: scheme.secondary,
        contentPadding: const EdgeInsets.symmetric(horizontal: Grid.twelve),
        minVerticalPadding: Grid.twelve,
        horizontalTitleGap: Grid.twelve,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.row),
        ),
      ),

      // Chips: desktop uses rounded-sm (6px)
      chipTheme: ChipThemeData(
        labelStyle: textTheme.bodySmall?.copyWith(color: scheme.secondary),
        // M3 resolves the chip container via `color` (WidgetStateProperty);
        // `selectedColor` is the legacy M2 path and is ignored here. Selected
        // filter chips (Search/Activity tabs) use the accent.
        // Desktop chips: the quiet subtle fill at rest, prominent when on.
        color: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return scheme.primary;
          if (states.contains(WidgetState.pressed)) {
            return tokens.affordanceSubtleHover;
          }
          return tokens.affordanceSubtle;
        }),
        checkmarkColor: scheme.onPrimary,
        shape: RoundedRectangleBorder(
          side: BorderSide.none,
          borderRadius: BorderRadius.circular(Radii.chip),
        ),
        side: BorderSide.none,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        labelPadding: EdgeInsets.zero,
      ),

      // Popup menus use the same corner radius as grouped utility rows.
      popupMenuTheme: PopupMenuThemeData(
        color: tokens.surfacePopover,
        elevation: 8,
        shadowColor: scheme.shadow.withValues(alpha: 0.18),
        surfaceTintColor: Colors.transparent,
        textStyle: textTheme.labelLarge?.copyWith(color: scheme.onSurface),
        labelTextStyle: WidgetStatePropertyAll(
          textTheme.labelLarge?.copyWith(color: scheme.onSurface),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.popover),
          side: BorderSide(color: tokens.borderStandard),
        ),
      ),

      // MenuAnchor menus share the popup menu's desktop Menu look.
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(tokens.surfacePopover),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: const WidgetStatePropertyAll(8),
          shadowColor: WidgetStatePropertyAll(
            scheme.shadow.withValues(alpha: 0.18),
          ),
          padding: const WidgetStatePropertyAll(EdgeInsets.all(Grid.half)),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(Radii.popover),
              side: BorderSide(color: tokens.borderStandard),
            ),
          ),
        ),
      ),
      menuButtonTheme: MenuButtonThemeData(
        style: MenuItemButton.styleFrom(
          minimumSize: const Size(0, 44),
          padding: const EdgeInsets.symmetric(horizontal: Grid.twelve),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.row),
          ),
          textStyle: textTheme.bodyLarge,
        ),
      ),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
        elevation: 3,
        shape: const CircleBorder(),
      ),

      // Bottom sheet: match dialog radius
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surface,
        elevation: 0,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(Radii.dialog),
          ),
        ),
      ),

      // Tooltips: desktop uses rounded-md, primary bg
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: scheme.primary,
          borderRadius: BorderRadius.circular(Radii.md),
        ),
        textStyle: textTheme.bodySmall?.copyWith(
          color: scheme.onPrimary,
          fontSize: 12,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      ),

      dividerTheme: DividerThemeData(
        color: scheme.outline,
        thickness: 1,
        space: 1,
      ),

      // Shared feedback surface for success, errors, and clipboard notices.
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: scheme.onInverseSurface,
        ),
        actionTextColor: scheme.inversePrimary,
        closeIconColor: scheme.onInverseSurface,
        elevation: 6,
        insetPadding: const EdgeInsets.fromLTRB(
          Grid.gutter,
          Grid.xxs,
          Grid.gutter,
          Grid.xs,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.lg),
        ),
      ),
    );
  }
}

class _PageTransitions extends PageTransitionsTheme {
  const _PageTransitions();

  // Flutter also lets the incoming route animate the page underneath it.
  @override
  DelegatedTransitionBuilder? delegatedTransition(TargetPlatform platform) {
    final delegate = super.delegatedTransition(platform);
    if (delegate == null) return null;
    return (context, animation, secondaryAnimation, allowSnapshotting, child) =>
        reduceMotionOf(context)
        ? null
        : delegate(
            context,
            animation,
            secondaryAnimation,
            allowSnapshotting,
            child,
          );
  }

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final reduced = reduceMotionOf(context);
    if (Theme.of(context).platform == TargetPlatform.android) {
      // Keep the detector mounted until it receives cancel or commit. At
      // zero progress, cancellation ends the gesture without another tick.
      return ValueListenableBuilder<bool>(
        valueListenable: route.navigator!.userGestureInProgressNotifier,
        builder: (context, active, page) => reduced && !active
            ? page!
            : super.buildTransitions(
                route,
                context,
                animation,
                secondaryAnimation,
                page!,
              ),
        child: child,
      );
    }
    if (!reduced) {
      return super.buildTransitions(
        route,
        context,
        animation,
        secondaryAnimation,
        child,
      );
    }
    // Keep the iOS back gesture detector, but hold both pages in
    // place. Only the top page fades, including during an interactive pop.
    return super.buildTransitions(
      route,
      context,
      kAlwaysCompleteAnimation,
      kAlwaysDismissedAnimation,
      FadeTransition(opacity: animation, child: child),
    );
  }
}
