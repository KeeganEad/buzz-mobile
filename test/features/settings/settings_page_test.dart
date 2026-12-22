import 'package:buzz/shared/widgets/mobile_tab_footer_backdrop.dart'
    show expressiveToolbar;
import '../../helpers/fake_relay.dart';
import '../../shared/verified_profiles/verified_profile_fixture.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_discovery_fetch.dart';
import 'package:buzz/shared/identity_names/identity_names_provider.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:buzz/shared/widgets/frosted_scaffold.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:buzz/features/settings/settings_page.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/community/community_membership_provider.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:buzz/shared/push/dev_push_lease.dart';
import 'package:buzz/shared/push/push_relay_capability_provider.dart';
import 'package:buzz/shared/relay/app_lifecycle_provider.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:buzz/shared/widgets/app_list.dart';
import 'package:buzz/shared/widgets/app_list_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _VerifiedPeople extends VerifiedProfilesNotifier {
  @override
  Map<String, VerifiedProfile> build() => {
    for (final key in ['a', 'b'])
      key * 64: VerifiedProfile(
        displayName: 'user-$key',
        username: 'handle-$key',
        fullName: key == 'a' ? 'Alex Example' : null,
        issuerLabel: 'Example',
        verifiedAt: 1000,
        checked: true,
        multipleIssuers: false,
      ),
  };
}

