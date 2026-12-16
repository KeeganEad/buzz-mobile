import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/remote_agents_fixture.dart';
import '../../helpers/top_level_header_expectations.dart';
import 'agents_harness.dart';

void main() {
  testWidgets('Android Agents tab is one compact toolbar row', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final h = await AgentsHarness.create();
    await h.open(
      tester,
      directory: [fakeAgent],
      home: AgentsPage(
        controller: h.controller,
        onClose: null,
        onSelect: (_) {},
        leading: const SizedBox.square(
          key: ValueKey('tab-leading'),
          dimension: 44,
        ),
        headerActions: const [
          SizedBox.square(key: ValueKey('tab-action'), dimension: 44),
        ],
      ),
    );
    expectOneToolbarRow(
      tester,
      title: find.text('Agents'),
      leading: find.byKey(const ValueKey('tab-leading')),
      action: find.byKey(const ValueKey('tab-action')),
    );
  });

  testWidgets('iOS Agents tab requests the native soft edge', (tester) async {
    final h = await AgentsHarness.create();
    await h.open(
      tester,
      directory: [fakeAgent],
      home: AgentsPage(
        controller: h.controller,
        onClose: null,
        onSelect: (_) {},
        leading: const SizedBox.square(dimension: 44),
      ),
    );
    final bar = tester.widget<IosNavigationBar>(find.byType(IosNavigationBar));
    expect(bar.prefersSoftTopEdge, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
