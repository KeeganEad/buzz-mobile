import 'package:buzz/features/forum/forum_post_card.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_journey.dart';

const _forum = '11111111-1111-4111-8111-111111111111';
const _quietForum = '22222222-2222-4222-8222-222222222222';

void main() {
  testWidgets('opens a joined forum and its thread from Messages', (
    tester,
  ) async {
    final app = await AppJourney.start(
      tester,
      channels: {_forum: 'design-forum', _quietForum: 'past-designs'},
      forums: {_forum, _quietForum},
      beforeLaunch: (app) {
        final post = app.relay.sign(
          kind: EventKind.forumPost,
          content: 'Review the first design',
          tags: [
            ['h', _forum],
          ],
        );
        app.relay.seed([
          post,
          app.relay.sign(
            kind: EventKind.forumComment,
            content: 'The second layout reads better.',
            tags: [
              ['h', _forum],
              ['e', post.id, '', 'root'],
              ['e', post.id, '', 'reply'],
            ],
          ),
        ]);
      },
    );

    await app.openTab('Messages');
    app.expectSees(['Forums', 'design-forum']);
    await app.tapText('design-forum');
    app.expectSees(['Review the first design']);
    await tester.tap(find.byType(ForumPostCard));
    await app.settle();
    app.expectSees(['The second layout reads better.']);
    await app.back();
    await app.back();

    expect(app.sees('past-designs'), isFalse);
    await tester.tap(find.bySemanticsLabel('See all Forums'));
    await app.settle();
    app.expectSees(['design-forum', 'past-designs']);
    await app.quit();
  });
}