void main() {
  testWidgets('Settings keeps the navigation title blank while scrolling', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 460);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [savedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: Column(
              children: [
                const SizedBox(height: 120),
                const Text('Morgan'),
                const SizedBox(height: 320),
              ],
            ),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    String? title() =>
        tester.widget<FrostedAppBar>(find.byType(FrostedAppBar)).nativeTitle;
    expect(title(), isEmpty);
    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.text('Morgan')).dy, lessThan(0));
    expect(title(), isEmpty);
    expect(
      tester.widget<FrostedAppBar>(find.byType(FrostedAppBar)).title,
      isNull,
    );
  });

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'Buzz',
      packageName: 'xyz.block.buzz',
      version: '0.16.0',
      buildNumber: '432',
      buildSignature: '',
    );
  });

  testWidgets('wide Settings opens categories and editors in the detail pane', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 800);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (call) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          verifiedNamesEnabledProvider.overrideWithBuild(
            (ref, notifier) => true,
          ),
          verifiedProfilesProvider.overrideWith(_VerifiedPeople.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const Padding(
              padding: EdgeInsets.only(top: Grid.sm),
              child: SizedBox(key: ValueKey('profile-start')),
            ),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
            profileEditPageBuilder: (context) => FrostedScaffold(
              body: const Text('Photo editor'),
              appBar: FrostedAppBar(
                nativeTitle: 'Photo editor',
                leading: IconButton(
                  tooltip: 'Back to profile',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.arrow_back),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Select a setting'), findsNothing);
    expect(find.text('Set status'), findsOneWidget);
    expect(
      Navigator.of(tester.element(find.text('Set status'))).canPop(),
      isFalse,
    );
    final workspaceTheme = Theme.of(
      tester.element(find.byType(AdaptiveConversationDestination)),
    );
    expect(
      workspaceTheme.colorScheme.surface,
      expressiveToolbar
          ? AppTheme.light().colorScheme.surface
          : utilitySurfaceThemeData(AppTheme.light()).colorScheme.surface,
    );
    expect(
      workspaceTheme.scaffoldBackgroundColor,
      workspaceTheme.colorScheme.surface,
    );

    final categoryRows = find.byWidgetPredicate(
      (w) =>
          w is AppListRow &&
          [
            'Profile',
            'Appearance',
            'Notifications',
            'Chats',
            'Identity',
          ].contains(w.title),
    );
    final categoryBounds = <String, Rect>{
      for (final element in categoryRows.evaluate())
        (element.widget as AppListRow).title: tester.getRect(
          find.byWidget(element.widget),
        ),
    };
    expect(
      categoryBounds.keys,
      containsAllInOrder(['Profile', 'Appearance', 'Chats']),
    );
    expect(find.text('Display name'), findsOneWidget);
    for (final element in categoryRows.evaluate()) {
      expect(
        find.descendant(
          of: find.byWidget(element.widget),
          matching: find.byIcon(BuzzIcons.chevronRight),
        ),
        findsOneWidget,
      );
    }
    expect(find.byIcon(Icons.check), findsNothing);

    await tester.tap(find.text('Chats'));
    await tester.pumpAndSettle();
    for (final entry in categoryBounds.entries) {
      final row = find.byWidgetPredicate(
        (w) => w is AppListRow && w.title == entry.key,
      );
      expect(tester.getRect(row), entry.value);
    }
    expect(find.byIcon(Icons.check), findsNothing);
    expect(find.text('Follow-up behavior'), findsOneWidget);
    Finder cardFor(String label) =>
        find.ancestor(of: find.text(label), matching: find.byType(AppListCard));
    expect(
      tester.element(cardFor('Show people by')),
      isNot(same(tester.element(cardFor('Follow-up behavior')))),
    );
    final scope = ProviderScope.containerOf(
      tester.element(find.text('Show people by')),
    );
    String label(String key) => scope
        .read(identityNameSourcesProvider)
        .scope([key * 64])
        .labelFor(key * 64);
    expect(find.text('Display name'), findsOneWidget);
    expect(label('a'), 'user-a');
    await tester.tap(find.text('Show people by'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Full name'));
    await tester.pumpAndSettle();
    expect(find.text('Full name'), findsOneWidget);
    expect(prefs.getString('buzz-name-preference.v1'), 'full-name');
    expect(label('a'), 'Alex Example');
    expect(label('b'), 'user-b');
    await tester.tap(find.text('Show people by'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Display name'));
    await tester.pumpAndSettle();
    expect(find.text('Display name'), findsOneWidget);
    expect(label('a'), 'user-a');
    expect(prefs.getString('buzz-name-preference.v1'), 'username');
    expect(find.text('Set status'), findsOneWidget);
    expect(
      Navigator.of(tester.element(find.text('Set status'))).canPop(),
      isFalse,
    );
    await tester.tap(find.text('Appearance'));
    await tester.pumpAndSettle();
    final accent = find.byKey(
      const ValueKey('theme-preview-accent-action-button'),
    );
    expect(
      tester.getTopLeft(accent).dx,
      greaterThan(categoryBounds['Appearance']!.right),
    );
    expect(find.byTooltip('Back'), findsNothing);
    final mode = find.byKey(
      const ValueKey('theme-preview-appearance-action-button'),
    );
    expect(find.text('Set'), findsNothing);
    await tester.tap(mode);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set'));
    await tester.pumpAndSettle();
    expect(find.text('Set'), findsNothing);
    expect(accent, findsOneWidget);
    expect(find.text('Set status'), findsOneWidget);
    await tester.tap(find.text('Profile'));
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.text('Edit photo')).dx,
      greaterThan(tester.getCenter(find.text('Set status')).dx),
    );
    expect(
      Navigator.of(tester.element(find.text('Edit photo'))).canPop(),
      isFalse,
    );
    await tester.tap(find.text('Edit photo'));
    await tester.pumpAndSettle();
    expect(find.text('Photo editor'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Edit photo'), findsOneWidget);
    await tester.tap(find.text('Edit photo'));
    await tester.pumpAndSettle();
    expect(find.text('Set status'), findsOneWidget);
    tester.view.physicalSize = const Size(390, 800);
    await tester.pumpAndSettle();
    expect(find.text('Photo editor'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Edit photo'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(678, 466);
    tester.view.viewPadding = const FakeViewPadding(right: 84);
    tester.view.padding = const FakeViewPadding(right: 84);
    await tester.pumpAndSettle();
    expect(find.text('Profile'), findsOneWidget);
    expect(find.text('Display name'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is FrostedAppBar && widget.railOnly,
      ),
      findsOneWidget,
    );
    expect(find.text('Settings'), findsNothing);
    // Book-mode Duo keeps Profile underneath the pushed photo editor.
    tester.view.physicalSize = const Size(874, 402);
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    await tester.pumpAndSettle();
    final avatar = find.byKey(const ValueKey('profile-start'));
    expect(
      tester.getTopLeft(avatar).dy,
      frostedAppBarHeight(tester.element(avatar)) + Grid.xxs,
    );
    await tester.tap(find.text('Appearance'));
    await tester.pumpAndSettle();
    final set = find.byKey(const ValueKey('duo-toolbar-Set'));
    expect(set, findsNothing);
    tester.widget<IosGlassNavigationButton>(mode).onPressed!();
    await tester.pumpAndSettle();
    expect(set, findsNothing);
    expect(find.byKey(const ValueKey('duo-toolbar-Back')), findsNothing);
    final header = find.byWidgetPredicate(
      (w) =>
          w is IosNavigationBar &&
          w.title == 'Appearance' &&
          w.actions.any((a) => a.label == 'Set'),
    );
    final bar = tester.widget<IosNavigationBar>(header);
    expect(bar.horizontalControls, isTrue);
    final bounds = tester.getRect(header);
    expect(bounds.height, greaterThanOrEqualTo(44));
    expect(bounds.right - bar.titleInsets.right, lessThanOrEqualTo(874 - 76));
    expect(bounds.top, greaterThanOrEqualTo(0));
    expect(bounds.bottom, lessThanOrEqualTo(402));
    // Hit-test the trailing control area inside the native surface. UIKit
    // dispatches the action within that surface on device.
    final target = Alignment(
      1 - 2 * (bar.titleInsets.right + 42) / bounds.width,
      0,
    );
    final surface = find.descendant(
      of: header,
      matching: find.byType(UiKitView),
    );
    expect(surface.hitTestable(at: target), findsOneWidget);
    final platform = find.descendant(
      of: surface,
      matching: find.byElementPredicate(
        (e) => e is RenderObjectElement && e.renderObject is RenderUiKitView,
      ),
    );
    final id = tester.renderObject<RenderUiKitView>(platform).viewController.id;
    final channel = '${tester.widget<UiKitView>(surface).viewType}/$id';
    final action = bar.actions.indexWhere((a) => a.label == 'Set');
    await messenger.handlePlatformMessage(
      channel,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('action', '$action'),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(prefs.getString(appearanceModeKey), ThemeMode.dark.name);
    expect(header, findsNothing);
    tester.view.physicalSize = const Size(951, 669);
    await tester.pumpAndSettle();
    tester
        .widget<IosGlassNavigationButton>(
          find.descendant(
            of: accent,
            matching: find.byType(IosGlassNavigationButton),
          ),
        )
        .onPressed!();
    await tester.pumpAndSettle();
    final grid = find.byKey(const ValueKey('accent-selection-grid'));
    expect(tester.getSize(grid).width, lessThanOrEqualTo(320));
    Navigator.of(tester.element(grid)).pop();
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(accent).dx,
      greaterThan(tester.getCenter(find.text('Set status')).dx),
    );
    tester.view.physicalSize = const Size(678, 466);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('duo-toolbar-Back')), findsOneWidget);
    tester.view.physicalSize = const Size(874, 402);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Profile'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit photo'));
    await tester.pumpAndSettle();
    expect(find.text('Photo editor'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('duo-toolbar-Close settings')),
      findsOneWidget,
    );
    final closeSettings = find.byKey(
      const ValueKey('duo-toolbar-Close settings'),
    );
    final backToProfile = find.byKey(
      const ValueKey('duo-toolbar-Back to profile'),
    );
    expect(backToProfile, findsOneWidget);
    expect(
      tester.getRect(closeSettings).overlaps(tester.getRect(backToProfile)),
      isFalse,
    );
    tester
        .widget<IosNavigationBar>(
          find.descendant(
            of: backToProfile,
            matching: find.byType(IosNavigationBar),
          ),
        )
        .leading!
        .onPressed!();
    await tester.pumpAndSettle();
    expect(find.text('Edit photo'), findsOneWidget);
    expect(find.text('Set status'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
  });

  for (final buildNumber in ['432', '', '2147483647']) {
    testWidgets('shows version with build number "$buildNumber"', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      PackageInfo.setMockInitialValues(
        appName: 'Buzz',
        packageName: 'xyz.block.buzz',
        version: '0.16.0',
        buildNumber: buildNumber,
        buildSignature: '',
      );
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      _usePhoneViewport(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            currentCommunityRoleProvider.overrideWithValue(
              const AsyncData<CommunityMemberRole?>(CommunityMemberRole.admin),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(2)),
              child: child!,
            ),
            home: SettingsPage(
              profileHeader: const SizedBox.shrink(),
              identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      expect(find.text('Invite to community'), findsNothing);
      await tester.pumpAndSettle();
      final label = buildNumber.isEmpty ? 'v0.16.0' : 'v0.16.0 ($buildNumber)';
      final version = find.text(label);
      await tester.scrollUntilVisible(
        version,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(version.hitTestable(), findsOneWidget);
      expect(
        find.ancestor(of: version, matching: find.byType(ListView)),
        findsOneWidget,
      );
      final beforeScroll = tester.getTopLeft(version).dy;
      await tester.drag(find.byType(ListView), const Offset(0, 100));
      await tester.pumpAndSettle();
      // Dragging down can push the footer just below the viewport.
      expect(
        tester.getTopLeft(find.text(label, skipOffstage: false)).dy,
        greaterThan(beforeScroll),
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final viaKeyboard in [false, true]) {
    testWidgets(
      '${viaKeyboard ? 'keyboard activation of' : 'tapping'} the version copies the whole version string',
      (tester) async {
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String?;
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
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [savedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: SettingsPage(
                profileHeader: const SizedBox.shrink(),
                identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final version = find.text('v0.16.0 (432)');
        await tester.scrollUntilVisible(
          version,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        final target = find.ancestor(
          of: version,
          matching: find.byType(InkWell),
        );
        expect(
          tester.getSize(target).height,
          greaterThanOrEqualTo(kMinInteractiveDimension),
        );

        if (viaKeyboard) {
          final versionFocus = Focus.of(tester.element(version));
          var tabs = 0;
          while (!versionFocus.hasPrimaryFocus) {
            expect(
              tabs++,
              lessThan(50),
              reason: 'version is not reachable by Tab',
            );
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
          }
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        } else {
          await tester.tap(version);
        }
        await tester.pump();

        expect(copied, 'v0.16.0 (432)');
        expect(find.text('Version copied'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      },
    );
  }

  for (final outcome in ['absent', 'error']) {
    testWidgets('hides notifications while capability loads and is $outcome', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final capability = Completer<BuzzPushLeaseDescriptor?>();
      _usePhoneViewport(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            activeCommunityProvider.overrideWith(
              (ref) async => Community.create(
                name: 'No push',
                relayUrl: 'wss://relay.example',
              ).copyWith(pushNotificationsEnabled: false),
            ),
            currentRelayPushDescriptorProvider.overrideWith(
              (ref) => capability.future,
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: SettingsPage(
              profileHeader: const SizedBox.shrink(),
              identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Notifications'), findsNothing);
      expect(find.byType(Switch), findsNothing);
      if (outcome == 'absent') {
        capability.complete(null);
      } else {
        capability.completeError(StateError('discovery failed'));
      }
      await tester.pumpAndSettle();
      expect(find.text('Notifications'), findsNothing);
      expect(find.text('Push notifications'), findsNothing);
      expect(find.byType(Switch), findsNothing);
      expect(tester.takeException(), isNull);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('shows the persisted per-community push opt-in on iOS', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final community = Community.create(
      name: 'Team',
      relayUrl: 'wss://relay.example',
    ).copyWith(pushNotificationsEnabled: true);

    final capability = Future<BuzzPushLeaseDescriptor?>.value(_pushDescriptor);

    _usePhoneViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          activeCommunityProvider.overrideWith((ref) async => community),
          currentRelayPushDescriptorProvider.overrideWith((ref) => capability),
          appLifecycleProvider.overrideWith(_SettingsLifecycleNotifier.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const SizedBox.shrink(),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Notifications').first);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('push-notifications-enabled')),
      findsOneWidget,
    );
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
    debugDefaultTargetPlatformOverride = null;
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'shows status above profile editing and routes photo directly in ${brightness.name}',
      (tester) async {
        if (Platform.environment.containsKey('PROFILE_SCREENSHOTS')) {
          await tester.runAsync(() async {
            for (final font in {
              'Inter': 'assets/fonts/InterVariable.ttf',
              'BuzzTabler': 'assets/fonts/TablerIcons.ttf',
            }.entries) {
              await (FontLoader(
                font.key,
              )..addFont(rootBundle.load(font.value))).load();
            }
          });
        }
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();

        _usePhoneViewport(tester);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [savedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: brightness == Brightness.dark
                  ? AppTheme.dark()
                  : AppTheme.light(),
              home: SettingsPage(
                profileHeader: const SizedBox.square(dimension: 128),
                profileEditPageBuilder: (_) =>
                    const Scaffold(body: Text('Profile editor destination')),
                identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        void expectGroupColors(String key) {
          final group = find.byKey(ValueKey(key));
          final materials = find.descendant(
            of: group,
            matching: find.byType(Material),
          );
          final dark = brightness == Brightness.dark;
          if (expressiveToolbar) {
            final context = tester.element(group);
            expect(
              Theme.of(context).scaffoldBackgroundColor,
              dark ? darkColorScheme.surface : lightColorScheme.surface,
            );
            // Android paints each row inside a transparent group.
            expect(
              tester.widget<Material>(materials.first).color,
              Colors.transparent,
            );
            expect(
              tester.widget<Material>(materials.at(1)).color,
              dark
                  ? context.buzz.surfacePopover
                  : context.buzz.affordanceSubtle,
            );
            return;
          }
          expect(
            Theme.of(tester.element(group)).scaffoldBackgroundColor,
            dark
                ? darkColorScheme.surfaceContainer
                : lightColorScheme.surfaceContainerHighest,
          );
          expect(
            tester.widget<Material>(materials.first).color,
            dark
                ? darkColorScheme.surfaceContainerHigh
                : lightColorScheme.surface,
          );
        }

        expect(
          tester.widget<AppListCard>(find.byType(AppListCard).first).key,
          const ValueKey('status-identity-options'),
        );
        expectGroupColors('status-identity-options');
        await tester.tap(find.text('Profile').first);
        await tester.pumpAndSettle();
        expect(find.text('Edit profile'), findsNothing);
        expect(find.text('Display name'), findsOneWidget);
        expect(find.text('Profile description'), findsOneWidget);
        expect(find.text('Edit photo'), findsOneWidget);
        expectGroupColors('edit-profile-options');
        final optionCard = find.descendant(
          of: find.byKey(const ValueKey('edit-profile-options')),
          matching: find.byType(Material),
        );
        expect(tester.getSize(optionCard.first).height, greaterThan(150));
        for (final key in const [
          'edit-profile-display-name',
          'edit-profile-description',
          'edit-profile-photo',
        ]) {
          expect(
            tester
                .widget<AppListRow>(find.byKey(ValueKey(key)))
                .verticalPadding,
            Grid.xs,
          );
        }
        expect(
          find.byKey(const ValueKey('settings-edit-profile')),
          findsNothing,
        );
        expect(find.byType(BottomSheet), findsNothing);
        if (Platform.environment['PROFILE_SCREENSHOTS'] case final directory?) {
          final boundary = tester
              .element(find.byType(SettingsPage))
              .findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
          await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 2);
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            await Directory(directory).create(recursive: true);
            await File(
              '$directory/profile-${brightness.name}.png',
            ).writeAsBytes(bytes!.buffer.asUint8List());
            image.dispose();
          });
        }
        await tester.tap(find.byKey(const ValueKey('edit-profile-photo')));
        await tester.pumpAndSettle();
        expect(find.text('Profile editor destination'), findsOneWidget);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );
  }

  testWidgets('opens profile text editors directly from settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final opened = <String>[];

    _usePhoneViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [savedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const SizedBox.shrink(),
            onSetStatus: (_) => opened.add('status'),
            onEditDisplayName: (_) async => opened.add('name'),
            onEditProfileDescription: (_) async => opened.add('description'),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.text('Set status')).dy,
      lessThan(tester.getTopLeft(find.text('Profile')).dy),
    );
    await tester.tap(find.text('Appearance'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('theme-preview-appearance-action-button')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Light'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Light'), findsOneWidget);
    await tester.pumpAndSettle();
    final setStatus = find.semantics.byLabel('Set status');
    expect(
      setStatus.evaluate().single,
      isSemantics(isButton: true, hasTapAction: true),
    );
    tester.semantics.tap(setStatus);
    expect(opened, ['status']);
    await tester.tap(find.text('Profile').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('edit-profile-display-name')));
    await tester.pumpAndSettle();
    expect(opened, ['status', 'name']);
    expect(find.text('Edit profile'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('edit-profile-description')));
    await tester.pumpAndSettle();
    expect(opened, ['status', 'name', 'description']);
  });

  testWidgets('uses native navigation with Close and no Edit action on iOS', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    final relay = FakeRelay();
    _usePhoneViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          verifiedProfileDiscoveryFetchProvider.overrideWith(
            (ref) =>
                () async => Nip11Document(discoveryDocument(authority)),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const SizedBox.shrink(),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final nativeViews = tester.widgetList<UiKitView>(find.byType(UiKitView));
    final nativeBar = nativeViews.singleWhere(
      (view) => view.viewType == 'buzz/ios_navigation_bar',
    );
    expect(find.text('Chats'), findsOneWidget);
    expect(find.text('Composer'), findsNothing);
    expect(nativeBar.viewType, 'buzz/ios_navigation_bar');
    final params = nativeBar.creationParams! as Map<String, Object?>;
    expect(params['title'], isEmpty);
    expect(params['largeTitle'], isFalse);
    expect(params['leading'], containsPair('symbol', 'xmark'));
    expect(params['leading'], containsPair('label', 'Close settings'));
    expect(params['actions'], isEmpty);

    await tester.tap(find.text('Chats').first);
    await tester.pumpAndSettle();
    expect(find.text('Follow-up behavior'), findsOneWidget);
    expect(find.text('Show people by'), findsOneWidget);
    expect(
      relay.reqs
          .expand((req) => req.skip(2))
          .where((filter) => filter.containsKey('#d')),
      isEmpty,
    );
    expect(
      tester
          .widgetList<UiKitView>(find.byType(UiKitView))
          .any((view) => view.viewType == 'buzz/navigation_glass'),
      isTrue,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Set status'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('keeps community controls out of personal settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    _usePhoneViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          currentCommunityRoleProvider.overrideWithValue(
            const AsyncData<CommunityMemberRole?>(CommunityMemberRole.admin),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const SizedBox.shrink(),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Invite to community'), findsNothing);
    expect(
      find.text('Add people directly or share an invite link'),
      findsNothing,
    );
  });

  testWidgets('keeps personal settings independent of community role errors', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    _usePhoneViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          currentCommunityRoleProvider.overrideWithValue(
            AsyncError<CommunityMemberRole?>(
              Exception('membership query failed'),
              StackTrace.empty,
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const SizedBox.shrink(),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Invite to community'), findsNothing);
  });

  testWidgets('hides community invite navigation from plain members', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    _usePhoneViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          currentCommunityRoleProvider.overrideWithValue(
            const AsyncData<CommunityMemberRole?>(CommunityMemberRole.member),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const SizedBox.shrink(),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Invite to community'), findsNothing);
  });

  testWidgets('uses a 24dp rhythm between profile settings groups', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    _usePhoneViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          savedPrefsProvider.overrideWithValue(prefs),
          currentCommunityRoleProvider.overrideWithValue(
            const AsyncData<CommunityMemberRole?>(CommunityMemberRole.admin),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: SettingsPage(
            profileHeader: const SizedBox(height: 100),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final sections = tester.widgetList<AppListCard>(find.byType(AppListCard));
    expect(sections, isNotEmpty);
    expect(
      sections.every((section) => section.verticalPadding == Grid.twelve),
      isTrue,
    );
  });
}

class _SettingsLifecycleNotifier extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}

const _pushDescriptor = BuzzPushLeaseDescriptor(
  origin: 'wss://relay.example',
  executorKeyId: 'key',
  executorPubkey: 'pubkey',
  transport: 'apns',
  maxLeaseTtlSeconds: 3600,
  maxContentLength: 4096,
  maxPlaintextLength: 4096,
  maxEndpointLength: 2048,
  maxStringLength: 512,
);

void _usePhoneViewport(WidgetTester tester) {
  if (tester.view.physicalSize.width / tester.view.devicePixelRatio >= 640) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 1200);
    addTearDown(tester.view.reset);
  }
}
