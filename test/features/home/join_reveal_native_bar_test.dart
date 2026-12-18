import 'dart:async';

import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/features/profile/profile_provider.dart';
import 'package:buzz/features/profile/settings_profile_header.dart';
import 'package:buzz/features/profile/user_status.dart';
import 'package:buzz/features/profile/user_status_provider.dart';
import 'package:buzz/features/settings/settings_page.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/custom_emoji/custom_emoji_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Replays joining a community: the join flow's last route covers the root
/// while sign-in swaps Home in underneath, the community resolves, and then
/// the join route pops.
void main() {
  for (final communityBeforePop in [true, false]) {
    testWidgets('Home creates its native header bar once the join route pops '
        '(community ${communityBeforePop ? 'before' : 'after'} the pop)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      PackageInfo.setMockInitialValues(
        appName: 'Buzz',
        packageName: 'xyz.block.buzz',
        version: '0.16.0',
        buildNumber: '1',
        buildSignature: '',
      );
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      final messenger = tester.binding.defaultBinaryMessenger;
      final created = <int>[];
      final disposed = <int>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          final args = call.arguments as Map;
          final id = args['id'] as int;
          messenger.setMockMethodCallHandler(
            MethodChannel('${args['viewType']}/$id'),
            (_) async => null,
          );
          if (args['viewType'] == IosNavigationBar.viewType) created.add(id);
        } else if (call.method == 'dispose') {
          disposed.add(call.arguments as int);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );

      final community = ValueNotifier<Community?>(null);
      final signedIn = ValueNotifier(false);
      final navigator = GlobalKey<NavigatorState>();
      final home = HomePage(
        onAgents: showAgents,
        openBestieConversation: (_, _, _) async {},
        settingsPageBuilder: (_) => SettingsPage(
          profileHeader: const SettingsProfileHeader(),
          identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            relayConfigProvider.overrideWith(_Config.new),
            appLifecycleProvider.overrideWith(_Lifecycle.new),
            profileProvider.overrideWith(_Profile.new),
            presenceProvider.overrideWith(_Presence.new),
            userStatusProvider.overrideWith(_Status.new),
            customEmojiListProvider.overrideWithValue(const []),
            activeCommunityProvider.overrideWith((ref) async {
              void changed() => ref.invalidateSelf();
              community.addListener(changed);
              ref.onDispose(() => community.removeListener(changed));
              return community.value;
            }),
          ],
          child: MaterialApp(
            navigatorKey: navigator,
            theme: AppTheme.light(),
            home: ValueListenableBuilder(
              valueListenable: signedIn,
              builder: (_, signed, _) =>
                  signed ? home : const Scaffold(body: Text('Welcome')),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<bool>(
            builder: (_) => const Scaffold(body: Text('Getting ready')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      void resolveCommunity() => community.value = Community.create(
        name: 'Test',
        relayUrl: 'wss://relay.test',
        pubkey: 'a' * 64,
        nsec: null,
      );

      // Sign-in swaps Home in under the join route.
      signedIn.value = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      if (communityBeforePop) {
        resolveCommunity();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(HomePage, skipOffstage: false), findsOneWidget);
      expect(
        created,
        isEmpty,
        reason:
            'a native bar created under the join route can be kept '
            'through the reveal and empty iOS accessibility',
      );

      navigator.currentState!.pop(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      if (!communityBeforePop) {
        resolveCommunity();
        await tester.pump();
      }
      await tester.pumpAndSettle();

      // Home's bars are created after the pop, and every live one is mounted.
      final bars = find.byWidgetPredicate(
        (widget) =>
            widget is UiKitView && widget.viewType == IosNavigationBar.viewType,
        skipOffstage: false,
      );
      expect(bars, findsWidgets);
      expect(
        created.where((id) => !disposed.contains(id)),
        hasLength(bars.evaluate().length),
      );

      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }
}

class _Presence extends PresenceNotifier {
  @override
  Future<String> build() async => 'offline';
}

class _Profile extends ProfileNotifier {
  @override
  Future<UserProfile?> build() async =>
      UserProfile(pubkey: 'aabb', displayName: 'Test');
}

class _Status extends UserStatusNotifier {
  @override
  Future<UserStatus?> build() async => null;
}

class _Config extends RelayConfigNotifier {
  @override
  RelayConfig build() => RelayConfig(
    baseUrl: 'https://relay.test',
    nsec: nostr.Keys(
      '1111111111111111111111111111111111111111111111111111111111111111',
    ).nsec,
  );
}

class _Lifecycle extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
