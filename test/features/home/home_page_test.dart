import 'package:buzz/features/profile/profile_provider.dart'
    show profileProvider;
import 'package:buzz/shared/widgets/inbox_read_swipe.dart';
import 'package:buzz/shared/widgets/expressive_list.dart';
import 'package:buzz/shared/widgets/buzz_search_field.dart';
import 'package:buzz/shared/widgets/composer_geometry.dart';
import 'package:buzz/shared/widgets/profile_workspace.dart';
import 'package:buzz/shared/widgets/native_profile_sheet.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:buzz/shared/widgets/android_expanding_menu_button.dart';
import 'package:buzz/features/channels/channel_sections/pin_shortcuts.dart';
import 'package:buzz/shared/widgets/bee_refresh_indicator.dart';
import 'package:buzz/shared/widgets/concentric_sheet_surface.dart';
import 'package:buzz/features/home/catch_up_page.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:buzz/shared/widgets/mobile_tab_footer_backdrop.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/widgets/modal_presentation.dart';

import 'dart:async';
import 'dart:ui' as ui;

import 'package:buzz/features/channels/default_agent_launcher.dart';
import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/features/channels/me/me_section.dart';
import 'package:buzz/features/activity/activity_page.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/features/home/catch_up_feed.dart';
import 'package:buzz/features/channels/bestie_conversation.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_stars/channel_stars_provider.dart';
import 'package:buzz/features/channels/channel_stars/channel_stars_storage.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channel_actions_sheet.dart';
import 'package:buzz/features/profile/profile_edit_page.dart';
import 'package:buzz/features/channels/channels_page.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/shared/relay/relay_provider.dart';
import 'package:buzz/shared/widgets/duo_toolbar.dart';
import 'package:hooks_riverpod/misc.dart' show Override;
import 'package:buzz/shared/me/default_agent.dart';
import 'package:buzz/shared/me/me_groups.dart';
import 'package:buzz/shared/me/me_sync.dart';
import 'package:buzz/shared/relay/app_lifecycle_provider.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/shortcuts/home_screen_shortcuts.dart';
import 'package:buzz/shared/shortcuts/keyboard_shortcuts.dart'
    show registerShortcutComposer;
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/shared/extensions/extension_destination_button.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:buzz/shared/channels/open_channel_routes.dart';
import 'package:buzz/features/home/messages_navigation_bar.dart';
import 'package:buzz/shared/widgets/ios_message_create_button.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz/features/search/search_page.dart';
import 'package:buzz/features/search/search_provider.dart';
import 'package:buzz/shared/theme/profile_contrast.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/pinned_activity_controls.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/navigation_control_finders.dart';

