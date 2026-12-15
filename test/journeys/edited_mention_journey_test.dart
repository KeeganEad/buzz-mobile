import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';

void main() {
  testWidgets('a teammate edits a post that mentioned me: Activity shows the '
      'new text, live and after a relaunch', (tester) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    await app.openTab('Activity');

    final avery = nostr.Keys.generate();
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final ping = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'can you take the launch plan?',
      createdAt: ++clock,
      author: avery,
      tags: [
        ['h', _general],
        ['p', app.relay.pubkey],
      ],
    );
    app.relay.deliver(ping);
    await app.settle();
    app.expectSees(['can you take the launch plan?']);

    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.streamMessageEdit,
        content: 'never mind, Blake has the launch plan',
        createdAt: ++clock,
        author: avery,
        tags: [
          ['h', _general],
          ['e', ping.id],
        ],
      ),
    );
    await app.settle();
    app.expectSees(['never mind, Blake has the launch plan']);
    expect(app.sees('can you take the launch plan?'), isFalse);

    await app.quit();
    await app.launch();
    await app.openTab('Activity');
    app.expectSees(['never mind, Blake has the launch plan']);
    expect(app.sees('can you take the launch plan?'), isFalse);
    await app.quit();
  });
}
