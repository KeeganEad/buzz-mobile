import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../widgets/reduce_motion.dart';
import 'app_colors.dart';
import 'buzz_tokens.dart';
import 'color_scheme.dart';
import 'expressive.dart';
import 'grid.dart';
import 'radii.dart';
import 'text_theme.dart';
import 'theme_extensions.dart';

export 'radii.dart';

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
    final menuShape = expressiveAndroid
        ? expressiveMenuShape
        : RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.popover),
            side: BorderSide(color: tokens.borderStandard),
          );
    final menuElevation = expressiveAndroid ? 3.0 : 8.0;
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
          minimumSize: Size(0, expressiveAndroid ? 48 : 44),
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
          minimumSize: Size(0, expressiveAndroid ? 48 : 44),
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
          minimumSize: Size(0, expressiveAndroid ? 48 : 44),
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
          minimumSize: Size(0, expressiveAndroid ? 48 : 44),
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

      // Expressive filled fields keep the label inside the rounded container.
      inputDecorationTheme: expressiveAndroid
          ? InputDecorationTheme(
              filled: true,
              // Buzz swaps surface and highest on sheets. High retains the neutral tone.
              fillColor: WidgetStateColor.resolveWith((states) {
                if (states.contains(WidgetState.disabled)) {
                  return scheme.onSurface.withValues(alpha: .04);
                }
                if (states.contains(WidgetState.error)) {
                  return scheme.errorContainer;
                }
                return scheme.surfaceContainerHigh;
              }),
              border: filledFieldShape,
              enabledBorder: filledFieldShape,
              focusedBorder: filledFieldShape,
              errorBorder: filledFieldShape,
              focusedErrorBorder: filledFieldShape,
              disabledBorder: filledFieldShape,
              floatingLabelStyle: WidgetStateTextStyle.resolveWith(
                (states) => TextStyle(
                  color: states.contains(WidgetState.error)
                      ? scheme.error
                      : scheme.onSurfaceVariant,
                ),
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 10,
              ),
              constraints: const BoxConstraints(minHeight: 56),
            )
          : InputDecorationTheme(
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

      // Android basic dialogs follow Material 3 DialogTokens. Keep the
      // desktop-style outline on the other Flutter surfaces.
      dialogTheme: !kIsWeb && defaultTargetPlatform == TargetPlatform.android
          ? DialogThemeData(
              barrierColor: scheme.scrim.withValues(alpha: .32),
              backgroundColor: scheme.surfaceContainerHigh,
              surfaceTintColor: Colors.transparent,
              elevation: 6,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(Radii.extraLarge),
              ),
              iconColor: scheme.secondary,
              titleTextStyle: textTheme.headlineSmall?.copyWith(
                color: scheme.onSurface,
              ),
              contentTextStyle: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 20 / 14,
              ),
              actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            )
          : DialogThemeData(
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

      // Keep Material's thumb motion and touch target. The off state uses
      // stronger contrast than Buzz's subtle divider color.
      switchTheme: expressiveAndroid
          ? SwitchThemeData(
              thumbIcon: WidgetStateProperty.resolveWith(
                (states) => Icon(
                  states.contains(WidgetState.selected)
                      ? Icons.check_rounded
                      : Icons.close_rounded,
                  size: 16,
                ),
              ),
              thumbColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.disabled)) return null;
                return states.contains(WidgetState.selected)
                    ? scheme.onPrimary
                    : scheme.onSurfaceVariant;
              }),
              trackOutlineColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.disabled) ||
                    states.contains(WidgetState.selected)) {
                  return null;
                }
                return scheme.onSurfaceVariant;
              }),
            )
          : null,
      listTileTheme: ListTileThemeData(
        titleTextStyle:
            (expressiveAndroid ? textTheme.bodyLarge : textTheme.titleSmall)
                ?.copyWith(color: scheme.onSurface),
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
        elevation: menuElevation,
        shadowColor: scheme.shadow.withValues(alpha: 0.18),
        surfaceTintColor: Colors.transparent,
        textStyle: textTheme.labelLarge?.copyWith(color: scheme.onSurface),
        labelTextStyle: WidgetStatePropertyAll(
          textTheme.labelLarge?.copyWith(color: scheme.onSurface),
        ),
        shape: menuShape,
        menuPadding: expressiveAndroid
            ? const EdgeInsets.symmetric(vertical: 8)
            : null,
      ),

      // MenuAnchor menus share the popup menu's desktop Menu look.
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(tokens.surfacePopover),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: WidgetStatePropertyAll(menuElevation),
          shadowColor: WidgetStatePropertyAll(
            scheme.shadow.withValues(alpha: 0.18),
          ),
          padding: const WidgetStatePropertyAll(EdgeInsets.all(Grid.half)),
          shape: WidgetStatePropertyAll(menuShape),
        ),
      ),
      menuButtonTheme: MenuButtonThemeData(
        style: MenuItemButton.styleFrom(
          minimumSize: Size(0, expressiveAndroid ? 48 : 44),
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

      // Clip full-bleed Android artwork to the Material sheet shape.
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surface,
        elevation: 0,
        clipBehavior: expressiveAndroid ? Clip.antiAlias : null,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(
              expressiveAndroid ? Radii.extraLarge : Radii.dialog,
            ),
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
    // Removing the Android Back detector mid-swipe leaves the navigator
    // ignoring taps because it never receives the cancel or commit.
    final android = Theme.of(context).platform == TargetPlatform.android;
    if (!reduceMotionOf(context) || (android && route.popGestureInProgress)) {
      return super.buildTransitions(
        route,
        context,
        animation,
        secondaryAnimation,
        child,
      );
    }
    if (android) return child;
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
