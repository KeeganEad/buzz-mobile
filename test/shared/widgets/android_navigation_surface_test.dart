import 'package:buzz/shared/widgets/mobile_tab_footer_backdrop.dart';
import 'package:buzz/shared/widgets/navigation_button_surface.dart';
import 'package:buzz/shared/widgets/outer_shadow.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets(
      'Android floating controls use opaque surfaces in $brightness',
      (tester) async {
        final theme = ThemeData(brightness: brightness);
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: const NavigationButtonSurface(
              floating: true,
              child: SizedBox.square(dimension: 56),
            ),
          ),
        );
        final surface = find.byType(NavigationButtonSurface);
        Finder inside(Type type) =>
            find.descendant(of: surface, matching: find.byType(type));
        final material = tester.widget<Material>(inside(Material));
        if (expressiveToolbar) {
          expect(material.shape, isA<CircleBorder>());
          expect(material.color, toolbarSurface(tester.element(surface)));
          expect(material.color!.a, 1);
          expect(inside(BackdropFilter), findsNothing);
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              home: const NavigationButtonSurface(
                floating: true,
                capsule: true,
                child: SizedBox(width: 260, height: 64),
              ),
            ),
          );
          final capsule = tester.widget<Material>(inside(Material));
          expect(capsule.shape, isA<StadiumBorder>());
          expect(capsule.color, material.color);
          expect(capsule.elevation, material.elevation);
          expect(
            toolbarSelection(tester.element(surface)),
            isNot(capsule.color),
          );
          return;
        }
        expect(material.color, theme.colorScheme.surface);
        expect(material.color!.a, 1);
        final stroke = (material.shape! as StadiumBorder).side;
        expect(stroke.width, 1);
        expect(
          stroke.color,
          theme.colorScheme.outlineVariant.withValues(
            alpha: brightness == Brightness.dark ? .20 : .38,
          ),
        );
        expect(inside(BackdropFilter), findsNothing);
        expect(tester.widget<OuterShadow>(inside(OuterShadow)).shadows, [
          BoxShadow(
            color: theme.colorScheme.shadow.withValues(alpha: .10),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ]);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}
