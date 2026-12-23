import '../../helpers/widget_helpers.dart';

import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/widgets/section_state_chevron.dart';
import 'package:buzz/features/channels/channel_sections/channel_sections_manager.dart';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_sections/channel_sections_provider.dart';
import 'package:buzz/features/channels/channel_filter/channel_filter_activity.dart';
import 'package:buzz/features/channels/channel_sections/section_reorder_sheet.dart';
import 'package:buzz/features/channels/channel_stars/channel_stars_provider.dart';
import 'package:buzz/features/channels/channel_stars/channel_stars_storage.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/me/me_page.dart';
import 'package:buzz/features/channels/me/me_unread_provider.dart';
import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/features/profile/profile_provider.dart';
import 'package:buzz/shared/me/default_agent.dart';
import 'package:buzz/shared/me/me_assistants.dart';
import 'package:buzz/shared/me/me_groups.dart';
import 'package:buzz/shared/me/me_project_creation.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/me/me_sync.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/filter_chip_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'sidebar_sync_fixture.dart';

/// Home renders desktop's unified sidebar once its records arrive: its
/// order, its filings across team and Solo rows, and no edits mobile can't
/// save.
void main() {
  testWidgets(
    'shared workspace saves keep New chat available and recover by ID',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      var relay = SidebarRelay();
      relay.session.debugRelayUrl = 'https://relay.example';
      const layout = {
        'version': 1,
        'sections': [
          {'id': 'launch', 'name': 'Launch', 'order': 0},
        ],
        'assignments': {'general': 'launch'},
        'sectionOrder': ['group:launch'],
        'legacyImportClosed': true,
      };
      final head = relay.event('channel-workspaces', layout, nowSeconds() - 30);
      final chat = ValueNotifier<VoidCallback?>(null);
      final workspace = ValueNotifier<VoidCallback?>(null);
      addTearDown(chat.dispose);
      addTearDown(workspace.dispose);
      Future<void> open({bool failSolo = false}) async {
        if (failSolo) {
          relay.rejectHistoryFor = MeGroups.coordinate('https://relay.example');
        }
        await tester.pumpWidget(
          ProviderScope(
            retry: (_, _) => null,
            overrides: [
              savedPrefsProvider.overrideWithValue(prefs),
              relayConfigProvider.overrideWith(() => _Config(relay.keys.nsec)),
              relaySessionProvider.overrideWith(() => relay.session),
              activeCommunityProvider.overrideWith(
                (ref) async => Community(
                  id: 'example',
                  name: 'Example',
                  relayUrl: 'https://relay.example',
                  addedAt: DateTime(2026),
                ),
              ),
              channelsProvider.overrideWith(_NoChannels.new),
              if (!failSolo)
                meGroupsProvider.overrideWith(
                  (ref) => Stream.value(const MeGroups()),
                ),
              defaultAgentProvider.overrideWith((ref) => Stream.value(null)),
              meAssistantsProvider.overrideWith((ref) async => []),
            ],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: MePage(newChatAction: chat, newWorkspaceAction: workspace),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // A shared layout arriving after submit cannot release the Solo writer.
      await open();
      final initial = ProviderScope.containerOf(
        tester.element(find.byType(MePage)),
      );
      await const MeProjectCreation(
        'draft',
        'Legacy',
      ).save(initial.read(meSyncProvider));
      workspace.value!();
      await tester.pumpAndSettle();
      final legacyOk = relay.holdOk = Completer<void>();
      await tester.tap(find.text('Resume'));
      await tester.pumpAndSettle();
      expect(
        relay.published.single.getTagValue('d'),
        MeGroups.coordinate('https://relay.example'),
      );
      relay.emit(head);
      await tester.pumpAndSettle();
      expect(initial.read(channelSectionsProvider).editable, isFalse);
      expect(chat.value, isNull);
      legacyOk.complete();
      await tester.pumpAndSettle();
      expect(chat.value, isNotNull);
      await tester.pumpWidget(const SizedBox());
      await prefs.clear();
      relay = SidebarRelay(keys: relay.keys);
      await open();
      expect(chat.value, isNotNull);
      final android =
          Theme.of(tester.element(find.byType(MePage))).platform ==
          TargetPlatform.android;
      if (android) {
        workspace.value!();
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'Mobile draft');
      }
      // The first shared layout arrives while the fresh name is being typed.
      relay
        ..stored.add(head)
        ..emit(head);
      await tester.pumpAndSettle();
      expect(
        ProviderScope.containerOf(
          tester.element(find.byType(MePage)),
        ).read(channelSectionsProvider).editable,
        isFalse,
      );
      if (!android) {
        expect(workspace.value, isNull);
        return;
      }
      final hold = relay.holdWriter = Completer<void>();
      await tester.tap(find.widgetWithText(FilledButton, 'Create workspace'));
      await tester.pumpAndSettle();
      expect(relay.writerQueries, ['channel-workspaces']);
      expect(chat.value, isNotNull);
      expect(workspace.value, isNull);
      relay.writerFailures = 1;
      hold.complete();
      await tester.pumpAndSettle();
      expect(relay.published, isEmpty);
      expect(find.textContaining('Workspace setup saved'), findsOneWidget);
      expect(
        prefs.getKeys().map(prefs.get).join(),
        isNot(contains('Mobile draft')),
      );
      // A legacy filing can coexist with the new shared draft.
      final sync = ProviderScope.containerOf(
        tester.element(find.byType(MePage)),
      ).read(meSyncProvider);
      const legacy = MeProjectCreation('old', 'Earlier', channelId: 'chat');
      await legacy.save(sync);
      // Recreate the page and providers, leaving the encrypted intents on disk.
      await tester.pumpWidget(const SizedBox());
      final previous = relay;
      relay = SidebarRelay(keys: previous.keys);
      relay.session.debugRelayUrl = 'https://relay.example';
      relay.stored.addAll(previous.stored);
      await prefs.reload();
      // No Solo cache and the first read fails. The shared layout is closed
      // to legacy imports, so it can still resume, save and discard setup.
      await open(failSolo: true);
      final restarted = ProviderScope.containerOf(
        tester.element(find.byType(MePage)),
      );
      expect(restarted.read(meGroupsProvider).hasError, isTrue);
      expect(chat.value, isNull);
      expect(workspace.value, isNotNull);
      workspace.value!();
      await tester.pumpAndSettle();
      expect(find.textContaining('Mobile draft'), findsOneWidget);
      expect(find.text('Discard setup'), findsOneWidget);
      final confirm = relay.holdOk = Completer<void>();
      await tester.tap(find.text('Resume'));
      await tester.pumpAndSettle();
      final created = relay.decrypt(relay.published.single) as Map;
      expect(created['sections'].last['name'], 'Mobile draft');
      expect(created['assignments'], layout['assignments']);
      expect(created['sectionOrder'], layout['sectionOrder']);
      // The write reached the relay, but the confirmation read fails.
      relay.writerFailures = 1;
      confirm.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('Workspace setup saved'), findsOneWidget);
      workspace.value!();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Resume'));
      await tester.pumpAndSettle();
      expect(relay.published, hasLength(1));
      workspace.value!();
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('Unfinished workspace'), findsNothing);

      // Abandoning a later failed setup leaves the first workspace alone.
      await tester.enterText(find.byType(TextField), 'Discard this');
      await tester.pump();
      relay.writerFailures = 1;
      await tester.tap(find.widgetWithText(FilledButton, 'Create workspace'));
      await tester.pumpAndSettle();
      workspace.value!();
      await tester.pumpAndSettle();
      expect(find.textContaining('Discard this'), findsOneWidget);
      await tester.tap(find.text('Discard setup'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(relay.published, hasLength(1));
      await prefs.reload();
      final current = restarted.read(meSyncProvider);
      expect(MeProjectCreation.pending(current, shared: true), isNull);
      final retained = MeProjectCreation.pending(current)!;
      expect(retained.name, legacy.name);
      expect(retained.channelId, legacy.channelId);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.mobile(),
  );

  testWidgets('Home renders workspaces and files Solo chats', (tester) async {
    tester.view.physicalSize = const Size(1170, 6000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final orderStore = _OrderStore();
    final previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = orderStore;
    addTearDown(() => SharedPreferencesStorePlatform.instance = previousStore);
    final prefs = await SharedPreferences.getInstance();
    final relay = SidebarRelay();
    final soloUnread = _SoloUnread();
    final pins = _Stars(id: 'pinned');
    // The relay this Home's config names; its store holds the heads below.
    relay.session.debugRelayUrl = 'https://relay.example';
    _viewer = relay.pubkey;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // Before desktop's unified record, the legacy Team sections apply.
    relay.stored.add(
      relay.event('channel-sections', {
        'version': 1,
        // Stored out of display order, as a Move up leaves them.
        'sections': [
          {'id': 'old', 'name': 'Old', 'order': 1},
          {'id': 'newer', 'name': 'Newer', 'order': 0},
        ],
        'assignments': {'design-crit': 'old'},
      }, now - 60),
    );

    late ValueNotifier<VoidCallback?> newChat;
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          relayConfigProvider.overrideWith(() => _Config(relay.keys.nsec)),
          relaySessionProvider.overrideWith(() => relay.session),
          activeCommunityProvider.overrideWith(
            (ref) async => Community(
              id: 'example',
              name: 'Example',
              relayUrl: 'https://relay.example',
              addedAt: DateTime(2026),
            ),
          ),
          // Isolate workspace writes from profile presence heartbeats.
          presenceProvider.overrideWith(_Presence.new),
          channelsProvider.overrideWith(_Channels.new),
          channelFilterActivityProvider(
            'solo-scratch',
          ).overrideWith((_) => AsyncData(now - 8 * 86400)),
          meGroupsProvider.overrideWith(
            (ref) => Stream.value(
              const MeGroups(
                groups: [
                  // Shares Newer's ID, so Newer projects under another.
                  {'id': 'newer', 'name': 'Focus', 'defaultTemplateId': ''},
                ],
              ),
            ),
          ),
          defaultAgentProvider.overrideWith((ref) => Stream.value(null)),
          meAssistantsProvider.overrideWith((ref) async => []),
          channelStarsProvider.overrideWith(_Stars.new),
          channelPinsProvider.overrideWith(() => pins),
          meUnreadChannelIdsProvider.overrideWith(() => soloUnread),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: HomePage(
            settingsPageBuilder: (_) => const SizedBox(),
            onAgents: (_) {},
            openBestieConversation: (_, _, _) async {},
            mePageBuilder: (_, chat, project) => MePage(
              sliver: true,
              newChatAction: newChat = chat,
              newWorkspaceAction: project,
            ),
          ),
        ),
      ),
    );
    WidgetHelpers.selectMessagesTab(tester);
    await tester.pumpAndSettle();

    Finder inList(String text) => find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.text(text),
    );
    double top(String text) => tester.getTopLeft(inList(text)).dy;

    for (final label in ['Old', 'Solo']) {
      final header = find
          .ancestor(
            of: inList(label),
            matching: find.byType(label == 'Solo' ? InkWell : GestureDetector),
          )
          .first;
      final expandedTop = top(label);
      await tester.tap(inList(label));
      await tester.pumpAndSettle();
      expect(top(label), expandedTop);
      expect(
        tester.getBottomLeft(header).dy -
            tester.getBottomLeft(inList(label)).dy,
        closeTo(Grid.inventoryRowInset, 0.01),
      );
      expect(
        top(label) - tester.getTopLeft(header).dy,
        Grid.inventorySectionTopInset,
      );
      double chevronCenter(IconData icon) => tester
          .getCenter(find.descendant(of: header, matching: find.byIcon(icon)))
          .dy;
      expect(
        chevronCenter(BuzzIcons.chevronRight),
        tester.getCenter(inList(label)).dy,
      );
      await tester.tap(inList(label));
      await tester.pumpAndSettle();
      expect(
        chevronCenter(BuzzIcons.chevronDown),
        tester.getCenter(inList(label)).dy,
      );
      expect(top(label), expandedTop);
    }

    Future<void> openEdit() async {
      await tester.tap(find.byTooltip('Messages options'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Edit sections'));
      await tester.tap(find.text('Edit sections'));
      await tester.pump();
      expect(find.byType(ReorderableListView), findsNothing);
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byTooltip('Messages options'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(ReorderableListView), findsNothing);
    final view = find.byKey(const ValueKey('messages-display-View'));
    await tester.tap(view);
    await tester.pumpAndSettle();
    // The Unreads chip replaced the Unreads view.
    expect(find.widgetWithText(MenuItemButton, 'Unreads'), findsNothing);
    await tester.tap(find.widgetWithText(MenuItemButton, 'All chats'));
    await tester.pumpAndSettle();
    expect(find.text('All chats'), findsOneWidget);
    await tester.tap(find.byTooltip('Discard changes'));
    await tester.pumpAndSettle();
    Future<void> openDisplay() async {
      await tester.tap(find.byTooltip('Messages options'));
      await tester.pumpAndSettle();
    }

    await openDisplay();
    expect(find.text('All chats'), findsNothing);
    expect(find.text('Sort'), findsOneWidget);
    Future<void> choose(Finder control, String label) async {
      await tester.tap(control);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(MenuItemButton, label));
      await tester.pumpAndSettle();
    }

    final sort = find.byKey(const ValueKey('messages-display-Sort'));
    await choose(sort, 'Recent');
    await choose(view, 'All chats');
    expect(find.text('Section containers'), findsNothing);
    await tester.tap(find.byTooltip('Apply changes'));
    await tester.pumpAndSettle();
    await openDisplay();
    expect(find.text('Recent'), findsOneWidget);
    expect(find.text('All chats'), findsOneWidget);
    await choose(sort, 'Recent');
    await choose(view, 'All chats');
    await tester.tap(find.byTooltip('Apply changes'));
    await tester.pumpAndSettle();

    // Legacy sections stay editable, and their moves follow display order.
    expect(top('design-crit'), greaterThan(top('Old')));
    expect(top('Old'), greaterThan(top('Newer')));
    await openEdit();

    await tester.tap(find.byTooltip('Old actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    expect(find.text('Rename Section'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Old actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(find.text('Delete "Old"?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Discard order'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Discard changes'), findsNothing);
    // Team actions follow the Team section, not the Solo project sharing its
    // ID.
    for (final (header, team) in [('Newer', true), ('Focus', false)]) {
      await openEdit();
      final menu = find.byTooltip('$header actions');
      expect(menu, team ? findsOneWidget : findsNothing);
      expect(
        find.byTooltip('Move $header with the up and down arrow keys'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Discard order'));
      await tester.pumpAndSettle();
    }

    // A Solo project header tells a screen reader whether it is expanded.
    final semantics = tester.ensureSemantics();
    final focus = find.bySemanticsLabel('Focus');
    expect(
      tester.getSemantics(focus),
      isSemantics(isButton: true, hasExpandedState: true, isExpanded: true),
    );
    await tester.tap(inList('Focus'));
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(focus),
      isSemantics(isButton: true, hasExpandedState: true, isExpanded: false),
    );
    semantics.dispose();

    // Filter to the Old project, which desktop's records below drop.
    await tester.ensureVisible(find.text('Workspace'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Workspace'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Old').last);
    await tester.pumpAndSettle();
    expect(inList('design-crit'), findsOneWidget);
    expect(inList('Team'), findsNothing);

    // Desktop saves its unified records; they arrive live.
    final unified = {
      'version': 1,
      'sections': [
        {'id': 'launch', 'name': 'Launch', 'icon': '🚀', 'order': 0},
        {'id': 'later', 'name': 'Later', 'order': 1},
      ],
      'assignments': {'design-crit': 'launch', 'solo-plan': 'launch'},
      // Saved with Team above Solo. Later is newer than the reorder, so
      // it follows Launch.
      'sectionOrder': ['starred', 'group:launch', 'channels', 'solo', 'dms'],
      'legacyImportClosed': true,
    };
    for (final head in [
      relay.event('channel-workspaces', unified, now),
      relay.event('channel-workspace-sort', {
        'version': 1,
        'groups': {'section:launch': 'recent'},
      }, now),
    ]) {
      relay
        ..stored.add(head)
        ..emit(head);
    }
    await tester.pumpAndSettle();
    expect(inList('Old'), findsNothing);
    expect(inList('Focus'), findsNothing);
    // With its project gone, the chip falls back to All.
    expect(inList('Team'), findsOneWidget);
    expect(find.text('Workspace'), findsOneWidget);
    // and stays there when the project comes back.
    for (final (offset, record) in [
      (
        1,
        {
          ...unified,
          'sections': [
            ...unified['sections']! as List,
            {'id': 'old', 'name': 'Old', 'order': 2},
          ],
        },
      ),
      (2, unified),
    ]) {
      final head = relay.event('channel-workspaces', record, now + offset);
      relay
        ..stored.add(head)
        ..emit(head);
      await tester.pumpAndSettle();
      expect(inList('Old'), offset == 1 ? findsOneWidget : findsNothing);
      expect(inList('Team'), findsOneWidget);
    }

    expect(find.byTooltip('pinned'), findsOneWidget);
    expect(inList('pinned'), findsOneWidget);
    expect(inList('Pins'), findsNothing);
    expect(
      tester.getCenter(find.byTooltip('pinned')).dy,
      lessThan(top('Launch')),
    );
    final order = [
      'Launch',
      'Later',
      'Team',
      'general',
      'Solo',
      'solo-scratch',
      'Direct messages',
    ];
    for (final (index, label) in order.indexed.skip(1)) {
      expect(
        top(label),
        greaterThan(top(order[index - 1])),
        reason: '$label follows ${order[index - 1]}',
      );
    }
    expect(find.byTooltip('Messages options'), findsOneWidget);
    for (final label in ['Solo', 'Direct messages', 'Team', 'Launch']) {
      expect(find.byTooltip('$label options'), findsNothing);
    }
    expect(
      tester.getTopLeft(find.byIcon(BuzzIcons.messageCircle).first).dx,
      tester.getTopLeft(find.byKey(const ValueKey('channel-icon-general'))).dx,
    );
    final emoji = tester.getRect(
      find.ancestor(of: inList('🚀'), matching: find.byType(FittedBox)).first,
    );
    final channelIcon = tester.getRect(
      find.byKey(const ValueKey('channel-icon-general')),
    );
    // The section heading and its quick filter chip.
    expect(
      find.widgetWithText(SectionHeadingLabel, 'Favorites'),
      findsOneWidget,
    );
    expect(find.text('Favorites'), findsNWidgets(2));
    expect(inList('solo-star'), findsOneWidget);
    expect(find.byTooltip('solo-star'), findsNothing);
    expect(
      tester.getTopLeft(inList('Later')).dx,
      tester.getTopLeft(inList('Team')).dx,
    );
    expect(emoji.center.dx, channelIcon.center.dx);
    expect(emoji.center.dy, tester.getCenter(inList('Launch')).dy);
    expect(emoji.size, channelIcon.size);
    expect(tester.getTopLeft(inList('Launch')).dx - emoji.right, 8);
    expect(tester.getTopLeft(inList('general')).dx - channelIcon.right, 8);
    expect(inList('solo-plan'), findsOneWidget);
    // Unread, it stays in the project it is filed in.
    expect(find.text('Unread'), findsNothing);
    expect(top('solo-plan'), greaterThan(top('Launch')));
    expect(top('solo-plan'), lessThan(top('Later')));
    pins.setOnly('solo-plan');
    await tester.pumpAndSettle();
    expect(find.byTooltip('solo-plan'), findsOneWidget);
    // Pins shows no unread, so an unread pinned chat keeps its row too.
    expect(inList('solo-plan'), findsNWidgets(2));
    pins.setOnly('pinned');
    await tester.pumpAndSettle();
    expect(find.byTooltip('solo-plan'), findsNothing);
    expect(top('solo-plan'), greaterThan(top('Launch')));
    soloUnread.setUnread(false);
    await tester.pumpAndSettle();
    // A workspace holds team and Solo rows alike, in desktop's sort.
    for (final filed in ['design-crit', 'solo-plan']) {
      expect(top(filed), greaterThan(top('Launch')));
      expect(top(filed), lessThan(top('Later')));
    }
    expect(top('solo-plan'), lessThan(top('design-crit')));
    expect(inList('No chats yet'), findsNothing);

    await tester.tap(inList('Launch'));
    await tester.pumpAndSettle();
    expect(inList('design-crit'), findsNothing);
    // A project chip lists its section expanded, whatever its collapsed
    // state, and only that section.
    // On a narrow phone the chip row scrolls to reveal the menu chip.
    await tester.ensureVisible(find.text('Workspace'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Workspace'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Launch').last);
    await tester.pumpAndSettle();
    expect(inList('design-crit'), findsOneWidget);
    expect(inList('Team'), findsNothing);
    newChat.value!();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Workspace: Launch'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'Later'),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Workspace: Later'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    // While the chip controls expansion, the heading has no disclosure.
    final chipSemantics = tester.ensureSemantics();
    expect(find.byKey(const ValueKey('Launch')), findsNothing);
    expect(
      tester.getSemantics(find.widgetWithText(SectionHeadingLabel, 'Launch')),
      isSemantics(isButton: false, hasExpandedState: false),
    );
    chipSemantics.dispose();
    await tester.tap(
      find.descendant(
        of: find.byType(SectionHeadingLabel),
        matching: find.text('Launch'),
      ),
    );
    await tester.pumpAndSettle();
    expect(inList('design-crit'), findsOneWidget);
    await tester.ensureVisible(find.text('All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(inList('design-crit'), findsNothing);
    await tester.tap(inList('Launch').last);
    await tester.pumpAndSettle();
    expect(inList('design-crit'), findsOneWidget);

    // Chips keep the one Solo mounted, so Home's New chat action stays the
    // same and Home doesn't rebuild for it. It files into the workspace
    // the chip shows when it's tapped.
    final action = newChat.value;
    expect(action, isNotNull);
    var published = 0;
    void countPublish() => published++;
    newChat.addListener(countPublish);
    Finder chip(String label) => find.descendant(
      of: find.byWidgetPredicate((w) => w is FilterChipBar),
      matching: find.text(label),
    );
    Future<void> tapChip(String label, {String? workspace}) async {
      await tester.ensureVisible(chip(label));
      await tester.pumpAndSettle();
      await tester.tap(chip(label));
      await tester.pumpAndSettle();
      if (workspace != null) {
        await tester.tap(find.text(workspace).last);
        await tester.pumpAndSettle();
      }
    }

    await tapChip('Unreads');
    await tapChip('Workspace', workspace: 'Launch');
    await tapChip('Launch', workspace: 'Later');
    await tapChip('All');
    await tapChip('Workspace', workspace: 'Later');
    expect(published, 0);
    expect(identical(newChat.value, action), isTrue);
    newChat.removeListener(countPublish);
    action!();
    await tester.pumpAndSettle();
    expect(find.byTooltip('Workspace: Later'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tapChip('All');

    // The Unreads chip narrows desktop-owned sections and Solo alike.
    soloUnread.setUnread(true);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Unreads'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Unreads'));
    await tester.pumpAndSettle();
    expect(inList('solo-plan'), findsOneWidget);
    expect(inList('design-crit'), findsNothing);
    expect(inList('solo-scratch'), findsNothing);
    Future<void> expectUnfiledDraft() async {
      newChat.value!();
      await tester.pumpAndSettle();
      expect(find.byTooltip('Choose workspace'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
    }

    await expectUnfiledDraft();
    await tester.ensureVisible(find.text('Favorites'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Favorites'));
    await tester.pumpAndSettle();
    await expectUnfiledDraft();
    await tester.ensureVisible(find.text('All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(relay.published, isEmpty);
    await openDisplay();
    await choose(view, 'Active');
    await choose(
      find.byKey(const ValueKey('messages-display-Active in the past')),
      '7 days',
    );
    await tester.tap(find.byTooltip('Apply changes'));
    await tester.pumpAndSettle();
    expect(inList('solo-scratch'), findsNothing);

    await openDisplay();
    await choose(view, 'All chats');
    await tester.tap(find.byTooltip('Apply changes'));
    await tester.pumpAndSettle();
    await openEdit();
    await tester.pumpAndSettle();
    Finder handle(String id) => find.descendant(
      of: find.byKey(ValueKey(id)).last,
      matching: find.byIcon(BuzzIcons.menu2),
    );
    final haptics = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'HapticFeedback.vibrate') {
          haptics.add(call.arguments);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final start = tester.getCenter(handle('solo'));
    final gesture = await tester.startGesture(start);
    await tester.pump();
    for (var step = 1; step <= 18; step++) {
      await gesture.moveTo(start - Offset(0, step * 10));
      await tester.pump(const Duration(milliseconds: 24));
    }
    await tester.pumpAndSettle();
    expect(haptics.first, 'HapticFeedbackType.mediumImpact');
    expect(haptics.skip(1), isNotEmpty);
    expect(haptics.skip(1), everyElement('HapticFeedbackType.selectionClick'));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(handle('solo')).dy,
      lessThan(tester.getCenter(handle('channels')).dy),
    );

    const sectionIds = [
      'starred',
      'group:launch',
      'group:later',
      'channels',
      'solo',
      'dms',
    ];
    List<String> sheetOrder(Iterable<String> ids) => ids.toList()
      ..sort(
        (a, b) => tester
            .getCenter(handle(a))
            .dy
            .compareTo(tester.getCenter(handle(b)).dy),
      );
    final firstOrder = sheetOrder(sectionIds);
    // The signing identity owns the device-local order before a profile loads.
    final key = 'section-order:https://relay.example:${relay.pubkey}';
    final container = ProviderScope.containerOf(tester.element(handle('solo')));
    final orders = container.read(mobileSectionOrderProvider(key).notifier);
    final gate = Completer<void>();
    orderStore.gate = gate;
    await tester.tap(find.byTooltip('Save order'));
    await tester.pumpAndSettle();
    // Flutter's screen-reader reorder actions call this even with drag disabled.
    tester
        .widget<ReorderableListView>(find.byType(ReorderableListView))
        .onReorderItem!(0, 1);
    await tester.pump();
    expect(sheetOrder(sectionIds), firstOrder);
    expect(await orders.save(const [], firstOrder.reversed.toList()), isFalse);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(prefs.getStringList(key), firstOrder);
    expect(await orders.save(const [], firstOrder.reversed.toList()), isFalse);

    // Reopen options from Messages after saving the order.
    await openEdit();
    await tester.pumpAndSettle();
    expect(sheetOrder(sectionIds), firstOrder);
    await tester.tap(find.byTooltip('Discard order'));
    await tester.pumpAndSettle();

    final stars = container.read(channelStarsProvider.notifier) as _Stars;
    stars.setStarred(false);
    await tester.pumpAndSettle();
    await openEdit();
    await tester.pumpAndSettle();
    // The Favorites chip shares the section's name; look in the editor.
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('Favorites'),
      ),
      findsOneWidget,
    );

    final dmFocus = Focus.of(tester.element(handle('dms')));
    for (
      var n = 0;
      n < 2 * sectionIds.length + 4 && !dmFocus.hasPrimaryFocus;
      n++
    ) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(dmFocus.hasPrimaryFocus, isTrue);
    final visibleOrder = firstOrder.toList();
    final from = visibleOrder.indexOf('dms');
    visibleOrder.insert(from - 1, visibleOrder.removeAt(from));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(sheetOrder(visibleOrder), visibleOrder);
    await tester.tap(find.byTooltip('Save order'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Discard changes'), findsNothing);
    expect(prefs.getStringList(key), visibleOrder);
    expect(
      prefs.getStringList('section-order:https://relay.example:null'),
      isNull,
    );
    stars.setStarred(true);
    await tester.pumpAndSettle();
    final labels = {
      'starred': 'Favorites',
      'group:launch': 'Launch',
      'group:later': 'Later',
      'channels': 'Team',
      'solo': 'Solo',
      'dms': 'Direct messages',
    };
    double headingTop(String id) => tester
        .getTopLeft(find.widgetWithText(SectionHeadingLabel, labels[id]!))
        .dy;
    final rendered = labels.keys.toList()
      ..sort((a, b) => headingTop(a).compareTo(headingTop(b)));
    expect(rendered, visibleOrder);
    newChat.value!();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Choose workspace'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'Later'),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Workspace: Later'), findsOneWidget);
    expect(relay.published, isEmpty);
    await tester.pageBack();
    await tester.pumpAndSettle();

    final base = relay.stored.lastWhere(
      (e) => e.getTagValue('d') == 'channel-workspaces',
    );
    final concurrent = relay.decrypt(base) as Map;
    concurrent['assignments']['design-crit'] = 'later';
    relay.stored.add(
      relay.event('channel-workspaces', concurrent, base.createdAt + 1),
    );
    await tester.longPress(inList('solo-plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change workspace'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Later').last);
    await tester.pumpAndSettle();
    final saved = relay.decrypt(relay.published.last) as Map;
    expect(saved['assignments'], {
      'design-crit': 'later',
      'solo-plan': 'later',
    });
    expect(saved['legacyImportClosed'], true);
    expect(
      relay.writerQueries.where((c) => c == 'channel-workspaces'),
      hasLength(2),
    );
    final reads = relay.writerQueries.length;
    final writes = relay.published.length;
    await tester.longPress(inList('solo-plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change workspace'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Later').last);
    await tester.pumpAndSettle();
    expect(relay.writerQueries, hasLength(reads));
    expect(relay.published, hasLength(writes));
    await container
        .read(channelSectionsProvider.notifier)
        .rememberFiling('solo-scratch', 'later');
    await tester.pumpAndSettle();
    expect(
      (relay.decrypt(relay.published.last)
          as Map)['assignments']['solo-scratch'],
      'later',
    );
    expect(container.read(channelSectionsProvider).pendingFilings, isEmpty);
    // The relay accepted the move, but its confirmation read failed.
    relay.replaceNextPublish = (event) {
      relay.writerFailures = 1;
      return event;
    };
    await container
        .read(channelSectionsProvider.notifier)
        .rememberFiling('ack-lost', 'later');
    await tester.pumpAndSettle();
    final sent = relay.published.last;
    final journalKey = prefs.getKeys().singleWhere(
      (key) => key.startsWith('workspace-filings:'),
    );
    final crypto = ChannelSectionsCrypto(relay.keys.nsec, relay.pubkey);
    final journal =
        jsonDecode(crypto.decrypt(prefs.getString(journalKey)!)) as Map;
    expect(journal['ack-lost']['mayHavePublished'], true);
    journal['ack-lost']['retryAt'] = 0;
    // An unsent intent also needs to respect a later desktop move.
    journal['solo-scratch'] = {
      'token': 'unsent',
      'previous': 'later',
      'target': 'launch',
      'mayHavePublished': false,
    };
    await prefs.setString(journalKey, crypto.encrypt(jsonEncode(journal)));
    final desktop = relay.decrypt(sent) as Map;
    desktop['assignments'].remove('solo-scratch');
    desktop['assignments'].remove('ack-lost');
    relay.stored.add(
      relay.event('channel-workspaces', desktop, sent.createdAt + 1),
    );
    container.invalidate(channelSectionsProvider);
    await tester.pumpAndSettle();
    expect(relay.published.last.id, sent.id);
    expect(container.read(channelSectionsProvider).pendingFilings, isEmpty);
    expect(
      container.read(channelSectionsProvider).filingErrors.keys,
      containsAll(['ack-lost', 'solo-scratch']),
    );

    const chat = '12345678-1234-1234-1234-123456789abc';
    const origin = 'https://relay.example';
    const legacy = MeGroups(
      groups: [
        {'id': 'later', 'name': 'Later', 'defaultTemplateId': ''},
      ],
      assignments: {chat: 'later'},
    );
    relay.stored.add(
      relay.event(
        MeGroups.coordinate(origin),
        jsonDecode(legacy.encode(origin)),
        sent.createdAt + 2,
      ),
    );
    relay.stored.add(
      relay.event('channel-workspaces', {
        'version': 1,
        'sections': [
          {'id': 'launch', 'name': 'Launch', 'order': 0},
        ],
        'assignments': {chat: 'launch'},
        'sectionOrder': ['group:launch'],
        'unifiedOnly': 'Ag',
      }, sent.createdAt + 2),
    );
    await container
        .read(channelSectionsProvider.notifier)
        .fileSoloChat(chat, null, 'launch');
    final unfiled = relay.decrypt(relay.published.last) as Map;
    expect(unfiled['unfiled'], contains(chat));

    // A late OK must not start a read on the next community's session.
    final manager = container.read(channelSectionsProvider.notifier);
    final lateOk = relay.holdOk = Completer<void>();
    final saving = manager.createSharedWorkspace('trip', 'Trip');
    await tester.pumpAndSettle();
    final beforeSwitch = relay.writerQueries.length;
    final trip = relay.decrypt(relay.published.last) as Map;
    expect(trip['sections'].last['id'], 'trip');
    relay.session.debugRelayUrl = 'https://other.example';
    lateOk.complete();
    await expectLater(saving, throwsStateError);
    expect(relay.writerQueries, hasLength(beforeSwitch));
    relay.session.debugRelayUrl = origin;
    relay.holdOk = null;

    // Resume on the original relay, then repeat with the same cached head.
    relay.writerQueries.clear();
    final beforeResume = container.read(channelSectionsProvider).version;
    final beforeWrites = relay.published.length;
    await manager.createSharedWorkspace('trip', 'Trip');
    await manager.createSharedWorkspace('trip', 'Trip');
    expect(relay.writerQueries, ['channel-workspaces', 'channel-workspaces']);
    final emissions =
        container.read(channelSectionsProvider).version - beforeResume;
    expect(emissions, 1);
    expect(relay.published, hasLength(beforeWrites));

    // Desktop renames the new workspace before the phone reads it back.
    relay.writerQueries.clear();
    relay.replaceNextPublish = (event) {
      final renamed = relay.decrypt(event) as Map;
      renamed['sections'].singleWhere((s) => s['id'] == 'plans')['name'] =
          'Roadmap';
      return relay.event('channel-workspaces', renamed, event.createdAt + 1);
    };
    await manager.createSharedWorkspace('plans', 'Plans');
    expect(relay.writerQueries, [
      'channel-workspaces',
      'channel-sections',
      MeGroups.coordinate(origin),
      'channel-workspaces',
    ]);
    final record = container.read(channelSectionsProvider).workspace!;
    expect(record.resolve(null).section('plans')?.name, 'Roadmap');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a filter keeps Solo retry on an empty Messages list', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1170, 3000);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final relay = SidebarRelay();
    relay.session.debugRelayUrl = 'https://relay.example';
    final coordinate = MeGroups.coordinate('https://relay.example');
    // The first Solo read fails, with nothing cached.
    relay.rejectHistoryFor = coordinate;

    late ValueNotifier<VoidCallback?> newChat;
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          relayConfigProvider.overrideWith(() => _Config(relay.keys.nsec)),
          relaySessionProvider.overrideWith(() => relay.session),
          activeCommunityProvider.overrideWith(
            (ref) async => Community(
              id: 'example',
              name: 'Example',
              relayUrl: 'https://relay.example',
              addedAt: DateTime(2026),
            ),
          ),
          channelsProvider.overrideWith(_NoChannels.new),
          defaultAgentProvider.overrideWith((ref) => Stream.value(null)),
          meAssistantsProvider.overrideWith((ref) async => []),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: HomePage(
            settingsPageBuilder: (_) => const SizedBox(),
            onAgents: (_) {},
            openBestieConversation: (_, _, _) async {},
            mePageBuilder: (_, chat, workspace) => MePage(
              sliver: true,
              newChatAction: newChat = chat,
              newWorkspaceAction: workspace,
            ),
          ),
        ),
      ),
    );
    WidgetHelpers.selectMessagesTab(tester);
    await tester.pumpAndSettle();
    expect(newChat.value, isNull);

    await tester.tap(find.text('Unreads').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('Try again').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Try again').hitTestable());
    await tester.pumpAndSettle();
    expect(relay.reqsFor(coordinate, 'h-'), hasLength(2));
    expect(newChat.value, isNotNull);
    await tester.pumpWidget(const SizedBox());
  });
}

late String _viewer;

Channel _channel(String id, {bool solo = false, int day = 1}) => Channel(
  id: id,
  name: id,
  channelType: 'stream',
  visibility: 'private',
  labels: solo ? const ['buzz.solo'] : const [],
  description: '',
  createdBy: solo ? _viewer : 'other',
  createdAt: DateTime(2026),
  lastMessageAt: DateTime(2026, 1, day),
  memberCount: 2,
  isMember: true,
);

class _Presence extends PresenceNotifier {
  @override
  Future<String> build() async => 'offline';
}

class _Channels extends ChannelsNotifier {
  @override
  Future<List<Channel>> build() async => [
    _channel('general'),
    _channel('pinned'),
    _channel('solo-star', solo: true),
    _channel('design-crit'),
    // Newest in Launch, so Recent puts it above design-crit.
    _channel('solo-plan', solo: true, day: 9),
    _channel('solo-scratch', solo: true),
  ];
}

class _NoChannels extends ChannelsNotifier {
  @override
  Future<List<Channel>> build() async => [];
}

class _Stars extends ChannelStarsNotifier {
  _Stars({this.id = 'solo-star'});
  final String id;

  @override
  ChannelStarsState build() => _withId(id);

  void setOnly(String id) => state = _withId(id);

  ChannelStarsState _withId(String id) => ChannelStarsState(
    isReady: true,
    store: ChannelStarStore(
      channels: {id: const ChannelStarEntry(starred: true, updatedAt: 1)},
    ),
  );

  void setStarred(bool starred) =>
      state = starred ? build() : const ChannelStarsState(isReady: true);
}

class _OrderStore extends InMemorySharedPreferencesStore {
  _OrderStore() : super.empty();

  Completer<void>? gate;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key.startsWith('flutter.section-order:')) await gate?.future;
    return super.setValue(type, key, value);
  }
}

class _Config extends RelayConfigNotifier {
  _Config(this._nsec);
  final String _nsec;

  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example', nsec: _nsec);
}

class _SoloUnread extends MeUnreadChannelIds {
  @override
  Set<String> build() => const {'solo-plan'};

  void setUnread(bool unread) => state = {if (unread) 'solo-plan'};
}
