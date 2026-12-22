import 'dart:async';
import 'dart:io';
import 'dart:math' show max;

import 'package:buzz/app.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/features/activity/inbox_read_state.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/open_conversation.dart';
import 'package:buzz/features/home/catch_up_feed.dart';
import 'package:buzz/features/home/catch_up_page.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/shared/home/home_feed_snapshot_storage.dart';
import 'package:buzz/shared/mentions/group_read.dart';
import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:buzz/shared/widgets/inbox_read_swipe.dart';
import 'package:clock/clock.dart' as fake;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../helpers/relay_document.dart';
import 'app_journey.dart';
import 'quiet_agent_journey_support.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _eng = '22222222-2222-4222-8222-222222222222';
// A DM with avery.
const _dm = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
// A channel the phone is not in.
const _elsewhere = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';

/// Home's loading greeting, any of its phrases.
const _homeLoading = [
  'Collecting your updates',
  'Checking your mentions',
  'Pulling on threads',
  'Looking for new DMs',
  'Catching up on channels',
  'Waiting for connection',
];

bool _marked(Map<String, dynamic> f) =>
    (f['#t'] as List?)?.contains('buzz:mentions') == true;

/// Saved Home cards that outlive a quit, in memory.
class _SavedHome extends HomeFeedSnapshotStorage {
  _SavedHome() : super(Directory.systemTemp);
  final cards = <String, List<HomeFeedSnapshotCard>>{};

  @override
  List<HomeFeedSnapshotCard>? read(HomeFeedSnapshotToken token) =>
      cards[token.key];

  @override
  Future<void> load(HomeFeedSnapshotToken token) async {}

  @override
  Future<void> write(
    HomeFeedSnapshotToken token,
    List<HomeFeedSnapshotCard> cards,
  ) async {
    this.cards[token.key] = cards;
    notifyListeners();
  }

  @override
  Future<void> prune(HomeFeedSnapshotToken token, Set<String> targets) async {}
}

