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
    // An admin changes the member list; the relay replaces the roster and
    // sends the reader a notice naming the channel, unless [notify] is false.
    void membership({required bool withMe, bool notify = true}) {
      relay.stored.removeWhere(
        (e) => e.kind == 39002 && e.getTagValue('d') == _secret,
      );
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
      if (!notify) return;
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

    bool inSecret(Map<String, dynamic> filter) =>
        (filter['#h'] as List?)?.contains(_secret) ?? false;
    bool hasKind(Map<String, dynamic> filter, int kind) =>
        inSecret(filter) && (filter['kinds'] as List).contains(kind);
    // Typing and huddle state each keep a live REQ on the open chat.
    bool typingReq(Map<String, dynamic> f) =>
        hasKind(f, EventKind.typingIndicator);
    bool huddleReq(Map<String, dynamic> f) =>
        hasKind(f, EventKind.huddleParticipantJoined) &&
        !hasKind(f, EventKind.streamMessage);
    int reqsFor(bool Function(Map<String, dynamic>) match) => relay.reqs
        .where((req) => req.skip(2).cast<Map<String, dynamic>>().any(match))
        .length;
    bool follows(bool Function(Map<String, dynamic>) match) =>
        relay.liveFilters.any((filters) => filters.any(match));

    app.teammatePosts(_secret, 'plans for the offsite');
    await app.openTab('Messages');
    await app.tapText('secret');
    expect(app.sees('plans for the offsite'), isTrue);
    expect(follows(typingReq) && follows(huddleReq), isTrue);

    // Removed while the chat is open: the relay ends live delivery on the
    // channel and refuses every request for it. A minute later typing and
    // huddle state have used up their retries.
    final readmit = relay.refuseReqs(
      inSecret,
      'restricted: not a channel member',
    );
    relay.closeLive(inSecret, 'restricted: channel access revoked');
    membership(withMe: false);
    await app.settle();
    app.expectSees(['Failed to load messages']);
    expect(app.sees('plans for the offsite'), isFalse);
    await app.settle(const Duration(minutes: 1));
    expect(follows(typingReq) || follows(huddleReq), isFalse);

    // Added back while still looking at the chat. The relay admits reads
    // again, and the history includes what was said meanwhile.
    app.teammatePosts(_secret, 'posted while you were out', offline: true);
    readmit();
    membership(withMe: true);
    await app.settle();
    expect(
      app.sees('Failed to load messages'),
      isFalse,
      reason: 'still refused after being added back: ${app.screen}',
    );
    app.expectSees(['plans for the offsite', 'posted while you were out']);

    // Live delivery resumed too, typing and huddle state included.
    app.teammatePosts(_secret, 'welcome back');
    await app.settle();
    app.expectSees(['welcome back']);
    expect(
      follows(typingReq) && follows(huddleReq),
      isTrue,
      reason: 'typing and huddle after being added back',
    );
    relay.deliver(
      relay.sign(
        kind: EventKind.typingIndicator,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        tags: [
          ['h', _secret],
        ],
      ),
    );
    await app.settle(const Duration(seconds: 1));
    app.expectSees(['is typing']);

    // Removed again, and added back before typing and huddle state run out
    // of retries, but the add notice arrives late: both have recovered on
    // their own, and a teammate's typing shows. The notice reloads the
    // refused messages and leaves both subscriptions as they are.
    // Typing is live-only, so nothing replays it to a new subscription.
    relay.stored.removeWhere((e) => e.kind == EventKind.typingIndicator);
    var readmitAgain = relay.refuseReqs(
      inSecret,
      'restricted: not a channel member',
    );
    relay.closeLive(inSecret, 'restricted: channel access revoked');
    membership(withMe: false);
    await app.settle();
    app.expectSees(['Failed to load messages']);
    readmitAgain();
    membership(withMe: true, notify: false);
    await app.settle(const Duration(seconds: 10));
    expect(follows(typingReq) && follows(huddleReq), isTrue);
    relay.deliver(
      relay.sign(
        kind: EventKind.typingIndicator,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        tags: [
          ['h', _secret],
        ],
      ),
    );
    relay.stored.removeWhere((e) => e.kind == EventKind.typingIndicator);
    await app.settle(const Duration(milliseconds: 1100));
    app.expectSees(['Failed to load messages']);
    final typingRecovered = reqsFor(typingReq);
    final huddleRecovered = reqsFor(huddleReq);
    relay.deliver(
      relay.sign(
        kind: EventKind.memberAddedNotification,
        tags: [
          ['p', relay.pubkey],
          ['h', _secret],
        ],
      ),
    );
    await app.settle(const Duration(seconds: 1));
    app.expectSees(['plans for the offsite', 'is typing']);
    expect(reqsFor(typingReq), typingRecovered, reason: 'typing after notice');
    expect(reqsFor(huddleReq), huddleRecovered, reason: 'huddle after notice');

    // Removed again, and the chat is left. Being added back while away asks
    // for nothing; once typing has detached, reopening the chat reads it and
    // subscribes afresh.
    readmitAgain = relay.refuseReqs(
      inSecret,
      'restricted: not a channel member',
    );
    relay.closeLive(inSecret, 'restricted: channel access revoked');
    membership(withMe: false);
    await app.settle(const Duration(minutes: 1));
    await app.back();
    final typingAway = reqsFor(typingReq);
    final huddleAway = reqsFor(huddleReq);
    readmitAgain();
    membership(withMe: true);
    await app.settle(const Duration(seconds: 40));
    expect(reqsFor(typingReq), typingAway, reason: 'typing REQs while away');
    expect(reqsFor(huddleReq), huddleAway, reason: 'huddle REQs while away');
    await app.tapText('secret');
    expect(app.sees('Failed to load messages'), isFalse);
    expect(follows(typingReq) && follows(huddleReq), isTrue);
    await app.quit();
  });
}
