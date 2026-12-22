import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'app_journey.dart';

void main() {
  testWidgets('dragging Search leaves the Messages conversation idle', (
    tester,
  ) async {
    const channel = '11111111-1111-4111-8111-111111111111';
    final app = await AppJourney.start(tester, channels: {channel: 'general'});
    tester.view.physicalSize = const Size(1024, 768);
    await app.settle();
    await app.openTab('Messages');
    app.teammatePosts(channel, 'Ready for launch');
    await app.settle();
    await app.tapText('general');
    app.expectSees(['Ready for launch']);
    final detail = find.byType(ChannelDetailPage, skipOffstage: false);
    final chat = tester.element(detail);
    final width = tester.getSize(detail).width;
    await app.openTab('Search');
    final previous = debugOnRebuildDirtyWidget;
    addTearDown(() => debugOnRebuildDirtyWidget = previous);
    final builds = <String>{};
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.findAncestorWidgetOfExactType<ChannelDetailPage>() != null) {
        builds.add(element.widget.runtimeType.toString());
      }
    };
    final divider = find.byKey(const ValueKey('duo-divider'));
    final drag = await tester.startGesture(tester.getCenter(divider));
    for (var i = 0; i < 5; i++) {
      await drag.moveBy(const Offset(22, 0));
      await tester.pump();
    }
    await drag.up();
    await tester.pump();
    debugOnRebuildDirtyWidget = previous;
    expect(builds, isEmpty);
    expect(tester.getSize(detail).width, width);
    await app.openTab('Messages');
    expect(tester.element(detail), same(chat));
    expect(tester.getSize(detail).width, lessThan(width));
    app.expectSees(['Ready for launch']);
    await app.quit();
  });
}
