/// Shared setup for the Home extension destination tests.
library;

import 'package:buzz/features/activity/inbox_unread_provider.dart';
import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz/shared/me/default_agent.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/android_expanding_menu_button.dart';
import 'package:buzz/shared/widgets/ios_message_create_button.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The community menu's actions, as the native iOS or Material menu gets them.
List<({String label, String symbol, VoidCallback? onPressed})>
communityMenuActions(WidgetTester tester) => [
  for (final menu in tester.widgetList<IosMessageCreateButton>(
    find.byType(IosMessageCreateButton),
  ))
    if (menu.accessibilityLabel == 'Community menu') ...menu.actions,
  for (final menu in tester.widgetList<AndroidExpandingMenuButton>(
    find.byType(AndroidExpandingMenuButton),
  ))
    if (menu.label == 'Community menu') ...menu.actions,
];

/// Home with [extensions], keeping its settings in [prefs] if given.
Future<Widget> extensionHome(
  List<BuzzExtension> extensions, {
  SharedPreferences? prefs,
}) async {
  if (prefs == null) SharedPreferences.setMockInitialValues({});
  final saved = prefs ?? await SharedPreferences.getInstance();
  await saved.setBool('inbox.optionsTip.v2', true);
  return ProviderScope(
    overrides: [
      savedPrefsProvider.overrideWithValue(saved),
      buzzExtensionsProvider.overrideWithValue(extensions),
      inboxHasUnreadProvider.overrideWithValue(false),
      defaultAgentProvider.overrideWith((ref) => Stream.value(null)),
      channelsProvider.overrideWith(OneChannel.new),
      appLifecycleProvider.overrideWith(ResumedLifecycle.new),
    ],
    child: MaterialApp(
      theme: AppTheme.light(),
      home: HomePage(
        onAgents: showAgents,
        openBestieConversation: (_, _, _) async {},
        settingsPageBuilder: (_) => const SizedBox.shrink(),
      ),
    ),
  );
}

/// One open channel the member is in.
class OneChannel extends ChannelsNotifier {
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

/// An app that stays in the foreground.
class ResumedLifecycle extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
