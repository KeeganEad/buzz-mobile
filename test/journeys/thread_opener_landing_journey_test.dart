import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';

void main() {
  testWidgets('a reply marked unread and deleted offline is gone from its '
      'thread after the Messages row lands on the opener', (tester) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    final avery = nostr.Keys.generate();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    final question = app.teammatePosts(_general, 'who owns the launch plan?');
    final reply = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'can you take this one?',
      createdAt: now + 100,
      author: avery,
      tags: [
        ['h', _general],
        ['p', app.relay.pubkey],
        ['e', question.id, '', 'root'],
        ['e', question.id, '', 'reply'],
      ],
    );
    app.relay.deliver(reply);
    await app.settle();

    // Read the reply in its thread, then mark it unread again.
    await app.openTab('Messages');
    await app.tapText('general');
    await app.tapText('1 reply');
    await tester.longPress(find.text('can you take this one?').first);
    await app.settle();
    await app.tapText('Mark unread');
    await app.back();
    await app.back();
    expect(app.badges.keys, contains('general'));

    // The row lands on the opener, with the channel kept under its thread.
    await app.tapText('general');
    app.expectSees(['who owns the launch plan?']);

    // Its author deletes the reply while the phone is out of signal, and the
    // relay no longer has it.
    app.relay.drop();
    app.relay.stored.remove(reply);
    await app.settle(const Duration(seconds: 10));
    expect(app.relay.sockets.length, greaterThan(1), reason: 'reconnected');

    final link = find.textContaining(RegExp(r'^(1 reply|View thread)$'));
    await tester.tap(link.first);
    await app.settle();
    app.expectSees(['who owns the launch plan?']);
    expect(app.sees('can you take this one?'), isFalse);
    await app.quit();
  });

  for (final marked in [true, false]) {
    for (final openFirst in [true, false]) {
      final how = marked ? 'a marked' : 'an unread';
      final when = openFirst ? 'before' : 'after';
      testWidgets('$how broadcast reply deleted offline is gone from its '
          'thread opened $when the reconnect, after the Messages row lands on '
          'the opener', (tester) async {
        final app = await AppJourney.start(
          tester,
          channels: {_general: 'general'},
        );
        final avery = nostr.Keys.generate();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

        final question = app.teammatePosts(
          _general,
          'who owns the launch plan?',
        );
        final broadcast = app.relay.sign(
          kind: EventKind.streamMessage,
          content: 'I can, sharing with everyone',
          createdAt: now + 100,
          author: avery,
          tags: [
            ['h', _general],
            ['e', question.id, '', 'root'],
            ['e', question.id, '', 'reply'],
            ['broadcast', '1'],
          ],
        );
        if (marked) {
          app.relay.deliver(broadcast);
          await app.settle();
        }

        await app.openTab('Messages');
        await app.tapText('general');
        if (marked) {
          // Read the broadcast reply in the channel, then mark it unread again.
          await tester.longPress(
            find.text('I can, sharing with everyone').first,
          );
          await app.settle();
          await app.tapText('Mark unread');
        }
        await app.back();
        if (!marked) {
          // It arrives after the reader has left the channel.
          app.relay.deliver(broadcast);
          await app.settle();
        }

        // A thread-only mention under the same opener lands the row there.
        app.teammatePosts(
          _general,
          'can you take this one?',
          replyTo: question,
          mentionsMe: true,
        );
        await app.settle();
        await app.tapText('general');
        app.expectSees(['who owns the launch plan?']);
        final link = find.textContaining(
          RegExp(r'^(\d+ repl(y|ies)|View thread)$'),
        );
        Future<void> openThread() async {
          await tester.tap(link.first);
          await app.settle();
          app.expectSees(['can you take this one?']);
        }

        if (openFirst) await openThread();

        // Its author deletes the broadcast reply while the phone is out of
        // signal, and the relay no longer has it.
        app.relay.drop();
        app.relay.stored.remove(broadcast);
        await app.settle(const Duration(seconds: 10));
        expect(app.relay.sockets.length, greaterThan(1), reason: 'reconnected');

        if (!openFirst) await openThread();
        expect(app.sees('I can, sharing with everyone'), isFalse);
        await app.quit();
      });
    }
  }
}
