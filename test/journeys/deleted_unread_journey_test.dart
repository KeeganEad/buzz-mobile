import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';

void main() {
  testWidgets('a teammate deletes the post that made a channel unread: the '
      'badge goes, live and when the deletion was missed offline', (
    tester,
  ) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    await app.openTab('Messages');
    expect(app.badges, isEmpty);

    final avery = nostr.Keys.generate();
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    NostrEvent post(String text, {bool mentionsMe = false}) => app.relay.sign(
      kind: EventKind.streamMessage,
      content: text,
      createdAt: ++clock,
      author: avery,
      tags: [
        ['h', _general],
        if (mentionsMe) ['p', app.relay.pubkey],
      ],
    );
    NostrEvent deletionOf(NostrEvent target) => app.relay.sign(
      kind: EventKind.deletion,
      createdAt: ++clock,
      author: avery,
      tags: [
        ['h', _general],
        ['e', target.id],
      ],
    );

    // Posted by mistake and deleted while the list is on screen.
    final mistake = post('wrong channel, ignore');
    app.relay.deliver(mistake);
    await app.settle();
    expect(app.badges, {'general': 'Unread'});

    app.relay.deliver(deletionOf(mistake));
    await app.settle();
    expect(app.badges, isEmpty, reason: 'its only unread post was deleted');

    // A mention deleted while the phone was out of signal.
    final ping = post('can you check the launch plan?', mentionsMe: true);
    app.relay.deliver(ping);
    await app.settle();
    expect(app.badges, {'general': 'Needs your attention'});

    app.relay.drop();
    app.relay.seed([deletionOf(ping)]);
    await app.settle(const Duration(seconds: 10));
    expect(app.relay.sockets.length, greaterThan(1), reason: 'reconnected');
    expect(app.badges, isEmpty, reason: 'the mention was deleted offline');

    // Read the channel window before a live subscription can replay deletions.
    app.relay.seed([post('the launch is confirmed')]);
    final replay = app.relay.holdReq();
    await app.tapText('general');
    app.expectSees(['the launch is confirmed']);
    expect(app.sees('can you check the launch plan?'), isFalse);
    expect(app.sees('wrong channel, ignore'), isFalse);
    replay.complete();
    await app.settle();
    await app.back();
    expect(app.badges, isEmpty);
    await app.quit();
  });
}
