import 'dart:async';

import 'package:buzz/app.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/open_conversation.dart';
import 'package:buzz/features/home/catch_up_page.dart';
import 'package:buzz/shared/channels/channel_list_snapshot.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:file/memory.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _launch = '22222222-2222-4222-8222-222222222222';

void main() {
  late UnreadFiles files;
  setUp(() => files = UnreadFiles(MemoryFileSystem().directory('/unread')));
  storageOverride() => channelListSnapshotStorageProvider.overrideWith(
    (ref) =>
        ChannelListSnapshotStorage(ref.watch(savedPrefsProvider), files: files),
  );
  testWidgets('a teammate posts: the channel shows unread, reading and '
      'replying clears it, and it stays read after a restart', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _launch: 'launch'},
      overrides: [storageOverride()],
    );
    await app.openTab('Messages');
    expect(app.badges, isEmpty);

    app.teammatePosts(_general, 'can someone review the launch plan?');
    await app.settle();
    expect(app.badges, {'general': 'Unread'});

    // Cold launch without relay answers. The list alone can't tell an
    // incoming post from our own message.
    await app.quit();
    final auth = app.relay.holdAuth();
    final query = app.relay.holdQuery();
    await app.launch();
    await app.openTab('Messages');
    app.expectSees(['general', 'launch']);
    await app.tapText('Unreads');
    expect(app.sees('launch'), isFalse);
    expect(app.badges, {'general': 'Unread'});
    // Reconnect far enough to refresh the list, then lose the connection
    // while unread history is still outstanding.
    var held = false;
    app.relay.holdQuery(
      matching: (filter) {
        if (filter['limit'] != 1000 || !filter.containsKey('#h')) return false;
        return held = true;
      },
    );
    auth.complete();
    query.complete();
    await app.settle();
    expect(app.badges, {'general': 'Unread'});
    expect(held, isTrue);
    await app.quit();
    final reconnect = app.relay.holdAuth();
    final history = app.relay.holdQuery();
    await app.launch();
    await app.openTab('Messages');
    await app.tapText('Unreads');
    expect(app.badges, {'general': 'Unread'});
    reconnect.complete();
    history.complete();
    await app.settle();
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
    app.relay.holdAuth();
    app.relay.holdQuery();
    await app.launch();
    await app.openTab('Messages');
    await app.tapText('Unreads');
    expect(app.badges, isEmpty);
    expect(app.sees('general'), isFalse);

    // A teammate posts while the app is closed. The launch catch-up finds it
    // behind Home, and Messages has it in the frame that brings it up.
    await app.quit();
    app.teammatePosts(_launch, 'shipped while you were away', offline: true);
    await app.launch();
    await app.openTab('Messages', firstFrameOnly: true);
    expect(app.badges, {'launch': 'Unread'});
    await app.settle();
    expect(app.badges, {'launch': 'Unread'});
    app.expectSees(['general']);
    await app.tapText('general');
    app.expectSees(['can someone review the launch plan?', 'on it']);
    await app.quit();
  });

  testWidgets('Mark Read covers a live post restored offline', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [storageOverride()],
    );
    await app.openTab('Messages');
    app.teammatePosts(_general, 'Latest update');
    await app.settle();
    for (var launch = 0; launch < 2; launch++) {
      await app.quit();
      app.relay.holdAuth();
      app.relay.holdQuery();
      await app.launch();
      await app.openTab('Messages', firstFrameOnly: true);
      app.expectSees(['general']);
      await tester.tap(find.text('Unreads').first);
      await app.settle(const Duration(milliseconds: 400));
      app.expectSees(['Checking for unread messages…']);
      await app.settle(const Duration(seconds: 6));
      if (launch == 0) {
        expect(app.badges, {'general': 'Unread'});
        await tester.longPress(find.text('general'));
        await app.settle();
        await app.tapText('Mark read');
        await app.settle();
      }
      expect(app.badges, isEmpty);
    }
    await app.quit();
    await app.settle(const Duration(seconds: 9));
  });

  // Opened with no network, an empty Unreads can't learn whether the relay
  // has group mentions: it says so rather than load until a connection.
  testWidgets('an empty Unreads opened offline says so until back online', (
    tester,
  ) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [storageOverride()],
    );
    await app.openTab('Messages');
    await app.quit();
    app.relay.unreachable = true;
    await app.launch();
    await app.openTab('Messages');
    await app.tapText('Unreads');
    // Past the longest reconnect delay, through attempts that fail.
    for (var i = 0; i < 8; i++) {
      await app.settle(const Duration(seconds: 5));
      app.expectSees(['No connection.']);
      expect(app.screen.contains('Loading'), isFalse, reason: '${app.screen}');
      expect(app.sees("You're all caught up"), isFalse);
    }
    // A channel's own Unreads page says the same.
    final navigator = Navigator.of(
      tester.element(find.text('Unreads').first),
      rootNavigator: true,
    );
    final general = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    ).read(channelsProvider).requireValue.firstWhere((c) => c.id == _general);
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => ChannelUnreadsPage(
            channelId: _general,
            conversation: ConversationTarget(channel: general),
          ),
        ),
      ),
    );
    await app.settle(const Duration(seconds: 5));
    app.expectSees(['No connection.', 'Go to channel']);
    expect(app.screen.contains('Loading'), isFalse, reason: '${app.screen}');
    app.relay.unreachable = false;
    await app.settle(const Duration(seconds: 40));
    app.expectSees(['You’re all caught up.']);
    expect(app.sees('No connection.'), isFalse);
    navigator.pop();
    await app.settle();
    app.expectSees(["You're all caught up"]);
    expect(app.sees('No connection.'), isFalse);
    await app.quit();
    await app.settle(const Duration(seconds: 9));
  });

  testWidgets(
    'community picker rebuild retains earlier posts across a later save',
    (tester) async {
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general', _launch: 'launch'},
        overrides: [storageOverride()],
      );
      await app.openTab('Messages');
      app.teammatePosts(_general, 'Before switching');
      await app.settle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );
      app.relay.holdQuery();
      container.invalidate(channelsProvider);
      await app.settle();
      expect(app.badges, {'general': 'Unread'});
      await app.quit();
      await app.launch();
      await app.openTab('Messages');
      expect(app.badges, {'general': 'Unread'});
      final held = app.relay.holdQuery(
        matching: (filter) => filter['limit'] == 1000,
      );
      final fresh = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );
      fresh.invalidate(channelsProvider);
      await app.settle();
      app.teammatePosts(_launch, 'After switching');
      await app.settle();
      expect(app.badges, {'general': 'Unread', 'launch': 'Unread'});
      await app.quit();
      held.complete();
      app.relay.holdAuth();
      app.relay.holdQuery();
      await app.launch();
      await app.openTab('Messages');
      await app.tapText('Unreads');
      expect(app.badges, {'general': 'Unread', 'launch': 'Unread'});
      await app.quit();
      await app.settle(const Duration(seconds: 9));
    },
  );

  for (final offline in [true, false]) {
    testWidgets(
      'unmuting restores unread while waiting for ${offline ? 'connection' : 'history'}',
      (tester) async {
        final app = await AppJourney.start(
          tester,
          channels: {_general: 'general'},
          overrides: [storageOverride()],
        );
        await app.openTab('Messages');
        app.teammatePosts(_general, 'Before mute');
        await app.settle();
        ChannelMutesNotifier mutes() => ProviderScope.containerOf(
          tester.element(find.byType(App)),
          listen: false,
        ).read(channelMutesProvider.notifier);
        mutes().muteChannel(_general);
        await app.settle();
        expect(app.badges, isEmpty);
        await app.quit();
        var queried = false;
        final auth = offline ? app.relay.holdAuth() : null;
        final held = app.relay.holdQuery(
          matching: (filter) {
            if (filter['limit'] != 1000 || !filter.containsKey('#h')) {
              return false;
            }
            return queried = true;
          },
        );
        await app.launch();
        await app.openTab('Messages', firstFrameOnly: true);
        expect(queried, !offline);
        expect(app.badges, isEmpty);
        mutes().unmuteChannel(_general);
        await app.settle(const Duration(milliseconds: 500));
        expect(app.badges, {'general': 'Unread'});
        auth?.complete();
        held.complete();
        await app.settle();
        expect(app.badges, {'general': 'Unread'});
        await app.quit();
      },
    );
  }

  testWidgets(
    'opening during catch-up uses the timeline without fetching a saved target',
    (tester) async {
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general'},
        overrides: [storageOverride()],
      );
      await app.openTab('Messages');
      app.teammatePosts(_general, 'Earlier post');
      final newest = app.teammatePosts(_general, 'Newest post');
      await app.settle();
      await app.quit();
      final held = app.relay.holdQuery(
        matching: (filter) =>
            filter['limit'] == 1000 && filter.containsKey('#h'),
      );
      await app.launch();
      await app.openTab('Messages', firstFrameOnly: true);
      expect(app.badges, {'general': 'Unread'});
      app.relay.reqs.clear();
      app.relay.queries.clear();
      await app.tapText('general');
      await app.settle();
      app.expectSees(['Earlier post', 'Newest post']);
      final filters = [
        for (final req in app.relay.reqs)
          ...req.skip(2).cast<Map<String, dynamic>>(),
        ...app.relay.queries.expand((batch) => batch),
      ];
      expect(
        filters.where((f) => (f['ids'] as List?)?.contains(newest.id) == true),
        isEmpty,
      );
      held.complete();
      await app.settle();
      await app.quit();
    },
  );

  testWidgets(
    'a saved post shows unread without choosing a jump or resetting history after deletion',
    (tester) async {
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general'},
        overrides: [storageOverride()],
      );
      await app.openTab('Messages');
      final post = app.teammatePosts(_general, 'While online');
      await app.settle();
      await app.quit();
      app.relay.stored.removeWhere((event) => event.id == post.id);
      app.relay.seed([
        app.relay.sign(
          kind: EventKind.nip29DeleteEvent,
          tags: [
            ['h', _general],
            ['e', post.id],
          ],
        ),
      ]);
      final history = app.relay.holdQuery(
        matching: (filter) =>
            filter['limit'] == 1000 && filter.containsKey('#h'),
      );
      await app.launch();
      await app.openTab('Messages', firstFrameOnly: true);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );
      final channels = container.read(channelsProvider.notifier);
      expect(app.badges, {'general': 'Unread'});
      expect(
        channels.observedUnreadEventsByChannel[_general]?[post.id],
        isNull,
      );
      history.complete();
      await app.settle();
      expect(app.badges, isEmpty);
      app.relay.queries.clear();
      final refresh = channels.refresh();
      await app.settle();
      await refresh;
      final requests = app.relay.queries
          .expand((batch) => batch)
          .where(
            (filter) => filter['limit'] == 1000 && filter.containsKey('#h'),
          );
      expect(requests, isNotEmpty);
      for (final request in requests) {
        expect(request['since'], greaterThan(0));
      }
      await app.quit();
    },
  );

  testWidgets('a live mention keeps cached backlog until history catches up', (
    tester,
  ) async {
    late _Writes storage;
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _launch: 'launch'},
      overrides: [
        channelListSnapshotStorageProvider.overrideWith(
          (ref) =>
              storage = _Writes(ref.watch(savedPrefsProvider), files: files),
        ),
      ],
    );
    await app.openTab('Messages');
    final lists = storage.lists;
    for (var i = 0; i < 8; i++) {
      app.teammatePosts(_general, 'Update $i');
    }
    final original = app.teammatePosts(_general, 'Any updates?');
    final other = app.teammatePosts(_launch, 'Schedule');
    await app.settle();
    expect(storage.lists, lists);
    expect(storage.hints, 1);
    await app.quit();

    final history = app.relay.holdQuery(
      matching: (filter) => filter['limit'] == 1000 && filter.containsKey('#h'),
    );
    await app.launch();
    await app.openTab('Messages', firstFrameOnly: true);
    // A delayed live event can be older than the restored newest post.
    final older = app.relay.sign(
      kind: EventKind.streamMessage,
      createdAt: original.createdAt - 1,
      content: 'Delayed',
      tags: [
        ['h', _general],
      ],
    );
    app.relay.deliver(older);
    await app.settle(const Duration(milliseconds: 300));
    final channels = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    ).read(channelsProvider.notifier);
    expect(
      channels.observedUnreadEventsByChannel[_general],
      contains(older.id),
    );
    channels.clearObservedUnreadCoveredByRead(_general, older.createdAt);
    expect(
      channels.unreadForDisplayAndMarkRead[_general],
      contains(original.id),
    );
    final mention = app.teammatePosts(
      _general,
      'Can you check?',
      mentionsMe: true,
    );
    await app.settle(const Duration(seconds: 1, milliseconds: 500));
    String saved() => files.directory
        .childFile(files.directory.listSync().single.path)
        .readAsStringSync();
    expect(saved(), contains(original.id));
    expect(saved(), contains(mention.id));
    expect(saved(), contains(other.id));
    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.nip29DeleteEvent,
        tags: [
          ['h', _general],
          ['e', original.id],
        ],
      ),
    );
    await app.settle(const Duration(seconds: 2));
    expect(saved(), isNot(contains(original.id)));
    expect(saved(), contains(mention.id));

    // An authoritative empty window must also retire a saved row.
    app.relay.stored.removeWhere((event) => event.id == other.id);
    history.complete();
    await app.settle();
    expect(app.badges.containsKey('launch'), isFalse);
    expect(saved(), isNot(contains(other.id)));
    await app.quit();
  });

  testWidgets('a mention reaches Home and Activity and opens in place', (
    tester,
  ) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    expect(app.sees('You’re all caught up.'), isTrue);
    expect(app.sees('Activity'), isTrue);

    // A full-screen conversation replaces Updates. Back should reveal
    // the current list without replaying a card or count exit.
    const mention = 'Check the agenda';
    app.teammatePosts(_general, mention, mentionsMe: true);
    await app.settle();
    final preview = find.descendant(
      of: find.byType(CatchUpPage),
      matching: find.text(mention, findRichText: true),
    );
    await tester.tap(preview);
    await app.settle();
    await tester.pageBack();
    await tester.pump();
    expect(preview, findsNothing);
    expect(app.sees('1 unread'), isFalse);
    expect(app.sees('You’re all caught up.'), isTrue);
    await app.settle();
    expect(preview, findsNothing);

    // A conversation marked unread by hand also appears in Activity without
    // an unread mention or reply. Both ways of clearing it use the same exit.
    final scope = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
      listen: false,
    );
    await app.tapText('All Activity');
    for (final swipe in [true, false]) {
      expect(
        scope
            .read(readStateProvider.notifier)
            .markContextUnread(_general, channelId: _general),
        isTrue,
      );
      await app.settle();
      final manual = find.text('Marked unread');
      expect(manual, findsOneWidget);
      if (swipe) {
        await tester.drag(manual, const Offset(-330, 0));
      } else {
        await tester.tap(find.byTooltip('Mark read'));
      }
      for (
        var i = 0;
        i < 30 && scope.read(readStateProvider).isForcedUnread(_general);
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(scope.read(readStateProvider).isForcedUnread(_general), isFalse);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final feedback = swipe ? find.text('Mark read') : manual;
      expect(feedback, findsOneWidget);
      expect(
        tester
            .widgetList<Opacity>(
              find.ancestor(of: feedback, matching: find.byType(Opacity)),
            )
            .map((o) => o.opacity),
        contains(inExclusiveRange(0, 1)),
      );
      await app.settle();
      expect(manual, findsNothing);
    }
    await app.tapText('Updates');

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

    // Messages kept up behind Home: nothing is left to catch up on the tap.
    await app.openTab('Messages', firstFrameOnly: true);
    expect(app.badges, {'general': 'Needs your attention'});
    await app.settle();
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
}

class _Writes extends ChannelListSnapshotStorage {
  _Writes(super.prefs, {required super.files});
  int lists = 0;
  int hints = 0;

  @override
  Future<bool> write(
    ChannelListSnapshotToken token,
    ChannelListSnapshot snapshot,
  ) {
    lists++;
    return super.write(token, snapshot);
  }

  @override
  Future<bool> writeHighlights(ChannelListSnapshotToken token, String raw) {
    hints++;
    return super.writeHighlights(token, raw);
  }
}
