import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:buzz/shared/widgets/anchored_popover_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:buzz/shared/theme/app_colors.dart';
import 'package:buzz/shared/theme/app_theme.dart';
import 'package:buzz/shared/theme/buzz_tokens.dart';

void main() {
  testWidgets('Android basic dialogs use the Material scrim and surface', (
    tester,
  ) async {
    for (final theme in [AppTheme.light(), AppTheme.dark()]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (context) => AlertDialog(
                  title: const Text('Title'),
                  content: const Text('Body'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Cancel'),
                    ),
                  ],
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final material = tester.widget<Material>(
        find
            .descendant(
              of: find.byType(Dialog),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(material.color, theme.colorScheme.surfaceContainerHigh);
      expect(
        (material.shape! as RoundedRectangleBorder).borderRadius,
        BorderRadius.circular(28),
      );
      expect(
        ModalRoute.of(tester.element(find.text('Title')))!.barrierColor,
        theme.colorScheme.scrim.withValues(alpha: .32),
      );
      expect(
        DefaultTextStyle.of(tester.element(find.text('Title'))).style.fontSize,
        24,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  test('disables Material touch ripples in every app theme', () {
    expect(AppTheme.light().splashFactory, NoSplash.splashFactory);
    expect(AppTheme.dark().splashFactory, NoSplash.splashFactory);
  });

  testWidgets('menus and form controls follow the platform in light and dark', (
    tester,
  ) async {
    final android = defaultTargetPlatform == TargetPlatform.android;
    for (final theme in [AppTheme.light(), AppTheme.dark()]) {
      await tester.pumpWidget(
        MaterialApp(theme: theme, home: const Scaffold()),
      );
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(Scaffold));
      final popup = theme.popupMenuTheme;
      final shape = popup.shape! as RoundedRectangleBorder;
      final tokens = theme.extension<BuzzTokens>()!;
      final style = theme.menuTheme.style!;
      expect(popup.textStyle?.fontFamily, 'Inter');
      expect(popup.elevation, android ? 3 : 8);
      expect(
        popup.shadowColor,
        theme.colorScheme.shadow.withValues(alpha: 0.18),
      );
      expect(popup.color, tokens.surfacePopover);
      expect(
        shape.borderRadius,
        BorderRadius.circular(android ? 24 : Radii.popover),
      );
      expect(
        shape.side,
        android ? BorderSide.none : BorderSide(color: tokens.borderStandard),
      );
      expect(appPopoverShape(context), shape);
      expect(style.shape?.resolve({}), shape);
      expect(style.backgroundColor?.resolve({}), tokens.surfacePopover);
      expect(style.shadowColor?.resolve({}), popup.shadowColor);
      expect(style.elevation?.resolve({}), popup.elevation);
      final input = theme.inputDecorationTheme;
      expect(input.filled, android);
      expect(
        input.border,
        android ? isA<UnderlineInputBorder>() : isA<OutlineInputBorder>(),
      );
      expect(input.constraints?.minHeight, android ? 56 : null);
      expect(
        theme.textButtonTheme.style?.minimumSize?.resolve({})?.height,
        android ? 48 : 44,
      );
      expect(theme.switchTheme.thumbIcon, android ? isNotNull : isNull);
    }
  }, variant: TargetPlatformVariant.mobile());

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
