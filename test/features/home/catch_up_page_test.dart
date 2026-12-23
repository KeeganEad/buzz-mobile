import '../../shared/relay/buzz_v1/recorded_marks.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_api.dart' show ReadIntent;
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui show Tristate;

import 'package:duo_kit/duo_kit.dart';
import 'package:flutter_hooks/flutter_hooks.dart' show HookBuilder;
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:buzz/shared/widgets/unread_exit.dart';
import 'package:buzz/shared/widgets/profile_workspace.dart';
import 'package:buzz/shared/widgets/native_profile_sheet.dart';

import 'package:buzz/features/channels/channel_timeline_projection.dart';
import 'package:buzz/main.dart' show buildRootProviderScope;
import 'package:buzz/shared/channels/channel_list_snapshot.dart';
import 'package:buzz/shared/home/home_feed_snapshot_storage.dart';
import 'package:buzz/shared/relay/channel_window.dart';
import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart';
import 'package:buzz/shared/widgets/skeleton.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz/features/forum/forum_models.dart';
import 'package:buzz/features/forum/forum_provider.dart';
import 'package:buzz/features/forum/forum_thread_page.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/features/home/messages_navigation_bar.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/reaction_row.dart';
import 'package:buzz/features/channels/message_footer_layout.dart';
import 'package:buzz/features/channels/message_mention_pill.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:buzz/shared/emoji/emoji_picker.dart';
import 'package:buzz/shared/theme/profile_contrast.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/features/activity/inbox_item.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/shared/widgets/message_author_meta.dart';
import 'package:buzz/features/channels/compose_bar.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/shared/read_state/observed_unread_event.dart';
import 'package:buzz/features/home/catch_up_page.dart';
import 'package:buzz/features/home/catch_up_feed.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/widgets/android_expanding_menu_button.dart';
import 'package:buzz/shared/widgets/avatar_image.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/flapping_bee.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/open_conversation.dart';
import 'package:buzz/features/channels/thread_detail_page.dart';
import 'package:buzz/features/channels/channel_messages_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/message_link_finders.dart';

part 'catch_up_page_review_cases.dart';
part 'catch_up_page_fixtures.dart';
part 'catch_up_wes_cases.dart';
part 'catch_up_thread_loop_cases.dart';

const author =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const root = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

const nestedParentId =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

class _ConnectingRelay extends RelaySessionNotifier {
  @override
  SessionState build() => const SessionState(status: SessionStatus.connecting);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async => [];
}

class _Profiles extends UserCacheNotifier {
  void rename(String key, String name) {
    state = {...state, key: UserProfile(pubkey: key, displayName: name)};
  }

  @override
  Map<String, UserProfile> build() => {
    author: const UserProfile(pubkey: author, displayName: 'Honey'),
    'alexandra': const UserProfile(
      pubkey: 'alexandra',
      displayName: 'Alexandra Rivera',
    ),
    'long-byline': const UserProfile(
      pubkey: 'long-byline',
      displayName:
          'A very long display name that reaches the opposite side of the thread card',
    ),
  };

  @override
  void requestLinked(Iterable<String> pubkeys) {}
}

List<InboxItem> inboxRows(String mentionBody) => buildInboxItems([
  for (final mention in [true, false])
    FeedItem(
      id: mention ? 'mention' : 'reply',
      kind: 9,
      pubkey: mention ? author : 'reply-author',
      content: mention ? mentionBody : 'Keep the wide shot.',
      createdAt: mention ? 99 : 100,
      channelId: 'mobile',
      channelName: 'mobile',
      tags: [
        if (!mention) ['e', root, '', 'reply'],
        if (mention && mentionBody.contains('@Honey')) ['p', author],
      ],
      category: mention ? 'mention' : 'activity',
    ),
]);

