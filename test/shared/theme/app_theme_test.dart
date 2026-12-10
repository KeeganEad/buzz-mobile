import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:buzz/shared/theme/app_colors.dart';
import 'package:buzz/shared/theme/app_theme.dart';
import 'package:buzz/shared/theme/buzz_tokens.dart';

void main() {
  test('disables Material touch ripples in every app theme', () {
    expect(AppTheme.light().splashFactory, NoSplash.splashFactory);
    expect(AppTheme.dark().splashFactory, NoSplash.splashFactory);
  });

  test('uses Inter and the shared elevated popover treatment', () {
    final theme = AppTheme.light();
    final popupTheme = theme.popupMenuTheme;
    final shape = popupTheme.shape! as RoundedRectangleBorder;
    final side = shape.side;
    final tokens = theme.extension<BuzzTokens>()!;

    expect(popupTheme.textStyle?.fontFamily, 'Inter');
    expect(popupTheme.elevation, 8);
    expect(
      popupTheme.shadowColor,
      theme.colorScheme.shadow.withValues(alpha: 0.18),
    );
    expect(shape.borderRadius, BorderRadius.circular(Radii.popover));
    expect(popupTheme.color, tokens.surfacePopover);
    expect(side.color, tokens.borderStandard);
    expect(side.width, 1);
  });

  test('MenuAnchor menus take the popup surface in light and dark', () {
    for (final theme in [AppTheme.light(), AppTheme.dark()]) {
      final style = theme.menuTheme.style!;
      final tokens = theme.extension<BuzzTokens>()!;

      expect(style.backgroundColor?.resolve({}), tokens.surfacePopover);
      expect(style.shadowColor?.resolve({}), theme.popupMenuTheme.shadowColor);
      expect(style.elevation?.resolve({}), theme.popupMenuTheme.elevation);
    }
  });

  test('keeps inactive Huddle controls distinct in dark mode', () {
    final colors = AppTheme.dark().extension<AppColors>()!;

    expect(colors.huddleControlSurface, isNot(colors.huddleDrawerSurface));
    expect(
      (colors.huddleControlSurface.computeLuminance() -
              colors.huddleDrawerSurface.computeLuminance())
          .abs(),
      greaterThan(0.02),
    );
  });
}
