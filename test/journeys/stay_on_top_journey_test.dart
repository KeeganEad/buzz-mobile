import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/widgets.dart';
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
      '1 mention',
      'who owns the launch plan?',
      'can you take this one?',
      'Activity, unread items',
    ]);
    expect(app.sees('You’re all caught up.'), isFalse);

    await app.openTab('Messages');
    expect(app.badges, {'general': 'Needs your attention'});
    await app.tapText('general');
    app.expectSees(['who owns the launch plan?']);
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

  testWidgets('a pile waiting at launch: Home builds the card on screen '
      'first, the sections below it a frame apart, and a summary link '
      'tapped before its section is built still lands', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _launch: 'launch'},
    );
    await app.quit();

    // The waiting cards Home has built, on screen or below it.
    const waiting = ['first mention', 'second mention', 'long note', 'a reply'];
    Set<String> built() => {
      for (final card in waiting)
        if (find
            .textContaining(card, skipOffstage: false)
            .evaluate()
            .isNotEmpty)
          card,
    };
    // What each of the next [count] frames added, leaving out the frames
    // before Home has any card. The frames are slow, as on a phone busy
    // launching, so the summary links finish coming in while sections wait.
    Future<List<Set<String>>> frames(int count) async {
      final added = <Set<String>>[];
      var before = built();
      for (var i = 0; i < count; i++) {
        await tester.pump(const Duration(milliseconds: 300));
        final now = built();
        if (now.isNotEmpty) added.add(now.difference(before));
        before = now;
      }
      return added;
    }

    // On a tall window both mentions are on screen, so both come at once.
    app.teammatePosts(
      _general,
      'first mention',
      mentionsMe: true,
      offline: true,
    );
    app.teammatePosts(
      _general,
      'second mention',
      mentionsMe: true,
      offline: true,
    );
    tester.view.physicalSize = const Size(1024, 1366);
    await app.launch(firstFrameOnly: true);
    expect((await frames(10)).first, {'first mention', 'second mention'});
    await app.settle();
    app.expectSees(['2 mentions', 'first mention', 'second mention']);
    // A shorter window puts the older mention below the screen. Its card is
    // already built, and stays.
    tester.view.physicalSize = const Size(1024, 500);
    await tester.pump();
    expect(app.sees('first mention'), isFalse);
    expect(built(), {'first mention', 'second mention'});
    await app.settle();
    await app.quit();

    // On a phone a long DM fills the screen. The mentions and a thread
    // start below it.
    const dm = '33333333-3333-4333-8333-333333333333';
    final teammate = app.relay.sign(kind: 0, tags: []).pubkey;
    final mine = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'my question',
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60,
      tags: [
        ['h', _launch],
      ],
      author: app.relay.keys,
    );
    app.relay.seed([
      app.relay.sign(
        kind: 39002,
        tags: [
          ['d', dm],

          ['p', app.relay.pubkey],

          ['p', teammate],
        ],
      ),
      app.relay.sign(
        kind: 39000,
        tags: [
          ['d', dm],

          ['name', 'dm'],

          ['t', 'dm'],

          ['private'],

          ['p', app.relay.pubkey],

          ['p', teammate],
        ],
      ),
      mine,
    ]);
    app.teammatePosts(
      dm,
      'long note ${List.filled(16, 'about the launch plan').join('\n\n')}',
      offline: true,
    );
    app.teammatePosts(_launch, 'a reply', replyTo: mine, offline: true);
    tester.view.physicalSize = const Size(390, 844);
    await app.launch(firstFrameOnly: true);
    final first = <Set<String>>[];
    while (find.text('1 thread reply').hitTestable().evaluate().isEmpty) {
      first.addAll(await frames(1));
    }
    expect(first, [
      {'long note'},
      {'second mention'},
      {'first mention'},
    ]);

    // The thread's link is up before its card is. Tapping it now waits for
    // the card and then goes there. By then Home has built the cards it
    // used to build in one frame: up to the first two of each section.
    expect(app.sees('a reply'), isFalse);
    await tester.tap(find.text('1 thread reply'));
    expect(await frames(1), [
      {'a reply'},
    ]);
    await app.settle();
    app.expectSees(['my question', 'a reply']);
    await app.quit();
  });
}
