import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_journey.dart';

const _secret = '33333333-3333-4333-8333-333333333333';

void main() {
  testWidgets('removed from an open private channel and added back: the '
      'channel loads again with nothing to tap', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_secret: 'secret'},
      private: {_secret},
    );
    final relay = app.relay;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var version = 0;
    // An admin changes the member list; the relay re-signs the roster and
    // sends the reader a notice naming the channel.
    void membership({required bool withMe}) {
      relay.seed([
        relay.sign(
          kind: 39002,
          createdAt: now + 60 * ++version,
          tags: [
            ['d', _secret],
            if (withMe) ['p', relay.pubkey],
          ],
        ),
      ]);
      relay.deliver(
        relay.sign(
          kind: withMe
              ? EventKind.memberAddedNotification
              : EventKind.memberRemovedNotification,
          tags: [
            ['p', relay.pubkey],
            ['h', _secret],
          ],
        ),
      );
    }

    bool channelRead(Map<String, dynamic> filter) =>
        (filter['kinds'] as List?)?.contains(EventKind.streamMessage) == true &&
        ((filter['#h'] as List?)?.contains(_secret) ?? false);

    app.teammatePosts(_secret, 'plans for the offsite');
    await app.openTab('Messages');
    await app.tapText('secret');
    expect(app.sees('plans for the offsite'), isTrue);

    // Removed while the chat is open: the relay ends live delivery and
    // refuses the fresh read.
    relay.refuseReq(channelRead, 'restricted: not a channel member');
    relay.closeLive(channelRead, 'restricted: channel access revoked');
    membership(withMe: false);
    await app.settle();
    app.expectSees(['Failed to load messages']);
    expect(app.sees('plans for the offsite'), isFalse);

    // Added back while still looking at the chat. The relay admits reads
    // again, and the history includes what was said meanwhile.
    app.teammatePosts(_secret, 'posted while you were out', offline: true);
    membership(withMe: true);
    await app.settle();
    expect(
      app.sees('Failed to load messages'),
      isFalse,
      reason: 'still refused after being added back: ${app.screen}',
    );
    app.expectSees(['plans for the offsite', 'posted while you were out']);

    // Live delivery resumed too.
    app.teammatePosts(_secret, 'welcome back');
    await app.settle();
    app.expectSees(['welcome back']);
    await app.quit();
  });
}
