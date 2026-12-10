import 'package:buzz/shared/theme/app_theme.dart';
import 'package:buzz/shared/theme/buzz_tokens.dart';
import 'package:buzz/shared/theme/grid.dart';
import 'package:buzz/shared/widgets/anchored_popover_menu.dart';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget menu({double scale = 1, bool selected = false}) => MaterialApp(
    theme: AppTheme.light(),
    home: MediaQuery(
      data: MediaQueryData(textScaler: TextScaler.linear(scale)),
      child: Scaffold(
        body: Center(
          child: SizedBox(
            width: 320,
            // Rows sit in a menu, as in an anchored popover.
            child: Material(
              child: Semantics(
                role: ui.SemanticsRole.menu,
                explicitChildNodes: true,
                child: AppMenuRow(
                  key: const ValueKey('row'),
                  label: 'Set yourself as away',
                  leading: const Icon(Icons.circle),
                  selected: selected,
                  onTap: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  final row = find.byKey(const ValueKey('row'));

  testWidgets('a menu row is a touch target tall at normal text', (
    tester,
  ) async {
    await tester.pumpWidget(menu());
    expect(tester.getSize(row).height, Grid.xl);
  });

  testWidgets('a menu row grows to show its whole label at large text', (
    tester,
  ) async {
    await tester.pumpWidget(menu(scale: 3));
    expect(tester.takeException(), isNull);
    final label = find.text('Set yourself as away');
    expect(tester.getSize(row).height, greaterThan(Grid.xl));
    expect(
      tester.getTopLeft(label).dy,
      greaterThanOrEqualTo(tester.getTopLeft(row).dy),
    );
    expect(
      tester.getBottomLeft(label).dy,
      lessThanOrEqualTo(tester.getBottomLeft(row).dy),
    );
  });

  testWidgets('a selected row shows its press highlight over the fill', (
    tester,
  ) async {
    await tester.pumpWidget(menu(selected: true));
    final tokens = AppTheme.light().extension<BuzzTokens>()!;
    final press = await tester.startGesture(tester.getCenter(row));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 300));
    final inkFeatures = Material.of(tester.element(row)) as RenderObject;
    expect(
      inkFeatures,
      paints
        ..rrect(color: tokens.affordanceFloatingSelected)
        ..rrect(color: tokens.affordanceFloatingHover),
    );
    await press.up();
  });

  for (final selected in [true, false]) {
    testWidgets(
      'a ${selected ? 'selected' : 'plain'} row reads as a menu item',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(menu(selected: selected));
        final data = tester.getSemantics(row).getSemanticsData();
        expect(data.label, 'Set yourself as away');
        expect(data.role, ui.SemanticsRole.menuItem);
        expect(data.flagsCollection.isButton, isTrue);
        expect(data.flagsCollection.isEnabled, ui.Tristate.isTrue);
        expect(
          data.flagsCollection.isSelected,
          selected ? ui.Tristate.isTrue : ui.Tristate.isFalse,
        );
        expect(data.hasAction(ui.SemanticsAction.tap), isTrue);
        semantics.dispose();
      },
    );
  }
}
