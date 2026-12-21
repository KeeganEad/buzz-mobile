import 'package:buzz/shared/theme/expressive.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'Android workspace fields use rounded fills without indicators in both themes',
    (tester) async {
      for (final theme in [AppTheme.light(), AppTheme.dark()]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: const Scaffold(
              body: TextField(
                decoration: InputDecoration(labelText: 'Workspace name'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final field = find.byType(InputDecorator);
        final decoration = tester.widget<InputDecorator>(field).decoration;
        expect(decoration.filled, isTrue);
        for (final border in [
          decoration.enabledBorder,
          decoration.focusedBorder,
          decoration.disabledBorder,
          decoration.errorBorder,
          decoration.focusedErrorBorder,
        ]) {
          expect(border, filledFieldShape);
          expect(border!.borderSide, BorderSide.none);
        }
        double paintedHeight() => InputDecorator.containerOf(
          tester.element(find.byType(EditableText)),
        )!.size.height;
        expect(paintedHeight(), 56);
        await tester.tap(find.byType(TextField));
        await tester.pumpAndSettle();
        expect(tester.widget<InputDecorator>(field).isFocused, isTrue);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(body: TextField(decoration: editorField('Name'))),
          ),
        );
        await tester.pumpAndSettle();
        expect(paintedHeight(), 56);
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  test('utility containers use the stronger grouped-surface radius', () {
    expect(Radii.container, 22);
    expect(Radii.card, Radii.container);
  });

  test('dark utility pages and nested groups use the active surface scale', () {
    for (final scheme in [
      darkColorScheme,
      darkColorScheme.copyWith(
        surfaceContainer: const Color(0xFF152031),
        surfaceContainerHigh: const Color(0xFF263348),
      ),
    ]) {
      final base = AppTheme.dark(colorScheme: scheme);
      final page = utilitySurfaceThemeData(base);
      expect(page.scaffoldBackgroundColor, scheme.surfaceContainer);
      expect(page.colorScheme.surface, scheme.surfaceContainer);
      expect(
        page.colorScheme.surfaceContainerHighest,
        scheme.surfaceContainerHigh,
      );
      expect(page.cardTheme.color, scheme.surfaceContainerHigh);
      expect(page.colorScheme.outlineVariant, isNot(page.colorScheme.surface));
      if (scheme.outlineVariant != scheme.surfaceContainer) {
        expect(page.colorScheme.outlineVariant, scheme.outlineVariant);
      }
      expect(utilitySurfaceThemeData(page), same(page));
      final sheet = utilitySheetThemeData(page);
      expect(sheet.colorScheme, page.colorScheme);
      expect(utilitySurfaceThemeData(sheet), same(sheet));
    }
  });

  test(
    'dark sheets use raised groups even when opened from a utility page',
    () {
      final base = AppTheme.dark();
      for (final parent in [
        base,
        utilitySurfaceThemeData(base),
        utilitySheetThemeData(base),
      ]) {
        final sheet = utilitySheetThemeData(parent);
        expect(
          sheet.bottomSheetTheme.modalBackgroundColor,
          base.colorScheme.surfaceContainer,
        );
        expect(
          sheet.colorScheme.surfaceContainerHighest,
          base.colorScheme.surfaceContainerHigh,
        );
        expect(sheet.cardTheme.color, base.colorScheme.surfaceContainerHigh);
      }
    },
  );

  test('exchanges utility canvas and container surface roles once', () {
    const pageSurface = Color(0xFFEEEEEE);
    const containerSurface = Color(0xFFFFFFFF);
    final base = AppTheme.light(
      colorScheme: lightColorScheme.copyWith(
        surface: containerSurface,
        surfaceContainerHighest: pageSurface,
      ),
    );

    final utility = utilitySurfaceThemeData(base);

    expect(utility.scaffoldBackgroundColor, pageSurface);
    expect(utility.colorScheme.surface, pageSurface);
    expect(utility.colorScheme.surfaceContainerHighest, containerSurface);
    expect(utility.cardTheme.color, containerSurface);
    expect(
      (utility.cardTheme.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(Radii.container),
    );
    for (final border in [
      utility.inputDecorationTheme.border,
      utility.inputDecorationTheme.enabledBorder,
      utility.inputDecorationTheme.focusedBorder,
      utility.inputDecorationTheme.errorBorder,
      utility.inputDecorationTheme.focusedErrorBorder,
    ]) {
      if (expressiveAndroid) {
        expect(utility.inputDecorationTheme.filled, isTrue);
        expect(border, isA<UnderlineInputBorder>());
        continue;
      }
      expect(
        (border! as OutlineInputBorder).borderRadius,
        BorderRadius.circular(Radii.container),
      );
    }
    expect(utility.bottomSheetTheme.backgroundColor, pageSurface);
    expect(utilitySurfaceThemeData(utility), same(utility));
  });
}
