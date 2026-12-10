import 'dart:async';

import 'package:buzz/main.dart' show buildRootProviderScope;
import 'package:buzz/features/channels/channel_timeline_projection.dart';
import 'package:buzz/shared/relay/channel_window.dart';

import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:flutter/semantics.dart';
import 'package:buzz/shared/widgets/skeleton.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz/features/forum/forum_models.dart';
import 'package:buzz/features/forum/forum_provider.dart';
import 'package:buzz/features/forum/forum_posts_view.dart';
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
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/features/activity/inbox_item.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/shared/widgets/message_author_meta.dart';
import 'package:buzz/features/channels/compose_bar.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/unread_badge/observed_unread_event.dart';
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
import 'package:buzz/features/channels/thread_detail_page.dart';
import 'package:buzz/features/channels/channel_messages_provider.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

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
  @override
  Map<String, UserProfile> build() => {
    author: const UserProfile(pubkey: author, displayName: 'Honey'),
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
  _Reactions? reactions,
  _ReactionRelay? relay,
  bool hasExistingReaction = true,
  bool dark = false,
  bool settle = true,
  bool historyReady = true,
  SharedPreferences? existingPrefs,
  ValueNotifier<bool>? liveReady,
  bool completeWindow = true,
  ValueNotifier<int>? liveCount,
  ValueNotifier<List<CatchUpEntry>>? liveFeed,
  Widget page = const CatchUpPage(),
  bool extraChannel = false,
  bool forum = false,
  bool includeDm = false,
  bool groupDm = false,
  List<InboxItem>? inbox,
  ValueNotifier<List<InboxItem>>? liveInbox,
  List<NostrEvent> history = const [],
  List<NostrEvent>? timeline,
  String viewer = 'reader',
  String openerBody = 'Which shot should we keep?',
  String mentionBody = 'Which frame?',
  int openerKind = 9,
  bool relayParents = false,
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
        if (liveReady != null)
          relaySessionProvider.overrideWith(_ConnectingRelay.new)
        else if (relay != null)
          relaySessionProvider.overrideWith(() => relay),
        if (relay != null)
          homeAuxObserverProvider.overrideWithValue(relay.observe),
        if (!relayParents)
          catchUpReactionHistoryProvider.overrideWith(
            (ref, channelId) async => [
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
            ],
          ),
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
        myPubkeyProvider.overrideWithValue(viewer),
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
        catchUpCountReadyProvider.overrideWith((ref) {
          if (liveReady == null) return historyReady;
          liveReady.addListener(ref.invalidateSelf);
          ref.onDispose(() => liveReady.removeListener(ref.invalidateSelf));
          return liveReady.value;
        }),
        if (liveReady != null)
          catchUpIncompleteProvider.overrideWithValue(false)
        else if (!historyReady && !completeWindow)
          catchUpIncompleteProvider.overrideWithValue(true),
        ...buildRootProviderScope(prefs: prefs, child: page).overrides,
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

        channelsProvider.overrideWith(
          () => _Channels(
            extraChannel: extraChannel,
            forum: forum,
            includeDm: includeDm,
            groupDm: groupDm,
            completeWindow: completeWindow,
          ),
        ),
        readStateProvider.overrideWith(_Reads.new),
        userCacheProvider.overrideWith(_Profiles.new),
        observedInboxItemsProvider.overrideWith(readInbox),
        inboxItemsProvider.overrideWith(readInbox),
      ],
      child: MaterialApp(
        theme: dark ? AppTheme.dark() : AppTheme.light(),
        builder: iosMetricsHost
            ? (context, child) => IosNavigationMetricsHost(child: child!)
            : null,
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

void main() {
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
      await _openHome(
        tester,
        includeDm: true,
        viewer: root,
        liveReady: ready,
        settle: false,
      );
      await tester.pump();
      expect(find.text('2 DMs'), findsNothing);
      expect(find.text('Update in DM'), findsNothing);
      expect(find.byType(SkeletonShimmer), findsNWidgets(3));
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
      expect(find.textContaining('You have '), findsNothing);
      final loader = find.byType(SkeletonShimmer).at(1);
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
      expect(find.text('2 DMs'), findsOneWidget);
      final cards = tester.widget<SliverFadeTransition>(
        find.byType(SliverFadeTransition).first,
      );
      expect(cards.opacity.value, inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      expect(find.byType(SkeletonShimmer), findsNothing);
      expect(find.textContaining('Hey'), findsOneWidget);
      expect(find.textContaining('You have '), findsOneWidget);
      expect(find.text('2 DMs'), findsOneWidget);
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
              card == thread ? 'Thread in DM with Honey' : 'DM with Honey',
            ),
          ),
          findsOneWidget,
        );
      }
      final heading = find.descendant(
        of: top,
        matching: find.text('DM with Honey'),
      );
      final avatar = find.descendant(
        of: top,
        matching: find.byType(AvatarImage),
      );
      expect(
        find.descendant(of: top, matching: find.byType(Card)),
        findsOneWidget,
      );
      expect(
        tester.getBottomLeft(avatar).dy,
        lessThan(tester.getTopLeft(heading).dy),
      );
      expect(tester.widget<Text>(heading).style?.fontSize, 32);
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
    expect(find.text('Hey'), findsOneWidget);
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
      expect(find.text('Hey'), findsNothing);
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

      expect(find.text('You have 4 updates.'), findsNothing);
      await tester.pump();
      expect(find.text('You have 4 updates.'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        find.byKey(const ValueKey('Checking your mentions')),
        findsOneWidget,
      );
      final reveal = tester.widget<FadeTransition>(
        find
            .ancestor(
              of: find.text('Hey'),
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
      expect(find.text('Hey'), findsOneWidget);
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
      expect(find.text('You have $next updates.'), findsOneWidget);
    }
  });

  testWidgets('A long Home card expands and collapses in place', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _openHome(
      tester,
      viewer: author,
      mentionBody: List.filled(90, 'Long message line').join('\n'),
    );
    final more = find.text('See more');
    expect(more, findsOneWidget);
    final card = find.byKey(const ValueKey('mention'));
    final cardElement = tester.element(card);
    final limit = MediaQuery.sizeOf(cardElement).height / 3;
    final collapsedHeight = tester.getSize(card).height;
    final fade = find
        .ancestor(
          of: more,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is DecoratedBox &&
                widget.decoration is BoxDecoration &&
                (widget.decoration as BoxDecoration).gradient != null,
          ),
        )
        .first;
    expect(tester.getSize(fade).height, 96);
    final preview = find.ancestor(of: more, matching: find.byType(Stack)).first;
    expect(tester.getSize(preview).height, closeTo(limit, 1));
    expect(tester.getBottomLeft(preview).dy - tester.getBottomLeft(more).dy, 8);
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
    await tester.pumpAndSettle();
    expect(more, findsNothing);
    expect(cardElement.size!.height, greaterThan(collapsedHeight));
    final less = find.text('Show less');
    final expandedPreview = find
        .ancestor(of: less, matching: find.byType(Stack))
        .first;
    expect(
      tester.getBottomLeft(expandedPreview).dy - tester.getBottomLeft(less).dy,
      8,
    );
    await Scrollable.ensureVisible(tester.element(less), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(less);
    await tester.pumpAndSettle();
    expect(less, findsNothing);
    expect(more, findsOneWidget);
    expect(cardElement.size!.height, collapsedHeight);
    expect(find.byType(CatchUpPage), findsOneWidget);
  });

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
    expect(find.text('Honey mentioned you'), findsOneWidget);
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

  testWidgets(
    'cards scroll over the greeting beneath the untitled navigation bar',
    (tester) async {
      await _openHome(tester);
      final intro = find.text('You have 3 updates.');
      final card = find.byKey(const ValueKey('mention'));
      final viewport = find.byType(CustomScrollView);
      final top = tester.getTopLeft(viewport).dy;
      expect(top, lessThan(tester.getTopLeft(find.text('Hey')).dy));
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
      controller.jumpTo(200);
      await tester.pump();
      expect(tester.widget<Opacity>(fade).opacity, 0);
      final scale = find
          .descendant(of: fade, matching: find.byType(Transform))
          .first;
      expect(
        tester.widget<Transform>(scale).transform.entry(0, 0),
        closeTo(.9, .001),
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
      final greeting = find.text('Hey');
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
      expect(find.text('You have 1 update.'), findsOneWidget);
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
      final summary = find.ancestor(
        of: find.byIcon(Icons.chevron_right).first,
        matching: find.byType(TextButton),
      );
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
      expect(find.text('2 DMs'), findsOneWidget);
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
        settle: false,
      );
      await tester.pump();
      expect(find.text('2 DMs'), findsNothing);
      expect(find.byType(SkeletonShimmer), findsWidgets);
      ready.value = true;
      await tester.pumpAndSettle();
      expect(find.text('2 DMs'), findsNothing);
      expect(find.text('You’re all caught up.'), findsOneWidget);
    },
  );

  testWidgets('restores the scoped count until a refreshed feed is ready', (
    tester,
  ) async {
    await _openHome(tester);
    expect(find.text('You have 3 updates.'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();

    int? readCount(String reader, {bool ready = false}) {
      final container = ProviderContainer(
        overrides: [
          myPubkeyProvider.overrideWithValue(reader),
          savedPrefsProvider.overrideWithValue(prefs),
          catchUpCountReadyProvider.overrideWithValue(ready),
          catchUpFeedProvider.overrideWithValue(const []),
        ],
      );
      try {
        return container.read(catchUpCountProvider);
      } finally {
        container.dispose();
      }
    }

    expect(readCount('reader'), 3);
    expect(readCount('another-reader'), isNull);
    expect(readCount('reader', ready: true), 0);
    expect(readCount('reader'), 0);
  });

  testWidgets('ordinary unread channel posts stay off Home', (tester) async {
    await _openHome(tester, extraChannel: true);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(CatchUpPage)),
    );
    expect(
      container.read(catchUpFeedProvider).map((entry) => entry.section),
      unorderedEquals(['Mentions', 'Solo', 'Thread replies']),
    );
  });

  testWidgets('source view groups mentions, Solo and thread replies', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final pane = ConversationPaneController();
    await _openHome(tester, pane: pane);
    expect(find.text('You have 3 updates.'), findsOneWidget);
    final summaryPositions = [
      '1 mention',
      '1 Solo update',
      '1 thread reply',
    ].map((label) => tester.getTopLeft(find.text(label)).dy).toList();
    expect(summaryPositions, orderedEquals(summaryPositions.toList()..sort()));
    await tester.tap(find.text('1 Solo update'));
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
    final indicatorX = tester.getCenter(indicator).dx;
    final partial = tester.getRect(card);
    await drag.moveBy(const Offset(-90, 0));
    await tester.pump();
    expect(tester.getRect(card).left, lessThan(partial.left));
    expect(
      tester.widget<CircularProgressIndicator>(indicator).value!,
      greaterThan(initialProgress),
    );
    expect(tester.getCenter(indicator).dx, closeTo(indicatorX, .01));
    expect(tester.getSize(indicator), const Size.square(44));
    await drag.moveBy(const Offset(-260, 0));
    await tester.pump();
    expect(tester.widget<CircularProgressIndicator>(indicator).value, 1);
    await drag.up();
    await tester.pumpAndSettle();
    expect(
      reads
          .read(readStateProvider)
          .effectiveTimestamp(activityContextKey('Walkthrough prep')),
      100,
    );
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
    testWidgets('Reply opens the conversation at $id with composer focus', (
      tester,
    ) async {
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
      final reply = find.descendant(of: card, matching: find.text('Reply'));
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
    });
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
        final target = forum
            ? find.descendant(
                of: find.ancestor(of: message, matching: find.byType(Card)),
                matching: find.text('Reply'),
              )
            : message;
        await tester.ensureVisible(target);
        await tester.tap(target);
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

  testWidgets('a plain Home forum reply tap opens the forum', (tester) async {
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
    expect(find.byType(ForumThreadPage), findsNothing);
    expect(find.byType(ForumPostsView), findsOneWidget);
  });

  testWidgets('Reply on a Home forum card reads it', (tester) async {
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
    final reply = find.descendant(
      of: find.ancestor(of: message, matching: find.byType(Card)),
      matching: find.text('Reply'),
    );
    await tester.ensureVisible(reply);
    await tester.tap(reply);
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

  testWidgets('rotating the open Duo keeps Home scrolled', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    await _openHome(
      tester,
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
    final card = find.ancestor(
      of: find.text('Update in Walkthrough prep'),
      matching: find.byType(Card),
    );
    final reply = find.descendant(of: card, matching: find.text('Reply'));
    await tester.scrollUntilVisible(
      reply,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(reply), alignment: .5);
    await tester.pumpAndSettle();
    final button = tester.widget<TextButton>(
      find.ancestor(of: reply, matching: find.byType(TextButton)).first,
    );
    expect(
      button.style!.backgroundColor!.resolve({}),
      AppTheme.light().colorScheme.surfaceContainerHighest,
    );
    await tester.tap(reply);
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
    final threadReply = find.descendant(
      of: find.ancestor(
        of: find.text('Keep the wide shot.'),
        matching: find.byType(Card),
      ),
      matching: find.text('Reply'),
    );
    await tester.scrollUntilVisible(
      threadReply,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(tester.element(threadReply), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(threadReply);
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
    expect(chatPage, findsNothing);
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
    final reply = tester.getRect(
      find.descendant(
        of: card,
        matching: find.widgetWithText(TextButton, 'Reply'),
      ),
    );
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
    final button = find.descendant(
      of: card,
      matching: find.widgetWithText(TextButton, 'Reply'),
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
      await tester.tap(find.text('1 thread reply'));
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
        channelPageBuilder: (_) => const SizedBox(),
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
      await tester.tap(find.text('1 thread reply'));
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
      await tester.tap(find.text('1 thread reply'));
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
      expect(more, findsNothing);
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

  testWidgets('Home shows summary links and cards without an options button', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(500, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final pane = ConversationPaneController();
    await _openHome(tester, pane: pane);
    expect(find.text('Honey · #mobile'), findsNothing);
    expect(find.text('Reply'), findsWidgets);
    final count = find.text('1 thread reply');
    final total = find.text('You have 3 updates.');
    expect(tester.widget<Text>(count).style?.fontSize, 16);
    expect(tester.getTopLeft(count).dx, tester.getTopLeft(total).dx);
    await tester.tap(count);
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
    await tester.tap(find.text('1 thread reply'));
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
        await tester.tap(find.text('1 thread reply'));
        await tester.pumpAndSettle();
        expect(find.text('Loading original message…'), findsOneWidget);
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
