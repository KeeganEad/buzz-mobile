import 'package:buzz/app.dart';
import 'package:buzz/features/channels/channel_stars/channel_stars_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

void main() {
  testWidgets(
    'a forum marked unread after a failed poll stays unread until posts return',
    (tester) async {
      BuzzV1ActivitySwitch.debugEnabledOverride = true;
      addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
      const id = '11111111-1111-4111-8111-111111111111';
      final app = await AppJourney.start(
        tester,
        channels: {},
        beforeLaunch: (app) {
          final relay = app.relay;
          relay.seed([
            relay.sign(
              kind: 39002,
              tags: [
                ['d', id],
                ['p', relay.pubkey],
              ],
            ),
            relay.sign(
              kind: 39000,
              tags: [
                ['d', id],
                ['name', 'design'],
                ['t', 'forum'],
                ['public'],
              ],
            ),
            relay.sign(
              kind: EventKind.forumPost,
              author: nostr.Keys.generate(),
              content: 'New design',
              tags: [
                ['h', id],
              ],
            ),
          ]);
        },
      );
      await app.openTab('Messages');
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );
      // Forums open from pins and have no ordinary Messages row.
      scope.read(channelPinsProvider.notifier).setEnabled(id, true);
      await app.settle();
      Future<void> menu() async {
        await tester.longPress(find.text('design').first);
        await app.settle();
      }

      await app.tapText('design');
      app.expectSees(['New design']);
      // Fail only the posts poll. The read subscription stays connected.
      final resume = app.relay.refuseReqs(
        (filter) => switch (filter['kinds']) {
          [EventKind.forumPost] => true,
          _ => false,
        },
        'error: temporary failure',
      );
      await app.settle(const Duration(seconds: 14));
      app.expectSees(['Loading posts']);
      await app.back();
      await menu();
      await app.tapText('Mark unread');

      Future<void> checkUnread() async {
        await menu();
        app.expectSees(['Mark read']);
        Navigator.of(tester.element(find.text('Mark read'))).pop();
        await app.settle();
      }

      await checkUnread();
      await app.tapText('design');
      app.expectSees(['Loading posts']);
      expect(app.sees('New design'), isFalse);
      await app.back();
      await checkUnread();
      resume();
      await app.tapText('design');
      await app.settle(const Duration(seconds: 20));
      app.expectSees(['New design']);
      await app.back();
      await menu();
      app.expectSees(['Mark unread']);
      await app.quit();
    },
  );
}
