import 'package:buzz/features/activity/inbox_local_state_provider.dart';
import 'package:buzz/features/activity/inbox_unread_provider.dart';
import 'package:buzz/shared/read_state/thread_follows_format.dart';
import 'package:buzz/shared/widgets/agent_navigation_icon.dart';
import 'package:buzz/shared/widgets/inbox_read_swipe.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/rendering.dart';
import 'package:buzz/shared/widgets/ios_message_create_button.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';

import 'package:flutter/foundation.dart';
import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/activity/inbox_item.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/shared/drafts/compose_drafts_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/shared/activity/thread_participation.dart';
import 'package:buzz/features/activity/reminders_provider.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/message_content.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/thread_follows/thread_follows_provider.dart';
import 'package:buzz/shared/identity_names/identity_names.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/reminders/reminder_service.dart' as reminder;
import 'package:buzz/shared/profile/profile_snapshot.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/anchored_popover_menu.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:buzz/shared/widgets/avatar_image.dart';
import 'package:buzz/shared/widgets/avatar_shape.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/thread_ids.dart';
import '../../helpers/top_level_header_expectations.dart';

part 'activity_page_test/tabs_journey.dart';
part 'activity_page_test/top_level_header_journey.dart';

Finder _unreadRow(String id) => find.ancestor(
  of: find.byKey(ValueKey('inbox-row-$id')),
  matching: find.byWidgetPredicate(
    (widget) => widget is InboxReadSwipe && !widget.isRead,
  ),
);