import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  // The square test glyphs make even default-size labels scroll horizontally,
  // so a drag would scroll the labels instead of paging between feeds.
  Future<void> loadInboxFont(WidgetTester tester) async {
    await tester.runAsync(
      () => (FontLoader(
        'Inter',
      )..addFont(rootBundle.load('assets/fonts/InterVariable.ttf'))).load(),
    );
  }

  final inboxTabs = find.byKey(const ValueKey('inbox-tabs'));
  MethodChannel? homeTabs;
  Map<Object?, Object?>? homeTabsParams;
  Future<void> selectNativeTab(String name) async {
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      homeTabs!.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('selected', name),
      ),
      (_) {},
    );
  }

  setUp(() {
    final toolbarChannels = <MethodChannel>{};
    addTearDown(() {
      for (final channel in toolbarChannels) {
        binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      }
    });
    homeTabs = null;
    homeTabsParams = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (call) async {
        // Rasterizing the folded Inbox also flushes native toolbar updates.
        if (call.method == 'create' &&
            const {
              'buzz/navigation_glass',
              'buzz/navigation_glass_group',
            }.contains(call.arguments['viewType'])) {
          final channel = MethodChannel(
            "${call.arguments['viewType']}/${call.arguments['id']}",
          );
          toolbarChannels.add(channel);
          binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            (_) async => null,
          );
        }
        if (call.method == 'create' &&
            call.arguments['viewType'] == 'buzz/home_tabs') {
          homeTabs = MethodChannel("buzz/home_tabs/${call.arguments['id']}");
          toolbarChannels.add(homeTabs!);
          final params = call.arguments['params'] as Uint8List;
          homeTabsParams =
              const StandardMessageCodec().decodeMessage(
                    ByteData.sublistView(params),
                  )
                  as Map<Object?, Object?>;
          binding.defaultBinaryMessenger.setMockMethodCallHandler(
            homeTabs!,
            // `update` carries the whole appearance, so it supersedes the
            // creation params as what the native bar currently shows.
            (call) async {
              if (call.method == 'update') {
                homeTabsParams = call.arguments as Map<Object?, Object?>;
              }
              return null;
            },
          );
        }
        return null;
      },
    );
  });
  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      null,
    );
  });
  Future<Widget> buildHome({
    bool dark = false,
    bool longSolo = false,
    bool pinGeneral = false,
    bool manyPins = false,
    bool inboxUnread = false,
    ValueListenable<bool>? inboxUnreadUpdates,
    bool disableAnimations = false,
    Gradient? topSectionGradient,
    ValueChanged<ValueNotifier<VoidCallback?>>? onNewChatAction,
    String? bestie,
    Stream<String?>? bestieUpdates,
    ValueChanged<String>? onOpenBestie,
    Channel? bestieChannel,
    VoidCallback? onSoloRead,
    List<BuzzExtension> extensions = const [],
    bool agentsTab = false,
    ValueChanged<ValueListenable<int>>? onAgentsReselected,
    bool tipSeen = true,
    bool updatesHidden = false,
    bool hiddenDm = false,
    String? fontFamily,
    TextScaler? textScaler,
    List<Override> overrides = const [],
  }) async {
    SharedPreferences.setMockInitialValues({
      if (tipSeen) 'inbox.optionsTip.v2': true,
      if (updatesHidden) 'inbox.showSummary.v1': false,
    });
    final prefs = await SharedPreferences.getInstance();
    return ProviderScope(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        if (inboxUnreadUpdates == null)
          attentionDotProvider.overrideWithValue(inboxUnread)
        else
          attentionDotProvider.overrideWith((ref) {
            void changed() => ref.invalidateSelf();
            inboxUnreadUpdates.addListener(changed);
            ref.onDispose(() => inboxUnreadUpdates.removeListener(changed));
            return inboxUnreadUpdates.value;
          }),
        defaultAgentProvider.overrideWith(
          (ref) => bestieUpdates ?? Stream.value(bestie),
        ),
        channelsProvider.overrideWith(
          manyPins
              ? _ManyChannels.new
              : hiddenDm
              ? _HiddenDmChannels.new
              : _Channels.new,
        ),
        if (pinGeneral) channelPinsProvider.overrideWith(_GeneralPin.new),
        if (manyPins) channelPinsProvider.overrideWith(_ManyPins.new),
        if (onSoloRead != null)
          meGroupsProvider.overrideWith((ref) {
            onSoloRead();
            return Stream.value(const MeGroups());
          }),
        // Lifecycle changes here exercise Home, not the relay connection.
        appLifecycleProvider.overrideWith(_Lifecycle.new),
        buzzExtensionsProvider.overrideWithValue(extensions),
        activityProvider.overrideWith(_Activity.new),
        ...overrides,
      ],
      child: MaterialApp(
        theme: () {
          final theme = dark
              ? AppTheme.dark()
              : AppTheme.light(topSectionGradient: topSectionGradient);
          return fontFamily == null
              ? theme
              : theme.copyWith(
                  textTheme: theme.textTheme.apply(fontFamily: fontFamily),
                );
        }(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: disableAnimations,
            textScaler: textScaler ?? MediaQuery.textScalerOf(context),
          ),
          child: child!,
        ),
        home: HomePage(
          onAgents: showAgents,
          agentsTabBuilder: agentsTab
              ? (
                  _, {
                  required leading,
                  required actions,
                  required reselected,
                  required shown,
                }) {
                  onAgentsReselected?.call(reselected);
                  return const Text('Agents tab');
                }
              : null,
          openBestieConversation: (context, _, pubkey) async {
            onOpenBestie?.call(pubkey);
            // The app's own last step once the conversation is found.
            if (bestieChannel != null) {
              await openBestieDestination(context, bestieChannel);
            }
          },
          mePageBuilder: (_, action, workspace) {
            onNewChatAction?.call(action);
            return SliverToBoxAdapter(
              child: MeSection(
                label: 'Chats',
                children: [
                  const Text('Personal workspace'),
                  if (longSolo) ...[
                    const SizedBox(height: 1200),
                    const SizedBox(height: 44, child: Text('Last solo chat')),
                  ],
                ],
              ),
            );
          },
          settingsPageBuilder: _buildSettingsPage,
        ),
      ),
    );
  }

  Future<void> pumpMessages(WidgetTester tester, Widget app) async {
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    final bars = find.byType(MessagesNavigationBar);
    if (bars.evaluate().isNotEmpty) {
      tester
          .widget<MessagesNavigationBar>(bars.first)
          .selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
    }
  }

  testWidgets('opens on Home before switching to Messages', (tester) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    Future<void> select(MobileTab tab) async {
      bar().selectTab(tab);
      await tester.pumpAndSettle();
    }

    expect(bar().selectedTab, MobileTab.home);
    expect(find.byType(CatchUpPage), findsOneWidget);
    await select(MobileTab.messages);
    expect(find.byType(CatchUpPage), findsNothing);

    // The bar stays up over a chat, so the list is always one tap away.
    final pane = tester
        .widget<AdaptiveConversationPane>(find.byType(AdaptiveConversationPane))
        .controller;
    // Stands in for a voice note or pending attachments.
    var keepsWork = false;
    Future<void> open() async {
      pane.open(
        'sample',
        (_) => HookBuilder(
          builder: (context) {
            usePinPopGuard(context, () => keepsWork);
            return const Scaffold(body: Text('Conversation'));
          },
        ),
      );
      await tester.pumpAndSettle();
    }

    await open();
    expect(find.text('Conversation'), findsOneWidget);
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    // The chat's bottom inset clears the bar.
    final chat = tester.element(find.text('Conversation'));
    expect(
      874 - MediaQuery.viewPaddingOf(chat).bottom,
      closeTo(
        tester.getRect(find.byType(MessagesNavigationBar)).top -
            (expressiveToolbar ? 12 : 24),
        .01,
      ),
    );
    // A sheet over the chat isn't left beneath the bar.
    unawaited(
      showModalBottomSheet<void>(
        context: chat,
        builder: (_) => const Text('Sheet'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsNothing);
    Navigator.of(tester.element(find.text('Sheet'))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    // A root sheet pauses the chat but leaves it shown, so its live
    // subscriptions stay open.
    unawaited(
      showModalBottomSheet<void>(
        context: chat,
        useRootNavigator: true,
        builder: (_) => const Text('Root sheet'),
      ),
    );
    await tester.pumpAndSettle();
    expect(ConversationPaneScope.isActiveOf(chat), isFalse);
    expect(ConversationPaneScope.isShownOf(chat), isTrue);
    Navigator.of(tester.element(find.text('Root sheet'))).pop();
    await tester.pumpAndSettle();
    // A thread keeps the bar and its clearance; a details page doesn't.
    final chatNavigator = Navigator.of(chat);
    unawaited(
      chatNavigator.push(
        ConversationPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Thread')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    expect(
      MediaQuery.viewPaddingOf(tester.element(find.text('Thread'))).bottom,
      MediaQuery.viewPaddingOf(chat).bottom,
    );
    chatNavigator.pop();
    await tester.pumpAndSettle();
    unawaited(
      chatNavigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Details')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsNothing);
    chatNavigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    // Home only hides a chat opened in Messages, so staged work waits with
    // it behind Home.
    keepsWork = true;
    await select(MobileTab.home);
    expect(bar().selectedTab, MobileTab.home);
    await select(MobileTab.messages);
    expect(find.text('Conversation'), findsOneWidget);
    keepsWork = false;
    // Home covers a chat opened in Messages, and Messages brings it back.
    await select(MobileTab.home);
    expect(find.byType(CatchUpPage), findsOneWidget);
    expect(pane.selectedId, 'sample');
    expect(ConversationPaneScope.isShownOf(chat), isFalse);
    await select(MobileTab.messages);
    expect(find.text('Conversation'), findsOneWidget);
    // Tapping Messages again returns to its list, unless leaving would
    // discard work in progress.
    keepsWork = true;
    await select(MobileTab.messages);
    expect(find.text('Conversation'), findsOneWidget);
    keepsWork = false;
    await select(MobileTab.messages);
    expect(pane.selectedId, isNull);
    expect(find.text('Conversation'), findsNothing);
    // A chat opened from Home doesn't follow the user to Messages.
    await select(MobileTab.home);
    await open();
    expect(find.text('Conversation'), findsOneWidget);
    await select(MobileTab.messages);
    expect(pane.selectedId, isNull);
    expect(bar().selectedTab, MobileTab.messages);
  });

  testWidgets('an extension button waits while a chat is recording', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final binding = TestWidgetsFlutterBinding.instance;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    // A phone's tab bar, the rail of an open Duo tall enough to hold the
    // button, and, where the bar has no room for one, the community menu:
    // on a narrow phone and beside a wide layout's conversation pane.
    for (final scenario
        in <({Size size, double rail, double? buttonSize, bool ios})>[
          (size: const Size(402, 874), rail: 0.0, buttonSize: 56.0, ios: false),
          (size: const Size(951, 800), rail: 76.0, buttonSize: 44.0, ios: true),
          (size: const Size(320, 800), rail: 0.0, buttonSize: null, ios: false),
          (
            size: const Size(1024, 768),
            rail: 0.0,
            buttonSize: 56.0,
            ios: false,
          ),
        ]) {
      debugDefaultTargetPlatformOverride = scenario.ios
          ? TargetPlatform.iOS
          : null;
      tester.view.physicalSize = scenario.size;
      tester.view.viewPadding = FakeViewPadding(right: scenario.rail);
      tester.view.padding = tester.view.viewPadding;
      await pumpMessages(
        tester,
        await buildHome(extensions: const [_PageExtension()]),
      );
      // Stand in for staged attachments, which covering the chat keeps, and
      // a voice note still recording, which covering it would discard.
      var staged = true;
      var recording = false;
      tester
          .widget<AdaptiveConversationPane>(
            find.byType(AdaptiveConversationPane),
          )
          .controller
          .open(
            'sample',
            (_) => HookBuilder(
              builder: (context) {
                usePinPopGuard(
                  context,
                  () => staged,
                  lostWhenCovered: () => recording,
                );
                return const Scaffold(body: Text('Conversation'));
              },
            ),
          );
      await tester.pumpAndSettle();
      expect(find.text('Conversation'), findsOneWidget, reason: '$scenario');
      final buttons = tester.widgetList<ExtensionDestinationButton>(
        find.byType(ExtensionDestinationButton),
      );
      expect(buttons.map((button) => button.size), [
        ?scenario.buttonSize,
      ], reason: '$scenario');
      Future<void> open() async {
        if (scenario.buttonSize != null) {
          await tester.tap(find.byType(ExtensionDestinationButton));
        } else {
          tester
              .widgetList<AndroidExpandingMenuButton>(
                find.byType(AndroidExpandingMenuButton, skipOffstage: false),
              )
              .firstWhere((menu) => menu.label == 'Community menu')
              .actions
              .firstWhere((action) => action.label == 'Page')
              .onPressed!();
        }
        await tester.pumpAndSettle();
      }

      // Staged attachments survive the extension's page covering the chat.
      await open();
      expect(find.text('Extension page'), findsOneWidget, reason: '$scenario');
      Navigator.of(tester.element(find.text('Extension page'))).pop();
      await tester.pumpAndSettle();
      recording = true;
      await open();
      expect(find.text('Extension page'), findsNothing, reason: '$scenario');
      expect(find.text('Conversation'), findsOneWidget, reason: '$scenario');
      // The same leave rule as the tabs' says why.
      expect(
        find.text('Finish or discard your voice note first'),
        findsOneWidget,
        reason: '$scenario',
      );
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger).first)
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
      recording = false;
      await open();
      expect(find.text('Extension page'), findsOneWidget, reason: '$scenario');
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('navigation hides the Bestie launcher across layouts', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final scenario in [
      (size: const Size(1024, 768), rail: 0.0),
      (size: const Size(466, 678), rail: 76.0),
      (size: const Size(951, 669), rail: 76.0),
    ]) {
      tester.view.physicalSize = scenario.size;
      tester.view.viewPadding = FakeViewPadding(right: scenario.rail);
      tester.view.padding = tester.view.viewPadding;
      await pumpMessages(tester, await buildHome());
      await tester.pumpAndSettle();
      expect(find.byType(DefaultAgentLauncher), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  ConversationPaneController messagesPane(WidgetTester tester) => tester
      .widget<AdaptiveConversationPane>(
        find.byType(AdaptiveConversationPane).first,
      )
      .controller;
  ConversationPaneController activityPane(WidgetTester tester) =>
      ConversationPaneScope.maybeOf(
        tester.element(find.byType(ActivityPage, skipOffstage: false)),
      )!;

  /// Opens a chat in [pane] holding staged attachments while [staged], and a
  /// voice note once recording. Like the real recorder, the voice note ends
  /// once the chat is no longer active, so a test sees what hiding it loses.
  ({
    bool Function() recording,
    void Function(bool) record,
    BuildContext Function() context,
    int Function() mounts,
  })
  openWorkingChat(
    WidgetTester tester,
    ConversationPaneController pane, {
    required bool Function() staged,
    String label = 'Conversation',
  }) {
    var recording = false;
    var mounts = 0;
    BuildContext? chat;
    pane.open(
      label,
      (_) => HookBuilder(
        builder: (context) {
          chat = context;
          useEffect(() {
            mounts++;
            return null;
          }, const []);
          final active = ConversationPaneScope.isActiveOf(context);
          useEffect(() {
            if (!active) recording = false;
            return null;
          }, [active]);
          usePinPopGuard(context, staged, lostWhenCovered: () => recording);
          return Scaffold(body: Text(label));
        },
      ),
    );
    return (
      recording: () => recording,
      record: (on) => recording = on,
      context: () => chat!,
      mounts: () => mounts,
    );
  }

  /// Cmd+Shift+A on iOS, Ctrl+Shift+A elsewhere.
  Future<void> pressActivityShortcut(WidgetTester tester) async {
    final mod = defaultTargetPlatform == TargetPlatform.iOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(mod);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(mod);
  }

  /// Mod+[key]: Command on iOS, Control elsewhere.
  Future<void> pressModShortcut(
    WidgetTester tester,
    LogicalKeyboardKey key,
  ) async {
    final mod = defaultTargetPlatform == TargetPlatform.iOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(mod);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(mod);
  }

  const voiceNoteNotice = 'Finish or discard your voice note first';
  const attachmentsNotice = 'Send or remove your attachments first';

  /// An 11-inch iPad in landscape: the sidebar and conversation side by side.
  void useTablet(WidgetTester tester) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1194, 834);
    addTearDown(tester.view.reset);
  }

  testWidgets('the shortcuts list asks before it covers a recording chat', (
    tester,
  ) async {
    useTablet(tester);
    await pumpMessages(tester, await buildHome());
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    const help = ValueKey('keyboard-shortcuts-help');
    // Messages' chat beside its list, then Activity's chat sharing Home's
    // route: each ends its voice note when a root sheet covers Home.
    for (final inActivity in [false, true]) {
      if (inActivity) {
        bar().selectTab(MobileTab.activity);
        await tester.pumpAndSettle();
      }
      final chat = openWorkingChat(
        tester,
        inActivity ? activityPane(tester) : messagesPane(tester),
        staged: () => false,
        label: inActivity ? 'Activity chat' : 'Conversation',
      );
      await tester.pumpAndSettle();
      chat.record(true);
      await pressModShortcut(tester, LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();
      expect(chat.recording(), isTrue, reason: 'activity: $inActivity');
      expect(find.byKey(help), findsNothing, reason: 'activity: $inActivity');
      expect(find.text(voiceNoteNotice), findsOneWidget);
      ScaffoldMessenger.of(
        tester.element(find.byType(HomePage)),
      ).removeCurrentSnackBar();
      // With nothing to lose, the list opens.
      chat.record(false);
      await pressModShortcut(tester, LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();
      expect(find.byKey(help), findsOneWidget, reason: 'activity: $inActivity');
      Navigator.of(tester.element(find.byKey(help))).pop();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('Activity\'s chat takes the full height beside its list', (
    tester,
  ) async {
    useTablet(tester);
    await pumpMessages(tester, await buildHome());
    final messagesChat = openWorkingChat(
      tester,
      messagesPane(tester),
      staged: () => false,
    );
    await tester.pumpAndSettle();
    final messagesBottom = MediaQuery.viewPaddingOf(
      messagesChat.context(),
    ).bottom;
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    final activityChat = openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    // Only the list clears the tab bar; the chat, like Messages', doesn't.
    expect(
      MediaQuery.viewPaddingOf(activityChat.context()).bottom,
      messagesBottom,
    );
    expect(
      MediaQuery.viewPaddingOf(
        tester.element(find.byType(ActivityPage)),
      ).bottom,
      greaterThan(messagesBottom),
    );
  });

  testWidgets('stepping to a chat the gate refuses stays on the tab', (
    tester,
  ) async {
    useTablet(tester);
    await pumpMessages(tester, await buildHome());
    // Staged attachments in Messages' chat refuse any other chat there.
    openWorkingChat(tester, messagesPane(tester), staged: () => true);
    await tester.pumpAndSettle();
    final bar = find.byType(MessagesNavigationBar);
    tester.widget<MessagesNavigationBar>(bar).selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();
    expect(find.text(attachmentsNotice), findsOneWidget);
    expect(messagesPane(tester).selectedId, 'Conversation');
    expect(
      tester.widget<MessagesNavigationBar>(bar).selectedTab,
      MobileTab.activity,
    );
  });

  /// Runs the action labeled [label] in the New menu beside the tabs.
  void runNewAction(WidgetTester tester, String label) {
    final button = tester.widget(
      find.byWidgetPredicate(
        (w) =>
            (w is IosMessageCreateButton && w.accessibilityLabel == 'New') ||
            (w is AndroidExpandingMenuButton && w.label == 'New message'),
      ),
    );
    final actions = button is IosMessageCreateButton
        ? button.actions
        : (button as AndroidExpandingMenuButton).actions;
    actions.firstWhere((action) => action.label == label).onPressed!();
  }

  testWidgets('a tab that would hide a recording chat stays put', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // A wide layout's tab bar beside an open conversation pane, and an open
    // Duo's native rail. Each first visits Activity across a resize, which
    // rebuilds its pane, so a stale pane can't answer for Messages'.
    for (final scenario in [
      (
        size: const Size(1024, 768),
        resized: const Size(402, 874),
        rail: 0.0,
        ios: false,
      ),
      (
        size: const Size(951, 669),
        resized: const Size(466, 678),
        rail: 76.0,
        ios: true,
      ),
    ]) {
      debugDefaultTargetPlatformOverride = scenario.ios
          ? TargetPlatform.iOS
          : null;
      tester.view.physicalSize = scenario.size;
      tester.view.viewPadding = FakeViewPadding(right: scenario.rail);
      tester.view.padding = tester.view.viewPadding;
      await pumpMessages(tester, await buildHome(agentsTab: true));
      MessagesNavigationBar bar() =>
          tester.widget(find.byType(MessagesNavigationBar));
      bar().selectTab(MobileTab.activity);
      await tester.pumpAndSettle();
      tester.view.physicalSize = scenario.resized;
      await tester.pumpAndSettle();
      tester.view.physicalSize = scenario.size;
      await tester.pumpAndSettle();
      bar().selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
      var staged = true;
      final chat = openWorkingChat(
        tester,
        messagesPane(tester),
        staged: () => staged,
      );
      await tester.pumpAndSettle();
      expect(find.text('Conversation'), findsOneWidget, reason: '$scenario');
      // New sits beside the tablet's tabs, and in the Duo's rail.
      expect(
        find.byWidgetPredicate(
          (w) =>
              (w is IosMessageCreateButton && w.accessibilityLabel == 'New') ||
              (w is AndroidExpandingMenuButton && w.label == 'New message'),
        ),
        findsOneWidget,
        reason: '$scenario',
      );
      // Activity and Agents take the whole workspace, which would hide the
      // chat and end its voice note, so every way of choosing them is
      // refused while it records, with a word on why.
      // Covering the workspace would end it too, so New and Search wait.
      chat.record(true);
      for (final choose in <Future<void> Function()>[
        () async => bar().selectTab(MobileTab.activity),
        () => pressActivityShortcut(tester),
        () async => bar().selectTab(MobileTab.agents),
        () async => runNewAction(tester, 'New DM'),
        () => pressModShortcut(tester, LogicalKeyboardKey.keyK),
        // Android's New menu is a route over the chat, so even opening it
        // waits.
        if (!scenario.ios)
          () => tester.tap(find.byKey(const ValueKey('home-bottom-new'))),
        // Last, so the bridge check below sees its answer.
        if (scenario.ios) () => selectNativeTab('activity'),
      ]) {
        homeTabsParams = null;
        await choose();
        await tester.pumpAndSettle();
        expect(bar().selectedTab, MobileTab.messages, reason: '$scenario');
        expect(chat.recording(), isTrue, reason: '$scenario');
        expect(find.text('Conversation'), findsOneWidget, reason: '$scenario');
        expect(find.text(voiceNoteNotice), findsOneWidget, reason: '$scenario');
        expect(find.text('New DM'), findsNothing, reason: '$scenario');
        ScaffoldMessenger.of(
          tester.element(find.byType(HomePage)),
        ).removeCurrentSnackBar();
        await tester.pumpAndSettle();
      }
      // UIKit highlighted the refused tab, so the bridge moves it back.
      if (scenario.ios) expect(homeTabsParams?['selected'], 'messages');
      expect(find.byType(SearchPage), findsNothing, reason: '$scenario');
      // Beside the tablet's chat, Home's community menu can't switch away
      // from a voice note or staged attachments, which the switch drops.
      if (!scenario.ios) {
        bar().selectTab(MobileTab.home);
        await tester.pumpAndSettle();
        expect(find.text('Conversation'), findsOneWidget);
        // Its Android community menu is a route over the chat too.
        chat.record(true);
        await tester.tap(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) =>
                  w is AndroidExpandingMenuButton &&
                  w.label == 'Community menu',
            ),
            matching: find.byType(TextButton),
          ),
        );
        await tester.pumpAndSettle();
        expect(chat.recording(), isTrue);
        expect(find.text(voiceNoteNotice), findsOneWidget);
        expect(find.text('Switch community'), findsNothing);
        ScaffoldMessenger.of(
          tester.element(find.byType(HomePage)),
        ).removeCurrentSnackBar();
        await tester.pumpAndSettle();
        for (final (recording, notice) in [
          (true, voiceNoteNotice),
          (false, attachmentsNotice),
        ]) {
          chat.record(recording);
          tester
              .widget<CatchUpPage>(find.byType(CatchUpPage))
              .communityActions
              .firstWhere((action) => action.label == 'Switch community')
              .onPressed();
          await tester.pumpAndSettle();
          expect(find.text(notice), findsOneWidget, reason: '$scenario');
          expect(find.text('Conversation'), findsOneWidget);
          ScaffoldMessenger.of(
            tester.element(find.byType(HomePage)),
          ).removeCurrentSnackBar();
          await tester.pumpAndSettle();
        }
        bar().selectTab(MobileTab.messages);
        await tester.pumpAndSettle();
      }
      // Staged attachments survive being hidden, so Activity opens and
      // Messages brings the chat back with them.
      chat.record(false);
      bar().selectTab(MobileTab.activity);
      await tester.pumpAndSettle();
      expect(bar().selectedTab, MobileTab.activity, reason: '$scenario');
      expect(find.byType(ActivityPage), findsOneWidget, reason: '$scenario');
      bar().selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
      expect(find.text('Conversation'), findsOneWidget, reason: '$scenario');
      expect(chat.mounts(), 1, reason: '$scenario');
      expect(staged, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('reopening a chat holding work keeps it', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(1024, 768);
    await pumpMessages(tester, await buildHome());
    final pane = messagesPane(tester);
    var staged = true;
    final chat = openWorkingChat(tester, pane, staged: () => staged);
    await tester.pumpAndSettle();
    expect(chat.mounts(), 1);
    // Reopening the shown chat rebuilds it, which would drop its staged
    // attachments, so it is refused like opening another.
    void reopen() => pane.open(
      'Conversation',
      (_) => const Scaffold(body: Text('Reopened')),
      reopen: true,
    );
    reopen();
    await tester.pumpAndSettle();
    expect(find.text(attachmentsNotice), findsOneWidget);
    expect(find.text('Conversation'), findsOneWidget);
    expect(chat.mounts(), 1);
    // Without work, the reopen goes ahead.
    staged = false;
    reopen();
    await tester.pumpAndSettle();
    expect(find.text('Reopened'), findsOneWidget);
    expect(find.text('Conversation'), findsNothing);
  });

  testWidgets('Activity keeps its chat and staged files across tabs', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final size in [const Size(1024, 768), const Size(402, 874)]) {
      tester.view.physicalSize = size;
      await pumpMessages(tester, await buildHome());
      MessagesNavigationBar bar() =>
          tester.widget(find.byType(MessagesNavigationBar));
      bar().selectTab(MobileTab.activity);
      await tester.pumpAndSettle();
      var staged = true;
      final chat = openWorkingChat(
        tester,
        activityPane(tester),
        staged: () => staged,
        label: 'Activity chat',
      );
      await tester.pumpAndSettle();
      expect(find.text('Activity chat'), findsOneWidget, reason: '$size');
      // Leaving only hides the chat, as it does Messages', so a voice note
      // being recorded keeps it on screen but staged attachments don't.
      chat.record(true);
      bar().selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
      expect(bar().selectedTab, MobileTab.activity, reason: '$size');
      expect(find.text('Activity chat'), findsOneWidget, reason: '$size');
      expect(find.text(voiceNoteNotice), findsOneWidget, reason: '$size');
      ScaffoldMessenger.of(
        tester.element(find.byType(HomePage)),
      ).removeCurrentSnackBar();
      await tester.pumpAndSettle();
      chat.record(false);
      // The chat, and its attachments, survive Home and return.
      bar().selectTab(MobileTab.home);
      await tester.pumpAndSettle();
      expect(bar().selectedTab, MobileTab.home, reason: '$size');
      expect(find.text(attachmentsNotice), findsNothing, reason: '$size');
      expect(find.text('Activity chat'), findsNothing, reason: '$size');
      bar().selectTab(MobileTab.activity);
      await tester.pumpAndSettle();
      expect(find.text('Activity chat'), findsOneWidget, reason: '$size');
      expect(activityPane(tester).selectedId, 'Activity chat');
      expect(chat.mounts(), 1, reason: '$size');
      expect(staged, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'stepping or opening into Messages respects Activity\'s voice note',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      addTearDown(() => pendingHomeScreenShortcut.value = null);
      final bestie = 'b' * 64;
      final bestieChat = Channel(
        id: 'bestie-dm',
        name: 'Bestie',
        description: '',
        createdBy: bestie,
        createdAt: DateTime(2026),
        memberCount: 2,
        visibility: 'private',
        channelType: 'dm',
        isMember: true,
      );
      // Option+Arrow steps on a wide Android layout; the open Duo's rail
      // reveals Messages for any chat opened into it, as an iPhone's Messages
      // tab does.
      for (final scenario in [
        (size: const Size(1024, 768), rail: 0.0, ios: false),
        (size: const Size(951, 669), rail: 76.0, ios: true),
        (size: const Size(402, 874), rail: 0.0, ios: true),
      ]) {
        final phone = scenario.size.width < 600;
        debugDefaultTargetPlatformOverride = scenario.ios
            ? TargetPlatform.iOS
            : null;
        tester.view.physicalSize = scenario.size;
        tester.view.viewPadding = FakeViewPadding(right: scenario.rail);
        tester.view.padding = tester.view.viewPadding;
        await pumpMessages(
          tester,
          await buildHome(bestie: bestie, bestieChannel: bestieChat),
        );
        MessagesNavigationBar bar() =>
            tester.widget(find.byType(MessagesNavigationBar));
        Future<void> stepDown() async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
          await tester.pumpAndSettle();
        }

        // The Bestie app shortcut opens its chat into Messages.
        Future<void> messageBestie() async {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            'buzz/home_screen_shortcuts',
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('open', 'message-bestie'),
            ),
            (_) {},
          );
        }

        bar().selectTab(MobileTab.activity);
        await tester.pumpAndSettle();
        final chat = openWorkingChat(
          tester,
          activityPane(tester),
          staged: () => true,
          label: 'Activity chat',
        );
        await tester.pumpAndSettle();
        // Staged files survive leaving, so only a voice note refuses it.
        chat.record(true);
        final attempts = <(String, Future<void> Function())>[
          if (!phone) ('step', stepDown),
          if (scenario.ios) ('open', messageBestie),
        ];
        for (final (name, attempt) in attempts) {
          await attempt();
          await tester.pumpAndSettle();
          final why = '$scenario $name';
          expect(find.text(voiceNoteNotice), findsOneWidget, reason: why);
          expect(bar().selectedTab, MobileTab.activity, reason: why);
          expect(find.text('Activity chat'), findsOneWidget, reason: why);
          expect(messagesPane(tester).selectedId, isNull, reason: why);
          ScaffoldMessenger.of(
            tester.element(find.byType(HomePage)),
          ).removeCurrentSnackBar();
          await tester.pumpAndSettle();
        }
        // Without a voice note, the step or the Bestie leaves Activity for
        // Messages, and Activity's chat is still there on return.
        chat.record(false);
        if (phone) {
          await messageBestie();
          await tester.pumpAndSettle();
          expect(messagesPane(tester).selectedId, 'bestie-dm');
          expect(find.byType(ChannelDetailPage), findsOneWidget);
        } else {
          await stepDown();
        }
        expect(bar().selectedTab, MobileTab.messages, reason: '$scenario');
        expect(messagesPane(tester).selectedId, isNotNull, reason: '$scenario');
        bar().selectTab(MobileTab.activity);
        await tester.pumpAndSettle();
        expect(find.text('Activity chat'), findsOneWidget, reason: '$scenario');
        expect(activityPane(tester).selectedId, 'Activity chat');
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets('Agents opened as a page keeps Activity\'s chat', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    // Without a tab of its own, Agents pushes over the current tab.
    await pumpMessages(tester, await buildHome());
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bar().selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    bar().selectTab(MobileTab.agents);
    await tester.pumpAndSettle();
    final home = Navigator.of(
      tester.element(find.byType(HomePage, skipOffstage: false)),
    );
    expect(home.canPop(), isTrue);
    home.pop();
    await tester.pumpAndSettle();
    expect(bar().selectedTab, MobileTab.activity);
    expect(find.text('Activity chat'), findsOneWidget);
    expect(activityPane(tester).selectedId, 'Activity chat');
  });

  testWidgets('a phone chat with attachments waits behind Activity', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    var staged = true;
    final chat = openWorkingChat(
      tester,
      messagesPane(tester),
      staged: () => staged,
    );
    await tester.pumpAndSettle();
    // Activity only hides the chat, which keeps its attachments.
    bar().selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    expect(bar().selectedTab, MobileTab.activity);
    expect(find.text(attachmentsNotice), findsNothing);
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(find.text('Conversation'), findsOneWidget);
    expect(chat.mounts(), 1);
    expect(staged, isTrue);
    // Tapping Messages again would close the chat, so attachments keep it.
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(find.text('Conversation'), findsOneWidget);
    expect(find.text(attachmentsNotice), findsOneWidget);
    ScaffoldMessenger.of(
      tester.element(find.byType(HomePage)),
    ).removeCurrentSnackBar();
    // From Home, opening another chat would replace the hidden one and drop
    // its attachments, so it's refused.
    bar().selectTab(MobileTab.home);
    await tester.pumpAndSettle();
    expect(find.text('Conversation'), findsNothing);
    unawaited(
      openConversationPane(
        tester.element(find.byType(CatchUpPage)),
        'Other',
        (_) => const Scaffold(body: Text('Other chat')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(attachmentsNotice), findsOneWidget);
    expect(find.text('Other chat'), findsNothing);
    expect(messagesPane(tester).selectedId, 'Conversation');
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(find.text('Conversation'), findsOneWidget);
    expect(chat.mounts(), 1);
    expect(staged, isTrue);
  });

  testWidgets('Back in an Activity chat leaves the hidden Messages chat', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    openWorkingChat(tester, messagesPane(tester), staged: () => true);
    await tester.pumpAndSettle();
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(activityPane(tester).selectedId, isNull);
    // Back belongs to the chat on screen; Messages' staged files stay.
    expect(messagesPane(tester).selectedId, 'Conversation');
  });

  testWidgets('a sheet in an Activity chat sits as one in Messages does', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    tester.view.padding = const FakeViewPadding(bottom: 34);
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    final chat = openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    // A sheet over the chat sees only the home indicator's room while the
    // keyboard is down, and none once it is up.
    late BuildContext sheet;
    unawaited(
      showModalBottomSheet<void>(
        context: chat.context(),
        builder: (context) {
          sheet = context;
          return const SizedBox(height: 100);
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(MediaQuery.paddingOf(sheet).bottom, 34);
    expect(find.byType(MobileTabFooterBackdrop), findsNothing);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(MediaQuery.viewInsetsOf(sheet).bottom, 300);
    expect(MediaQuery.paddingOf(sheet).bottom, 0);
    expect(MediaQuery.viewPaddingOf(sheet).bottom, 34);
    tester.view.resetViewInsets();
    Navigator.of(sheet).pop();
    await tester.pumpAndSettle();
    // Like a Messages chat, an Activity chat shows without the fade; its list
    // has it back.
    expect(find.byType(MobileTabFooterBackdrop), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(activityPane(tester).selectedId, isNull);
    expect(find.byType(MobileTabFooterBackdrop), findsOneWidget);
  });

  testWidgets('a chat opened from Activity or Agents shows in Messages', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome(agentsTab: true));
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    // New's channel and DM, the Bestie shortcut and delivered Bestie notes
    // all open into Messages' pane.
    for (final tab in [MobileTab.activity, MobileTab.agents]) {
      bar().selectTab(tab);
      await tester.pumpAndSettle();
      unawaited(
        openConversationPane(
          tester.element(find.byType(ChannelsPage, skipOffstage: false)),
          'Opened from ${tab.name}',
          (_) => Scaffold(body: Text('Chat from ${tab.name}')),
        ),
      );
      await tester.pumpAndSettle();
      expect(bar().selectedTab, MobileTab.messages, reason: tab.name);
      expect(find.text('Chat from ${tab.name}'), findsOneWidget);
      bar().selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('Messages community menu reaches Agents after a rebuild there', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    final unread = ValueNotifier(false);
    addTearDown(unread.dispose);
    await pumpMessages(
      tester,
      await buildHome(agentsTab: true, inboxUnreadUpdates: unread),
    );
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bar().selectTab(MobileTab.agents);
    await tester.pumpAndSettle();
    // Messages' page, and the menu in its header, rebuild while Agents shows.
    unread.value = true;
    await tester.pumpAndSettle();
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Community menu').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Agents').hitTestable().last);
    await tester.pumpAndSettle();
    expect(find.byType(AgentsPage), findsOneWidget);
  });

  testWidgets('hidden Messages pauses under Activity and Agents', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome(agentsTab: true));
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bool messagesTicks() => TickerMode.valuesOf(
      tester.element(find.byType(ChannelsPage, skipOffstage: false)),
    ).enabled;
    expect(messagesTicks(), isTrue);
    for (final tab in [MobileTab.activity, MobileTab.agents]) {
      bar().selectTab(tab);
      await tester.pumpAndSettle();
      expect(messagesTicks(), isFalse, reason: tab.name);
    }
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(messagesTicks(), isTrue);
  });

  testWidgets('every tab keeps its place, paused, while another shows', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome(agentsTab: true));
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    final pages = {
      MobileTab.activity: find.byType(ActivityPage, skipOffstage: false),
      MobileTab.agents: find.text('Agents tab', skipOffstage: false),
    };
    final opened = <MobileTab, Element>{};
    for (final MapEntry(key: tab, value: page) in pages.entries) {
      expect(page, findsNothing, reason: '${tab.name} opens on first visit');
      bar().selectTab(tab);
      await tester.pumpAndSettle();
      opened[tab] = tester.element(page);
    }
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    for (final MapEntry(key: tab, value: page) in pages.entries) {
      expect(tester.element(page), same(opened[tab]), reason: tab.name);
      expect(
        TickerMode.valuesOf(tester.element(page)).enabled,
        isFalse,
        reason: tab.name,
      );
      bar().selectTab(tab);
      await tester.pumpAndSettle();
      expect(tester.element(page), same(opened[tab]), reason: tab.name);
      expect(TickerMode.valuesOf(tester.element(page)).enabled, isTrue);
    }
  });

  testWidgets('Activity remembers the selected segment across tab switches', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    final bar = find.byType(MessagesNavigationBar);
    Future<void> tapTab(String label) async {
      await tester.tap(
        find.descendant(
          of: bar,
          matching: find.bySemanticsLabel(RegExp('^$label')),
        ),
      );
      await tester.pumpAndSettle();
    }

    expect(
      tester.widget<MessagesNavigationBar>(bar).selectedTab,
      MobileTab.home,
    );
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    await tapTab('Messages');
    await tapTab('Activity');
    expect(
      tester.widget<MessagesNavigationBar>(bar).selectedTab,
      MobileTab.activity,
    );
    await tester.tap(find.text('Updates'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<MessagesNavigationBar>(bar).selectedTab,
      MobileTab.home,
    );
  });

  testWidgets('tapping the tab already showing signals its page', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    ValueListenable<int>? agents;
    await pumpMessages(
      tester,
      await buildHome(
        agentsTab: true,
        onAgentsReselected: (signal) => agents = signal,
      ),
    );
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    // A tab not yet visited has no page to read.
    ValueListenable<int>? signalOf<T extends Widget>(
      ValueListenable<int>? Function(T) read,
    ) {
      final found = find.byType(T, skipOffstage: false).evaluate();
      return found.isEmpty ? null : read(found.single.widget as T);
    }

    final signals = <MobileTab, ValueListenable<int>? Function()>{
      MobileTab.messages: () =>
          signalOf<ChannelsPage>((page) => page.tabReselection),
      MobileTab.home: () =>
          signalOf<CatchUpPage>((page) => page.tabReselection),
      MobileTab.activity: () =>
          signalOf<ActivityPage>((page) => page.tabReselection),
      MobileTab.agents: () => agents,
    };
    for (final MapEntry(key: tab, value: signal) in signals.entries) {
      bar().selectTab(tab);
      await tester.pumpAndSettle();
      final before = {
        for (final MapEntry(:key, :value) in signals.entries)
          key: value()?.value,
      };
      expect(signal(), isNotNull, reason: tab.name);
      bar().selectTab(tab);
      await tester.pump();
      for (final other in signals.keys) {
        expect(
          signals[other]!()?.value,
          other == tab ? before[other]! + 1 : before[other],
          reason: '${tab.name} tapped, ${other.name} read',
        );
      }
    }
  });

  testWidgets('tapping Messages under an open chat closes it, not scrolls', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    unawaited(
      openConversationPane(
        tester.element(find.byType(ChannelsPage)),
        'open',
        (_) => const Scaffold(body: Text('Open chat')),
      ),
    );
    await tester.pumpAndSettle();
    final signal = tester
        .widget<ChannelsPage>(find.byType(ChannelsPage, skipOffstage: false))
        .tabReselection!;
    final clicks = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') clicks.add(call.arguments);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(find.text('Open chat'), findsNothing);
    expect(clicks, ['HapticFeedbackType.selectionClick']);
    expect(signal.value, 0);
  });

  testWidgets('switching community clears a hidden Activity chat', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    Community community(String name) => Community.create(
      name: name,
      relayUrl: 'wss://${name.toLowerCase()}.example',
      pubkey: 'a' * 64,
      nsec: null,
    );
    final active = ValueNotifier(community('First'));
    addTearDown(active.dispose);
    await pumpMessages(
      tester,
      await buildHome(
        agentsTab: true,
        overrides: [
          activeCommunityProvider.overrideWith((ref) async {
            void changed() => ref.invalidateSelf();
            active.addListener(changed);
            ref.onDispose(() => active.removeListener(changed));
            return active.value;
          }),
        ],
      ),
    );
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bar().selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    unawaited(
      openConversationPane(
        tester.element(find.byType(ActivityPage)),
        'old',
        (_) => const Scaffold(body: Text('Old community chat')),
      ),
    );
    await tester.pumpAndSettle();
    bar().selectTab(MobileTab.agents);
    await tester.pumpAndSettle();
    active.value = community('Second');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Old community chat', skipOffstage: false), findsNothing);
  });

  testWidgets('iPad keeps phone controls inside the list pane', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final size in [const Size(820, 1180), const Size(1180, 820)]) {
      tester.view.physicalSize = size;
      await pumpMessages(tester, await buildHome(agentsTab: true));
      final list = tester.getRect(find.byType(ChannelsPage));
      expect(list.width, lessThan(size.width / 2));
      expect(homeTabsParams?['search'], isTrue);
      expect(nativeNavigationControl('Your profile'), findsOneWidget);
      expect(nativeNavigationControl('Search'), findsNothing);
      for (final tab in ['activity', 'search', 'messages']) {
        await selectNativeTab(tab);
        await tester.pumpAndSettle();
        if (tab == 'activity') {
          expect(nativeNavigationControl('Your profile'), findsOneWidget);
          expect(nativeNavigationControl('Search'), findsNothing);
        }
        if (tab == 'search') {
          expect(tester.getRect(find.byType(SearchPage)).width, list.width);
        }
        final tabs = tester.getRect(find.byType(MessagesNavigationBar));
        final compose = tester.getRect(
          find.byKey(const ValueKey('home-bottom-new')),
        );
        expect(compose.left - tabs.right, 8);
        expect(list.right - compose.right, tabs.left - list.left);
        expect(tabs.left, greaterThanOrEqualTo(list.left));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('iPad centers the resting composer beside the tabs', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(1180, 820);
    tester.view.viewPadding = const FakeViewPadding(bottom: 20);
    tester.view.padding = tester.view.viewPadding;
    await pumpMessages(tester, await buildHome(pinGeneral: true));
    await tester.tap(find.bySemanticsLabel('Open pinned General'));
    await tester.pumpAndSettle();
    for (final size in [const Size(1180, 820), const Size(820, 1180)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      final row = tester.getRect(find.byKey(const ValueKey('home-bottom-new')));
      final field = tester.getRect(
        find.byKey(const ValueKey('composer-surface')),
      );
      final tabs = tester.getRect(find.byType(MessagesNavigationBar));
      expect(tabs.height, mobileTabBarHeight);
      expect(row.center.dy, tabs.center.dy);
      expect(field.center.dy, closeTo(tabs.center.dy, 0.5));
    }
    await tester.tap(find.byKey(const ValueKey('collapsed-composer-input')));
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pumpAndSettle();
    final position = tester.widget<Transform>(
      find.byKey(const ValueKey('composer-position-transition')),
    );
    expect(position.transform.getTranslation().y, 0);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a tablet keeps its tab bar to the list on every tab', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome(agentsTab: true));
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    expect(bar().showSearch, isTrue);
    final heading = find.descendant(
      of: find.byType(ChannelsPage),
      matching: find.bySemanticsLabel('Messages'),
    );
    expect(tester.getSemantics(heading).getSemanticsData().headingLevel, 1);
    bar().selectTab(MobileTab.search);
    await tester.pumpAndSettle();
    final search = find.byType(SearchPage);
    final field = find.descendant(
      of: search,
      matching: find.byType(EditableText),
    );
    final state = tester.state<EditableTextState>(field);
    await tester.enterText(field, 'alpha');
    await tester.pumpAndSettle();
    final pane = ConversationPaneScope.maybeOf(tester.element(search))!;
    openWorkingChat(tester, pane, staged: () => false, label: 'Search detail');
    await tester.pumpAndSettle();
    for (final key in [LogicalKeyboardKey.keyK, LogicalKeyboardKey.keyT]) {
      state.widget.focusNode.unfocus();
      await tester.pumpAndSettle();
      await pressModShortcut(tester, key);
      await tester.pumpAndSettle();
      expect(tester.state<EditableTextState>(field), same(state));
      expect(state.widget.focusNode.hasFocus, isTrue);
      expect(find.text('Search detail'), findsOneWidget);
      final query = key == LogicalKeyboardKey.keyK ? 'Gen' : 'Gene';
      await tester.enterText(field, query);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      final results = ProviderScope.containerOf(
        tester.element(search),
      ).read(searchProvider);
      expect(state.widget.controller.text, query);
      expect(results.query, query);
      expect(
        results.channelResults.map((channel) => channel.name),
        contains('General'),
      );
      expect(find.text('Search detail'), findsOneWidget);
    }
    state.widget.focusNode.unfocus();
    await tester.pumpAndSettle();
    expect(
      MediaQuery.viewPaddingOf(
        tester.element(find.text('Search detail')),
      ).bottom,
      0,
    );
    expect(
      MediaQuery.viewPaddingOf(tester.element(search)).bottom,
      greaterThan(0),
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Search detail'), findsNothing);
    expect(search, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(bar().selectedTab, MobileTab.messages);
    bar().selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    bar().selectTab(MobileTab.search);
    await tester.pumpAndSettle();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(bar().selectedTab, MobileTab.activity);
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    final listRight = tester.getRect(find.byType(ChannelsPage)).right;
    for (final tab in MobileTab.values) {
      bar().selectTab(tab);
      await tester.pumpAndSettle();
      for (final control in [
        find.byType(MessagesNavigationBar),
        find.byKey(const ValueKey('home-bottom-new')),
        find.byType(MobileTabFooterBackdrop),
      ]) {
        expect(
          tester.getRect(control).right,
          lessThanOrEqualTo(listRight),
          reason: '${tab.name} $control',
        );
      }
    }
  });

  testWidgets(
    'an Activity chat owns Back and the Duo rail like a Messages one',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final scenario in [
        (size: const Size(1024, 768), rail: 0.0, ios: false),
        (size: const Size(951, 669), rail: 76.0, ios: true),
        (size: const Size(466, 678), rail: 76.0, ios: true),
      ]) {
        debugDefaultTargetPlatformOverride = scenario.ios
            ? TargetPlatform.iOS
            : null;
        tester.view.physicalSize = scenario.size;
        tester.view.viewPadding = FakeViewPadding(right: scenario.rail);
        tester.view.padding = tester.view.viewPadding;
        await pumpMessages(tester, await buildHome());
        tester
            .widget<MessagesNavigationBar>(
              find.byType(MessagesNavigationBar).first,
            )
            .selectTab(MobileTab.activity);
        await tester.pumpAndSettle();
        final chat = openWorkingChat(
          tester,
          activityPane(tester),
          staged: () => false,
          label: 'Activity chat',
        );
        await tester.pumpAndSettle();
        final why = '$scenario';
        if (scenario.rail > 0 && scenario.size.width < 600) {
          // Folded, the chat takes the rail from the workspace's controls.
          expect(find.byKey(const ValueKey('home-rail-new')), findsNothing);
        } else if (scenario.rail > 0) {
          // Open, its rail controls start below the profile.
          expect(
            DuoToolbarScope.maybeOf(chat.context())?.leadingSlots,
            1,
            reason: why,
          );
        } else {
          // Mod+[ goes back from the chat, as it did over Home.
          await pressModShortcut(tester, LogicalKeyboardKey.bracketLeft);
          await tester.pumpAndSettle();
          expect(activityPane(tester).selectedId, isNull, reason: why);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'only a sheet holding work keeps a tablet Activity chat from changing',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1024, 768);
      addTearDown(tester.view.reset);
      final edit = TextEditingController(text: 'Edited text');
      addTearDown(edit.dispose);
      // Android opens message sheets on the chat's own navigator, so the tab
      // bar beside it stays tappable. The edit sheet reports its edit as work;
      // an action menu holds none.
      for (final holdsWork in [false, true]) {
        await pumpMessages(tester, await buildHome());
        MessagesNavigationBar bar() =>
            tester.widget(find.byType(MessagesNavigationBar));
        Future<void> openSheet() async {
          unawaited(
            showBuzzModalBottomSheet<void>(
              context: tester.element(find.text('Activity chat')),
              isScrollControlled: true,
              builder: (_) => HookBuilder(
                builder: (context) {
                  if (holdsWork) usePinPopGuard(context, () => true);
                  return Material(
                    child: holdsWork
                        ? TextField(controller: edit)
                        : const Text('Message actions'),
                  );
                },
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        bar().selectTab(MobileTab.activity);
        await tester.pumpAndSettle();
        openWorkingChat(
          tester,
          activityPane(tester),
          staged: () => false,
          label: 'Activity chat',
        );
        await tester.pumpAndSettle();
        await openSheet();
        final sheet = holdsWork ? 'Edited text' : 'Message actions';
        // Another chat in Activity, then another tab, by a real tap on the bar
        // the sheet's barrier doesn't reach.
        activityPane(
          tester,
        ).open('Other', (_) => const Scaffold(body: Text('Other chat')));
        await tester.pumpAndSettle();
        if (holdsWork) {
          expect(find.text('Other chat'), findsNothing);
          expect(find.text(sheet), findsOneWidget);
          expect(
            find.text('Finish or close what’s open first'),
            findsOneWidget,
          );
          ScaffoldMessenger.of(
            tester.element(find.byType(HomePage)),
          ).removeCurrentSnackBar();
          await tester.pumpAndSettle();
        } else {
          expect(find.text('Other chat'), findsOneWidget);
          expect(find.text(sheet), findsNothing);
        }
        await tester.tap(
          find.descendant(
            of: find.byType(MessagesNavigationBar),
            matching: find.bySemanticsLabel('Messages'),
          ),
        );
        await tester.pumpAndSettle();
        // Leaving only hides the chat, as it does Messages', so the sheet and
        // its edit are still there on return.
        expect(bar().selectedTab, MobileTab.messages);
        bar().selectTab(MobileTab.activity);
        await tester.pumpAndSettle();
        expect(find.text(sheet), holdsWork ? findsOneWidget : findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets('Activity keeps its own conversation beside its list', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    Future<void> select(MobileTab tab) async {
      bar().selectTab(tab);
      await tester.pumpAndSettle();
    }

    const live = ValueKey('inbox-row-live');
    await select(MobileTab.activity);
    expect(find.byKey(live), findsNothing);
    await select(MobileTab.messages);
    // Staged attachments in the Messages chat.
    final chat = openWorkingChat(
      tester,
      messagesPane(tester),
      staged: () => true,
    );
    await tester.pumpAndSettle();
    // A live event arrives while Activity is closed.
    final feed = ProviderScope.containerOf(
      tester.element(find.byType(HomePage)),
    ).read(activityProvider.notifier);
    feed.state = AsyncData(
      HomeFeedResponse(
        mentions: [
          FeedItem(
            id: 'live',
            kind: 9,
            pubkey: 'f' * 64,
            content: 'Arrived while away',
            createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            channelId: 'channel',
            channelName: 'General',
            tags: const [],
            category: 'mention',
          ),
        ],
        needsAction: const [],
        activity: const [],
        agentActivity: const [],
      ),
    );
    await tester.pumpAndSettle();
    await select(MobileTab.activity);
    expect(find.byKey(live), findsOneWidget);
    // The Messages chat behind Activity is inactive, so it reads nothing
    // that arrives and owns no Back.
    expect(ConversationPaneScope.isActiveOf(chat.context()), isFalse);
    expect(ConversationPaneScope.isShownOf(chat.context()), isFalse);
    expect(
      DuoToolbarScope.maybeOf(
        tester.element(find.byType(ChannelsPage, skipOffstage: false)),
      )?.active,
      isFalse,
    );
    // Opening it fills Activity's own pane, beside its list, and leaves the
    // Messages chat and its attachments where they were.
    await tester.tap(find.byKey(live));
    await tester.pumpAndSettle();
    expect(find.byType(ChannelDetailPage), findsOneWidget);
    expect(find.byType(ActivityPage), findsOneWidget);
    await select(MobileTab.messages);
    expect(find.text('Conversation'), findsOneWidget);
    expect(messagesPane(tester).selectedId, 'Conversation');
    expect(chat.mounts(), 1);
    expect(ConversationPaneScope.isActiveOf(chat.context()), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('resizing keeps Activity\'s list and chat', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    final list = tester.state(find.byType(ActivityPage));
    final chat = openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    for (final size in [const Size(402, 874), const Size(1024, 768)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(find.text('Activity chat'), findsOneWidget, reason: '$size');
      expect(
        tester.state(find.byType(ActivityPage, skipOffstage: false)),
        same(list),
        reason: '$size',
      );
      expect(chat.mounts(), 1, reason: '$size');
    }
    expect(find.byType(ActivityPage), findsOneWidget);
  });

  testWidgets('a DM Activity is still reopening goes nowhere once left', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(tester.view.reset);
    final members = Completer<List<ChannelMember>>();
    await pumpMessages(
      tester,
      await buildHome(
        hiddenDm: true,
        overrides: [
          myPubkeyProvider.overrideWithValue('a' * 64),
          channelMembersProvider('dm').overrideWith((ref) => members.future),
        ],
      ),
    );
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bar().selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    ProviderScope.containerOf(
      tester.element(find.byType(HomePage)),
    ).read(activityProvider.notifier).state = AsyncData(
      HomeFeedResponse(
        mentions: [
          FeedItem(
            id: 'dm-message',
            kind: 9,
            pubkey: 'b' * 64,
            content: 'In a hidden DM',
            createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            channelId: 'dm',
            channelName: 'DM',
            tags: const [],
            category: 'mention',
          ),
        ],
        needsAction: const [],
        activity: const [],
        agentActivity: const [],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('inbox-row-dm-message')));
    await tester.pump();
    // The user moves on before the DM's members load.
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    members.complete([
      ChannelMember(pubkey: 'a' * 64, role: 'member', joinedAt: DateTime(2026)),
      ChannelMember(pubkey: 'b' * 64, role: 'member', joinedAt: DateTime(2026)),
    ]);
    await tester.pumpAndSettle();
    expect(bar().selectedTab, MobileTab.messages);
    expect(messagesPane(tester).selectedId, isNull);
    expect(find.byType(ChannelDetailPage), findsNothing);
    expect(
      Navigator.of(tester.element(find.byType(HomePage))).canPop(),
      isFalse,
    );
  });

  testWidgets('keyboard in a phone conversation does not rebuild Home', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var homeBuilds = 0;
    await pumpMessages(
      tester,
      await buildHome(onNewChatAction: (_) => homeBuilds++),
    );
    await tester.pumpAndSettle();
    tester
        .widget<AdaptiveConversationPane>(find.byType(AdaptiveConversationPane))
        .controller
        .open(
          'sample',
          (_) => const Scaffold(body: Text('Conversation content')),
        );
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsOneWidget);
    homeBuilds = 0;
    var listBuilds = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget.runtimeType.toString() == '_SliverChannelsList') {
        listBuilds++;
      }
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);

    for (var frame = 1; frame <= 20; frame++) {
      tester.view.viewInsets = FakeViewPadding(bottom: frame * 15.0);
      await tester.pump(const Duration(milliseconds: 16));
    }

    debugOnRebuildDirtyWidget = null;
    debugDefaultTargetPlatformOverride = null;
    expect(homeBuilds, 0);
    expect(listBuilds, 0);
  });

  testWidgets('a keyboard over an Activity chat leaves hidden Messages alone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    var messagesChatBuilds = 0;
    messagesPane(tester).open(
      'Conversation',
      (_) => Builder(
        builder: (context) {
          messagesChatBuilds++;
          MediaQuery.of(context);
          return const Scaffold(body: Text('Conversation'));
        },
      ),
    );
    await tester.pumpAndSettle();
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    messagesChatBuilds = 0;
    // Anything inside hidden Messages, including the list's Scaffold.
    final messagesList = tester.element(
      find.byType(ChannelsPage, skipOffstage: false),
    );
    var hiddenListBuilds = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      var inside = false;
      element.visitAncestorElements((ancestor) {
        inside = ancestor == messagesList;
        return !inside;
      });
      if (inside) hiddenListBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    for (var frame = 1; frame <= 20; frame++) {
      tester.view.viewInsets = FakeViewPadding(bottom: frame * 15.0);
      await tester.pump(const Duration(milliseconds: 16));
    }
    debugOnRebuildDirtyWidget = null;
    expect(messagesChatBuilds, 0);
    expect(hiddenListBuilds, 0);
  });

  testWidgets('a keyboard in Messages leaves a hidden Activity chat alone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bar().selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    var activityChatBuilds = 0;
    activityPane(tester).open(
      'Activity chat',
      (_) => Builder(
        builder: (context) {
          activityChatBuilds++;
          MediaQuery.of(context);
          return const Scaffold(body: Text('Activity chat'));
        },
      ),
    );
    await tester.pumpAndSettle();
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    // Hidden, the chat stays mounted but owns no focus, Back or tickers, and
    // reads as not shown, so it stops following the keyboard.
    expect(find.text('Activity chat', skipOffstage: false), findsOneWidget);
    expect(
      ConversationPaneScope.isShownOf(
        tester.element(find.text('Activity chat', skipOffstage: false)),
      ),
      isFalse,
    );
    expect(
      TickerMode.valuesOf(
        tester.element(find.text('Activity chat', skipOffstage: false)),
      ).enabled,
      isFalse,
    );
    openWorkingChat(tester, messagesPane(tester), staged: () => false);
    await tester.pumpAndSettle();
    activityChatBuilds = 0;
    var activityListBuilds = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is ActivityPage) activityListBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    for (var frame = 1; frame <= 20; frame++) {
      tester.view.viewInsets = FakeViewPadding(bottom: frame * 15.0);
      await tester.pump(const Duration(milliseconds: 16));
    }
    debugOnRebuildDirtyWidget = null;
    expect(activityChatBuilds, 0);
    expect(activityListBuilds, 0);
  });

  testWidgets('a keyboard in tablet Messages leaves hidden Activity alone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1180, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bar().selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    final chat = openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(ConversationPaneScope.isShownOf(chat.context()), isFalse);
    openWorkingChat(tester, messagesPane(tester), staged: () => false);
    await tester.pumpAndSettle();
    // Anything inside the hidden tab's pane, its list and chat alike.
    final hiddenTab = tester.element(
      find.byType(AdaptiveConversationDestination, skipOffstage: false).last,
    );
    var hiddenBuilds = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      var inside = element == hiddenTab;
      element.visitAncestorElements((ancestor) {
        inside = inside || ancestor == hiddenTab;
        return !inside;
      });
      if (inside) hiddenBuilds++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    for (var frame = 1; frame <= 20; frame++) {
      tester.view.viewInsets = FakeViewPadding(bottom: frame * 15.0);
      await tester.pump(const Duration(milliseconds: 16));
    }
    debugOnRebuildDirtyWidget = null;
    expect(hiddenBuilds, 0);
  });

  testWidgets('opening an Activity chat leaves the hidden feed alone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    final rebuilds = <String>[];
    debugOnRebuildDirtyWidget = (element, _) {
      final type = '${element.widget.runtimeType}';
      if (const {'CatchUpPage', 'ChannelsPage'}.contains(type)) {
        rebuilds.add(type);
      }
    };
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    final pane = activityPane(tester);
    pane.open('Activity chat', (_) => const Scaffold(body: Text('Chat')));
    await tester.pumpAndSettle();
    pane.maybePopConversation();
    await tester.pumpAndSettle();
    debugOnRebuildDirtyWidget = null;
    expect(pane.selectedId, isNull);
    expect(rebuilds, isEmpty);
  });

  testWidgets('a phone conversation leaves the hidden tab alone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    void open() => tester
        .widget<AdaptiveConversationPane>(find.byType(AdaptiveConversationPane))
        .controller
        .open('sample', (_) => const Scaffold(body: Text('Conversation')));
    BuildContext hidden(Type type) =>
        tester.element(find.byType(type, skipOffstage: false));

    // From Home, the covered Messages list stays paused.
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    open();
    await tester.pumpAndSettle();
    expect(TickerMode.valuesOf(hidden(ChannelsPage)).enabled, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());

    // From Messages, hidden Home keeps its insets across the cover.
    await pumpMessages(tester, await buildHome());
    final before = MediaQuery.of(hidden(CatchUpPage));
    open();
    await tester.pumpAndSettle();
    expect(find.text('Conversation'), findsOneWidget);
    expect(MediaQuery.of(hidden(CatchUpPage)), before);
  });

  for (final (name, size, rightInset, platform) in [
    ('phone', const Size(402, 874), 0.0, null),
    ('iOS Duo', const Size(951, 669), 76.0, TargetPlatform.iOS),
  ]) {
    testWidgets('a sheet opening above Home does not rebuild its inventory '
        '($name)', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.viewPadding = FakeViewPadding(right: rightInset);
      tester.view.padding = tester.view.viewPadding;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpMessages(tester, await buildHome(pinGeneral: true));
      await tester.pumpAndSettle();
      if (platform != null) {
        // With its conversation beside Messages, the pin stays selected under
        // the sheet, so its artwork has nothing to rebuild for.
        await tester.tap(find.bySemanticsLabel('Open pinned General'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('selected-pin-ring')), findsOneWidget);
      }
      final rebuilds = <String>[];
      debugOnRebuildDirtyWidget = (element, _) {
        final type = '${element.widget.runtimeType}';
        if (const {
          'HomePage',
          'ChannelsPage',
          '_ChannelTile',
          '_PinArtwork',
        }.contains(type)) {
          rebuilds.add(type);
        }
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      unawaited(
        showModalBottomSheet<void>(
          context: tester.element(find.byType(ChannelsPage)),
          useRootNavigator: true,
          builder: (_) => const Text('Sheet'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Sheet'), findsOneWidget);
      Navigator.of(tester.element(find.text('Sheet'))).pop();
      await tester.pumpAndSettle();
      debugOnRebuildDirtyWidget = null;
      debugDefaultTargetPlatformOverride = null;

      expect(rebuilds, isEmpty);
    });
  }

  testWidgets('feedback clears floating navigation and wraps large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    await tester.pumpAndSettle();
    final navigation = find.byType(MessagesNavigationBar);
    final originalTop = tester.getTopLeft(navigation).dy;
    final context = tester.element(find.text('General'));
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(content: Text('Copied')));
    await tester.pumpAndSettle();
    expect(
      tester.getBottomLeft(find.byType(SnackBar)).dy,
      lessThanOrEqualTo(originalTop),
    );
    expect(tester.getTopLeft(navigation).dy, originalTop);
    messenger.removeCurrentSnackBar();
    messenger.showSnackBar(
      const SnackBar(
        content: Text(
          'Could not share this image. Please try again in a moment.',
          textScaler: TextScaler.linear(2),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getBottomLeft(find.byType(SnackBar)).dy,
      lessThanOrEqualTo(tester.getTopLeft(navigation).dy),
    );
    expect(tester.takeException(), isNull);
    messenger.removeCurrentSnackBar();
    await tester.pumpAndSettle();
  });

  for (final (device, size, sidebar) in [
    ('Duo', const Size(951, 669), 375.0),
    ('iPad landscape', const Size(1180, 820), 394.5),
    ('iPad portrait', const Size(820, 1180), 394.5),
  ]) {
    testWidgets('$device restores Activity already split on the first frame', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      if (device == 'Duo') {
        tester.view.viewPadding = const FakeViewPadding(right: 76);
      }
      tester.view.padding = tester.view.viewPadding;
      addTearDown(tester.view.reset);
      await pumpMessages(tester, await buildHome());
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      expect(
        tester.getSize(
          find.ancestor(
            of: find.byIcon(BuzzIcons.messageCircle),
            matching: find.byType(CircleAvatar),
          ),
        ),
        const Size.square(64),
      );
      await tester.ensureVisible(find.text('All Activity'));
      await tester.pumpAndSettle();
      final segment = find.text('All Activity');
      final beforeSwitch = tester.getRect(segment);
      final line = find.byKey(const ValueKey('activity-rest-divider'));
      if (device != 'Duo') {
        expect(line, findsOneWidget);
        final backdrop = find.byKey(const ValueKey('updates-toolbar-blur'));
        double opacity() =>
            tester.widget<FadeTransition>(backdrop).opacity.value;
        expect(opacity(), 0);
        final scroll = Scrollable.of(tester.element(backdrop)).position;
        scroll.jumpTo(160);
        await tester.pump();
        expect(opacity(), 1);
        // The same native edge must cover the full pane, including video
        // avatars. A Flutter filter adds a second blur over each video.
        final edge = find.descendant(
          of: backdrop,
          matching: find.byType(UiKitView),
        );
        final material = tester.widget<UiKitView>(edge);
        expect(material.viewType, IosNavigationBar.viewType);
        expect(material.creationParams, containsPair('materialOnly', true));
        expect(tester.getSize(edge).width, sidebar);
        expect(
          find.descendant(of: backdrop, matching: find.byType(BackdropFilter)),
          findsNothing,
        );
        // Fling straight to the top. The native surface and tint should
        // fade together, even if the scroll skips the last few points.
        scroll.jumpTo(0);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(opacity(), inExclusiveRange(0, 1));
        scroll.jumpTo(160);
        await tester.pump();
        expect(opacity(), 1);
        scroll.jumpTo(0);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(opacity(), 0);
        await tester.pumpAndSettle();
      }
      final tabsBefore = tester.getRect(inboxTabs);
      await tester.tap(find.text('All Activity'));
      if (device != 'Duo') {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(inboxTabs, findsNWidgets(2));
        for (final element in inboxTabs.evaluate()) {
          expect(
            tester.getRect(find.byElementPredicate((e) => e == element)),
            tabsBefore,
          );
        }
      }
      await tester.pumpAndSettle();
      if (device != 'Duo') {
        expect(line, findsOneWidget);
        expect(tester.getRect(segment), beforeSwitch);
      }
      final chat = openWorkingChat(
        tester,
        activityPane(tester),
        staged: () => false,
        label: 'Activity detail',
      );
      await tester.pumpAndSettle();
      final detail = find.text('Activity detail');
      final rect = tester.getRect(detail);
      final divider = find.byKey(const ValueKey('duo-divider'));
      expect(divider, findsOneWidget);
      Navigator.of(tester.element(detail)).push(
        ConversationPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Nested page')),
        ),
      );
      await tester.pumpAndSettle();
      await tester.dragFrom(
        Offset(rect.left + 4, 300),
        Offset((size.width - sidebar) * .8, 0),
      );
      await tester.pumpAndSettle();
      expect(find.text('Nested page'), findsNothing);
      expect(tester.getRect(detail), rect);
      expect(divider, findsOneWidget);
      final tabs = tester.getRect(inboxTabs);
      expect(rect.left, greaterThanOrEqualTo(sidebar));
      for (final destination in ['messages', 'search']) {
        await selectNativeTab(destination);
        await tester.pumpAndSettle();
        expect(detail, findsNothing);
        await selectNativeTab('activity');
        for (final ms in [0, 16, 100, 150]) {
          await tester.pump(Duration(milliseconds: ms));
          expect(
            tester.getRect(detail),
            rect,
            reason: 'return from $destination after $ms ms',
          );
          expect(tester.getRect(inboxTabs), tabs);
        }
        await tester.pumpAndSettle();
        expect(chat.mounts(), 1);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }
  testWidgets('iPad shares and restores its dragged sidebar width', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(1210, 834);
    final home = await buildHome();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('ipad.listWidth.v1', 280);
    await pumpMessages(tester, home);
    final divider = find.byKey(const ValueKey('duo-divider'));
    double width() => tester.getTopLeft(divider).dx;
    expect(width(), 394.5);
    await tester.drag(divider, const Offset(-150, 0));
    await tester.pumpAndSettle();
    expect(width(), 394.5);
    expect(prefs.getDouble('ipad.listWidth.v1'), 280);
    final drag = await tester.startGesture(tester.getCenter(divider));
    await drag.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(tester.getSize(find.byType(ChannelsPage)).width, 494.5);
    await drag.up();
    await tester.pumpAndSettle();
    await selectNativeTab('search');
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SearchPage)).width, 494.5);
    expect(
      tester.getRect(find.byType(MessagesNavigationBar)).right,
      lessThan(494.5),
    );
    tester.view.physicalSize = const Size(834, 1210);
    await tester.pumpAndSettle();
    expect(width(), 416.5);
    expect(tester.getSize(find.byType(SearchPage)).width, 416.5);
    tester.view.physicalSize = const Size(768, 1024);
    await tester.pumpAndSettle();
    expect(divider, findsNothing);
    expect(tester.getSize(find.byType(SearchPage)).width, 383.5);
    tester.view.physicalSize = const Size(1210, 834);
    await tester.pumpAndSettle();
    expect(width(), 494.5);
    tester.view.physicalSize = const Size(500, 820);
    await tester.pumpAndSettle();
    expect(divider, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    tester.view.physicalSize = const Size(1210, 834);
    await prefs.reload();
    await pumpMessages(tester, home);
    expect(width(), 494.5);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'Android shares the split across tabs and restores it after folding',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const open = Size(914, 686);
      tester.view.physicalSize = const Size(1440, 900);
      await pumpMessages(
        tester,
        await buildHome(
          agentsTab: true,
          extensions: const [_PageExtension(count: 12)],
        ),
      );
      final divider = find.byKey(const ValueKey('duo-divider'));
      await tester.drag(divider, const Offset(400, 0));
      await tester.pumpAndSettle();
      expect(tester.getCenter(divider).dx, 720);
      final chat = openWorkingChat(
        tester,
        messagesPane(tester),
        staged: () => false,
      );
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(680, 900);
      await tester.pump();
      expect(tester.getCenter(divider).dx, 340);
      expect(tester.getSize(find.byType(ChannelsPage)).width, 340);
      expect(MediaQuery.sizeOf(chat.context()).width, 339);
      expect(
        tester.getRect(find.text('Conversation')).right,
        lessThanOrEqualTo(680),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(1114, 900);
      tester.view.displayFeatures = const [
        ui.DisplayFeature(
          bounds: Rect.fromLTWH(540, 0, 34, 900),
          type: ui.DisplayFeatureType.hinge,
          state: ui.DisplayFeatureState.postureFlat,
        ),
      ];
      await tester.pumpAndSettle();
      expect(divider, findsNothing);
      final list = find.byType(ChannelsPage);
      final inset = DuoToolbarScope.maybeOf(
        tester.element(list),
      )!.contentInsets;
      expect(tester.getRect(list).right - inset.right, 540);
      final detailInset = DuoToolbarScope.maybeOf(
        chat.context(),
      )!.contentInsets;
      expect(
        tester.getRect(find.text('Conversation')).left + detailInset.left,
        574,
      );
      messagesPane(tester).clear();
      tester.view.resetDisplayFeatures();
      tester.view.physicalSize = open;
      await tester.pumpAndSettle();
      await tester.drag(divider, const Offset(-82, 0));
      await tester.pumpAndSettle();
      final badge = find.ancestor(
        of: find.byIcon(BuzzIcons.messageCircle),
        matching: find.byType(CircleAvatar),
      );
      expect(tester.getSize(badge), const Size.square(64));
      expect(tester.getCenter(divider).dx, 375);
      await tester.dragFrom(
        tester.getCenter(divider) - const Offset(2, 0),
        const Offset(50, 0),
      );
      await tester.pumpAndSettle();
      for (final entry in {
        MobileTab.messages: ChannelsPage,
        MobileTab.search: SearchPage,
        MobileTab.activity: ActivityPage,
        MobileTab.home: CatchUpPage,
      }.entries) {
        final bar = find.byType(MessagesNavigationBar);
        tester.widget<MessagesNavigationBar>(bar).selectTab(entry.key);
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byType(entry.value)).width,
          425,
          reason: entry.key.name,
        );
        if (entry.key == MobileTab.activity || entry.key == MobileTab.home) {
          final inbox = find.descendant(
            of: find.byType(entry.value),
            matching: find.byType(ActivityScrollScaffold),
          );
          expect(
            tester.widget<ActivityScrollScaffold>(inbox).backgroundColor,
            tester.element(bar).buzz.surfaceApp,
            reason: entry.key.name,
          );
        }
        expect(tester.getCenter(badge).dx, (426 + open.width) / 2);
        expect(
          tester.getRect(find.byKey(const ValueKey('home-bottom-new'))).right,
          lessThanOrEqualTo(425),
        );
      }
      tester.view.physicalSize = const Size(457, 686);
      await tester.pumpAndSettle();
      expect(divider, findsNothing);
      tester.view.physicalSize = open;
      await tester.pumpAndSettle();
      expect(tester.getCenter(divider).dx, 425);
      final bar = find.byType(MessagesNavigationBar);
      expect(tester.widget<MessagesNavigationBar>(bar).axis, Axis.horizontal);
      tester.view.displayFeatures = const [
        ui.DisplayFeature(
          bounds: Rect.fromLTWH(457, 0, 0, 686),
          type: ui.DisplayFeatureType.fold,
          state: ui.DisplayFeatureState.postureFlat,
        ),
        ui.DisplayFeature(
          bounds: Rect.fromLTWH(862, 0, 52, 52),
          type: ui.DisplayFeatureType.cutout,
          state: ui.DisplayFeatureState.unknown,
        ),
      ];
      await tester.pumpAndSettle();
      expect(tester.widget<MessagesNavigationBar>(bar).axis, Axis.vertical);
      expect(
        MediaQuery.displayFeaturesOf(
          tester.element(divider),
        ).where((feature) => feature.type == ui.DisplayFeatureType.cutout),
        isEmpty,
      );
      final tabs = tester.getRect(bar);
      final create = tester.getRect(
        find.byKey(const ValueKey('home-bottom-new')),
      );
      expect(tabs.left, greaterThanOrEqualTo(open.width - 76));
      expect(create.center.dx, tabs.center.dx);
      expect(create.top, greaterThan(tabs.bottom));
      expect(find.byKey(const ValueKey('home-rail-profile')), findsOneWidget);
      final rail = find.byKey(const ValueKey('android-fold-rail'));
      final theme = tester.element(bar);
      Color? railColor() => tester.widget<Material>(rail).color;
      expect(railColor(), theme.colors.surface);
      tester.widget<MessagesNavigationBar>(bar).selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
      openWorkingChat(tester, messagesPane(tester), staged: () => false);
      await tester.pumpAndSettle();
      expect(railColor(), theme.buzz.surfaceApp);
      expect(tester.getRect(bar), tabs);
      final back = find.descendant(of: rail, matching: find.byTooltip('Back'));
      expect(back, findsNothing);
      final pane = messagesPane(tester);
      final selected = pane.selectedId;
      var taps = 0;
      final revision = ValueNotifier(1);
      addTearDown(revision.dispose);
      unawaited(
        pane.detailNavigator!.push(
          ConversationPageRoute<void>(
            builder: (context) => HookBuilder(
              builder: (context) {
                final version = useValueListenable(revision);
                ConversationRailBackScope.useHuddle(context, 'Huddle', () {
                  taps += version;
                });
                return Scaffold(
                  body: Text(
                    ConversationPaneScope.showsBackOf(context)
                        ? 'Header Back'
                        : 'Nested chat',
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(back, findsOneWidget);
      expect(find.text('Nested chat'), findsOneWidget);
      final huddle = find.descendant(
        of: rail,
        matching: find.byTooltip('Huddle'),
      );
      expect(huddle, findsOneWidget);
      final profile = find.byKey(const ValueKey('home-rail-profile'));
      expect(
        tester.getRect(profile).bottom,
        lessThan(tester.getRect(huddle).top),
      );
      expect(tester.getRect(huddle).bottom, lessThan(tester.getRect(back).top));
      final extensions = find.descendant(
        of: rail,
        matching: find.byType(ExtensionDestinationButton),
      );
      expect(extensions.evaluate().length, inInclusiveRange(1, 11));
      final button = find.byKey(const ValueKey('channel-huddle-button'));
      final initial = tester.widget(button);
      revision.value = 2;
      await tester.pumpAndSettle();
      expect(tester.widget(button), same(initial));
      await tester.tap(huddle);
      expect(taps, 2);
      final nav = tester.widget(bar);
      final profileControl = tester.widget(profile);
      final paneFeatures = MediaQuery.displayFeaturesOf(
        tester.element(divider),
      );
      for (final bottom in [80.0, 160.0, 240.0]) {
        tester.view.displayFeatures = [
          for (final feature in tester.view.displayFeatures)
            ui.DisplayFeature(
              bounds: feature.bounds,
              type: feature.type,
              state: feature.state,
            ),
        ];
        tester.view.viewInsets = FakeViewPadding(bottom: bottom);
        await tester.pumpAndSettle();
        expect(tester.widget(profile), same(profileControl));
        expect(tester.widget(bar), same(nav));
        expect(
          MediaQuery.displayFeaturesOf(tester.element(divider)),
          same(paneFeatures),
        );
      }
      expect(
        tester.getRect(find.byKey(const ValueKey('home-bottom-new'))).bottom,
        lessThanOrEqualTo(open.height - 240),
      );
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      await tester.tap(huddle);
      expect(taps, 4);
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(back, findsNothing);
      expect(huddle, findsNothing);
      expect(pane.selectedId, selected);
      await tester.tap(
        find.descendant(of: bar, matching: find.bySemanticsLabel('Search')),
      );
      await tester.pumpAndSettle();
      expect(railColor(), theme.colors.surface);
      expect(find.byType(SearchPage), findsOneWidget);
      // Removing the fold alone must update the layout, even at the same size.
      tester.view.displayFeatures = [];
      await tester.pumpAndSettle();
      expect(rail, findsNothing);
      expect(tester.widget<MessagesNavigationBar>(bar).axis, Axis.horizontal);
      expect(MediaQuery.displayFeaturesOf(tester.element(divider)), isEmpty);
      tester.view.physicalSize = const Size(457, 686);
      await tester.pumpAndSettle();
      expect(tester.widget<MessagesNavigationBar>(bar).axis, Axis.horizontal);
      expect(find.byType(SearchPage), findsOneWidget);
    },
  );

  testWidgets('Duo remembers the shared divider and follows the book fold', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    final home = IosNavigationMetricsHost(child: await buildHome());
    final prefs = await SharedPreferences.getInstance();
    Future<void> restart() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await prefs.reload();
      await tester.pumpWidget(home);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(home);
    await tester.pumpAndSettle();
    final divider = find.byKey(const ValueKey('duo-divider'));
    final updates = find.byType(CatchUpPage);
    final original = tester.element(updates);
    expect(tester.getSize(updates).width, 375);
    final drag = await tester.startGesture(tester.getCenter(divider));
    await drag.moveBy(const Offset(50, 0));
    await tester.pump();
    expect(tester.getSize(updates).width, 425);
    await drag.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(tester.getSize(updates).width, 475.5);
    await drag.moveBy(const Offset(-100, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(tester.getSize(updates).width, 425);
    expect(tester.element(updates), same(original));

    Future<void> fold(bool book) async {
      await binding.defaultBinaryMessenger.handlePlatformMessage(
        homeTabs!.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('railGeometry', {
            'windowWidth': 951,
            'windowHeight': 669,
            'centerX': 920,
            'bookDivision': book ? [470, 0, 12, 669] : null,
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    await fold(true);
    expect(divider, findsNothing);
    expect(tester.getSize(updates).width, 476);
    expect(tester.element(updates), same(original));
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(ActivityPage)).width, 476);
    await fold(false);
    expect(tester.getSize(find.byType(ActivityPage)).width, 425);
    await selectNativeTab('messages');
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(ChannelsPage)).width, 425);
    await selectNativeTab('search');
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SearchPage)).width, 425);
    await restart();
    expect(tester.getTopLeft(divider).dx, 425);
    await selectNativeTab('search');
    await tester.pumpAndSettle();
    tester.view.viewPadding = const FakeViewPadding(left: 76);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    await tester.drag(divider, const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(prefs.getDouble('duo.listWidth.v1'), 425);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(divider).dx, 425);
    final hidden = find.byType(CatchUpPage, skipOffstage: false);
    final heldSize = tester.getSize(hidden);
    await fold(true);
    expect(tester.getSize(find.byType(SearchPage)).width, 476);
    expect(tester.getSize(hidden), heldSize);
    await fold(false);
    final previous = debugOnRebuildDirtyWidget;
    var hiddenBuilds = 0;
    try {
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is CatchUpPage) hiddenBuilds++;
      };
      await tester.drag(divider, const Offset(-160, 0));
      await tester.pumpAndSettle();
    } finally {
      debugOnRebuildDirtyWidget = previous;
    }
    expect(hiddenBuilds, 0);
    expect(tester.getSize(find.byType(SearchPage)).width, 375);
    final control = tester.getSemantics(find.bySemanticsLabel('List width'));
    control.owner!.performAction(control.id, ui.SemanticsAction.increase);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(divider).dx, 399);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    for (final (action, width) in [
      (ui.SemanticsAction.decrease, 375.0),
      (ui.SemanticsAction.increase, 399.0),
    ]) {
      control.owner!.performAction(control.id, action);
      await tester.pump();
      expect(tester.getTopLeft(divider).dx, width);
      expect(tester.getSize(find.byType(SearchPage)).width, width);
    }
    final grip = find.descendant(
      of: divider,
      matching: find.byType(AnimatedOpacity),
    );
    expect(tester.widget<AnimatedOpacity>(grip).duration, Duration.zero);
    await selectNativeTab('activity');
    await tester.pumpAndSettle();
    expect(tester.getSize(hidden).width, 399);
    await restart();
    expect(tester.getTopLeft(divider).dx, 399);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Duo rotates Search into portrait at the largest text size', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    await pumpMessages(
      tester,
      IosNavigationMetricsHost(
        child: await buildHome(textScaler: const TextScaler.linear(53 / 17)),
      ),
    );
    await selectNativeTab('search');
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      homeTabs!.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('portraitHeaderGeometry', [669, 951, 0, 20, 535, 56]),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    final field = find.byKey(const Key('search-field-container'));
    expect(tester.getCenter(field).dy, 48);
    await selectNativeTab('messages');
    await tester.pumpAndSettle();
    expect(nativeNavigationControlCenter(tester, 'Messages options').dy, 48);
    final unreads = find
        .ancestor(
          of: find.text('Unreads'),
          matching: find.byType(GestureDetector),
        )
        .first;
    final bounds = tester.getRect(unreads);
    await tester.tapAt(bounds.topCenter + const Offset(0, 1));
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.byKey(const ValueKey('filter-selection'))).dx,
      closeTo(bounds.center.dx, .01),
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Duo portrait shares the native header row across Home tabs', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    await pumpMessages(
      tester,
      ProfileWorkspace(
        child: IosNavigationMetricsHost(child: await buildHome(longSolo: true)),
      ),
    );
    IosNavigationMetrics.updatePortraitHeader(
      tester.element(find.byType(HomePage)),
      [669, 951, 0, 20, 535, 56],
    );
    await tester.pumpAndSettle();
    final chip = find.byKey(const ValueKey('filter-selection'));
    final bar = tester.widget<FrostedAppBar>(find.byType(FrostedAppBar).first);
    expect(bar.nativeTitle, isEmpty);
    expect(bar.nativeLargeTitle, isFalse);
    expect(tester.getCenter(chip).dy, 110);
    final options = nativeNavigationControlCenter(tester, 'Messages options');
    expect(options.dy, 48);
    await tester.dragFrom(const Offset(290, 500), const Offset(0, -250));
    await tester.pumpAndSettle();
    expect(chip.hitTestable(), findsNothing);
    expect(nativeNavigationControlCenter(tester, 'Messages options'), options);

    void checkInbox() {
      expect(tester.getCenter(inboxTabs).dy, 110);
      expect(nativeNavigationControlCenter(tester, 'Inbox options').dy, 48);
      final edge = tester.widget<IosNavigationBar>(
        find.descendant(
          of: find.byKey(const ValueKey('inbox-toolbar-overlay')),
          matching: find.byWidgetPredicate(
            (w) => w is IosNavigationBar && w.backdropOnly,
          ),
        ),
      );
      expect(edge.prefersSoftTopEdge, isTrue);
    }

    await selectNativeTab('activity');
    await tester.pumpAndSettle();
    checkInbox();
    // UIKit returns the Flutter view after the covered Inbox becomes current.
    const bridge = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    final restored = Completer<bool>();
    late int id;
    var revealed = false;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      id = (call.arguments as Map)['id'] as int;
      if (call.method == 'dismiss') return restored.future;
      if (call.method == 'reveal') revealed = true;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
    unawaited(
      showNativeProfileSheet<void>(
        context: tester.element(inboxTabs),
        centered: true,
        builder: (_) => const Text('Open profile'),
        fallback: () async {},
      ),
    );
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(540, 621);
    tester.view.viewPadding = const FakeViewPadding();
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    expect(find.text('Open profile'), findsOneWidget);
    await messenger.handlePlatformMessage(
      bridge.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('dismissed', {'id': id}),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(find.text('Open profile'), findsNothing);
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = tester.view.viewPadding;
    restored.complete(true);
    await tester.pumpAndSettle();
    expect(revealed, isTrue);
    checkInbox();
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    checkInbox();
    await selectNativeTab('search');
    await tester.pumpAndSettle();
    final field = tester.getRect(
      find.byKey(const Key('search-field-container')),
    );
    expect(field.center.dy, 48);
    expect(field.right, 535 - Grid.gutter);
    expect(tester.getCenter(chip).dy, 110);
    expect(
      tester.getSize(find.byKey(const ValueKey('search-header-filters'))).width,
      669,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Duo centers Inbox, Messages and Search filters on one line', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    for (final (size, scale, cameraY) in [
      (const Size(951, 669), 1.0, null),
      (const Size(466, 678), 1.0, 47.8),
      (const Size(466, 678), 1.5, 52.0),
      (const Size(951, 669), 1.5, null),
    ]) {
      tester.view.physicalSize = size;
      tester.view.displayFeatures = [
        if (cameraY == 52)
          const ui.DisplayFeature(
            bounds: Rect.fromLTWH(404, 34, 36, 36),
            type: ui.DisplayFeatureType.cutout,
            state: ui.DisplayFeatureState.unknown,
          ),
      ];
      void checkHeader(String label) {
        if (cameraY == null) return;
        final menu = find.byWidgetPredicate(
          (w) =>
              w is IosMessageCreateButton &&
              w.accessibilityLabel == 'Community menu',
        );
        expect(tester.getCenter(menu).dy, closeTo(cameraY, .01));
        expect(
          nativeNavigationControlCenter(tester, label).dy,
          closeTo(cameraY, .01),
        );
      }

      await pumpMessages(
        tester,
        IosNavigationMetricsHost(
          child: await buildHome(textScaler: TextScaler.linear(scale)),
        ),
      );
      IosNavigationMetrics.update(tester.element(find.byType(HomePage)), {
        'compactHeight': 58.0,
      });
      await tester.pumpAndSettle();
      final chip = find.byKey(const ValueKey('filter-selection'));
      checkHeader('Messages options');
      final messages = tester.getRect(chip);
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      checkHeader('Inbox options');
      expect(tester.getCenter(inboxTabs).dy, closeTo(messages.center.dy, .01));
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      checkHeader('Inbox options');
      expect(tester.getCenter(inboxTabs).dy, closeTo(messages.center.dy, .01));
      await selectNativeTab('search');
      await tester.pumpAndSettle();
      final field = tester.getRect(
        find.byKey(const Key('search-field-container')),
      );
      if (cameraY == null) {
        expect(field.top, duoHeaderTopClearance);
      } else {
        expect(field.center.dy, closeTo(cameraY, .01));
      }
      expect(tester.getCenter(chip).dy, closeTo(messages.center.dy, .01));
      expect(
        tester.getRect(chip).top - field.bottom,
        closeTo(Grid.inventorySectionTopInset, .01),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'Duo keeps filters and options in the list and Compose below the rail tabs',
    (tester) async {
      await loadInboxFont(tester);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(right: 76);
      tester.view.padding = const FakeViewPadding(right: 76);
      addTearDown(tester.view.reset);
      await pumpMessages(tester, await buildHome(longSolo: true));
      await tester.pumpAndSettle();
      final bar = find.byType(FrostedAppBar).first;
      final rail = find.byType(MessagesNavigationBar);
      final profile = find.byKey(const ValueKey('home-rail-profile'));
      final compose = find.byKey(const ValueKey('home-rail-new'));
      final filters = find.byKey(const ValueKey('filter-selection'));
      void checkRail(double center) {
        expect(tester.getCenter(profile).dx, center);
        expect(tester.getCenter(compose).dx, center);
        expect(
          tester.getSize(compose),
          Size.square(tester.getSize(rail).width),
        );
        expect(
          tester.getRect(profile).bottom,
          lessThan(tester.getRect(rail).top),
        );
        expect(
          tester.getRect(compose).top - tester.getRect(rail).bottom,
          Grid.xs,
        );
        expect(tester.widget<MessagesNavigationBar>(rail).showSearch, isTrue);
      }

      void checkMessages() {
        final header = tester.widget<FrostedAppBar>(bar);
        expect(header.nativeTitle, isEmpty);
        expect(header.nativeLargeTitle, isFalse);
        expect(header.title, isNull);
        expect(nativeNavigationControl('Messages options'), findsOneWidget);
        expect(nativeNavigationControl('Search'), findsNothing);
        expect(filters, findsOneWidget);
      }

      checkRail(951 - 76 / 2 - 6);
      checkMessages();
      expect(tester.getSize(bar).width, 375);
      final chipY = tester.getCenter(filters).dy;
      final options = nativeNavigationControlCenter(tester, 'Messages options');
      expect(options.dx, lessThan(375));
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      final home = find.byType(CatchUpPage);
      expect(tester.getSize(home).width, 375);
      final feed = find.descendant(
        of: home,
        matching: find.byType(CustomScrollView),
      );
      expect(tester.getSize(feed).width, 375);
      expect(tester.getCenter(inboxTabs).dy, chipY);
      expect(nativeNavigationControlCenter(tester, 'Inbox options'), options);
      final summaryTabs = tester.getRect(inboxTabs);
      expect(tester.getRect(find.text('Updates')).left, Grid.gutter);
      final activityLeft = tester.getRect(find.text('All Activity')).left;
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      expect(tester.getRect(inboxTabs), summaryTabs);
      expect(tester.getRect(find.text('All Activity')).left, activityLeft);
      expect(nativeNavigationControlCenter(tester, 'Inbox options'), options);
      checkRail(951 - 76 / 2 - 6);
      await selectNativeTab('messages');
      await tester.pumpAndSettle();
      final list = find
          .descendant(
            of: find.byType(ChannelsPage),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.dragFrom(const Offset(180, 420), const Offset(0, -250));
      await tester.pumpAndSettle();
      final scrolled = tester.state<ScrollableState>(list).position.pixels;
      expect(scrolled, greaterThan(0));
      expect(filters.hitTestable(), findsNothing);
      tester.view.physicalSize = const Size(466, 678);
      await tester.pumpAndSettle();
      expect(tester.state<ScrollableState>(list).position.pixels, scrolled);
      await tester.dragFrom(const Offset(180, 220), const Offset(0, 400));
      await tester.pumpAndSettle();
      checkMessages();
      expect(tester.getRect(filters).right, lessThanOrEqualTo(390));
      expect(
        nativeNavigationControlCenter(tester, 'Messages options').dx,
        lessThan(390),
      );
      expect(tester.getCenter(compose).dx, greaterThan(390));
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(left: 76);
      tester.view.padding = tester.view.viewPadding;
      await tester.pumpAndSettle();
      checkMessages();
      expect(tester.getSize(bar).width, 375 + 76);
      expect(tester.getRect(filters).left, greaterThanOrEqualTo(76));
      expect(tester.getCenter(profile).dx, lessThan(76));
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      final leftRailTabs = tester.getRect(inboxTabs);
      expect(leftRailTabs.left, 76 + Grid.gutter);
      expect(leftRailTabs.right, 76 + 375 - Grid.gutter);
      await tester.tap(find.text('Updates'));
      await tester.pumpAndSettle();
      expect(tester.getRect(inboxTabs), leftRailTabs);
      expect(tester.getSize(feed).width, 375);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'Messages keeps a pin selected beside its open conversation and behind its sheet',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final (size, inset) in [
        if (defaultTargetPlatform == TargetPlatform.iOS)
          (const Size(951, 669), 76.0),
        (const Size(951, 669), 0.0),
        // A tablet split view without a fold strip.
        (const Size(1024, 768), 0.0),
      ]) {
        tester.view.physicalSize = size;
        tester.view.viewPadding = FakeViewPadding(right: inset);
        tester.view.padding = tester.view.viewPadding;
        await pumpMessages(
          tester,
          await buildHome(pinGeneral: true, disableAnimations: true),
        );
        final pin = find.bySemanticsLabel('Open pinned General');
        final ring = find.byKey(const ValueKey('selected-pin-ring'));
        expect(ring, findsNothing);
        await tester.tap(pin);
        await tester.pumpAndSettle();
        expect(find.byType(ChannelDetailPage), findsOneWidget);
        expect(ring, findsOneWidget);
        expect(
          tester.getSemantics(pin).flagsCollection.isSelected,
          ui.Tristate.isTrue,
        );
        await tester.longPress(pin);
        await tester.pumpAndSettle();
        expect(find.byType(ChannelDetailsPage), findsOneWidget);
        expect(ring, findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  testWidgets('pins keep their scroll offset across the phone layout', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(620, 800);
    addTearDown(tester.view.reset);
    await pumpMessages(
      tester,
      await buildHome(manyPins: true, disableAnimations: true),
    );
    ScrollPosition pinScroll() => tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byType(HomePins),
            matching: find.byType(Scrollable),
          ),
        )
        .position;
    pinScroll().jumpTo(300);
    await tester.pumpAndSettle();

    // Narrowing below 600 pt switches the pins to edge-to-edge scrolling.
    tester.view.physicalSize = const Size(590, 800);
    await tester.pumpAndSettle();
    expect(pinScroll().pixels, 300);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  List<Override> summaryCard() {
    final CatchUpEntry item = (
      id: 'summary-swipe',
      channel: Channel(
        id: 'channel',
        name: 'General',
        description: '',
        createdBy: 'owner',
        createdAt: DateTime(2026),
        memberCount: 1,
        visibility: 'open',
        channelType: 'stream',
        isMember: true,
      ),
      messageId: 'm',
      messageKind: 9,
      threadId: null,
      replyHeadId: 'm',
      replyRootId: 'm',
      section: 'Mentions',
      source: 'General',
      title: 'General',
      channelMessages: const [],
      message: 'Swipe this card',
      tags: const [],
      author: 'f' * 64,
      kind: 'Mentions',
      at: 1700000000,
      marks: const {},
      mentionIds: const {'m'},
    );
    return [
      catchUpFeedProvider.overrideWithValue([item]),
      catchUpCountProvider.overrideWithValue(1),
      catchUpCountReadyProvider.overrideWithValue(true),
    ];
  }

  group('open Duo with a Messages chat selected', () {
    Future<void> openDuo(WidgetTester tester, {Widget? app}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(right: 76);
      tester.view.padding = tester.view.viewPadding;
      addTearDown(tester.view.reset);
      await pumpMessages(
        tester,
        app ?? await buildHome(disableAnimations: true),
      );
    }

    void selectTab(WidgetTester tester, MobileTab tab) => tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar).first)
        .selectTab(tab);

    testWidgets(
      'Duo preserves a Summary recording through the first folded frame',
      (tester) async {
        await openDuo(tester);
        selectTab(tester, MobileTab.home);
        await tester.pumpAndSettle();
        final chat = openWorkingChat(
          tester,
          messagesPane(tester),
          staged: () => false,
        );
        await tester.pumpAndSettle();
        chat.record(true);
        tester.view.physicalSize = const Size(466, 678);
        await tester.pump();
        expect(ConversationPaneScope.isActiveOf(chat.context()), isTrue);
        await tester.pumpAndSettle();
        expect(chat.recording(), isTrue);
        expect(chat.mounts(), 1);
        expect(find.text('Conversation'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('Duo Messages selections leave hidden Summary idle', (
      tester,
    ) async {
      await openDuo(tester, app: await buildHome(overrides: summaryCard()));
      selectTab(tester, MobileTab.home);
      await tester.pumpAndSettle();
      expect(find.text('Swipe this card'), findsOneWidget);
      final card = find.byKey(const ValueKey(('card-body', 'summary-swipe')));
      final preview = tester.element(card);
      final rebuilt = <Element>{};
      final original = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, _) => rebuilt.add(element);
      try {
        selectTab(tester, MobileTab.messages);
        await tester.pumpAndSettle();
        expect(rebuilt.contains(preview), isFalse);
        final pane = messagesPane(tester);
        pane.open('first', (_) => const Text('First'));
        await tester.pumpAndSettle();
        final hidden = <Element>{};
        void collect(Element element) {
          hidden.add(element);
          element.visitChildren(collect);
        }

        collect(tester.element(find.byType(CatchUpPage, skipOffstage: false)));
        rebuilt.clear();
        pane.open('other', (_) => const Text('Other'));
        await tester.pumpAndSettle();
        pane.clear();
        await tester.pumpAndSettle();
        pane.open('next', (_) => const Text('Next'));
        await tester.pumpAndSettle();
        expect(find.text('Next'), findsOneWidget);
        expect(rebuilt.intersection(hidden), isEmpty);

        selectTab(tester, MobileTab.home);
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(card).flagsCollection.isSelected,
          ui.Tristate.isFalse,
        );
        pane.open('m', (_) => const Text('Mention'));
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(card).flagsCollection.isSelected,
          ui.Tristate.isTrue,
        );
        selectTab(tester, MobileTab.activity);
        await tester.pumpAndSettle();
        expect(preview.mounted, isTrue);
        expect(rebuilt.contains(preview), isFalse);
      } finally {
        debugOnRebuildDirtyWidget = original;
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('taps beside the rail reach the conversation', (tester) async {
      await openDuo(tester);
      final taps = <Offset>[];
      ConversationPaneScope.maybeOf(
        tester.element(find.text('Personal workspace')),
      )!.open(
        'sample',
        (_) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) => taps.add(details.globalPosition),
          child: const ColoredBox(color: Colors.white),
        ),
      );
      await tester.pumpAndSettle();
      // The rail starts at x=875.
      const nearRail = Offset(850, 360);
      await tester.tapAt(nearRail);
      expect(taps, [nearRail]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'Duo tabs share an empty state without dismissing the Messages chat',
      (tester) async {
        await openDuo(tester);
        final prompt = find.text('Select a conversation');
        expect(find.text('Read and reply to messages here.'), findsNothing);
        final badge = find.ancestor(
          of: find.byIcon(BuzzIcons.messageCircle),
          matching: find.byType(CircleAvatar),
        );
        expect(tester.getSize(badge), const Size.square(64));
        // Between the divider and the rail, excluding both.
        expect(tester.getCenter(badge).dx, (376 + 875) / 2);
        expect(prompt, findsOneWidget);
        late Route<Object?> route;
        ConversationPaneScope.maybeOf(
          tester.element(find.text('Personal workspace')),
        )!.open('sample', (context) {
          route = ModalRoute.of(context)!;
          return const Scaffold(body: Text('Conversation'));
        });
        await tester.pumpAndSettle();
        NavigatorState top() => tester.state<NavigatorState>(
          find.byType(Navigator, skipOffstage: false).first,
        );
        expect(isOpenChannelShown(route, top()), isTrue);
        expect(prompt, findsNothing);
        final divider = find.byKey(const ValueKey('duo-divider'));
        route.navigator!.push(
          ConversationPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Thread detail')),
          ),
        );
        await tester.pumpAndSettle();
        expect(divider, findsNothing);
        selectTab(tester, MobileTab.home);
        await tester.pumpAndSettle();
        expect(isOpenChannelShown(route, top()), isFalse);
        expect(prompt, findsOneWidget);
        expect(find.text('Conversation'), findsNothing);
        expect(divider, findsOneWidget);
        expect(find.bySemanticsLabel('List width'), findsOneWidget);
        selectTab(tester, MobileTab.messages);
        await tester.pumpAndSettle();
        expect(find.text('Thread detail'), findsOneWidget);
        expect(divider, findsNothing);
        route.navigator!.pop();
        await tester.pumpAndSettle();
        expect(isOpenChannelShown(route, top()), isTrue);
        selectTab(tester, MobileTab.activity);
        await tester.pumpAndSettle();
        expect(isOpenChannelShown(route, top()), isFalse);
        expect(prompt, findsOneWidget);
        selectTab(tester, MobileTab.search);
        await tester.pumpAndSettle();
        expect(prompt, findsOneWidget);
        selectTab(tester, MobileTab.home);
        await tester.pumpAndSettle();
        expect(prompt, findsOneWidget);
        tester.view.physicalSize = const Size(466, 678);
        await tester.pumpAndSettle();
        expect(isOpenChannelShown(route, top()), isFalse);
        expect(prompt, findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('hidden Messages keeps its split width behind Home', (
      tester,
    ) async {
      await openDuo(tester);
      tester
          .widget<AdaptiveConversationPane>(
            find.byType(AdaptiveConversationPane),
          )
          .controller
          .open('sample', (_) => const Scaffold(body: Text('Conversation')));
      await tester.pumpAndSettle();
      final messages = find.byType(ChannelsPage, skipOffstage: false);
      // The list body, inside the scaffold's rail insets.
      final body = find
          .descendant(
            of: messages,
            matching: find.byType(Scrollable, skipOffstage: false),
          )
          .first;
      (double, double) widths() =>
          (tester.getSize(messages).width, tester.getSize(body).width);
      final split = widths();
      selectTab(tester, MobileTab.home);
      await tester.pumpAndSettle();
      expect(widths(), split);
      selectTab(tester, MobileTab.messages);
      await tester.pumpAndSettle();
      expect(widths(), split);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });

  testWidgets('folded Duo reaches community settings from the Inbox header', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(466, 678);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.home);
    await tester.pumpAndSettle();
    final menu = tester.widget<IosMessageCreateButton>(
      find.byWidgetPredicate(
        (w) =>
            w is IosMessageCreateButton &&
            w.accessibilityLabel == 'Community menu',
      ),
    );
    expect(
      menu.actions.map((action) => action.label),
      containsAll(['Switch community', 'Agents', 'Settings']),
    );
    menu.actions
        .singleWhere((action) => action.label == 'Settings')
        .onPressed!();
    await tester.pumpAndSettle();
    expect(find.text('Your profile destination'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  testWidgets('Duo rail retains unified Messages selection across folds', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(466, 678);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome(disableAnimations: true));
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
          .map((bar) => bar.axis),
      [Axis.vertical],
    );
    final rail = find.byType(MessagesNavigationBar);
    expect(tester.getCenter(rail).dx, greaterThan(390));
    expect(tester.getSize(rail), const Size(50, 170));
    // Only the vertical flag makes UIKit build the rail's tab bar.
    expect(homeTabsParams?['vertical'], isTrue);
    expect(homeTabsParams?['search'], isTrue);
    final profile = find.byKey(const ValueKey('home-rail-profile'));
    expect(profile, findsOneWidget);
    expect(tester.getCenter(profile).dx, greaterThan(390));
    expect(tester.getRect(profile).bottom, lessThan(tester.getRect(rail).top));
    expect(nativeNavigationControl('Your profile'), findsOneWidget);
    pressNativeNavigationControl(tester, 'Your profile');
    await tester.pumpAndSettle();
    expect(find.text('Your profile destination'), findsOneWidget);
    Navigator.of(tester.element(find.text('Your profile destination'))).pop();
    await tester.pumpAndSettle();
    await selectNativeTab('search');
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    expect(homeTabsParams?['selected'], 'search');
    await selectNativeTab('activity');
    await tester.pumpAndSettle();
    expect(profile, findsOneWidget);
    expect(nativeNavigationControl('Inbox options'), findsOneWidget);
    expect(find.byType(SearchPage), findsNothing);
    final greeting = find
        .descendant(
          of: find.byType(CatchUpPage),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.header == true,
          ),
        )
        .first;
    expect(
      tester.getTopLeft(greeting).dy,
      tester.getBottomLeft(inboxTabs).dy + 30,
    );
    // Cover landscape keeps the Inbox header and scroll state.
    final feedState = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(CatchUpPage),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    tester.view.physicalSize = const Size(678, 466);
    tester.view.viewPadding = const FakeViewPadding(right: 76, bottom: 21);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(CatchUpPage),
        matching: find.byType(FrostedAppBar),
      ),
      findsOneWidget,
    );
    expect(
      tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byType(CatchUpPage),
              matching: find.byType(Scrollable),
            )
            .first,
      ),
      same(feedState),
    );
    // The rail scrolls on short windows within the
    // space above the home indicator instead of running under it.
    final railScroll = find
        .ancestor(of: rail, matching: find.byType(Scrollable))
        .first;
    expect(tester.getRect(railScroll).bottom, lessThanOrEqualTo(466 - 21));
    await tester.drag(railScroll, const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byKey(const ValueKey('home-rail-new'))).bottom,
      lessThanOrEqualTo(466 - 21),
    );
    tester.view.physicalSize = const Size(466, 678);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    expect(find.byTooltip('Messages options'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is IosMessageCreateButton &&
            w.accessibilityLabel == 'Community menu',
      ),
      findsOneWidget,
    );
    tester.widget<MessagesNavigationBar>(rail).selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(find.text('Personal workspace'), findsOneWidget);
    // Keep the first section below the tappable header and filters.
    final headerBottom = tester
        .getRect(find.byType(FrostedAppBar).first)
        .bottom;
    expect(
      tester
          .getRect(
            find.ancestor(
              of: find.text('Personal workspace'),
              matching: find.byType(MeSection),
            ),
          )
          .top,
      greaterThanOrEqualTo(headerBottom),
    );
    final pane = ConversationPaneScope.maybeOf(
      tester.element(find.text('Personal workspace')),
    )!;
    final composerFocus = FocusNode();
    addTearDown(composerFocus.dispose);
    pane.open(
      'sample',
      (_) => Scaffold(
        body: Focus(
          focusNode: composerFocus,
          child: const Text('Conversation content'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsOneWidget);
    expect(find.byType(MessagesNavigationBar), findsNothing);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    expect(find.text('Conversation content'), findsOneWidget);
    expect(pane.selectedId, 'sample');
    final openNavigation = find.byType(MessagesNavigationBar);
    expect(
      tester.widget<MessagesNavigationBar>(openNavigation).axis,
      Axis.vertical,
    );
    final tabs = tester.widget<MessagesNavigationBar>(openNavigation);
    composerFocus.requestFocus();
    await tester.pump();
    expect(composerFocus.hasFocus, isTrue);
    tabs.selectTab(MobileTab.home);
    await tester.pumpAndSettle();
    expect(composerFocus.hasFocus, isFalse);
    expect(composerFocus.canRequestFocus, isFalse);
    expect(find.text('Conversation content'), findsNothing);
    expect(find.text('Select a conversation'), findsOneWidget);
    expect(
      ConversationPaneScope.isActiveOf(
        tester.element(find.text('Conversation content', skipOffstage: false)),
      ),
      isFalse,
    );
    expect(tester.getSize(find.byType(CatchUpPage)).width, 375);
    // Rotating the open display keeps the Messages chat behind Home.
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = const FakeViewPadding(top: 82, bottom: 34);
    await tester.pumpAndSettle();
    expect(find.byType(CatchUpPage), findsOneWidget);
    expect(find.text('Conversation content'), findsNothing);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    ScrollableState homeFeed() => tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(CatchUpPage),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final openFeed = homeFeed();
    tester.view.physicalSize = const Size(466, 678);
    await tester.pumpAndSettle();
    // The hidden chat must no longer read messages after folding.
    expect(composerFocus.hasFocus, isFalse);
    expect(composerFocus.canRequestFocus, isFalse);
    expect(
      ConversationPaneScope.isActiveOf(
        tester.element(find.text('Conversation content', skipOffstage: false)),
      ),
      isFalse,
    );
    // Folding keeps Home's feed and its scroll position.
    expect(homeFeed(), same(openFeed));
    expect(find.byType(CatchUpPage), findsOneWidget);
    expect(find.text('Conversation content'), findsNothing);
    expect(openNavigation, findsOneWidget);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    // A new navigation request reveals even the previously selected chat.
    pane.open('sample', (_) => const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsOneWidget);
    expect(pane.selectedId, 'sample');
    expect(tester.getCenter(openNavigation).dx, greaterThan(875));
    await selectNativeTab('search');
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SearchPage)).width, 375);
    tester.view.physicalSize = const Size(466, 678);
    await tester.pumpAndSettle();
    final searchHeader = find.descendant(
      of: find.byType(SearchPage),
      matching: find.byType(NavigationBackdrop),
    );
    final searchField = find.byKey(const Key('search-field-container'));
    expect(tester.widget<NavigationBackdrop>(searchHeader).active, isFalse);
    expect(
      tester.widget<NavigationBackdrop>(searchHeader).suppressNativeView,
      isTrue,
    );
    expect(tester.getRect(searchHeader).left, 0);
    expect(tester.getRect(searchHeader).right, 466);
    expect(tester.getCenter(searchField).dy, closeTo(47.8, .01));
    expect(tester.getRect(searchField).right, lessThanOrEqualTo(390));
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(SearchPage)).width, 375);
    expect(tester.getRect(searchField).top, duoHeaderTopClearance);
    expect(tester.widget<NavigationBackdrop>(searchHeader).active, isFalse);
    expect(
      tester.widget<NavigationBackdrop>(searchHeader).suppressNativeView,
      isTrue,
    );
    final searchPane = ConversationPaneScope.maybeOf(
      tester.element(find.byType(SearchPage)),
    )!;
    var staged = true;
    openWorkingChat(
      tester,
      searchPane,
      staged: () => staged,
      label: 'Search conversation',
    );
    await tester.pumpAndSettle();
    expect(find.text('Search conversation'), findsOneWidget);
    expect(
      tester.getRect(find.text('Search conversation')).left,
      greaterThanOrEqualTo(375),
    );
    // Replacing a result or leaving Search closes this chat.
    searchPane.open('another', (_) => const Text('Another result'));
    await tester.pumpAndSettle();
    expect(find.text('Search conversation'), findsOneWidget);
    expect(find.text(attachmentsNotice), findsOneWidget);
    await selectNativeTab('messages');
    await tester.pumpAndSettle();
    expect(find.text('Search conversation'), findsOneWidget);
    staged = false;
    await selectNativeTab('messages');
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsNothing);
    expect(find.text('Conversation content'), findsOneWidget);
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = const FakeViewPadding(top: 82, bottom: 34);
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    expect(find.text('Personal workspace'), findsNothing);
    expect(find.text('Conversation content'), findsOneWidget);
    expect(pane.selectedId, 'sample');
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(find.text('Personal workspace'), findsOneWidget);
    expect(find.text('Conversation content'), findsOneWidget);
    // The rail holds the tabs, so the list reserves no bottom tab bar.
    expect(find.byType(MobileTabFooterBackdrop), findsNothing);
    expect(
      MediaQuery.paddingOf(
        tester.element(find.text('Personal workspace')),
      ).bottom,
      0,
    );
    // A chat opened over Home in portrait stays on screen after rotating.
    tabs.selectTab(MobileTab.home);
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = const FakeViewPadding(top: 82, bottom: 34);
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsNothing);
    pane.open('sample', (_) => const Text('Home chat'), reopen: true);
    await tester.pumpAndSettle();
    expect(find.text('Home chat'), findsOneWidget);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(find.text('Home chat'), findsOneWidget);

    tester.view.physicalSize = const Size(466, 678);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Personal workspace'), findsOneWidget);
    expect(find.byType(MessagesNavigationBar), findsOneWidget);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.viewPadding = const FakeViewPadding(bottom: 34);
    tester.view.padding = const FakeViewPadding(bottom: 34);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
          .axis,
      Axis.horizontal,
    );
    // On a phone, a chat opened from Home shows over it.
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.home);
    await tester.pumpAndSettle();
    pane.open('sample', (_) => const Text('Phone chat'), reopen: true);
    await tester.pumpAndSettle();
    expect(find.text('Phone chat'), findsOneWidget);
    // Unfolding past the phone layout keeps the open chat mounted, so its
    // draft, voice note and scroll position survive.
    final phoneChat = tester.element(find.text('Phone chat'));
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = const FakeViewPadding(right: 76);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    expect(tester.element(find.text('Phone chat')), same(phoneChat));
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('reopening a chat hidden behind Home shows it over Home', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome(disableAnimations: true));
    final pane = ConversationPaneScope.maybeOf(
      tester.element(find.text('Personal workspace')),
    )!;
    Widget chat(BuildContext _) => const Text('Conversation content');
    pane.open('sample', chat);
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsOneWidget);
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar).first)
        .selectTab(MobileTab.home);
    // In portrait the open Duo has no rail, so Home covers the chat.
    tester.view.physicalSize = const Size(669, 951);
    tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsNothing);
    // Opening the same chat from Home, e.g. a Bestie shortcut.
    pane.open('sample', chat);
    await tester.pumpAndSettle();
    expect(find.text('Conversation content'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'Messages switches to Search and opens Settings above its inventory',
    (tester) async {
      tester.view.physicalSize = const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var soloReads = 0;
      void onSoloRead() => soloReads++;
      final self = 'b' * 64;
      final profiles = _HomeProfiles();
      final overrides = [
        myPubkeyProvider.overrideWithValue(self),
        userCacheProvider.overrideWith(() => profiles),
      ];
      await pumpMessages(
        tester,
        await buildHome(onSoloRead: onSoloRead, overrides: overrides),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomePage)),
      );
      expect(profiles.background, isNot(contains(self)));
      expect(
        find.descendant(
          of: find.byTooltip('Your profile'),
          matching: find.byIcon(BuzzIcons.user),
        ),
        findsOneWidget,
      );
      container
          .read(userCacheProvider.notifier)
          .put(UserProfile(pubkey: self, displayName: 'Cached name'));
      await tester.pumpAndSettle();
      expect(container.exists(profileProvider), isFalse);
      expect(find.byTooltip('Messages'), findsNothing);
      expect(find.byTooltip('Solo'), findsNothing);
      expect(find.text('Personal workspace'), findsOneWidget);
      expect(find.byTooltip('Your profile').hitTestable(), findsOneWidget);
      expect(find.text('General'), findsOneWidget);
      final header = tester.widget<FrostedAppBar>(find.byType(FrostedAppBar));
      expect(header.useNativeNavigation, isFalse);
      expect(header.nativeLargeTitle, isFalse);
      expect(header.alwaysFrosted, isFalse);
      expect(header.titleStyle?.fontSize, 17);
      expect(header.centerTitle, isTrue);
      final search = find.descendant(
        of: find.byType(MessagesNavigationBar),
        matching: find.bySemanticsLabel('Search'),
      );
      final options = find.byTooltip('Messages options').hitTestable();
      final community = find.byTooltip('Community menu').hitTestable();
      final headerFinder = find.byType(FrostedAppBar);
      for (final control in [options, community]) {
        expect(control, findsOneWidget);
        expect(
          find.descendant(of: headerFinder, matching: control),
          findsOneWidget,
        );
      }
      expect(find.text('Search...'), findsNothing);
      expect(
        tester.getCenter(community).dx,
        lessThan(tester.getCenter(headerFinder).dx),
      );
      expect(
        tester.getCenter(options).dx,
        greaterThan(tester.getCenter(headerFinder).dx),
      );
      expect(search, findsOneWidget);
      final beforeRefresh = soloReads;
      await tester.timedDrag(
        find.text('Chats'),
        Offset(0, tester.view.physicalSize.height * 0.6),
        const Duration(milliseconds: 500),
      );
      await tester.pumpAndSettle();
      expect(soloReads, beforeRefresh + 1);

      final teamSection = find.descendant(
        of: find.byType(CustomScrollView),
        matching: find.text('Team'),
      );
      await tester.tap(find.text('Chats'));
      await tester.tap(teamSection);
      await tester.pumpAndSettle();
      expect(find.text('Personal workspace').hitTestable(), findsNothing);
      expect(find.text('General').hitTestable(), findsNothing);
      await tester.tap(find.text('Chats'));
      await tester.tap(teamSection);
      await tester.pumpAndSettle();
      expect(find.text('Personal workspace').hitTestable(), findsOneWidget);
      expect(find.text('General').hitTestable(), findsOneWidget);
      expect(find.text('Activity'), findsNothing);
      // Activity is a tab, so Messages has no bell or New of its own.
      expect(find.byTooltip('Activity'), findsNothing);
      expect(find.byTooltip('New'), findsNothing);
      Finder tab(String label) => find.descendant(
        of: find.byType(MessagesNavigationBar),
        matching: find.bySemanticsLabel(label),
      );
      await tester.tap(tab('Activity'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);
      expect(find.byType(BeeRefreshIndicator), findsNothing);
      await tester.tap(tab('Messages'));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsNothing);
      expect(find.byType(BeeRefreshIndicator), findsNothing);
      await tester.tap(search);
      await tester.pumpAndSettle();
      expect(find.byType(SearchPage), findsOneWidget);
      expect(find.byKey(const Key('search-close')), findsNothing);
      expect(
        tester
            .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
            .selectedTab,
        MobileTab.search,
      );
      await tester.tap(tab('Messages'));
      await tester.pumpAndSettle();
      expect(find.text('General'), findsOneWidget);
      expect(search.hitTestable(), findsOneWidget);
      expect(find.byType(MessagesNavigationBar), findsOneWidget);
      expect(find.byTooltip('Community menu').hitTestable(), findsOneWidget);
      final bar = find.byType(MessagesNavigationBar);
      bool selected(String label) =>
          tester
              .getSemantics(tab(label))
              .getSemanticsData()
              .flagsCollection
              .isSelected ==
          ui.Tristate.isTrue;
      expect(selected('Messages'), isTrue);
      expect(selected('Activity'), isFalse);
      // The tabs stretch beside New, which sits at the bar's end.
      final newMessage = find.byTooltip('New message');
      expect(newMessage, findsOneWidget);
      expect(
        tester.getCenter(newMessage).dy,
        closeTo(tester.getCenter(bar).dy, 1),
      );
      expect(
        tester.getTopLeft(newMessage).dx,
        greaterThan(tester.getTopRight(bar).dx),
      );
      final selection = find.descendant(
        of: bar,
        matching: find.byType(FractionallySizedBox),
      );
      final pill = find.descendant(
        of: selection,
        matching: find.byType(DecoratedBox),
      );
      final messagesX = tester.getCenter(pill).dx;
      final clicks = <Object?>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') clicks.add(call.arguments);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.tap(tab('Activity'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final movingX = tester.getCenter(pill).dx;
      await tester.pumpAndSettle();
      expect(movingX, inExclusiveRange(tester.getCenter(pill).dx, messagesX));
      expect(clicks, ['HapticFeedbackType.selectionClick']);
      await tester.tapAt(tester.getCenter(pill));
      await tester.pumpAndSettle();
      expect(clicks, hasLength(1));
      await tester.tap(find.byTooltip('Community menu'));
      await tester.pumpAndSettle();
      expect(find.text('Switch community'), findsOneWidget);
      expect(find.text('Agents'), findsOneWidget);
      expect(find.text('Settings'), findsNothing);
      if (expressiveToolbar) {
        final menu = tester.widget<AndroidExpandingMenuButton>(
          find
              .byWidgetPredicate(
                (w) =>
                    w is AndroidExpandingMenuButton &&
                    w.label == 'Community menu',
              )
              .first,
        );
        expect(menu.actions.take(2).map((item) => item.label), [
          'Switch community',
          'Agents',
        ]);
        expect(menu.dividerBefore, {1});
      }
      Navigator.of(tester.element(find.text('Agents').first)).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Your profile').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Cached name'), findsOneWidget);
      final dot = find.byKey(const ValueKey('profile-presence-dot'));
      expect(tester.getSize(dot), const Size.square(13));
      final avatarStack = find
          .ancestor(of: dot, matching: find.byType(Stack))
          .first;
      expect(
        tester.getCenter(dot) - tester.getTopLeft(avatarStack),
        const Offset(33, 33),
      );
      expect(find.text('Settings'), findsOneWidget);
      await tester.tap(find.text('Settings'));
      final destination = find.text('Your profile destination');
      for (var i = 0; i < 60 && destination.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump(const Duration(milliseconds: 60));
      // Settings rises from the bottom, like Search, rather than pushing in
      // from the side.
      final rising = tester.getTopLeft(destination);
      await tester.pumpAndSettle();
      expect(find.text('Your profile destination'), findsOneWidget);
      final rested = tester.getTopLeft(destination);
      expect(rising.dx, rested.dx);
      expect(rising.dy, greaterThan(rested.dy));
      // Screen readers are told a new screen opened.
      final semantics = tester.ensureSemantics();
      await tester.pump();
      expect(
        tester.getSemantics(
          find
              .ancestor(
                of: destination,
                matching: find.byWidgetPredicate(
                  (widget) =>
                      widget is Semantics &&
                      widget.properties.scopesRoute == true,
                ),
              )
              .first,
        ),
        isSemantics(scopesRoute: true),
      );
      semantics.dispose();
      // Settled, it hides Home, and Android's predictive Back still previews.
      expect(ModalRoute.of(tester.element(destination))!.opaque, isTrue);
      Future<void> backGesture(String method, [Object? arguments]) =>
          messenger.handlePlatformMessage(
            'flutter/backgesture',
            const StandardMethodCodec().encodeMethodCall(
              MethodCall(method, arguments),
            ),
            (_) {},
          );
      Map<String, Object?> backEvent(double progress) => {
        'touchOffset': [progress * 200, 400.0],
        'progress': progress,
        'swipeEdge': 0,
      };
      await backGesture('startBackGesture', backEvent(0));
      await backGesture('updateBackGestureProgress', backEvent(0.6));
      await tester.pump();
      expect(tester.getTopLeft(destination), isNot(rested));
      await backGesture('cancelBackGesture');
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(destination), rested);
      Navigator.of(tester.element(find.text('Your profile destination'))).pop();
      await tester.pumpAndSettle();
      expect(selected('Activity'), isTrue);
      clicks.clear();
      final homeX = tester.getCenter(pill).dx;
      await tester.tap(find.byIcon(BuzzIcons.messageCircle));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.getCenter(pill).dx, inExclusiveRange(homeX, messagesX));
      await tester.pumpAndSettle();
      expect(tester.getCenter(pill).dx, messagesX);
      expect(clicks, ['HapticFeedbackType.selectionClick']);
      expect(find.text('General'), findsOneWidget);
      await pumpMessages(
        tester,
        await buildHome(
          longSolo: true,
          onSoloRead: onSoloRead,
          overrides: overrides,
        ),
      );
      await tester.pumpAndSettle();
      await tester.drag(
        find.byType(CustomScrollView).first,
        const Offset(0, -2000),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getBottomLeft(find.text('Last solo chat')).dy,
        lessThanOrEqualTo(
          tester.getTopLeft(find.byType(MessagesNavigationBar)).dy,
        ),
      );
    },
  );

  for (final reduced in [false, true]) {
    testWidgets('New opens creation actions with reduced motion $reduced', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 860);
      addTearDown(tester.view.reset);
      ValueNotifier<VoidCallback?>? chat;
      var created = 0;
      await pumpMessages(
        tester,
        await buildHome(
          disableAnimations: reduced,
          onNewChatAction: (value) => chat = value,
        ),
      );
      await tester.pumpAndSettle();
      chat!.value = () => created++;
      await tester.pumpAndSettle();
      // New sits beside the tabs, not in the Messages header.
      expect(find.byTooltip('New'), findsNothing);
      final controlsBounds = tester.getRect(find.byTooltip('New message'));
      await tester.tap(find.byTooltip('New message'));
      await tester.pumpAndSettle();
      expect(find.text('New workspace'), findsOneWidget);
      final menu = find
          .ancestor(
            of: find.text('New workspace'),
            matching: find.byType(Material),
          )
          .first;
      final menuBounds = tester.getRect(menu);
      // The button sits at the window's bottom, so its menu grows upward.
      if (expressiveToolbar) {
        final close = tester.getRect(
          find.byKey(const ValueKey('fab-menu-close')),
        );
        expect(close, controlsBounds);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('fab-menu-close')),
            matching: find.byIcon(BuzzIcons.plus),
          ),
          findsOneWidget,
        );
        expect(menuBounds.height, 56);
        expect(close.top - menuBounds.bottom, 20);
      } else {
        expect(menuBounds.bottom, closeTo(controlsBounds.bottom, 1));
      }
      expect(menuBounds.top, lessThan(controlsBounds.top));
      final rows = ['New chat', 'New channel', 'New DM', 'New workspace'];
      final positions = rows.map(
        (label) => tester.getCenter(find.text(label)).dy,
      );
      expect(positions, orderedEquals(positions.toList()..sort()));
      final divider = find.descendant(of: menu, matching: find.byType(Divider));
      if (expressiveToolbar) {
        expect(divider, findsNothing);
        expect(positions.last - positions.elementAt(2), 60);
      } else {
        expect(
          tester.getCenter(divider).dy,
          inExclusiveRange(positions.elementAt(2), positions.last),
        );
      }
      for (final heading in ['Solo', 'Team']) {
        expect(
          find.descendant(of: menu, matching: find.text(heading)),
          findsNothing,
        );
      }
      if (expressiveToolbar) {
        tester.view.physicalSize = const Size(860, 400);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('fab-menu-close')), findsNothing);
        expect(created, 0);
        await tester.tap(find.byTooltip('New message'));
        await tester.pumpAndSettle();
        expect(find.text('New chat').hitTestable(), findsOneWidget);
      }
      await tester.tap(find.text('New chat'));
      await tester.pumpAndSettle();
      expect(created, 1);
    });
  }

  testWidgets(
    'Search protects work from Compose, modal taps and resizing',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(402, 874);
      addTearDown(tester.view.reset);
      await pumpMessages(tester, await buildHome());
      final bar = find.byType(MessagesNavigationBar);
      tester.widget<MessagesNavigationBar>(bar).selectTab(MobileTab.search);
      await tester.pumpAndSettle();
      final pane = ConversationPaneScope.maybeOf(
        tester.element(find.byType(SearchPage)),
      )!;
      final working = openWorkingChat(tester, pane, staged: () => false);
      await tester.pumpAndSettle();
      working.record(true);
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        tester
            .widget<IosMessageCreateButton>(
              find.byKey(const ValueKey('home-bottom-new')),
            )
            .actions
            .firstWhere((a) => a.label == 'New DM')
            .onPressed!();
        await tester.pumpAndSettle();
        expect(find.text(voiceNoteNotice), findsOneWidget);
        expect(working.recording(), isTrue);
        expect(
          Navigator.of(tester.element(find.byType(HomePage))).canPop(),
          isFalse,
        );
      } else {
        showModalBottomSheet<void>(
          context: working.context(),
          builder: (_) => const Text('Chat actions'),
        );
        await tester.pumpAndSettle();
        expect(pane.detailCovered.value, isTrue);
        expect(bar.hitTestable(), findsNothing);
        tester.view.physicalSize = const Size(1024, 768);
        await tester.pumpAndSettle();
        expect(
          tester.getRect(bar).right,
          lessThanOrEqualTo(tester.getRect(find.text('Chat actions')).left),
        );
        Navigator.of(tester.element(find.text('Chat actions'))).pop();
        await tester.pumpAndSettle();
        expect(bar.hitTestable(), findsOneWidget);
      }
      tester.view.physicalSize = const Size(1024, 768);
      await tester.pumpAndSettle();
      expect(working.mounts(), 1);
      expect(working.recording(), isTrue);
      expect(find.text('Conversation'), findsOneWidget);
      working.record(false);
      tester.widget<MessagesNavigationBar>(bar).selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
      expect(find.byType(SearchPage), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  testWidgets('quick actions ask before covering a recording chat', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    addTearDown(() => pendingHomeScreenShortcut.value = null);
    const channel = MethodChannel('buzz/home_screen_shortcuts');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    Future<void> tap(String type) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('open', type)),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    ValueNotifier<VoidCallback?>? chat;
    await pumpMessages(
      tester,
      await buildHome(onNewChatAction: (value) => chat = value),
    );
    var created = 0;
    chat!.value = () => created++;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.activity);
    await tester.pumpAndSettle();
    final working = openWorkingChat(
      tester,
      activityPane(tester),
      staged: () => false,
      label: 'Activity chat',
    );
    await tester.pumpAndSettle();
    working.record(true);
    await tap('new-chat');
    expect(created, 0);
    expect(working.recording(), isTrue);
    expect(find.text(voiceNoteNotice), findsOneWidget);
    ScaffoldMessenger.of(
      tester.element(find.byType(HomePage)),
    ).removeCurrentSnackBar();
    // New DM and, with no Bestie for this community, Message Bestie (which
    // opens Agents) ask the same way.
    for (final type in ['new-dm', 'message-bestie']) {
      await tap(type);
      expect(working.recording(), isTrue, reason: type);
      expect(find.text(voiceNoteNotice), findsOneWidget, reason: type);
      expect(
        Navigator.of(tester.element(find.byType(HomePage))).canPop(),
        isFalse,
        reason: type,
      );
      ScaffoldMessenger.of(
        tester.element(find.byType(HomePage)),
      ).removeCurrentSnackBar();
      await tester.pumpAndSettle();
    }
    working.record(false);
    await tap('new-chat');
    expect(created, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('app icon shortcuts name the Bestie and open each destination', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    addTearDown(() => pendingHomeScreenShortcut.value = null);
    const channel = MethodChannel('buzz/home_screen_shortcuts');
    final published = <List<String>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'setItems') {
        published.add([
          for (final item in call.arguments as List)
            '${(item as Map)['title']}',
        ]);
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    Future<Object?> tap(String type) async {
      Object? reply;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('open', type)),
        (data) => reply = const StandardMethodCodec().decodeEnvelope(data!),
      );
      await tester.pumpAndSettle();
      return reply;
    }

    final bestie = 'b' * 64;
    final bestieUpdates = StreamController<String?>();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await bestieUpdates.close();
    });
    // Until the Bestie read succeeds, the menu still offers New chat and
    // New DM.
    bestieUpdates.addError(StateError('Bestie read failed'));
    ValueNotifier<VoidCallback?>? chat;
    var homeBuilds = 0;
    var created = 0;
    final opened = <String>[];
    await pumpMessages(
      tester,
      await buildHome(
        bestieUpdates: bestieUpdates.stream,
        onOpenBestie: opened.add,
        onNewChatAction: (value) {
          chat = value;
          homeBuilds++;
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(published, [
      ['New chat', 'New DM'],
    ]);
    bestieUpdates.add(bestie);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    // A tap that launched the app waits for its destination to be ready.
    expect(await tap('new-chat'), 'handled');
    expect(created, 0);
    chat!.value = () => created++;
    ProviderScope.containerOf(tester.element(find.byType(HomePage)))
        .read(userCacheProvider.notifier)
        .put(UserProfile(pubkey: bestie, displayName: 'Pip'));
    await tester.pumpAndSettle();
    // iOS delivers the tap before the app is active again.
    expect(created, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(created, 1);
    expect(published.last, ['New chat', 'New DM', 'Message Pip']);

    // A tap with another screen open returns to Home first.
    Navigator.of(
      tester.element(find.byType(HomePage)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Open sheet')));
    await tester.pumpAndSettle();
    await tap('message-bestie');
    expect(find.text('Open sheet'), findsNothing);
    expect(opened, [bestie]);

    // So does a tap with a thread open inside a centered conversation.
    Navigator.of(tester.element(find.byType(HomePage))).push(
      CenteredConversationRoute(builder: (_) => const Text('Column chat')),
    );
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('Column chat'))).push(
      MaterialPageRoute<void>(builder: (_) => const Text('Column thread')),
    );
    await tester.pumpAndSettle();
    await tap('message-bestie');
    expect(find.text('Column thread'), findsNothing);
    expect(find.text('Column chat'), findsNothing);
    expect(opened, [bestie, bestie]);
    opened.removeLast();
    // A conversation that vetoes Back keeps the centered route open.
    final vetoed = CenteredConversationRoute(
      builder: (_) => const PopScope(canPop: false, child: Text('Draft chat')),
    );
    Navigator.of(tester.element(find.byType(HomePage))).push(vetoed);
    await tester.pumpAndSettle();
    expect(vetoed.popGestureEnabled, isFalse);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Draft chat'), findsOneWidget);
    vetoed.navigator!.removeRoute(vetoed);
    await tester.pumpAndSettle();
    await tap('new-chat');
    expect(created, 2);

    // With a New chat draft open, the tap leaves the draft and starts one.
    final startChat = chat!.value;
    Navigator.of(
      tester.element(find.byType(HomePage)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Draft')));
    chat!.value = null;
    await tester.pumpAndSettle();
    await tap('new-chat');
    expect(find.text('Draft'), findsNothing);
    expect(created, 2);
    chat!.value = startChat;
    await tester.pumpAndSettle();
    expect(created, 3);
    expect(pendingHomeScreenShortcut.value, isNull);

    // A New DM tap with a New DM picker already open replaces it, and the
    // replacement keeps receiving the native picker's callbacks.
    const dmBridge = MethodChannel('buzz/add_members_sheet');
    final dmStates = <Map<Object?, Object?>>[];
    final dmCalls = <String>[];
    String? nativeSession;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(dmBridge, (
      call,
    ) async {
      final args = Map<Object?, Object?>.from(call.arguments as Map);
      dmCalls.add('${call.method}:${args['session']}');
      if (call.method == 'present') {
        if (nativeSession != null) throw PlatformException(code: 'busy');
        nativeSession = args['session'] as String;
        dmStates.add(args);
      } else if (call.method == 'dismiss') {
        if (nativeSession == args['session']) nativeSession = null;
      } else if (call.method == 'update') {
        dmStates.add(args);
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        dmBridge,
        null,
      ),
    );
    await tap('new-dm');
    expect(dmStates.last['title'], 'New DM');
    final firstSession = nativeSession;
    expect(firstSession, isNotNull);
    await tap('new-dm');
    expect(nativeSession, isNotNull, reason: dmCalls.join('\n'));
    expect(nativeSession, isNot(firstSession));
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      dmBridge.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('closed', {'session': nativeSession}),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(
      Navigator.of(tester.element(find.byType(HomePage))).canPop(),
      isFalse,
      reason: dmCalls.join(', '),
    );

    // Search uses a pane even on an ordinary phone. Drive the real search
    // result and channel page, then dispatch each shortcut through the bridge.
    Future<void> openSearchResult() async {
      await selectNativeTab('search');
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '#');
      // Advance the production search debounce, then settle its results.
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('search-channel-row-channel')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ChannelDetailPage), findsOneWidget);
    }

    for (final shortcut in HomeScreenShortcut.values) {
      await openSearchResult();
      final beforeChat = created;
      final beforeBestie = opened.length;
      final beforeDm = dmStates.length;
      if (shortcut == HomeScreenShortcut.newChat) {
        const profileBridge = MethodChannel('buzz/profile_sheet');
        final restored = Completer<bool>();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          profileBridge,
          (call) async {
            if (call.method == 'dismiss') return restored.future;
            return true;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            profileBridge,
            null,
          ),
        );
        unawaited(
          showNativeProfileSheet<void>(
            context: tester.element(find.byType(ChannelDetailPage)),
            builder: (_) => const Text('Open profile'),
            fallback: () async {},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Open profile'), findsOneWidget);
        await tap(shortcut.type);
        expect(created, beforeChat);
        restored.complete(true);
        await tester.pumpAndSettle();
      } else {
        await tap(shortcut.type);
      }
      expect(find.byType(ChannelDetailPage), findsNothing);
      expect(find.byType(SearchPage), findsNothing);
      expect(pendingHomeScreenShortcut.value, isNull);
      switch (shortcut) {
        case HomeScreenShortcut.newChat:
          expect(created, beforeChat + 1);
        case HomeScreenShortcut.messageBestie:
          expect(opened, hasLength(beforeBestie + 1));
          expect(opened.last, bestie);
        case HomeScreenShortcut.newDm:
          expect(dmStates.length, greaterThan(beforeDm));
          expect(nativeSession, isNotNull);
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            dmBridge.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('closed', {'session': nativeSession}),
            ),
            (_) {},
          );
          await tester.pumpAndSettle();
      }
    }

    // A real page veto, including one under another nested page, must not be
    // mistaken for the pane's navigation-only Back interception.
    await openSearchResult();
    final nested = Navigator.of(tester.element(find.byType(ChannelDetailPage)));
    nested.push(
      MaterialPageRoute<void>(
        builder: (_) => const ProfileEditPage(startInPhotoEditor: true),
      ),
    );
    await tester.pumpAndSettle();
    nested.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Above editor')),
      ),
    );
    await tester.pumpAndSettle();
    final beforeVeto = opened.length;
    await tap('message-bestie');
    expect(find.text('Above editor'), findsNothing);
    expect(
      find.byKey(const ValueKey('profile-avatar-editor-page')),
      findsOneWidget,
    );
    expect(opened, hasLength(beforeVeto));
    expect(pendingHomeScreenShortcut.value, isNull);
    await nested.maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(ProfileEditPage), findsNothing);
    await tap('message-bestie');
    expect(find.byType(ChannelDetailPage), findsNothing);
    expect(find.byType(SearchPage), findsNothing);
    expect(opened, hasLength(beforeVeto + 1));
    final completedOpens = List<String>.of(opened);

    // Shortcut state rebuilds only its own leaf, never Home.
    final builds = homeBuilds;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(homeBuilds, builds);

    // A tap waiting on an unavailable Bestie returns to Home once, never
    // closing screens opened while it waits.
    bestieUpdates.addError(StateError('Bestie sync stopped'));
    await tester.pumpAndSettle();
    await tap('message-bestie');
    Navigator.of(
      tester.element(find.byType(HomePage)),
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Opened later')));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Opened later'), findsOneWidget);
    // Once the Bestie is back, the stale tap opens nothing, even after the
    // newer screen closes.
    bestieUpdates.add(bestie);
    await tester.pumpAndSettle();
    expect(find.text('Opened later'), findsOneWidget);
    Navigator.of(
      tester.element(find.byType(HomePage, skipOffstage: false)),
    ).pop();
    await tester.pumpAndSettle();
    expect(opened, completedOpens);
    expect(pendingHomeScreenShortcut.value, isNull);

    // Signing out drops a tap that is still waiting, so it can't run in the
    // next account's Home.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tap('new-chat');
    await tester.pumpWidget(const SizedBox());
    expect(pendingHomeScreenShortcut.value, isNull);
    expect(published.last, isEmpty);
    pendingHomeScreenShortcut.value = null;
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  Finder activityTab() => find.descendant(
    of: find.byType(MessagesNavigationBar),
    matching: find.bySemanticsLabel(RegExp('^Activity')),
  );

  testWidgets(
    'Android selection slides between phone tabs and reverses in place',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(402, 874);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      final bar = find.byType(MessagesNavigationBar);
      final messages = find.descendant(
        of: bar,
        matching: find.bySemanticsLabel('Messages'),
      );
      final pill = find
          .descendant(
            of: find.descendant(of: bar, matching: find.byType(AnimatedAlign)),
            matching: find.byType(DecoratedBox),
          )
          .first;
      double x() => tester.getCenter(pill).dx;
      final start = tester.getCenter(activityTab()).dx;
      final end = tester.getCenter(messages).dx;
      expect(x(), closeTo(start, .1));
      await tester.tap(messages);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      final mid = x();
      expect(mid, inExclusiveRange(start, (start + end) / 2));
      final fades = tester.widgetList<FadeTransition>(
        find.descendant(of: messages, matching: find.byType(FadeTransition)),
      );
      expect(
        fades.where((fade) => fade.opacity.value > 0 && fade.opacity.value < 1),
        hasLength(2),
      );
      await tester.tap(activityTab());
      await tester.pump();
      expect(x(), closeTo(mid, .1));
      await tester.pump(const Duration(milliseconds: 90));
      expect(x(), inExclusiveRange(start, mid));
      await tester.pumpAndSettle();
      expect(x(), closeTo(start, .1));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('Android phone aligns all filter centers', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(411, 900);
    tester.view.padding = const FakeViewPadding(top: 36);
    tester.view.viewPadding = tester.view.padding;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    await tester.pumpAndSettle();
    final chip = find.byKey(const ValueKey('filter-selection')).first;
    ButtonStyle headerStyle(String label) => tester
        .widget<IconButton>(
          find.byWidgetPredicate((w) => w is IconButton && w.tooltip == label),
        )
        .style!;
    final messagesStyle = headerStyle('Messages options');
    final messagesY = tester.getCenter(chip).dy;
    await tester.tap(activityTab());
    await tester.pumpAndSettle();
    final updatesY = tester.getCenter(inboxTabs).dy;
    void checkInboxButtons() {
      if (!expressiveToolbar) return;
      expect(
        headerStyle('Inbox options').backgroundColor?.resolve({}),
        Colors.white,
      );
      final profile = tester.widget<Material>(
        find.descendant(
          of: find.byTooltip('Your profile').hitTestable(),
          matching: find.byWidgetPredicate(
            (w) => w is Material && w.shape is CircleBorder,
          ),
        ),
      );
      expect(profile.color, Colors.white);
      expect((profile.shape! as CircleBorder).side, BorderSide.none);
    }

    checkInboxButtons();
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    if (expressiveToolbar) {
      final options = headerStyle('Inbox options');
      expect(
        messagesStyle.backgroundColor?.resolve({}),
        const Color(0xfff5f5f6),
      );
      checkInboxButtons();
      expect(
        options.foregroundColor?.resolve({}),
        messagesStyle.foregroundColor?.resolve({}),
      );
    }
    final activityY = tester.getCenter(inboxTabs).dy;
    await tester.tap(
      find.descendant(
        of: find.byType(MessagesNavigationBar),
        matching: find.bySemanticsLabel('Search'),
      ),
    );
    await tester.pumpAndSettle();
    if (expressiveToolbar) {
      final searchField = find.byType(BuzzSearchField);
      final field = tester.widget<BuzzSearchField>(searchField);
      expect(field.surfaceColor, const Color(0xfff5f5f6));
      expect(tester.getSize(searchField).height, 56);
      final decoration =
          tester
                  .widget<DecoratedBox>(
                    find
                        .descendant(
                          of: searchField,
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;
      expect(decoration.borderRadius, BorderRadius.circular(28));
    }
    expect([
      updatesY,
      activityY,
      tester.getCenter(chip).dy,
    ], everyElement(closeTo(messagesY, .01)));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Phone tabs stay centered with Compose as filters scroll', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final width in [320.0, 390.0, 411.0]) {
      tester.view.physicalSize = Size(width, 844);
      await pumpMessages(tester, await buildHome(longSolo: true));
      await tester.pumpAndSettle();
      final bar = tester.getRect(find.byType(MessagesNavigationBar));
      final compose = tester.getRect(
        find.byKey(const ValueKey('home-bottom-new')),
      );
      expect((bar.left + compose.right) / 2, closeTo(width / 2, .01));
      if (!expressiveToolbar) expect(bar.width, lessThanOrEqualTo(200));
      if (expressiveToolbar) {
        expect(
          compose.right - bar.left,
          closeTo(collapsedComposerWidth(width), .01),
        );
        expect(bar.height, 56);
        final tabs = find.byType(MessagesNavigationBar);
        final pill = find
            .descendant(
              of: find.descendant(
                of: tabs,
                matching: find.byType(AnimatedAlign),
              ),
              matching: find.byType(DecoratedBox),
            )
            .first;
        final highlight = tester.getRect(pill);
        expect(highlight.width, closeTo((bar.width - 8) / 3 - 8, .01));
        expect(highlight.height, 40);
        expect(highlight.top - bar.top, 8);
        expect(bar.bottom - highlight.bottom, 8);
        expect(
          tester.getCenter(pill).dx - tester.getCenter(activityTab()).dx,
          closeTo((bar.width - 8) / 3, .01),
        );
        expect(compose.size, Size.square(bar.height));
        expect(compose.top, bar.top);
        expect(compose.bottom, bar.bottom);
        expect(compose.left - bar.right, 8);
        expect(compose.center.dy, bar.center.dy);
      }
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView).first)
          .controller!;
      for (final offset in [0.0, 40.0, 180.0]) {
        scroll.jumpTo(offset);
        await tester.pumpAndSettle();
        expect(activityTab().hitTestable(), findsOneWidget);
        expect(find.byType(FrostedCollapsingTitle), findsNothing);
      }
    }
    await tester.tap(activityTab());
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    expect(find.byType(ActivityPage), findsOneWidget);
  });

  testWidgets('Phone navigation offers Search instead of Agents', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpMessages(tester, await buildHome());
    final bar = find.byType(MessagesNavigationBar);
    expect(
      find.descendant(of: bar, matching: find.bySemanticsLabel('Search')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: bar, matching: find.bySemanticsLabel('Agents')),
      findsNothing,
    );
    expect(find.byTooltip('Search'), findsNothing);
  });

  void checkMessagesHeading() {
    final headings = find.semantics.byPredicate(
      (node) => node.label == 'Messages' && node.flagsCollection.isHeader,
    );
    expect(headings, findsOne);
    final heading = headings.evaluate().single;
    expect(heading.headingLevel, 1);
    expect(heading.flagsCollection.namesRoute, isTrue);
  }

  testWidgets(
    'Phone Messages keeps controls clear at large text sizes and narrow widths',
    (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      for (final width in [260.0, 320.0, 360.0]) {
        tester.view.physicalSize = Size(width, 700);
        await pumpMessages(
          tester,
          await buildHome(
            longSolo: true,
            textScaler: const _NonlinearTextScaler(1.8),
            overrides: [
              meGroupsProvider.overrideWith(
                (ref) => Stream.value(
                  const MeGroups(
                    groups: [
                      {'id': 'project', 'name': 'Project'},
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        final scroll = tester
            .widget<CustomScrollView>(find.byType(CustomScrollView).first)
            .controller!;
        // On phones the filters scroll with the list. Preserve their
        // horizontal position as the row moves offscreen and returns.
        ScrollableState filters() =>
            Scrollable.of(tester.element(find.text('Workspace')));
        final row = filters();
        row.position.jumpTo(row.position.maxScrollExtent);
        await tester.pumpAndSettle();
        final offset = row.position.pixels;
        if (width == 320) expect(offset, greaterThan(0));
        for (final depth in [0.0, 60.0, 180.0, 0.0]) {
          scroll.jumpTo(depth);
          await tester.pumpAndSettle();
          checkMessagesHeading();
          if (depth == 0) {
            expect(filters(), same(row));
            expect(row.position.pixels, offset);
          }
          expect(
            find.descendant(
              of: find.byType(FrostedAppBar),
              matching: find.text('Messages'),
            ),
            findsNothing,
          );
          expect(
            tester
                .getRect(find.byTooltip('Community menu').hitTestable())
                .right,
            lessThan(
              tester
                  .getRect(find.byTooltip('Messages options').hitTestable())
                  .left,
            ),
          );
        }
      }
    },
  );

  testWidgets(
    'Android Messages omits the title on phones and beside a conversation',
    (tester) async {
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.view.devicePixelRatio = 1;
      for (final scenario in [
        (size: const Size(1024, 768), scale: 1.0),
        (size: const Size(1024, 768), scale: 2.0),
        (size: const Size(402, 874), scale: 1.0),
      ]) {
        tester.view.physicalSize = scenario.size;
        tester.platformDispatcher.textScaleFactorTestValue = scenario.scale;
        await pumpMessages(tester, await buildHome(longSolo: true));
        checkMessagesHeading();
        final scroll = tester
            .widget<CustomScrollView>(find.byType(CustomScrollView).first)
            .controller!;
        for (final depth in [0.0, 180.0]) {
          scroll.jumpTo(depth.clamp(0, scroll.position.maxScrollExtent));
          await tester.pumpAndSettle();
          checkMessagesHeading();
          expect(
            find.descendant(
              of: find.byType(FrostedAppBar),
              matching: find.text('Messages'),
            ),
            findsNothing,
            reason: '$scenario at $depth',
          );
          expect(
            find.byTooltip('Messages options').hitTestable(),
            findsOneWidget,
          );
        }
      }
    },
  );

  testWidgets(
    'Android Inbox dot scales around a fixed center through a reversal',
    (tester) async {
      tester.view.physicalSize = const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpMessages(tester, await buildHome(inboxUnread: true));
      await tester.pumpAndSettle();
      final dot = find.byKey(const ValueKey('inbox-tab-dot'));
      final messages = find.descendant(
        of: find.byType(MessagesNavigationBar),
        matching: find.bySemanticsLabel('Messages'),
      );
      final anchor = tester.getCenter(activityTab()) + const Offset(8, -8);
      double diameter() {
        final box = tester.renderObject<RenderBox>(dot);
        final center = box.localToGlobal(box.size.center(Offset.zero));
        expect((center - anchor).distance, lessThan(.01));
        return (box.localToGlobal(Offset(box.size.width, 0)) -
                box.localToGlobal(Offset.zero))
            .distance;
      }

      expect(diameter(), closeTo(8, .01));
      await tester.tap(activityTab());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final shrinking = diameter();
      expect(shrinking, inExclusiveRange(0, 8));
      await tester.tap(messages);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(diameter(), inExclusiveRange(shrinking, 8));
      await tester.pumpAndSettle();
      expect(diameter(), closeTo(8, .01));
      await tester.tap(activityTab());
      await tester.pumpAndSettle();
      expect(dot, findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('Activity marks unread inbox items on the phone tab and rail', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final unread in [false, true, false]) {
      await pumpMessages(tester, await buildHome(inboxUnread: unread));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(MessagesNavigationBar),
          matching: find.bySemanticsLabel(
            unread ? 'Activity, unread items' : 'Activity',
          ),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(MessagesNavigationBar),
          matching: find.byType(Badge),
        ),
        unread ? findsOneWidget : findsNothing,
      );
    }

    // The Duo rail has Activity as a tab, with no second bell, and its native
    // tab carries the unread state.
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(466, 678);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    for (final unread in [false, true, false]) {
      await pumpMessages(tester, await buildHome(inboxUnread: unread));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Activity'), findsNothing);
      expect(find.byTooltip('Activity, unread items'), findsNothing);
      expect(homeTabsParams?['vertical'], isTrue);
      expect(homeTabsParams?['activityUnread'], unread);
    }
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'iOS native Activity filters use the navigation agent mark and restore both choices',
    (tester) async {
      const channel = MethodChannel('buzz/activity_filters');
      final messenger = tester.binding.defaultBinaryMessenger;
      final requests = <Map>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        requests.add(call.arguments as Map);
        return {'type': 'mention', 'sender': 'Agents', 'view': 'chronological'};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('activity-filter-chevron')));
      await tester.pumpAndSettle();
      final colors = utilitySheetThemeData(
        Theme.of(
          tester.element(find.byKey(const ValueKey('activity-filter-chevron'))),
        ),
      ).colorScheme;
      expect(requests.single['pageBackgroundArgb'], colors.surface.toARGB32());
      expect(
        requests.single['containerBackgroundArgb'],
        colors.surfaceContainerHighest.toARGB32(),
      );
      final rows = [
        ...requests.single['types'] as List,
        ...requests.single['senders'] as List,
      ];
      expect((requests.single['types'] as List).map((row) => row['label']), [
        'All',
        'Threads',
        'Mentions',
        'DMs',
        'Reminders',
        'Drafts',
      ]);
      expect(
        rows.singleWhere((row) => row['label'] == 'Threads')['icon'],
        'thread-spool',
      );
      expect(rows.every((row) => (row['icon'] as String).isNotEmpty), isTrue);
      expect(
        rows.singleWhere((row) => row['label'] == 'Agents')['icon'],
        'agent',
      );
      pressNativeNavigationControl(tester, 'Inbox options');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Activity filters'));
      await tester.pumpAndSettle();
      expect(requests, hasLength(2));
      expect(requests.last['type'], 'mention');
      expect(requests.last['sender'], 'Agents');
      expect(requests.first['view'], 'unreadFirst');
      expect(requests.last['view'], 'chronological');
      expect(requests.last.containsKey('unreadOnly'), isFalse);
      expect(
        (requests.first['views'] as List).map(
          (row) => (row['label'], row['icon']),
        ),
        [('Chronological', 'history'), ('Unread first', 'mail')],
      );
      expect(find.text('Mentions · Agents'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'Android opens filters immediately and keeps Close left of Apply',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Inbox options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Activity filters'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final sort = find.byKey(const ValueKey('activity-choice-Chronological'));
      expect(sort, findsOneWidget);
      await tester.pumpAndSettle();
      final close = find.byTooltip('Close sheet');
      final apply = find.byTooltip('Apply filters');
      final position = tester.getCenter(close);
      expect(position.dx, lessThan(195));
      expect(apply, findsNothing);
      await tester.tap(sort);
      await tester.pumpAndSettle();
      expect(tester.getCenter(close), position);
      expect(tester.getCenter(apply).dx, greaterThan(195));
      await tester.tap(apply);
      await tester.pumpAndSettle();
      expect(sort, findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('Activity title rolls both ways and respects Reduce Motion', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/activity_filters');
    final messenger = tester.binding.defaultBinaryMessenger;
    var type = 'dm';
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {'type': type, 'sender': 'Anyone', 'view': 'unreadFirst'},
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    final arrow = find.byKey(const ValueKey('activity-filter-chevron'));
    Finder title(String text) =>
        find.descendant(of: inboxTabs, matching: find.text(text));
    for (final forward in [true, false]) {
      type = forward ? 'dm' : 'all';
      final next = forward ? 'DMs' : 'All Activity';
      final previous = forward ? 'All Activity' : 'DMs';
      final start = tester.getCenter(arrow).dx;
      await tester.tap(arrow);
      await tester.pump();
      // The feed lays out first. The ticker starts on the following frame.
      expect(tester.getCenter(arrow).dx, start);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 160));
      final middle = tester.getCenter(arrow).dx;
      expect(title(previous), findsOneWidget);
      final hidden = find.byType(CatchUpPage, skipOffstage: false);
      Finder hiddenTitle(String label) => find.descendant(
        of: hidden,
        matching: find.text(label, skipOffstage: false),
        skipOffstage: false,
      );
      expect(hiddenTitle(previous), findsNothing);
      expect(hiddenTitle(next), findsOneWidget);
      final line = find
          .ancestor(
            of: title(next),
            matching: find.byType(FractionalTranslation),
          )
          .first;
      expect(
        tester.widget<FractionalTranslation>(line).translation.dy,
        forward ? greaterThan(0) : lessThan(0),
      );
      await tester.pumpAndSettle();
      final end = tester.getCenter(arrow).dx;
      expect(
        middle,
        inExclusiveRange(start < end ? start : end, start < end ? end : start),
      );
      expect(title(previous), findsNothing);
    }
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    type = 'dm';
    await tester.tap(arrow);
    await tester.pump();
    await tester.pump();
    expect(title('DMs'), findsOneWidget);
    expect(title('All Activity'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  void useFallbackFilters(WidgetTester tester) {
    const channel = MethodChannel('buzz/activity_filters');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'unavailable'),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  testWidgets('Folded Duo keeps Activity filters beside either rail', (
    tester,
  ) async {
    const channel = MethodChannel('buzz/activity_filters');
    final messenger = tester.binding.defaultBinaryMessenger;
    var presentations = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'present');
      presentations++;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(466, 678);
    addTearDown(tester.view.reset);
    void rail(bool left, {bool consumed = false}) {
      tester.view.viewPadding = left
          ? const FakeViewPadding(left: 76)
          : const FakeViewPadding(right: 76);
      tester.view.padding = consumed
          ? const FakeViewPadding()
          : tester.view.viewPadding;
    }

    rail(false);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    for (final left in [true, false]) {
      rail(left, consumed: true);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('activity-filter-chevron')));
      await tester.pumpAndSettle();
      expect(presentations, left ? 1 : 2);
      expect(find.text('What to show'), findsNothing);
    }
    // Only engines without the UIKit presenter use the shared fallback.
    useFallbackFilters(tester);
    await tester.tap(find.byKey(const ValueKey('activity-filter-chevron')));
    await tester.pumpAndSettle();
    final close = find.byKey(
      const ValueKey('duo-toolbar-Close Activity filters'),
    );
    final apply = find.byKey(const ValueKey('duo-toolbar-Apply filters'));
    final sort = find.byKey(const ValueKey('activity-choice-Chronological'));
    expect(apply, findsNothing);
    await tester.tap(sort);
    await tester.pumpAndSettle();
    expect(apply, findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('activity-choice-Unread first')),
    );
    await tester.pumpAndSettle();
    expect(apply, findsNothing);
    await tester.tap(sort);
    await tester.pumpAndSettle();
    for (final (left, consumed) in [
      (false, false),
      (false, true),
      (true, true),
      (true, false),
    ]) {
      rail(left, consumed: consumed);
      await tester.pumpAndSettle();
      expect(
        tester.getCenter(close).dx,
        left ? lessThan(76) : greaterThan(390),
      );
      expect(tester.getCenter(apply).dx, tester.getCenter(close).dx);
      expect(
        tester.getCenter(apply).dy,
        greaterThan(tester.getCenter(close).dy),
      );
      expect(tester.getRect(sort).left, greaterThanOrEqualTo(left ? 76 : 0));
      expect(tester.getRect(sort).right, lessThanOrEqualTo(left ? 466 : 390));
    }
    final header = find.text('Activity filters');
    expect(tester.getCenter(header).dy, inInclusiveRange(220, 290));
    await tester.drag(sort, const Offset(0, -170));
    await tester.pumpAndSettle();
    expect(tester.getCenter(header).dy, lessThan(80));
    await tester.dragFrom(tester.getCenter(header), const Offset(0, 180));
    await tester.pumpAndSettle();
    expect(tester.getCenter(header).dy, inInclusiveRange(220, 290));
    await tester.dragFrom(tester.getCenter(header), const Offset(0, -170));
    await tester.pumpAndSettle();
    expect(tester.getCenter(header).dy, lessThan(80));
    await tester.tap(sort);
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(sort).trailing, isNotNull);
    await tester.tap(find.byKey(const ValueKey('activity-choice-Mentions')));
    await tester.pumpAndSettle();
    Finder title(String name) =>
        find.descendant(of: inboxTabs, matching: find.text(name));
    expect(title('All Activity'), findsOneWidget);
    tester
        .widget<IosNavigationBar>(
          find.descendant(of: apply, matching: find.byType(IosNavigationBar)),
        )
        .leading!
        .onPressed!();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(title('All Activity'), findsOneWidget);
    expect(title('Mentions'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('activity-filter-chevron')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('activity-choice-All')));
    await tester.pumpAndSettle();
    tester
        .widget<IosNavigationBar>(
          find.descendant(of: close, matching: find.byType(IosNavigationBar)),
        )
        .leading!
        .onPressed!();
    await tester.pumpAndSettle();
    expect(title('Mentions'), findsOneWidget);
    expect(sort, findsNothing);
    await tester.tap(find.byKey(const ValueKey('activity-filter-chevron')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('activity-choice-All')));
    await tester.pumpAndSettle();
    await tester.dragFrom(tester.getCenter(header), const Offset(0, 190));
    await tester.pumpAndSettle();
    expect(header, findsNothing);
    expect(title('Mentions'), findsOneWidget);
    expect(find.byType(ActivityPage), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Inbox chevron and ellipsis share type and sender selections', (
    tester,
  ) async {
    useFallbackFilters(tester);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Activity'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('activity-filters')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('activity-filter-chevron')));
    await tester.pumpAndSettle();
    Finder choice(String label) =>
        find.byKey(ValueKey('activity-choice-$label'));
    expect(
      find.descendant(
        of: choice('Chronological'),
        matching: find.byIcon(BuzzIcons.history),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: choice('Unread first'),
        matching: find.byIcon(BuzzIcons.mail),
      ),
      findsOneWidget,
    );
    expect(find.byTooltip('Apply filters'), findsNothing);
    for (final label in ['Chronological', 'Mentions', 'Agents']) {
      await tester.ensureVisible(choice(label));
      await tester.pumpAndSettle();
      await tester.tap(choice(label));
      await tester.pumpAndSettle();
    }
    expect(find.text('Unread only'), findsNothing);
    await tester.tap(find.byTooltip('Apply filters'));
    await tester.pumpAndSettle();
    expect(find.text('Mentions · Agents'), findsOneWidget);
    pressNativeNavigationControl(tester, 'Inbox options');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Activity filters'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Apply filters'), findsNothing);
    for (final label in ['Chronological', 'Mentions', 'Agents']) {
      expect(tester.widget<ListTile>(choice(label)).trailing, isNotNull);
    }
    await tester.ensureVisible(choice('Drafts'));
    await tester.pumpAndSettle();
    await tester.tap(choice('Drafts'));
    await tester.pumpAndSettle();
    expect(choice('Anyone'), findsNothing);
    await tester.tap(find.byTooltip('Apply filters'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: inboxTabs, matching: find.text('Drafts')),
      findsOneWidget,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  void checkToolbarOrder(WidgetTester tester, Finder content) {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    SemanticsNode container(Finder child) => tester.getSemantics(
      find
          .ancestor(
            of: child,
            matching: find.byWidgetPredicate(
              (w) => w is Semantics && w.properties.sortKey is OrdinalSortKey,
            ),
          )
          .first,
    );
    final toolbar = container(
      find.byKey(const ValueKey('inbox-toolbar-overlay')),
    );
    final body = container(content);
    expect(toolbar.parent, same(body.parent));
    final order = toolbar.parent!.debugListChildrenInOrder(
      DebugSemanticsDumpOrder.traversalOrder,
    );
    expect(order.indexOf(toolbar), lessThan(order.indexOf(body)));
  }

  testWidgets(
    'Updates rolls the changing digit up and down without moving the dot',
    (tester) async {
      tester.view.physicalSize = const Size(420, 912);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final count = ValueNotifier(12);
      addTearDown(count.dispose);
      await tester.pumpWidget(
        await buildHome(
          overrides: [
            catchUpCountProvider.overrideWith((ref) {
              count.addListener(ref.invalidateSelf);
              ref.onDispose(() => count.removeListener(ref.invalidateSelf));
              return count.value;
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      for (final next in [13, 12, 9, 10]) {
        count.value = next;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        final digit = find
            .descendant(
              of: inboxTabs,
              matching: find.text((next % 10).toString()),
            )
            .first;
        final incoming = find
            .ancestor(of: digit, matching: find.byType(FractionalTranslation))
            .first;
        expect(
          tester.widget<FractionalTranslation>(incoming).translation.dy,
          next == 13 || next == 10 ? greaterThan(0) : lessThan(0),
        );
        await tester.pumpAndSettle();
        expect(find.text('· $next'), findsOneWidget);
      }
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      count.value = 8;
      await tester.pumpAndSettle();
      expect(find.text('· 8'), findsNothing);
      await tester.tap(find.text('Updates'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 380));
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.descendant(of: inboxTabs, matching: find.text('8')),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      expect(find.text('· 8'), findsOneWidget);
      final navigator = Navigator.of(tester.element(find.text('Updates')));
      navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
      await tester.pumpAndSettle();
      count.value = 7;
      await tester.pumpAndSettle();
      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.descendant(of: inboxTabs, matching: find.text('7')),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
      expect(find.text('· 7'), findsOneWidget);

      // The final count fades as the underline and adjacent tab move in.
      double activityLeft() => tester.getTopLeft(find.text('All Activity')).dx;
      final start = activityLeft();
      final oldCount = find.bySemanticsLabel(RegExp('7 unread'));
      expect(oldCount, findsOneWidget);
      count.value = 0;
      await tester.pump();
      expect(oldCount, findsNothing);
      await tester.pump(const Duration(milliseconds: 80));
      expect(activityLeft(), closeTo(start, .1));
      await tester.pump(const Duration(milliseconds: 100));
      final mid = activityLeft();
      expect(mid, lessThan(start));
      expect(find.text('· 7'), findsOneWidget);
      expect(oldCount, findsNothing);
      await tester.pump(const Duration(milliseconds: 210));
      expect(activityLeft(), lessThan(mid));
      expect(find.text('· 7'), findsNothing);
      expect(find.text('· 0'), findsNothing);
    },
  );

  testWidgets(
    'Updates card owns left swipes while the header still pages',
    (tester) async {
      await tester.runAsync(
        () => (FontLoader(
          'Inter',
        )..addFont(rootBundle.load('assets/fonts/InterVariable.ttf'))).load(),
      );
      tester.view.physicalSize = const Size(420, 912);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome(overrides: summaryCard()));
      await tester.pumpAndSettle();
      final card = find
          .descendant(
            of: find.byKey(const ValueKey('summary-swipe')),
            matching: find.byType(Card),
          )
          .first;
      final suffix = find.text('· 1');
      expect(suffix, findsOneWidget);
      final activityPosition = tester.getTopLeft(find.text('All Activity'));
      expect(find.text('You have'), findsNothing);
      expect(
        tester.getTopLeft(card).dy -
            tester
                .getBottomLeft(find.byKey(const ValueKey('inbox-tab-divider')))
                .dy,
        12,
      );
      checkToolbarOrder(tester, card);
      expect(
        find.descendant(
          of: card,
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.headingLevel == 3,
          ),
        ),
        findsOneWidget,
      );
      final start = tester.getCenter(card);
      final drag = await tester.startGesture(start);
      for (int i = 0; i < 6; i++) {
        await drag.moveBy(const Offset(-5, 0));
      }
      await drag.moveBy(const Offset(-120, 0));
      await tester.pump();
      expect(tester.getCenter(card).dx, lessThan(start.dx - 80));
      expect(tester.getTopLeft(find.byType(CatchUpPage)).dx, 0);
      await drag.cancel();
      await tester.pumpAndSettle();
      await tester.dragFrom(
        tester.getCenter(find.text('All Activity')),
        const Offset(-270, 0),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);
      expect(suffix, findsNothing);
      expect(
        tester.getTopLeft(find.text('All Activity')).dx -
            tester.getTopRight(find.text('Updates')).dx,
        closeTo(Grid.sm, .1),
      );
      await tester.tap(
        find.descendant(of: inboxTabs, matching: find.text('Updates')),
      );
      await tester.pumpAndSettle();
      expect(suffix, findsOneWidget);
      expect(tester.getTopLeft(find.text('All Activity')), activityPosition);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  testWidgets(
    'Activity row owns horizontal drags while titles switch tabs',
    (tester) async {
      tester.view.physicalSize = const Size(420, 912);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      ProviderScope.containerOf(
        tester.element(find.byType(HomePage)),
      ).read(activityProvider.notifier).state = AsyncData(
        HomeFeedResponse(
          mentions: [
            FeedItem(
              id: 'swipe',
              kind: 9,
              pubkey: 'f' * 64,
              content: 'Swipe this row',
              createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              channelId: 'channel',
              channelName: 'General',
              tags: const [],
              category: 'mention',
            ),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
      );
      await tester.pumpAndSettle();
      final heading = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key as ValueKey<String>).value.startsWith('activity-section-'),
      );
      expect(
        tester.getTopLeft(heading.first).dy -
            tester.getBottomLeft(inboxTabs).dy,
        defaultTargetPlatform == TargetPlatform.iOS ? 30 : 24,
      );
      final row = find.byKey(const ValueKey('inbox-row-swipe'));
      if (expressiveToolbar) {
        final colors = Theme.of(tester.element(row)).colorScheme;
        expect(
          Scaffold.of(tester.element(row)).widget.backgroundColor,
          colors.surfaceContainerHighest,
        );
        expect(
          tester
              .widget<InboxReadSwipe>(
                find.ancestor(of: row, matching: find.byType(InboxReadSwipe)),
              )
              .segmentColor,
          colors.surface,
        );
        expect(SegmentAvatarSurface.of(tester.element(row)), isNull);
      }
      checkToolbarOrder(tester, row);
      final drag = await tester.startGesture(tester.getCenter(row));
      for (int i = 0; i < 6; i++) {
        await drag.moveBy(const Offset(-5, 0));
      }
      await drag.moveBy(const Offset(-120, 0));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('inbox-swipe-background-swipe')),
        findsOneWidget,
      );
      expect(tester.getTopLeft(find.byType(ActivityPage)).dx, 0);
      await drag.cancel();
      await tester.pumpAndSettle();
      await tester.dragFrom(
        tester.getCenter(
          find.descendant(of: inboxTabs, matching: find.text('Updates')),
        ),
        const Offset(275, 0),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CatchUpPage), findsOneWidget);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  for (final (size, dark) in [
    (const Size(466, 678), false),
    (const Size(951, 669), false),
    (const Size(951, 669), true),
  ]) {
    testWidgets('Duo slides Inbox beside Activity at $size (dark $dark)', (
      tester,
    ) async {
      await loadInboxFont(tester);
      tester.view.physicalSize = size;
      tester.view.viewPadding = const FakeViewPadding(right: 76);
      tester.view.padding = tester.view.viewPadding;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final screen = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: screen,
          child: await buildHome(dark: dark),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      ProviderScope.containerOf(
        tester.element(find.byType(HomePage)),
      ).read(activityProvider.notifier).state = AsyncData(
        HomeFeedResponse(
          mentions: [
            FeedItem(
              id: 'swipe',
              kind: 9,
              pubkey: 'f' * 64,
              content: 'Swipe this row',
              createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              channelId: 'channel',
              channelName: 'General',
              tags: const [],
              category: 'mention',
            ),
          ],
          needsAction: const [],
          activity: const [],
          agentActivity: const [],
        ),
      );
      await tester.pumpAndSettle();
      final heading = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key as ValueKey<String>).value.startsWith('activity-section-'),
      );
      expect(
        tester.getTopLeft(heading.first).dy -
            tester.getBottomLeft(inboxTabs).dy,
        closeTo(30, .01),
      );
      final row = find.byKey(const ValueKey('inbox-row-swipe'));
      final wide = size.width == 951;
      final detail = find.text('Activity detail');
      if (!wide) {
        tester.view.physicalSize = const Size(951, 669);
        tester.view.viewPadding = const FakeViewPadding(left: 76);
        tester.view.padding = tester.view.viewPadding;
        await tester.pump();
        expect(tester.getSize(row).width, 375);
        expect(tester.takeException(), isNull);
        await tester.pumpAndSettle();
        tester.view.physicalSize = size;
        tester.view.viewPadding = const FakeViewPadding(right: 76);
        tester.view.padding = tester.view.viewPadding;
        await tester.pumpAndSettle();
      }
      if (wide) {
        final paint = find.byKey(const ValueKey('activity-selection-swipe'));
        Color? chipFill() {
          final chip = tester.widget<Container>(
            find.byKey(const ValueKey('activity-destination-swipe')),
          );
          return (chip.decoration! as BoxDecoration).color;
        }

        final restingChip = chipFill();
        expect(paint, findsNothing);
        activityPane(
          tester,
        ).open('swipe', (_) => const Scaffold(body: Text('Activity detail')));
        await tester.pumpAndSettle();
        final bounds = tester.getRect(row);
        expect(
          tester.getRect(paint),
          Rect.fromLTRB(
            bounds.left + 4,
            bounds.top,
            bounds.right - 4,
            bounds.bottom,
          ),
        );
        final ink =
            tester.widget<DecoratedBox>(paint).decoration as BoxDecoration;
        expect(
          ink.color,
          dark ? const Color(0xFF101010) : const Color(0xFFF5F5F6),
        );
        expect(chipFill(), dark ? restingChip : const Color(0xFFE8E8E8));
        expect(chipFill(), isNot(ink.color));
        final marker = find.byKey(const ValueKey('activity-marker-swipe'));
        expect(marker, findsNothing);
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(highContrast: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await tester.pumpAndSettle();
        expect(marker, findsNothing);
        final label = tester.widget<Text>(
          find.descendant(
            of: find.byKey(const ValueKey('activity-destination-swipe')),
            matching: find.byType(Text),
          ),
        );
        expect(
          profileContrast(chipFill()!, ink.color!),
          greaterThanOrEqualTo(3),
        );
        expect(
          profileContrast(label.style!.color!, chipFill()!),
          greaterThanOrEqualTo(4.5),
        );
        expect(ink.border, isNull);
        expect(ink.borderRadius, isNotNull);
        activityPane(
          tester,
        ).open('other', (_) => const Scaffold(body: Text('Activity detail')));
        await tester.pumpAndSettle();
        expect(paint, findsNothing);
        expect(chipFill(), restingChip);
        await tester.pumpAndSettle();
        await tester.dragFrom(const Offset(520, 350), const Offset(270, 0));
        await tester.pumpAndSettle();
        expect(detail, findsOneWidget);
        expect(find.byType(CatchUpPage), findsNothing);
      }
      final drag = await tester.startGesture(
        wide
            ? tester.getRect(row).centerRight - const Offset(6, 0)
            : tester.getCenter(row),
      );
      await drag.moveBy(const Offset(-30, 0));
      await drag.moveBy(const Offset(-120, 0));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('inbox-swipe-background-swipe')),
        findsOneWidget,
      );
      expect(find.text('Mark read'), findsOneWidget);
      expect(tester.getTopLeft(find.byType(ActivityPage)).dx, 0);
      await drag.cancel();
      await tester.pumpAndSettle();
      final summary = tester.getCenter(find.text('Updates'));
      final tabs = tester.getRect(inboxTabs);
      final chat = wide ? tester.getRect(detail) : null;
      final slide = await tester.startGesture(summary);
      await slide.moveBy(const Offset(105, 0));
      await tester.pump();
      expect(
        tester.getTopLeft(find.byType(ActivityPage)).dx,
        closeTo(105, .01),
      );
      if (wide) expect(tester.getRect(detail), chat);
      final rail = wide ? 0.0 : 76.0;
      if (!dark) {
        final theme = Theme.of(tester.element(find.byType(HomePage)));
        final expected = Color.lerp(
          utilitySurfaceThemeData(theme).scaffoldBackgroundColor,
          theme.colorScheme.surface,
          1 - 105 / (tester.getSize(find.byType(ActivityPage)).width - rail),
        );
        if (!wide) {
          await tester.pump();
          final boundary =
              screen.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final image = boundary.toImageSync();
          await tester.runAsync(() async {
            final bytes = (await image.toByteData(
              format: ui.ImageByteFormat.rawStraightRgba,
            ))!;
            image.dispose();
            // Sample the quiet margin on each side of the rail boundary.
            for (final x in [388, 392]) {
              final pixel = bytes.getUint32((320 * 466 + x) * 4);
              expect(
                pixel >> 8,
                expected!.toARGB32() & 0xffffff,
                reason: 'at x=$x',
              );
            }
          });
        }
        for (final index in [0, 1]) {
          final canvas = find.byKey(ValueKey('inbox-canvas-$index'));
          expect(
            tester.widget<ColoredBox>(canvas).color,
            index == 1 ? expected : Colors.transparent,
          );
          final scaffold = find
              .descendant(
                of: find.byType(index == 0 ? CatchUpPage : ActivityPage),
                matching: find.byType(Scaffold),
              )
              .first;
          expect(
            tester.widget<Scaffold>(scaffold).backgroundColor,
            Colors.transparent,
          );
        }
      }
      for (final rect in tester.renderObjectList<RenderBox>(inboxTabs)) {
        expect(rect.localToGlobal(Offset.zero).dx, closeTo(tabs.left, .01));
      }
      if (wide) {
        await slide.moveBy(const Offset(300, 0));
        await tester.pump();
        expect(tester.getRect(detail), chat);
        await slide.moveBy(const Offset(-270, 0));
        await tester.pump();
        expect(tester.getRect(detail), chat);
      }
      await slide.moveBy(const Offset(170, 0));
      await slide.up();
      await tester.pumpAndSettle();
      expect(find.byType(CatchUpPage), findsOneWidget);
      final width = tester.getSize(find.byType(CatchUpPage)).width;
      expect(width, wide ? 375 : size.width);
      final summaryElement = tester.element(find.byType(CatchUpPage));
      if (wide) {
        expect(detail, findsNothing);
        expect(find.text('Select a conversation'), findsOneWidget);
      }
      await tester.tap(find.text('All Activity'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      final outgoing = tester.getRect(find.byType(CatchUpPage));
      final incoming = tester.getRect(find.byType(ActivityPage));
      expect(outgoing.width, width);
      expect(outgoing.right - rail, closeTo(incoming.left, .01));
      expect(
        -outgoing.left,
        closeTo((width - rail) * Curves.easeOut.transform(.5), 1),
      );
      if (wide) expect(tester.getRect(detail), chat);
      // Start a real row gesture on the exposed part of Activity while
      // Updates is still mounted above it.
      final rowDrag = await tester.startGesture(tester.getCenter(row));
      await rowDrag.moveBy(const Offset(-30, 0));
      await rowDrag.moveBy(const Offset(-120, 0));
      await tester.pump();
      expect(find.text('Mark read'), findsOneWidget);
      await rowDrag.cancel();
      await tester.pump(const Duration(milliseconds: 110));
      expect(tester.getRect(inboxTabs), tabs);
      expect(find.byType(CatchUpPage), findsNothing);
      if (wide) {
        final interrupted = await tester.startGesture(
          tester.getCenter(find.text('Updates')),
        );
        await interrupted.moveBy(const Offset(400, 0));
        await tester.pump();
        tester.view.physicalSize = const Size(466, 678);
        await tester.pumpAndSettle();
        expect(detail, findsOneWidget);
        expect(find.byType(CatchUpPage), findsNothing);
        await interrupted.cancel();
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(tester.getRect(detail), chat);
        final hidden = find.byType(CatchUpPage, skipOffstage: false);
        expect(tester.widget<CatchUpPage>(hidden).visible, isFalse);
        await tester.tap(find.text('Updates'));
        await tester.pumpAndSettle();
        expect(tester.element(find.byType(CatchUpPage)), same(summaryElement));
        expect(find.text('Select a conversation'), findsOneWidget);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }

  testWidgets('short Inbox drags finish and taps reverse a moving page', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 912);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    final summary = tester.getCenter(find.text('Updates'));
    final activity = tester.getCenter(find.text('All Activity'));
    await tester.tapAt(activity);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(summary);
    await tester.pumpAndSettle();
    expect(find.byType(CatchUpPage), findsOneWidget);
    for (final forward in [true, false]) {
      final drag = await tester.startGesture(forward ? activity : summary);
      await drag.moveBy(Offset(forward ? -85 : 85, 0));
      await tester.pump(const Duration(milliseconds: 300));
      await drag.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      final incoming = find.byType(forward ? ActivityPage : CatchUpPage);
      expect(tester.getTopLeft(incoming).dx.abs(), inExclusiveRange(0, 335));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(incoming).dx, 0);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Opening a phone chat lets the Inbox slide finish', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Activity'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    double left() => tester.getTopLeft(find.byType(ActivityPage)).dx;
    final before = left();
    expect(before, greaterThan(0));
    openWorkingChat(tester, activityPane(tester), staged: () => false);
    await tester.pump();
    expect(left(), closeTo(before, 1));
    await tester.pump(const Duration(milliseconds: 110));
    expect(left(), closeTo(0, 1));
    await tester.pumpAndSettle();
    expect(find.text('Conversation'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Android Inbox fades the count and chevron as both feeds slide', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      await buildHome(overrides: [catchUpCountProvider.overrideWithValue(7)]),
    );
    await tester.pumpAndSettle();
    for (final label in ['All Activity', 'Updates']) {
      await tester.tap(find.text(label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      final updates = tester.getRect(find.byType(CatchUpPage));
      final activity = tester.getRect(find.byType(ActivityPage));
      expect(updates.right, closeTo(195, 1));
      expect(activity.left, closeTo(updates.right, 1));
      final arrows = find.byKey(const ValueKey('activity-filter-chevron'));
      final counts = find.text('· 7');
      expect(arrows, findsWidgets);
      expect(counts, findsWidgets);
      for (final icon in tester.widgetList<Icon>(arrows)) {
        expect(icon.color!.a, closeTo(.5, .01));
      }
      for (final count in tester.widgetList<Text>(counts)) {
        expect(count.style!.color!.a, closeTo(.5, .01));
      }
      await tester.pumpAndSettle();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Inbox taps ease out in 220 ms in both directions', (
    tester,
  ) async {
    await loadInboxFont(tester);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    final clicks = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') clicks.add(call.arguments);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    double? arrowCenter;
    for (final label in ['All Activity', 'Updates']) {
      await tester.tap(find.text(label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      expect(clicks, ['HapticFeedbackType.selectionClick']);
      clicks.clear();
      final summary = tester.getRect(find.byType(CatchUpPage));
      final activity = tester.getRect(find.byType(ActivityPage));
      final distance = label == 'All Activity' ? -summary.left : activity.left;
      expect(distance, closeTo(390 * Curves.easeOut.transform(.5), 1));
      expect(distance, greaterThan(195));
      expect(summary.right, closeTo(activity.left, 1));
      final t = label == 'All Activity' ? distance / 390 : 1 - distance / 390;
      final arrows = find.byKey(const ValueKey('activity-filter-chevron'));
      expect(arrows, findsWidgets);
      for (final arrow in tester.renderObjectList<RenderBox>(arrows)) {
        final width =
            (arrow.localToGlobal(Offset(arrow.size.width, 0)) -
                    arrow.localToGlobal(Offset.zero))
                .dx;
        expect(width, closeTo(Grid.twelve * t, .01));
        final center = arrow.localToGlobal(arrow.size.center(Offset.zero)).dx;
        arrowCenter ??= center;
        expect(center, closeTo(arrowCenter, .01));
      }
      await tester.pump(const Duration(milliseconds: 110));
      if (label == 'All Activity') {
        expect(tester.getCenter(arrows).dx, closeTo(arrowCenter!, .01));
      }
      expect(
        tester
            .getTopLeft(
              find.byType(label == 'Updates' ? CatchUpPage : ActivityPage),
            )
            .dx,
        0,
      );
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  // The tip's pause is a timer, which pumpAndSettle doesn't wait for.
  Future<void> settleTip(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
  }

  testWidgets('Inbox tip covers the full iPhone Air glass tab bar', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 3;
    tester.view.physicalSize = const Size(1260, 2736);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await settleTip(tester);
    expect(find.text('Your Inbox, your way'), findsOneWidget);
    final slot = tester.getRect(find.byType(MessagesNavigationBar));
    final host = tester.getRect(
      find.byWidgetPredicate(
        (widget) => widget is UiKitView && widget.viewType == 'buzz/home_tabs',
      ),
    );
    expect(slot.height, 56);
    expect(host.center.dy, slot.center.dy);
    expect(host.height, greaterThanOrEqualTo(62));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final tab in [MobileTab.home, MobileTab.activity]) {
    testWidgets('Inbox defers the tip beside a tablet chat on $tab', (
      tester,
    ) async {
      useTablet(tester);
      await tester.pumpWidget(await buildHome(tipSeen: false));
      MessagesNavigationBar bar() =>
          tester.widget(find.byType(MessagesNavigationBar));
      bar().selectTab(
        tab == MobileTab.home ? MobileTab.messages : MobileTab.activity,
      );
      await tester.pump();
      final pane = tab == MobileTab.home
          ? messagesPane(tester)
          : activityPane(tester);
      final chat = openWorkingChat(tester, pane, staged: () => false);
      await tester.pumpAndSettle();
      if (tab == MobileTab.home) bar().selectTab(tab);
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(find.text('Conversation'), findsOneWidget);
      expect(find.text('Your Inbox, your way'), findsNothing);
      expect(prefs.containsKey('inbox.optionsTip.v2'), isFalse);
      var focused = false;
      addTearDown(
        registerShortcutComposer(chat.context(), () => focused = true),
      );
      await pressModShortcut(tester, LogicalKeyboardKey.keyL);
      await tester.pumpAndSettle();
      expect(focused, isTrue);
      await tester.binding.handlePopRoute();
      await settleTip(tester);
      expect(pane.selectedId, isNull);
      expect(bar().selectedTab, tab);
      expect(prefs.containsKey('inbox.optionsTip.v2'), isTrue);
      expect(find.text('Your Inbox, your way'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  void fillActivity(WidgetTester tester) {
    ProviderScope.containerOf(
      tester.element(find.byType(HomePage)),
    ).read(activityProvider.notifier).state = AsyncData(
      HomeFeedResponse(
        mentions: [
          for (var i = 0; i < 30; i++)
            FeedItem(
              id: 'item-$i',
              kind: 9,
              pubkey: 'f' * 64,
              content: 'Row $i',
              createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 - i,
              channelId: 'channel',
              channelName: 'General',
              tags: const [],
              category: 'mention',
            ),
        ],
        activity: [],
        agentActivity: [],
        needsAction: [],
      ),
    );
  }

  testWidgets(
    'Inbox waits for a toolbar drag before locating options',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
        top: 40,
      );
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome(tipSeen: false));
      await tester.pump();
      await tester.tap(find.text('All Activity'));
      await tester.pump();
      fillActivity(tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 320));
      final prefs = await SharedPreferences.getInstance();
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final scroll = tester
            .widget<CustomScrollView>(
              find.descendant(
                of: find.byType(ActivityPage),
                matching: find.byType(CustomScrollView),
              ),
            )
            .controller!;
        await tester.flingFrom(
          const Offset(185, 500),
          const Offset(0, -250),
          2500,
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
        expect(scroll.position.isScrollingNotifier.value, isTrue);
        expect(find.text('Your Inbox, your way'), findsNothing);
        final offset = scroll.offset;
        expect(offset, greaterThan(250));
        await tester.tapAt(const Offset(185, 500));
        await tester.pump(const Duration(milliseconds: 100));
        expect(scroll.offset, closeTo(offset, .1));
        expect(find.text('Your Inbox, your way'), findsNothing);
        await settleTip(tester);
        expect(find.text('Your Inbox, your way'), findsOneWidget);
        return;
      }
      final drag = await tester.startGesture(const Offset(185, 500));
      await tester.pump(const Duration(milliseconds: 150));
      expect(prefs.containsKey('inbox.optionsTip.v2'), isFalse);
      await drag.moveBy(const Offset(0, -20));
      await drag.moveBy(const Offset(0, -38));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Your Inbox, your way'), findsNothing);
      expect(prefs.containsKey('inbox.optionsTip.v2'), isFalse);
      await drag.up();
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byTooltip('Inbox options')).dy,
        inExclusiveRange(0, 40),
      );
      expect(find.text('Your Inbox, your way'), findsNothing);
      expect(prefs.containsKey('inbox.optionsTip.v2'), isFalse);
      final back = await tester.startGesture(const Offset(185, 500));
      await back.moveBy(const Offset(0, 20));
      await back.moveBy(const Offset(0, 180));
      await tester.pump(const Duration(milliseconds: 200));
      await back.up();
      await settleTip(tester);
      expect(find.text('Your Inbox, your way'), findsOneWidget);
      expect(
        tester.getCenter(find.byKey(const ValueKey('inbox-tip-target'))),
        tester.getCenter(find.byTooltip('Inbox options')),
      );
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets('Inbox waits for the last held pointer to cancel', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    final first = await tester.startGesture(const Offset(180, 500));
    final second = await tester.startGesture(const Offset(200, 500));
    await first.cancel();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('Your Inbox, your way'), findsNothing);
    await second.cancel();
    await settleTip(tester);
    expect(find.text('Your Inbox, your way'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Inbox tip fades in over Updates', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await tester.pump();
    double opacity() => tester
        .widget<FadeTransition>(find.byKey(const ValueKey('inbox-tip-fade')))
        .opacity
        .value;
    expect(find.text('Updates'), findsOneWidget);
    expect(find.byKey(const ValueKey('inbox-tip-fade')), findsNothing);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(opacity(), closeTo(.5, .01));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('inbox.optionsTip.v2'), isFalse);
    tester.view.physicalSize = const Size(844, 390);
    await tester.pump();
    await tester.pump();
    expect(find.text('Your Inbox, your way'), findsNothing);
    await settleTip(tester);
    expect(opacity(), 1);
    expect(prefs.getBool('inbox.optionsTip.v2'), isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Inbox tip resize mid-fade stops the fade', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Your Inbox, your way'), findsOneWidget);
    tester.view.physicalSize = const Size(390, 800);
    await tester.pump();
    await tester.pump();
    expect(find.text('Your Inbox, your way'), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.transientCallbackCount, 0);
    await settleTip(tester);
    expect(find.text('Your Inbox, your way'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Inbox accepts All Activity before the fade', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await tester.pump();
    final prefs = await SharedPreferences.getInstance();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(microseconds: 8333));
    await tester.tap(find.text('All Activity'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(prefs.containsKey('inbox.optionsTip.v2'), isFalse);
    expect(
      tester
          .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
          .selectedTab,
      MobileTab.activity,
    );
    await tester.pumpAndSettle();
    expect(find.text('Your Inbox, your way'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Inbox waits for a visible segment across Duo resize', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(951, 669);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
      right: 76,
    );
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    MessagesNavigationBar bar() =>
        tester.widget(find.byType(MessagesNavigationBar));
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.resetPadding();
    tester.view.resetViewPadding();
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('inbox.optionsTip.v2'), isFalse);
    expect(find.text('Your Inbox, your way'), findsNothing);
    bar().selectTab(MobileTab.home);
    await settleTip(tester);
    expect(find.text('Your Inbox, your way'), findsOneWidget);
    bar().selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    expect(find.text('Your Inbox, your way'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final tab in [MobileTab.home, MobileTab.activity]) {
    for (final lateHeader in [false, true]) {
      testWidgets('Inbox Duo unfold on $tab with late header $lateHeader', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          IosNavigationMetricsHost(
            child: await buildHome(
              tipSeen: false,
              disableAnimations: lateHeader,
            ),
          ),
        );
        if (tab == MobileTab.activity) {
          tester
              .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
              .selectTab(tab);
        }
        tester.view.physicalSize = const Size(669, 951);
        tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
          top: 82,
        );
        await tester.pump();
        final target = find.byKey(const ValueKey('inbox-tip-target'));
        if (lateHeader) {
          await tester.pumpAndSettle();
          expect(target, findsOneWidget);
          expect(
            (await SharedPreferences.getInstance()).getBool(
              'inbox.optionsTip.v2',
            ),
            isTrue,
          );
        }
        IosNavigationMetrics.updatePortraitHeader(
          tester.element(find.byType(HomePage)),
          [669, 951, 0, 20, 535, 56],
        );
        await tester.pumpAndSettle();
        final options = nativeNavigationControl('Inbox options');
        expect(target, findsOneWidget);
        final glyph = find.descendant(
          of: options,
          matching: find.byType(UiKitView),
        );
        expect(
          tester.widget<UiKitView>(glyph).creationParams,
          containsPair('icon', 'more'),
        );
        expect(tester.getCenter(target), tester.getCenter(glyph));
        final button = tester.getRect(options);
        expect(button.center.dy, lessThan(82));
        // Duo keeps the native soft edge in a fixed overlay above the feed.
        final overlay = find.byKey(const ValueKey('inbox-toolbar-overlay'));
        final edge = find.descendant(
          of: overlay,
          matching: find.byWidgetPredicate(
            (w) => w is IosNavigationBar && w.backdropOnly,
          ),
        );
        final edgeRect = tester.getRect(edge);
        expect(
          tester.widget<IosNavigationBar>(edge).prefersSoftTopEdge,
          isTrue,
        );
        expect(edgeRect.width, 669);
        expect(button.right, lessThanOrEqualTo(535));
        await tester.tap(target);
        await tester.pumpAndSettle();
        expect(find.text('Show Updates tab'), findsOneWidget);
        if (tab == MobileTab.activity) {
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          fillActivity(tester);
          await tester.pumpAndSettle();
          final feed = tester
              .widget<CustomScrollView>(
                find.descendant(
                  of: find.byType(ActivityPage),
                  matching: find.byType(CustomScrollView),
                ),
              )
              .controller!;
          feed.jumpTo(160);
          await tester.pumpAndSettle();
          expect(feed.offset, greaterThan(82));
          expect(tester.getRect(options), button);
          expect(tester.getRect(edge), edgeRect);
          if (!lateHeader) {
            void expectPinnedFade() {
              expect(edge, findsWidgets);
              final x = tester.getTopLeft(find.byType(ActivityPage)).dx;
              expect(x, inExclusiveRange(0, 535));
              for (final box in tester.renderObjectList<RenderBox>(edge)) {
                expect(box.localToGlobal(Offset.zero) & box.size, edgeRect);
              }
            }

            final swipe = await tester.startGesture(const Offset(120, 12));
            await swipe.moveBy(const Offset(25, 0));
            await swipe.moveBy(const Offset(310, 0));
            await tester.pump();
            expectPinnedFade();
            await swipe.up();
            await tester.pumpAndSettle();
            await tester.tap(find.text('All Activity'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 120));
            expectPinnedFade();
            await tester.pumpAndSettle();
          }
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
    }
  }

  for (final action in ['Escape', 'Back', 'Enter', 'Tab + Enter', 'Space']) {
    testWidgets('Inbox tip keyboard and Back handling via $action', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome(tipSeen: false));
      await tester.pumpAndSettle();
      expect(find.semantics.byLabel('Dismiss Inbox tip'), findsOne);
      expect(find.semantics.byLabel('Inbox options'), findsOne);
      expect(find.semantics.byLabel('All Activity'), findsNothing);
      final opens = action == 'Tab + Enter' || action == 'Space';
      final ring = find.byKey(const ValueKey('inbox-tip-focus-ring'));
      expect(ring, findsNothing);
      if (action != 'Enter') {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(ring, findsOneWidget);
        expect(
          Focus.of(
            tester.element(find.byKey(const ValueKey('inbox-tip-target'))),
          ).hasPrimaryFocus,
          isTrue,
        );
      }
      if (action == 'Back') {
        await tester.binding.handlePopRoute();
      } else {
        await tester.sendKeyEvent(switch (action) {
          'Escape' => LogicalKeyboardKey.escape,
          'Space' => LogicalKeyboardKey.space,
          _ => LogicalKeyboardKey.enter,
        });
      }
      await tester.pumpAndSettle();
      expect(find.text('Your Inbox, your way'), findsNothing);
      expect(
        find.text('Show Updates tab'),
        opens ? findsOneWidget : findsNothing,
      );
      expect(
        tester
            .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
            .selectedTab,
        MobileTab.home,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  testWidgets('Inbox spotlight opens options directly', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await tester.pumpAndSettle();
    expect(nativeNavigationControl('Inbox options'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('inbox-tip-target')));
    await tester.pumpAndSettle();
    expect(find.text('Show Updates tab'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Inbox tip dismisses on backdrop tap', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Your Inbox, your way'), findsOneWidget);
    await tester.tapAt(const Offset(100, 600));
    expect(
      (await SharedPreferences.getInstance()).getBool('inbox.optionsTip.v2'),
      isTrue,
    );
    await tester.pumpAndSettle();
    expect(find.text('Your Inbox, your way'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Inbox options keeps its native button across segments', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final glass = <int>{};
    var created = 0;
    var disposed = 0;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (call) async {
        if (call.method == 'create') {
          final args = call.arguments as Map;
          if (args['viewType'] == IosGlassNavigationButton.viewType) {
            glass.add(args['id'] as int);
            created++;
          }
        } else if (call.method == 'dispose' && glass.contains(call.arguments)) {
          disposed++;
        }
        return null;
      },
    );
    Future<void> roundTrip() async {
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Updates'));
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    // The first visit builds All Activity's own header.
    await roundTrip();
    created = disposed = 0;
    await roundTrip();
    expect((created: created, disposed: disposed), (created: 0, disposed: 0));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Inbox tip pause schedules no frames while options is hidden', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
      top: 40,
    );
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    await tester.pump();
    await tester.tap(find.text('All Activity'));
    await tester.pump();
    fillActivity(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    final drag = await tester.startGesture(const Offset(185, 500));
    await tester.pump(const Duration(milliseconds: 150));
    await drag.moveBy(const Offset(0, -20));
    await drag.moveBy(const Offset(0, -38));
    await tester.pump(const Duration(milliseconds: 500));
    await drag.up();
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.binding.transientCallbackCount, 0);
    expect(
      tester.getTopLeft(find.byTooltip('Inbox options')).dy,
      inExclusiveRange(0, 40),
    );
    expect(find.text('Your Inbox, your way'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Inbox tip pause stops at once for a held pointer', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome(tipSeen: false));
    // A mouse press holds the tip without starting a scroll drag.
    Future<TestGesture> press() => tester.startGesture(
      const Offset(195, 4),
      kind: PointerDeviceKind.mouse,
    );
    final first = await press();
    await tester.pumpAndSettle();
    await first.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    final second = await press();
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.binding.transientCallbackCount, 0);
    expect(find.text('Your Inbox, your way'), findsNothing);
    await second.up();
    await settleTip(tester);
    expect(find.text('Your Inbox, your way'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Inbox ignores touches for the tip while Updates is hidden', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      await buildHome(tipSeen: false, updatesHidden: true),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
          .selectedTab,
      MobileTab.activity,
    );
    // A mouse press reaches the touch guard without starting a scroll drag.
    final touch = await tester.startGesture(
      const Offset(195, 4),
      kind: PointerDeviceKind.mouse,
    );
    expect(tester.binding.hasScheduledFrame, isFalse);
    await touch.up();
    expect(tester.binding.hasScheduledFrame, isFalse);
    expect(find.text('Your Inbox, your way'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('Inbox introduces options once', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final home = await buildHome(tipSeen: false, disableAnimations: true);
    await tester.pumpWidget(home);
    await tester.pump();
    expect(
      (await SharedPreferences.getInstance()).getBool('inbox.optionsTip.v2'),
      isTrue,
    );
    expect(find.text('Your Inbox, your way'), findsOneWidget);
    await tester.tap(find.text('Your Inbox, your way'));
    await tester.pumpAndSettle();
    expect(find.text('Your Inbox, your way'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(home);
    await tester.pumpAndSettle();
    expect(find.text('Your Inbox, your way'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'Inbox options turn the Updates tab off and restore it without losing Activity',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(await buildHome());
      await tester.pumpAndSettle();
      Future<void> openOptions() async {
        final control = tester.element(
          nativeNavigationControl('Inbox options'),
        );
        pressNativeNavigationControl(tester, 'Inbox options');
        await tester.pumpAndSettle();
        expect(control.mounted, isTrue);
        expect(nativeNavigationControl('Inbox options'), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is IosMessageCreateButton &&
                w.accessibilityLabel == 'Community menu',
          ),
          findsOneWidget,
        );
      }

      Future<void> toggle() async {
        await tester.tap(find.text('Show Updates tab'));
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.text('Show Updates tab'))).pop();
        await tester.pumpAndSettle();
      }

      expect(
        find.descendant(of: inboxTabs, matching: find.byType(Icon)),
        findsNothing,
      );
      await openOptions();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('inbox-show-summary')),
          matching: find.byIcon(BuzzIcons.fileTextSpark),
        ),
        findsOneWidget,
      );
      expect(find.text('Show Updates tab'), findsOneWidget);
      expect(find.text('Activity filters'), findsOneWidget);
      await toggle();
      expect(
        (await SharedPreferences.getInstance()).getBool('inbox.showSummary.v1'),
        false,
      );
      expect(inboxTabs, findsNothing);
      expect(find.byType(ActivityPage), findsOneWidget);
      await tester.dragFrom(const Offset(110, 365), const Offset(265, 0));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);
      await openOptions();
      expect(find.text('Activity filters'), findsOneWidget);
      await toggle();
      expect(inboxTabs, findsOneWidget);
      await tester.tap(find.text('Updates'));
      await tester.pumpAndSettle();
      expect(find.byType(CatchUpPage), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'Inbox updates its native dot once without clearing unread state',
    (tester) async {
      tester.view.physicalSize = const Size(420, 912);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpMessages(tester, await buildHome(inboxUnread: true));
      await tester.pumpAndSettle();
      expect(homeTabsParams?['dotScale'], 1);
      await selectNativeTab('activity');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(homeTabsParams?['dotScale'], 0);
      await tester.pumpAndSettle();
      expect(homeTabsParams?['dotScale'], 0);
      expect(homeTabsParams?['activityUnread'], isTrue);
      await selectNativeTab('messages');
      await tester.pumpAndSettle();
      expect(homeTabsParams?['dotScale'], 1);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'iOS Activity tab follows unread inbox state and opens Activity',
    (tester) async {
      useFallbackFilters(tester);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(420, 912);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final unread in [false, true, false]) {
        await pumpMessages(tester, await buildHome(inboxUnread: unread));
        await tester.pumpAndSettle();
        expect(homeTabsParams?['activityUnread'], unread);
        // The phone's Activity lives in the tab bar, not in the header.
        expect(find.byTooltip('Activity'), findsNothing);
      }
      final bar = tester.getRect(find.byType(MessagesNavigationBar));
      final compose = tester.getRect(
        find.byKey(const ValueKey('home-bottom-new')),
      );
      expect(compose.left - bar.right, 16);
      expect(bar.left, 420 - compose.right);
      expect(bar.width, 274);
      final chipY = tester
          .getCenter(find.byKey(const ValueKey('filter-selection')))
          .dy;
      // Activity opens on first visit, then stays open, hidden, as Messages.
      expect(find.byType(ActivityPage, skipOffstage: false), findsNothing);
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      expect(tester.getCenter(inboxTabs).dy, chipY);
      expect(tester.getRect(inboxTabs).left, Grid.gutter);
      expect(tester.getRect(inboxTabs).right, 420 - Grid.gutter);
      final chevron = find.byKey(const ValueKey('activity-filter-chevron'));
      expect(chevron, findsNothing);
      final divider = find.byKey(const ValueKey('inbox-tab-divider'));
      expect(tester.getSize(divider).width, 420);
      expect(
        tester.getBottomLeft(divider).dy,
        tester.getBottomLeft(inboxTabs).dy,
      );
      final gap = find.byKey(const ValueKey('summary-title-gap'));
      expect(tester.getSize(gap).height, 30);
      expect(tester.getTopLeft(gap).dy, tester.getBottomLeft(divider).dy);
      expect(find.byType(SliverFloatingHeader), findsNothing);
      void expectInboxBlur() {
        final edge = tester.widget<IosNavigationBar>(
          find.descendant(
            of: find.byKey(const ValueKey('inbox-toolbar-overlay')),
            matching: find.byWidgetPredicate(
              (w) => w is IosNavigationBar && w.backdropOnly,
            ),
          ),
        );
        expect(edge.prefersSoftTopEdge, isTrue);
        expect(edge.alwaysFrosted, isFalse);
      }

      expectInboxBlur();
      void expectTabStyle(String active) {
        final summary = tester.getRect(find.text('Updates'));
        final activity = tester.getRect(find.text('All Activity'));
        expect(summary.left, Grid.gutter);
        expect(activity.left - summary.right, closeTo(24, .01));
        final ink = tester.element(inboxTabs).colors.onSurface;
        for (final label in ['Updates', 'All Activity']) {
          final style = tester.widget<Text>(find.text(label)).style!;
          expect(style.fontSize, 17);
          expect(style.fontFamily, filterChipTextStyle.fontFamily);
          expect(style.height, filterChipTextStyle.height);
          expect(style.fontWeight, FontWeight.w500);
          expect(
            style.color,
            label == active ? ink : ink.withValues(alpha: .56),
          );
        }
      }

      expectTabStyle('Updates');
      final summaryRect = tester.getRect(inboxTabs);
      await tester.dragFrom(const Offset(335, 365), const Offset(-290, 0));
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);
      await tester.dragFrom(const Offset(100, 365), const Offset(270, 0));
      await tester.pumpAndSettle();
      expect(find.byType(CatchUpPage), findsOneWidget);
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      expectInboxBlur();
      expectTabStyle('All Activity');
      expect(tester.getRect(inboxTabs), summaryRect);
      expect(chevron, findsOneWidget);
      expect(find.text('Activity'), findsNothing);
      expect(find.byKey(const ValueKey('activity-filters')), findsNothing);
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      expect(find.text('What to show'), findsOneWidget);
      Navigator.of(tester.element(find.text('What to show'))).pop();
      await tester.pumpAndSettle();
      expect(find.text('All Activity'), findsOneWidget);
      expect(find.byType(ActivityPage), findsOneWidget);
      await selectNativeTab('messages');
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsNothing);
      expect(find.byType(ActivityPage, skipOffstage: false), findsOneWidget);
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      expect(find.byType(ActivityPage), findsOneWidget);

      final app = await buildHome();
      Future<void> reopen() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(app);
        await tester.pumpAndSettle();
      }

      await reopen();
      await tester.tap(find.text('All Activity'));
      await tester.pumpAndSettle();
      await selectNativeTab('search');
      await tester.pumpAndSettle();
      await reopen();
      expect(find.byType(ActivityPage), findsOneWidget);
      await tester.dragFrom(const Offset(100, 365), const Offset(270, 0));
      await tester.pumpAndSettle();
      await reopen();
      expect(find.byType(CatchUpPage), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'iPhone shows filters without a Messages title and keeps the creation menu',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpMessages(tester, await buildHome());
      await tester.pumpAndSettle();
      final bar = tester.widget<FrostedAppBar>(find.byType(FrostedAppBar));
      expect(bar.nativeTitle, isEmpty);
      expect(bar.alwaysFrosted, isFalse);
      final edge = tester.widget<IosNavigationBar>(
        find.descendant(
          of: find.byType(FrostedAppBar),
          matching: find.byWidgetPredicate(
            (w) => w is IosNavigationBar && w.backdropOnly,
          ),
        ),
      );
      expect(edge.prefersSoftTopEdge, isTrue);
      expect(edge.alwaysFrosted, isFalse);
      expect(bar.nativeLargeTitle, isFalse);
      expect(bar.title, isNull);
      expect(bar.bottomHeight, 0);
      expect(bar.nativeActions, isEmpty);
      expect(nativeNavigationControl('Messages options'), findsOneWidget);
      expect(
        tester
            .widget<IosMessageCreateButton>(
              find.byWidgetPredicate(
                (w) =>
                    w is IosMessageCreateButton &&
                    w.accessibilityLabel == 'New message',
              ),
            )
            .actions
            .map((a) => a.label),
        ['New chat', 'New channel', 'New DM', 'New workspace'],
      );
      expect(homeTabsParams?['search'], isTrue);
      expect(nativeNavigationControl('Search'), findsNothing);
      final newButton = find.byKey(const ValueKey('home-bottom-new'));
      final anchor = tester.getRect(newButton);
      final tabs = find.byType(MessagesNavigationBar);
      final tabBounds = tester.getRect(tabs);
      for (final open in [true, false]) {
        tester
            .widget<IosMessageCreateButton>(newButton)
            .onMenuVisibilityChanged!(open);
        await tester.pumpAndSettle();
        expect(tester.getRect(newButton), anchor);
        expect(tabs.hitTestable(), open ? findsNothing : findsOneWidget);
        expect(
          tester.getRect(tabs).width,
          open ? lessThan(tabBounds.width) : tabBounds.width,
        );
        expect(
          tester
              .widget<AnimatedOpacity>(
                find
                    .ancestor(of: tabs, matching: find.byType(AnimatedOpacity))
                    .first,
              )
              .opacity,
          open ? 0 : 1,
        );
      }
      expect(find.byTooltip('Bestie'), findsNothing);
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      expect(find.byTooltip('Bestie'), findsNothing);
      expect(find.byType(CatchUpPage), findsOneWidget);
      await selectNativeTab('messages');
      await tester.pumpAndSettle();
      // Activity is a tab and New sits beside the tabs, so the Messages
      // header has neither.
      expect(
        find.byWidgetPredicate(
          (w) => w is IosGlassNavigationButton && w.semanticLabel == 'Activity',
        ),
        findsNothing,
      );
      expect(find.text('Activity'), findsNothing);
      expect(homeTabsParams?['activityUnread'], isFalse);
      expect(
        find.byWidgetPredicate(
          (w) => w is IosMessageCreateButton && w.accessibilityLabel == 'New',
        ),
        findsNothing,
      );
      await selectNativeTab('activity');
      await tester.pumpAndSettle();
      final avatar = find.byWidgetPredicate(
        (w) =>
            w is IosMessageCreateButton &&
            w.accessibilityLabel == 'Community menu',
      );
      final homeOptions = find.byWidgetPredicate(
        (w) =>
            w is IosMessageCreateButton &&
            w.accessibilityLabel == 'Home options',
      );
      expect(homeOptions, findsNothing);

      final options = nativeNavigationControl('Inbox options');
      void expectSeparateProfile(Finder action) {
        expect(
          tester
              .widget<IosMessageCreateButton>(avatar)
              .actions
              .map((a) => a.label),
          isNot(contains('Appearance')),
        );
        final profile = tester.getRect(nativeNavigationControl('Your profile'));
        final control = tester.getRect(action);
        expect(profile.size, const Size.square(44));
        expect(control.size, profile.size);
        expect(profile.left - control.right, Grid.xxs);
        expect(profile.center.dy, control.center.dy);
      }

      expectSeparateProfile(options);
      expect(
        tester.getRect(avatar).right,
        lessThan(tester.getRect(options).left),
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is IosMessageCreateButton && w.accessibilityLabel == 'New',
        ),
        findsNothing,
      );
      await selectNativeTab('search');
      await tester.pumpAndSettle();
      expect(find.byType(SearchPage), findsOneWidget);
      expect(find.byKey(const Key('search-close')), findsNothing);
      final fieldSurface = find.descendant(
        of: find.byKey(const Key('search-field-container')),
        matching: find.byType(ConcentricSheetSurface),
      );
      expect(
        tester.widget<ConcentricSheetSurface>(fieldSurface).enabled,
        isFalse,
      );
      await selectNativeTab('messages');
      await tester.pumpAndSettle();
      final menu = tester.widget<IosMessageCreateButton>(avatar);
      expect(menu.actions.map((a) => a.label), isNot(contains('Settings')));
      expectSeparateProfile(nativeNavigationControl('Messages options'));
      pressNativeNavigationControl(tester, 'Your profile');
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.text('Your profile destination'))).pop();
      await tester.pumpAndSettle();
      menu.actions.first.onPressed!();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Switch Community'), findsOneWidget);
      Navigator.of(tester.element(find.text('Switch Community'))).pop();
      await tester.pumpAndSettle();
      await selectNativeTab('messages');
      await tester.pumpAndSettle();
      // Returning from the sheet must not bring back the inline title.
      final headerNativeView = find.descendant(
        of: find.byType(FrostedAppBar),
        matching: find.byWidgetPredicate(
          (w) => w is IosNavigationBar && w.title == 'Messages',
        ),
      );
      expect(headerNativeView, findsNothing);
      const bridge = MethodChannel('buzz/channel_actions_sheet');
      final selection = Completer<String?>();
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(bridge, (
        call,
      ) async {
        calls.add(call);
        return call.method == 'present' ? selection.future : null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          bridge,
          null,
        ),
      );
      await tester.longPress(find.text('General'));
      await tester.pumpAndSettle();
      expect(find.text('Mark unread'), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(find.text('Mark unread'), findsNothing);
      expect(headerNativeView, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );
  testWidgets('iOS Reduce Motion keeps the tabs still while New opens', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(await buildHome());
    await tester.pumpAndSettle();
    await tester.tap(find.text('All Activity'));
    await tester.pump();
    expect(tester.getTopLeft(find.byType(ActivityPage)).dx, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpMessages(tester, await buildHome());
    await tester.pumpAndSettle();
    final tabs = find.byType(MessagesNavigationBar);
    tester
        .widget<IosMessageCreateButton>(
          find.byKey(const ValueKey('home-bottom-new')),
        )
        .onMenuVisibilityChanged!(true);
    await tester.pump();
    expect(
      tester
          .widget<AnimatedScale>(
            find.ancestor(of: tabs, matching: find.byType(AnimatedScale)).first,
          )
          .scale,
      1,
    );
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(of: tabs, matching: find.byType(AnimatedOpacity))
                .first,
          )
          .duration,
      Duration.zero,
    );
    // The tabs are already fully hidden on the first frame.
    expect(
      tester
          .widget<FadeTransition>(
            find
                .ancestor(of: tabs, matching: find.byType(FadeTransition))
                .first,
          )
          .opacity
          .value,
      0,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
  });
  testWidgets('Inbox tabs scroll at accessibility text sizes', (tester) async {
    await loadInboxFont(tester);
    tester.view.physicalSize = const Size(375, 812);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      await buildHome(textScaler: TextScaler.linear(3.12)),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(inboxTabs).height, greaterThan(48));
    for (final label in ['All Activity', 'Updates']) {
      final tab = find.text(label);
      await Scrollable.ensureVisible(tester.element(tab), alignment: .5);
      await tester.pumpAndSettle();
      final text = tester.renderObject<RenderParagraph>(tab);
      expect(text.didExceedMaxLines, isFalse);
      expect(tester.getRect(tab).left, greaterThanOrEqualTo(Grid.gutter - 1));
      expect(
        tester.getRect(tab).right,
        lessThanOrEqualTo(375 - Grid.gutter + 1),
      );
      await tester.tap(tab);
      await tester.pumpAndSettle();
      expect(
        find.byType(label == 'Updates' ? CatchUpPage : ActivityPage),
        findsOneWidget,
      );
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}

Widget _buildSettingsPage(BuildContext context) =>
    const Scaffold(body: Text('Your profile destination'));

class _HomeProfiles extends UserCacheNotifier {
  final background = <String>{};

  @override
  void requestInBackground(Iterable<String> pubkeys) {
    background.addAll(pubkeys);
    super.requestInBackground(pubkeys);
  }
}

class _Channels extends ChannelsNotifier {
  @override
  Future<List<Channel>> build() async => [
    Channel(
      id: 'channel',
      name: 'General',
      description: '',
      createdBy: 'owner',
      createdAt: DateTime(2026),
      memberCount: 1,
      visibility: 'open',
      channelType: 'stream',
      isMember: true,
    ),
  ];
}

class _HiddenDmChannels extends _Channels {
  @override
  Set<String> get hiddenDmIds => const {'dm'};
}

class _Activity extends ActivityNotifier {
  @override
  Future<HomeFeedResponse> build() async => HomeFeedResponse(
    mentions: [],
    needsAction: [],
    activity: [],
    agentActivity: [],
  );
}

class _Lifecycle extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}

class _GeneralPin extends ChannelStarsNotifier {
  @override
  ChannelStarsState build() => const ChannelStarsState(
    isReady: true,
    store: ChannelStarStore(
      channels: {'channel': ChannelStarEntry(starred: true, updatedAt: 1)},
    ),
  );
}

class _ManyChannels extends ChannelsNotifier {
  @override
  Future<List<Channel>> build() async => [
    for (var i = 0; i < 20; i++)
      Channel(
        id: 'channel-$i',
        name: 'General $i',
        description: '',
        createdBy: 'owner',
        createdAt: DateTime(2026),
        memberCount: 1,
        visibility: 'open',
        channelType: 'stream',
        isMember: true,
      ),
  ];
}

class _ManyPins extends ChannelStarsNotifier {
  @override
  ChannelStarsState build() => ChannelStarsState(
    isReady: true,
    store: ChannelStarStore(
      channels: {
        for (var i = 0; i < 20; i++)
          'channel-$i': const ChannelStarEntry(starred: true, updatedAt: 1),
      },
    ),
  );
}

/// A fictional extension with configurable destinations.
final class _PageExtension extends BuzzExtension {
  const _PageExtension({this.count = 1});
  final int count;

  @override
  String get id => 'example.page';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    for (var i = 0; i < count; i++)
      ExtensionDestination(
        id: i == 0 ? 'page' : 'page$i',
        label: 'Page',
        icon: Icons.star_outline,
        builder: (_) => const Text('Extension page'),
      ),
  ];
}

/// Scales small text by [factor] and large text by less, as Android 14+
/// nonlinear font scaling does.
class _NonlinearTextScaler extends TextScaler {
  const _NonlinearTextScaler(this.factor);

  final double factor;

  @override
  double scale(double fontSize) {
    // Full factor at 17 and below, easing to a third of it by 40.
    final t = ((fontSize - 17) / (40 - 17)).clamp(0.0, 1.0);
    final extra = (factor - 1) * (1 - t * 2 / 3);
    return fontSize * (1 + extra);
  }

  @override
  // ignore: deprecated_member_use
  double get textScaleFactor => factor;

  @override
  bool operator ==(Object other) =>
      other is _NonlinearTextScaler && other.factor == factor;

  @override
  int get hashCode => factor.hashCode;
}
