import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_journey.dart';

void main() {
  testWidgets('Android gives one click for the chat title and one for Back', (
    tester,
  ) async {
    const general = '11111111-1111-4111-8111-111111111111';
    final app = await AppJourney.start(tester, channels: {general: 'general'});
    app.teammatePosts(general, 'Welcome to the channel');
    await app.openTab('Messages');
    await app.tapText('general');
    app.expectSees(['Welcome to the channel']);

    final haptics = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') haptics.add(call.arguments);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await app.tapText('general');
    app.expectSees(['Mute']);
    const click = 'HapticFeedbackType.selectionClick';
    expect(haptics, [click]);
    await app.back();
    expect(find.byTooltip('Open conversation details'), findsOneWidget);
    expect(haptics, [click]);

    await app.back();
    app.expectSees(['Messages', 'general']);
    expect(find.byTooltip('Open conversation details'), findsNothing);
    expect(haptics, [click, click]);
    await app.quit();
  });
}
