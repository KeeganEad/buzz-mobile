import 'package:flutter_test/flutter_test.dart';

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';

void main() {
  testWidgets('the connection drops in an open channel: its messages stay '
      'readable while it reconnects, then it catches up', (tester) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    app.teammatePosts(_general, 'the launch plan is in the doc');
    app.teammatePosts(_general, 'ship it on Thursday?');
    await app.openTab('Messages');
    await app.tapText('general');
    app.expectSees(['the launch plan is in the doc', 'ship it on Thursday?']);

    // The phone loses the relay and its reconnect stalls past any debounce.
    final auth = app.relay.holdAuth();
    app.relay.drop();
    app.teammatePosts(_general, 'posted while you were away', offline: true);
    await app.settle(const Duration(seconds: 10));
    expect(app.relay.sockets.length, 2, reason: 'one reconnect, still pending');
    app.expectSees(['the launch plan is in the doc', 'ship it on Thursday?']);
    expect(app.sees('Reconnecting'), isFalse);
    expect(app.sees('posted while you were away'), isFalse);

    auth.complete();
    await app.settle();
    app.expectSees([
      'the launch plan is in the doc',
      'ship it on Thursday?',
      'posted while you were away',
    ]);
    await app.quit();
  });
}
