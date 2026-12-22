import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/home/catch_up_page.dart';
import 'package:buzz/features/home/messages_navigation_bar.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:buzz/shared/widgets/tablet_inbox_header.dart';
import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../helpers/relay_document.dart';
import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _random = '44444444-4444-4444-8444-444444444444';
const _eng = '22222222-2222-4222-8222-222222222222';

/// Group mentions in the iPad's Inbox, which stays beside the conversation.
void main() {
  Future<AppJourney> start(WidgetTester tester) => AppJourney.start(
    tester,
    channels: {_general: 'general', _random: 'random'},
    overrides: [
      relayDocumentOverride(
        () => Future.value(
          RelayInformation(
            self: nostr.Keys.generate().public,
            extensions: const {'buzz-mentionable-groups', 'buzz-live-mentions'},
            readerGroupMentions: readerGroupMentions,
          ),
        ),
      ),
    ],
    beforeLaunch: (app) {
      tester.view.physicalSize = const Size(1366, 1024);
      app.relay.readerGroups.add(_eng);
    },
  );

  NostrEvent mention(AppJourney app, String channel, String text) =>
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: '@eng $text',
        createdAt: clock.now().millisecondsSinceEpoch ~/ 1000,
        author: nostr.Keys.generate(),
        tags: [
          ['h', channel],
          ['g', _eng],
        ],
      );

  Finder shown(Type page, String text) => find.descendant(
    of: find.byType(page),
    matching: find.textContaining(text, findRichText: true),
  );

  testWidgets('stored and live group mentions show in the sidebar, open '
      'beside it, and leave once read', (tester) async {
    final app = await start(tester);
    app.relay.deliver(mention(app, _random, 'stored'));
    await app.quit();
    await app.launch();
    app.relay.deliver(mention(app, _general, 'live'));
    await app.settle();

    expect(find.byType(TabletInboxHeader), findsWidgets);
    expect(shown(CatchUpPage, 'stored'), findsOneWidget);
    expect(shown(CatchUpPage, 'live'), findsOneWidget);
    await app.tapText('All Activity');
    expect(shown(ActivityPage, 'stored'), findsOneWidget);
    expect(shown(ActivityPage, 'live'), findsOneWidget);
    await app.tapText('Updates');

    // Opened beside the list, where the card waits for the next selection.
    await tester.tap(shown(CatchUpPage, 'live'));
    await app.settle();
    expect(shown(ChannelDetailPage, 'live'), findsOneWidget);
    expect(shown(CatchUpPage, 'live'), findsOneWidget);
    expect(shown(CatchUpPage, 'stored'), findsOneWidget);
    await tester.tap(shown(CatchUpPage, 'stored'));
    await app.settle();
    expect(shown(ChannelDetailPage, 'stored'), findsOneWidget);
    expect(shown(CatchUpPage, 'live'), findsNothing);
    expect(shown(CatchUpPage, 'stored'), findsOneWidget);
    await app.quit();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('an empty Unreads opened offline says so in the sidebar', (
    tester,
  ) async {
    final app = await start(tester);
    await app.quit();
    app.relay.unreachable = true;
    await app.launch();
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.messages);
    await app.settle();
    await app.tapText('Unreads');
    await app.settle(const Duration(seconds: 10));
    app.expectSees(['No connection.']);
    expect(app.screen.contains('Loading'), isFalse, reason: '${app.screen}');
    expect(app.sees("You're all caught up"), isFalse);
    app.relay.unreachable = false;
    await app.settle(const Duration(seconds: 40));
    app.expectSees(["You're all caught up"]);
    expect(app.sees('No connection.'), isFalse);
    await app.quit();
    await app.settle(const Duration(seconds: 9));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
