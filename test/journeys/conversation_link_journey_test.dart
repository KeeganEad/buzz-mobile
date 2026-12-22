import 'package:flutter_test/flutter_test.dart';

import '../helpers/message_link_finders.dart';
import 'app_journey.dart';

void main() {
  testWidgets(
    'conversation links open once or give control back after five seconds',
    (tester) async {
      const source = '11111111-1111-4111-8111-111111111111';
      const listed = '22222222-2222-4222-8222-222222222222';
      const garden = '33333333-3333-4333-8333-333333333333';
      const planning = '44444444-4444-4444-8444-444444444444';
      const missing = '55555555-5555-4555-8555-555555555555';
      const joined = '66666666-6666-4666-8666-666666666666';
      const hidden = '77777777-7777-4777-8777-777777777777';
      const base = 'https://relay.test/open';
      final app = await AppJourney.start(
        tester,
        channels: {source: 'general', listed: 'design'},
      );
      final message = app.teammatePosts(listed, 'Review these icons');
      final target = app.teammatePosts(joined, 'From another device');
      final reply = app.teammatePosts(joined, 'Thread update', replyTo: target);
      app.teammatePosts(
        source,
        '[Icons]($base/message?channel=$listed&id=${message.id}) '
        '[Garden]($base/channel/$garden) [Planning]($base/channel/$planning) '
        '[Missing]($base/channel/$missing) [Hidden]($base/channel/$hidden) '
        '[Thread](buzz://message?channel=$joined&id=${reply.id}&thread=${target.id}) '
        '[Joined](buzz://message?channel=$joined&id=${target.id})',
      );
      await app.openTab('Messages');
      await app.tapText('general');
      final relay = app.relay;
      relay.seed([
        for (final id in [planning, joined])
          relay.sign(
            kind: 39002,
            tags: [
              ['d', id],
              ['p', relay.pubkey],
            ],
          ),
        for (final id in [garden, planning, joined])
          relay.sign(
            kind: 39000,
            tags: [
              ['d', id],
              [
                'name',
                id == garden
                    ? 'garden'
                    : id == joined
                    ? 'welcome'
                    : 'planning',
              ],
              ['t', 'stream'],
              [id == planning ? 'private' : 'public'],
            ],
          ),
      ]);
      final loading = find.bySemanticsLabel('Opening conversation');
      Future<void> tap(String label) async {
        await tester.tapAt(linkCenter(tester, label));
        await tester.pump();
      }

      await tap('Icons');
      expect(loading, findsNothing);
      await app.settle();
      app.expectSees(['Review these icons']);
      await app.back();
      final lookup = relay.holdQuery();
      await tap('Thread');
      expect(loading, findsOneWidget);
      app.teammatePosts(source, 'New while opening');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      lookup.complete();
      await app.settle();
      app.expectSees(['Thread update', 'Reply']);
      await app.back();
      await tap('Joined');
      await app.settle();
      app.expectSees(['From another device']);
      expect(app.screen, contains('Message'));
      await app.back();
      await tap('Planning');
      await app.settle();
      app.expectSees(['planning']);
      await app.back();
      await app.back();
      app.teammatePosts(planning, 'Please check', mentionsMe: true);
      await app.settle();
      expect(app.badges['planning'], 'Needs your attention');
      await app.tapText('general');
      relay.seed([
        relay.sign(
          kind: 39000,
          tags: [
            ['d', hidden],
            ['name', 'Hidden DM'],
            ['t', 'dm'],
            ['private'],
          ],
        ),
        relay.sign(
          kind: 39002,
          tags: [
            ['d', hidden],
            ['p', relay.pubkey],
          ],
        ),
      ]);
      final list = relay.holdReq();
      await tap('Hidden');
      await app.settle();
      expect(app.screen, contains('Message'));
      await app.back();
      // Hide on a second device before this DM appears in the list.
      relay.seed([
        relay.sign(
          kind: 30622,
          tags: [
            ['p', relay.pubkey],
            ['h', hidden],
          ],
        ),
      ]);
      await tap('Hidden');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Conversation not found here'), findsOneWidget);
      list.complete();
      await app.settle(const Duration(seconds: 5));
      final hold = relay.holdQuery();
      await tap('Garden');
      expect(loading, findsOneWidget);
      relay.drop();
      await tester.pump(const Duration(milliseconds: 100));
      expect(loading, findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(loading, findsOneWidget);
      hold.complete();
      await app.settle();
      app.expectSees(['garden']);
      await app.back();
      await tap('Missing');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Conversation not found here'), findsOneWidget);
      await app.settle(const Duration(seconds: 5));
      final auth = relay.holdAuth();
      relay.drop();
      await app.settle();
      await tap('Missing');
      await tester.pump(const Duration(milliseconds: 4999));
      expect(loading, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump();
      expect(loading, findsNothing);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Could not open the conversation'), findsOneWidget);
      await tap('Icons');
      expect(loading, findsNothing);
      await app.settle();
      app.expectSees(['design']);
      auth.complete();
      await app.settle();
      app.expectSees(['Review these icons']);
      await app.quit();
    },
  );
}
