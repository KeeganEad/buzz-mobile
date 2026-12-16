import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _launch = '22222222-2222-4222-8222-222222222222';

void main() {
  testWidgets('a teammate posts: the channel shows unread, reading and '
      'replying clears it, and it stays read after a restart', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _launch: 'launch'},
    );
    await app.openTab('Messages');
    expect(app.badges, isEmpty);

    app.teammatePosts(_general, 'can someone review the launch plan?');
    await app.settle();
    expect(app.badges, {'general': 'Unread'});

    await app.tapText('Unreads');
    expect(app.badges, {'general': 'Unread'});
    await app.tapText('All');

    await app.tapText('general');
    expect(app.sees('can someone review the launch plan?'), isTrue);
    await app.send('on it');
    await app.settle();
    expect(app.sees('on it'), isTrue);
    final reply = app.sent(EventKind.streamMessage).single;
    expect(reply.content, 'on it');
    expect(reply.getTagValue('h'), _general);

    await app.back();
    expect(app.badges, isEmpty);
    expect(app.sent(EventKind.readState), isNotEmpty);

    await app.quit();
    await app.launch();
    await app.openTab('Messages');
    expect(app.badges, isEmpty);
    app.expectSees(['general']);
    await app.tapText('general');
    app.expectSees(['can someone review the launch plan?', 'on it']);
    await app.quit();
  });

  testWidgets('a mention reaches Home and Activity and opens in place', (
    tester,
  ) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    expect(app.sees('You’re all caught up.'), isTrue);
    expect(app.sees('Activity'), isTrue);

    final question = app.teammatePosts(_general, 'who owns the launch plan?');
    app.teammatePosts(
      _general,
      'can you take this one?',
      replyTo: question,
      mentionsMe: true,
    );
    await app.settle();
    app.expectSees([
      'Updates\n1 unread',
      'Thread in #general',
      'who owns the launch plan?',
      'can you take this one?',
      'Activity, unread items',
    ]);
    expect(app.sees('You’re all caught up.'), isFalse);

    await app.openTab('Messages');
    expect(app.badges, {'general': 'Needs your attention'});
    // The row lands on the channel at the thread, never inside it, so the
    // mention waits until its thread is opened.
    await app.tapText('general');
    app.expectSees(['who owns the launch plan?', '1 reply']);
    expect(app.sees('can you take this one?'), isFalse);
    await app.tapText('1 reply');
    app.expectSees(['can you take this one?']);
    await app.back();
    await app.back();
    expect(app.badges, isEmpty);
    await app.quit();
  });

  testWidgets('on a bad connection: what was missed shows after reconnect '
      'and a send survives a slow relay', (tester) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    await app.openTab('Messages');

    app.relay.drop();
    app.teammatePosts(
      _general,
      'posted while you were in a tunnel',
      offline: true,
    );
    await app.settle(const Duration(seconds: 10));
    expect(app.relay.sockets.length, greaterThan(1), reason: 'reconnected');
    expect(app.badges, {'general': 'Unread'});

    await app.tapText('general');
    expect(app.sees('posted while you were in a tunnel'), isTrue);

    final slow = app.relay.holdOk();
    await app.send('reading now');
    app.expectSees(['reading now', 'Sending message']);
    await app.settle();
    expect(app.sees('reading now'), isTrue, reason: 'still waiting');
    slow.complete();
    await app.settle();
    expect(app.sees('reading now'), isTrue);
    expect(app.sees('Sending message'), isFalse);
    expect(app.sent(EventKind.streamMessage).single.content, 'reading now');
    await app.quit();
  });
}