Future<void> _openHome(
  WidgetTester tester, {
  ConversationPaneController? pane,
  RecordedMarks? direct,
  _Reactions? reactions,
  _ReactionRelay? relay,
  bool hasExistingReaction = true,
  bool dark = false,
  bool settle = true,
  bool? historyReady = true,
  SharedPreferences? existingPrefs,
  HomeFeedSnapshotStorage? homeSnapshots,
  String? relayUrl,
  ReadStateNotifier Function()? reads,
  bool restoreChannels = false,
  ValueNotifier<bool>? liveReady,
  ValueNotifier<bool>? liveIncomplete,
  bool completeWindow = true,
  ValueNotifier<int>? liveCount,
  ValueNotifier<List<CatchUpEntry>>? liveFeed,
  Widget page = const CatchUpPage(),
  bool extraChannel = false,
  bool forum = false,
  bool includeDm = false,
  int dmPeers = 1,
  Future<HomeFeedResponse> Function()? activityLoad,
  bool useLiveRows = false,
  List<InboxItem>? observedRows,
  List<InboxItem>? inbox,
  ValueNotifier<List<InboxItem>>? liveInbox,
  List<NostrEvent> history = const [],
  List<NostrEvent>? timeline,
  String viewer = 'reader',
  String openerBody = 'Which shot should we keep?',
  String mentionBody = 'Which frame?',
  int openerKind = 9,
  bool relayParents = false,
  List<CatchUpReactionTarget>? auxLoads,
  bool iosMetricsHost = false,
  ChannelWindowThreadSummary? cachedSummary,
}) async {
  final rows = [
    ...?inbox,
    if (inbox == null) ...inboxRows(mentionBody),
    if (includeDm)
      ...buildInboxItems([
        for (final threaded in [false, true])
          FeedItem(
            id: threaded ? 'dm-reply' : 'DM',
            kind: 9,
            pubkey: author,
            content: threaded ? 'Here is my reply' : 'Update in DM',
            createdAt: threaded ? 110 : 100,
            channelId: 'DM',
            channelName: 'DM',
            tags: [
              if (threaded) ['e', root, '', 'reply'],
            ],
            category: threaded ? 'mention' : 'activity',
          ),
      ]),
  ];
  List<InboxItem> readInbox(Ref ref) {
    if (liveInbox == null) return rows;
    liveInbox.addListener(ref.invalidateSelf);
    ref.onDispose(() => liveInbox.removeListener(ref.invalidateSelf));
    return liveInbox.value;
  }

  if (existingPrefs == null) SharedPreferences.setMockInitialValues({});
  final prefs = existingPrefs ?? await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        if (reactions != null)
          channelActionsProvider.overrideWithValue(reactions),
        if (relay != null) relaySessionProvider.overrideWith(() => relay),
        if (relay == null && liveReady != null)
          relaySessionProvider.overrideWith(_ConnectingRelay.new),
        if (relay != null)
          homeAuxObserverProvider.overrideWithValue(relay.observe),
        if (!relayParents)
          catchUpReactionHistoryProvider.overrideWith((ref, channelId) async {
            auxLoads?.add(channelId);
            return [
              ...history,
              if (reactions != null)
                for (final target in ['Walkthrough prep', 'earlier'])
                  for (final (emoji, sender) in [
                    if (hasExistingReaction) ('🌱', author),
                    if (reactions.target == target) ('👍', viewer),
                  ])
                    NostrEvent(
                      id: 'reaction-$target-$sender',
                      pubkey: sender,
                      createdAt: 110,
                      kind: EventKind.reaction,
                      tags: [
                        ['e', target],
                      ],
                      content: emoji,
                      sig: '',
                    ),
            ];
          }),
        if (forum)
          forumThreadProvider((
            channelId: 'mobile',
            eventId: root,
          )).overrideWith(
            (ref) async => const ForumThreadResponse(
              post: ForumPost(
                eventId: root,
                pubkey: author,
                content: 'Forum opener',
                kind: EventKind.forumPost,
                createdAt: 50,
                channelId: 'mobile',
                tags: [],
              ),
              replies: [],
              totalReplies: 0,
            ),
          ),
        if (timeline != null)
          channelMessagesProvider(
            'mobile',
          ).overrideWith(() => _LoadedTimeline('mobile', timeline)),
        authProvider.overrideWithBuild(
          (ref, notifier) async =>
              const AuthState(status: AuthStatus.authenticated),
        ),
        myPubkeyProvider.overrideWithValue(viewer),
        if (relayUrl != null)
          relayConfigProvider.overrideWithBuild(
            (ref, notifier) => RelayConfig(baseUrl: relayUrl),
          ),
        if (liveFeed != null)
          catchUpFeedProvider.overrideWith((ref) {
            liveFeed.addListener(ref.invalidateSelf);
            ref.onDispose(() => liveFeed.removeListener(ref.invalidateSelf));
            return liveFeed.value;
          }),
        if (liveCount != null)
          catchUpCountProvider.overrideWith((ref) {
            liveCount.addListener(ref.invalidateSelf);
            ref.onDispose(() => liveCount.removeListener(ref.invalidateSelf));
            return liveCount.value;
          }),
        if (historyReady != null)
          catchUpCountReadyProvider.overrideWith((ref) {
            if (liveReady == null) return historyReady;
            liveReady.addListener(ref.invalidateSelf);
            ref.onDispose(() => liveReady.removeListener(ref.invalidateSelf));
            return liveReady.value;
          }),
        if (liveIncomplete != null)
          catchUpIncompleteProvider.overrideWith((ref) {
            liveIncomplete.addListener(ref.invalidateSelf);
            ref.onDispose(
              () => liveIncomplete.removeListener(ref.invalidateSelf),
            );
            return liveIncomplete.value;
          })
        else if (liveReady != null)
          catchUpIncompleteProvider.overrideWithValue(false)
        else if (historyReady == false && !completeWindow)
          catchUpIncompleteProvider.overrideWithValue(true),
        ...buildRootProviderScope(
          prefs: prefs,
          homeFeedSnapshots: homeSnapshots,
          child: page,
        ).overrides,
        if (direct != null) buzzV1ActivityProvider.overrideWith(() => direct),
        if (cachedSummary != null)
          channelThreadSummariesProvider((
            channelId: 'mobile',
            personal: false,
          )).overrideWithBuild((ref, notifier) => {root: cachedSummary}),
        if (!relayParents)
          catchUpParentProvider.overrideWith(
            (ref, target) async => NostrEvent(
              id: target.messageId,
              pubkey: target.messageId == nestedParentId ? author : 'reader',
              createdAt: 50,
              kind: openerKind,
              tags: [
                ['h', target.channelId],
              ],
              content: target.messageId == nestedParentId
                  ? 'The wide one?'
                  : openerBody,
              sig: '',
            ),
          ),

        if (!restoreChannels)
          channelsProvider.overrideWith(
            () => _Channels(
              extraChannel: extraChannel,
              forum: forum,
              includeDm: includeDm,
              dmPeers: dmPeers,
              completeWindow: completeWindow,
            ),
          ),
        readStateProvider.overrideWith(reads ?? _Reads.new),
        userCacheProvider.overrideWith(_Profiles.new),
        if (activityLoad != null)
          activityProvider.overrideWithBuild((ref, notifier) {
            ref.watch(relayConfigProvider);
            return activityLoad();
          }),
        if (!useLiveRows)
          observedInboxItemsProvider.overrideWith(
            observedRows == null ? readInbox : (_) => observedRows,
          ),
        if (!useLiveRows) inboxItemsProvider.overrideWith(readInbox),
      ],
      child: MaterialApp(
        theme: dark ? AppTheme.dark() : AppTheme.light(),
        builder: (context, child) => ProfileWorkspace(
          child: iosMetricsHost
              ? IosNavigationMetricsHost(child: child!)
              : child!,
        ),
        home: pane == null
            ? page
            : ConversationPaneScope(
                controller: pane,
                child: const CatchUpPage(),
              ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

Future<void> _scrollToCard(WidgetTester tester, String section) async {
  final feed = ProviderScope.containerOf(
    tester.element(find.byType(CatchUpPage)),
    listen: false,
  ).read(catchUpFeedProvider);
  final card = find.byKey(
    ValueKey(feed.firstWhere((entry) => entry.section == section).id),
  );
  if (card.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      card,
      280,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await Scrollable.ensureVisible(tester.element(card), alignment: .12);
}

final _previewLayout = find.byWidgetPredicate(
  (widget) => widget.runtimeType.toString() == '_PreviewLayout',
);

void main() {
  testWidgets(
    'partial history waits for read sync before publishing the badge',
    (tester) async {
      for (final alreadyRead in [true, false]) {
        const prior = {'Walkthrough prep': 100, 'msg:reply': 100};
        final reads = _Reads(
          initial: const ReadStateState(
            isReady: false,
            pubkey: 'reader',
            contexts: prior,
            version: 0,
          ),
        );
        await _openHome(
          tester,
          reads: () => reads,
          historyReady: false,
          page: Consumer(
            builder: (context, ref, _) =>
                Text('Badge ${ref.watch(attentionBadgeProvider)}'),
          ),
        );
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(Text)),
        );
        expect(scope.read(catchUpCountProvider), 1);
        expect(find.text('Badge null'), findsOneWidget);
        // Initialization timed out. The first remote snapshot is still pending.
        reads.apply(
          const ReadStateState(
            isReady: true,
            loadPending: true,
            pubkey: 'reader',
            contexts: prior,
            version: 1,
          ),
        );
        await tester.pumpAndSettle();
        expect(scope.read(attentionBadgeProvider), isNull);
        reads.apply(
          ReadStateState(
            isReady: true,
            pubkey: 'reader',
            contexts: {...prior, if (alreadyRead) 'msg:mention': 99},
            version: 2,
          ),
        );
        await tester.pumpAndSettle();
        expect(scope.read(catchUpCountProvider), alreadyRead ? 0 : 1);
        expect(
          find.text(alreadyRead ? 'Badge null' : 'Badge 1'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  final manualDm = Channel(
    id: 'manual-dm',
    name: 'DM',
    channelType: 'dm',
    visibility: 'private',
    description: '',
    createdBy: author,
    createdAt: DateTime(2026),
    memberCount: 2,
    isMember: true,
  );

  testWidgets(
    'All Activity keeps manual and Solo rows during refresh and partial history',
    (tester) async {
      final ready = ValueNotifier(true);
      addTearDown(ready.dispose);
      final pending = Completer<HomeFeedResponse>();
      HomeFeedResponse feed(bool complete) => HomeFeedResponse(
        mentions: [],
        needsAction: [],
        activity: [],
        agentActivity: [],
        complete: complete,
      );
      var refresh = false;
      await _openHome(
        tester,
        inbox: const [],
        liveReady: ready,
        reads: () => _Reads(
          initial: const ReadStateState(
            isReady: true,
            pubkey: 'reader',
            contexts: {},
            version: 0,
            forcedUnreadContexts: {'manual-dm': 'manual-dm'},
          ),
        ),
        activityLoad: () async => refresh ? pending.future : feed(true),
        page: ActivityPage(
          attentionGroups: attentionGroupsProvider,
          manualChannels: manualInboxChannelsProvider,
        ),
      );
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(ActivityPage)),
      );
      final directory = scope.read(channelsProvider.notifier) as _Channels;
      directory.loaded([
        ...scope.read(channelsProvider).requireValue,
        manualDm,
      ]);
      await tester.pumpAndSettle();
      await scope.read(authProvider.future);
      void checkRows() {
        expect(scope.read(attentionBadgeProvider), 2);
        expect(find.text('Marked unread'), findsOneWidget);
        expect(
          find.textContaining('Update in Walkthrough prep'),
          findsOneWidget,
        );
      }

      checkRows();
      ready.value = false;
      refresh = true;
      scope.invalidate(activityProvider);
      await tester.pump();
      expect(scope.read(activityProvider).isRefreshing, isTrue);
      checkRows();
      pending.complete(feed(false));
      await tester.pumpAndSettle();
      expect(scope.read(activityProvider).requireValue.complete, isFalse);
      checkRows();

      // A partial view may only mark the messages it actually shows.
      await tester.drag(
        find.byKey(const ValueKey('inbox-row-Walkthrough prep')),
        const Offset(-600, 0),
      );
      await tester.pumpAndSettle();
      expect(scope.read(readStateProvider).contexts, {
        'msg:earlier': 90,
        'msg:Walkthrough prep': 100,
      });
    },
  );

  for (final refreshing in [true, false]) {
    testWidgets(
      'one read per conversation during ${refreshing ? 'refresh' : 'partial Activity'}',
      (tester) async {
        final messages = [
          for (final thread in [false, true])
            for (var i = 0; i < 900; i++)
              FeedItem(
                id: '${thread ? 'reply' : 'dm'}-$i',
                kind: 9,
                pubkey: author,
                content: 'Message $i',
                createdAt: 2000 - i,
                channelId: thread ? 'mobile' : manualDm.id,
                channelName: '',
                tags: thread
                    ? const [
                        ['e', root, '', 'reply'],
                      ]
                    : const [],
                category: 'activity',
              ),
        ];
        HomeFeedResponse feed(bool complete) => HomeFeedResponse(
          mentions: [],
          needsAction: [],
          activity: messages,
          agentActivity: [],
          complete: complete,
        );
        final pending = Completer<HomeFeedResponse>();
        var reload = false;
        await _openHome(
          tester,
          historyReady: null,
          relay: _ReactionRelay(),
          useLiveRows: true,
          reads: () => _Reads(
            initial: const ReadStateState(
              isReady: true,
              pubkey: 'reader',
              contexts: {},
              version: 0,
              forcedUnreadContexts: {'manual-dm': 'manual-dm'},
            ),
          ),
          activityLoad: () async => reload ? pending.future : feed(true),
          page: ActivityPage(
            attentionGroups: attentionGroupsProvider,
            manualChannels: manualInboxChannelsProvider,
          ),
        );
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(ActivityPage)),
        );
        final directory = scope.read(channelsProvider.notifier) as _Channels;
        final ready = scope.listen(catchUpCountReadyProvider, (_, _) {});
        addTearDown(ready.close);
        directory.loaded([
          ...scope.read(channelsProvider).requireValue,
          manualDm,
        ]);
        await tester.pumpAndSettle();
        expect(scope.read(catchUpCountReadyProvider), isTrue);
        reload = true;
        scope.invalidate(activityProvider);
        if (!refreshing) pending.complete(feed(false));
        await tester.pumpAndSettle();
        expect(scope.read(activityProvider).isRefreshing, refreshing);
        expect(scope.read(activityProvider).requireValue.complete, refreshing);
        expect(scope.read(catchUpCountReadyProvider), isFalse);
        for (final id in ['dm-0', 'reply-0']) {
          await tester.drag(
            find.byKey(ValueKey('inbox-row-$id')),
            const Offset(-600, 0),
          );
          await tester.pumpAndSettle();
        }
        final markers = scope.read(readStateProvider).contexts;
        expect(markers.length, 2);
        expect(markers, {manualDm.id: 2000, threadContextKey(root): 2000});
        if (refreshing) pending.complete(feed(true));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets(
    'DM changes retain approvals and group only addressed posts after hiding',
    (tester) async {
      NostrEvent event(String id, {bool addressed = false}) => NostrEvent(
        id: id,
        kind: id == 'approval' ? 46010 : 9,
        pubkey: author,
        content: id,
        createdAt: 101,
        sig: '',
        tags: [
          if (id != 'approval') ['h', manualDm.id],
          if (addressed) ['p', 'reader'],
        ],
      );
      final approval = event('approval', addressed: true);
      final relay = _ReactionRelay()
        ..activityResponse = Future.value([approval]);
      await _openHome(
        tester,
        relay: relay,
        relayUrl: 'wss://one.example.org',
        historyReady: false,
        useLiveRows: true,
        page: Consumer(
          builder: (context, ref, _) =>
              Text('Badge ${ref.watch(attentionBadgeProvider)}'),
        ),
      );
      final scope = ProviderScope.containerOf(
        tester.element(find.text('Badge 2')),
      );
      final directory = scope.read(channelsProvider.notifier) as _Channels;
      final visible = [...scope.read(channelsProvider).requireValue, manualDm];
      for (final (hide, addressed) in [
        (false, false),
        (true, false),
        (true, true),
      ]) {
        final pending = Completer<List<NostrEvent>>();
        relay.activityResponse = pending.future;
        directory.hiddenDmIds = const {};
        directory.loaded(visible);
        await tester.pump();
        expect(scope.read(activityProvider).isLoading, isTrue);
        expect(scope.read(attentionBadgeProvider), 2);
        expect(scope.read(catchUpCountProvider), 2);
        pending.complete([
          approval,
          event('plain-1'),
          event('plain-2'),
          if (addressed) event('mention-1', addressed: true),
          if (addressed) event('mention-2', addressed: true),
        ]);
        await tester.pumpAndSettle();
        expect(scope.read(attentionBadgeProvider), 3);

        final hidden = Completer<List<NostrEvent>>();
        relay.activityResponse = hidden.future;

        directory.hiddenDmIds = hide ? {manualDm.id} : const {};
        directory.loaded(visible.where((c) => !c.isDm).toList());
        await tester.pump();
        expect(scope.read(activityProvider).isRefreshing, isTrue);
        expect(scope.read(attentionBadgeProvider), addressed ? 3 : 2);
        final dm = scope
            .read(inboxItemsProvider)
            .where((row) => row.item.channelId == manualDm.id);
        if (addressed) {
          expect(
            dm.single.groupItems.map((e) => e.id),
            unorderedEquals(['mention-1', 'mention-2']),
          );
        } else if (hide) {
          expect(dm, isEmpty);
        }
        if (addressed) {
          hidden.complete([approval]);
        } else {
          // Fall back to separate queries and leave one source incomplete.
          relay.failAgentHistory = true;
          relay.parentEvents.add(approval);
          hidden.completeError(StateError('Batch unavailable'));
        }
        await tester.pumpAndSettle();
        expect(scope.read(activityProvider).requireValue.complete, addressed);
        expect(scope.read(attentionBadgeProvider), 2);
      }

      // A second DM-list update during a relay switch must not restore the old approval.
      final next = Completer<List<NostrEvent>>();
      relay.activityResponse = next.future;
      scope
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'wss://two.example.org');
      await tester.pump();
      expect(scope.read(attentionBadgeProvider), 1);
      directory.hiddenDmIds = const {};
      directory.loaded(visible);
      await tester.pump();
      expect(scope.read(attentionBadgeProvider), 1);
      next.complete([]);
      await tester.pumpAndSettle();
    },
  );

  testWidgets('reconnect keeps cards and badge until a community change', (
    tester,
  ) async {
    final response = HomeFeedResponse(
      mentions: [],
      needsAction: [],
      activity: [],
      agentActivity: [],
    );
    final pending = Completer<HomeFeedResponse>();
    var reload = false;
    await _openHome(
      tester,
      relayUrl: 'wss://one.example.org',
      historyReady: false,
      activityLoad: () async => reload ? pending.future : response,
      observedRows: const [],
      page: Consumer(
        builder: (context, ref, _) =>
            Text('Badge ${ref.watch(attentionBadgeProvider)}'),
      ),
    );
    final scope = ProviderScope.containerOf(
      tester.element(find.text('Badge 3')),
    );
    final directory = scope.read(channelsProvider.notifier) as _Channels;
    final channels = scope.read(channelsProvider).requireValue;
    final cards = scope.listen(catchUpFeedProvider, (_, _) {});
    addTearDown(cards.close);
    final before = cards.read().map((entry) => entry.id).toList();
    expect(before, hasLength(3));

    // Reconnecting refreshes Activity without changing the relay.
    reload = true;
    scope.invalidate(activityProvider);
    await tester.pump();
    expect(scope.read(activityProvider).isRefreshing, isTrue);
    expect(scope.read(attentionBadgeProvider), 3);
    expect(scope.read(catchUpCountProvider), 3);
    expect(cards.read().map((entry) => entry.id), before);

    directory.reload();
    await tester.pump();
    expect(scope.read(attentionBadgeProvider), isNull);
    scope
        .read(relayConfigProvider.notifier)
        .update(baseUrl: 'wss://two.example.org');
    directory.loaded(channels);
    await tester.pump();
    expect(scope.read(activityProvider).isReloading, isTrue);
    expect(scope.read(attentionBadgeProvider), 1);
    expect(scope.read(catchUpCountProvider), 1);
    expect(cards.read().single.section, 'Solo');
    pending.complete(response);
    await tester.pumpAndSettle();
    expect(scope.read(attentionBadgeProvider), 3);
  });

  testWidgets(
    'partial counts publish all known updates and defer only the clear',
    (tester) async {
      final count = ValueNotifier(4);
      final ready = ValueNotifier(false);
      addTearDown(count.dispose);
      addTearDown(ready.dispose);
      await _openHome(
        tester,
        liveCount: count,
        liveReady: ready,
        page: Consumer(
          builder: (context, ref, _) =>
              Text('Badge ${ref.watch(attentionBadgeProvider)}'),
        ),
      );
      expect(find.text('Badge 4'), findsOneWidget);
      count.value = 0;
      await tester.pumpAndSettle();
      expect(find.text('Badge null'), findsOneWidget);
      ready.value = true;
      await tester.pumpAndSettle();
      expect(find.text('Badge 0'), findsOneWidget);
    },
  );

  testWidgets('badge skips hidden DM presentation after a profile update', (
    tester,
  ) async {
    await _openHome(
      tester,
      includeDm: true,
      page: Consumer(
        builder: (context, ref, _) =>
            Text('Badge ${ref.watch(attentionBadgeProvider)}'),
      ),
    );
    final scope = ProviderScope.containerOf(
      tester.element(find.text('Badge 5')),
    );
    expect(scope.exists(catchUpFeedProvider), isFalse);
    final directory = scope.read(channelsProvider.notifier) as _Channels;
    expect(directory.dmWindowReads, 0);
    scope.invalidate(inboxItemsProvider);
    scope.invalidate(observedInboxItemsProvider);
    await tester.pumpAndSettle();
    expect(scope.read(attentionBadgeProvider), 5);
    expect(directory.dmWindowReads, 0);
    final reads = scope.read(readStateProvider.notifier) as _Reads;
    reads.markContextRead(activityContextKey('Walkthrough prep'), 100);
    expect(scope.read(attentionBadgeProvider), 4);
    final scans = directory.soloWindowReads;
    reads.markContextRead('unrelated', 101);
    scope.invalidate(observedInboxItemsProvider);
    scope.invalidate(inboxItemsProvider);
    await tester.pumpAndSettle();
    expect(scope.read(attentionBadgeProvider), 4);
    expect(directory.soloWindowReads, scans);
    directory.deliver(
      const ObservedUnreadEvent(
        id: 'fresh',
        createdAt: 102,
        rootId: null,
        highPriority: false,
        countsTowardBadge: false,
        channelCatchUp: true,
        recapEvent: NostrEvent(
          id: 'fresh',
          pubkey: author,
          createdAt: 102,
          kind: 9,
          tags: [],
          content: 'New message',
          sig: '',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(scope.read(attentionBadgeProvider), 5);
    final subscription = scope.listen(attentionGroupsProvider, (_, _) {});
    addTearDown(subscription.close);
    expect(subscription.read(), hasLength(5));
    scope.invalidate(userCacheProvider);
    await tester.pumpAndSettle();
    expect(find.text('Badge 5'), findsOneWidget);
    expect(scope.exists(catchUpFeedProvider), isFalse);
  });

  testWidgets('cached reply stays a mention without a live copy', (
    tester,
  ) async {
    await _openHome(
      tester,
      inbox: buildInboxItems([
        FeedItem(
          id: 'reply',
          kind: 9,
          pubkey: author,
          content: 'Mentioned in a reply',
          createdAt: 100,
          channelId: 'mobile',
          channelName: 'mobile',
          tags: const [
            ['e', root, '', 'reply'],
          ],
          category: 'mention',
        ),
      ]),
    );
    final scope = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
    );
    final reply = scope
        .read(catchUpFeedProvider)
        .firstWhere((e) => e.messageId == 'reply');
    final cached = ProviderContainer(
      overrides: [
        homeCachedFeedProvider.overrideWithValue([reply]),
        activityProvider.overrideWithBuild(
          (ref, notifier) => Completer<HomeFeedResponse>().future,
        ),
        observedInboxItemsProvider.overrideWithValue([]),
        catchUpCountReadyProvider.overrideWithValue(false),
        inboxItemsProvider.overrideWithValue([]),
      ],
    );
    addTearDown(cached.dispose);
    expect(reply.channelMessages, isNotEmpty);
    expect(
      cached
          .listen(attentionGroupsProvider, (_, _) {})
          .read()!
          .single
          .events
          .single
          .category,
      'mention',
    );
    await tester.pump();
  });

  _reviewRegressionTests();
  _wesRegressionTests();
  _threadLoopTests();
  testWidgets('with animations disabled, revealed cards accept taps', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final ready = ValueNotifier(false);
    addTearDown(ready.dispose);
    await tester.binding.setSurfaceSize(const Size(500, 6000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _openHome(
      tester,
      includeDm: true,
      viewer: root,
      liveReady: ready,
      settle: false,
    );
    await tester.pump();
    ready.value = true;
    await tester.pump();
    await tester.pumpAndSettle();
    // AnimatedSize asserts on a zero duration under disabled animations,
    // as it does on main.
    tester.takeException();
    expect(find.byKey(const ValueKey('source:DM')).hitTestable(), findsWidgets);
  });

  testWidgets(
    'Home counts top-level and threaded DMs once and shows their conversation layouts',
    (tester) async {
      final ready = ValueNotifier(false);
      addTearDown(ready.dispose);
      await tester.binding.setSurfaceSize(const Size(500, 6000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final direct = RecordedMarks();
      BuzzV1ActivitySwitch.debugEnabledOverride = true;
      addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
      await _openHome(
        tester,
        direct: direct,
        includeDm: true,
        viewer: root,
        liveReady: ready,
        settle: false,
      );
      await tester.pump();
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
      );
      await scope.read(authProvider.future);
      expect(scope.read(catchUpCountReadyProvider), isFalse);
      expect(scope.read(attentionBadgeProvider), 5);
      expect(scope.read(catchUpCountProvider), 5);
      expect(find.byKey(const ValueKey('source:DM')), findsNothing);
      expect(find.text('Update in DM'), findsNothing);
      expect(find.byType(SkeletonShimmer), findsNWidgets(2));
      expect(
        find.byKey(const ValueKey('Collecting your updates')),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        find.byKey(const ValueKey('Checking your mentions')),
        findsOneWidget,
      );
      expect(find.textContaining('Hey'), findsNothing);
      expect(find.text('You have'), findsNothing);
      final loader = find.byType(SkeletonShimmer).first;
      final origin = tester.getTopLeft(loader);
      ready.value = true;
      await tester.pump();
      expect(tester.getTopLeft(loader), origin);
      expect(
        find.byKey(const ValueKey('source:DM')).hitTestable(),
        findsNothing,
      );
      await tester.pump(); // First tick after the ready layout.
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(SkeletonShimmer), findsWidgets);
      expect(find.byKey(const ValueKey('source:DM')), findsOneWidget);
      final cards = tester.widget<SliverFadeTransition>(
        find.byType(SliverFadeTransition).first,
      );
      expect(cards.opacity.value, inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      expect(find.byType(SkeletonShimmer), findsNothing);
      expect(find.textContaining('Hey'), findsNothing);
      expect(find.text('You have'), findsOneWidget);
      expect(find.byKey(const ValueKey('source:DM')), findsOneWidget);
      expect(scope.read(attentionBadgeProvider), 5);
      expect(scope.read(attentionGroupsProvider), hasLength(5));
      expect(find.text('5 updates.'), findsOneWidget);
      final top = find.byKey(const ValueKey('source:DM'));
      final thread = find.byKey(const ValueKey('dm-thread:DM:$root'));
      for (final card in [top, thread]) {
        await tester.scrollUntilVisible(
          card,
          280,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          find.descendant(
            of: card,
            matching: find.text(
              card == thread ? 'Thread in DM with Honey' : 'DM with',
            ),
          ),
          findsOneWidget,
        );
      }
      final heading = find.descendant(of: top, matching: find.text('DM with'));
      final avatar = find.descendant(
        of: top,
        matching: find.byType(AvatarImage),
      );
      expect(
        find.descendant(of: top, matching: find.byType(Card)),
        findsOneWidget,
      );
      final name = find.descendant(of: top, matching: find.text('Honey'));
      expect(tester.widget<Text>(name).style?.fontWeight, FontWeight.w600);
      expect(tester.widget<Text>(name).style?.fontSize, 26);
      expect(tester.widget<Text>(heading).style?.fontWeight, FontWeight.w500);
      final bounds = tester
          .getRect(heading)
          .expandToInclude(tester.getRect(name));
      expect(bounds.center.dy, closeTo(tester.getCenter(avatar).dy, 0.5));
      final cardBounds = tester.getRect(
        find.descendant(of: top, matching: find.byType(Card)),
      );
      expect(
        tester.getTopLeft(avatar) - cardBounds.topLeft,
        const Offset(24, 24),
      );
      expect(
        tester.getTopLeft(heading).dx,
        greaterThan(tester.getTopRight(avatar).dx),
      );
      expect(tester.widget<Text>(name).maxLines, 1);
      expect(tester.widget<Text>(name).overflow, TextOverflow.ellipsis);
      expect(tester.widget<Text>(heading).style?.fontSize, 16);
      final earlier = find.descendant(
        of: top,
        matching: find.text('Earlier DM message'),
      );
      final latest = find.descendant(
        of: top,
        matching: find.text('Update in DM'),
      );
      expect(
        tester.getTopLeft(earlier).dy,
        lessThan(tester.getTopLeft(latest).dy),
      );
      expect(
        find.descendant(of: top, matching: find.byType(AvatarImage)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: top, matching: find.byType(MessageAuthorMeta)),
        findsNothing,
      );
      expect(
        find.descendant(of: thread, matching: find.text('Here is my reply')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: thread,
          matching: find.text('Which shot should we keep?'),
        ),
        findsOneWidget,
      );

      final normalHeight = tester.getSize(name).height;
      tester.platformDispatcher.textScaleFactorTestValue = 1.25;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      expect(tester.getSize(name).height, greaterThan(normalHeight));
      expect(tester.widget<Text>(name).style?.fontSize, 26);
      expect(
        tester.renderObject<RenderParagraph>(name).didExceedMaxLines,
        isFalse,
      );
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tester.pumpAndSettle();
      await tester.drag(top, const Offset(-420, 0));
      await tester.pumpAndSettle();
      expect(
        direct.marks.single.toWire(),
        ReadIntent.markThrough('DM', 'DM').toWire(),
      );
    },
  );

  testWidgets('empty Home shows the desktop meditation and caption', (
    tester,
  ) async {
    Widget home({required bool visible}) => ProviderScope(
      overrides: [
        myPubkeyProvider.overrideWithValue('reader'),
        userCacheProvider.overrideWith(_Profiles.new),
        catchUpFeedProvider.overrideWithValue(const []),
        catchUpCountProvider.overrideWithValue(0),
        catchUpCountReadyProvider.overrideWithValue(true),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        // As HomePage hides it: another tab selected in an IndexedStack.
        home: IndexedStack(
          index: visible ? 0 : 1,
          children: [
            CatchUpPage(visible: visible),
            const SizedBox(),
          ],
        ),
      ),
    );
    await tester.pumpWidget(home(visible: true));
    expect(find.text('You have'), findsNothing);
    final art = find.image(
      const AssetImage('assets/images/inbox-meditation.webp'),
    );
    expect(
      tester.getCenter(art).dy,
      closeTo(tester.getCenter(find.byType(CustomScrollView)).dy, 1),
    );
    expect(find.text('You’re all caught up.'), findsOneWidget);
    expect(
      find.text('If anything needs you, it’ll show up here.'),
      findsOneWidget,
    );
    expect(
      find.image(const AssetImage('assets/images/inbox-meditation.webp')),
      findsOneWidget,
    );
    expect(TickerMode.valuesOf(tester.element(art)).enabled, isTrue);

    // The animated art stops while another tab is showing.
    await tester.pumpWidget(home(visible: false));
    final hiddenArt = find.image(
      const AssetImage('assets/images/inbox-meditation.webp'),
      skipOffstage: false,
    );
    expect(TickerMode.valuesOf(tester.element(hiddenArt)).enabled, isFalse);
  });

  testWidgets(
    'open Duo keeps the caught-up headline inside the greeting clip',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(right: 76);
      tester.view.padding = const FakeViewPadding(right: 76);
      addTearDown(tester.view.reset);
      final feed = ValueNotifier<List<CatchUpEntry>>([]);
      final count = ValueNotifier(0);
      addTearDown(feed.dispose);
      addTearDown(count.dispose);
      await _openHome(
        tester,
        liveFeed: feed,
        liveCount: count,
        page: const CatchUpPage(fullWidth: true),
      );
      final title = find.text('You’re all caught up.');
      final introClip = find
          .ancestor(of: title, matching: find.byType(ClipRect))
          .first;
      expect(
        tester.getRect(introClip).bottom - tester.getRect(title).bottom,
        greaterThanOrEqualTo(8),
      );
      expect(
        tester.getRect(title).bottom,
        lessThan(
          tester
              .getRect(
                find.image(
                  const AssetImage('assets/images/inbox-meditation.webp'),
                ),
              )
              .top,
        ),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'Home keeps its cards and scroll when readiness drops after the reveal',
    (tester) async {
      final ready = ValueNotifier(true);
      addTearDown(ready.dispose);
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _openHome(
        tester,
        includeDm: true,
        extraChannel: true,
        viewer: root,
        liveReady: ready,
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      final position = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(CatchUpPage),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      position.jumpTo(300);
      await tester.pumpAndSettle();
      final extent = position.maxScrollExtent;

      ready.value = false;
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(SkeletonShimmer), findsNothing);
      expect(position.maxScrollExtent, extent);
      expect(position.pixels, 300);

      ready.value = true;
      await tester.pumpAndSettle();
      expect(position.pixels, 300);
    },
  );

  testWidgets(
    'pending feed cycles loading phrases until the greeting is ready',
    (tester) async {
      final ready = ValueNotifier(false);
      addTearDown(ready.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            myPubkeyProvider.overrideWithValue('reader'),
            relaySessionProvider.overrideWith(_ConnectingRelay.new),
            userCacheProvider.overrideWith(_Profiles.new),
            catchUpFeedProvider.overrideWithValue(const []),
            catchUpCountProvider.overrideWithValue(4),
            catchUpIncompleteProvider.overrideWithValue(false),
            catchUpCountReadyProvider.overrideWith((ref) {
              ready.addListener(ref.invalidateSelf);
              ref.onDispose(() => ready.removeListener(ref.invalidateSelf));
              return ready.value;
            }),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const CatchUpPage(),
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('You have'), findsNothing);
      expect(find.byType(Divider), findsNothing);
      expect(find.byType(FlappingBee), findsNothing);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        find.byKey(const ValueKey('Checking your mentions')),
        findsOneWidget,
      );
      ready.value = true;
      await tester.pump();

      expect(find.text('4 updates.'), findsNothing);
      await tester.pump();
      expect(find.text('4 updates.'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        find.byKey(const ValueKey('Checking your mentions')),
        findsOneWidget,
      );
      final reveal = tester.widget<FadeTransition>(
        find
            .ancestor(
              of: find.text('You have'),
              matching: find.byType(FadeTransition),
            )
            .first,
      );
      expect(reveal.opacity.value, inExclusiveRange(0, 1));
      await tester.pump(const Duration(milliseconds: 360));
      expect(
        find.byKey(const ValueKey('Checking your mentions')),
        findsNothing,
      );
      expect(find.text('You have'), findsOneWidget);
      expect(find.byType(FlappingBee), findsNothing);

      ready.value = false;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(seconds: 3));
      expect(find.byKey(const ValueKey('Pulling on threads')), findsOneWidget);
      expect(find.byType(FlappingBee), findsNothing);
      ready.value = true;
      await tester.pump();
      expect(find.byType(FlappingBee), findsNothing);
    },
  );

  testWidgets('live update count rolls changed digits in either direction', (
    tester,
  ) async {
    final count = ValueNotifier(12);
    await _openHome(tester, liveCount: count);
    for (final next in [13, 12]) {
      count.value = next;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final incoming = find
          .ancestor(
            of: find.text(next == 13 ? '3' : '2'),
            matching: find.byType(FractionalTranslation),
          )
          .first;
      final dy = tester.widget<FractionalTranslation>(incoming).translation.dy;
      expect(dy, next == 13 ? greaterThan(0) : lessThan(0));
      await tester.pumpAndSettle();
      expect(find.text('$next updates.'), findsOneWidget);
    }
  });

  testWidgets('A long Home card expands and collapses in place', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.binding.setSurfaceSize(const Size(500, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _openHome(
      tester,
      viewer: author,
      mentionBody: [
        'First',
        'Second',
        '[Help](mailto:help@example.org)',
        '[Info](mailto:info@example.org)',
        'Long message line',
        '[Docs](mailto:docs@example.org)',
        ...List.filled(84, 'A line that wraps when narrow'),
      ].join('\n'),
    );
    // A link below the fourth line stays out of reach until expanded.
    bool docsHidden() => find.semantics
        .byLabel('Docs')
        .evaluate()
        .single
        .getSemanticsData()
        .flagsCollection
        .isHidden;

    expect(docsHidden(), isTrue);
    final more = find.text('See more');
    expect(more, findsOneWidget);
    final card = find.byKey(const ValueKey('mention'));
    final cardElement = tester.element(card);
    final collapsedHeight = tester.getSize(card).height;
    const lines = 4 * 21.0; // Four chat lines.
    const limit = lines + 48; // Plus the button row.
    final preview = find.ancestor(of: more, matching: _previewLayout).first;
    expect(tester.getSize(preview).height, closeTo(limit, 1));
    final previewBox = tester.renderObject<RenderBox>(preview);
    // The last line fades into the card.
    expect(
      previewBox,
      paints
        ..clipRect(rect: Offset.zero & Size(previewBox.size.width, lines))
        ..rect(rect: Rect.fromLTWH(0, lines - 21, previewBox.size.width, 21)),
    );
    // Exercise both a visible link and one underneath the last-line fade.
    for (final label in ['Help', 'Info']) {
      await tester.tapAt(linkCenter(tester, label));
      await tester.pumpAndSettle();
      expect(
        find.text('mailto:${label.toLowerCase()}@example.org'),
        findsOneWidget,
      );
      Navigator.of(tester.element(find.text('Open link'))).pop();
      await tester.pumpAndSettle();
      expect(more, findsOneWidget);
    }
    final button = find.ancestor(of: more, matching: find.byType(TextButton));
    expect(tester.getSize(button).height, 48);
    expect(tester.getBottomLeft(button).dy, tester.getBottomLeft(preview).dy);
    expect(
      tester.getTopLeft(button).dy -
          tester.getTopLeft(findLinkParagraph('Help')).dy,
      closeTo(4 * 21.0, 1),
    );
    final reply = find.descendant(of: card, matching: find.text('Reply'));
    final emoji = find.descendant(
      of: card,
      matching: find.byTooltip('React with emoji'),
    );
    expect(
      tester.getTopLeft(reply).dy,
      greaterThan(tester.getBottomLeft(more).dy),
    );
    expect(
      tester.getTopLeft(emoji).dy,
      greaterThan(tester.getBottomLeft(more).dy),
    );
    await tester.ensureVisible(more);
    await tester.tap(more);
    if (defaultTargetPlatform == TargetPlatform.android) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 32));
      final mid = cardElement.size!.height;
      expect(mid, greaterThan(collapsedHeight));
      final arrow = find.byKey(const ValueKey('home-expand-arrow'));
      final rotation = tester.widget<Transform>(arrow).transform.entry(0, 0);
      expect(rotation, inExclusiveRange(-1, 1));
      await tester.tap(find.text('Show less'));
      await tester.pump();
      expect(cardElement.size!.height, closeTo(mid, .01));
      expect(
        tester.widget<Transform>(arrow).transform.entry(0, 0),
        closeTo(rotation, .001),
      );
      await tester.pumpAndSettle();
      expect(cardElement.size!.height, collapsedHeight);
      await tester.tap(more);
    }
    var overshot = false;
    var peakHeight = collapsedHeight;
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      final height = cardElement.size!.height;
      if (height > peakHeight) peakHeight = height;
      if (defaultTargetPlatform == TargetPlatform.android) {
        final arrow = tester.widget<Transform>(
          find.byKey(const ValueKey('home-expand-arrow')),
        );
        // The chevron passes half a turn when the spring overshoots.
        overshot |= arrow.transform.entry(1, 0) < 0;
        if (overshot) {
          expect(
            previewBox,
            isNot(paints..rect()),
            reason: 'The last line must stay clear as the spring settles',
          );
        }
      }
    }
    await tester.pumpAndSettle();
    expect(more, findsNothing);
    expect(cardElement.size!.height, greaterThan(collapsedHeight));
    if (defaultTargetPlatform == TargetPlatform.android) {
      expect(overshot, isTrue);
      expect(peakHeight, greaterThan(cardElement.size!.height));
      // A split pane or rotation can rewrap an already open card.
      final originalHeight = cardElement.size!.height;
      await tester.binding.setSurfaceSize(const Size(290, 1200));
      await tester.pumpAndSettle();
      expect(cardElement.size!.height, greaterThan(originalHeight));
      expect(find.text('Show less'), findsOneWidget);
      expect(
        find.descendant(
          of: find
              .ancestor(of: find.text('Show less'), matching: _previewLayout)
              .first,
          matching: find.byType(Scrollable),
        ),
        findsNothing,
      );
      await tester.binding.setSurfaceSize(const Size(500, 1200));
      await tester.pumpAndSettle();
      expect(cardElement.size!.height, closeTo(originalHeight, 1));
    } else {
      expect(find.byKey(const ValueKey('home-expand-arrow')), findsNothing);
      expect(peakHeight, cardElement.size!.height);
    }
    final less = find.text('Show less');
    expect(docsHidden(), isFalse);
    final lessButton = find.ancestor(
      of: less,
      matching: find.byType(TextButton),
    );
    expect(tester.getSize(lessButton).height, 48);
    expect(
      tester.getBottomLeft(lessButton).dy,
      tester
          .getBottomLeft(
            find.ancestor(of: less, matching: _previewLayout).first,
          )
          .dy,
    );
    await Scrollable.ensureVisible(tester.element(less), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(less);
    await tester.pumpAndSettle();
    expect(less, findsNothing);
    expect(more, findsOneWidget);
    expect(cardElement.size!.height, collapsedHeight);
    expect(tester.getSize(preview).height, closeTo(limit, 1));
    expect(docsHidden(), isTrue);
    expect(find.byType(CatchUpPage), findsOneWidget);
    semantics.dispose();
  }, variant: TargetPlatformVariant.mobile());

  // Keyboard paths around a clipped Home card: a collapsed, overflowing
  // message is out of traversal, and its button is the way in.
  const reduceMotion = FakeAccessibilityFeatures(reduceMotion: true);
  const noAnimations = FakeAccessibilityFeatures(disableAnimations: true);
  const defaults = FakeAccessibilityFeatures();
  const phone = Size(390, 844);
  const tablet = Size(820, 1180);
  ({
    String name,
    TargetPlatform platform,
    String path,
    Size size,
    List<String> body,
    FakeAccessibilityFeatures? features,
    FakeAccessibilityFeatures? turnedTo,
  })
  row(
    String name,
    TargetPlatform platform,
    String path, {
    Size size = const Size(500, 700),
    int lines = 6,
    List<String>? code,
    FakeAccessibilityFeatures? features,
    FakeAccessibilityFeatures? turnedTo,
  }) => (
    name: name,
    platform: platform,
    path: path,
    size: size,
    body: [
      ...List.filled(lines, 'Long message line'),
      '```',
      ...(code ?? ['final copied = true;']),
      '```',
    ],
    features: features,
    turnedTo: turnedTo,
  );
  for (final r in [
    row('Tab, Shift+Tab, expand and collapse', TargetPlatform.android, 'keys'),
    row(
      'Tab, Shift+Tab, expand and collapse with iOS Reduce Motion',
      TargetPlatform.iOS,
      'keys',
      features: reduceMotion,
    ),
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) ...[
      row(
        'one Tab then Enter on a phone',
        platform,
        'one tab',
        size: phone,
        lines: 45,
      ),
      row(
        'one Tab then Enter on a tablet',
        platform,
        'one tab',
        size: tablet,
        lines: 90,
      ),
    ],
    // The first frame that shows a clipped card, before any later frame
    // could rebuild it.
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) ...[
      row('keys on the first frame', platform, 'mount'),
      row('keys on the first frame after a remount', platform, 'remount'),
      row('keys on the first frame of an edit', platform, 'edit', size: tablet),
    ],
    // Its padding doesn't scale, so three code lines fit the clip at large
    // text and overflow it at the default size.
    row(
      'a text size change that clips the focused control',
      TargetPlatform.android,
      'relayout',
      lines: 0,
      code: ['line0', 'line1', 'line2'],
    ),
    row(
      'iOS Reduce Motion turned on',
      TargetPlatform.iOS,
      'motion',
      turnedTo: reduceMotion,
    ),
    row(
      'iOS Reduce Motion turned off',
      TargetPlatform.iOS,
      'motion',
      features: reduceMotion,
      turnedTo: defaults,
    ),
    row(
      'animations turned off',
      TargetPlatform.android,
      'motion',
      turnedTo: noAnimations,
    ),
    row(
      'animations turned back on',
      TargetPlatform.android,
      'motion',
      features: noAnimations,
      turnedTo: defaults,
    ),
  ]) {
    testWidgets('A clipped Home card keeps keyboard focus visible: '
        '${r.name}', (tester) async {
      if (r.features case final features?) {
        tester.platformDispatcher.accessibilityFeaturesTestValue = features;
      }
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      if (r.path == 'relayout') {
        tester.platformDispatcher.textScaleFactorTestValue = 2;
      }
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = r.size;
      addTearDown(tester.view.reset);
      final copies = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copies.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final text = r.body.join('\n');
      final live = ValueNotifier(inboxRows(text));
      addTearDown(live.dispose);
      final edited = 'c' * 64;
      final relay = _SummaryRelay(1);
      await _openHome(
        tester,
        viewer: r.path == 'edit' ? 'observer' : author,
        mentionBody: text,
        settle: r.path != 'mount',
        liveInbox: r.path == 'remount' ? live : null,
        relay: r.path == 'edit' ? relay : null,
        inbox: r.path == 'edit'
            ? buildInboxItems([
                FeedItem(
                  id: edited,
                  kind: 9,
                  pubkey: author,
                  createdAt: 99,
                  channelId: 'mobile',
                  channelName: 'mobile',
                  content: 'Original',
                  tags: [
                    ['h', 'mobile'],
                  ],
                  category: 'mention',
                ),
              ])
            : null,
        history: [
          if (r.path == 'motion')
            NostrEvent(
              id: 'reaction-mention',
              pubkey: author,
              createdAt: 110,
              kind: EventKind.reaction,
              tags: [
                ['e', 'mention'],
              ],
              content: '🌱',
              sig: '',
            ),
        ],
      );
      final card = find.byKey(ValueKey(r.path == 'edit' ? edited : 'mention'));
      final copy = find.descendant(
        of: card,
        matching: find.byTooltip('Copy code'),
      );
      final more = find.descendant(of: card, matching: find.text('See more'));
      final less = find.descendant(
        of: card,
        matching: find.ancestor(
          of: find.text('Show less'),
          matching: find.byType(TextButton),
        ),
      );
      late final position = tester
          .state<ScrollableState>(
            find.ancestor(of: card, matching: find.byType(Scrollable)).first,
          )
          .position;
      bool copyFocused() {
        final focused = FocusManager.instance.primaryFocus?.context;
        if (focused == null) return false;
        var found = false;
        focused.visitAncestorElements((element) {
          final widget = element.widget;
          found = widget is Tooltip && widget.message == 'Copy code';
          return !found;
        });
        return found;
      }

      String? tooltipFocused() => FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<Tooltip>()
          ?.message;

      Future<void> firstFrame() async {
        for (var frame = 0; copy.evaluate().isEmpty; frame++) {
          expect(frame, lessThan(20), reason: 'the card never showed');
          await tester.pump();
        }
        expect(more, findsOneWidget);
      }

      bool buttonFocused(String label) {
        final button = FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<TextButton>();
        return button != null &&
            find
                .descendant(
                  of: find.byWidget(button),
                  matching: find.text(label),
                )
                .evaluate()
                .isNotEmpty;
      }

      Future<void> shiftTab() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
        await tester.pumpAndSettle();
      }

      switch (r.path) {
        case 'keys':
          // Collapsed, Tab reaches See more without landing on Copy, and
          // Shift+Tab from it leaves the message too.
          for (var step = 0; !buttonFocused('See more'); step++) {
            expect(step, lessThan(100), reason: 'Tab never reached See more');
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            expect(copyFocused(), isFalse);
          }
          await shiftTab();
          expect(copyFocused(), isFalse);
          expect(buttonFocused('See more'), isFalse);
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
          expect(buttonFocused('See more'), isTrue);
          // Expanding keeps focus on the button and leaves the list where
          // it is.
          final offset = position.pixels;
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(more, findsNothing);
          expect(buttonFocused('Show less'), isTrue);
          expect(position.pixels, offset);
          // Expanded, Copy sits just above the button and on screen.
          await shiftTab();
          expect(copyFocused(), isTrue);
          expect(copy.hitTestable(), findsOneWidget);
          expect(
            tester.getBottomLeft(copy).dy,
            lessThanOrEqualTo(tester.getTopLeft(less).dy),
          );
          // Collapsing with a tap takes focus off the control it hides.
          await tester.tap(less);
          await tester.pumpAndSettle();
          expect(more, findsOneWidget);
          expect(copyFocused(), isFalse);
        case 'one tab':
          // The first Tab lands on See more, not on the clipped Copy, and
          // Enter expands the card before the animation could finish.
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          for (var frame = 0; frame < 9; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
          }
          expect(buttonFocused('See more'), isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(less, findsOneWidget);
        case 'relayout':
          expect(more, findsNothing);
          for (var step = 0; !copyFocused(); step++) {
            expect(step, lessThan(100), reason: 'Tab never reached Copy');
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
          }
          // Smaller text clips the message, which takes it out of traversal.
          tester.platformDispatcher.textScaleFactorTestValue = 1;
          await tester.pump();
          await tester.pump();
          expect(more, findsOneWidget);
          expect(copyFocused(), isFalse);
        case 'mount' || 'remount':
          // Keys pressed before another frame never reach the clipped Copy.
          if (r.path == 'remount') {
            live.value = [
              for (final row in inboxRows(text))
                if (row.id != 'mention') row,
            ];
            await tester.pumpAndSettle();
            expect(copy, findsNothing);
            live.value = inboxRows(text);
          }
          await firstFrame();
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.idle();
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.idle();
          expect(copyFocused(), isFalse);
        case 'edit':
          for (var step = 0; tooltipFocused() != 'React with emoji'; step++) {
            expect(step, lessThan(20), reason: 'Tab never reached React');
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pumpAndSettle();
          }
          relay.deliver(
            'mobile',
            NostrEvent(
              id: 'e' * 64,
              pubkey: author,
              createdAt: 111,
              kind: EventKind.streamMessageEdit,
              tags: [
                ['h', 'mobile'],
                ['e', edited],
              ],
              content: text,
              sig: '',
            ),
          );
          await firstFrame();
          expect(tooltipFocused(), 'React with emoji');
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.idle();
          expect(copyFocused(), isFalse);
          expect(tooltipFocused(), 'React with emoji');
        case 'motion':
          // The card stays expanded, keeps focus on its button, and the list
          // stays put when its size animation comes or goes. The reactions
          // under it stay too, with any sheet they opened.
          for (var step = 0; !buttonFocused('See more'); step++) {
            expect(step, lessThan(100), reason: 'Tab never reached See more');
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
          }
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          final offset = position.pixels;
          final reactions = tester.element(
            find.descendant(of: card, matching: find.byType(ReactionRow)),
          );
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              r.turnedTo!;
          await tester.pumpAndSettle();
          expect(less, findsOneWidget);
          expect(buttonFocused('Show less'), isTrue);
          expect(position.pixels, offset);
          expect(
            tester.element(
              find.descendant(of: card, matching: find.byType(ReactionRow)),
            ),
            same(reactions),
          );
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      if (r.path == 'edit') {
        // Enter on React opened the emoji picker.
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      }
      await tester.pumpAndSettle();
      expect(copies, isEmpty);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(r.platform));
  }

  for (final (name, features, platform) in [
    ('default motion', null, TargetPlatform.android),
    (
      'disabled animations',
      const FakeAccessibilityFeatures(disableAnimations: true),
      TargetPlatform.android,
    ),
    (
      'iOS Reduce Motion',
      const FakeAccessibilityFeatures(reduceMotion: true),
      TargetPlatform.iOS,
    ),
  ]) {
    testWidgets('A long Home card has its final height on its first frame '
        'with $name', (tester) async {
      if (features != null) {
        tester.platformDispatcher.accessibilityFeaturesTestValue = features;
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
      }
      await tester.binding.setSurfaceSize(const Size(500, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _openHome(
        tester,
        viewer: author,
        mentionBody: List.filled(6, 'Long message line').join('\n'),
        settle: false,
      );
      final card = find.byKey(const ValueKey('mention'));
      for (var frame = 0; card.evaluate().isEmpty; frame++) {
        expect(frame, lessThan(100));
        await tester.pump();
      }
      final first = tester.getSize(card).height;
      expect(find.text('See more'), findsOneWidget);
      // The button box and the card match the themed button's settled layout.
      final button = find.ancestor(
        of: find.text('See more'),
        matching: find.byType(TextButton),
      );
      final box = tester.getSize(button);
      final label = tester.getSize(find.text('See more'));
      expect(box.height, 48);
      expect(box.width, greaterThanOrEqualTo(48));
      final chevronSpace = platform == TargetPlatform.android ? 20 : 0;
      expect(
        box.width,
        moreOrLessEquals(label.width + 32 + chevronSpace, epsilon: .01),
      );
      expect(
        first,
        360,
      ); // Compact single-line mention header and even padding.
      await tester.pumpAndSettle();
      expect(tester.getSize(card).height, first);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(platform));
  }

  FeedItem threadReply(String id, String body, {String who = author}) =>
      FeedItem(
        id: id,
        kind: 9,
        pubkey: who,
        content: body,
        createdAt: 100 + int.parse(id.substring(1)),
        channelId: 'mobile',
        channelName: 'mobile',
        tags: [
          ['h', 'mobile'],
          if (who != author) ['p', author],
          ['e', root, '', 'reply'],
        ],
        category: 'activity',
      );
  Finder replyRow(String id) => find.byKey(ValueKey(('unread-reply', id)));
  Future<void> openReplies(
    WidgetTester tester,
    List<FeedItem> replies, {
    double width = 390,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 1000);
    addTearDown(tester.view.reset);
    await _openHome(
      tester,
      viewer: 'observer',
      relay: _SummaryRelay(10),
      inbox: buildInboxItems(replies),
    );
    await _scrollToCard(tester, 'Thread replies');
    await tester.pumpAndSettle();
  }

  // Dry layout and intrinsics agree with the laid-out preview around [label].
  void expectMeasuredSize(WidgetTester tester, Finder label) {
    final preview = tester.renderObject<RenderBox>(
      find.ancestor(of: label, matching: _previewLayout).first,
    );
    final constraints = preview.constraints;
    expect(preview.getDryLayout(constraints), preview.size);
    expect(
      preview.getMaxIntrinsicHeight(preview.size.width),
      closeTo(preview.size.height, .01),
    );
  }

  // Whether a label paints all of its text inside its button, wrapping only
  // when [oneLine] is false.
  void expectLabelFits(
    WidgetTester tester,
    Finder label, {
    bool oneLine = false,
  }) {
    final text = tester.renderObject<RenderParagraph>(
      find.descendant(of: label, matching: find.byType(RichText)),
    );
    final widest = oneLine
        ? text.getMaxIntrinsicWidth(double.infinity)
        : text.getMinIntrinsicWidth(double.infinity);
    expect(text.size.width, greaterThanOrEqualTo(widest - 0.01));
    // Every word lies inside the paragraph, so nothing is clipped. (A space
    // left at the end of a wrapped line may hang past it.)
    final words = RegExp(r'\S+').allMatches(text.text.toPlainText());
    for (final word in words) {
      for (final box in text.getBoxesForSelection(
        TextSelection(baseOffset: word.start, extentOffset: word.end),
      )) {
        expect(box.left, greaterThanOrEqualTo(-0.01));
        expect(box.right, lessThanOrEqualTo(text.size.width + 0.01));
        expect(box.bottom, lessThanOrEqualTo(text.size.height + 0.01));
      }
    }
    expect(
      text.size.height,
      greaterThanOrEqualTo(text.getMinIntrinsicHeight(text.size.width) - .01),
    );
    if (oneLine) {
      expect(
        text.size.height,
        closeTo(text.getMinIntrinsicHeight(double.infinity), 0.01),
      );
    }
    final button = find.ancestor(of: label, matching: find.byType(TextButton));
    final bounds = tester.getRect(button);
    final rect = tester.getRect(label);
    expect(bounds.left, lessThanOrEqualTo(rect.left + 0.01));
    expect(bounds.right, greaterThanOrEqualTo(rect.right - 0.01));
    expect(bounds.top, lessThanOrEqualTo(rect.top + 0.01));
    expect(bounds.bottom, greaterThanOrEqualTo(rect.bottom - 0.01));
    expect(bounds.width, greaterThanOrEqualTo(44));
    expectMeasuredSize(tester, label);
  }

  testWidgets('A mention in a clipped thread reply keeps its tap', (
    tester,
  ) async {
    const content = 'Attention\nPeople\n@Honey\nFinal note\nOne more';
    await openReplies(tester, [threadReply('r0', content, who: 'peer')]);
    final more = find.descendant(
      of: replyRow('r0'),
      matching: find.text('See more'),
    );
    expect(more, findsOneWidget);
    final chip = find.descendant(
      of: replyRow('r0'),
      matching: find.byType(MessageMentionPill),
    );
    await tester.tapAt(tester.getCenter(chip));
    await tester.pumpAndSettle();
    final sheet = find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == 'UserProfileSheet',
    );
    expect(sheet, findsOneWidget);
    expect(more, findsOneWidget);
    await Navigator.of(tester.element(sheet)).maybePop();
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: replyRow('r0'), matching: find.text('Show less')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('Narrow replies size the expansion label only when needed', (
    tester,
  ) async {
    await openReplies(tester, [
      threadReply('r0', '1\n2\n3\n4\n5'),
      threadReply('r1', 'i i i i i'),
    ]);
    // This reply wraps past the limit only at its minimum width.
    final box = tester.renderObject<RenderBox>(
      find.descendant(of: replyRow('r1'), matching: _previewLayout),
    );
    expect(
      box.getMinIntrinsicWidth(double.infinity),
      lessThanOrEqualTo(box.getMaxIntrinsicWidth(double.infinity)),
    );
    final more = find.descendant(
      of: replyRow('r0'),
      matching: find.text('See more'),
    );
    expectLabelFits(tester, more, oneLine: true);
  });

  for (final (name, scale, width, bold) in [
    ("iOS's largest text size", 53 / 17, 375.0, false),
    ('text scale 3 on a compact phone', 3.0, 320.0, false),
    // Text applies Bold Text after resolving its style.
    ('the default text size with Bold Text', 1.0, 390.0, true),
  ]) {
    testWidgets('Expansion labels fit at $name', (tester) async {
      await tester.runAsync(
        () => (FontLoader(
          'Inter',
        )..addFont(rootBundle.load('assets/fonts/InterVariable.ttf'))).load(),
      );
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(boldText: bold);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await openReplies(tester, [
        threadReply('r0', 'A\nB\nC\nD\nE\nF'),
      ], width: width);
      expect(tester.takeException(), isNull);
      final more = find.descendant(
        of: replyRow('r0'),
        matching: find.text('See more'),
      );
      await Scrollable.ensureVisible(tester.element(more), alignment: .5);
      await tester.pumpAndSettle();
      expectLabelFits(tester, more, oneLine: bold);
      if (bold) {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(boldText: false);
        await tester.pump();
        expect(tester.takeException(), isNull);
        expectLabelFits(tester, more, oneLine: true);
        await tester.pumpAndSettle();
      }
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final less = find.descendant(
        of: replyRow('r0'),
        matching: find.text('Show less'),
      );
      expectLabelFits(tester, less, oneLine: bold);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets('With iOS Reduce Motion, an expanded reply never overlaps the '
      'next one', (tester) async {
    final long = List.filled(10, 'Just some ordinary text').join('\n');
    await openReplies(tester, [
      threadReply('r0', long),
      threadReply('r1', 'next', who: 'peer'),
    ]);
    // iOS can change just this flag while the feed stays mounted.
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpAndSettle();
    final more = find.descendant(
      of: replyRow('r0'),
      matching: find.text('See more'),
    );
    await Scrollable.ensureVisible(tester.element(more), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(
      tester.getTopLeft(replyRow('r1')).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(find.text(long)).dy),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('mention card renders emphasis and a signed mention chip', (
    tester,
  ) async {
    await _openHome(
      tester,
      viewer: author,
      mentionBody: '**Review** with @Honey',
    );
    final card = find.byKey(const ValueKey('mention'));
    expect(card, findsOneWidget);
    final pill = tester.widget<MessageMentionPill>(
      find.byType(MessageMentionPill),
    );
    final title = find.descendant(
      of: card,
      matching: find.text(' mentioned you in'),
    );
    final channel = find.descendant(of: card, matching: find.text('#mobile'));
    expect(tester.widget<Text>(title).maxLines, 1);
    expect(tester.widget<Text>(channel).maxLines, 1);
    expect(tester.widget<Text>(title).style?.fontSize, 16);
    expect(tester.widget<Text>(title).style?.fontWeight, FontWeight.w500);
    expect(
      tester.widget<Text>(channel).style,
      tester.widget<Text>(title).style,
    );
    expect(
      tester.getBottomLeft(title).dy,
      lessThanOrEqualTo(tester.getTopLeft(channel).dy),
    );
    expect(
      find.descendant(of: card, matching: find.byType(Card)),
      findsOneWidget,
    );
    expect(pill.pubkey, author);
    expect(pill.label, 'Honey');
    final surface = tester.widget<Container>(
      find
          .descendant(of: find.byWidget(pill), matching: find.byType(Container))
          .first,
    );
    expect(
      (surface.decoration as BoxDecoration).color,
      Colors.black.withValues(alpha: 0.10),
    );
    bool hasEmphasis(InlineSpan span) {
      if (span is! TextSpan) return false;
      return (span.text == 'Review' &&
              (span.style?.fontWeight?.value ?? 0) >= 600) ||
          (span.children?.any(hasEmphasis) ?? false);
    }

    expect(
      tester
          .widgetList<RichText>(
            find.descendant(of: card, matching: find.byType(RichText)),
          )
          .any((text) => hasEmphasis(text.text)),
      isTrue,
    );
  });

  testWidgets('a card marks a name its message did not notify', (tester) async {
    // An unedited card shows the original message's tags. An edited one
    // keeps plain chips: see the live edit in _wesRegressionTests.
    await _openHome(
      tester,
      viewer: author,
      inbox: buildInboxItems([
        FeedItem(
          id: 'mention',
          kind: 9,
          pubkey: author,
          content: 'Edited ask for @Honey',
          createdAt: 99,
          channelId: 'mobile',
          channelName: 'mobile',
          tags: const [
            ['mention', author],
          ],
          category: 'mention',
        ),
      ]),
    );
    final pill = tester.widget<MessageMentionPill>(
      find.descendant(
        of: find.byKey(const ValueKey('mention')),
        matching: find.byType(MessageMentionPill),
      ),
    );
    expect(pill.pubkey, author);
    expect(pill.quiet, isTrue);
  });

  testWidgets(
    'Summary scrolls its toolbar and segments out and back together',
    (tester) async {
      await _openHome(
        tester,
        page: const CatchUpPage(
          headerActions: [Icon(Icons.search)],
          segmentControl: SizedBox(
            height: 64,
            child: Center(child: Text('Segments')),
          ),
        ),
      );
      final search = find.byIcon(Icons.search);
      final segments = find.text('Segments');
      final controller = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      final start = tester.getTopLeft(search);
      final segmentStart = tester.getTopLeft(segments);
      controller.jumpTo(24);
      await tester.pump();
      expect(tester.getTopLeft(search).dy, start.dy - 24);
      expect(tester.getTopLeft(segments).dy, segmentStart.dy - 24);
      controller.jumpTo(200);
      await tester.pump();
      expect(search.hitTestable(), findsNothing);
      expect(segments.hitTestable(), findsNothing);
      controller.jumpTo(0);
      await tester.pump();
      expect(tester.getTopLeft(search), start);
      expect(tester.getTopLeft(segments), segmentStart);
    },
  );

  testWidgets(
    'cards scroll over the greeting beneath the untitled navigation bar',
    (tester) async {
      await _openHome(tester);
      final intro = find.text('3 updates.');
      final card = find.byKey(const ValueKey('mention'));
      final viewport = find.byType(CustomScrollView);
      final top = tester.getTopLeft(viewport).dy;
      expect(top, lessThan(tester.getTopLeft(find.text('You have')).dy));
      final introTop = tester.getTopLeft(intro).dy;
      final cardTop = tester.getTopLeft(card).dy;
      final controller = tester.widget<CustomScrollView>(viewport).controller!;
      expect(find.text('Updates'), findsNothing);
      controller.jumpTo(48);
      await tester.pump();
      final fade = find
          .ancestor(of: intro, matching: find.byType(Opacity))
          .last;
      expect(tester.widget<Opacity>(fade).opacity, closeTo(.76, .001));
      expect(tester.getTopLeft(intro).dy, closeTo(introTop, 2));
      expect(tester.getTopLeft(card).dy, cardTop - 48);
      // The shorter greeting can leave the viewport before the full fade.
      controller.jumpTo(100);
      await tester.pump();
      expect(tester.widget<Opacity>(fade).opacity, .5);
      final scale = find
          .descendant(of: fade, matching: find.byType(Transform))
          .first;
      expect(
        tester.widget<Transform>(scale).transform.entry(0, 0),
        closeTo(.95, .001),
      );
      controller.jumpTo(cardTop - top);
      await tester.pump();
      expect(tester.getTopLeft(card).dy, closeTo(top, 0.1));
      expect(intro.hitTestable(), findsNothing);
      expect(find.text('Updates'), findsNothing);
      controller.jumpTo(controller.offset + 32);
      await tester.pump();
      expect(tester.getTopLeft(viewport).dy, top);
      expect(tester.getTopLeft(card).dy, closeTo(top - 32, 0.1));
      controller.jumpTo(0);
      await tester.pump();
      expect(tester.getTopLeft(intro).dy, introTop);
      expect(find.text('Updates'), findsNothing);
    },
  );

  testWidgets(
    'first live update after a scrolled feed becomes empty uses the normal layout',
    (tester) async {
      await _openHome(tester);
      final entries = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
        listen: false,
      ).read(catchUpFeedProvider);
      final feed = ValueNotifier(entries);
      final count = ValueNotifier(entries.length);
      await tester.pumpWidget(const SizedBox());
      await _openHome(tester, liveFeed: feed, liveCount: count);
      final greeting = find.text('You have');
      final initial = tester.getTopLeft(greeting);
      final controller = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      controller.jumpTo(240);
      await tester.pump();
      feed.value = [entries.first];
      count.value = 1;
      await tester.pumpAndSettle();
      feed.value = [];
      count.value = 0;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.text('1 update.'), findsOneWidget);
      final titleFade = tester.widget<FadeTransition>(
        find
            .ancestor(
              of: find.text('You’re all caught up.'),
              matching: find.byType(FadeTransition),
            )
            .first,
      );
      final artFade = tester.widget<Opacity>(
        find
            .ancestor(
              of: find.text('If anything needs you, it’ll show up here.'),
              matching: find.byType(Opacity),
            )
            .first,
      );
      expect(titleFade.opacity.value, inExclusiveRange(0, 1));
      expect(artFade.opacity, closeTo(titleFade.opacity.value, .01));
      await tester.pumpAndSettle();
      feed.value = [entries.first];
      count.value = 1;
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(greeting), initial);
      final summary = find.text('1 update.');
      expect(
        tester.getBottomLeft(summary).dy,
        lessThanOrEqualTo(
          tester.getTopLeft(find.byKey(ValueKey(entries.first.id))).dy,
        ),
      );
    },
  );

  testWidgets(
    'a repeat launch waits for current history before revealing a lower count',
    (tester) async {
      await _openHome(tester, viewer: root, includeDm: true);
      expect(find.byKey(const ValueKey('source:DM')), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      await tester.pumpWidget(const SizedBox());
      final ready = ValueNotifier(false);
      addTearDown(ready.dispose);
      await _openHome(
        tester,
        viewer: root,
        includeDm: true,
        existingPrefs: prefs,
        liveReady: ready,
        liveFeed: ValueNotifier(const []),
        liveCount: ValueNotifier(0),
        settle: false,
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('source:DM')), findsNothing);
      expect(find.byType(SkeletonShimmer), findsWidgets);
      ready.value = true;
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source:DM')), findsNothing);
      expect(find.text('You’re all caught up.'), findsOneWidget);
    },
  );

  testWidgets('Home restores its scoped cards and reconciles them in place', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(600, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final path = Directory.systemTemp.createTempSync('home_snapshot');
    addTearDown(() => path.deleteSync(recursive: true));
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final readiness = ValueNotifier(false);
    final incomplete = ValueNotifier(false);
    addTearDown(readiness.dispose);
    addTearDown(incomplete.dispose);
    final io = (await tester.runAsync(() async => Zone.current))!;
    const a = 'https://a.example.org';
    const b = 'https://b.example.org';
    final channels = ChannelListSnapshotStorage(prefs);
    const connectivity = EventChannel(
      'dev.fluttercommunity.plus/connectivity_status',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockStreamHandler(
      connectivity,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    addTearDown(() => messenger.setMockStreamHandler(connectivity, null));

    File fileFor(String relay, {String viewer = root}) => File(
      '${path.path}/home-feed/${HomeFeedSnapshotStorage.key(viewer, relay)}.json',
    );
    Widget homeShell() => HomePage(
      settingsPageBuilder: (_) => const SizedBox(),
      onAgents: (_) {},
      openBestieConversation: (_, _, _) async {},
    );
    Future<void> saveFirstLaunch(String relay, String body) async {
      await tester.pumpWidget(const SizedBox.shrink());
      readiness.value = false;
      final snapshots = _HomeSnapshotWrites(path, io);
      await _openHome(
        tester,
        existingPrefs: prefs,
        relayUrl: relay,
        viewer: root,
        homeSnapshots: snapshots,
        mentionBody: body,
        liveReady: readiness,
        settle: false,
      );
      expect(find.byType(SkeletonShimmer), findsWidgets);
      await tester.pump();
      expect(fileFor(relay).existsSync(), isFalse);
      readiness.value = true;
      await tester.pumpAndSettle();
      expect(find.text('3 updates.'), findsOneWidget);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
      );
      await channels.write(
        channels.capture(root, relay),
        ChannelListSnapshot(
          channels: [
            for (final channel in container.read(channelsProvider).requireValue)
              channel.toJson(),
          ],
          hiddenDmIds: {},
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() => snapshots.written);
      expect(fileFor(relay).existsSync(), isTrue);
    }

    await saveFirstLaunch(a, 'First community mention');
    await saveFirstLaunch(b, 'Second community mention');
    final bChannels = channels.read(root, b)!;
    readiness.value = false;
    final coldStorage = _HomeSnapshotWrites(path, io);
    Future<void> openSaved(
      String relay, {
      String viewer = root,
      _Reads? reads,
      bool restoreChannels = true,
      bool includeDm = false,
      _ReactionRelay? session,
      Widget page = const CatchUpPage(),
      HomeFeedSnapshotStorage? storage,
      List<CatchUpReactionTarget>? auxLoads,
      bool preload = true,
      bool relayParents = false,
    }) async {
      await tester.pumpWidget(const SizedBox.shrink());
      final snapshots = storage ?? coldStorage;
      if (preload) {
        await tester.runAsync(
          () => snapshots.load(snapshots.capture(viewer, relay)),
        );
      }
      await _openHome(
        tester,
        existingPrefs: prefs,
        relayUrl: relay,
        viewer: viewer,
        homeSnapshots: snapshots,
        restoreChannels: restoreChannels,
        includeDm: includeDm,
        reads: reads == null ? null : () => reads,
        relay:
            session ??
            _ReactionRelay(initialStatus: SessionStatus.disconnected),
        liveReady: readiness,
        liveIncomplete: incomplete,
        auxLoads: auxLoads,
        relayParents: relayParents,
        page: page,
        settle: false,
        inbox: inboxRows(
          relay == a ? 'First community mention' : 'Second community mention',
        ),
      );
    }

    await openSaved(a);
    expect(find.text('First community mention'), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);
    expect(find.text('3 updates.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    expect(
      find.text('Showing saved updates. They may be out of date.'),
      findsOneWidget,
    );
    expect(find.text('First community mention'), findsOneWidget);
    expect(find.text('Waiting for connection'), findsNothing);
    const incompleteCopy = 'Some updates couldn’t be loaded.';
    incomplete.value = true;
    await tester.pump();
    expect(find.text(incompleteCopy), findsNothing);
    incomplete.value = false;

    const staleNotice = 'Showing saved updates. They may be out of date.';
    final starting = _ReactionRelay(initialStatus: SessionStatus.disconnected);
    await openSaved(b, session: starting);
    expect(find.text('Second community mention'), findsOneWidget);
    expect(find.text('First community mention'), findsNothing);
    expect(find.byType(SkeletonShimmer), findsNothing);
    expect(find.text(staleNotice), findsNothing);
    starting.setStatus(SessionStatus.connecting);
    await tester.pump();
    expect(find.text(staleNotice), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text(staleNotice), findsOneWidget);
    final semantics = tester.ensureSemantics();
    await tester.pump();
    final noticeFlags = tester
        .getSemantics(find.text(staleNotice))
        .getSemanticsData()
        .flagsCollection;
    expect(noticeFlags.isLiveRegion, isTrue);
    expect(noticeFlags.isHeader, isFalse);
    semantics.dispose();
    starting.setStatus(SessionStatus.connecting, reconnectAttempt: 1);
    await tester.pump();
    expect(find.text(staleNotice), findsOneWidget);
    starting.setStatus(SessionStatus.connected);
    await tester.pump();
    expect(find.text(staleNotice), findsNothing);
    await openSaved(a);
    expect(find.text('First community mention'), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);

    await channels.write(channels.capture(root, b), bChannels);
    final released = Completer<void>();
    final unreadScope = _HomeSnapshotWrites(
      path,
      io,
      beforeLoad: released.future,
    );
    // Saved cards that land after the loader's first frame show and take
    // taps at once, and a reconnect moves them only for the stale notice.
    final offline = _ReactionRelay(initialStatus: SessionStatus.disconnected);
    await prefs.setBool('inbox.optionsTip.v2', true);
    await openSaved(
      b,
      storage: unreadScope,
      preload: false,
      session: offline,
      page: homeShell(),
    );
    expect(find.byType(SkeletonShimmer), findsWidgets);
    expect(find.text('First community mention'), findsNothing);
    released.complete();
    await tester.runAsync(() => unreadScope.load(unreadScope.capture(root, b)));
    await tester.pump();
    await tester.pump();
    final savedCard = find.text('Second community mention');
    final greeting = find.byKey(const ValueKey('Collecting your updates'));
    expect(savedCard.hitTestable(), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);
    expect(greeting, findsNothing);
    final restoredAt = tester.getTopLeft(savedCard).dy;
    await tester.pump(const Duration(milliseconds: 300));
    offline.setStatus(SessionStatus.connecting, reconnectAttempt: 1);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.text(staleNotice), findsOneWidget);
    expect(greeting, findsNothing);
    final noticeAt = tester.getTopLeft(savedCard).dy;
    expect(noticeAt, greaterThan(restoredAt));
    await tester.pumpAndSettle();
    expect(greeting, findsNothing);
    expect(tester.getTopLeft(savedCard).dy, noticeAt);
    await tester.tap(savedCard);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(ChannelDetailPage), findsOneWidget);
    await prefs.remove('inbox.optionsTip.v2');

    final revisedRoot = Directory('${path.path}/revised');
    final revisedCache = Directory('${revisedRoot.path}/home-feed')
      ..createSync(recursive: true);
    fileFor(
      a,
    ).copySync('${revisedCache.path}/${fileFor(a).uri.pathSegments.last}');
    final revisedStore = _HomeSnapshotWrites(revisedRoot, io);
    final deletionRelay = _SnapshotDeletionRelay();
    await openSaved(a, session: deletionRelay, storage: revisedStore);
    final aToken = revisedStore.capture(root, a);
    final originals = revisedStore.read(aToken)!;
    expect(find.text('First community mention'), findsOneWidget);
    await tester.pumpAndSettle();
    deletionRelay.deliverChannelEvent!(
      const NostrEvent(
        id: 'delete-mention',
        pubkey: author,
        kind: EventKind.deletion,
        createdAt: 101,
        tags: [
          ['e', 'mention'],
        ],
        content: '',
        sig: '',
      ),
    );
    await tester.runAsync(() => revisedStore.written);
    await tester.pumpAndSettle();
    expect(find.text('First community mention'), findsNothing);
    expect(find.text('Keep the wide shot.'), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);
    deletionRelay.deliverChannelEvent!(
      const NostrEvent(
        id: 'edit-reply',
        pubkey: author,
        kind: EventKind.streamMessageEdit,
        createdAt: 102,
        tags: [
          ['h', 'mobile'],
          ['e', 'reply'],
        ],
        content: 'New material',
        sig: '',
      ),
    );
    await tester.runAsync(() => revisedStore.written);
    await tester.pumpAndSettle();
    expect(find.text('Keep the wide shot.'), findsNothing);
    final reopenedRevisions = HomeFeedSnapshotStorage(revisedRoot);
    await openSaved(a, storage: reopenedRevisions);
    expect(find.text('First community mention'), findsNothing);
    expect(find.text('Keep the wide shot.'), findsNothing);
    expect(find.text('Update in Walkthrough prep'), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);
    await tester.runAsync(() => reopenedRevisions.write(aToken, originals));
    await openSaved(a, storage: HomeFeedSnapshotStorage(revisedRoot));
    expect(find.text('First community mention'), findsNothing);
    expect(find.text('Keep the wide shot.'), findsNothing);

    await tester.runAsync(() async {
      await reopenedRevisions.prune(aToken, {
        for (var i = 0; i < 5000; i++) i.toRadixString(16).padLeft(64, '0'),
      });
      await reopenedRevisions.write(aToken, originals);
    });
    final boundedStore = _HomeSnapshotWrites(revisedRoot, io);
    await openSaved(a, storage: boundedStore);
    expect(find.text('Update in Walkthrough prep'), findsOneWidget);
    final revisedFile = File(
      '${revisedCache.path}/${fileFor(a).uri.pathSegments.last}',
    );
    expect(jsonDecode(revisedFile.readAsStringSync())['invalidated'], [
      'mention',
      'reply',
    ]);
    await tester.runAsync(
      () => boundedStore.write(aToken, [
        originals.singleWhere((card) => card.section == 'Solo'),
      ]),
    );
    // The edit record outlives its card, so a returning card stays retired.
    expect(jsonDecode(revisedFile.readAsStringSync())['invalidated'], [
      'mention',
      'reply',
    ]);
    await tester.runAsync(() => boundedStore.write(aToken, originals));
    await openSaved(a, storage: HomeFeedSnapshotStorage(revisedRoot));
    expect(find.text('First community mention'), findsNothing);
    expect(find.text('Update in Walkthrough prep'), findsOneWidget);
    final solo = originals.singleWhere((card) => card.section == 'Solo');
    // Cards over the byte budget are dropped, but their edit records stay.
    final overflowStore = HomeFeedSnapshotStorage(revisedRoot);
    await tester.runAsync(
      () => overflowStore.write(overflowStore.capture(root, a), [
        (
          id: 'huge',
          channelId: solo.channelId,
          section: 'Solo',
          source: solo.source,
          primaryId: 'huge',
          threadId: null,
          events: [
            NostrEvent(
              id: 'huge',
              pubkey: author,
              kind: EventKind.streamMessage,
              createdAt: 1,
              tags: const [],
              content: 'x' * maxHomeFeedSnapshotBytes,
              sig: '',
            ),
          ],
          mentionIds: const {},
        ),
      ]),
    );
    var overflowed = jsonDecode(revisedFile.readAsStringSync());
    expect(overflowed['cards'], isEmpty);
    expect(overflowed['invalidated'], ['mention', 'reply']);
    // An edit to a dropped card is still recorded.
    await tester.runAsync(
      () => overflowStore.prune(overflowStore.capture(root, a), {'huge'}),
    );
    overflowed = jsonDecode(revisedFile.readAsStringSync());
    expect(overflowed['invalidated'], ['mention', 'reply', 'huge']);
    final refilled = HomeFeedSnapshotStorage(revisedRoot);
    await tester.runAsync(
      () => refilled.write(refilled.capture(root, a), originals),
    );
    await openSaved(a, storage: HomeFeedSnapshotStorage(revisedRoot));
    expect(find.text('First community mention'), findsNothing);
    expect(find.text('Update in Walkthrough prep'), findsOneWidget);
    // At the cap the oldest ids go, not the snapshot. Descending ids tell
    // insertion order from sorted order.
    // Three busy rounds stay under the byte budget but pass the id cap.
    final busy = [
      for (var i = 0; i < 4200; i++)
        NostrEvent(
          id: (4199 - i).toRadixString(16).padLeft(64, '0'),
          pubkey: '',
          kind: EventKind.streamMessage,
          createdAt: 1,
          tags: const [],
          content: '',
          sig: '',
        ),
    ];
    final cappedStore = HomeFeedSnapshotStorage(revisedRoot);
    final cappedToken = cappedStore.capture(root, a);
    await tester.runAsync(() async {
      for (var round = 0; round < 3; round++) {
        final events = busy.sublist(round * 1400, (round + 1) * 1400);
        await cappedStore.write(cappedToken, [
          solo,
          (
            id: 'busy-$round',
            channelId: solo.channelId,
            section: 'Mentions',
            source: solo.source,
            primaryId: events.first.id,
            threadId: null,
            events: events,
            mentionIds: {events.first.id},
          ),
        ]);
        await cappedStore.prune(cappedToken, {
          for (final event in events) event.id,
        });
      }
    });
    final capped = List<String>.from(
      jsonDecode(revisedFile.readAsStringSync())['invalidated'] as List,
    );
    expect(capped, hasLength(4096));
    expect(capped, isNot(contains('mention')));
    expect(capped.last, busy.last.id);
    await openSaved(a, storage: HomeFeedSnapshotStorage(revisedRoot));
    expect(find.text('Update in Walkthrough prep'), findsOneWidget);

    const opener = NostrEvent(
      id: root,
      pubkey: author,
      createdAt: 50,
      kind: EventKind.streamMessage,
      tags: [
        ['h', 'mobile'],
      ],
      content: 'Original opener text',
      sig: '',
    );
    final thread = originals.singleWhere((card) => card.id == 'thread:$root');
    final historyRoot = Directory('${path.path}/history');
    final historyStore = _HomeSnapshotWrites(historyRoot, io);
    await tester.runAsync(
      () => historyStore.write(historyStore.capture(root, a), [
        (
          id: thread.id,
          channelId: thread.channelId,
          section: 'Mentions',
          source: thread.source,
          primaryId: opener.id,
          threadId: null,
          events: [opener, ...thread.events],
          mentionIds: {opener.id},
        ),
      ]),
    );
    final historyRelay = _ReactionRelay(serveThreadWindow: true)
      ..parentEvents.add(opener);
    historyRelay.auxHistory.add(
      const NostrEvent(
        id: 'history-edit',
        pubkey: author,
        kind: EventKind.streamMessageEdit,
        createdAt: 150,
        tags: [
          ['h', 'mobile'],
          ['e', root],
        ],
        content: 'Edited while the app was closed',
        sig: '',
      ),
    );
    await openSaved(
      a,
      session: historyRelay,
      storage: historyStore,
      restoreChannels: false,
      relayParents: true,
    );
    await tester.pumpAndSettle();
    expect(find.text('Original opener text'), findsOneWidget);
    expect(
      historyRelay.queries
          .expand((filters) => filters)
          .where((filter) => filter.extensions['include_summaries'] == true),
      isEmpty,
    );
    incomplete.value = true;
    await tester.pumpAndSettle();
    await tester.runAsync(() => historyStore.written);
    expect(find.text('Edited while the app was closed'), findsOneWidget);
    expect(
      historyRelay.queries
          .expand((filters) => filters)
          .any(
            (filter) =>
                filter.kinds.contains(EventKind.streamMessageEdit) &&
                (filter.tags['#e']?.contains(root) ?? false),
          ),
      isTrue,
    );
    incomplete.value = false;
    await openSaved(a, storage: HomeFeedSnapshotStorage(historyRoot));
    expect(find.text('Original opener text'), findsNothing);
    expect(find.byType(SkeletonShimmer), findsWidgets);

    final threadRelay = _ReactionRelay(serveThreadWindow: true)
      ..parentEvents.addAll(historyRelay.parentEvents);
    await openSaved(
      a,
      session: threadRelay,
      restoreChannels: false,
      relayParents: true,
    );
    await tester.pumpAndSettle();
    expect(find.text('Keep the wide shot.'), findsOneWidget);
    expect(
      threadRelay.parents.where(
        (filter) => filter.ids?.contains(root) ?? false,
      ),
      isEmpty,
    );
    expect(
      threadRelay.queries
          .expand((filters) => filters)
          .where((filter) => filter.extensions['include_summaries'] == true),
      isEmpty,
    );
    // Take over with live results without waiting for the debounced save.
    incomplete.value = true;
    await tester.pumpAndSettle();
    expect(
      threadRelay.parents.where(
        (filter) => filter.ids?.contains(root) ?? false,
      ),
      isNotEmpty,
    );
    expect(
      threadRelay.queries
          .expand((filters) => filters)
          .where((filter) => filter.extensions['include_summaries'] == true),
      isNotEmpty,
    );
    incomplete.value = false;

    final members = channels.read(root, a)!;
    final memberToken = channels.capture(root, a);
    await channels.write(
      memberToken,
      ChannelListSnapshot(
        channels: [
          for (final channel in members.channels)
            {
              ...channel,
              if (channel['id'] == 'mobile') 'is_member': false,
              if (channel['id'] == 'Walkthrough prep')
                'archived_at': '2026-01-01T00:00:00Z',
            },
        ],
        hiddenDmIds: {},
      ),
    );
    await openSaved(a);
    expect(find.text('You’re all caught up.'), findsNothing);
    expect(find.text('First community mention'), findsNothing);
    expect(find.text('Walkthrough prep'), findsNothing);
    expect(find.byType(SkeletonShimmer), findsWidgets);
    await channels.write(memberToken, members);

    // A saved feed without a channel list cannot supply the first frame.
    await channels.remove(root, b);
    await openSaved(b);
    expect(find.byType(SkeletonShimmer), findsWidgets);
    expect(find.text('You’re all caught up.'), findsNothing);
    await channels.write(channels.capture(root, b), bChannels);

    await openSaved(a, viewer: author);
    expect(find.text('First community mention'), findsNothing);
    expect(find.byType(SkeletonShimmer), findsWidgets);

    final localReads = _Reads(
      initial: const ReadStateState(
        isReady: false,
        pubkey: root,
        contexts: {'msg:mention': 99},
        version: 0,
      ),
    );
    final auxLoads = <CatchUpReactionTarget>[];
    await openSaved(
      a,
      reads: localReads,
      restoreChannels: false,
      auxLoads: auxLoads,
    );
    await tester.pumpAndSettle();
    expect(find.text('First community mention'), findsNothing);
    expect(find.text('Keep the wide shot.'), findsOneWidget);
    expect(find.text('2 updates.'), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);
    expect(auxLoads, isEmpty);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);

    localReads.apply(
      const ReadStateState(
        isReady: true,
        pubkey: root,
        contexts: {'msg:mention': 99},
        version: 1,
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
    );
    expect(
      container.read(catchUpFeedProvider).map((entry) => entry.message),
      contains('Keep the wide shot.'),
    );
    localReads.apply(
      const ReadStateState(
        isReady: true,
        pubkey: root,
        contexts: {'msg:mention': 99, 'msg:reply': 100},
        version: 2,
      ),
    );
    readiness.value = true;
    await tester.pumpAndSettle();
    expect(find.text('Keep the wide shot.'), findsNothing);
    expect(find.text('1 update.'), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);
    expect(tester.state(find.byType(Scrollable).first), same(scroll));
    expect(auxLoads.map((target) => target.messageId), ['Walkthrough prep']);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() => coldStorage.written);

    // An empty saved feed uses the normal first-load view until live sync.
    await tester.runAsync(
      () => coldStorage.write(coldStorage.capture(root, b), []),
    );
    readiness.value = false;
    await openSaved(b);
    expect(find.text('You’re all caught up.'), findsNothing);
    expect(find.text('0 updates.'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(staleNotice), findsNothing);
    expect(find.text(incompleteCopy), findsNothing);
    expect(find.text('You’re all caught up.'), findsNothing);
    expect(find.byType(SkeletonShimmer), findsWidgets);

    final liveRelay = _ReactionRelay(initialStatus: SessionStatus.connecting);
    await openSaved(
      a,
      session: liveRelay,
      restoreChannels: false,
      includeDm: true,
    );
    await tester.pumpAndSettle();
    final live = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
    );
    final liveChannels = live.read(channelsProvider.notifier) as _Channels;
    void receiveDm(String id, int at, String message) {
      liveChannels.deliver(
        ObservedUnreadEvent(
          id: id,
          createdAt: at,
          rootId: null,
          highPriority: true,
          countsTowardBadge: true,
          recapEvent: NostrEvent(
            id: id,
            pubkey: author,
            createdAt: at,
            kind: EventKind.streamMessage,
            tags: const [
              ['h', 'DM'],
            ],
            content: message,
            sig: '',
          ),
        ),
      );
    }

    final diskBeforePartial = fileFor(a).readAsStringSync();
    liveRelay.setStatus(SessionStatus.connected);
    incomplete.value = true;
    receiveDm('partial-dm', 111, 'DM received during partial sync');
    await tester.pumpAndSettle();
    expect(find.text('DM received during partial sync'), findsOneWidget);
    expect(find.text(incompleteCopy), findsOneWidget);
    expect(find.text('You have'), findsNothing);
    expect(fileFor(a).readAsStringSync(), diskBeforePartial);

    liveRelay.setStatus(SessionStatus.reconnecting);
    await tester.pumpAndSettle();
    expect(find.text('DM received during partial sync'), findsOneWidget);
    expect(find.byType(SkeletonShimmer), findsNothing);

    liveRelay.setStatus(SessionStatus.connected);
    incomplete.value = false;
    readiness.value = true;
    await tester.pumpAndSettle();
    await tester.runAsync(() => coldStorage.written);
    readiness.value = false;
    liveRelay.setStatus(SessionStatus.reconnecting);
    receiveDm('last-live-dm', 112, 'DM from the last live batch');
    await tester.pumpAndSettle();
    expect(find.text('DM from the last live batch'), findsOneWidget);
    expect(find.text(staleNotice), findsNothing);
    expect(find.byType(SkeletonShimmer), findsNothing);

    final homeReads = _Reads(
      initial: const ReadStateState(
        isReady: true,
        pubkey: root,
        contexts: {'mobile': 110, 'Walkthrough prep': 110},
        version: 0,
      ),
    );
    await openSaved(
      b,
      reads: homeReads,
      restoreChannels: false,
      page: homeShell(),
    );
    readiness.value = true;
    await tester.pumpAndSettle();
    expect(find.text('You’re all caught up.'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() => coldStorage.written);
    final empty = fileFor(b).readAsStringSync();
    final hiddenChannels =
        ProviderScope.containerOf(
              tester.element(find.byType(HomePage)),
            ).read(channelsProvider.notifier)
            as _Channels;
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    const hiddenBody = 'Delivered while Home was hidden';
    hiddenChannels.deliver(
      const ObservedUnreadEvent(
        id: 'hidden-post',
        createdAt: 120,
        rootId: null,
        highPriority: false,
        countsTowardBadge: false,
        channelCatchUp: true,
        recapEvent: NostrEvent(
          id: 'hidden-post',
          pubkey: author,
          kind: EventKind.streamMessage,
          createdAt: 120,
          tags: [
            ['h', 'Walkthrough prep'],
          ],
          content: hiddenBody,
          sig: '',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(fileFor(b).readAsStringSync(), empty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.runAsync(() => coldStorage.written);
    await tester.pumpWidget(const SizedBox.shrink());
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(fileFor(b).readAsStringSync(), contains(hiddenBody));
    readiness.value = false;
    await openSaved(b, storage: HomeFeedSnapshotStorage(path));
    await tester.pumpAndSettle();
    expect(find.text(hiddenBody), findsOneWidget);
    expect(find.text('You’re all caught up.'), findsNothing);
    expect(find.byType(SkeletonShimmer), findsNothing);

    await tester.runAsync(() async {
      final reopened = HomeFeedSnapshotStorage(path);
      const invalid = 'https://invalid.example.org';
      const oversized = 'https://oversized.example.org';
      fileFor(invalid).writeAsStringSync('{invalid');
      fileFor(
        oversized,
      ).writeAsStringSync('x' * (maxHomeFeedSnapshotBytes + 1));
      for (final relay in [invalid, oversized]) {
        final token = reopened.capture(root, relay);
        await reopened.load(token);
        expect(reopened.read(token), isNull);
      }
      // A subsequent write completes after discarding both bad files.
      await reopened.write(
        reopened.capture(root, 'https://probe.example.org'),
        [],
      );
      expect([
        fileFor(invalid).existsSync(),
        fileFor(oversized).existsSync(),
      ], everyElement(isFalse));
    });
  });

  testWidgets(
    'badge and Summary include Activity-only rows and manual channels once',
    (tester) async {
      final reads = _Reads(
        initial: const ReadStateState(
          isReady: true,
          pubkey: 'reader',
          contexts: {},
          version: 1,
          forcedUnreadContexts: {'design': 'design', 'mobile': 'mobile'},
        ),
      );
      await _openHome(
        tester,
        includeDm: true,
        extraChannel: true,
        viewer: root,
        reads: () => reads,
        inbox: [
          ...inboxRows('Which frame?'),
          ...buildInboxItems([
            for (final kind in ['needs_action', 'agent_activity'])
              FeedItem(
                id: kind,
                kind: 43004,
                pubkey: author,
                content: kind,
                createdAt: 101,
                channelId: kind == 'needs_action' ? null : 'mobile',
                channelName: '',
                tags: const [],
                category: kind,
              ),
          ]),
        ],
      );
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
      );
      expect(scope.read(attentionBadgeProvider), 8);
      expect(scope.read(catchUpCountProvider), 8);
      expect(scope.read(manualInboxChannelsProvider).single.id, 'design');
      expect(scope.read(attentionGroupsProvider), hasLength(5));
      expect(scope.read(catchUpFeedProvider), hasLength(5));
    },
  );

  testWidgets('ordinary unread channel posts stay off Home', (tester) async {
    await _openHome(tester, extraChannel: true);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
    );
    final groups = container.read(attentionGroupsProvider)!;
    expect(groups, hasLength(3));
    final solo = groups
        .singleWhere(
          (group) => group.events.first.channelId == 'Walkthrough prep',
        )
        .events;
    expect(
      inboxTypeLabel(
        buildInboxItems(solo).single,
        channelName: solo.single.channelName,
        isDm: false,
        senderLabel: 'Scout',
      ),
      (text: 'Solo update in', channelLabel: 'Walkthrough prep'),
    );
    expect(container.read(attentionDotProvider), isTrue);
    expect(container.read(catchUpCountProvider), 3);
    expect(container.read(attentionBadgeProvider), 3);
    expect(
      container.read(catchUpFeedProvider).map((entry) => entry.section),
      unorderedEquals(['Mentions', 'Solo', 'Thread replies']),
    );
  });

  testWidgets('a new card above a scrolled feed leaves the screen still', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    FeedItem mention(int n) => FeedItem(
      id: 'mention-$n',
      kind: 9,
      pubkey: author,
      content: 'Mention number $n',
      createdAt: 100 + n,
      channelId: 'mobile',
      channelName: 'mobile',
      tags: const [],
      category: 'mention',
    );
    final live = ValueNotifier(
      buildInboxItems([for (var n = 0; n < 10; n++) mention(n)]),
    );
    addTearDown(live.dispose);
    await _openHome(tester, liveInbox: live);
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -900));
    await tester.pumpAndSettle();
    final shown = [
      for (var n = 0; n < 10; n++)
        if (find.text('Mention number $n').hitTestable().evaluate().isNotEmpty)
          find.text('Mention number $n'),
    ];
    expect(shown, isNotEmpty);
    final before = [for (final card in shown) tester.getTopLeft(card)];

    // Two arrive at once, then one more: each lands above the screen.
    for (final batch in [
      [10, 11],
      [12],
    ]) {
      live.value = buildInboxItems([
        for (final n in batch) mention(n),
        ...live.value.map((row) => row.item),
      ]);
      await tester.pump();
      expect(
        [for (final card in shown) tester.getTopLeft(card)],
        before,
        reason: 'the cards on screen do not move in the frame it arrives',
      );
      await tester.pumpAndSettle();
      expect([for (final card in shown) tester.getTopLeft(card)], before);
    }
    expect(find.text('Mention number 12'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a card swiped read and scrolled off the top leaves no gap', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    FeedItem mention(int n) => FeedItem(
      id: 'mention-$n',
      kind: 9,
      pubkey: author,
      content: 'Mention number $n',
      createdAt: 100 + n,
      channelId: 'mobile',
      channelName: 'mobile',
      tags: const [],
      category: 'mention',
    );
    final live = ValueNotifier(
      buildInboxItems([for (var n = 0; n < 10; n++) mention(n)]),
    );
    addTearDown(live.dispose);
    await _openHome(tester, liveInbox: live);
    final feed = find.byType(Scrollable).first;
    await tester.drag(feed, const Offset(0, -500));
    await tester.pumpAndSettle();
    final shown =
        [
          for (var n = 0; n < 10; n++)
            if (find
                .text('Mention number $n')
                .hitTestable()
                .evaluate()
                .isNotEmpty)
              find.text('Mention number $n'),
        ]..sort(
          (a, b) => tester.getTopLeft(a).dy.compareTo(tester.getTopLeft(b).dy),
        );
    expect(shown.length, greaterThan(1));
    final swiped = shown.first;
    final bottom = tester
        .getRect(find.ancestor(of: swiped, matching: find.byType(Card)).first)
        .bottom;

    // Swipe, then scroll the card above the screen before its slide-out ends.
    await tester.drag(swiped, const Offset(-320, 0));
    await tester.drag(feed, Offset(0, -bottom - 40));
    await tester.pump();
    final rest = [
      for (var n = 0; n < 10; n++)
        if (find.text('Mention number $n').hitTestable().evaluate().isNotEmpty)
          find.text('Mention number $n'),
    ];
    expect(rest, isNotEmpty);
    final before = [for (final card in rest) tester.getTopLeft(card)];
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        [for (final card in rest) tester.getTopLeft(card)],
        before,
        reason: 'frame $frame: the cards on screen stay where they are',
      );
    }
    await tester.pumpAndSettle();
    expect(swiped, findsNothing, reason: 'the swipe did mark the card read');
    expect(tester.takeException(), isNull);
  });

  testWidgets('scrolling back after a change above follows the finger', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    FeedItem mention(int n) => FeedItem(
      id: 'mention-$n',
      kind: 9,
      pubkey: author,
      content: 'Mention number $n${n == 9 ? '\nLine' * 19 : ''}',
      createdAt: 100 + n,
      channelId: 'mobile',
      channelName: 'mobile',
      tags: const [],
      category: 'mention',
    );
    final live = ValueNotifier(
      buildInboxItems([for (var n = 0; n < 10; n++) mention(n)]),
    );
    addTearDown(live.dispose);
    await _openHome(tester, liveInbox: live);
    final feed = find.byType(CustomScrollView).first;
    await tester.drag(feed, const Offset(0, -1450));
    await tester.pumpAndSettle();
    // A short card replaces the tall first card, so the list's estimate of
    // the cards above the screen is off until they lay out again.
    live.value = buildInboxItems([
      mention(10),
      ...live.value.map((row) => row.item),
    ]);
    await tester.pumpAndSettle();

    final screen = tester.getRect(feed);
    Map<int, double> onScreen() => {
      for (var n = 0; n <= 10; n++)
        if (find.byKey(ValueKey(('card', 'mention-$n'))).evaluate().isNotEmpty)
          n: tester.getTopLeft(find.byKey(ValueKey(('card', 'mention-$n')))).dy,
    }..removeWhere((_, y) => y < screen.top || y > screen.bottom);

    final gesture = await tester.startGesture(screen.center);
    addTearDown(gesture.removePointer);
    // Get past the touch slop before measuring.
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump(const Duration(milliseconds: 16));
    for (var step = 0; step < 12; step++) {
      final before = onScreen();
      await gesture.moveBy(const Offset(0, 40));
      await tester.pump(const Duration(milliseconds: 16));
      final after = onScreen();
      for (final MapEntry(key: n, value: y) in before.entries) {
        if (after[n] case final moved?) {
          expect(
            moved - y,
            moreOrLessEquals(40, epsilon: 0.5),
            reason: 'mention $n at step $step moves with the finger',
          );
        }
      }
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // Each case re-sorts the card across the top edge, given as offsets from
  // that card and how much newer each reply is than the next newer card.
  for (final (name, replies) in [
    ('a reply that re-sorts the top card', [(0, 5)]),
    (
      'replies that re-sort the top card and the one after it',
      [(0, 5), (-1, 4)],
    ),
    (
      'replies to the top card and cards on both sides',
      [(2, 28), (1, 27), (0, 26), (-1, 25)],
    ),
  ]) {
    testWidgets('$name does not scroll the feed', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      String rootId(int n) => n.toRadixString(16).padLeft(64, 'c');
      FeedItem reply(int n, {int? at, bool later = false}) => FeedItem(
        id: (n + (later ? 100 : 200)).toRadixString(16).padLeft(64, 'd'),
        kind: 9,
        pubkey: author,
        content: 'Thread number $n ${later ? 'continued' : 'original'}',
        createdAt: at ?? 1000 + n * 10,
        channelId: 'DM',
        channelName: 'DM',
        tags: [
          ['e', rootId(n), '', 'reply'],
        ],
        category: 'activity',
      );
      final initial = [for (var n = 0; n < 12; n++) reply(n)];
      final live = ValueNotifier(buildInboxItems(initial));
      addTearDown(live.dispose);
      await _openHome(
        tester,
        includeDm: true,
        liveInbox: live,
        viewer: root,
        relay: _ReactionRelay(),
        relayParents: true,
        page: HomePage(
          settingsPageBuilder: (_) => const SizedBox(),
          onAgents: (_) {},
          openBestieConversation: (_, _, _) async {},
        ),
      );
      final feed = find
          .descendant(
            of: find.byType(CatchUpPage),
            matching: find.byType(CustomScrollView),
          )
          .first;
      final scroll = tester.widget<CustomScrollView>(feed).controller!;
      scroll.jumpTo(1300);
      await tester.pumpAndSettle();
      final screenTop = tester.getTopLeft(feed).dy;
      Finder card(int n) =>
          find.byKey(ValueKey(('card', 'dm-thread:DM:${rootId(n)}')));
      Map<int, double> positions() => {
        for (var n = 0; n < 12; n++)
          if (card(n).evaluate().isNotEmpty) n: tester.getTopLeft(card(n)).dy,
      };
      // The card across the top edge is the last one that starts above it.
      final top =
          (positions().entries.where((e) => e.value <= screenTop).toList()
                ..sort((a, b) => a.value.compareTo(b.value)))
              .last
              .key;

      // The reply moves that card up past the next newer one. The cards around
      // it stay where they are in the feed, so the feed must not scroll after it.
      live.value = buildInboxItems([
        ...initial,
        for (final (card, newer) in replies)
          reply(top + card, at: 1000 + (top + 1) * 10 + newer, later: true),
      ]);
      await tester.pump();
      expect(scroll.offset, 1300, reason: 'the frame the reply arrives');
      final nextFrame = positions();
      await tester.pumpAndSettle();
      expect(scroll.offset, 1300, reason: 'at rest');
      expect(positions(), nextFrame);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('source view groups mentions, Solo and thread replies', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final pane = ConversationPaneController();
    final direct = RecordedMarks();
    BuzzV1ActivitySwitch.debugEnabledOverride = true;
    addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
    await _openHome(tester, pane: pane, direct: direct);
    expect(find.text('3 updates.'), findsOneWidget);
    expect(find.text('1 mention'), findsNothing);
    expect(find.text('1 Solo update'), findsNothing);
    await _scrollToCard(tester, 'Solo');
    await tester.pumpAndSettle();
    final swipe = find.byKey(const ValueKey('source:Walkthrough prep'));
    final card = find.descendant(of: swipe, matching: find.byType(Card));
    final earlier = find.descendant(
      of: card,
      matching: find.text('Earlier Walkthrough prep message'),
    );
    final latest = find.descendant(
      of: card,
      matching: find.text('Update in Walkthrough prep'),
    );
    expect(earlier, findsNothing);
    expect(latest, findsOneWidget);
    final reads = ProviderScope.containerOf(tester.element(card));
    final before = tester.getRect(card);
    final drag = await tester.startGesture(before.center);
    await drag.moveBy(const Offset(-25, 0));
    await tester.pump();
    await drag.moveBy(const Offset(-100, 0));
    await tester.pump();
    final indicator = find.descendant(
      of: swipe,
      matching: find.byType(CircularProgressIndicator),
    );
    final initialProgress = tester
        .widget<CircularProgressIndicator>(indicator)
        .value!;
    expect(initialProgress, inExclusiveRange(0, 1));

    final partial = tester.getRect(card);
    await drag.moveBy(const Offset(-90, 0));
    await tester.pump();
    expect(tester.getRect(card).left, lessThan(partial.left));
    expect(
      tester.widget<CircularProgressIndicator>(indicator).value!,
      greaterThan(initialProgress),
    );

    expect(tester.getSize(indicator), const Size.square(44));
    expect(find.text('Mark read'), findsOneWidget);
    await drag.moveBy(const Offset(-260, 0));
    await tester.pump();
    expect(tester.widget<CircularProgressIndicator>(indicator).value, 1);
    expect(
      tester.getSize(card).width,
      tester.getSize(swipe).width,
      reason: 'a card with short text still fills the feed width',
    );
    // The nearest card below must slide up into the space, not jump.
    double top(Element card) =>
        (card.renderObject! as RenderBox).localToGlobal(Offset.zero).dy;
    final below =
        find
            .byType(Card)
            .evaluate()
            .where((other) => top(other) > before.top)
            .toList()
          ..sort((a, b) => top(a).compareTo(top(b)));
    final next = below.first;
    final start = top(next);
    await drag.up();
    final tops = <double>[];
    for (var frame = 0; frame < 60 && next.mounted; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (next.mounted) tops.add(top(next));
    }
    expect(tops.last, lessThan(start));
    expect(
      tops.where((y) => y < start - 1 && y > tops.last + 1),
      isNotEmpty,
      reason: 'the space closes over several frames',
    );
    await tester.pumpAndSettle();
    expect(
      reads
          .read(readStateProvider)
          .effectiveTimestamp(activityContextKey('Walkthrough prep')),
      100,
    );
    expect(
      direct.marks,
      isEmpty,
      reason: 'The ordinary Solo recap only advances the phone marker.',
    );
    expect(reads.read(attentionBadgeProvider), 2);
    expect(reads.read(attentionGroupsProvider), hasLength(2));
    expect(pane.selectedId, isNull);
    expect(find.text('Update in mobile'), findsNothing);
    expect(find.text('Update in Walkthrough prep'), findsNothing);
  });

  for (final (message, id, channel, thread) in [
    (
      'Update in Walkthrough prep',
      'Walkthrough prep',
      'Walkthrough prep',
      null,
    ),
    ('Keep the wide shot.', 'reply', 'mobile', root),
    ('Which frame?', 'mention', 'mobile', null),
    ('Update in DM', 'DM', 'DM', null),
    ('Here is my reply', 'dm-reply', 'DM', root),
  ]) {
    for (final phone in [false, if (thread == null) true]) {
      testWidgets(
        '${phone ? "Card tap" : "Reply"} opens the conversation at $id with composer focus',
        (tester) async {
          if (phone) {
            tester.view.devicePixelRatio = 1;
            tester.view.physicalSize = const Size(390, 844);
            addTearDown(tester.view.reset);
          }
          final pane = ConversationPaneController();
          await _openHome(
            tester,
            pane: pane,
            includeDm: channel == 'DM',
            viewer: channel == 'DM' ? root : 'reader',
          );
          final card = find.ancestor(
            of: find.text(message),
            matching: find.byType(Card),
          );
          final reply = phone
              ? find.text(message)
              : find.descendant(of: card, matching: find.text('Reply'));
          await tester.scrollUntilVisible(
            reply,
            260,
            scrollable: find.byType(Scrollable).first,
          );
          await Scrollable.ensureVisible(tester.element(reply), alignment: .5);
          await tester.pumpAndSettle();
          await tester.tap(reply);
          await tester.pumpAndSettle();
          final page =
              pane.detailBuilder!(tester.element(find.byType(CatchUpPage)))
                  as ChannelDetailPage;
          expect(page.initialMessageId, id);
          expect(page.initialThreadRootId, thread);
          expect(page.channel.id, channel);
          expect(page.focusComposer, isTrue);
        },
      );
    }
  }

  for (final forum in [false, true]) {
    testWidgets(
      'Home ${forum ? 'forum reply' : 'thread'} opens with the keyboard on phones',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);
        await _openHome(
          tester,
          forum: forum,
          timeline: [
            NostrEvent(
              id: root,
              pubkey: author,
              createdAt: 50,
              kind: 9,
              tags: const [
                ['h', 'mobile'],
              ],
              content: 'Thread head',
              sig: '',
            ),
          ],
        );
        final message = find.text('Keep the wide shot.');
        await tester.scrollUntilVisible(
          message,
          260,
          scrollable: find.byType(Scrollable).first,
        );
        await Scrollable.ensureVisible(tester.element(message), alignment: .5);
        await tester.pumpAndSettle();
        expect(find.text('Reply'), findsNothing);
        await tester.tap(message);
        await tester.pumpAndSettle();
        expect(
          find.byType(forum ? ForumThreadPage : ThreadDetailPage),
          findsOneWidget,
        );
        expect(tester.testTextInput.isVisible, isTrue);
      },
      variant: TargetPlatformVariant(<TargetPlatform>{
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }

  for (final (name, size, inset) in [
    ('a tablet', const Size(1024, 768), 0.0),
    ('the unfolded Duo', const Size(951, 669), 76.0),
  ]) {
    testWidgets('a plain Home thread tap keeps the keyboard hidden on $name', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewPadding = FakeViewPadding(right: inset);
      tester.view.padding = FakeViewPadding(right: inset);
      addTearDown(tester.view.reset);
      await _openHome(
        tester,
        page: CatchUpPage(fullWidth: inset > 0),
        timeline: [
          NostrEvent(
            id: root,
            pubkey: author,
            createdAt: 50,
            kind: 9,
            tags: const [
              ['h', 'mobile'],
            ],
            content: 'Thread head',
            sig: '',
          ),
        ],
      );
      final message = find.text('Keep the wide shot.');
      await tester.scrollUntilVisible(
        message,
        260,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(message), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(message);
      await tester.pumpAndSettle();
      expect(find.byType(ThreadDetailPage), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets('Summary forum mention stays unread until the pane accepts it', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final pane = ConversationPaneController()..onOpen = (_, _) => false;
    await _openHome(tester, forum: true, pane: pane);
    final message = find.text('Which frame?');
    await tester.scrollUntilVisible(
      message,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(message), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(message);
    await tester.pumpAndSettle();
    expect(pane.selectedId, isNull);
    expect(message, findsOneWidget);
    pane.onOpen = (_, _) => true;
    await tester.tap(message);
    await tester.pumpAndSettle();
    expect(pane.selectedId, isNotNull);
    expect(find.text('Which frame?'), findsNothing);
  });

  testWidgets('Tapping a phone Summary forum card reads it', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await _openHome(tester, forum: true);
    final message = find.text('Keep the wide shot.');
    await tester.scrollUntilVisible(
      message,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(message), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(message);
    await tester.pumpAndSettle();
    final thread = find.byType(ForumThreadPage);
    expect(thread, findsOneWidget);
    await Navigator.of(tester.element(thread)).maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(CatchUpPage), findsOneWidget);
    expect(find.text('Keep the wide shot.'), findsNothing);
  });

  testWidgets('a portrait Duo thread list starts under its aligned header', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(669, 951);
    tester.view.padding = const FakeViewPadding(top: 82);
    tester.view.viewPadding = const FakeViewPadding(top: 82);
    addTearDown(tester.view.reset);
    await _openHome(
      tester,
      iosMetricsHost: true,
      timeline: [
        NostrEvent(
          id: root,
          pubkey: author,
          createdAt: 50,
          kind: 9,
          tags: const [
            ['h', 'mobile'],
          ],
          content: 'Thread head',
          sig: '',
        ),
      ],
    );
    IosNavigationMetrics.updatePortraitHeader(
      tester.element(find.byType(CatchUpPage)),
      [669, 951, 0, 20, 535, 56],
    );
    await tester.pumpAndSettle();
    final message = find.text('Keep the wide shot.');
    await tester.scrollUntilVisible(
      message,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(message), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(message);
    await tester.pumpAndSettle();
    final thread = find.byType(ThreadDetailPage);
    final list = find.byKey(const ValueKey('thread-message-list'));
    final header = find.descendant(
      of: thread,
      matching: find.byType(FrostedAppBar),
    );
    expect(
      tester.widget<ScrollablePositionedList>(list).padding!.top,
      tester.getSize(header).height,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a short DM fills the Updates column on Duo in portrait', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    await _openHome(tester, includeDm: true, viewer: root, inbox: const []);
    final card = find.ancestor(
      of: find.text('DM with'),
      matching: find.byType(Card),
    );
    final bounds = tester.getRect(card);
    final feed = tester.getRect(find.byType(CustomScrollView).first);
    expect(bounds.left, feed.left + 4);
    expect(bounds.right, feed.right - 4);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('rotating the open Duo keeps Home scrolled', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    await _openHome(
      tester,
      // Keep enough cards to scroll 150 points in both orientations.
      viewer: root,
      includeDm: true,
      timeline: const [],
      page: Builder(
        builder: (context) {
          final size = MediaQuery.sizeOf(context);
          return CatchUpPage(fullWidth: size.width > size.height);
        },
      ),
    );
    ScrollPosition position() => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(CatchUpPage),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    position().jumpTo(150);
    await tester.pumpAndSettle();
    // Portrait drops the side strip, so Home leaves the centered column.
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    expect(position().maxScrollExtent, greaterThanOrEqualTo(150));
    expect(position().pixels, 150);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  Future<void> tapDuoUpdate(WidgetTester tester, String text) async {
    final message = find.text(text);
    await tester.scrollUntilVisible(
      message,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(message), alignment: .5);
    await tester.pumpAndSettle();
    final card = find.ancestor(of: message, matching: find.byType(Card));
    expect(card, findsOneWidget);
    expect(
      tester.getSize(card).width,
      tester.getSize(find.byType(CustomScrollView).first).width - 8,
    );
    expect(
      find.descendant(of: card, matching: find.text('Reply')),
      findsNothing,
    );
    expect(
      find.descendant(of: card, matching: find.byTooltip('React with emoji')),
      findsNothing,
    );
    await tester.tap(message);
  }

  testWidgets('iPad holds an unread-only group through the opening frame', (
    tester,
  ) async {
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    final groups = Provider<List<AttentionGroup>?>((ref) {
      if (ref.watch(readStateProvider).contexts.containsKey('msg:only')) {
        return [];
      }
      return [
        (
          events: [
            const FeedItem(
              id: 'only',
              kind: 9,
              pubkey: author,
              content: 'Only in Updates',
              createdAt: 101,
              channelId: 'mobile',
              channelName: 'mobile',
              tags: [],
              category: 'mention',
            ),
          ],
          soloMarks: const <String, int>{},
        ),
      ];
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(tester.view.reset);
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    await _openHome(
      tester,
      page: AdaptiveConversationPane(
        controller: pane,
        list: ValueListenableBuilder<bool>(
          valueListenable: visible,
          builder: (_, show, _) =>
              ActivityPage(visible: show, attentionGroups: groups),
        ),
      ),
      timeline: const [],
    );
    final row = find.byKey(const ValueKey('inbox-row-only'));
    final scope = ProviderScope.containerOf(tester.element(row), listen: false);
    final before = tester.getTopLeft(row);
    await tester.tap(row);
    expect(pane.selectedId, 'only');
    scope.read(readStateProvider.notifier).markMessagesRead({'only': 101});
    await tester.pumpAndSettle();
    expect(scope.read(groups), isEmpty);
    expect(tester.getTopLeft(row), before);
    expect(
      find.byKey(const ValueKey('activity-selection-only')),
      findsOneWidget,
    );
    final reply = find.byKey(const ValueKey('inbox-row-reply'));
    final replyTop = tester.getTopLeft(reply);
    await tester.tap(reply);
    await tester.pump();
    expect(pane.selectedId, 'reply');
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.getTopLeft(row), before);
    expect(tester.getTopLeft(reply), replyTop);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(row), before);
    await tester.tap(reply);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.getTopLeft(reply), replyTop);
    await tester.pump(const Duration(milliseconds: 180));
    expect(
      tester.getTopLeft(reply).dy,
      inExclusiveRange(before.dy, replyTop.dy),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    scope
        .read(readStateProvider.notifier)
        .markContextRead(threadContextKey(root), 100);
    await tester.pumpAndSettle();
    expect(find.text('Unread'), findsOneWidget);
    visible.value = false;
    await tester.pumpAndSettle();
    visible.value = true;
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    expect(
      tester.getTopLeft(reply).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey('inbox-row-mention'))).dy,
      ),
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  testWidgets(
    'Updates keeps the last read card in place without a zero headline',
    (tester) async {
      final pane = await _openDuoInbox(tester, inbox: const []);
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
        listen: false,
      );
      final item = scope.read(homeVisibleFeedProvider).single;
      final card = find.byKey(ValueKey(('card-body', item.id)));
      final top = tester.getTopLeft(card);
      await tapDuoUpdate(tester, 'Update in Walkthrough prep');
      // A read receipt may land before the first selected frame.
      expect(pane.selectedId, item.messageId);
      scope.read(readStateProvider.notifier).markMessagesRead(item.marks);
      await tester.pumpAndSettle();
      expect(scope.read(catchUpCountProvider), 0);
      expect(scope.read(homeVisibleFeedProvider), isEmpty);
      expect(find.text('0 updates.'), findsNothing);
      expect(tester.getTopLeft(card), top);
      final height = tester.getSize(card).height;
      final title = find.text('You’re all caught up.');
      expect(title, findsNothing);
      pane.clear();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      final mid = tester.getTopLeft(title).dy;
      await tester.pump(const Duration(milliseconds: 185));
      final almost = tester.getTopLeft(title).dy;
      await tester.pumpAndSettle();
      final end = tester.getTopLeft(title).dy;
      expect(
        mid,
        closeTo(end + height * (1 - Curves.easeOutCubic.transform(1 / 3)), 2),
      );
      expect(almost, closeTo(end, 1));
      expect(card, findsNothing);
      expect(find.text('You’re all caught up.'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final (layout, reduce) in [
    for (final layout in ['phone', 'folded', 'unfolded'])
      for (final reduce in [false, true]) (layout, reduce),
  ]) {
    testWidgets(
      '$layout last Updates swipe fades into caught up (reduce motion $reduce)',
      (tester) async {
        if (reduce) {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(reduceMotion: true);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
        }
        await _openDuoInbox(tester, layout: layout, inbox: const []);
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(CatchUpPage)),
          listen: false,
        );
        final item = scope.read(homeVisibleFeedProvider).single;
        final card = find.byKey(ValueKey(('card-body', item.id)));
        final height = tester.getSize(card).height;
        await tester.drag(card, const Offset(-320, 0));
        for (var i = 0; i < 30 && scope.read(catchUpCountProvider) != 0; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        // A slow first layout must not consume the start of the slide.
        await tester.pump(const Duration(milliseconds: 80));
        expect(scope.read(catchUpCountProvider), 0);
        expect(find.text('0 updates.'), findsNothing);
        final title = find.text('You’re all caught up.');
        final start = tester.getTopLeft(title).dy;
        final feedback = find.text('Mark read');
        if (!reduce) {
          expect(feedback, findsOneWidget);
          await tester.pump(const Duration(milliseconds: 100));
          final mid = tester.getTopLeft(title).dy;
          expect(
            mid,
            closeTo(start - height * Curves.easeOutCubic.transform(1 / 3), 2),
          );
          expect(
            tester
                .widgetList<Opacity>(
                  find.ancestor(of: feedback, matching: find.byType(Opacity)),
                )
                .map((o) => o.opacity),
            contains(inExclusiveRange(0, 1)),
          );
          expect(
            tester
                .widgetList<SliverFadeTransition>(
                  find.ancestor(
                    of: title,
                    matching: find.byType(SliverFadeTransition),
                  ),
                )
                .map((o) => o.opacity.value),
            contains(inExclusiveRange(0, 1)),
          );
          await tester.pump(const Duration(milliseconds: 210));
        }
        expect(feedback, findsNothing);
        final end = tester.getTopLeft(title).dy;
        expect(end, closeTo(reduce ? start : start - height, 1));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(title).dy, end);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  testWidgets(
    'Updates holds, fades and collapses a read card after selection changes',
    (tester) async {
      final pane = await _openDuoInbox(tester);
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
        listen: false,
      );
      final entries = scope.read(homeVisibleFeedProvider);
      final first = entries.first;
      final next = entries[1];
      final last = entries[2];
      Finder slot(CatchUpEntry entry) =>
          find.byKey(ValueKey(('slot', entry.id)));
      final top = tester.getTopLeft(slot(first)).dy;
      final below = tester.getTopLeft(slot(next)).dy;
      void select(CatchUpEntry entry) =>
          pane.open(entry.messageId, (_) => Text('Open ${entry.messageId}'));
      void read(CatchUpEntry entry) {
        final reads = scope.read(readStateProvider.notifier);
        reads.markMessagesRead(entry.marks);
        if (entry.threadId case final thread?) {
          reads.markContextRead(threadContextKey(thread), entry.at);
        }
      }

      select(first);
      await tester.pumpAndSettle();
      read(first);
      await tester.pumpAndSettle();
      expect(
        scope.read(homeVisibleFeedProvider).any((e) => e.id == first.id),
        isFalse,
      );
      expect(tester.getTopLeft(slot(first)).dy, top);
      select(next);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(tester.getTopLeft(slot(next)).dy, below);
      select(first);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(slot(next)).dy, below);
      select(next);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // Tap again before the second read receipt. Each card should keep its
      // own delay, even while the first gap is closing.
      final height = tester.getSize(slot(next)).height;
      select(last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      read(next);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 230));
      expect(tester.getSize(slot(next)).height, height);
      expect(tester.getTopLeft(slot(next)).dy, inExclusiveRange(top, below));
      expect(
        tester
            .widgetList<Opacity>(
              find.descendant(of: slot(first), matching: find.byType(Opacity)),
            )
            .any((opacity) => opacity.opacity > 0 && opacity.opacity < 1),
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(slot(first), findsNothing);
      expect(tester.getSize(slot(next)).height, inExclusiveRange(0, height));
      await tester.pumpAndSettle();
      expect(slot(next), findsNothing);
      expect(tester.getTopLeft(slot(last)).dy, closeTo(top, .1));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final updates in [true, false]) {
    testWidgets(
      '${updates ? "Updates" : "Activity"} drops a deleted preview after it leaves the live feed',
      (tester) async {
        final relay = _SnapshotDeletionRelay();
        final inbox = ValueNotifier(
          inboxRows(
            'Selected preview',
          ).where((i) => updates || i.id == 'mention').toList(),
        );
        final pane = await _openDuoInbox(
          tester,
          deletionRelay: relay,
          liveInbox: inbox,
          liveCount: ValueNotifier(1),
          page: updates
              ? CatchUpPage(
                  segmentControl: const SizedBox(height: 48),
                  showAllActivity: () {},
                )
              : const ActivityPage(),
        );
        final page = find.byType(updates ? CatchUpPage : ActivityPage);
        final scope = ProviderScope.containerOf(
          tester.element(page),
          listen: false,
        );
        final preview = find.descendant(
          of: page,
          matching: find.text('Selected preview', findRichText: true),
        );
        if (updates) {
          await tapDuoUpdate(tester, 'Keep the wide shot.');
          await tester.pumpAndSettle();
          inbox.value = inbox.value.where((i) => i.id == 'mention').toList();
          await tester.pumpAndSettle();
          await tapDuoUpdate(tester, 'Selected preview');
        } else {
          await tester.tap(find.byKey(const ValueKey('inbox-row-mention')));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(pane.selectedId, 'mention');
        // An unrelated manual unread still belongs in All Activity.
        inbox.value = [];
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(preview, findsOneWidget);
        if (updates) {
          expect(scope.read(homeVisibleFeedProvider), isEmpty);
        }
        void remove(String id) => relay.deliverChannelEvent!(
          NostrEvent(
            id: 'remove-$id',
            pubkey: id == 'reply' ? 'reply-author' : author,
            kind: EventKind.deletion,
            createdAt: 102,
            tags: [
              ['h', 'mobile'],
              ['e', id],
            ],
            content: '',
            sig: '',
          ),
        );
        if (updates) {
          // Delete the exiting card and the selected card on separate frames.
          final previous = find.descendant(
            of: page,
            matching: find.text('Keep the wide shot.'),
          );
          expect(previous, findsOneWidget);
          remove('reply');
          await tester.pump();
          await tester.pump();
          expect(find.text('View 1 more in All Activity'), findsOneWidget);
          expect(previous, findsNothing);
          expect(preview, findsOneWidget);
        }
        remove('mention');
        await tester.pumpAndSettle();
        expect(
          scope
              .read(channelsProvider.notifier)
              .isUnreadDeleted('mention', channelId: 'mobile'),
          isTrue,
        );
        expect(preview, findsNothing);
        expect(pane.selectedId, 'mention');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  for (final summary in [false, true]) {
    testWidgets(
      'split selection holds a read ${summary ? "card until the exit completes" : "row until the exit completes"}',
      (tester) async {
        final pane = await _openDuoInbox(
          tester,
          page: summary
              ? const CatchUpPage(segmentControl: SizedBox(height: 48))
              : const ActivityPage(),
        );
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(AdaptiveConversationPane).first),
          listen: false,
        );
        final target = summary
            ? find.byKey(
                ValueKey((
                  'card-body',
                  scope
                      .read(homeVisibleFeedProvider)
                      .singleWhere((entry) => entry.messageId == 'reply')
                      .id,
                )),
              )
            : find.byKey(const ValueKey('inbox-row-reply'));
        if (summary) {
          await tapDuoUpdate(tester, 'Keep the wide shot.');
        } else {
          await tester.tap(target);
        }
        await tester.pumpAndSettle();
        final top = tester.getTopLeft(target).dy;
        scope
            .read(readStateProvider.notifier)
            .markContextRead(threadContextKey(root), 100);
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(target).dy, top);
        pane.open('mention', (_) => const Text('Next conversation'));
        await tester.pumpAndSettle();
        if (summary) {
          expect(target, findsNothing);
        } else {
          expect(tester.getTopLeft(target).dy, greaterThan(top));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  for (final (layout, menu, complete) in [
    ('phone', false, true),
    ('phone', true, true),
    ('phone', false, false),
    ('folded', false, true),
    ('unfolded', false, true),
  ]) {
    testWidgets(
      '$layout Activity last Solo read moves history up (menu $menu, complete $complete)',
      (tester) async {
        const channel = 'Walkthrough prep';
        await _openDuoInbox(
          tester,
          layout: layout,
          page: ActivityPage(attentionGroups: attentionGroupsProvider),
          inbox: inboxRows(
            'Earlier mention',
          ).where((row) => row.id == 'mention').toList(),
          activityLoad: () async => HomeFeedResponse(
            mentions: [],
            needsAction: [],
            activity: [],
            agentActivity: [],
            complete: complete,
          ),
        );
        final row = find.byKey(const ValueKey('inbox-row-$channel'));
        final scope = ProviderScope.containerOf(
          tester.element(row),
          listen: false,
        );
        scope.read(readStateProvider.notifier).markContextRead('mobile', 99);
        await tester.pumpAndSettle();
        final history = find.byKey(const ValueKey('inbox-row-mention'));
        final heading = find.byKey(const ValueKey('activity-section-Unread'));
        final top = tester.getTopLeft(history).dy;
        final left = tester.getTopLeft(heading).dx;
        expect(scope.read(attentionBadgeProvider), 1);
        if (menu) {
          await tester.longPress(row);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Mark as read'));
        } else {
          await tester.drag(row, const Offset(-320, 0));
        }
        for (
          var frame = 0;
          frame < 30 && scope.read(attentionBadgeProvider) != 0;
          frame++
        ) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pump();
        expect(scope.read(attentionBadgeProvider), 0);
        expect(scope.read(readStateProvider).contexts, {
          'mobile': 99,
          if (complete)
            activityContextKey(channel): 100
          else ...{
            msgContextKey('earlier'): 90,
            msgContextKey(channel): 100,
          },
        });
        // Lay out the first frame. A slow menu rebuild must not consume
        // the start of the slide before any motion can be painted.
        await tester.pump(
          menu ? const Duration(milliseconds: 80) : Duration.zero,
        );
        expect(tester.getTopLeft(history).dy, closeTo(top, 1));
        await tester.pump(const Duration(milliseconds: 100));
        final mid = tester.getTopLeft(history).dy;
        expect(mid, lessThan(top));
        expect(tester.getTopLeft(heading).dx, left);
        expect(menu ? row : find.text('Mark read'), findsOneWidget);
        await tester.pumpAndSettle();
        expect(row, findsNothing);
        expect(heading, findsNothing);
        final end = tester.getTopLeft(history).dy;
        expect(
          mid,
          closeTo(top + (end - top) * Curves.easeOutCubic.transform(1 / 3), 2),
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  for (final layout in ['phone', 'folded', 'unfolded']) {
    testWidgets(
      '$layout Activity last unread swipe fades the check and heading together',
      (tester) async {
        await _openDuoInbox(
          tester,
          layout: layout,
          page: const ActivityPage(),
          inbox: inboxRows(
            'Which frame?',
          ).where((row) => row.id == 'reply').toList(),
        );
        final heading = find.byKey(const ValueKey('activity-section-Unread'));
        final row = find.byKey(const ValueKey('inbox-row-reply'));
        final check = find.text('Mark read');
        final scope = ProviderScope.containerOf(
          tester.element(row),
          listen: false,
        );
        await tester.drag(row, const Offset(-320, 0));
        for (
          var i = 0;
          i < 30 && scope.read(readStateProvider).contexts.isEmpty;
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pump();
        expect(scope.read(readStateProvider).contexts, isNotEmpty);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        final gap = find.ancestor(of: check, matching: find.byType(UnreadExit));
        expect(
          tester.getBottomLeft(check).dy,
          lessThanOrEqualTo(tester.getBottomLeft(gap).dy + 1),
        );
        for (final element in [heading, check]) {
          expect(element, findsOneWidget);
          expect(
            tester
                .widgetList<Opacity>(
                  find.ancestor(of: element, matching: find.byType(Opacity)),
                )
                .map((o) => o.opacity),
            contains(inExclusiveRange(0, 1)),
          );
        }
        await tester.pumpAndSettle();
        expect(heading, findsNothing);
        expect(check, findsNothing);
        expect(row, findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
    if (layout == 'unfolded') continue;
    for (final updates in [true, false]) {
      testWidgets(
        '$layout ${updates ? "Updates" : "Activity"} shows the settled list on compact Back',
        (tester) async {
          final pane = await _openDuoInbox(
            tester,
            layout: layout,
            page: updates
                ? const CatchUpPage(segmentControl: SizedBox(height: 48))
                : const ActivityPage(),
          );
          final scope = ProviderScope.containerOf(
            tester.element(find.byType(AdaptiveConversationPane).first),
            listen: false,
          );
          final feed = scope.read(homeVisibleFeedProvider);
          final target = updates
              ? find.byKey(
                  ValueKey((
                    'slot',
                    feed.singleWhere((e) => e.messageId == 'reply').id,
                  )),
                )
              : find.byKey(const ValueKey('inbox-row-reply'));
          if (updates) {
            await tester.scrollUntilVisible(
              find.text('Keep the wide shot.'),
              180,
              scrollable: find.byType(Scrollable).first,
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('Keep the wide shot.'));
          } else {
            await tester.tap(target);
          }
          await tester.pumpAndSettle();
          scope
              .read(readStateProvider.notifier)
              .markContextRead(threadContextKey(root), 100);
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 1));
          if (pane.selectedId == null) {
            await tester.binding.handlePopRoute();
          } else {
            expect(pane.popCompactConversation(), isTrue);
          }
          await tester.pump();
          if (updates) {
            expect(target, findsNothing);
          } else {
            final unread = find.byKey(const ValueKey('inbox-row-mention'));
            final top = tester.getTopLeft(target).dy;
            expect(top, greaterThan(tester.getTopLeft(unread).dy));
            await tester.pumpAndSettle();
            expect(tester.getTopLeft(target).dy, top);
          }
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );
    }
  }

  for (final (layout, updates, menu, reduce) in [
    for (final layout in ['phone', 'folded', 'unfolded']) ...[
      (layout, true, false, false),
      (layout, false, false, false),
      (layout, false, true, false),
      (layout, true, false, true),
      (layout, false, false, true),
    ],
  ]) {
    testWidgets(
      '$layout ${updates ? "Updates" : "Activity"} marks read above the next item (${menu ? "menu" : "swipe"}, reduce motion $reduce)',
      (tester) async {
        if (reduce) {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(reduceMotion: true);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
        }
        final pane = await _openDuoInbox(
          tester,
          layout: layout,
          page: updates
              ? const CatchUpPage(segmentControl: SizedBox(height: 48))
              : const ActivityPage(),
        );
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(AdaptiveConversationPane).first),
          listen: false,
        );
        final feed = scope.read(homeVisibleFeedProvider);
        final first = updates
            ? find.byKey(ValueKey(('card-body', feed.first.id)))
            : find.byKey(const ValueKey('inbox-row-reply'));
        final below = updates
            ? find.byKey(ValueKey(('card-body', feed[1].id)))
            : find.byKey(const ValueKey('inbox-row-mention'));
        final active = updates ? feed[1].messageId : 'mention';
        if (layout == 'unfolded') {
          pane.open(active, (_) => const Text('Still open'));
        }
        await tester.pumpAndSettle();
        final start = tester.getTopLeft(below).dy;
        final end = tester.getTopLeft(first).dy;
        expect(start, greaterThan(end));
        if (menu) {
          await tester.longPress(first);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Mark as read'));
        } else if (updates) {
          final drag = await tester.startGesture(tester.getCenter(first));
          await drag.moveBy(const Offset(-30, 0));
          await tester.pump();
          await drag.moveBy(Offset(-tester.getSize(first).width * .72, 0));
          await tester.pump();
          final card = find.descendant(of: first, matching: find.byType(Card));
          final fade = find.ancestor(of: card, matching: find.byType(Opacity));
          expect(
            tester
                .widgetList<Opacity>(fade)
                .any((o) => o.opacity > 0 && o.opacity < 1),
            !reduce,
          );
          await drag.up();
        } else {
          await tester.drag(first, const Offset(-320, 0));
        }
        for (
          var frame = 0;
          frame < 30 && scope.read(readStateProvider).contexts.isEmpty;
          frame++
        ) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(scope.read(readStateProvider).contexts, isNotEmpty);
        await tester.pump(
          updates ? const Duration(milliseconds: 80) : Duration.zero,
        );
        if (!reduce) {
          if (!updates) await tester.pump();
          expect(tester.getTopLeft(below).dy, closeTo(start, 1));
          await tester.pump(const Duration(milliseconds: 100));
          final mid = tester.getTopLeft(below).dy;
          expect(
            mid,
            closeTo(
              start + (end - start) * Curves.easeOutCubic.transform(1 / 3),
              2,
            ),
          );
          await tester.pump(const Duration(milliseconds: 210));
        }
        expect(tester.getTopLeft(below).dy, closeTo(end, 1));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(below).dy, closeTo(end, 1));
        if (layout == 'unfolded') {
          expect(pane.selectedId, active);
          expect(find.text('Still open'), findsOneWidget);
        } else {
          expect(pane.selectedId, isNull);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  testWidgets('Duo Activity uses the standard read action on the open thread', (
    tester,
  ) async {
    final pane = await _openDuoInbox(tester, page: const ActivityPage());
    final row = find.byKey(const ValueKey('inbox-row-reply'));
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(pane.selectedId, 'reply');
    expect(
      find.byKey(const ValueKey('activity-selection-reply')),
      findsOneWidget,
    );
    final scope = ProviderScope.containerOf(tester.element(row), listen: false);
    expect(scope.read(readStateProvider).contexts, isEmpty);
    await tester.drag(row, const Offset(-320, 0));
    await tester.pumpAndSettle();
    expect(scope.read(readStateProvider).contexts, {
      threadContextKey(root): 100,
    });
    expect(
      tester.getTopLeft(row).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey('inbox-row-mention'))).dy,
      ),
    );
    expect(pane.selectedId, 'reply');
    expect(find.byType(ChannelDetailPage), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final (text, id) in [
    ('Which frame?', 'mention'),
    ('Update in Walkthrough prep', 'Walkthrough prep'),
    ('Keep the wide shot.', 'reply'),
    ('See all replies', 'reply'),
  ]) {
    testWidgets('Duo Summary opens $text beside its cards', (tester) async {
      final dark = text == 'Which frame?';
      final pane = await _openDuoInbox(tester, dark: dark);
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(CatchUpPage)),
        listen: false,
      );
      final entry = scope
          .read(homeVisibleFeedProvider)
          .singleWhere((e) => e.messageId == id);
      final card = find.byKey(ValueKey(('card-body', entry.id)));
      final surface = find.descendant(of: card, matching: find.byType(Card));
      await tester.scrollUntilVisible(
        card,
        260,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final original = tester.widget<Card>(surface).color!;
      await tapDuoUpdate(tester, text);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(pane.selectedId, id);
      if (text == 'See all replies') {
        final page = tester.widget<ChannelDetailPage>(
          find.byType(ChannelDetailPage),
        );
        expect(page.initialMessageId, root);
        expect(page.initialThreadRootId, root);
      }
      expect(tester.testTextInput.isVisible, isFalse);
      final list = tester.getRect(find.byType(CatchUpPage));
      expect(list.width, 375);
      expect(
        tester.getRect(find.byType(ChannelDetailPage)).left,
        greaterThanOrEqualTo(list.right),
      );
      expect(
        find.byKey(const ValueKey('conversation-backdrop-fade')),
        findsNothing,
      );
      expect(
        tester.getSemantics(card).flagsCollection.isSelected,
        ui.Tristate.isTrue,
      );
      BorderSide outline() =>
          (tester.widget<Card>(surface).shape! as RoundedRectangleBorder).side;
      expect(outline().width, 2);
      expect(outline().style, BorderStyle.solid);
      expect(tester.widget<Card>(surface).color, original);
      expect(outline().color.a, closeTo(.3, .001));
      final marker = find.byKey(ValueKey('update-marker-${entry.id}'));
      expect(marker, findsNothing);

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(highContrast: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pumpAndSettle();
      expect(marker, findsNothing);
      expect(outline().width, 2);
      for (final background in [
        original,
        Theme.of(tester.element(surface)).scaffoldBackgroundColor,
      ]) {
        final stroke = Color.alphaBlend(outline().color, background);
        expect(profileContrast(stroke, background), greaterThanOrEqualTo(3));
      }
      await tester.drag(card, const Offset(-320, 0));
      await tester.pumpAndSettle();
      expect(card, findsNothing);
      expect(pane.selectedId, id);
      expect(find.byType(ChannelDetailPage), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets('Duo covers staged work with a centered Updates conversation', (
    tester,
  ) async {
    final pane = await _openDuoInbox(tester, showPlaceholder: true);
    pane.open(
      'Walkthrough prep',
      (_) => HookBuilder(
        builder: (context) {
          usePinPopGuard(context, () => true, lostWhenCovered: () => false);
          return const Scaffold(body: Text('Staged composer'));
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Select a conversation'), findsOneWidget);
    final card = find.byKey(
      const ValueKey(('card-body', 'source:Walkthrough prep')),
    );
    expect(
      tester.getSemantics(card).flagsCollection.isSelected,
      ui.Tristate.isFalse,
    );
    await tapDuoUpdate(tester, 'Update in Walkthrough prep');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('conversation-backdrop-fade')),
      findsOneWidget,
    );
    expect(pane.selectedId, 'Walkthrough prep');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(pane.holdsWork, isTrue);
    expect(
      find.byKey(const ValueKey('conversation-backdrop-fade')),
      findsNothing,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Home opens a chat in the same centered Duo column', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    addTearDown(tester.view.reset);
    await _openHome(
      tester,
      page: const CatchUpPage(fullWidth: true),
      timeline: const [],
    );
    final feed = tester.getRect(find.byType(CustomScrollView).first);
    await tapDuoUpdate(tester, 'Update in Walkthrough prep');
    await tester.pump();
    final fade = find.byKey(const ValueKey('conversation-backdrop-fade'));
    double opacity() => tester.widget<Opacity>(fade).opacity;
    await tester.pump(const Duration(milliseconds: 100));
    expect(opacity(), allOf(greaterThan(0), lessThan(1)));
    await tester.pump(const Duration(milliseconds: 500));
    final chatPage = find.byType(ChannelDetailPage);
    final chat = tester.getRect(
      find.descendant(of: chatPage, matching: find.byType(ComposeBar)).first,
    );
    expect(
      tester
          .getSize(
            find.descendant(of: chatPage, matching: find.byType(FrostedAppBar)),
          )
          .width,
      951,
    );
    expect(feed.width, 499);
    expect(chat.width, feed.width);
    expect(chat.center.dx, feed.center.dx);
    final back = find.byKey(const ValueKey('duo-toolbar-Back'));
    expect(back, findsOneWidget);
    expect(tester.getCenter(back), const Offset(951 - 76 / 2 - 6, 118 + 22));
    expect(opacity(), 1);
    expect(
      tester
          .widget<ColoredBox>(
            find.descendant(of: fade, matching: find.byType(ColoredBox)),
          )
          .color,
      AppTheme.light().scaffoldBackgroundColor,
    );
    // UIKit resizes the surface before a swipe makes the conversation
    // current. Verify the actual controls before any unrelated resize.
    const bridge = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    final restored = Completer<bool>();
    late int id;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      id = (call.arguments as Map)['id'] as int;
      if (call.method == 'dismiss') return restored.future;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
    final closed = showNativeProfileSheet<void>(
      context: tester.element(chatPage),
      centered: true,
      builder: (_) => const Text('Profile'),
      fallback: () async {},
    );
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(540, 621);
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding();
    await tester.pumpAndSettle();
    await messenger.handlePlatformMessage(
      bridge.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('dismissed', {'id': id}),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    void expectCentered() {
      expect(
        tester
            .getRect(
              find
                  .descendant(of: chatPage, matching: find.byType(ComposeBar))
                  .first,
            )
            .width,
        499,
      );
      expect(tester.getCenter(back), const Offset(907, 140));
    }

    expectCentered();
    tester.view.physicalSize = const Size(951, 669);
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
      right: 76,
    );
    restored.complete(false);
    await tester.pumpAndSettle();
    await closed;
    expectCentered();
    // A thread the chat opens stays in its column, and Back returns to it.
    final column = CenteredConversationRoute.ofFirstPage(
      tester.element(chatPage),
    )!;
    expect(column.popGestureEnabled, isTrue);
    Navigator.of(tester.element(chatPage)).push(
      MaterialPageRoute<void>(builder: (_) => const Text('Follow-up thread')),
    );
    await tester.pumpAndSettle();
    final followUp = find.text('Follow-up thread');
    expect(tester.getCenter(followUp).dx, feed.center.dx);
    expect(
      tester
          .getRect(
            find.ancestor(of: followUp, matching: find.byType(Navigator)).first,
          )
          .width,
      951,
    );
    // System Back closes the column's top page first, and the swipe waits.
    expect(column.popGestureEnabled, isFalse);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(followUp, findsNothing);
    expect(chatPage, findsOneWidget);
    expect(column.popGestureEnabled, isTrue);
    // Folding keeps the open chat mounted, then Back closes it to Home.
    final chatElement = tester.element(chatPage);
    tester.view.physicalSize = const Size(466, 678);
    await tester.pumpAndSettle();
    expect(tester.element(chatPage), same(chatElement));
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(tester.element(chatPage), same(chatElement));
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(opacity(), allOf(greaterThan(0), lessThan(1)));
    await tester.pumpAndSettle();
    expect(fade, findsNothing);
    expect(find.byType(CatchUpPage), findsOneWidget);

    // A thread whose root loads late opens only once nothing covers the chat,
    // and replaces the chat so Back returns straight to Home.
    final threadReply = find.text('Keep the wide shot.');
    await tester.scrollUntilVisible(
      threadReply,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(threadReply), alignment: .5);
    await tester.pumpAndSettle();
    await tester.longPress(threadReply);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply').hitTestable().last);
    await tester.pumpAndSettle();
    final app = Navigator.of(tester.element(chatPage), rootNavigator: true);
    app.push(
      PageRouteBuilder<void>(
        opaque: false,
        pageBuilder: (_, _, _) => const Center(child: Text('Root cover')),
      ),
    );
    await tester.pumpAndSettle();
    // The covered chat neither reads nor keeps its rail controls.
    expect(back, findsNothing);
    expect(ConversationPaneScope.isActiveOf(tester.element(chatPage)), isFalse);
    (ProviderScope.containerOf(
              tester.element(chatPage),
            ).read(channelMessagesProvider('mobile').notifier)
            as _LoadedTimeline)
        .deliver([
          NostrEvent(
            id: root,
            pubkey: author,
            createdAt: 50,
            kind: 9,
            tags: const [
              ['h', 'mobile'],
            ],
            content: 'Thread head',
            sig: '',
          ),
        ]);
    await tester.pumpAndSettle();
    expect(find.text('Root cover'), findsOneWidget);
    expect(find.byType(ThreadDetailPage), findsNothing);
    app.pop();
    await tester.pumpAndSettle();
    final thread = find.byType(ThreadDetailPage);
    expect(thread, findsOneWidget);
    final header = find.descendant(
      of: thread,
      matching: find.byType(FrostedAppBar),
    );
    expect(tester.getSize(header).width, 951);
    expect(tester.widget<FrostedAppBar>(header).nativePaneSoftEdge, isTrue);
    final editor = find.descendant(
      of: thread,
      matching: find.byType(ComposeBar),
    );
    expect(tester.getSize(editor).width, feed.width);
    expect(tester.getCenter(editor).dx, feed.center.dx);
    expect(tester.testTextInput.isVisible, isTrue);
    // The thread is the chat page's own content: no channel composer remains.
    expect(find.byKey(const ValueKey('channel-composer-dock')), findsNothing);
    await Navigator.of(tester.element(thread)).maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(CatchUpPage), findsOneWidget);
    expect(chatPage, findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final (name, features, closesAtOnce) in [
    (
      'disabled animations',
      const FakeAccessibilityFeatures(disableAnimations: true),
      true,
    ),
    // iOS reports Reduce Motion here, without disabling animations.
    (
      'iOS Reduce Motion',
      const FakeAccessibilityFeatures(reduceMotion: true),
      false,
    ),
  ]) {
    testWidgets(
      '$name paints the chat backdrop at once and fades it on close',
      (tester) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue = features;
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  CenteredConversationRoute(builder: (_) => const Text('Chat')),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        );
        final fade = find.byKey(const ValueKey('conversation-backdrop-fade'));
        double opacity() => tester.widget<Opacity>(fade).opacity;
        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        expect(find.text('Chat'), findsOneWidget);
        expect(opacity(), 1);
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.text('Chat'))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        // Disabled animations close at once; Reduce Motion reveals Home.
        if (closesAtOnce) {
          expect(fade, findsNothing);
        } else {
          expect(opacity(), allOf(greaterThan(0), lessThan(1)));
        }
        await tester.pumpAndSettle();
        expect(find.text('Chat'), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  testWidgets('Reply and emoji actions share a height and an eight-point gap', (
    tester,
  ) async {
    await _openHome(tester);
    final card = find.byKey(const ValueKey('source:Walkthrough prep'));
    await tester.scrollUntilVisible(
      card,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    final button = find.descendant(
      of: card,
      matching: find.widgetWithText(TextButton, 'Reply'),
    );
    expect(
      tester.widget<TextButton>(button).style!.backgroundColor!.resolve({}),
      AppTheme.light().colorScheme.surfaceContainerHighest,
    );
    final reply = tester.getRect(button);
    final emoji = tester.getRect(
      find.descendant(of: card, matching: find.byTooltip('React with emoji')),
    );
    expect(emoji.height, reply.height);
    expect(emoji.top, reply.top);
    expect(emoji.left - reply.right, 8);
    expect(reply.height, greaterThanOrEqualTo(48));
    tester.platformDispatcher.textScaleFactorTestValue = 3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      card,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    final label = find.descendant(of: button, matching: find.text('Reply'));
    expect(tester.getSize(button).height, greaterThan(reply.height));
    expect(tester.getRect(button).contains(tester.getCenter(label)), isTrue);
  });

  testWidgets(
    'dark Home uses the Messages background and sheet-colored cards',
    (tester) async {
      await _openHome(tester, dark: true);
      final theme = AppTheme.dark();
      final home = find.byType(CatchUpPage);
      final scaffold = tester.widget<Scaffold>(
        find.descendant(of: home, matching: find.byType(Scaffold)).first,
      );
      expect(scaffold.backgroundColor, theme.colorScheme.surface);
      await _scrollToCard(tester, 'Thread replies');
      await tester.pumpAndSettle();
      final cards = tester.widgetList<Card>(
        find.descendant(of: home, matching: find.byType(Card)),
      );
      expect(cards, isNotEmpty);
      for (final card in cards) {
        expect(
          card.color,
          utilitySheetThemeData(theme).scaffoldBackgroundColor,
        );
      }
    },
  );

  testWidgets('light Unreads reaction outline matches the card', (
    tester,
  ) async {
    final relay = _ReactionRelay();
    await _openHome(
      tester,
      relay: relay,
      page: ChannelUnreadsPage(
        channelId: 'mobile',
        conversation: ConversationTarget(
          channel: Channel(
            id: 'mobile',
            name: 'mobile',
            channelType: 'stream',
            visibility: 'private',
            description: '',
            createdBy: author,
            createdAt: DateTime(2026),
            memberCount: 2,
            isMember: true,
          ),
        ),
      ),
      inbox: buildInboxItems([
        FeedItem(
          id: root,
          kind: EventKind.streamMessage,
          pubkey: author,
          content: 'Original mention',
          createdAt: 100,
          channelId: 'mobile',
          channelName: 'mobile',
          tags: const [
            ['h', 'mobile'],
          ],
          category: 'mention',
        ),
      ]),
    );
    relay.deliver(
      'mobile',
      const NostrEvent(
        id: 'light-outline-reaction',
        pubkey: 'another-reader',
        createdAt: 110,
        kind: EventKind.reaction,
        tags: [
          ['e', root],
          ['h', 'mobile'],
        ],
        content: '👍',
        sig: '',
      ),
    );
    await tester.pumpAndSettle();
    final card = find
        .ancestor(
          of: find.text('Original mention'),
          matching: find.byType(Card),
        )
        .first;
    final row = tester.widget<ReactionRow>(
      find.descendant(of: card, matching: find.byType(ReactionRow)),
    );
    expect(
      tester.widget<Card>(card).color,
      AppTheme.light().colorScheme.surface,
    );
    expect(row.strokeColor, AppTheme.light().colorScheme.surface);
  });

  testWidgets(
    'first reaction opens bubble padding and the emoji peaks before the capsule appears',
    (tester) async {
      await _openHome(
        tester,
        reactions: _Reactions(),
        hasExistingReaction: false,
      );
      final text = find.text('Update in Walkthrough prep');
      await tester.scrollUntilVisible(
        text,
        260,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(text), alignment: .5);
      await tester.pumpAndSettle();
      final bubble = find
          .ancestor(of: text, matching: find.byType(Container))
          .first;
      final card = find.byKey(const ValueKey('source:Walkthrough prep'));
      final react = find.descendant(
        of: card,
        matching: find.byTooltip('React with emoji'),
      );
      await Scrollable.ensureVisible(tester.element(react), alignment: .5);
      await tester.pumpAndSettle();
      final footer = find
          .ancestor(of: text, matching: find.byType(MessageFooterLayout))
          .first;
      final initialFootprint = tester.getSize(footer).height;
      final initialHeight = tester.getSize(bubble).height;
      await tester.tap(react);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      tester
          .widget<EmojiPickerSheet>(find.byType(EmojiPickerSheet))
          .onSelect('👍');
      await tester.pump();
      await tester.pump();
      // Complete the sheet dismissal before sampling the entrance.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      final row = find.byType(ReactionRow);
      final glyph = find.descendant(
        of: row,
        matching: find.byType(ReactionEmojiGlyph),
      );
      final center = tester.getCenter(glyph);
      expect(tester.getSize(footer).height, initialFootprint);
      await tester.pump(const Duration(milliseconds: 150));
      expect((tester.getCenter(glyph) - center).distance, lessThan(.01));
      final scale = find
          .ancestor(of: glyph, matching: find.byType(Transform))
          .at(1);
      expect(
        tester.widget<Transform>(scale).transform.entry(0, 0),
        closeTo(1.5, .01),
      );
      final decoration = find
          .descendant(of: row, matching: find.byType(DecoratedBox))
          .first;
      BoxDecoration capsule() =>
          tester.widget<DecoratedBox>(decoration).decoration as BoxDecoration;
      expect(capsule().color!.a, inExclusiveRange(0, 1));
      final partialFootprint = tester.getSize(footer).height;
      expect(partialFootprint, greaterThan(initialFootprint));
      final midHeight = tester.getSize(bubble).height;
      expect(midHeight, greaterThan(initialHeight));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.widget<Transform>(scale).transform.entry(0, 0), 1.5);
      expect((tester.getCenter(glyph) - center).distance, lessThan(.01));
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();
      expect((tester.getCenter(glyph) - center).distance, lessThan(.01));
      expect(tester.getSize(footer).height, greaterThan(partialFootprint));
      expect(tester.getSize(bubble).height, greaterThan(midHeight));
      expect(tester.widget<ReactionRow>(row).enteringEmoji, isNull);
      expect(capsule().color, const Color(0xFFF0F0F0));
      expect(
        (capsule().border! as Border).top,
        const BorderSide(color: Colors.white, width: 2),
      );
      final settledTray = tester.element(row);
      final settledHeight = tester.getSize(bubble).height;
      await tester.tap(react);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.element(row), same(settledTray));
      expect(capsule().color!.a, 1);
      expect(tester.getSize(bubble).height, settledHeight);
      Navigator.of(tester.element(find.byType(EmojiPickerSheet))).pop();
      await tester.pumpAndSettle();
      expect(tester.element(row), same(settledTray));
      expect(capsule().color!.a, 1);
    },
  );

  testWidgets('Home follows tagless reactions and deletions live', (
    tester,
  ) async {
    final relay = _ReactionRelay();
    await _openHome(tester, relay: relay);
    const channel = 'Walkthrough prep';
    final card = find.byKey(const ValueKey('source:Walkthrough prep'));
    final message = find.descendant(
      of: card,
      matching: find.text('Update in Walkthrough prep'),
    );
    await tester.scrollUntilVisible(
      message,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(message), alignment: .5);
    await tester.pumpAndSettle();
    final rows = find.descendant(of: card, matching: find.byType(ReactionRow));
    expect(rows, findsNothing);

    relay.deliver(
      channel,
      const NostrEvent(
        id: 'reaction',
        pubkey: author,
        createdAt: 111,
        kind: EventKind.reaction,
        tags: [
          ['e', channel],
        ],
        content: '👍',
        sig: '',
      ),
    );
    for (var i = 0; i < 300; i++) {
      relay.deliver(
        'unrelated',
        NostrEvent(
          id: 'other-$i',
          pubkey: author,
          createdAt: 111,
          kind: EventKind.reaction,
          tags: const [
            ['e', 'elsewhere'],
          ],
          content: '👍',
          sig: '',
        ),
      );
    }
    await tester.pumpAndSettle();
    expect(tester.widget<ReactionRow>(rows).reactions.single.emoji, '👍');

    relay.deliver(
      channel,
      const NostrEvent(
        id: 'deletion',
        pubkey: author,
        createdAt: 112,
        kind: EventKind.deletion,
        tags: [
          ['e', 'reaction'],
        ],
        content: '',
        sig: '',
      ),
    );
    await tester.pumpAndSettle();
    expect(rows, findsNothing);
  });

  testWidgets(
    'Home keeps both UIKit toolbar views mounted behind message actions',
    (tester) async {
      await _openHome(
        tester,
        reactions: _Reactions(),
        page: CatchUpPage(
          creationActions: [
            (label: 'New chat', symbol: 'plus', onPressed: null),
          ],
          communityActions: [
            (label: 'Switch', symbol: 'person', onPressed: () {}),
          ],
        ),
      );
      final target = find.text('Update in Walkthrough prep');
      await tester.scrollUntilVisible(
        target,
        260,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(target), alignment: .5);
      await tester.pumpAndSettle();
      final controls = find.byWidgetPredicate(
        (widget) =>
            widget is UiKitView && widget.viewType == 'buzz/navigation_glass',
      );
      final before = controls.evaluate().toList();
      expect(before, hasLength(2));
      await tester.longPress(target);
      await tester.pumpAndSettle();
      expect(find.text('Copy text'), findsOneWidget);
      expect(controls.evaluate(), orderedEquals(before));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final action in ['React with emoji', 'React']) {
    testWidgets('opens $action directly from a Home message card', (
      tester,
    ) async {
      final reactions = _Reactions();
      await _openHome(tester, reactions: reactions);
      final card = find.byKey(const ValueKey('source:Walkthrough prep'));
      final target = find.descendant(
        of: card,
        matching: action == 'React'
            ? find.text('Update in Walkthrough prep')
            : find.byTooltip(action),
      );
      await tester.scrollUntilVisible(
        target,
        260,
        scrollable: find.byType(Scrollable).first,
      );
      await Scrollable.ensureVisible(tester.element(target), alignment: .5);
      await tester.pumpAndSettle();
      final row = find
          .descendant(of: card, matching: find.byType(ReactionRow))
          .last;
      expect(tester.widget<ReactionRow>(row).reactions.single.emoji, '🌱');
      if (action == 'React') {
        final toolbar = find.byType(FrostedAppBar, skipOffstage: false).first;
        expect(
          tester.widget<FrostedAppBar>(toolbar).automaticallyImplyLeading,
          isFalse,
        );
        await tester.longPress(target);
        await tester.pumpAndSettle();
        expect(
          tester.widget<FrostedAppBar>(toolbar).automaticallyImplyLeading,
          isFalse,
        );
        expect(find.text('Copy text'), findsOneWidget);
        expect(find.text('Copy link'), findsOneWidget);
        expect(find.text('Start Solo chat'), findsOneWidget);
        expect(find.byType(EmojiPickerSheet), findsNothing);
        return;
      } else {
        await tester.tap(target);
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(EmojiPickerSheet), findsOneWidget);
      expect(find.byType(ComposeBar), findsNothing);
      tester
          .widget<EmojiPickerSheet>(find.byType(EmojiPickerSheet))
          .onSelect('👍');
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      final tray = tester.widget<ReactionRow>(row);
      expect(tray.combined, isTrue);
      expect(tray.reactions.map((r) => r.emoji), containsAll(['🌱', '👍']));
      expect(reactions.target, 'Walkthrough prep');
    });
  }

  for (final viewer in ['reader', 'later-participant']) {
    testWidgets('thread exchange avatar size for $viewer', (tester) async {
      final large = viewer == 'later-participant';
      tester.platformDispatcher.textScaleFactorTestValue = large ? 2 : 1;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.binding.setSurfaceSize(const Size(500, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _openHome(tester, viewer: viewer);
      await _scrollToCard(tester, 'Thread replies');
      await tester.pumpAndSettle();
      final card = find.ancestor(
        of: find.text('Keep the wide shot.'),
        matching: find.byType(Card),
      );
      final avatars = find.descendant(
        of: card,
        matching: find.byType(AvatarImage),
      );
      expect(avatars, findsNWidgets(2));
      for (final avatar in avatars.evaluate()) {
        expect(
          tester.getSize(find.byElementPredicate((e) => e == avatar)),
          Size.square(large ? 64 : 47),
        );
        final fallback = (avatar.widget as AvatarImage).fallback as Center;
        expect((fallback.child as Text).textScaler, TextScaler.noScaling);
      }
    });
  }

  testWidgets('a thread reply marks a name it did not notify until edited', (
    tester,
  ) async {
    final relay = _ReactionRelay();
    final reply = 'd' * 64;
    await _openHome(
      tester,
      relay: relay,
      inbox: buildInboxItems([
        FeedItem(
          id: reply,
          kind: 9,
          pubkey: 'reply-author',
          content: 'Keep the wide shot, @Honey',
          createdAt: 100,
          channelId: 'mobile',
          channelName: 'mobile',
          tags: const [
            ['e', root, '', 'reply'],
            ['mention', author],
          ],
          category: 'activity',
        ),
      ]),
    );
    await _scrollToCard(tester, 'Thread replies');
    await tester.pumpAndSettle();
    MessageMentionPill pill() => tester.widget<MessageMentionPill>(
      find.byWidgetPredicate(
        (w) => w is MessageMentionPill && w.pubkey == author,
      ),
    );
    expect(pill().quiet, isTrue);
    // The edit's tags drop the original recipients.
    relay.deliver(
      'mobile',
      NostrEvent(
        id: 'edit-reply',
        kind: EventKind.streamMessageEdit,
        pubkey: 'reply-author',
        createdAt: 101,
        tags: [
          ['h', 'mobile'],
          ['e', reply],
        ],
        content: 'Use the wide shot, [@Honey](nostr:${fullNpub(author)!})',
        sig: '',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Use the wide shot', findRichText: true),
      findsWidgets,
    );
    expect(pill().quiet, isFalse);
  });

  for (final (viewer, scale) in [
    ('reader', 1.0),
    ('reader', 2.0),
    ('reader', 1.5),
    ('earlier-author', 1.0),
    ('visitor', 1.0),
    ('observer', 1.0),
  ]) {
    testWidgets('nested thread opener for $viewer at ${scale}x', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final collision = scale == 1.5;
      if (collision) {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));
      }
      final long = viewer == 'observer';
      final body = long
          ? 'Which shot should we keep? ' * 16
          : 'Which shot should we keep?';
      final pane = ConversationPaneController();
      await _openHome(
        tester,
        viewer: viewer,
        pane: pane,
        openerBody: body,
        history: const [
          NostrEvent(
            id: 'opener-reaction',
            pubkey: author,
            createdAt: 110,
            kind: EventKind.reaction,
            tags: [
              ['e', root],
            ],
            content: '👍',
            sig: '',
          ),
        ],
        relay: _ReactionRelay(serveThreadWindow: !long),
        inbox: buildInboxItems([
          FeedItem(
            id: 'earlier-reply',
            kind: 9,
            pubkey: collision ? 'long-byline' : 'earlier-author',
            content: 'I like the wide one.',
            createdAt: 75,
            channelId: 'mobile',
            channelName: 'mobile',
            tags: [
              ['e', root, '', 'reply'],
            ],
            category: 'activity',
          ),
          const FeedItem(
            id: 'nested-reply',
            kind: 9,
            pubkey: 'reply-author',
            content: 'Keep the wide shot.',
            createdAt: 100,
            channelId: 'mobile',
            channelName: 'mobile',
            tags: [
              ['e', root, '', 'root'],
              ['e', nestedParentId, '', 'reply'],
            ],
            category: 'activity',
          ),
        ]),
      );
      await _scrollToCard(tester, 'Thread replies');
      await tester.pumpAndSettle();
      final opener = find.text(body.trim());
      expect(opener, findsOneWidget);
      final earlier = find.text('I like the wide one.');
      final later = find.text('Keep the wide shot.');
      final card = find.ancestor(of: opener, matching: find.byType(Card));
      expect(find.text('Thread in #mobile'), findsOneWidget);
      expect(find.text('The wide one?'), findsNothing);
      expect(
        tester.getTopLeft(opener).dy,
        lessThan(tester.getTopLeft(earlier).dy),
      );
      expect(
        tester.getTopLeft(earlier).dy,
        lessThan(tester.getTopLeft(later).dy),
      );
      final more = find.descendant(of: card, matching: find.text('See more'));
      expect(more, long ? findsOneWidget : findsNothing);
      final countLink = find.descendant(
        of: card,
        matching: find.text('3 more replies'),
      );
      if (long) {
        expect(countLink, findsNothing);
        expect(
          find.descendant(of: card, matching: find.text('See all replies')),
          findsOneWidget,
        );
        return;
      }
      final link = find.ancestor(
        of: countLink,
        matching: find.byType(TextButton),
      );
      expect(
        tester.getSize(link).height,
        greaterThanOrEqualTo(kMinInteractiveDimension),
      );
      final loop = find.ancestor(
        of: countLink,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is CustomPaint &&
              widget.painter.runtimeType.toString() == '_ThreadLoopPainter',
        ),
      );
      expect(
        find.descendant(of: card, matching: find.byType(ReactionRow)),
        findsOneWidget,
      );
      final canvas = TestRecordingCanvas();
      tester
          .widget<CustomPaint>(loop)
          .painter!
          .paint(canvas, tester.getSize(loop));
      final stroke = canvas.invocations
          .singleWhere((call) => call.invocation.memberName == #drawPath)
          .invocation
          .positionalArguments;
      final path = stroke.first as Path;
      final paint = stroke.last as Paint;
      final strokeTop =
          tester.getTopLeft(loop).dy +
          path.getBounds().top -
          paint.strokeWidth / 2;
      final avatar = find
          .descendant(of: card, matching: find.byType(AvatarImage))
          .first;
      expect(strokeTop - tester.getBottomLeft(avatar).dy, closeTo(8, 0.01));
      final ownOpener = viewer == 'reader';
      final labelGap = ownOpener
          ? tester.getTopLeft(avatar).dx - tester.getTopRight(countLink).dx
          : tester.getTopLeft(countLink).dx - tester.getTopRight(avatar).dx;
      expect(labelGap, closeTo(Grid.xxs + messageBubbleHorizontalInset, 0.01));
      final nextAvatar = find
          .descendant(of: card, matching: find.byType(AvatarImage))
          .at(1);
      final nextBubble = find
          .ancestor(
            of: earlier,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Container && widget.decoration is BoxDecoration,
            ),
          )
          .first;
      final endAt = collision
          ? find
                .descendant(of: card, matching: find.byType(MessageAuthorMeta))
                .at(1)
          : ownOpener || viewer == 'earlier-author'
          ? nextBubble
          : nextAvatar;
      final contour = path.computeMetrics().single;
      final stem = contour.getTangentForOffset(0)!.position;
      final tail = contour.getTangentForOffset(contour.length)!.position;
      expect(tail.dx, closeTo(stem.dx, 0.01));
      final strokeBottom =
          tester.getTopLeft(loop).dy +
          path.getBounds().bottom +
          paint.strokeWidth / 2;
      expect(tester.getTopLeft(endAt).dy - strokeBottom, closeTo(8, 0.01));

      expect(
        tester.getBottomLeft(loop).dy,
        greaterThan(tester.getBottomLeft(earlier).dy),
      );
      await tester.ensureVisible(countLink);
      await tester.tap(countLink);
      await tester.pumpAndSettle();
      final page =
          pane.detailBuilder!(tester.element(find.byType(CatchUpPage)))
              as ChannelDetailPage;
      expect(page.initialThreadRootId, root);
      expect(page.initialMessageId, root);
    });
  }

  testWidgets('Home shows only the total above the cards', (tester) async {
    await tester.runAsync(
      () => (FontLoader(
        'Inter',
      )..addFont(rootBundle.load('assets/fonts/InterVariable.ttf'))).load(),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 1200);
    addTearDown(tester.view.reset);
    final pane = ConversationPaneController();
    await _openHome(tester, pane: pane);
    expect(find.text('Honey · #mobile'), findsNothing);
    expect(find.text('Reply'), findsNothing);
    final count = find.text('1 thread reply');
    final total = find.text('3 updates.');
    final prefix = find.text('You have');
    final colors = Theme.of(tester.element(total)).colorScheme;
    expect(tester.widget<Text>(prefix).style?.color, colors.onSurfaceVariant);
    expect(tester.widget<Text>(total).style?.color, colors.onSurface);
    expect(tester.getTopLeft(prefix).dy, tester.getTopLeft(total).dy);
    expect(
      tester.getTopLeft(total).dx,
      greaterThan(tester.getTopRight(prefix).dx),
    );
    expect(count, findsNothing);
    expect(find.byIcon(Icons.chevron_right), findsNothing);
    await _scrollToCard(tester, 'Thread replies');
    await tester.pumpAndSettle();
    expect(find.text('Keep the wide shot.').hitTestable(), findsOneWidget);
    expect(find.byType(AndroidExpandingMenuButton), findsNothing);
  });

  testWidgets('a forum opener links to all replies without a summary lookup', (
    tester,
  ) async {
    final relay = _ReactionRelay();
    await _openHome(
      tester,
      viewer: 'observer',
      openerKind: EventKind.forumPost,
      relay: relay,
      inbox: buildInboxItems([
        const FeedItem(
          id: 'forum-comment',
          kind: EventKind.forumComment,
          pubkey: 'reply-author',
          content: 'Keep the wide shot.',
          createdAt: 100,
          channelId: 'mobile',
          channelName: 'mobile',
          tags: [
            ['e', root, '', 'reply'],
          ],
          category: 'activity',
        ),
      ]),
    );
    await _scrollToCard(tester, 'Thread replies');
    await tester.pumpAndSettle();
    final card = find.ancestor(
      of: find.text('Keep the wide shot.'),
      matching: find.byType(Card),
    );
    expect(
      find.descendant(of: card, matching: find.text('See all replies')),
      findsOneWidget,
    );
    expect(
      relay.queries
          .expand((query) => query)
          .where((filter) => filter.extensions['include_summaries'] == true),
      isEmpty,
    );
  });

  for (final served in [true, false]) {
    testWidgets(
      'Home loads the root (served: $served) and omits the already-seen nested parent',
      (tester) async {
        final response = Completer<List<NostrEvent>>();
        final relay = _ReactionRelay()..parentResponse = response.future;
        NostrEvent event(String id, String pubkey, String content) =>
            NostrEvent(
              id: id,
              pubkey: pubkey,
              createdAt: 50,
              kind: 9,
              tags: const [
                ['h', 'mobile'],
              ],
              content: content,
              sig: '',
            );
        relay.parentEvents.addAll([
          event(root, 'reader', 'Which shot should we keep?'),
          event(nestedParentId, author, 'The wide one?'),
        ]);
        await _openHome(
          tester,
          viewer: 'observer',
          cachedSummary: const ChannelWindowThreadSummary(
            replyCount: 5,
            descendantCount: 5,
            lastReplyAt: 100,
            participantPubkeys: [],
          ),
          relay: relay,
          relayParents: true,
          inbox: buildInboxItems([
            const FeedItem(
              id: 'nested-reply',
              kind: 9,
              pubkey: 'reply-author',
              content: 'Keep\nthe\nwide\nshot\nplease.',
              createdAt: 100,
              channelId: 'mobile',
              channelName: 'mobile',
              tags: [
                ['e', root, '', 'root'],
                ['e', nestedParentId, '', 'reply'],
              ],
              category: 'activity',
            ),
          ]),
        );
        await _scrollToCard(tester, 'Thread replies');
        await tester.pumpAndSettle();
        expect(find.text('Loading original message…'), findsOneWidget);
        await tester.ensureVisible(find.text('See more'));
        await tester.tap(find.text('See more'));
        await tester.pumpAndSettle();
        expect(find.text('Show less'), findsOneWidget);
        final cache = channelThreadSummariesProvider((
          channelId: 'mobile',
          personal: false,
        ));
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(CatchUpPage)),
        );
        expect(scope.exists(cache), isFalse);
        if (!served) {
          final subscription = scope.listen(cache, (_, _) {});
          addTearDown(subscription.close);
        }
        response.complete(served ? relay.parentEvents : []);
        await tester.pumpAndSettle();
        expect(
          find.text(
            served
                ? 'Which shot should we keep?'
                : 'Original message unavailable.',
          ),
          findsOneWidget,
        );
        expect(
          find.text(served ? 'See all replies' : '4 more replies'),
          findsOneWidget,
        );
        expect(find.text('Show less'), findsOneWidget);
        final histories = [for (final filter in relay.parents) ?filter.ids];
        expect(histories.single, orderedEquals([root]));
        final reactionReads = [
          for (final filters in relay.queries)
            for (final filter in filters)
              if (filter.tags['#h']?.contains('mobile') ?? false)
                ?filter.tags['#e'],
        ];
        // The seen parent has no bubble or reaction lookup.
        expect(
          reactionReads.expand((ids) => ids),
          isNot(contains(nestedParentId)),
        );
      },
    );
  }
}

Future<ConversationPaneController> _openDuoInbox(
  WidgetTester tester, {
  String layout = 'unfolded',
  Future<HomeFeedResponse> Function()? activityLoad,
  List<InboxItem>? inbox,
  _SnapshotDeletionRelay? deletionRelay,
  ValueNotifier<List<InboxItem>>? liveInbox,
  ValueNotifier<int>? liveCount,
  bool showPlaceholder = false,
  bool dark = false,
  Widget page = const CatchUpPage(segmentControl: SizedBox(height: 48)),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = switch (layout) {
    'phone' => const Size(402, 874),
    'folded' => const Size(466, 678),
    _ => const Size(951, 669),
  };
  tester.view.viewPadding = FakeViewPadding(right: layout == 'phone' ? 0 : 76);
  tester.view.padding = tester.view.viewPadding;
  addTearDown(tester.view.reset);
  final pane = ConversationPaneController();
  addTearDown(pane.dispose);
  await _openHome(
    tester,
    inbox: inbox,
    activityLoad: activityLoad,
    relay: deletionRelay,
    restoreChannels: deletionRelay != null,
    liveInbox: liveInbox,
    liveCount: liveCount,
    viewer: deletionRelay == null ? 'reader' : root,
    dark: dark,
    page: Builder(
      builder: (context) => AdaptiveConversationPane(
        strip: FoldGeometry.of(context).strip,
        showPlaceholder: showPlaceholder,
        controller: pane,
        preferredListWidth: 375,
        listToolbarSlots: 1,
        list: page,
      ),
    ),
    timeline: const [],
  );
  return pane;
}
