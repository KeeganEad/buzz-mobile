import 'package:buzz/features/agents/agent_card.dart';
import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/features/profile/user_profile_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'agents_harness.dart';

void main() {
  testWidgets('the Agents tab presents an agent profile over the whole app', (
    tester,
  ) async {
    final h = await AgentsHarness.create();
    final existing = existingDesktopKeys.public;
    await h.open(
      tester,
      directory: [existing],
      home: const Scaffold(body: AgentsTab()),
    );
    await tester.tap(find.byType(AgentCard).first);
    await tester.pumpAndSettle();
    final profile = tester.element(find.byType(UserProfileSheet));
    // The tab's own navigator sits under the tab bar and New, and a tab tap
    // would destroy a sheet in it; the root navigator sits above them.
    expect(
      Navigator.of(profile),
      same(Navigator.of(profile, rootNavigator: true)),
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });
}
