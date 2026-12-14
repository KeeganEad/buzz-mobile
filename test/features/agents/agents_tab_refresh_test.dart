import 'dart:async';

import 'package:buzz/features/agents/agents_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'agents_harness.dart';

void main() {
  testWidgets('the Agents tab refreshes each time it shows again', (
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
          builder: (_, visible, _) => TickerMode(
            enabled: visible,
            child: AgentsTab(shown: visible),
          ),
        ),
      ),
    );
    expect(h.controller.refreshes, 1);
    shown.value = false;
    await tester.pumpAndSettle();
    expect(h.controller.refreshes, 1);
    shown.value = true;
    await tester.pumpAndSettle();
    expect(h.controller.refreshes, 2);
  });

  testWidgets('a page opened over the Agents tab and closed does not refresh '
      'it', (tester) async {
    final h = await AgentsHarness.create();
    await h.open(tester, directory: const [], home: const AgentsTab());
    expect(h.controller.refreshes, 1);
    // A page over it turns its tickers off, then on again as it closes.
    final navigator = tester.state<NavigatorState>(
      find.byType(Navigator).first,
    );
    unawaited(
      navigator.push(MaterialPageRoute<void>(builder: (_) => const SizedBox())),
    );
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    expect(h.controller.refreshes, 1);
  });
}