void main() {
  // Every view that can say there is nothing (Home, Messages → Unreads, a
  // channel's Unreads page, Activity) shows its own loading while the
  // reader's group mentions are being read, its own failure and Retry after
  // a failed read (one after an earlier success too), and its caught-up or
  // empty state only once a read lands. A relay with no NIP-11 document is
  // main: no group read, nothing pending, no Retry. Home keeps its saved
  // group cards while the group read is out, and a mark made from a row
  // older than the inbox reads only what the row showed.
  for (final (view, scenario) in [
    for (final view in [
      'Home',
      'Messages Unreads',
      'channel Unreads',
      'Activity',
    ])
      for (final scenario in [
        'cold start',
        'failed after success',
        'Retry',
        'no document',
      ])
        (view, scenario),
    ('Home', 'saved group card'),
    ('Activity', 'stale row'),
    ('Activity', 'no-channel row'),
    ('Activity', 'lost document'),
    ('Activity', 'queued read'),
    ('Activity', 'queued failures'),
    ('Activity', 'queued first read'),
    ('Activity', 'warm refresh failure'),
    ('Home', 'saved card, failed read'),
    ('Home', 'saved card, disconnect'),
    ('Home', 'saved card, same thread'),
    ('Home', 'saved card, thread opener'),
    ('Home', 'saved card, older group reply'),
    ('Home', 'saved card, muted DM'),
    ('Activity', 'people filter marker'),
    ('Activity', 'people filter marker, reversed'),
    ('Activity', 'mention drops out'),
    ('Activity', 'read elsewhere during menu'),
    ('Activity', 'hidden mention before tap'),
    ('Activity', 'read by own mark during menu'),
    ('Activity', 'people filter, agent arrives'),
    ('Activity', 'people filter, agent present'),
    ('Activity', 'filtered marker'),
  ]) {
    testWidgets('group read: $view, $scenario', (tester) async {
      final avery = nostr.Keys.generate();
      var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      int tick() => clock = max(
        clock + 1,
        fake.clock.now().millisecondsSinceEpoch ~/ 1000,
      );
      final saved = _SavedHome();
      // On a cold start, the relay's document answers only when the test
      // says: until then the group read is pending.
      final document = Completer<void>();
      const heldDocument = {
        'cold start',
        'no-channel row',
        'queued read',
        'queued failures',
        'queued first read',
        'filtered marker',
      };
      if (!heldDocument.contains(scenario)) document.complete();
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general'},
        overrides: [
          homeFeedSnapshotStorageProvider.overrideWithValue(saved),
          // Without a document override, the relay's own answer (404) is
          // read by discovery.
          if (scenario != 'no document' && scenario != 'lost document')
            relayDocumentOverride(
              () => document.future.then(
                (_) => RelayInformation(
                  self: nostr.Keys.generate().public,
                  extensions: const {
                    'buzz-mentionable-groups',
                    'buzz-live-mentions',
                  },
                  readerGroupMentions: readerGroupMentions,
                ),
              ),
            ),
        ],
        beforeLaunch: (app) {
          app.relay.readerGroups.add(_eng);
          if (scenario == 'saved card, muted DM') {
            app.relay.seed([
              app.relay.sign(
                kind: 39002,
                tags: [
                  ['d', _dm],
                  ['p', app.relay.pubkey],
                  ['p', avery.public],
                ],
              ),
              app.relay.sign(
                kind: 39000,
                tags: [
                  ['d', _dm],
                  ['name', 'avery'],
                  ['t', 'dm'],
                  ['private'],
                  ['p', app.relay.pubkey],
                  ['p', avery.public],
                ],
              ),
            ]);
          }
          switch (scenario) {
            case 'Retry':
              app.relay
                ..failQuery(_marked)
                ..refuseReq(_marked, 'restricted: not now');
            case 'no document':
              app.relay.documentStatus = 404;
            case 'lost document':
              // The relay's own document offers the group read.
              app.relay.document = {
                'supported_extensions': [
                  'buzz-mentionable-groups',
                  'buzz-live-mentions',
                ],
                'live_mentions': readerGroupsDescriptor,
              };
          }
        },
      );
      ProviderContainer container() => ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );

      Future<void> open() async {
        switch (view) {
          case 'Home':
            break;
          case 'Messages Unreads':
            await app.openTab('Messages');
            await app.tapText('Unreads');
          case 'channel Unreads':
            final general = container()
                .read(channelsProvider)
                .requireValue
                .firstWhere((c) => c.id == _general);
            unawaited(
              Navigator.of(tester.element(find.byType(CatchUpPage))).push(
                MaterialPageRoute<void>(
                  builder: (_) => ChannelUnreadsPage(
                    channelId: _general,
                    conversation: ConversationTarget(channel: general),
                  ),
                ),
              ),
            );
            await app.settle();
          case 'Activity':
            await app.openTab('Activity');
            await app.tapText('All Activity');
        }
      }

      // What the view shows: its loading, its failure with a way to try
      // again, or its caught-up or empty state.
      void expectShows(String state) {
        final reason = '$state on ${app.screen}';
        final loading = state == 'loading';
        final failed = state == 'failed';
        final settled = state == 'settled';
        switch (view) {
          case 'Home':
            expect(_homeLoading.any(app.sees), loading, reason: reason);
            expect(
              app.sees('Some updates couldn’t be loaded.'),
              failed,
              reason: reason,
            );
            expect(app.sees('You’re all caught up.'), settled, reason: reason);
          case 'Messages Unreads' || 'channel Unreads':
            expect(app.screen.contains('Loading'), loading, reason: reason);
            expect(
              app.sees('Couldn’t check for mentions'),
              failed,
              reason: reason,
            );
            expect(app.sees('Retry'), failed, reason: reason);
            expect(
              app.sees(
                view == 'Messages Unreads'
                    ? "You're all caught up"
                    : 'You’re all caught up.',
              ),
              settled,
              reason: reason,
            );
            if (view == 'channel Unreads') {
              expect(app.sees('Go to channel'), isTrue, reason: reason);
            }
          case 'Activity':
            expect(
              find.byWidgetPredicate(
                (w) => w.runtimeType.toString() == '_LoadingSkeleton',
              ),
              loading ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(app.sees('Failed to load activity'), failed, reason: reason);
            expect(app.sees('Retry'), failed, reason: reason);
            expect(app.sees('No activity yet'), settled, reason: reason);
        }
      }

      // Each view's way to try again: its Retry, or for Home, which has
      // none, the next connection.
      Future<void> pullToRefresh({bool settle = true}) async {
        await tester
            .widget<RefreshIndicator>(find.byType(RefreshIndicator).first)
            .onRefresh();
        if (settle) await app.settle();
      }

      bool readAt(NostrEvent e, String channel) => isInboxEventRead(
        FeedItem(
          id: e.id,
          kind: e.kind,
          pubkey: e.pubkey,
          content: e.content,
          createdAt: e.createdAt,
          channelId: channel,
          channelName: '',
          tags: e.tags,
          category: 'mention',
        ),
        markerOf: container().read(readStateProvider).effectiveTimestamp,
      );

      Future<void> chooseFilter(String label) async {
        await tester.tap(find.byTooltip('Inbox options'));
        await app.settle(const Duration(milliseconds: 500));
        await tester.tap(find.text('Activity filters'));
        await app.settle(const Duration(milliseconds: 500));
        await tester.tap(find.byKey(ValueKey('activity-choice-$label')));
        await app.settle(const Duration(milliseconds: 300));
        final apply = find.byTooltip('Apply filters');
        if (apply.evaluate().isNotEmpty) await tester.tap(apply);
        await app.settle(const Duration(milliseconds: 500));
      }

      Future<void> retry() async {
        if (view == 'Home') {
          app.relay.drop();
        } else {
          await tester.tap(find.text('Retry').last);
        }
        await app.settle();
      }

      switch (scenario) {
        case 'cold start':
          await open();
          expectShows('loading');
          document.complete();
          await app.settle();
          expectShows('settled');
        case 'failed after success':
          await open();
          expectShows('settled');
          // A live group mention, in a channel the phone is not in, reads
          // the rows again, and that read fails: failed, not settled, though
          // an earlier read loaded.
          app.relay
            ..failQuery(_marked)
            ..refuseReq(_marked, 'restricted: not now')
            ..deliver(
              app.relay.sign(
                kind: EventKind.streamMessage,
                content: '@eng elsewhere',
                createdAt: tick(),
                author: avery,
                tags: [
                  ['h', _elsewhere],
                  ['g', _eng],
                ],
              ),
            );
          await app.settle();
          expectShows('failed');
        case 'Retry':
          await open();
          expectShows('failed');
          await retry();
          expectShows('settled');
        case 'no document':
          await open();
          expectShows('settled');
        case 'lost document':
          await open();
          app.relay.deliver(
            app.relay.sign(
              kind: EventKind.streamMessage,
              content: '@eng ship it',
              createdAt: tick(),
              author: avery,
              tags: [
                ['h', _general],
                ['g', _eng],
              ],
            ),
          );
          await app.settle();
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          expect(
            container().read(groupReadStatusProvider),
            GroupReadStatus.settled,
          );
          // The next connection reads the document again, and it is gone:
          // the descriptor read before stands, with its rows, and the
          // group read is failed.
          final reads = app.relay.documentReads;
          app.relay
            ..documentStatus = 404
            ..drop();
          await app.settle();
          expect(app.relay.documentReads, greaterThan(reads));
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          expect(
            container().read(groupReadStatusProvider),
            GroupReadStatus.failed,
          );
          // Back again: a pull to refresh reads it, and settles.
          app.relay.documentStatus = 200;
          await pullToRefresh();
          expect(
            container().read(groupReadStatusProvider),
            GroupReadStatus.settled,
          );
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
        case 'queued read':
          // A failed read with one read queued behind it stays pending, and
          // settles when that read succeeds.
          final first = Completer<void>();
          final second = app.relay.delayQuery(_marked);
          app.relay.failQuery(_marked, after: first.future);
          await open();
          document.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          await pullToRefresh(settle: false);
          first.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          second.complete();
          await app.settle();
          expectShows('settled');
        case 'queued failures':
          // A second failure in a row is failed, though a refresh is
          // queued behind it; the queued read still runs, and settles.
          final first = Completer<void>();
          final second = Completer<void>();
          app.relay
            ..failQuery(_marked, after: first.future)
            ..failQuery(_marked, after: second.future);
          final third = app.relay.delayQuery(_marked);
          await open();
          document.complete();
          await app.settle(const Duration(seconds: 1));
          await pullToRefresh(settle: false);
          first.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          await pullToRefresh(settle: false);
          second.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('failed');
          third.complete();
          await app.settle();
          expectShows('settled');
        case 'saved group card' ||
            'saved card, failed read' ||
            'saved card, disconnect' ||
            'saved card, same thread':
          final threaded = scenario == 'saved card, same thread';
          final root = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'release thread',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _general],
            ],
          );
          List<List<String>> where() => [
            ['h', _general],
            if (threaded) ...[
              ['e', root.id, '', 'root'],
              ['e', root.id, '', 'reply'],
            ],
          ];
          if (threaded) app.relay.deliver(root);
          final mention = app.relay.sign(
            kind: EventKind.streamMessage,
            content: '@eng ship it',
            createdAt: tick(),
            author: avery,
            tags: [
              ...where(),
              ['g', _eng],
            ],
          );
          app.relay.deliver(mention);
          await app.settle();
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          expect(saved.cards.values.expand((c) => c), isNotEmpty);
          // Again, with the group read held (or failing): Home's own sources
          // load first, and the saved group card stays beside their live
          // cards, counted, until the group read settles.
          await app.quit();
          final held = scenario == 'saved card, failed read'
              ? null
              : app.relay.delayQuery(_marked);
          if (held == null) {
            app.relay
              ..failQuery(_marked)
              ..refuseReq(_marked, 'restricted: not now');
          }
          await app.launch();
          switch (scenario) {
            case 'saved card, failed read':
              expect(
                container().read(groupReadStatusProvider),
                GroupReadStatus.failed,
              );
            case 'saved card, disconnect':
              final auth = app.relay.holdAuth();
              app.relay.drop();
              await app.settle(const Duration(seconds: 1));
              expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
              auth.complete();
              held!.complete();
              await app.settle();
            case 'saved card, same thread':
              // A direct reply with the same parent: its live card does not
              // hold the saved group reply, so both show.
              app.relay.deliver(
                app.relay.sign(
                  kind: EventKind.streamMessage,
                  content: 'and you, please',
                  createdAt: tick(),
                  author: avery,
                  tags: [
                    ...where(),
                    ['p', app.relay.pubkey],
                  ],
                ),
              );
              await app.settle();
              expect(
                container()
                    .read(homeVisibleFeedProvider)
                    .where((card) => card.threadId == root.id)
                    .map((card) => card.message),
                containsAll(['@eng ship it', 'and you, please']),
              );
          }
          if (!threaded) {
            expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          }
          if (held != null && scenario != 'saved card, disconnect') {
            held.complete();
            await app.settle();
            expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          }
        case 'saved card, thread opener' || 'saved card, older group reply':
          // Opener: `@eng` O starts a thread, and a direct reply X follows.
          // Older group reply: the phone's own opener, a group reply G, then
          // a direct reply X. Saved with both, then relaunched with the group
          // read held: the live card has X alone.
          final opener = scenario == 'saved card, thread opener';
          final root = app.relay.sign(
            kind: EventKind.streamMessage,
            content: opener ? '@eng the opener' : 'my own opener',
            createdAt: tick(),
            author: opener ? avery : app.relay.keys,
            tags: [
              ['h', _general],
              if (opener) ['g', _eng],
            ],
          );
          List<List<String>> reply() => [
            ['h', _general],
            ['e', root.id, '', 'root'],
            ['e', root.id, '', 'reply'],
          ];
          app.relay.deliver(root);
          if (!opener) {
            app.relay.deliver(
              app.relay.sign(
                kind: EventKind.streamMessage,
                content: '@eng first look',
                createdAt: tick(),
                author: avery,
                tags: [
                  ...reply(),
                  ['g', _eng],
                ],
              ),
            );
          }
          app.relay.deliver(
            app.relay.sign(
              kind: EventKind.streamMessage,
              content: 'and you, please',
              createdAt: tick(),
              author: avery,
              tags: [
                ...reply(),
                ['p', app.relay.pubkey],
              ],
            ),
          );
          await app.settle();
          expect(saved.cards.values.expand((c) => c), isNotEmpty);
          await app.quit();
          final held = app.relay.delayQuery(_marked);
          await app.launch();
          final feed = container().read(homeVisibleFeedProvider);
          final ids = [for (final card in feed) card.id];
          expect(ids.toSet(), hasLength(ids.length), reason: '$ids');
          if (opener) {
            // One live card and one saved, apart.
            expect(feed, hasLength(2), reason: '$ids');
            expect(ids.where((id) => id.startsWith('saved:')), hasLength(1));
          } else {
            expect(app.sees('first look'), isTrue, reason: '${app.screen}');
          }
          held.complete();
          await app.settle();
        case 'saved card, muted DM':
          // A muted DM: an older group mention, then a newer direct one,
          // saved on one DM card. Relaunched with the group read held, both
          // stay shown after the live cards take over, the group mention on
          // the saved card.
          container().read(channelMutesProvider.notifier).muteChannel(_dm);
          for (final (text, tags) in [
            ('@eng in our DM', ['g', _eng]),
            ('you, specifically', ['p', app.relay.pubkey]),
          ]) {
            app.relay.deliver(
              app.relay.sign(
                kind: EventKind.streamMessage,
                content: text,
                createdAt: tick(),
                author: avery,
                tags: [
                  ['h', _dm],
                  tags,
                ],
              ),
            );
          }
          await app.settle();
          expect(app.sees('in our DM'), isTrue, reason: '${app.screen}');
          expect(saved.cards.values.expand((c) => c), isNotEmpty);
          await app.quit();
          final held = app.relay.delayQuery(_marked);
          await app.launch();
          expect(container().read(catchUpFeedReadyProvider), isTrue);
          expect(app.sees('in our DM'), isTrue, reason: '${app.screen}');
          expect(
            app.sees('you, specifically'),
            isTrue,
            reason: '${app.screen}',
          );
          held.complete();
          await app.settle();
        case 'queued first read':
          // A first read that succeeds with another queued behind it stays
          // pending until that one answers.
          final first = app.relay.delayQuery(_marked);
          final second = app.relay.delayQuery(_marked);
          await open();
          document.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          await pullToRefresh(settle: false);
          first.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          second.complete();
          await app.settle();
          expectShows('settled');
        case 'warm refresh failure':
          // After a success, a refresh that fails is failed at once, though
          // another is queued behind it.
          await open();
          expectShows('settled');
          final first = Completer<void>();
          app.relay.failQuery(_marked, after: first.future);
          final second = app.relay.delayQuery(_marked);
          await pullToRefresh(settle: false);
          await app.settle(const Duration(milliseconds: 500));
          await pullToRefresh(settle: false);
          first.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('failed');
          second.complete();
          await app.settle();
          expectShows('settled');
        case 'people filter marker' || 'people filter marker, reversed':
          // People filter, a channel the phone is not in: an agent's group
          // mention, hidden, and a person's direct mention. While Mark as
          // read is open on the person's, the agent's drops out of the
          // current inbox. Older (t, the person's at t+50), it still caps
          // the mark; newer (t+10, the person's at t), the mark stops at the
          // person's, and a late mention at t+5 arrives unread.
          final reversed = scenario.endsWith('reversed');
          final owner = nostr.Keys.generate();
          final agent = nostr.Keys.generate();
          app.relay.seed([agentProfile(app, agent, 'Scout', owner: owner)]);
          await open();
          final base = tick();
          clock += 60;
          final hidden = app.relay.sign(
            kind: EventKind.streamMessage,
            content: '@eng from the agent',
            createdAt: reversed ? base + 10 : base,
            author: agent,
            tags: [
              ['h', _elsewhere],
              ['g', _eng],
            ],
          );
          final direct = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'mention from a person',
            createdAt: reversed ? base : base + 50,
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          for (final e in reversed ? [direct, hidden] : [hidden, direct]) {
            app.relay.deliver(e);
            await app.settle(const Duration(seconds: 1));
          }
          await app.settle();
          await chooseFilter('People');
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${direct.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          // The phone leaves eng, and a later mention reads the rows again
          // without the agent's.
          app.relay.readerGroups.remove(_eng);
          app.relay.deliver(
            app.relay.sign(
              kind: EventKind.streamMessage,
              content: 'elsewhere again',
              createdAt: tick(),
              author: avery,
              tags: [
                ['h', _general],
                ['p', app.relay.pubkey],
              ],
            ),
          );
          await app.settle(const Duration(seconds: 1));
          expect(
            container()
                .read(inboxItemsProvider)
                .expand((row) => row.groupItems)
                .map((e) => e.id),
            isNot(contains(hidden.id)),
          );
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          expect(
            isInboxEventRead(
              FeedItem(
                id: hidden.id,
                kind: hidden.kind,
                pubkey: hidden.pubkey,
                content: hidden.content,
                createdAt: hidden.createdAt,
                channelId: _elsewhere,
                channelName: '',
                tags: hidden.tags,
                category: 'mention',
              ),
              markerOf: container().read(readStateProvider).effectiveTimestamp,
            ),
            isFalse,
          );
          if (reversed) {
            final late = app.relay.sign(
              kind: EventKind.streamMessage,
              content: 'late mention',
              createdAt: base + 5,
              author: avery,
              tags: [
                ['h', _elsewhere],
                ['p', app.relay.pubkey],
              ],
            );
            app.relay.deliver(late);
            await app.settle(const Duration(seconds: 1));
            expect(readAt(late, _elsewhere), isFalse);
          }
        case 'people filter, agent arrives' || 'people filter, agent present':
          // People filter, a channel the phone is not in: a person's direct
          // mention (t), and an agent's group mention (t+10), hidden, that
          // arrives while Mark as read is open on the person's, or was
          // there before. Either way the mark stops at t, and a late
          // mention at t+5 arrives unread (main reaches t+9 when it was
          // there before).
          final arrives = scenario.endsWith('arrives');
          final owner = nostr.Keys.generate();
          final agent = nostr.Keys.generate();
          app.relay.seed([agentProfile(app, agent, 'Scout', owner: owner)]);
          await open();
          final base = tick();
          clock += 60;
          final direct = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'mention from a person',
            createdAt: base,
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          final agentMention = app.relay.sign(
            kind: EventKind.streamMessage,
            content: '@eng from the agent',
            createdAt: base + 10,
            author: agent,
            tags: [
              ['h', _elsewhere],
              ['g', _eng],
            ],
          );
          app.relay.deliver(direct);
          await app.settle(const Duration(seconds: 1));
          if (!arrives) {
            app.relay.deliver(agentMention);
            await app.settle(const Duration(seconds: 1));
          }
          await app.settle();
          await chooseFilter('People');
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${direct.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          if (arrives) {
            app.relay.deliver(agentMention);
            await app.settle(const Duration(seconds: 1));
          }
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          expect(
            container().read(readStateProvider).effectiveTimestamp(_elsewhere),
            base,
          );
          expect(readAt(agentMention, _elsewhere), isFalse);
          {
            final late = app.relay.sign(
              kind: EventKind.streamMessage,
              content: 'late mention',
              createdAt: base + 5,
              author: avery,
              tags: [
                ['h', _elsewhere],
                ['p', app.relay.pubkey],
              ],
            );
            app.relay.deliver(late);
            await app.settle(const Duration(seconds: 1));
            expect(readAt(late, _elsewhere), isFalse);
          }
        case 'read elsewhere during menu' || 'hidden mention before tap':
          // Mentions filter, a channel the phone is not in, each mention its
          // own row. Read elsewhere: the menu opens on A (t); B (t+5)
          // arrives and is read on another device; after the tap, C (t+2)
          // arrives unread: the watermark rose through nothing the menu did
          // not hold. Hidden before tap: A (t) shows, B (t+20) was read on
          // its own; C (t+10) arrives before the tap and stays unread.
          final elsewhere = scenario == 'read elsewhere during menu';
          final base = tick();
          clock += 30;
          NostrEvent mention(String text, int at) => app.relay.sign(
            kind: EventKind.streamMessage,
            content: text,
            createdAt: at,
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          final a = mention('mention A', base);
          final b = mention('mention B', base + (elsewhere ? 5 : 20));
          final c = mention('mention C', base + (elsewhere ? 2 : 10));
          await open();
          app.relay.deliver(a);
          if (!elsewhere) app.relay.deliver(b);
          await app.settle(const Duration(seconds: 1));
          final reads = container().read(readStateProvider.notifier);
          if (!elsewhere) {
            reads.markContextRead(
              msgContextKey(b.id),
              b.createdAt,
              explicit: true,
            );
            await app.settle(const Duration(seconds: 1));
          }
          await chooseFilter('Mentions');
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${a.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          if (elsewhere) {
            app.relay.deliver(b);
            await app.settle(const Duration(seconds: 1));
            reads.markContextRead(
              msgContextKey(b.id),
              b.createdAt,
              explicit: true,
            );
          } else {
            app.relay.deliver(c);
          }
          await app.settle(const Duration(seconds: 1));
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          if (elsewhere) {
            app.relay.deliver(c);
            await app.settle(const Duration(seconds: 1));
          }
          expect(readAt(a, _elsewhere), isTrue);
          expect(readAt(c, _elsewhere), isFalse);
        case 'read by own mark during menu':
          // Mentions filter, a channel the phone is not in, each mention its
          // own row: A (t) shows; B (t+5) is unread and D (t+20) already
          // read by its own mark when the menu opens. B is read by its own
          // mark during the menu. After the tap, C (t+10) arrives unread:
          // the build's marks scan to B, so the watermark stays below it
          // (main's t+4; Cerveau's guard keeps it at t).
          final base = tick();
          clock += 30;
          NostrEvent mention(String text, int at) => app.relay.sign(
            kind: EventKind.streamMessage,
            content: text,
            createdAt: at,
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          final a = mention('mention A', base);
          final b = mention('mention B', base + 5);
          final c = mention('mention C', base + 10);
          final d = mention('mention D', base + 20);
          await open();
          for (final e in [a, b, d]) {
            app.relay.deliver(e);
          }
          await app.settle(const Duration(seconds: 1));
          final reads = container().read(readStateProvider.notifier);
          reads.markContextRead(
            msgContextKey(d.id),
            d.createdAt,
            explicit: true,
          );
          await app.settle(const Duration(seconds: 1));
          await chooseFilter('Mentions');
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${a.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          reads.markContextRead(
            msgContextKey(b.id),
            b.createdAt,
            explicit: true,
          );
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          app.relay.deliver(c);
          await app.settle(const Duration(seconds: 1));
          expect(
            container().read(readStateProvider).effectiveTimestamp(_elsewhere),
            lessThanOrEqualTo(base + 4),
          );
          expect(readAt(c, _elsewhere), isFalse);
        case 'mention drops out':
          // Mentions filter, a channel the phone is not in: direct mentions
          // A (t) and B (t+10), each its own row. While Mark as read is open
          // on B, fifty newer mentions push A out of Activity's newest 50:
          // the mark still stops short of it, as on main.
          final a = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'mention A',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          clock += 9;
          final b = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'mention B',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          await open();
          // Read, not heard live: Activity's own read holds them.
          app.relay.seed([a, b]);
          await container().read(activityProvider.notifier).refresh();
          await app.settle(const Duration(seconds: 1));
          await chooseFilter('Mentions');
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${b.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          app.relay.seed([
            for (var i = 0; i < 50; i++)
              app.relay.sign(
                kind: EventKind.streamMessage,
                content: 'newer $i',
                createdAt: tick(),
                author: avery,
                tags: [
                  ['h', _general],
                  ['p', app.relay.pubkey],
                ],
              ),
          ]);
          await container().read(activityProvider.notifier).refresh();
          await app.settle(const Duration(seconds: 1));
          expect(
            container()
                .read(inboxItemsProvider)
                .expand((row) => row.groupItems)
                .map((e) => e.id),
            isNot(contains(a.id)),
          );
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          expect(readAt(a, _elsewhere), isFalse);
          expect(readAt(b, _elsewhere), isTrue);
        case 'filtered marker':
          // Mentions filter, a channel the phone is not in: direct mentions
          // A (t), and B (t+10); a group mention at t+5 that the group read
          // finds while A's menu is open. Mark as read on A stops short of
          // it.
          final a = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'mention A',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          clock += 4;
          final group = app.relay.sign(
            kind: EventKind.streamMessage,
            content: '@eng between',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['g', _eng],
            ],
          );
          clock += 4;
          final b = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'mention B',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _elsewhere],
              ['p', app.relay.pubkey],
            ],
          );
          await open();
          app.relay
            ..deliver(a)
            ..deliver(group)
            ..deliver(b);
          await app.settle(const Duration(seconds: 1));
          await chooseFilter('Mentions');
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${a.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          document.complete();
          await app.settle(const Duration(seconds: 1));
          expect(
            container().read(groupReadStatusProvider),
            GroupReadStatus.settled,
          );
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          bool read(NostrEvent e) => isInboxEventRead(
            FeedItem(
              id: e.id,
              kind: e.kind,
              pubkey: e.pubkey,
              content: e.content,
              createdAt: e.createdAt,
              channelId: _elsewhere,
              channelName: '',
              tags: e.tags,
              category: 'mention',
            ),
            markerOf: container().read(readStateProvider).effectiveTimestamp,
          );
          expect(read(a), isTrue);
          expect(read(group), isFalse);
          expect(read(b), isFalse);
        case 'no-channel row':
          await open();
          // A note that mentions the phone, in no channel, while the group
          // read is pending: a swipe marks it done, as no marker can reach
          // past anything from it.
          final note = app.relay.sign(
            kind: 1,
            content: 'a note for you',
            createdAt: tick(),
            author: avery,
            tags: [
              ['p', app.relay.pubkey],
            ],
          );
          app.relay.deliver(note);
          await app.settle(const Duration(seconds: 1));
          Finder row(bool read) => find.ancestor(
            of: find.byKey(ValueKey('inbox-row-${note.id}')),
            matching: find.byWidgetPredicate(
              (widget) => widget is InboxReadSwipe && widget.isRead == read,
            ),
          );
          await tester.drag(row(false).first, const Offset(-600, 0));
          await app.settle(const Duration(seconds: 1));
          expect(row(true), findsWidgets);
          expect(row(false), findsNothing);
        case 'stale row':
          await open();
          // A thread in a channel the phone is not in, so its rows are
          // Activity's own, not Home's attention rows (which check what they
          // lack themselves): `@eng`, then a direct reply. The reply's row
          // shows first; `@eng` arrives while its menu is open.
          final root = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'release thread',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _elsewhere],
            ],
          );
          List<List<String>> reply() => [
            ['h', _elsewhere],
            ['e', root.id, '', 'root'],
            ['e', root.id, '', 'reply'],
          ];
          final eng = app.relay.sign(
            kind: EventKind.streamMessage,
            content: '@eng sign off?',
            createdAt: tick(),
            author: avery,
            tags: [
              ...reply(),
              ['g', _eng],
            ],
          );
          final direct = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'and you, please',
            createdAt: tick(),
            author: avery,
            tags: [
              ...reply(),
              ['p', app.relay.pubkey],
            ],
          );
          app.relay
            ..deliver(root)
            ..deliver(direct);
          await app.settle(const Duration(seconds: 1));
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${direct.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          app.relay.deliver(eng);
          // The group read lands, and is current, before the tap.
          await app.settle(const Duration(seconds: 1));
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          expect(
            isInboxEventRead(
              FeedItem(
                id: eng.id,
                kind: eng.kind,
                pubkey: eng.pubkey,
                content: eng.content,
                createdAt: eng.createdAt,
                channelId: _elsewhere,
                channelName: '',
                tags: eng.tags,
                category: 'mention',
              ),
              markerOf: container().read(readStateProvider).effectiveTimestamp,
            ),
            isFalse,
          );
      }
      await app.quit();
    });
  }
}
