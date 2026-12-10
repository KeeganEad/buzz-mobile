import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/shared/widgets/duo_toolbar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'agents_harness.dart';

void main() {
  testWidgets('a hidden Agents tab leaves Back to the tab showing', (
    tester,
  ) async {
    final h = await AgentsHarness.create();
    final shown = ValueNotifier(true);
    addTearDown(shown.dispose);
    await h.open(
      tester,
      directory: const [],
      home: Scaffold(
        body: ValueListenableBuilder(
          valueListenable: shown,
          // Home hides a visited tab this way, keeping it open.
          builder: (_, visible, _) => DuoToolbarScope(
            strip: null,
            active: visible,
            child: TickerMode(enabled: visible, child: const AgentsTab()),
          ),
        ),
      ),
    );
    // A page opened in the tab, such as an agent's profile, sits on its own
    // navigator.
    Future<void> openMenu() async {
      Navigator.of(tester.element(find.byType(AgentsPage))).push(
        MaterialPageRoute<void>(builder: (_) => const Text('Agents menu')),
      );
      await tester.pumpAndSettle();
    }

    final menu = find.text('Agents menu', skipOffstage: false);
    await openMenu();
    shown.value = false;
    await tester.pumpAndSettle();
    // The screen showing keeps Back, predictive Back included.
    expect(
      ModalRoute.of(
        tester.element(find.byType(Scaffold).first),
      )!.popDisposition,
      RoutePopDisposition.bubble,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    // Shown again, the menu is still open, and the tab's Back closes it.
    shown.value = true;
    await tester.pumpAndSettle();
    expect(menu, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(menu, findsNothing);
  });
}