void main() {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final testMention = FeedItem(
    id: 'm1',
    kind: 9,
    pubkey: 'a11ce00000000000000000000000000000000000000000000000000000000000',
    content: 'Hey check this out',
    createdAt: now - 120,
    channelId: 'ch1',
    channelName: 'general',
    tags: const [],
    category: 'mention',
  );

  final testThreadReply = FeedItem(
    id: 'a1',
    kind: 9,
    pubkey: 'bob_pk',
    content: 'Deployed the fix',
    createdAt: now - 3600,
    channelId: 'ch2',
    channelName: 'engineering',
    tags: const [
      ['e', threadIdRoot1, '', 'root'],
      ['e', threadIdRoot1, '', 'reply'],
    ],
    category: 'activity',
  );

  final testAgent = FeedItem(
    id: 'ag1',
    kind: 43004,
    pubkey: 'agent_pk',
    content: 'Job completed successfully',
    createdAt: now - 60,
    channelId: 'ch1',
    channelName: 'general',
    tags: const [],
    category: 'agent_activity',
  );

  final testFeed = HomeFeedResponse(
    mentions: [testMention],
    needsAction: const [],
    activity: [testThreadReply],
    agentActivity: [testAgent],
  );

  final testChannels = [
    Channel(
      id: 'ch1',
      name: 'general',
      channelType: 'stream',
      visibility: 'open',
      description: '',
      createdBy: 'x',
      createdAt: DateTime(2025),
      memberCount: 5,
      isMember: true,
    ),
    Channel(
      id: 'ch2',
      name: 'engineering',
      channelType: 'stream',
      visibility: 'open',
      description: '',
      createdBy: 'x',
      createdAt: DateTime(2025),
      memberCount: 3,
      isMember: true,
    ),
  ];

  final testUsers = <String, UserProfile>{
    'a11ce00000000000000000000000000000000000000000000000000000000000':
        const UserProfile(
          pubkey:
              'a11ce00000000000000000000000000000000000000000000000000000000000',
          displayName: 'Alice',
          nip05Handle: 'alice@example.com',
        ),
    'bob_pk': const UserProfile(pubkey: 'bob_pk', displayName: 'Bob'),
    'agent_pk': const UserProfile(pubkey: 'agent_pk', displayName: 'Scout'),
  };

  Future<Widget> buildTestable({
    bool withPane = false,
    bool stickyDates = false,
    Provider<List<Channel>>? manualChannels,
    HomeFeedResponse? feed,
    ActivityNotifier Function()? activityNotifier,
    Map<String, UserProfile>? users,
    Map<String, int> readContexts = const {},
    Map<String, String> forced = const {},
    List<Channel>? channels,
    Set<String> hiddenDmIds = const {},
    TextScaler? textScaler,
    EdgeInsets mediaPadding = EdgeInsets.zero,
    ValueListenable<int>? tabReselection,
    List<ComposeDraft> drafts = const [],
    List<Reminder> reminders = const [],
    RemindersNotifier Function()? remindersNotifier,
    Set<String> knownAgentPubkeys = const {},
    Override? knownAgents,
    List<Override> overrides = const [],
    UserCacheNotifier Function()? userCache,
    TextDirection textDirection = TextDirection.ltr,
    Provider<List<AttentionGroup>?>? groups,
    ValueNotifier<String>? senderFilter,
    ValueNotifier<ActivitySort>? sortOrder,
    bool tab = false,
    Widget? segments,
    ValueNotifier<InboxFilter>? typeFilter,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    return ProviderScope(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        activityProvider.overrideWith(
          activityNotifier ?? () => _FakeActivityNotifier(feed ?? testFeed),
        ),
        channelsProvider.overrideWith(
          () => _FakeChannelsNotifier(channels ?? testChannels, hiddenDmIds),
        ),
        userCacheProvider.overrideWith(
          userCache ?? () => _FakeUserCacheNotifier(users ?? testUsers),
        ),
        knownAgents ??
            knownAgentPubkeysProvider.overrideWithValue(knownAgentPubkeys),
        readStateProvider.overrideWith(
          () => _FakeReadStateNotifier(readContexts, forced),
        ),
        composeDraftsProvider.overrideWith(
          () => _FakeComposeDraftsNotifier(drafts),
        ),
        remindersProvider.overrideWith(
          remindersNotifier ?? () => _FakeRemindersNotifier(reminders),
        ),
        ...overrides,
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: textScaler, padding: mediaPadding),
          child: Directionality(textDirection: textDirection, child: child!),
        ),
        home: withPane
            ? AdaptiveConversationDestination(
                child: ActivityPage(tabReselection: tabReselection),
              )
            : ActivityPage(
                tabReselection: tabReselection,
                // As a top-level tab, Activity gets the shared header.
                showClose: !tab,
                attentionGroups: groups,
                senderFilter: senderFilter,
                sortOrder: sortOrder,
                segmentControl: segments,
                stickyDates: stickyDates,
                manualChannels: manualChannels,
                typeFilter: typeFilter,
                leading: tab
                    ? const SizedBox.square(
                        key: ValueKey('tab-leading'),
                        dimension: 44,
                      )
                    : null,
                actions: tab
                    ? const [
                        SizedBox.square(
                          key: ValueKey('tab-action'),
                          dimension: 44,
                        ),
                      ]
                    : const [],
              ),
      ),
    );
  }

  testWidgets(
    'unfolded portrait aligns Activity and Close beside the status cluster',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(669, 951);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        IosNavigationMetricsHost(
          child: await buildTestable(
            mediaPadding: const EdgeInsets.only(top: 82),
          ),
        ),
      );
      IosNavigationMetrics.updatePortraitHeader(
        tester.element(find.byType(ActivityPage)),
        [669, 951, 0, 20, 535, 56],
      );
      await tester.pumpAndSettle();
      expect(tester.getCenter(find.byTooltip('Close activity')).dy, 48);
      expect(tester.getCenter(find.text('Activity')).dy, 48);
      expect(
        tester.getSize(find.byKey(const ValueKey('activity-filters'))).width,
        669,
      );
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  for (final hasRail in [true, false]) {
    testWidgets(
      'expanded iOS Activity Close is in the rail only when present ($hasRail)',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(951, 669);
        tester.view.viewPadding = FakeViewPadding(right: hasRail ? 76 : 0);
        addTearDown(tester.view.reset);
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        await tester.pumpWidget(await buildTestable(withPane: true));
        await tester.pumpAndSettle();
        final railClose = find.byKey(
          const ValueKey('duo-toolbar-Close activity'),
        );
        final inlineClose = find.byTooltip('Close activity');
        final nativeHeader = find.byType(FrostedAppBar);
        final title = find.text('Activity');
        expect(title, findsOneWidget);
        if (hasRail) {
          expect(railClose, findsOneWidget);
          final bar = tester.widget<IosNavigationBar>(
            find.descendant(
              of: railClose,
              matching: find.byType(IosNavigationBar),
            ),
          );
          expect(bar.leading!.label, 'Close activity');
          expect(bar.leading!.symbol, 'xmark');
          expect(inlineClose, findsNothing);
          final header = tester.widget<FrostedAppBar>(nativeHeader);
          expect(header.railOnly, isTrue);
          expect(header.nativeTitle, isEmpty);
          expect(tester.getRect(title).left, Grid.gutter);
        } else {
          expect(railClose, findsNothing);
          expect(nativeHeader, findsNothing);
          expect(inlineClose, findsOneWidget);
          expect(
            tester.getRect(title).left,
            greaterThan(tester.getRect(inlineClose).right),
          );
        }
        final titleStyle = tester.widget<Text>(title).style!;
        expect(titleStyle.fontSize, 22);
        expect(titleStyle.fontWeight, FontWeight.w600);
        await tester.pumpWidget(const SizedBox());
        debugDefaultTargetPlatformOverride = null;
      },
    );
  }

  for (final (name, platform, size, safeTop, viewPadding, headerTop) in [
    (
      'iOS Duo cover',
      TargetPlatform.iOS,
      const Size(466, 678),
      0.0,
      const FakeViewPadding(right: 84, bottom: 34),
      24.0,
    ),
    (
      'iOS Duo wide',
      TargetPlatform.iOS,
      const Size(951, 669),
      0.0,
      const FakeViewPadding(right: 84, bottom: 34),
      24.0,
    ),
    (
      'iOS phone',
      TargetPlatform.iOS,
      const Size(402, 874),
      62.0,
      const FakeViewPadding(top: 62, bottom: 34),
      8.0,
    ),
    (
      'Android with a side inset',
      TargetPlatform.android,
      const Size(466, 678),
      0.0,
      const FakeViewPadding(right: 84, bottom: 34),
      8.0,
    ),
  ]) {
    testWidgets('Activity header clears the top edge on $name', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewPadding = viewPadding;
      addTearDown(tester.view.reset);
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await tester.pumpWidget(
        await buildTestable(
          withPane: true,
          mediaPadding: EdgeInsets.only(top: safeTop),
        ),
      );
      await tester.pumpAndSettle();
      final title = find.text('Activity');
      final row = tester.getRect(
        find.ancestor(of: title, matching: find.byType(Row)).first,
      );
      expect(row.top, safeTop + headerTop);
      expect(tester.getRect(title).center.dy, row.center.dy);
      final inlineClose = find.byTooltip('Close activity');
      if (size.width < 600) {
        expect(tester.getRect(inlineClose).center.dy, row.center.dy);
      } else {
        // Close moves to the rail in the wide layout.
        expect(inlineClose, findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });
  }

  _activityTabJourneys(
    ({Set<String> knownAgentPubkeys = const {}, TextScaler? textScaler}) =>
        buildTestable(
          knownAgentPubkeys: knownAgentPubkeys,
          textScaler: textScaler,
        ),
  );

  _activityTopLevelHeaderJourneys(
    ({feed, mediaPadding = EdgeInsets.zero}) =>
        buildTestable(tab: true, feed: feed, mediaPadding: mediaPadding),
  );

  testWidgets('shows loading skeleton while feed loads', (tester) async {
    await tester.pumpWidget(
      await buildTestable(activityNotifier: _PendingActivityNotifier.new),
    );
    // Single pump - don't settle, the future never completes.
    await tester.pump();

    expect(find.byType(Container), findsWidgets);
    expect(find.text('Hey check this out'), findsNothing);
  });

  testWidgets('shows empty state when feed is empty', (tester) async {
    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: const [],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No activity yet'), findsOneWidget);
  });

  testWidgets(
    'Activity keeps its header above the clipped feed at large text',
    (tester) async {
      await tester.pumpWidget(
        await buildTestable(textScaler: const TextScaler.linear(2)),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('Close activity'), findsOneWidget);
      expect(find.byTooltip('Back'), findsNothing);
      expect(find.byType(FrostedAppBar), findsNothing);
      final filters = find.byKey(const ValueKey('activity-filters'));
      final viewport = find.byKey(const ValueKey('activity-content-viewport'));
      final cutoff = tester.getBottomLeft(filters).dy;
      expect(tester.getTopLeft(viewport).dy, cutoff);
      expect(
        tester.getBottomLeft(find.text('Activity')).dy,
        lessThanOrEqualTo(tester.getTopLeft(filters).dy),
      );
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(viewport).dy, cutoff);
      expect(tester.getBottomLeft(filters).dy, cutoff);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('keeps footer clearance inside the scrollable content', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildTestable(mediaPadding: const EdgeInsets.only(bottom: 88)),
    );
    await tester.pumpAndSettle();

    final padding = tester.widget<SliverPadding>(
      find.descendant(
        of: find.byType(CustomScrollView),
        matching: find.byType(SliverPadding),
      ),
    );
    expect(padding.padding, const EdgeInsets.fromLTRB(0, Grid.xxs, 0, 96));
  });

  testWidgets('scrolls Activity to the top when its tab is selected again', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 180);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final type = ValueNotifier(InboxFilter.all);
    final sender = ValueNotifier('Anyone');
    final view = ValueNotifier(ActivitySort.unreadFirst);
    addTearDown(view.dispose);
    addTearDown(type.dispose);
    addTearDown(sender.dispose);
    final tabReselection = ValueNotifier(0);
    addTearDown(tabReselection.dispose);
    await tester.pumpWidget(
      await buildTestable(
        tabReselection: tabReselection,
        tab: true,
        typeFilter: type,
        segments: Builder(
          builder: (context) => GestureDetector(
            onTap: () => showActivityFilters(context, type, sender, view),
            child: const SizedBox(height: 32, child: Text('Segments')),
          ),
        ),
        mediaPadding: const EdgeInsets.only(top: 20),
        drafts: [
          for (var i = 0; i < 12; i++)
            ComposeDraft(
              key: 'ch1:draft-$i',
              channelId: 'ch1',
              threadHeadId: 'draft-$i',
              text: 'Draft $i',
              updatedAt: 1700000000 - i,
            ),
        ],
        reminders: [
          for (var i = 0; i < 12; i++)
            Reminder(
              id: 'reminder-$i',
              notBefore: 1700000000 + i,
              status: 'pending',
              target: null,
              note: 'Reminder $i',
              createdAt: 1690000000,
              eventId: 'reminder-event-$i',
            ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    ScrollPosition position() => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('activity-filters')).hitTestable(),
      findsNothing,
    );
    expect(find.text('Segments').hitTestable(), findsNothing);
    expect(
      find.byKey(const ValueKey('tab-leading')).hitTestable(),
      findsNothing,
    );
    tabReselection.value++;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 130));

    expect(
      scrollable.position.pixels,
      lessThan(scrollable.position.maxScrollExtent),
    );
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, scrollable.position.minScrollExtent);

    expect(find.text('Segments').hitTestable(), findsOneWidget);
    // Drafts and Reminders are separate lists, so each opens at its top
    // instead of at the last list's offset.
    tester.view.physicalSize = const Size(320, 360);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Segments'));
    await tester.pumpAndSettle();
    final drafts = find.byKey(const ValueKey('activity-choice-Drafts'));
    await tester.ensureVisible(drafts);
    await tester.pumpAndSettle();
    await tester.tap(drafts);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Apply filters'));
    await tester.pumpAndSettle();

    expect(find.text('Draft 0'), findsOneWidget);
    expect(position().maxScrollExtent, greaterThan(0));
    expect(position().pixels, position().minScrollExtent);
  });

  testWidgets('with no rows, Activity offers Retry when a source failed', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: const [],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
          complete: false,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No activity yet'), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('shows error view with retry button', (tester) async {
    await tester.pumpWidget(
      await buildTestable(activityNotifier: _ErrorActivityNotifier.new),
    );
    await tester.pumpAndSettle();

    expect(find.text('Failed to load activity'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  final phones = TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
  });
  testWidgets('activity popovers use the platform menu and motion', (
    tester,
  ) async {
    await tester.pumpWidget(await buildTestable());
    await tester.pumpAndSettle();

    final filterTrigger = find.byKey(const ValueKey('activity-sender-menu'));
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final menu = tester.widget<IosMessageCreateButton>(filterTrigger);
      expect(menu.label, 'Anyone');
      expect(menu.actions.map((action) => action.label), [
        'Anyone',
        'People',
        'Agents',
      ]);
      expect(menu.selectedIndex, 0);
      menu.actions.last.onPressed!();
      await tester.pumpAndSettle();
      expect(
        tester.widget<IosMessageCreateButton>(filterTrigger).label,
        'Agents',
      );
      return;
    }
    expect(
      tester.getSize(filterTrigger).height,
      greaterThanOrEqualTo(Grid.xl),
      reason: 'The Activity filter trigger must keep a 48dp touch target.',
    );

    await tester.ensureVisible(filterTrigger);
    await tester.pumpAndSettle();
    await tester.tap(filterTrigger);
    await tester.pump();

    final surface = find.byKey(const ValueKey('activity-sender-popover'));
    final fade = find.byKey(const ValueKey('activity-popover-fade'));
    final scale = find.byKey(const ValueKey('activity-popover-scale'));
    expect(surface, findsOneWidget);
    expect(fade, findsOneWidget);
    expect(scale, findsOneWidget);

    final initialSize = tester.getSize(surface);
    final initialFade = tester.widget<FadeTransition>(fade);
    final initialScale = tester.widget<ScaleTransition>(scale);
    expect(initialSize.width, 240);
    expect(initialFade.opacity.value, lessThan(1));
    expect(initialScale.scale.value, greaterThanOrEqualTo(0.96));
    expect(initialScale.scale.value, lessThan(1));
    expect(initialScale.alignment, Alignment.topLeft);

    await tester.pump(const Duration(milliseconds: 75));

    final movingFade = tester.widget<FadeTransition>(fade);
    final movingScale = tester.widget<ScaleTransition>(scale);
    expect(movingFade.opacity.value, greaterThan(0));
    expect(movingFade.opacity.value, lessThan(1));
    expect(movingScale.scale.value, greaterThan(0.96));
    expect(movingScale.scale.value, lessThan(1));
    expect(tester.getSize(surface), initialSize);

    await tester.pump(const Duration(milliseconds: 75));
    expect(tester.widget<FadeTransition>(fade).opacity.value, 1);
    expect(tester.widget<ScaleTransition>(scale).scale.value, 1);
    expect(tester.getSize(surface), initialSize);

    final material = tester.widget<Material>(surface);
    final shape = material.shape! as RoundedRectangleBorder;
    expect(shape.borderRadius, BorderRadius.circular(24));
    expect(shape.side, BorderSide.none);
    expect(material.elevation, 3);
    expect(
      material.shadowColor,
      appPopoverShadowColor(tester.element(surface)),
    );
    expect(material.surfaceTintColor, Colors.transparent);
    expect(material.clipBehavior, Clip.antiAlias);

    final rows = find.descendant(
      of: surface,
      matching: find.byType(AppMenuRow),
    );
    expect(rows, findsNWidgets(3));
    final current = rows.evaluate().singleWhere(
      (e) => (e.widget as AppMenuRow).selected,
    );
    expect((current.widget as AppMenuRow).label, 'Anyone');
    final check = find.descendant(
      of: surface,
      matching: find.byIcon(BuzzIcons.check),
    );
    expect(check, findsOneWidget);
    expect(
      tester.getTopRight(check).dx,
      closeTo(tester.getTopRight(surface).dx - appMenuInset - Grid.twelve, 1),
    );
    for (final row in rows.evaluate()) {
      expect(
        tester.getSize(find.byWidget(row.widget)).height,
        greaterThanOrEqualTo(Grid.xl),
      );
      final ink = tester.widget<Ink>(
        find.descendant(
          of: find.byWidget(row.widget),
          matching: find.byType(Ink),
        ),
      );
      expect((ink.decoration as BoxDecoration).color, isNull);
    }

    await tester.tap(
      find.descendant(of: surface, matching: find.text('Anyone')),
    );
    await tester.pumpAndSettle();
  }, variant: phones);

  testWidgets('rows lead with sender, contextual label, and preview', (
    tester,
  ) async {
    await tester.pumpWidget(await buildTestable());
    await tester.pumpAndSettle();

    // Sender names resolved from the user cache.
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('alice@example.com'), findsNothing);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('Scout'), findsOneWidget);

    expect(
      find.byKey(const ValueKey('activity-section-Unread')),
      findsOneWidget,
    );
    final chip = find.byKey(const ValueKey('activity-destination-m1'));
    final destination = find.descendant(
      of: chip,
      matching: find.text('general'),
    );
    expect(destination, findsOneWidget);
    expect(find.text('engineering'), findsOneWidget);
    expect(find.byIcon(BuzzIcons.atSign), findsOneWidget);
    expect(find.byIcon(BuzzIcons.messagesSquare), findsNothing);
    expect(
      tester
          .getTopRight(find.byKey(const ValueKey('activity-timestamp-m1')))
          .dx,
      greaterThan(tester.getTopRight(find.text('Alice')).dx),
    );

    // Message previews.
    expect(find.textContaining('Hey check this out'), findsOneWidget);
    expect(find.textContaining('Deployed the fix'), findsOneWidget);

    // Activity rows use their conversation-oriented scale.
    final senderText = tester.widget<Text>(find.text('Alice'));
    final theme = Theme.of(tester.element(find.text('Alice')));
    final time = find.byKey(const ValueKey('activity-timestamp-m1'));
    expect(tester.getCenter(chip).dy, closeTo(tester.getCenter(time).dy, 1));
    expect(
      tester.getTopLeft(time).dx - tester.getTopRight(chip).dx,
      greaterThanOrEqualTo(12),
    );
    expect(tester.widget<Text>(destination).overflow, TextOverflow.ellipsis);
    expect(
      tester.widget<Text>(destination).style?.color,
      theme.colorScheme.onSurfaceVariant,
    );
    expect(
      senderText.style,
      chatBodyTextStyle.copyWith(
        color: theme.colorScheme.onSurface,
        fontWeight: FontWeight.w500,
      ),
    );
    final timestampText = tester.widget<Text>(
      find.byKey(const ValueKey('activity-timestamp-m1')),
    );
    expect(timestampText.style?.fontSize, activityTimestampTextStyle.fontSize);
    expect(timestampText.style?.fontWeight, FontWeight.w400);
    expect(
      timestampText.style?.fontSize,
      lessThan(senderText.style!.fontSize!),
    );

    for (final id in ['m1', 'a1', 'ag1']) {
      final badge = find.byKey(ValueKey('activity-badge-$id'));
      expect(tester.getSize(badge), const Size.square(24));
      final decoration =
          tester.widget<Container>(badge).decoration! as ShapeDecoration;
      expect(decoration.color, theme.colorScheme.surfaceContainerHighest);
      if (id == 'a1') {
        final spool = find.descendant(
          of: badge,
          matching: find.byType(SvgPicture),
        );
        expect(tester.getSize(spool), const Size.square(16));
        final svg = tester.widget<SvgPicture>(spool);
        expect(
          (svg.bytesLoader as SvgAssetLoader).assetName,
          'ios/Runner/Assets.xcassets/thread-spool.imageset/icon.svg',
        );
        expect(
          svg.colorFilter,
          ColorFilter.mode(theme.colorScheme.onSurface, BlendMode.srcIn),
        );
        continue;
      }
      if (id == 'ag1') {
        final mark = tester.widget<AgentNavigationIcon>(
          find.descendant(
            of: badge,
            matching: find.byType(AgentNavigationIcon),
          ),
        );
        expect(mark.size, 16);
        expect(mark.color, theme.colorScheme.onSurface);
        continue;
      }
      final icon = tester.widget<Icon>(
        find.descendant(of: badge, matching: find.byType(Icon)),
      );
      expect(icon.size, 16);
      expect(icon.color, theme.colorScheme.onSurface);
    }
    final avatars = tester.widgetList<AvatarImage>(find.byType(AvatarImage));
    expect(avatars, isNotEmpty);
    expect(
      avatars.every((avatar) => avatar.radius == activityAvatarSize / 2),
      isTrue,
    );

    final previews = tester.widgetList<MessagePreview>(
      find.byType(MessagePreview),
    );
    expect(previews, isNotEmpty);
    expect(
      previews.every(
        (preview) =>
            preview.maxLines == 2 &&
            preview.plainReferences &&
            preview.baseStyle ==
                chatBodyTextStyle.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
      ),
      isTrue,
    );
  });

  testWidgets('blank cached sender names fall back to the compact npub', (
    tester,
  ) async {
    // Relay profiles can cache blank display names (empty and
    // whitespace-only) unchanged, so the sender must resolve through the
    // shared nonblank-name label contract: the row shows the compact npub
    // of the a11ce key instead of a blank author label. Binds the production
    // seam — the sender resolves through the user cache exactly as the live
    // page does. Keyed remounts keep each ProviderScope (and its user-cache
    // override) fresh between scenarios, so each iteration actually
    // consumes its own blank-name fixture.
    const sender =
        'a11ce00000000000000000000000000000000000000000000000000000000000';
    for (final blankName in const ['', '   ']) {
      await tester.pumpWidget(
        KeyedSubtree(
          key: ValueKey('blank-sender-${blankName.length}'),
          child: await buildTestable(
            users: {
              ...testUsers,
              sender: UserProfile(pubkey: sender, displayName: blankName),
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(blankName), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('inbox-row-m1')),
          matching: find.text('npub15yw…ccpw'),
        ),
        findsOneWidget,
      );
    }
  });

  testWidgets('same-name senders get their channel\'s contextual label', (
    tester,
  ) async {
    // Another ch1 member shares the sender's name, so the row must use the
    // channel's disambiguated label rather than the bare profile name.
    const sender =
        'a11ce00000000000000000000000000000000000000000000000000000000000';
    const twin =
        'b0b0000000000000000000000000000000000000000000000000000000000000';
    final members = [
      for (final pubkey in const [sender, twin])
        ChannelMember(pubkey: pubkey, role: 'member', joinedAt: DateTime(2025)),
    ];
    final users = {
      ...testUsers,
      sender: const UserProfile(pubkey: sender, displayName: 'Scout'),
      twin: const UserProfile(pubkey: twin, displayName: 'Scout'),
    };
    await tester.pumpWidget(
      await buildTestable(
        users: users,
        overrides: [
          channelMembersProvider('ch1').overrideWith((ref) async => members),
        ],
      ),
    );
    await tester.pumpAndSettle();

    final expected = IdentityNameSources(
      profiles: users,
    ).scope(const [sender, twin]).labelFor(sender);
    expect(expected, isNot('Scout'));
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('inbox-row-m1')),
        matching: find.textContaining(expected),
      ),
      findsWidgets,
    );
  });

  testWidgets('directory-known Activity authors use agent avatars', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildTestable(knownAgentPubkeys: const {'bob_pk'}),
    );
    await tester.pumpAndSettle();

    final agentRow = find.byKey(const ValueKey('inbox-row-a1'));
    final agentAvatar = tester.widget<AvatarImage>(
      find.descendant(of: agentRow, matching: find.byType(AvatarImage)),
    );
    final humanRow = find.byKey(const ValueKey('inbox-row-m1'));
    final humanAvatar = tester.widget<AvatarImage>(
      find.descendant(of: humanRow, matching: find.byType(AvatarImage)),
    );
    expect(agentAvatar.isAgent, isTrue);
    expect(humanAvatar.isAgent, isFalse);
    for (final (id, isAgent) in [('a1', true), ('m1', false)]) {
      final badge = find.byKey(ValueKey('activity-badge-$id'));
      final fill =
          tester.widget<Container>(badge).decoration! as ShapeDecoration;
      final gap =
          tester
                  .widget<DecoratedBox>(
                    find
                        .ancestor(
                          of: badge,
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as ShapeDecoration;
      expect(fill.shape, avatarShape(isAgent: isAgent));
      expect(gap.shape, fill.shape);
    }
  });

  testWidgets(
    'switching filters while reopening a DM keeps the tapped destination',
    (tester) async {
      final self = '1' * 64;
      final actions = _HeldDmActions();
      await tester.pumpWidget(
        await buildTestable(
          feed: HomeFeedResponse(
            mentions: [testMention],
            needsAction: const [],
            activity: const [],
            agentActivity: const [],
          ),
          channels: const [],
          hiddenDmIds: const {'ch1'},
          overrides: [
            myPubkeyProvider.overrideWithValue(self),
            channelMembersProvider('ch1').overrideWith(
              (ref) async => [
                for (final key in [self, testMention.pubkey])
                  ChannelMember(
                    pubkey: key,
                    role: 'member',
                    joinedAt: DateTime(2025),
                  ),
              ],
            ),
            channelActionsProvider.overrideWithValue(actions),
          ],
        ),
      );
      await tester.pumpAndSettle();
      ProviderScope.containerOf(
        tester.element(find.byType(ActivityPage)),
      ).read(threadParticipationProvider).publish(self, {testMention.id});
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inbox-row-m1')));
      await tester.pumpAndSettle();
      expect(actions.started, isTrue);
      await _chooseActivityType(tester, 'Threads');
      actions.result.complete(
        Channel(
          id: 'ch1',
          name: 'dm',
          channelType: 'dm',
          visibility: 'private',
          description: '',
          createdBy: self,
          createdAt: DateTime(2025),
          memberCount: 2,
          isMember: true,
          participants: [testMention.pubkey],
        ),
      );
      await tester.pumpAndSettle();
      final page = tester.widget<ChannelDetailPage>(
        find.byType(ChannelDetailPage),
      );
      expect(page.initialMessageId, testMention.id);
      expect(page.initialThreadRootId, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  for (final (hidden, thread) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    testWidgets(
      thread
          ? 'an unrelated manual mark allows one frontier for 900 replies'
          : hidden
          ? 'a grouped DM swipe preserves a hidden manual unread post'
          : 'People reads a complete 900-message DM with one frontier',
      (tester) async {
        final dmChannel = Channel(
          id: 'dm1',
          name: 'dm',
          channelType: 'dm',
          visibility: 'private',
          description: '',
          createdBy: 'x',
          createdAt: DateTime(2025),
          memberCount: 2,
          isMember: true,
          participants: const ['Alice'],
        );
        FeedItem dmMessage(String id, int age) => FeedItem(
          id: id,
          kind: 9,
          pubkey:
              'a11ce00000000000000000000000000000000000000000000000000000000000',
          content: 'dm body $id',
          createdAt: now - age,
          channelId: 'dm1',
          channelName: '',
          tags: thread
              ? const [
                  ['e', threadIdRoot1, '', 'reply'],
                ]
              : const [],
          category: 'activity',
        );

        final messages = [
          for (int i = 0; i < (hidden ? 1 : 900); i++) dmMessage('m-$i', i + 1),
        ];
        final sender = ValueNotifier(hidden ? 'Anyone' : 'People');
        addTearDown(sender.dispose);
        await tester.pumpWidget(
          await buildTestable(
            senderFilter: sender,
            forced: hidden || thread
                ? const {'msg:older': 'dm1'}
                : const {'dm1': 'dm1'},
            channels: [dmChannel],
            feed: HomeFeedResponse(
              mentions: const [],
              needsAction: const [],
              activity: messages,
              agentActivity: const [],
            ),
            groups: Provider<List<AttentionGroup>?>(
              (_) => [(events: messages, soloMarks: const <String, int>{})],
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.drag(_unreadRow('m-0'), const Offset(-600, 0));
        await tester.pumpAndSettle();
        final reads = ProviderScope.containerOf(
          tester.element(find.byType(ActivityPage)),
        ).read(readStateProvider).contexts;
        expect(reads, {
          if (hidden)
            'msg:m-0': now - 1
          else if (thread)
            threadContextKey(threadIdRoot1): now - 1
          else
            'dm1': now - 1,
        });
      },
    );
  }
  testWidgets('multiple top-level messages in one DM render one row', (
    tester,
  ) async {
    final dmChannel = Channel(
      id: 'dm1',
      name: 'dm',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: 'x',
      createdAt: DateTime(2025),
      memberCount: 2,
      isMember: true,
      participants: const ['Alice'],
    );
    FeedItem dmMessage(String id, int age) => FeedItem(
      id: id,
      kind: 9,
      pubkey:
          'a11ce00000000000000000000000000000000000000000000000000000000000',
      content: 'dm body $id',
      createdAt: now - age,
      channelId: 'dm1',
      channelName: '',
      tags: const [],
      category: 'activity',
    );

    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: const [],
          needsAction: const [],
          activity: [dmMessage('dm-a', 300), dmMessage('dm-b', 200)],
          agentActivity: const [],
        ),
        channels: [...testChannels, dmChannel],
      ),
    );
    await tester.pumpAndSettle();

    // One conversation row for the DM, represented by the latest message.
    expect(find.byKey(const ValueKey('inbox-row-dm-b')), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-row-dm-a')), findsNothing);
    expect(find.textContaining('dm body dm-b'), findsOneWidget);
    expect(find.textContaining('dm body dm-a'), findsNothing);
  });

  testWidgets('marking a DM row read covers replies under every thread root', (
    tester,
  ) async {
    final dmChannel = Channel(
      id: 'dm1',
      name: 'dm',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: 'x',
      createdAt: DateTime(2025),
      memberCount: 2,
      isMember: true,
      participants: const ['Alice'],
    );
    FeedItem reply(String id, String root, int age) => FeedItem(
      id: id,
      kind: 9,
      pubkey:
          'a11ce00000000000000000000000000000000000000000000000000000000000',
      content: 'dm reply $id',
      createdAt: now - age,
      channelId: 'dm1',
      channelName: '',
      tags: [
        ['e', root, '', 'root'],
        ['e', root, '', 'reply'],
      ],
      category: 'activity',
    );
    const rootA =
        'aaaa000000000000000000000000000000000000000000000000000000000001';
    const rootB =
        'bbbb000000000000000000000000000000000000000000000000000000000002';

    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: const [],
          needsAction: const [],
          activity: [reply('dm-r1', rootA, 300), reply('dm-r2', rootB, 200)],
          agentActivity: const [],
        ),
        channels: [...testChannels, dmChannel],
      ),
    );
    await tester.pumpAndSettle();
    expect(_unreadRow('dm-r2'), findsOneWidget);

    await tester.drag(
      find.byKey(const ValueKey('inbox-row-dm-r2')),
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();

    expect(_unreadRow('dm-r2'), findsNothing);
  });

  testWidgets(
    'sender filter keeps a person\'s message under a later agent reply',
    (tester) async {
      FeedItem threadEvent(String id, String pubkey, String body, int age) =>
          FeedItem(
            id: id,
            kind: 9,
            pubkey: pubkey,
            content: body,
            createdAt: now - age,
            channelId: 'ch1',
            channelName: 'general',
            tags: const [
              ['e', threadIdRoot1, '', 'root'],
              ['e', threadIdRoot1, '', 'reply'],
            ],
            category: 'mention',
          );

      await tester.pumpWidget(
        await buildTestable(
          knownAgentPubkeys: const {'agent_pk'},
          feed: HomeFeedResponse(
            mentions: [
              threadEvent('p1', 'bob_pk', 'person asks', 300),
              threadEvent('g1', 'agent_pk', 'agent answers', 200),
            ],
            needsAction: const [],
            activity: const [],
            agentActivity: const [],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('agent answers'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('People').last);
      await tester.pumpAndSettle();

      expect(find.textContaining('person asks'), findsOneWidget);
      expect(find.textContaining('agent answers'), findsNothing);
    },
  );

  testWidgets('Agents filter counts channel bot members as agents', (
    tester,
  ) async {
    FeedItem event(String id, String pubkey, String body, int age) => FeedItem(
      id: id,
      kind: 9,
      pubkey: pubkey,
      content: body,
      createdAt: now - age,
      channelId: 'ch1',
      channelName: 'general',
      tags: const [],
      category: 'mention',
    );

    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [
            event('b1', 'bot_pk', 'bot reports', 300),
            event('p1', 'bob_pk', 'person asks', 200),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
        overrides: [
          channelBotPubkeysProvider(
            'ch1',
          ).overrideWith((ref) async => {'bot_pk'}),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();

    expect(find.textContaining('bot reports'), findsOneWidget);
    expect(find.textContaining('person asks'), findsNothing);
  });

  testWidgets('Threads filter shows a DM reply, not a later DM message', (
    tester,
  ) async {
    final dmChannel = Channel(
      id: 'dm1',
      name: 'dm',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: 'x',
      createdAt: DateTime(2025),
      memberCount: 2,
      isMember: true,
      participants: const ['Alice'],
    );
    FeedItem dmEvent(
      String id,
      String body,
      int age,
      List<List<String>> tags,
    ) => FeedItem(
      id: id,
      kind: 9,
      pubkey:
          'a11ce00000000000000000000000000000000000000000000000000000000000',
      content: body,
      createdAt: now - age,
      channelId: 'dm1',
      channelName: '',
      tags: tags,
      category: 'activity',
    );

    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: const [],
          needsAction: const [],
          activity: [
            dmEvent('dm-reply', 'reply in thread', 300, const [
              ['e', threadIdRoot1, '', 'root'],
              ['e', threadIdRoot1, '', 'reply'],
            ]),
            dmEvent('dm-top', 'later top level', 200, const []),
          ],
          agentActivity: const [],
        ),
        channels: [...testChannels, dmChannel],
      ),
    );
    await tester.pumpAndSettle();
    await _chooseActivityType(tester, 'Threads');

    expect(find.textContaining('reply in thread'), findsOneWidget);
    expect(find.textContaining('later top level'), findsNothing);
  });

  testWidgets(
    'reading a DM reply under Threads leaves other DM messages unread',
    (tester) async {
      final dmChannel = Channel(
        id: 'dm1',
        name: 'dm',
        channelType: 'dm',
        visibility: 'private',
        description: '',
        createdBy: 'x',
        createdAt: DateTime(2025),
        memberCount: 2,
        isMember: true,
        participants: const ['Alice'],
      );
      FeedItem dmEvent(String id, int age, List<List<String>> tags) => FeedItem(
        id: id,
        kind: 9,
        pubkey:
            'a11ce00000000000000000000000000000000000000000000000000000000000',
        content: 'dm body $id',
        createdAt: now - age,
        channelId: 'dm1',
        channelName: '',
        tags: tags,
        category: 'activity',
      );

      await tester.pumpWidget(
        await buildTestable(
          feed: HomeFeedResponse(
            mentions: const [],
            needsAction: const [],
            activity: [
              dmEvent('dm-top', 300, const []),
              dmEvent('dm-reply', 200, const [
                ['e', threadIdRoot1, '', 'root'],
                ['e', threadIdRoot1, '', 'reply'],
              ]),
            ],
            agentActivity: const [],
          ),
          channels: [...testChannels, dmChannel],
        ),
      );
      await tester.pumpAndSettle();
      await _chooseActivityType(tester, 'Threads');
      await tester.drag(
        find.byKey(const ValueKey('inbox-row-dm-reply')),
        const Offset(-500, 0),
      );
      await tester.pumpAndSettle();
      expect(_unreadRow('dm-reply'), findsNothing);

      await _chooseActivityType(tester, 'All');
      expect(_unreadRow('dm-reply'), findsOneWidget);
    },
  );

  testWidgets(
    'reading a thread row under People leaves hidden agent replies unread',
    (tester) async {
      FeedItem threadEvent(String id, String pubkey, int age) => FeedItem(
        id: id,
        kind: 9,
        pubkey: pubkey,
        content: 'body $id',
        createdAt: now - age,
        channelId: 'ch1',
        channelName: 'general',
        tags: const [
          ['e', threadIdRoot1, '', 'root'],
          ['e', threadIdRoot1, '', 'reply'],
        ],
        category: 'mention',
      );

      await tester.pumpWidget(
        await buildTestable(
          knownAgentPubkeys: const {'agent_pk'},
          feed: HomeFeedResponse(
            mentions: [
              threadEvent('g1', 'agent_pk', 300),
              threadEvent('p1', 'bob_pk', 200),
            ],
            needsAction: const [],
            activity: const [],
            agentActivity: const [],
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> chooseSender(String label) async {
        await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      await chooseSender('People');
      await tester.drag(
        find.byKey(const ValueKey('inbox-row-p1')),
        const Offset(-500, 0),
      );
      await tester.pumpAndSettle();
      expect(_unreadRow('p1'), findsNothing);

      await chooseSender('Anyone');
      expect(_unreadRow('p1'), findsOneWidget);
      int? threadMarker() => ProviderScope.containerOf(
        tester.element(find.byType(ActivityPage)),
      ).read(readStateProvider).contexts[threadContextKey(threadIdRoot1)];
      // The synced marker stops short of the hidden agent reply.
      expect(threadMarker(), now - 301);

      await chooseSender('Agents');
      await tester.drag(
        find.byKey(const ValueKey('inbox-row-g1')),
        const Offset(-500, 0),
      );
      await tester.pumpAndSettle();
      // With the agent reply read too, the synced marker covers both.
      expect(threadMarker(), now - 200);
      await chooseSender('Anyone');
      expect(_unreadRow('p1'), findsNothing);
    },
  );

  testWidgets('sender filter preloads authors hidden under newer rows', (
    tester,
  ) async {
    final cache = _RecordingUserCacheNotifier(testUsers);
    FeedItem threadEvent(String id, String pubkey, int age) => FeedItem(
      id: id,
      kind: 9,
      pubkey: pubkey,
      content: 'body $id',
      createdAt: now - age,
      channelId: 'ch1',
      channelName: 'general',
      tags: const [
        ['e', threadIdRoot1, '', 'root'],
        ['e', threadIdRoot1, '', 'reply'],
      ],
      category: 'mention',
    );

    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [
            threadEvent('g1', 'owned_agent_pk', 300),
            threadEvent('p1', 'bob_pk', 200),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
        userCache: () => cache,
      ),
    );
    await tester.pumpAndSettle();
    expect(cache.preloaded, isNot(contains('owned_agent_pk')));

    await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').last);
    await tester.pumpAndSettle();

    expect(cache.preloaded, contains('owned_agent_pk'));
  });

  testWidgets('People preloads no author it hides as an agent', (tester) async {
    final cache = _RecordingUserCacheNotifier(testUsers);
    FeedItem threadEvent(String id, String pubkey, int age) => FeedItem(
      id: id,
      kind: 9,
      pubkey: pubkey,
      content: 'body $id',
      createdAt: now - age,
      channelId: 'ch1',
      channelName: 'general',
      tags: const [
        ['e', threadIdRoot1, '', 'root'],
        ['e', threadIdRoot1, '', 'reply'],
      ],
      category: 'mention',
    );

    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [
            threadEvent('g1', 'owned_agent_pk', 300),
            threadEvent('p1', 'bob_pk', 200),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
        knownAgentPubkeys: const {'owned_agent_pk'},
        userCache: () => cache,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('People').last);
    await tester.pumpAndSettle();

    expect(cache.preloaded, contains('bob_pk'));
    expect(cache.preloaded, isNot(contains('owned_agent_pk')));
  });

  testWidgets('People rechecks authors only a restored owner hides after the '
      'avatars shown load, shows one whose newer profile drops the owner, and '
      'saves the others for the next launch', (tester) async {
    final sender = ValueNotifier('People');
    addTearDown(sender.dispose);
    final person = 'a' * 64;
    final dropped = 'b' * 64;
    final owned = 'c' * 64;
    // The relay's profile of [dropped] is newer than the saved one and names
    // no owner.
    final session = _ProfileSession({
      for (final pubkey in [person, dropped]) pubkey: _profileEvent(pubkey),
    });
    final page = await buildTestable(
      feed: _mentionFeed([
        _feedMention('p1', person, 'ch1'),
        _feedMention('d1', dropped, 'ch1'),
        _feedMention('o1', owned, 'ch1'),
      ]),
      senderFilter: sender,
      userCache: UserCacheNotifier.new,
      overrides: _profileOverrides(session),
    );
    final storage = ProfileSnapshotStorage(
      await SharedPreferences.getInstance(),
    );
    final me = nostr.Keys(_SignedInConfig.secret).public;
    await storage.write(storage.capture(me, _SignedInConfig.relay), [
      for (final pubkey in [dropped, owned])
        (
          profile: UserProfile(
            pubkey: pubkey,
            displayName: 'Saved',
            ownerPubkey: me,
          ),
          createdAt: 1,
          eventId: 'v1',
        ),
    ]);

    await tester.pumpWidget(page);
    await tester.pump();
    expect(find.textContaining('body p1'), findsOneWidget);
    expect(find.textContaining('body d1'), findsNothing);
    await tester.pumpAndSettle();

    expect(session.asked.first, [person]);
    expect(session.asked.skip(1), [
      unorderedEquals([dropped, owned]),
    ]);
    expect(find.textContaining('body d1'), findsOneWidget);
    expect(find.textContaining('body o1'), findsNothing);
    // The recheck tracks no verified name for the author People still hides.
    final verified = ProviderScope.containerOf(
      tester.element(find.byType(ActivityPage)),
    ).read(verifiedProfilesProvider.notifier);
    expect(verified.needsTracking(person), isFalse);
    expect(verified.needsTracking(owned), isTrue);

    await tester.pump(const Duration(seconds: 3));
    expect([
      for (final saved in storage.read(me, _SignedInConfig.relay))
        saved.profile.pubkey,
    ], containsAll([dropped, owned]));
  });

  testWidgets('Unread heading precedes unread rows and read rows follow', (
    tester,
  ) async {
    final view = ValueNotifier(ActivitySort.unreadFirst);
    addTearDown(view.dispose);
    await tester.pumpWidget(
      await buildTestable(
        sortOrder: view,
        tab: true,
        segments: const SizedBox(height: 48),
        // ch1 fully read; ch2 (thread) unread.
        readContexts: {'ch1': now},
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.byKey(const ValueKey('inbox-row-a1'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(const ValueKey('inbox-row-ag1'))).dy,
      ),
    );
    expect(_unreadRow('m1'), findsNothing);
    expect(_unreadRow('ag1'), findsNothing);
    expect(_unreadRow('a1'), findsOneWidget);
    expect(
      tester.getBottomLeft(find.text('Unread')).dy,
      lessThanOrEqualTo(tester.getTopLeft(_unreadRow('a1')).dy),
    );
    final dot = find.byKey(const ValueKey('inbox-unread-dot-a1'));
    expect(dot, findsNothing);
    view.value = ActivitySort.chronological;
    await tester.pumpAndSettle();
    expect(find.text('Unread'), findsNothing);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('inbox-row-ag1'))).dy,
      lessThan(tester.getTopLeft(_unreadRow('a1')).dy),
    );
    expect(_unreadRow('ag1'), findsNothing);
    expect(find.byKey(const ValueKey('inbox-unread-dot-ag1')), findsNothing);
    expect(tester.getSize(dot), const Size.square(6));
    final time = find.byKey(const ValueKey('activity-timestamp-a1'));
    expect(tester.getCenter(dot).dy, closeTo(tester.getCenter(time).dy, .1));
    expect(tester.getRect(dot).left, greaterThan(tester.getRect(time).right));
    final nextRow = find.byKey(const ValueKey('inbox-row-a1'));
    final top = tester.getTopLeft(nextRow).dy;
    final agentRow = find.byKey(const ValueKey('inbox-row-ag1'));
    await tester.drag(agentRow, const Offset(-150, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    expect(_unreadRow('ag1'), findsOneWidget);
    // Grab the next row during the return spring and hold it until the
    // first release would have finished. Its cleanup must not end this drag.
    final second = await tester.startGesture(tester.getCenter(nextRow));
    await second.moveBy(const Offset(-150, 0));
    await tester.pumpAndSettle();
    expect(dot, findsOneWidget);
    await second.up();
    await tester.pumpAndSettle();
    expect(_unreadRow('ag1'), findsOneWidget);
    expect(dot, findsNothing);
    expect(time, findsOneWidget);

    // Let a full return spring run. The next row must never jump.
    await tester.drag(agentRow, const Offset(-150, 0));
    for (var frame = 0; frame < 40; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.getTopLeft(nextRow).dy, closeTo(top, .1));
    }
    await tester.pumpAndSettle();
    expect(_unreadRow('ag1'), findsNothing);

    // Reopening the older row would put it above the newer row in
    // Unread first. Keep the newer row mounted under the second finger.
    view.value = ActivitySort.unreadFirst;
    await tester.pumpAndSettle();
    await tester.drag(nextRow, const Offset(-150, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    final acrossSections = await tester.startGesture(
      tester.getCenter(agentRow),
    );
    await acrossSections.moveBy(const Offset(-150, 0));
    await tester.pumpAndSettle();
    await acrossSections.up();
    await tester.pumpAndSettle();
    expect(_unreadRow('a1'), findsOneWidget);
    expect(_unreadRow('ag1'), findsOneWidget);
    expect(
      tester.getTopLeft(agentRow).dy,
      lessThan(tester.getTopLeft(nextRow).dy),
    );

    // Touch the second unread row late in the collapse. Cross drag slop
    // on either side of the time the first gap would otherwise close.
    for (final (delay, cancel) in [
      (Duration.zero, false),
      (const Duration(milliseconds: 300), false),
      (const Duration(milliseconds: 300), true),
    ]) {
      final start = tester.getTopLeft(nextRow).dy;
      final height = tester.getSize(agentRow).height;
      await tester.drag(agentRow, const Offset(-150, 0));
      for (var frame = 0; frame < 60; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        if (start - tester.getTopLeft(nextRow).dy > height * .8) break;
      }
      final heldY = tester.getTopLeft(nextRow).dy;
      expect(start - heldY, inExclusiveRange(height * .8, height));
      final lower = await tester.startGesture(tester.getCenter(nextRow));
      await tester.pump(delay);
      expect(tester.getTopLeft(nextRow).dy, closeTo(heldY, .1));
      if (cancel) {
        await lower.cancel();
      } else {
        await lower.moveBy(const Offset(-150, 0));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(nextRow).dy, closeTo(heldY, .1));
        await lower.up();
      }
      await tester.pumpAndSettle();
      expect(_unreadRow('ag1'), findsNothing);
      expect(_unreadRow('a1'), cancel ? findsOneWidget : findsNothing);

      for (final row in [agentRow, if (!cancel) nextRow]) {
        await tester.drag(row, const Offset(-150, 0));
        await tester.pumpAndSettle();
      }
      expect(_unreadRow('ag1'), findsOneWidget);
      expect(_unreadRow('a1'), findsOneWidget);
    }
  });

  testWidgets(
    'chronological Activity does not imply a contiguous unread boundary',
    (tester) async {
      await tester.pumpWidget(
        await buildTestable(
          // Mention (2m ago) and agent (1m ago) unread; thread (1h ago) read.
          readContexts: {'thread:$threadIdRoot1': now, 'ch2': now},
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('New'), findsNothing);
    },
  );

  testWidgets('tabs switch sources and show empty states', (tester) async {
    await tester.pumpWidget(await buildTestable());
    await tester.pumpAndSettle();

    await _chooseActivityType(tester, 'Mentions');
    await tester.pumpAndSettle();

    expect(find.textContaining('Hey check this out'), findsOneWidget);
    expect(find.textContaining('Deployed the fix'), findsNothing);
    expect(find.textContaining('Job completed successfully'), findsNothing);

    await _chooseActivityType(tester, 'DMs');
    await tester.pumpAndSettle();

    expect(find.text('No direct messages yet'), findsOneWidget);
  });

  testWidgets('an idle reminder list shows a reminder coming due', (
    tester,
  ) async {
    final dueAt = clock.now().millisecondsSinceEpoch ~/ 1000 + 90;
    await tester.pumpWidget(
      await buildTestable(
        reminders: [
          Reminder(
            id: 'reminder-soon',
            notBefore: dueAt,
            status: 'pending',
            target: null,
            note: 'Call back',
            createdAt: dueAt - 600,
            eventId: 'reminder-event-soon',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await _chooseActivityType(tester, 'Reminders');
    expect(find.textContaining('Due '), findsOneWidget);
    expect(find.text('Due now'), findsNothing);

    await tester.pump(const Duration(minutes: 2));
    await tester.pump();
    expect(find.text('Due now'), findsOneWidget);
  });

  testWidgets('offscreen Unread changes do not start member requests', (
    tester,
  ) async {
    final channels = [
      for (var i = 0; i <= 10; i++)
        Channel(
          id: 'unread-$i',
          name: 'unread-$i',
          channelType: 'stream',
          visibility: 'open',
          description: '',
          createdBy: 'x',
          createdAt: DateTime(2025),
          memberCount: 5,
          isMember: true,
        ),
      testChannels.last,
    ];
    final now =
        DateUtils.dateOnly(
          DateTime.now(),
        ).subtract(const Duration(hours: 36)).millisecondsSinceEpoch ~/
        1000;
    HomeFeedResponse snapshot(int count) => HomeFeedResponse(
      mentions: [
        for (var i = 11 - count; i < 46; i++)
          FeedItem(
            id: 'item-$i',
            kind: 9,
            pubkey: testMention.pubkey,
            content: i == 9 || i == 29
                ? 'A taller mention\nwith a second line'
                : 'Update $i',
            createdAt:
                now -
                i -
                (i < 29
                    ? 0
                    : i == 29
                    ? 86400
                    : 172800),
            channelId: i < 11 ? channels[i].id : 'ch2',
            channelName: i < 11 ? channels[i].name : 'engineering',
            tags: const [],
            category: 'mention',
          ),
      ],
      needsAction: const [],
      activity: const [],
      agentActivity: const [],
    );
    final feed = _FakeActivityNotifier(snapshot(10));
    final starts = <String>[];
    await tester.pumpWidget(
      await buildTestable(
        tab: true,
        stickyDates: true,
        segments: const SizedBox(height: 60),
        channels: channels,
        activityNotifier: () => feed,
        readContexts: {'ch2': now},
        overrides: [
          for (final c in channels)
            channelMembersProvider(c.id).overrideWith((ref) async {
              starts.add(c.id);
              return const <ChannelMember>[];
            }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final unread = find.byKey(const ValueKey('activity-section-Unread'));
    expect(starts, contains('unread-1'));
    final scroll = Scrollable.of(tester.element(unread)).position;
    final scope = ProviderScope.containerOf(
      tester.element(unread),
      listen: false,
    );
    // Scroll away before the cancelled swipe has finished sliding back.
    final row = find.byKey(const ValueKey('inbox-row-item-1'));
    final original = tester.getTopLeft(row);
    final gesture = await tester.startGesture(tester.getCenter(row));
    await gesture.moveBy(const Offset(-30, 0));
    await gesture.moveBy(const Offset(-120, 0));
    await tester.pump(const Duration(milliseconds: 250));
    await gesture.up();
    await tester.pump();
    expect(tester.getTopLeft(row).dx, lessThan(original.dx));
    scroll.jumpTo(3000);
    await tester.pump(const Duration(milliseconds: 1));
    expect(scope.exists(channelMembersProvider('unread-1')), isTrue);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('inbox-row-item-1'), skipOffstage: false),
      findsNothing,
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(scope.exists(channelMembersProvider('unread-1')), isFalse);
    starts.clear();
    feed.replace(snapshot(11));
    await tester.pumpAndSettle();
    expect(starts, isEmpty, reason: 'a new mention above the cache');
    scope.read(readStateProvider.notifier).markContextRead('unread-0', now);
    await tester.pumpAndSettle();
    expect(starts, isEmpty, reason: 'a remote read above the cache');
    // Re-enter from the bottom without opening the entire section.
    // The one tall row in a skipped date is larger than its estimate.
    final skipped = find.byKey(const ValueKey('inbox-row-item-29'));
    expect(skipped, findsNothing);
    var sawSkipped = false;
    for (var step = 0; step < 550 && !starts.contains('unread-10'); step++) {
      scroll.jumpTo((scroll.pixels - 6).clamp(0.0, double.infinity));
      await tester.pump();
      sawSkipped |= skipped.hitTestable().evaluate().isNotEmpty;
    }
    expect(sawSkipped, isTrue);
    expect(starts, contains('unread-10'));
    expect(starts, isNot(contains('unread-1')));
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(starts, contains('unread-1'));
    expect(
      find.byKey(const ValueKey('inbox-row-item-1')).hitTestable(),
      findsOneWidget,
    );

    // Return slowly after the old one-row section gains a taller first row.
    feed.replace(snapshot(1));
    await tester.pumpAndSettle();
    scroll.jumpTo(1500);
    await tester.pumpAndSettle();
    feed.replace(snapshot(2));
    await tester.pumpAndSettle();
    for (var step = 0; step < 160 && scroll.pixels > 0; step++) {
      scroll.jumpTo((scroll.pixels - 16).clamp(0.0, double.infinity));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(scroll.pixels, 0);
    expect(
      find.byKey(const ValueKey('inbox-row-item-9')).hitTestable(),
      findsOneWidget,
    );
  });

  testWidgets('sticky dates hand off below the pinned Inbox segments', (
    tester,
  ) async {
    final day = DateTime(2026, 12, 15, 12);
    await withClock(Clock.fixed(day), () async {
      await tester.pumpWidget(
        await buildTestable(
          tab: true,
          stickyDates: true,
          segments: const SizedBox(height: 60, child: Text('Segments')),
          readContexts: {
            for (final channel in testChannels)
              channel.id: day.millisecondsSinceEpoch ~/ 1000,
          },
          overrides: [
            for (final channel in testChannels)
              channelMembersProvider(
                channel.id,
              ).overrideWith((ref) async => []),
          ],
          feed: HomeFeedResponse(
            mentions: [
              for (var i = 0; i < 20; i++)
                FeedItem(
                  id: 'm$i',
                  kind: 9,
                  pubkey: testMention.pubkey,
                  content: 'Update $i',
                  createdAt:
                      day
                          .subtract(Duration(days: i ~/ 4, minutes: i))
                          .millisecondsSinceEpoch ~/
                      1000,
                  channelId: i < 4 ? 'ch1' : 'ch2',
                  channelName: i < 4 ? 'general' : 'engineering',
                  tags: const [],
                  category: 'mention',
                ),
            ],
            needsAction: const [],
            activity: const [],
            agentActivity: const [],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(ActivityPage)),
        listen: false,
      );
      final earlyMembers = channelMembersProvider('ch1');
      expect(scope.exists(earlyMembers), isTrue);
      // Even the first row in a distant date must stay unmounted. Building
      // it starts a channel member lookup and subscription.
      final distant = find.byKey(
        const ValueKey('inbox-row-m16'),
        skipOffstage: false,
      );
      expect(distant, findsNothing);
      final divider = find.byKey(const ValueKey('activity-rest-divider'));
      expect(divider, findsOneWidget);
      final control = find.text('Segments');
      final blur = find.byKey(const ValueKey('inbox-toolbar-blur'));
      bool blurred() => tester.widget<BackdropFilter>(blur).enabled;
      expect(blurred(), isFalse);
      final top = tester.getTopLeft(control);
      final today = find.byKey(const ValueKey('activity-section-Today'));
      final style = tester.widget<Text>(today).style!;
      expect(style.fontSize, 20);
      expect(style.fontWeight, FontWeight.w600);
      final edge = tester.getBottomLeft(divider).dy;
      expect(tester.getTopLeft(today).dy - edge, closeTo(30, 1));
      final y = top.dy + 4;
      final scroll = Scrollable.of(tester.element(today)).position;
      scroll.jumpTo(24);
      await tester.pumpAndSettle();
      expect(blurred(), isTrue);
      expect(tester.getTopLeft(control).dy, closeTo(top.dy - 24, 1));
      final opacity = tester.widget<Opacity>(
        find.ancestor(of: control, matching: find.byType(Opacity)).first,
      );
      expect(opacity.opacity, inExclusiveRange(0, 1));
      scroll.jumpTo(120);
      await tester.pumpAndSettle();
      expect(divider, findsNothing);
      expect(control.hitTestable(), findsNothing);
      expect(tester.getTopLeft(today).dy, closeTo(y, 1));
      final yesterday = find.byKey(
        const ValueKey('activity-section-Yesterday'),
      );
      int titleAlpha(Finder title) {
        final pinned = find.ancestor(
          of: title,
          matching: find.byType(PinnedHeaderSliver),
        );
        final layer = tester.renderObject(pinned).parent!.debugLayer;
        return layer is OpacityLayer ? layer.alpha! : 255;
      }

      expect(titleAlpha(today), 255);
      scroll.jumpTo(160);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(today).dy, closeTo(y, 1));
      expect(titleAlpha(today), 255);
      final handoff = scroll.pixels + tester.getTopLeft(yesterday).dy - y;
      scroll.jumpTo(handoff - 17);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(today).dy, lessThan(top.dy));
      expect(tester.getTopLeft(yesterday).dy, closeTo(y + 17, 1));
      expect(
        find.ancestor(of: today, matching: find.byType(BackdropFilter)),
        findsNothing,
      );
      expect(tester.layers.whereType<ImageFilterLayer>(), isEmpty);
      expect(tester.layers.whereType<BackdropFilterLayer>(), hasLength(1));
      final transition = find.byKey(const ValueKey('inbox-date-transition'));
      final band = tester.getRect(transition);
      expect(band.top, closeTo(tester.getBottomLeft(blur).dy, .01));
      expect(band.bottom, closeTo(top.dy, .01));
      expect(tester.getRect(today).overlaps(band), isTrue);
      final gradient =
          (tester.widget<DecoratedBox>(transition).decoration as BoxDecoration)
              .gradient!;
      final material =
          (tester
                      .widget<DecoratedBox>(
                        find
                            .descendant(
                              of: blur,
                              matching: find.byType(DecoratedBox),
                            )
                            .first,
                      )
                      .decoration
                  as BoxDecoration)
              .gradient!;
      expect(gradient.colors.first, material.colors.last);
      expect(gradient.colors.last.a, 0);
      final partial = titleAlpha(today);
      expect(partial, inExclusiveRange(0, 255));
      expect(titleAlpha(yesterday), 255);
      final start = tester.getTopLeft(today);
      scroll.jumpTo(handoff - 9);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(today).dy, closeTo(start.dy - 8, .01));
      expect(titleAlpha(today), inExclusiveRange(0, partial));
      scroll.jumpTo(handoff - 17);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(today), start);
      expect(titleAlpha(today), partial);
      scroll.jumpTo(handoff - 1);
      await tester.pumpAndSettle();
      expect(titleAlpha(today), lessThan(12));
      scroll.jumpTo(handoff + 40);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(yesterday).dy, closeTo(y, 1));
      await tester.timedDragFrom(
        const Offset(200, 300),
        const Offset(0, 170),
        const Duration(milliseconds: 800),
      );
      await tester.pumpAndSettle();
      expect(scroll.pixels, greaterThan(0));
      expect(tester.getTopLeft(control), top);
      // The returning tabs need breathing room above the pinned date.
      expect(tester.getTopLeft(today).dy - edge, closeTo(24, 1));
      expect(blurred(), isTrue);
      expect(divider, findsNothing);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(today).dy - edge, closeTo(30, 1));
      expect(blurred(), isFalse);
      await tester.scrollUntilVisible(
        distant,
        280,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(distant.hitTestable(), findsOneWidget);
      // The last row above the cache must release its subscriptions too.
      final early = find.byKey(
        const ValueKey('inbox-row-m3'),
        skipOffstage: false,
      );
      expect(early, findsNothing);
      expect(scope.exists(earlyMembers), isFalse);
      expect(scope.exists(channelMembersProvider('ch2')), isTrue);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(early, findsOneWidget);
      expect(scope.exists(earlyMembers), isTrue);
      expect(divider, findsOneWidget);
    });
  });

  testWidgets(
    'manually marked rows share a sticky Unread heading with the feed',
    (tester) async {
      var marked = testChannels;
      final manual = Provider<List<Channel>>((_) => marked);
      await tester.pumpWidget(
        await buildTestable(
          tab: true,
          stickyDates: true,
          manualChannels: manual,
          segments: const SizedBox(height: 60, child: Text('Segments')),
        ),
      );
      await tester.pumpAndSettle();
      final unread = find.byKey(const ValueKey('activity-section-Unread'));
      expect(unread, findsOneWidget);
      final labels = find.text('Marked unread');
      expect(labels, findsNWidgets(2));
      final scope = ProviderScope.containerOf(
        tester.element(unread),
        listen: false,
      );
      final drag = await tester.startGesture(tester.getCenter(labels.first));
      await drag.moveBy(const Offset(-30, 0));
      await drag.moveBy(
        Offset(-tester.getSize(find.byType(ListTile).first).width * .8, 0),
      );
      await tester.pump();
      Finder fade() =>
          find.ancestor(of: labels.first, matching: find.byType(Opacity)).first;
      expect(tester.widget<Opacity>(fade()).opacity, lessThan(1));
      // A live mention takes the first channel out of the manual list mid-drag.
      marked = [testChannels.last];
      scope.invalidate(manual);
      await tester.pumpAndSettle();
      await drag.up();
      expect(labels, findsOneWidget);
      expect(tester.widget<Opacity>(fade()).opacity, 1);
      final y = tester.getTopLeft(find.text('Segments')).dy + Grid.half;
      final scroll = Scrollable.of(tester.element(unread)).position;
      for (final distance in [115.0, 205.0]) {
        scroll.jumpTo(distance);
        await tester.pump();
        expect(tester.getTopLeft(unread).dy, closeTo(y, 1));
      }
    },
  );

  testWidgets('older read activity groups by weekday, last week and month', (
    tester,
  ) async {
    final day = DateTime(2026, 12, 15, 12);
    await withClock(Clock.fixed(day), () async {
      await tester.binding.setSurfaceSize(const Size(420, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        await buildTestable(
          readContexts: {'ch1': day.millisecondsSinceEpoch ~/ 1000},
          feed: HomeFeedResponse(
            mentions: [
              for (final age in [4, 8, 10, 30])
                FeedItem(
                  id: 'm$age',
                  kind: 9,
                  pubkey: testMention.pubkey,
                  content: 'Update $age',
                  createdAt:
                      day
                          .subtract(Duration(days: age))
                          .millisecondsSinceEpoch ~/
                      1000,
                  channelId: 'ch1',
                  channelName: 'general',
                  tags: const [],
                  category: 'mention',
                ),
            ],
            needsAction: const [],
            activity: const [],
            agentActivity: const [],
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final title in ['Friday', 'Last week', 'November']) {
        expect(find.byKey(ValueKey('activity-section-$title')), findsOneWidget);
      }
    });
  });

  testWidgets('read activity moves from Today to Yesterday at midnight', (
    tester,
  ) async {
    // A fixed local evening, so the run never starts just after midnight.
    final start = tester.binding.clock.now();
    final evening = DateTime(2026, 6, 1, 23, 58);
    final pinned = Clock(
      () => evening.add(tester.binding.clock.now().difference(start)),
    );
    await withClock(pinned, () async {
      final now = clock.now();
      await tester.pumpWidget(
        await buildTestable(
          readContexts: {'ch1': now.millisecondsSinceEpoch ~/ 1000},
          feed: HomeFeedResponse(
            mentions: [
              FeedItem(
                id: 'm1',
                kind: 9,
                pubkey: testMention.pubkey,
                content: 'Late question',
                createdAt: now.millisecondsSinceEpoch ~/ 1000 - 60,
                channelId: 'ch1',
                channelName: 'general',
                tags: const [],
                category: 'mention',
              ),
            ],
            needsAction: const [],
            activity: const [],
            agentActivity: const [],
          ),
        ),
      );
      await tester.pumpAndSettle();
      String timestamp() => tester
          .widget<Text>(find.byKey(const ValueKey('activity-timestamp-m1')))
          .data!;
      final originalTime = timestamp();
      expect(
        find.byKey(const ValueKey('activity-section-Today')),
        findsOneWidget,
      );

      final midnight = DateTime(now.year, now.month, now.day + 1);
      await tester.pump(midnight.difference(clock.now()));
      await tester.pump();
      expect(timestamp(), originalTime);
      expect(
        find.byKey(const ValueKey('activity-section-Yesterday')),
        findsOneWidget,
      );
    });
  });

  testWidgets('sender menu supports accessibility text scaling', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildTestable(textScaler: const TextScaler.linear(3)),
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(
      find.byKey(const ValueKey('activity-sender-menu')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('activity-sender-popover')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('opens a thread reply at the referenced message', (tester) async {
    final dmChannel = Channel(
      id: 'dm1',
      name: 'dm',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: 'x',
      createdAt: DateTime(2025),
      memberCount: 2,
      isMember: true,
      participants: const ['Alice'],
    );
    // A DM reply must still open its thread: the DM timeline hides replies.
    for (final scenario in [
      (channel: 'ch1', wide: false),
      (channel: 'dm1', wide: false),
      (channel: 'ch1', wide: true),
    ]) {
      final channelId = scenario.channel;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = scenario.wide
          ? const Size(1100, 800)
          : const Size(800, 600);
      addTearDown(tester.view.reset);
      final threadMention = FeedItem(
        id: 'reply-event',
        kind: 9,
        pubkey:
            'a11ce00000000000000000000000000000000000000000000000000000000000',
        content: 'Reply in a thread',
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        channelId: channelId,
        channelName: 'general',
        tags: const [
          ['e', threadIdThreadDashRoot, '', 'root'],
          ['e', threadIdParentDashReply, '', 'reply'],
        ],
        category: 'mention',
      );
      final feed = HomeFeedResponse(
        mentions: [threadMention],
        needsAction: const [],
        activity: const [],
        agentActivity: const [],
      );

      await tester.pumpWidget(
        await buildTestable(
          withPane: scenario.wide,
          feed: feed,
          channels: [...testChannels, dmChannel],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('inbox-row-reply-event')));
      await tester.pumpAndSettle();

      final page = tester.widget<ChannelDetailPage>(
        find.byType(ChannelDetailPage),
      );
      expect(page.channel.id, channelId);
      expect(page.initialThreadRootId, threadIdParentDashReply);
      expect(page.initialMessageId, 'reply-event');
      // The thread is the page itself, so one Back returns to Activity.
      expect(
        page.initialThreadRouteBehavior,
        InitialThreadRouteBehavior.inPlace,
      );
      if (scenario.wide) {
        final controller = ConversationPaneScope.maybeOf(
          tester.element(find.byType(ChannelDetailPage)),
        )!;
        final previousKey = controller.selectionKey;
        await tester.tap(find.byKey(const ValueKey('inbox-row-reply-event')));
        await tester.pumpAndSettle();
        expect(controller.selectedId, 'reply-event');
        expect(controller.selectionKey, isNot(previousKey));
        expect(
          tester
              .widget<ChannelDetailPage>(find.byType(ChannelDetailPage))
              .initialThreadRootId,
          threadIdParentDashReply,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });

  testWidgets('Threads checks senders only for eligible conversations', (
    tester,
  ) async {
    final feed = _FakeActivityNotifier(
      HomeFeedResponse(
        mentions: const [],
        needsAction: const [],
        activity: [testThreadReply],
        agentActivity: const [],
      ),
    );
    var rosterReads = 0;
    await tester.pumpWidget(
      await buildTestable(
        activityNotifier: () => feed,
        overrides: [
          channelMembersProvider('ch1').overrideWith((ref) async {
            rosterReads++;
            return const <ChannelMember>[];
          }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await _chooseActivityType(tester, 'Threads');
    // Deliver the mention after leaving All, where its row would need the roster.
    feed.replace(
      HomeFeedResponse(
        mentions: [testMention],
        needsAction: const [],
        activity: [testThreadReply],
        agentActivity: const [],
      ),
    );
    await tester.pumpAndSettle();
    for (final sender in ['People', 'Agents']) {
      await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
      await tester.pumpAndSettle();
      final option = find.descendant(
        of: find.byKey(const ValueKey('activity-sender-popover')),
        matching: find.text(sender),
      );
      await tester.tapAt(tester.getCenter(option));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Deployed the fix'),
        sender == 'People' ? findsOneWidget : findsNothing,
      );
      expect(find.textContaining('Hey check this out'), findsNothing);
      expect(rosterReads, 0, reason: sender);
    }
  });

  testWidgets('People reads no roster for a directory agent, and still finds '
      'a channel bot through its roster', (tester) async {
    final sender = ValueNotifier('People');
    addTearDown(sender.dispose);
    FeedItem mention(String id, String pubkey, String channelId) => FeedItem(
      id: id,
      kind: 9,
      pubkey: pubkey,
      content: 'body $id',
      createdAt: now - 100,
      channelId: channelId,
      channelName: 'general',
      tags: const [],
      category: 'mention',
    );
    final rosterReads = <String, int>{};
    Override roster(String channelId, List<ChannelMember> members) =>
        channelMembersProvider(channelId).overrideWith((ref) async {
          rosterReads.update(channelId, (n) => n + 1, ifAbsent: () => 1);
          return members;
        });
    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [
            mention('d1', 'agent_pk', 'ch1'),
            mention('b1', 'bot_pk', 'ch2'),
            mention('p1', 'bob_pk', 'ch2'),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
        knownAgentPubkeys: const {'agent_pk'},
        senderFilter: sender,
        overrides: [
          roster('ch1', const []),
          roster('ch2', [
            ChannelMember(
              pubkey: 'bot_pk',
              role: 'bot',
              joinedAt: DateTime(2025),
            ),
          ]),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(rosterReads['ch1'], isNull);
    expect(rosterReads['ch2'], isNotNull);
    expect(find.textContaining('body p1'), findsOneWidget);
    expect(find.textContaining('body d1'), findsNothing);
    expect(find.textContaining('body b1'), findsNothing);

    // Agents shows d1, whose roster is then read once and stays watched
    // through People and back.
    for (final next in ['Agents', 'People', 'Agents']) {
      sender.value = next;
      await tester.pumpAndSettle();
    }
    expect(rosterReads, {'ch1': 1, 'ch2': 1});
    expect(find.textContaining('body d1'), findsOneWidget);
    expect(find.textContaining('body b1'), findsOneWidget);
  });

  testWidgets('People opens no roster for an agent only a cached owner names, '
      'and rechecks it behind the avatars shown', (tester) async {
    final sender = ValueNotifier('People');
    addTearDown(sender.dispose);
    final cache = _RecordingUserCacheNotifier({
      ...testUsers,
      'owned_pk': const UserProfile(
        pubkey: 'owned_pk',
        displayName: 'Owned',
        ownerPubkey: 'owner_pk',
      ),
    });
    FeedItem mention(String id, String pubkey, String channelId) => FeedItem(
      id: id,
      kind: 9,
      pubkey: pubkey,
      content: 'body $id',
      createdAt: now - 100,
      channelId: channelId,
      channelName: 'general',
      tags: const [],
      category: 'mention',
    );
    final rosterReads = <String, int>{};
    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [
            mention('o1', 'owned_pk', 'ch1'),
            mention('p1', 'bob_pk', 'ch2'),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
        senderFilter: sender,
        userCache: () => cache,
        overrides: [
          for (final id in ['ch1', 'ch2'])
            channelMembersProvider(id).overrideWith((ref) async {
              rosterReads.update(id, (n) => n + 1, ifAbsent: () => 1);
              return const <ChannelMember>[];
            }),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('body p1'), findsOneWidget);
    expect(find.textContaining('body o1'), findsNothing);
    expect(rosterReads, {'ch2': 1});
    expect(cache.preloaded, contains('bob_pk'));
    expect(cache.preloaded, isNot(contains('owned_pk')));
    expect(cache.rechecked, {'owned_pk'});

    // Agents shows o1, whose roster is then read once and stays watched
    // through People and back.
    for (final next in ['Agents', 'People', 'Agents']) {
      sender.value = next;
      await tester.pumpAndSettle();
    }
    expect(rosterReads, {'ch1': 1, 'ch2': 1});
    expect(find.textContaining('body o1'), findsOneWidget);
  });

  // The agent directory can stop listing an agent after a reconnect, before
  // anything on this device has read the agent's own profile.
  for (final (name, saved, arrivesLate) in [
    ('has an older saved profile without an owner', true, false),
    ('first mentions you while the directory reloads', false, true),
  ]) {
    testWidgets('People keeps hiding an agent the directory drops that '
        '$name', (tester) async {
      final sender = ValueNotifier('People');
      addTearDown(sender.dispose);
      final person = _feedMention('p1', 'a' * 64, 'ch1');
      final agent = _feedMention('g1', 'b' * 64, 'ch2');
      final directory = ValueNotifier({agent.pubkey});
      addTearDown(directory.dispose);
      final owners = Completer<Map<String, String>>();
      final session = _ProfileSession({
        person.pubkey: _profileEvent(person.pubkey),
        agent.pubkey: _profileEvent(agent.pubkey, owner: 'c' * 64),
      });
      final activity = _FakeActivityNotifier(
        _mentionFeed([person, if (!arrivesLate) agent]),
      );
      final page = await buildTestable(
        activityNotifier: () => activity,
        senderFilter: sender,
        userCache: UserCacheNotifier.new,
        knownAgents: _directoryOf(directory),
        overrides: [
          ..._profileOverrides(session),
          agentOwnersProvider.overrideWith((ref) => owners.future),
        ],
      );
      if (saved) {
        final storage = ProfileSnapshotStorage(
          await SharedPreferences.getInstance(),
        );
        final me = nostr.Keys(_SignedInConfig.secret).public;
        await storage.write(storage.capture(me, _SignedInConfig.relay), [
          (
            profile: UserProfile(pubkey: agent.pubkey, displayName: 'Saved'),
            createdAt: 1,
            eventId: 'v1',
          ),
        ]);
      }
      if (!arrivesLate) owners.complete({agent.pubkey: 'c' * 64});
      await tester.pumpWidget(page);
      await _settleLookups(tester);
      if (arrivesLate) {
        activity.replace(_mentionFeed([person, agent]));
        await _settleLookups(tester);
      }
      expect(find.textContaining('body p1'), findsOneWidget);
      expect(find.textContaining('body g1'), findsNothing);
      // Behind the person shown, on a query of its own.
      expect(session.asked, [
        [person.pubkey],
        [agent.pubkey],
      ]);

      session.profiles.clear();
      directory.value = const {};
      if (arrivesLate) owners.complete(const {});
      await _settleLookups(tester);
      expect(find.textContaining('body p1'), findsOneWidget);
      expect(find.textContaining('body g1'), findsNothing);
      expect(session.asked, hasLength(2));
    });
  }

  testWidgets('switching to Agents during the background check of an agent '
      'Threads hides asks for its profile once', (tester) async {
    final sender = ValueNotifier('People');
    addTearDown(sender.dispose);
    final type = ValueNotifier(InboxFilter.thread);
    addTearDown(type.dispose);
    final person = _feedMention('p1', 'a' * 64, 'ch1');
    final agent = _feedMention('g1', 'b' * 64, 'ch2');
    final directory = ValueNotifier({agent.pubkey});
    addTearDown(directory.dispose);
    final session = _ProfileSession({
      person.pubkey: _profileEvent(person.pubkey),
    });
    await tester.pumpWidget(
      await buildTestable(
        feed: _mentionFeed([person, agent]),
        senderFilter: sender,
        typeFilter: type,
        userCache: UserCacheNotifier.new,
        knownAgents: _directoryOf(directory),
        overrides: [
          ..._profileOverrides(session),
          agentOwnersProvider.overrideWith(
            (ref) async => {agent.pubkey: 'c' * 64},
          ),
        ],
      ),
    );
    int asks() =>
        session.asked.where((keys) => keys.contains(agent.pubkey)).length;
    final reply = session.hold = Completer<void>();
    await _settleLookups(tester);
    expect(asks(), 1);
    directory.value = const {};
    await _settleLookups(tester);
    sender.value = 'Agents';
    await _settleLookups(tester);
    expect(asks(), 1);

    // The relay has no profile for it.
    reply.complete();
    await _settleLookups(tester);
    sender.value = 'People';
    await _settleLookups(tester);
    expect(asks(), 1);
  });

  for (final choice in ['Agents', 'People']) {
    testWidgets('$choice looks up at once every author it can\'t tell yet '
        'that the type filter keeps', (tester) async {
      final sender = ValueNotifier(choice);
      addTearDown(sender.dispose);
      final cache = _RecordingUserCacheNotifier(testUsers);
      // The unknown author's reply is older than bob's in the same row, so
      // no row shows their name.
      FeedItem reply(String id, String pubkey, String category, int age) =>
          FeedItem(
            id: id,
            kind: 9,
            pubkey: pubkey,
            content: 'body $id',
            createdAt: now - age,
            channelId: 'ch1',
            channelName: 'general',
            tags: const [
              ['e', threadIdRoot1, '', 'root'],
              ['e', threadIdRoot1, '', 'reply'],
            ],
            category: category,
          );
      await tester.pumpWidget(
        await buildTestable(
          feed: HomeFeedResponse(
            mentions: [
              reply('p1', 'bob_pk', 'mention', 200),
              _feedMention('g1', 'dir_pk', 'ch2'),
            ],
            needsAction: const [],
            activity: [reply('u1', 'unknown_pk', 'activity', 300)],
            agentActivity: const [],
          ),
          senderFilter: sender,
          knownAgentPubkeys: const {'dir_pk'},
          userCache: () => cache,
        ),
      );
      await tester.pumpAndSettle();
      expect(cache.preloaded, containsAll(['unknown_pk', 'bob_pk']));
      // Agents shows the known agent's row, so its profile can't wait.
      final shown = choice == 'Agents';
      expect(cache.preloaded.contains('dir_pk'), shown);
      expect(cache.rechecked.contains('dir_pk'), !shown);

      cache.preloaded.clear();
      await _chooseActivityType(tester, 'Mentions');
      expect(cache.preloaded, contains('bob_pk'));
      expect(cache.preloaded, isNot(contains('unknown_pk')));
      expect(cache.rechecked, contains('unknown_pk'));

      await _chooseActivityType(tester, 'All');
      expect(cache.preloaded, contains('unknown_pk'));
    });
  }

  testWidgets('Threads releases a roster People read for a mention it '
      'hides', (tester) async {
    final sender = ValueNotifier('People');
    addTearDown(sender.dispose);
    var released = 0;
    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [testMention],
          needsAction: const [],
          activity: [testThreadReply],
          agentActivity: const [],
        ),
        senderFilter: sender,
        overrides: [
          channelMembersProvider('ch1').overrideWith((ref) async {
            ref.onDispose(() => released++);
            return const <ChannelMember>[];
          }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Hey check this out'), findsOneWidget);
    expect(released, 0);

    await _chooseActivityType(tester, 'Threads');
    expect(find.textContaining('Hey check this out'), findsNothing);
    expect(find.textContaining('Deployed the fix'), findsOneWidget);
    expect(released, 1);
  });

  testWidgets('Anyone leaves rosters to their rows, so a type that hides '
      'those rows releases the rosters People read', (tester) async {
    final sender = ValueNotifier('People');
    addTearDown(sender.dispose);
    final released = <String, int>{};
    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [
            testMention,
            FeedItem(
              id: 'm2',
              kind: 9,
              pubkey: 'bob_pk',
              content: 'body m2',
              createdAt: now - 200,
              channelId: 'ch2',
              channelName: 'other',
              tags: const [],
              category: 'mention',
            ),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
        senderFilter: sender,
        overrides: [
          for (final id in ['ch1', 'ch2'])
            channelMembersProvider(id).overrideWith((ref) async {
              ref.onDispose(
                () => released.update(id, (n) => n + 1, ifAbsent: () => 1),
              );
              return const <ChannelMember>[];
            }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('body m2'), findsOneWidget);

    sender.value = 'Anyone';
    await tester.pumpAndSettle();
    expect(released, isEmpty);

    await _chooseActivityType(tester, 'DMs');
    expect(find.textContaining('body m2'), findsNothing);
    expect(released, {'ch1': 1, 'ch2': 1});
  });

  testWidgets('Agents keeps the roster a directory agent row reads as it '
      'scrolls into view, so scrolling past it and back reads it once, '
      'and rebuilds no page for it', (tester) async {
    final sender = ValueNotifier('Agents');
    addTearDown(sender.dispose);
    final channels = [
      for (var i = 0; i < 40; i++)
        Channel(
          id: 's$i',
          name: 'stream $i',
          channelType: 'stream',
          visibility: 'open',
          description: '',
          createdBy: 'x',
          createdAt: DateTime(2025),
          memberCount: 2,
          isMember: true,
        ),
    ];
    final reads = <String, int>{};
    await tester.pumpWidget(
      await buildTestable(
        feed: HomeFeedResponse(
          mentions: [
            for (var i = 0; i < 40; i++)
              FeedItem(
                id: 'd$i',
                kind: 9,
                pubkey: 'agent_pk',
                content: 'body d$i',
                createdAt: now - 100 - i,
                channelId: 's$i',
                channelName: 'stream $i',
                tags: const [],
                category: 'mention',
              ),
            // A hidden DM has no channel, though its labels read its roster.
            FeedItem(
              id: 'd40',
              kind: 9,
              pubkey: 'agent_pk',
              content: 'body d40',
              createdAt: now - 140,
              channelId: 'dm1',
              channelName: 'agent',
              tags: const [],
              category: 'mention',
            ),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
        channels: channels,
        hiddenDmIds: const {'dm1'},
        knownAgentPubkeys: const {'agent_pk'},
        senderFilter: sender,
        overrides: [
          for (final id in [for (final c in channels) c.id, 'dm1'])
            channelMembersProvider(id).overrideWith((ref) async {
              reads.update(id, (n) => n + 1, ifAbsent: () => 1);
              return const <ChannelMember>[];
            }),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(reads['s39'], isNull);
    expect(reads['dm1'], isNull);
    var pageBuilds = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is ActivityPage) pageBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);

    final list = find
        .descendant(
          of: find.byType(CustomScrollView),
          matching: find.byType(Scrollable),
        )
        .first;
    Future<void> scrollTo(String text, double delta) async {
      await tester.scrollUntilVisible(
        find.textContaining(text),
        delta,
        scrollable: list,
      );
      await tester.pumpAndSettle();
    }

    await scrollTo('body d40', 300);
    expect(reads['s39'], 1);
    expect(reads['dm1'], 1);
    await scrollTo('body d0', -300);
    expect(find.textContaining('body d40'), findsNothing);
    await scrollTo('body d40', 300);
    expect(reads['s39'], 1);
    expect(reads['dm1'], 1);
    debugOnRebuildDirtyWidget = null;
    expect(pageBuilds, 0);
  });

  testWidgets('Unread section keeps read history visible without a chip', (
    tester,
  ) async {
    await tester.pumpWidget(await buildTestable(readContexts: {'ch1': now}));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('activity-options-menu')), findsNothing);
    expect(find.text('Mark all as read'), findsNothing);
    expect(find.byKey(const ValueKey('activity-unread-filter')), findsNothing);
    expect(
      find.byKey(const ValueKey('activity-section-Unread')),
      findsOneWidget,
    );
    expect(find.textContaining('Deployed the fix'), findsOneWidget);
    expect(find.textContaining('Hey check this out'), findsOneWidget);
    expect(find.textContaining('Job completed successfully'), findsOneWidget);
  });

  testWidgets('filtered Solo reads only the displayed agent', (tester) async {
    final sender = ValueNotifier('Agents');
    addTearDown(sender.dispose);
    await tester.pumpWidget(
      await buildTestable(
        senderFilter: sender,
        knownAgentPubkeys: {'agent_pk'},
        groups: Provider<List<AttentionGroup>?>(
          (_) => [
            (
              events: [testAgent],
              soloMarks: {'ag1': testAgent.createdAt, 'person': now - 400},
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(_unreadRow('ag1'), const Offset(-600, 0));
    await tester.pumpAndSettle();
    final reads = ProviderScope.containerOf(
      tester.element(find.byType(ActivityPage)),
    ).read(readStateProvider).contexts;
    expect(reads, {'msg:ag1': testAgent.createdAt});
  });

  testWidgets('Solo coverage stays separate from unread agent activity', (
    tester,
  ) async {
    final groups = Provider<List<AttentionGroup>?>(
      (ref) => [
        (
          events: [testMention],
          soloMarks: {'m1': testMention.createdAt, 'older': now - 400},
        ),
      ],
    );
    await tester.pumpWidget(await buildTestable(groups: groups));
    await tester.pumpAndSettle();
    Future<void> action(String id, String label) async {
      await tester.longPress(find.byKey(ValueKey('inbox-row-$id')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text(label),
        ),
      );
      await tester.pumpAndSettle();
    }

    expect(_unreadRow('ag1'), findsOneWidget);
    await action('m1', 'Mark as read');
    final reads = ProviderScope.containerOf(
      tester.element(find.byType(ActivityPage)),
    ).read(readStateProvider).contexts;
    expect(reads['msg:m1'], testMention.createdAt);
    expect(reads['msg:older'], now - 400);
    expect(reads['ch1'], isNull);
    await action('ag1', 'Mark as read');
    expect(_unreadRow('ag1'), findsNothing);
    await action('ag1', 'Mark unread');
    expect(_unreadRow('ag1'), findsOneWidget);
  });

  testWidgets('filtered older mention keeps the full thread baseline', (
    tester,
  ) async {
    final mention = FeedItem(
      id: 'older',
      kind: 9,
      pubkey: testMention.pubkey,
      content: 'Older mention',
      createdAt: now - 4000,
      channelId: 'ch2',
      channelName: 'engineering',
      tags: testThreadReply.tags,
      category: 'mention',
    );
    final filter = ValueNotifier(InboxFilter.mention);
    addTearDown(filter.dispose);
    await tester.pumpWidget(
      await buildTestable(
        typeFilter: filter,
        groups: Provider<List<AttentionGroup>?>((_) => []),
        feed: HomeFeedResponse(
          mentions: [mention],
          activity: [testThreadReply],
          needsAction: [],
          agentActivity: [],
        ),
        readContexts: {
          'msg:older': mention.createdAt,
          'msg:a1': testThreadReply.createdAt,
        },
      ),
    );
    await tester.pumpAndSettle();
    final scope = ProviderScope.containerOf(
      tester.element(find.byType(ActivityPage)),
    );
    final subscription = scope.listen(inboxUnreadProvider, (_, _) {});
    await tester.longPress(find.byKey(const ValueKey('inbox-row-older')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('Mark unread'),
      ),
    );
    await tester.pumpAndSettle();
    expect(scope.read(inboxLocalStateProvider).unreadBaselines, {
      'older': testThreadReply.createdAt,
    });
    expect(_unreadRow('older'), findsOneWidget);
    subscription.close();
  });

  testWidgets('long-press mark unread reopens a read row', (tester) async {
    await tester.pumpWidget(
      await buildTestable(
        readContexts: {'ch1': now, 'ch2': now, 'thread:$threadIdRoot1': now},
      ),
    );
    await tester.pumpAndSettle();

    expect(_unreadRow('m1'), findsNothing);

    await tester.longPress(find.byKey(const ValueKey('inbox-row-m1')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('Mark unread'),
      ),
    );
    await tester.pumpAndSettle();

    expect(_unreadRow('m1'), findsOneWidget);
  });

  testWidgets('reading one row keeps another row\'s mark unread in the same '
      'channel', (tester) async {
    await tester.pumpWidget(
      await buildTestable(
        readContexts: {'ch1': now, 'ch2': now, 'thread:$threadIdRoot1': now},
      ),
    );
    await tester.pumpAndSettle();

    Future<void> rowAction(String id, String action) async {
      await tester.longPress(find.byKey(ValueKey('inbox-row-$id')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text(action),
        ),
      );
      await tester.pumpAndSettle();
    }

    // Two top-level rows in ch1, both already read through the channel.
    await rowAction('m1', 'Mark unread');
    await rowAction('ag1', 'Mark unread');
    expect(_unreadRow('ag1'), findsOneWidget);

    await rowAction('m1', 'Mark as read');
    expect(_unreadRow('m1'), findsNothing);
    expect(_unreadRow('ag1'), findsOneWidget);
  });

  testWidgets('long-press follows a thread and sets a reminder', (
    tester,
  ) async {
    final reminders = _CapturingReminderService();
    final remindersNotifier = _FakeRemindersNotifier(const []);
    await tester.pumpWidget(
      await buildTestable(
        remindersNotifier: () => remindersNotifier,
        overrides: [
          reminder.reminderServiceProvider.overrideWithValue(reminders),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ActivityPage)),
    );
    Finder sheetText(String text) => find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text(text),
    );

    // A thread row follows its root, and the menu then offers unfollow.
    await tester.longPress(find.byKey(const ValueKey('inbox-row-a1')));
    await tester.pumpAndSettle();
    await tester.tap(sheetText('Follow thread'));
    await tester.pumpAndSettle();
    expect(
      container.read(threadFollowsProvider).isFollowing(threadIdRoot1),
      isTrue,
    );

    await tester.longPress(find.byKey(const ValueKey('inbox-row-a1')));
    await tester.pumpAndSettle();
    expect(sheetText('Follow thread'), findsNothing);
    await tester.tap(sheetText('Unfollow thread'));
    await tester.pumpAndSettle();
    expect(
      container.read(threadFollowsProvider).isFollowing(threadIdRoot1),
      isFalse,
    );

    // A top-level row follows the message itself as a potential thread head.
    await tester.longPress(find.byKey(const ValueKey('inbox-row-m1')));
    await tester.pumpAndSettle();
    await tester.tap(sheetText('Follow thread'));
    await tester.pumpAndSettle();
    expect(container.read(threadFollowsProvider).isFollowing('m1'), isTrue);

    // Remind me opens the shared reminder sheet for the row's message.
    await tester.longPress(find.byKey(const ValueKey('inbox-row-m1')));
    await tester.pumpAndSettle();
    await tester.tap(sheetText('Remind me'));
    await tester.pumpAndSettle();
    expect(find.text('Remind me about this message'), findsOneWidget);
    await tester.tap(find.text('In 1 hour'));
    await tester.pumpAndSettle();

    final first = reminders.saved.single;
    expect(first.content['target'], {
      'eventId': 'm1',
      'channelId': 'ch1',
      'preview': 'Hey check this out',
      'authorPubkey':
          'a11ce00000000000000000000000000000000000000000000000000000000000',
    });
    expect(first.content['status'], 'pending');
    expect(first.content.containsKey('label'), isFalse);
    // A new reminder gets a fresh random `d` tag.
    expect(first.dTag, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(find.text('Reminder set'), findsOneWidget);
    expect(remindersNotifier.refreshes, 1);
  });

  testWidgets('long-press reschedules an existing reminder instead of adding '
      'one, keeping its note and label', (tester) async {
    final reminders = _CapturingReminderService();
    // An undated saved item another client labeled, and a dated reminder
    // with a note and no label.
    final bookmark = Reminder(
      id: 'reminder-d1',
      notBefore: null,
      status: 'pending',
      target: const ReminderTarget(
        eventId: 'm1',
        channelId: 'ch1',
        preview: 'Hey check this out',
        authorPubkey:
            'a11ce00000000000000000000000000000000000000000000000000000000000',
      ),
      note: 'Reply after standup',
      label: 'bookmark',
      createdAt: now - 60,
      eventId: 'reminder-event-1',
    );
    final unlabeled = Reminder(
      id: 'reminder-d2',
      notBefore: now + 600,
      status: 'pending',
      target: const ReminderTarget(
        eventId: 'a1',
        channelId: 'ch2',
        preview: 'Deployed the fix',
        authorPubkey: 'bob_pk',
      ),
      note: 'Check the dashboards',
      createdAt: now - 60,
      eventId: 'reminder-event-2',
    );
    final remindersNotifier = _FakeRemindersNotifier(
      [bookmark, unlabeled],
      heads: {'reminder-d1': 'bookmark'},
    );
    await tester.pumpWidget(
      await buildTestable(
        remindersNotifier: () => remindersNotifier,
        overrides: [
          reminder.reminderServiceProvider.overrideWithValue(reminders),
        ],
      ),
    );
    await tester.pumpAndSettle();

    Future<void> remindInAnHour(String rowId) async {
      await tester.longPress(find.byKey(ValueKey('inbox-row-$rowId')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remind me'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('In 1 hour'));
      await tester.pumpAndSettle();
    }

    await remindInAnHour('m1');
    final saved = reminders.saved.single;
    expect(saved.dTag, 'reminder-d1');
    expect(saved.notBefore, greaterThan(now));
    expect(saved.content['note'], 'Reply after standup');
    expect(saved.content['status'], 'pending');
    expect(saved.content['label'], 'bookmark');
    expect(find.text('Reminder updated'), findsOneWidget);

    await remindInAnHour('a1');
    final second = reminders.saved.last;
    expect(second.dTag, 'reminder-d2');
    expect(second.content['note'], 'Check the dashboards');
    expect(second.content.containsKey('label'), isFalse);
    expect(remindersNotifier.currentLabelCalls, ['reminder-d1']);
  });

  group('rescheduling a labeled reminder keeps the relay head label', () {
    Reminder bookmarked() => Reminder(
      id: 'reminder-d1',
      notBefore: null,
      status: 'pending',
      target: const ReminderTarget(
        eventId: 'm1',
        channelId: 'ch1',
        preview: 'Hey check this out',
        authorPubkey:
            'a11ce00000000000000000000000000000000000000000000000000000000000',
      ),
      note: 'Reply after standup',
      label: 'bookmark',
      createdAt: now - 60,
      eventId: 'reminder-event-1',
    );

    Future<_CapturingReminderService> rescheduleWithHead(
      WidgetTester tester,
      Object? head,
    ) async {
      final reminders = _CapturingReminderService();
      await tester.pumpWidget(
        await buildTestable(
          remindersNotifier: () => _FakeRemindersNotifier(
            [bookmarked()],
            heads: {'reminder-d1': head},
          ),
          overrides: [
            reminder.reminderServiceProvider.overrideWithValue(reminders),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.byKey(const ValueKey('inbox-row-m1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remind me'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('In 1 hour'));
      await tester.pumpAndSettle();
      return reminders;
    }

    testWidgets('a label removed elsewhere stays removed', (tester) async {
      final reminders = await rescheduleWithHead(tester, null);
      final saved = reminders.saved.single;
      expect(saved.dTag, 'reminder-d1');
      expect(saved.content['note'], 'Reply after standup');
      expect(saved.content.containsKey('label'), isFalse);
    });

    testWidgets('a label changed elsewhere keeps the new label', (
      tester,
    ) async {
      final reminders = await rescheduleWithHead(tester, 'read-later');
      expect(reminders.saved.single.content['label'], 'read-later');
    });

    testWidgets('a failed head read publishes nothing', (tester) async {
      final reminders = await rescheduleWithHead(
        tester,
        Exception('relay unavailable'),
      );
      expect(reminders.saved, isEmpty);
      expect(find.text('Couldn’t set reminder. Try again.'), findsOneWidget);
    });
  });

  testWidgets('long-press omits Follow in a Solo chat', (tester) async {
    await tester.pumpWidget(
      await buildTestable(
        channels: [
          Channel(
            id: 'ch1',
            name: 'Notes',
            channelType: 'stream',
            visibility: 'private',
            description: '',
            createdBy: 'x',
            createdAt: DateTime(2025),
            memberCount: 1,
            isMember: true,
            labels: const ['buzz.solo'],
          ),
          testChannels[1],
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.byKey(const ValueKey('inbox-row-m1')));
    await tester.pumpAndSettle();
    expect(find.text('Open conversation'), findsOneWidget);
    expect(find.text('Follow thread'), findsNothing);
  });

  testWidgets('long-press hides reminders when signed out', (tester) async {
    await tester.pumpWidget(
      await buildTestable(
        overrides: [reminder.reminderServiceProvider.overrideWithValue(null)],
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.byKey(const ValueKey('inbox-row-m1')));
    await tester.pumpAndSettle();
    expect(find.text('Follow thread'), findsOneWidget);
    expect(find.text('Remind me'), findsNothing);
  });

  testWidgets('Android All Activity reveals a read action inside the segment', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildTestable(
        tab: true,
        segments: const SizedBox(key: Key('android-activity-tabs'), height: 48),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
              .getTopLeft(find.byKey(const ValueKey('activity-section-Unread')))
              .dy -
          tester
              .getBottomLeft(find.byKey(const Key('android-activity-tabs')))
              .dy,
      24,
    );
    final row = find.byKey(const ValueKey('inbox-row-m1'));
    final swipe = find.ancestor(of: row, matching: find.byType(InboxReadSwipe));
    final widget = tester.widget<InboxReadSwipe>(swipe);
    expect(widget.segmentRadius, isNotNull);
    expect(widget.segmentColor, Colors.white);
    final badge = tester.widget<Container>(
      find.byKey(const ValueKey('activity-badge-m1')),
    );
    expect(
      (badge.decoration! as ShapeDecoration).color,
      const Color(0xfff5f5f6),
    );
    final avatar = tester.widget<CircleAvatar>(
      find.descendant(of: row, matching: find.byType(CircleAvatar)).first,
    );
    expect(avatar.backgroundColor, const Color(0xfff1f1f2));
    final destination = tester.widget<Container>(
      find.byKey(const ValueKey('activity-destination-m1')),
    );
    expect(
      (destination.decoration! as BoxDecoration).color,
      const Color(0xfff5f5f6),
    );
    final origin = tester.getCenter(row);
    final drag = await tester.startGesture(origin);
    await drag.moveBy(const Offset(-120, 0));
    await tester.pump();
    expect(find.text('Mark read'), findsWidgets);
    final background = tester.widget<Container>(
      find.byKey(const ValueKey('inbox-swipe-background-m1')),
    );
    expect(background.color, isNull);
    expect(background.decoration, isNull);
    await drag.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(row).dx, origin.dx);
    expect(tester.widget<InboxReadSwipe>(swipe).isRead, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('iOS Reduce Motion keeps partial swipe feedback at full size', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(
      await buildTestable(tab: true, segments: const SizedBox(height: 48)),
    );
    await tester.pumpAndSettle();
    final row = _unreadRow('m1');
    expect(
      find.descendant(of: row, matching: find.byType(Dismissible)),
      findsOneWidget,
    );
    final drag = await tester.startGesture(tester.getCenter(row));
    await drag.moveBy(const Offset(-50, 0));
    await drag.moveBy(const Offset(-120, 0));
    await tester.pump();
    final feedback = find.byKey(const ValueKey('inbox-swipe-background-m1'));
    final scale = tester.widget<Transform>(
      find.descendant(of: feedback, matching: find.byType(Transform)).first,
    );
    expect(scale.transform.getMaxScaleOnAxis(), 1);
    expect(scale.transform.entry(0, 0), 1);
    await drag.up();
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final direction in TextDirection.values) {
    testWidgets(
      'Activity shares the Summary ring and snaps back on a short swipe (${direction.name})',
      (tester) async {
        await tester.pumpWidget(
          await buildTestable(
            textDirection: direction,
            readContexts: {
              'ch1': now,
              'ch2': now,
              'thread:$threadIdRoot1': now,
            },
          ),
        );
        await tester.pumpAndSettle();
        final row = find.byKey(const ValueKey('inbox-row-m1'));
        final origin = tester.getCenter(row);
        final sign = direction == TextDirection.ltr ? -1.0 : 1.0;
        final drag = await tester.startGesture(origin);
        await drag.moveBy(Offset(50 * sign, 0));
        await drag.moveBy(Offset(120 * sign, 0));
        await tester.pump();
        expect((tester.getCenter(row).dx - origin.dx) * sign, greaterThan(0));
        final action = find.byKey(const ValueKey('inbox-swipe-background-m1'));
        expect(
          find.descendant(of: action, matching: find.text('Mark unread')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: action, matching: find.byType(Material)),
          findsNothing,
        );
        final ring = find.descendant(
          of: action,
          matching: find.byType(CircularProgressIndicator),
        );
        expect(
          tester.widget<CircularProgressIndicator>(ring).value,
          inExclusiveRange(0, 1),
        );
        await drag.up();
        await tester.pumpAndSettle();
        expect(tester.getCenter(row), origin);
        if (ring.evaluate().isNotEmpty) {
          expect(tester.widget<CircularProgressIndicator>(ring).value, 0);
        }
        expect(_unreadRow('m1'), findsNothing);
      },
    );
  }

  testWidgets('commits the inbox read-state action past the swipe threshold', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildTestable(
        readContexts: {'ch1': now, 'ch2': now, 'thread:$threadIdRoot1': now},
      ),
    );
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('inbox-row-m1'));
    await tester.drag(row, const Offset(-500, 0));
    await tester.pumpAndSettle();

    expect(_unreadRow('m1'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('inbox-swipe-background-m1')),
      findsNothing,
    );
  });

  testWidgets('falls back to a compact npub when user is not cached', (
    tester,
  ) async {
    await tester.pumpWidget(await buildTestable(users: const {}));
    await tester.pumpAndSettle();

    // Sender label falls back to the compact npub of the author's key.
    expect(
      find.text(
        'a11ce00000000000000000000000000000000000000000000000000000000000',
      ),
      findsNothing,
    );
    expect(find.text('npub15yw\u2026ccpw'), findsOneWidget);
    expect(find.text('Alice'), findsNothing);
  });

  group('replies also sent to the channel', () {
    const alice =
        'a11ce00000000000000000000000000000000000000000000000000000000000';
    final olderMention = FeedItem(
      id: 'm-old',
      kind: 9,
      pubkey: alice,
      content: 'older mention elsewhere',
      createdAt: now - 500,
      channelId: 'ch1',
      channelName: 'general',
      tags: const [],
      category: 'mention',
    );
    FeedItem reply(String id, int age, {bool sentToChannel = false}) =>
        FeedItem(
          id: id,
          kind: 9,
          pubkey: 'bob_pk',
          content: 'reply $id',
          createdAt: now - age,
          channelId: 'ch1',
          channelName: 'general',
          tags: [
            const ['e', threadIdRoot1, '', 'root'],
            const ['e', threadIdRoot1, '', 'reply'],
            if (sentToChannel) const ['broadcast', '1'],
          ],
          category: 'activity',
        );
    final broadcast = reply('bc', 200, sentToChannel: true);
    final ordinary = reply('r2', 100);
    HomeFeedResponse feedOf(List<FeedItem> activity) => HomeFeedResponse(
      mentions: [olderMention],
      needsAction: const [],
      activity: activity,
      agentActivity: const [],
    );

    // Marking the row read reads each reply also sent to the channel by its
    // own mark, never the channel marker, so the older mention stays unread.
    for (final scenario in [
      (
        name: 'a row of only that reply',
        activity: [broadcast],
        row: 'bc',
        people: false,
        thread: false,
      ),
      (
        name: 'a thread row with an ordinary reply',
        activity: [broadcast, ordinary],
        row: 'r2',
        people: false,
        thread: true,
      ),
      (
        name: 'a sender-filtered row of only that reply',
        activity: [broadcast],
        row: 'bc',
        people: true,
        thread: false,
      ),
    ]) {
      testWidgets('Mark read on ${scenario.name} keeps other unread', (
        tester,
      ) async {
        await tester.pumpWidget(
          await buildTestable(feed: feedOf(scenario.activity)),
        );
        await tester.pumpAndSettle();
        if (scenario.people) {
          await tester.tap(find.byKey(const ValueKey('activity-sender-menu')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('People').last);
          await tester.pumpAndSettle();
        }

        final row = find.byKey(ValueKey('inbox-row-${scenario.row}'));
        await tester.drag(row, const Offset(-500, 0));
        await tester.pumpAndSettle();

        final contexts = ProviderScope.containerOf(
          tester.element(find.byType(ActivityPage)),
        ).read(readStateProvider).contexts;
        expect(contexts[msgContextKey('bc')], broadcast.createdAt);
        expect(contexts.containsKey('ch1'), isFalse);
        expect(
          contexts[threadContextKey(threadIdRoot1)],
          scenario.thread ? ordinary.createdAt : isNull,
        );
        expect(_unreadRow('m-old'), findsOneWidget);
      });
    }

    testWidgets('a thread row led by that reply opens the thread', (
      tester,
    ) async {
      await tester.pumpWidget(
        await buildTestable(feed: feedOf([broadcast, ordinary])),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('inbox-row-r2')));
      await tester.pumpAndSettle();

      final page = tester.widget<ChannelDetailPage>(
        find.byType(ChannelDetailPage),
      );
      expect(page.initialMessageId, 'bc');
      expect(page.initialThreadRootId, threadIdRoot1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });
}

class _FakeActivityNotifier extends ActivityNotifier {
  final HomeFeedResponse _feed;
  _FakeActivityNotifier(this._feed);

  void replace(HomeFeedResponse feed) => state = AsyncData(feed);

  @override
  Future<HomeFeedResponse> build() async => _feed;
}

class _PendingActivityNotifier extends ActivityNotifier {
  @override
  Future<HomeFeedResponse> build() => Completer<HomeFeedResponse>().future;
}

class _ErrorActivityNotifier extends ActivityNotifier {
  @override
  Future<HomeFeedResponse> build() => Future.error('Connection refused');
}

class _FakeChannelsNotifier extends ChannelsNotifier {
  @override
  bool hasCompleteUnreadWindow(String id) => true;
  final List<Channel> _channels;
  @override
  final Set<String> hiddenDmIds;
  _FakeChannelsNotifier(this._channels, this.hiddenDmIds);

  @override
  Future<List<Channel>> build() async => _channels;
}

class _FakeUserCacheNotifier extends UserCacheNotifier {
  final Map<String, UserProfile> _users;
  _FakeUserCacheNotifier(this._users);

  @override
  Map<String, UserProfile> build() => _users;
}

class _RecordingUserCacheNotifier extends _FakeUserCacheNotifier {
  _RecordingUserCacheNotifier(super._users);
  final preloaded = <String>{};
  final rechecked = <String>{};

  @override
  Future<bool> preload(List<String> pubkeys) async {
    preloaded.addAll(pubkeys);
    return true;
  }

  @override
  void requestInBackground(Iterable<String> pubkeys) =>
      rechecked.addAll(pubkeys);
}

class _SignedInConfig extends RelayConfigNotifier {
  static const relay = 'https://relay.test';
  static final secret = '1' * 64;

  @override
  RelayConfig build() => RelayConfig(
    baseUrl: relay,
    nsec: nostr.Nip19.encode(prefix: nostr.Nip19Prefix.nsec, data: secret),
  );
}

/// Answers profile queries from [profiles], noting the authors of each.
class _ProfileSession extends RelaySessionNotifier {
  _ProfileSession(this.profiles);
  final Map<String, NostrEvent> profiles;
  final asked = <List<String>>[];

  /// Holds each answer while set and not complete.
  Completer<void>? hold;

  @override
  SessionState build() =>
      const SessionState(status: SessionStatus.disconnected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (!filter.kinds.contains(0)) return const [];
    asked.add(filter.authors ?? const []);
    final authors = asked.last;
    await hold?.future;
    return [for (final author in authors) ?profiles[author]];
  }
}

/// A profile newer than any saved one. [owner] stands in for a signed
/// attestation; [_profileOverrides] reads it.
NostrEvent _profileEvent(String pubkey, {String? owner}) => NostrEvent(
  id: 'v2',
  pubkey: pubkey,
  createdAt: 2,
  kind: 0,
  tags: [
    if (owner != null) ['owner', owner],
  ],
  content: jsonEncode({'name': 'Fresh'}),
  sig: 'sig',
);

/// A signed-in account whose profile lookups [session] answers. Fake async
/// can't run the parser's isolate.
List<Override> _profileOverrides(_ProfileSession session) => [
  relayConfigProvider.overrideWith(_SignedInConfig.new),
  relaySessionProvider.overrideWith(() => session),
  profileEventBatchParserProvider.overrideWithValue(
    (events) async => [
      for (final event in events)
        (
          profile: UserProfile(
            pubkey: event.pubkey,
            displayName: 'Fresh',
            ownerPubkey: event.getTagValue('owner'),
          ),
          createdAt: event.createdAt,
          eventId: event.id,
        ),
    ],
  ),
  for (final id in ['ch1', 'ch2'])
    channelMembersProvider(
      id,
    ).overrideWith((ref) async => const <ChannelMember>[]),
];

/// Settles, and gives a lookup still batching the time to be sent.
Future<void> _settleLookups(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
}

Override _directoryOf(ValueNotifier<Set<String>> source) =>
    knownAgentPubkeysProvider.overrideWith((ref) {
      source.addListener(ref.invalidateSelf);
      ref.onDispose(() => source.removeListener(ref.invalidateSelf));
      return source.value;
    });

FeedItem _feedMention(String id, String pubkey, String channelId) => FeedItem(
  id: id,
  kind: 9,
  pubkey: pubkey,
  content: 'body $id',
  createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 100,
  channelId: channelId,
  channelName: 'general',
  tags: const [],
  category: 'mention',
);

HomeFeedResponse _mentionFeed(List<FeedItem> mentions) => HomeFeedResponse(
  mentions: mentions,
  needsAction: const [],
  activity: const [],
  agentActivity: const [],
);

class _FakeReadStateNotifier extends ReadStateNotifier {
  final Map<String, int> _contexts;
  final Map<String, String> forced;
  _FakeReadStateNotifier(this._contexts, this.forced);

  @override
  ReadStateState build() => ReadStateState(
    isReady: true,
    pubkey: 'me_pk',
    contexts: Map.unmodifiable(_contexts),
    forcedUnreadContexts: forced,
    version: 1,
  );

  @override
  void markMessagesRead(Map<String, int> messages) {
    for (final mark in messages.entries) {
      markContextRead('msg:${mark.key}', mark.value, explicit: true);
    }
  }

  @override
  void markContextRead(
    String contextId,
    int unixTimestamp, {
    bool clearForcedMessages = false,
    bool explicit = false,
    bool fromReadingDwell = false,
  }) {
    state = state.copyWithContext(contextId, unixTimestamp);
  }

  @override
  Future<bool> setThreadFollow(
    String channelId,
    String rootId,
    bool follow,
  ) async {
    state = ReadStateState(
      isReady: state.isReady,
      pubkey: state.pubkey,
      contexts: state.contexts,
      version: state.version + 1,
      forcedUnreadContexts: state.forcedUnreadContexts,
      threadFollows: {
        ...state.threadFollows,
        threadFollowKey(channelId, rootId): (follow: follow, at: 1),
      },
      threadFollowsIncomplete: false,
    );
    return true;
  }
}

class _FakeRemindersNotifier extends RemindersNotifier {
  final List<Reminder> _reminders;
  _FakeRemindersNotifier(this._reminders, {this.heads = const {}});

  int refreshes = 0;

  /// The relay's current head label per `d` tag; an [Exception] value makes
  /// [currentLabel] throw it. A missing key reads as no head.
  final Map<String, Object?> heads;
  final currentLabelCalls = <String>[];

  @override
  Future<String?> currentLabel(String dTag) async {
    currentLabelCalls.add(dTag);
    final head = heads[dTag];
    if (head is Exception) throw head;
    return head as String?;
  }

  @override
  Future<List<Reminder>> build() async => _reminders;

  @override
  Future<void> refresh() async => refreshes++;
}

class _FakeComposeDraftsNotifier extends ComposeDraftsNotifier {
  final List<ComposeDraft> _drafts;
  _FakeComposeDraftsNotifier(this._drafts);

  @override
  String get scope => 'test';

  @override
  List<ComposeDraft> build() => _drafts;
}

/// The real [reminder.ReminderService] over a relay that records what it
/// would publish, so tests read back the decrypted reminder it wrote.
class _CapturingReminderService extends reminder.ReminderService {
  final _RecordingReminderRelay _relay;
  final reminder.ReminderCrypto _crypto;

  _CapturingReminderService._(this._relay, this._crypto)
    : super(signedEventRelay: _relay, crypto: _crypto);

  factory _CapturingReminderService() {
    final keys = nostr.Keys.generate();
    return _CapturingReminderService._(
      _RecordingReminderRelay(keys.nsec),
      reminder.ReminderCrypto(keys.nsec, keys.public),
    );
  }

  /// Each published reminder: its tags and decrypted JSON content.
  List<({String dTag, int notBefore, Map<String, dynamic> content})>
  get saved => [
    for (final event in _relay.submitted)
      (
        dTag: event.tags.firstWhere((tag) => tag.first == 'd')[1],
        notBefore: int.parse(
          event.tags.firstWhere((tag) => tag.first == 'not_before')[1],
        ),
        content:
            jsonDecode(_crypto.decrypt(event.content)) as Map<String, dynamic>,
      ),
  ];
}

class _RecordingReminderRelay extends SignedEventRelay {
  _RecordingReminderRelay(String nsec)
    : super(session: RelaySessionNotifier(), nsec: nsec);

  final submitted = <({String content, List<List<String>> tags})>[];

  @override
  Future<NostrEvent> submit({
    required int kind,
    required String content,
    required List<List<String>> tags,
    int? createdAt,
    FutureOr<void> Function(NostrEvent event)? onSigned,
    Future<bool> Function()? mayPublish,
  }) async {
    submitted.add((content: content, tags: tags));
    return NostrEvent(
      id: 'ok',
      pubkey: '',
      createdAt: 0,
      kind: kind,
      tags: const [],
      content: '',
      sig: '',
    );
  }
}

class _HeldDmActions extends Fake implements ChannelActions {
  final result = Completer<Channel>();
  bool started = false;

  @override
  Future<Channel> openDm({
    required List<String> pubkeys,
    bool waitForChannelList = true,
    bool includeHistory = false,
  }) {
    started = true;
    return result.future;
  }
}
