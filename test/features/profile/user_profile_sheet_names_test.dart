import 'package:flutter/foundation.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:buzz/features/channels/message_mention_pill.dart';
import 'package:buzz/features/profile/profile_details.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/widgets/avatar_image.dart';
import 'package:buzz/features/profile/user_status_cache_provider.dart';
import 'package:buzz/features/profile/user_status.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:buzz/features/profile/profile_sheet_layout.dart';
import 'package:buzz/shared/theme/expressive.dart';
import 'package:buzz/shared/widgets/native_profile_sheet.dart';
import 'package:flutter/services.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/hosted/builderlab_build.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:buzz/shared/widgets/buzz_toast.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:buzz/features/profile/user_profile_sheet.dart';
import 'package:buzz/shared/identity_names/identity_names.dart';
import 'package:buzz/shared/identity_names/identity_names_provider.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/theme/profile_contrast.dart';
import 'dart:ui' show SemanticsAction;
import 'package:buzz/shared/custom_emoji/custom_emoji_render.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class _UserCache extends UserCacheNotifier {
  _UserCache(this._initial);

  final Map<String, UserProfile> _initial;

  @override
  Map<String, UserProfile> build() => _initial;

  @override
  UserProfile? get(String pubkey) => state[pubkey.toLowerCase()];

  @override
  Future<bool> preload(List<String> pubkeys) async => true;

  void replace(UserProfile profile) =>
      state = {...state, profile.pubkey: profile};
}

class _VerifiedProfiles extends VerifiedProfilesNotifier {
  @override
  Map<String, VerifiedProfile> build() => {};

  void replace(Map<String, VerifiedProfile> profiles) => state = profiles;
}

void main() {
  final scout = 'a' * 64;
  final other = 'b' * 64;

  test('sampled profile headings and buttons meet normal text contrast', () {
    for (final sample in [
      const Color(0xffc85569),
      for (var channel = 0; channel < 256; channel++)
        Color.fromARGB(255, channel, channel, channel),
    ]) {
      expect(
        profileContrast(sample, profileForeground(sample)),
        greaterThanOrEqualTo(4.5),
      );
    }
  });

  testWidgets('native detent changes reuse the profile content', (
    tester,
  ) async {
    final expanded = ValueNotifier(false);
    final offset = ValueNotifier(0.0);
    addTearDown(expanded.dispose);
    addTearDown(offset.dispose);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: expanded,
              builder: (_, large, child) => NativeProfileSheet(
                id: 1,
                expanded: large,
                offset: offset,
                child: child!,
              ),
              child: UserProfileSheet(pubkey: scout),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    ProfileSheetLayout content() =>
        tester.widget(find.byType(ProfileSheetLayout));
    final compact = content();
    expanded.value = true;
    await tester.pumpAndSettle();
    expect(content(), same(compact));
  });

  testWidgets('native bottom bounce survives a profile relayout', (
    tester,
  ) async {
    final offset = ValueNotifier(0.0);
    final height = ValueNotifier(1100.0);
    addTearDown(offset.dispose);
    addTearDown(height.dispose);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: NativeProfileSheet(
            id: 1,
            expanded: true,
            offset: offset,
            child: ValueListenableBuilder<double>(
              valueListenable: height,
              builder: (_, h, _) => ProfileSheetLayout(
                hero: const SizedBox(height: 100),
                body: SizedBox(height: h),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final position = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView).first)
        .controller!
        .position;
    final edge = position.maxScrollExtent;
    offset.value = edge + 35;
    height.value += 1;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(position.pixels, edge + 35);
    offset.value = edge + 1;
    await tester.pump();
    expect(position.pixels, position.maxScrollExtent);
  });

  testWidgets('scrolling status exposes one accessible link action', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(body: UserProfileSheet(pubkey: scout)),
        ),
      ),
    );
    final context = tester.element(find.byType(UserProfileSheet));
    ProviderScope.containerOf(context)
        .read(userStatusCacheProvider.notifier)
        .updateStatus(
          scout,
          const UserStatus(
            text:
                'Read [the notes](https://example.org) before our meeting this afternoon',
            emoji: '',
            updatedAt: 1,
          ),
        );
    await tester.pumpAndSettle();
    final nodes = tester.semantics.simulatedAccessibilityTraversal();
    final links = nodes.where(
      (node) =>
          node.label.contains('the notes') &&
          node.getSemanticsData().hasAction(SemanticsAction.tap),
    );
    expect(links, hasLength(1), reason: nodes.map((n) => n.label).join('|'));
  });

  testWidgets(
    'profile and team portraits prefer Buzz and follow photo changes',
    (tester) async {
      const buzz = 'data:image/svg+xml,%3Csvg%20id%3D%22buzz%22/%3E';
      const directory = 'data:image/svg+xml,%3Csvg%20id%3D%22directory%22/%3E';
      final cache = _UserCache({
        scout: UserProfile(pubkey: scout, timeZone: 'Europe/London'),
        other: UserProfile(pubkey: other, avatarUrl: buzz),
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: [userCacheProvider.overrideWith(() => cache)],
          child: MaterialApp(
            theme: AppTheme.light().copyWith(platform: TargetPlatform.iOS),
            home: Scaffold(
              body: UserProfileSheet(
                pubkey: scout,
                details: ProfileDetails(
                  directoryAvatarUrl: directory,
                  lead: (name: 'Lead', pubkey: other, avatarUrl: directory),
                  teammates: const [
                    (name: 'Peer', pubkey: null, avatarUrl: directory),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      final cards = find.byType(ProfileDetailsCards);
      Iterable<String?> photos() => tester
          .widgetList<AvatarImageContent>(
            find.descendant(
              of: cards,
              matching: find.byType(AvatarImageContent),
            ),
          )
          .map((avatar) => avatar.imageUrl);
      expect(tester.widget<ProfileDetailsCards>(cards).avatarUrl, directory);
      expect(photos(), [buzz, directory]);
      cache.replace(UserProfile(pubkey: scout, avatarUrl: buzz));
      cache.replace(UserProfile(pubkey: other, avatarUrl: '  '));
      await tester.pump();
      expect(tester.widget<ProfileDetailsCards>(cards).avatarUrl, buzz);
      expect(photos(), [directory, directory]);
    },
  );

  testWidgets('a member can share and withdraw their time zone', (
    tester,
  ) async {
    final cache = _UserCache({scout: UserProfile(pubkey: scout)});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [userCacheProvider.overrideWith(() => cache)],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(body: UserProfileSheet(pubkey: scout)),
        ),
      ),
    );
    for (final zone in ['Europe/Paris', 'invalid', null]) {
      cache.replace(UserProfile(pubkey: scout, timeZone: zone));
      await tester.pump();
      final expected = zone == 'Europe/Paris' ? zone : null;
      expect(
        find.byType(ProfileHeaderClock),
        expected == null ? findsNothing : findsOneWidget,
      );
      expect(
        find.bySemanticsLabel('Local time'),
        expected == null ? findsNothing : findsOneWidget,
      );
      expect(
        tester
            .widget<ProfileDetailsCards>(find.byType(ProfileDetailsCards))
            .details
            .timeZone,
        expected,
      );
    }
  });

  testWidgets('iOS Reduce Motion keeps a long profile status static', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userCacheProvider.overrideWith(
            () => _UserCache({scout: UserProfile(pubkey: scout)}),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(body: UserProfileSheet(pubkey: scout)),
        ),
      ),
    );
    const text =
        'On a walk, back after lunch and available for questions later';
    final element = tester.element(find.byType(UserProfileSheet));
    ProviderScope.containerOf(element)
        .read(userStatusCacheProvider.notifier)
        .updateStatus(
          scout,
          const UserStatus(text: text, emoji: '', updatedAt: 1),
        );
    await tester.pumpAndSettle();
    expect(find.text(text), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate(
          (w) =>
              w is SingleChildScrollView &&
              w.scrollDirection == Axis.horizontal,
        ),
      ),
      findsNothing,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('profile status renders an identity mention with its avatar', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userCacheProvider.overrideWith(
            () => _UserCache({
              scout: UserProfile(pubkey: scout),
              other: UserProfile(pubkey: other, displayName: 'River'),
            }),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(body: UserProfileSheet(pubkey: scout)),
        ),
      ),
    );
    final element = tester.element(find.byType(UserProfileSheet));
    ProviderScope.containerOf(element)
        .read(userStatusCacheProvider.notifier)
        .updateStatus(
          scout,
          UserStatus(
            text: 'With @River',
            emoji: '',
            updatedAt: 1,
            renderTags: [
              ['p', other],
            ],
          ),
        );
    await tester.pumpAndSettle();
    final pill = find.byWidgetPredicate(
      (w) => w is MessageMentionPill && w.pubkey == other,
    );
    expect(
      find.descendant(of: pill, matching: find.byType(AvatarImage)),
      findsWidgets,
    );
  });

  testWidgets(
    'untagged handles render person and dotted agent portrait chips',
    (tester) async {
      final person = 'c' * 64;
      final agent = 'd' * 64;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            agentDirectoryDisplayNamesProvider.overrideWithValue({
              agent: 'team.chief',
            }),
            userCacheProvider.overrideWith(
              () => _UserCache({
                person: UserProfile(
                  pubkey: person,
                  name: 'river',
                  displayName: 'River Grey',
                ),
                agent: UserProfile(
                  pubkey: agent,
                  avatarUrl: 'data:image/svg+xml,%3Csvg/%3E',
                ),
              }),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(body: UserProfileSheet(pubkey: scout)),
          ),
        ),
      );
      ProviderScope.containerOf(tester.element(find.byType(UserProfileSheet)))
          .read(userStatusCacheProvider.notifier)
          .updateStatus(
            scout,
            UserStatus.fromEvent(
              NostrEvent(
                id: 'status',
                pubkey: scout,
                createdAt: 1,
                kind: 30315,
                sig: '',
                content: '[ plz include @river + @team.chief ]',
                tags: const [
                  ['emoji', ':busy-bee:', 'https://example.org/bee.gif'],
                ],
              ),
            ),
          );
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is CustomEmojiImage && w.url == 'https://example.org/bee.gif',
        ),
        findsWidgets,
      );
      for (final key in [person, agent]) {
        final pill = find.byWidgetPredicate(
          (w) => w is MessageMentionPill && w.pubkey == key,
        );
        expect(
          find.descendant(of: pill, matching: find.byType(AvatarImage)),
          findsWidgets,
        );
        // A status's emoji tags are not a recipient list.
        expect(
          tester.widgetList<MessageMentionPill>(pill).map((w) => w.quiet),
          everyElement(isFalse),
        );
      }
    },
  );

  testWidgets('people profiles copy the full npub from the compact label', (
    tester,
  ) async {
    final npub = fullNpub(scout)!;
    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = call.arguments['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userCacheProvider.overrideWith(
            () => _UserCache({scout: UserProfile(pubkey: scout)}),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(body: UserProfileSheet(pubkey: scout)),
        ),
      ),
    );
    final row = find.bySemanticsLabel('Copy public key');
    expect(find.text('Public key'), findsOneWidget);
    expect(
      find.text('${npub.substring(0, 5)}…${npub.substring(npub.length - 5)}'),
      findsOneWidget,
    );
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pump();
    expect(clipboard, npub);
    expect(find.bySemanticsLabel('Copied public key'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.mobile());

  for (final agent in [false, true]) {
    testWidgets(
      'public key follows community sign-in on an open profile (agent: $agent)',
      (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              userCacheProvider.overrideWith(
                () => _UserCache({
                  scout: UserProfile(
                    pubkey: scout,
                    nip05Handle: 'scout@example.org',
                  ),
                }),
              ),
            ],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Scaffold(
                body: UserProfileSheet(pubkey: scout, agentPresentation: agent),
              ),
            ),
          ),
        );
        expect(find.text('scout@example.org'), findsOneWidget);
        expect(find.text('@scout@example.org'), findsNothing);
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(UserProfileSheet)),
        );
        final config = scope.read(relayConfigProvider.notifier);
        final managedHost =
            BuilderlabBuild.relayDomains.firstOrNull ?? 'managed.example';
        config.update(baseUrl: 'https://$managedHost');
        await tester.pump();
        final managedBuild = BuilderlabBuild.distribution != null;
        expect(
          find.text('Public key'),
          managedBuild ? findsNothing : findsOneWidget,
        );
        expect(
          find.bySemanticsLabel('Copy public key'),
          managedBuild ? findsNothing : findsOneWidget,
        );
        config.update(baseUrl: 'https://self-hosted.invalid');
        await tester.pump();
        expect(find.text('Public key'), findsOneWidget);
        expect(find.bySemanticsLabel('Copy public key'), findsOneWidget);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }

  for (final hasPubkey in [true, false]) {
    testWidgets(
      'Team closes the previous sheet before opening an expanded profile (lead has pubkey: $hasPubkey)',
      (tester) async {
        final native = defaultTargetPlatform == TargetPlatform.iOS;
        const bridge = MethodChannel('buzz/profile_sheet');
        final calls = <String>[];
        final expanded = <bool>[];
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(bridge, (call) async {
          calls.add(call.method);
          if (call.method == 'prepare') {
            expanded.add(call.arguments['expanded'] as bool);
          }
          if (call.method == 'dismiss') return true;
          return call.method == 'prepare' || call.method == 'present'
              ? true
              : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              userCacheProvider.overrideWith(
                () => _UserCache({
                  scout: UserProfile(pubkey: scout, displayName: 'Scout'),
                  other: UserProfile(pubkey: other, displayName: 'Lead'),
                }),
              ),
            ],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showUserProfileSheet(context, scout),
                    child: const Text('Open Scout'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open Scout'));
        await tester.pumpAndSettle();
        final sheet = tester.widget<UserProfileSheet>(
          find.byType(UserProfileSheet),
        );
        final route = ModalRoute.of(
          tester.element(find.byType(UserProfileSheet)),
        );
        expect(sheet.initiallyExpanded, isFalse);
        calls.clear();
        sheet.onLead!((
          name: 'Lead',
          avatarUrl: null,
          pubkey: hasPubkey ? other : null,
        ));
        await tester.pumpAndSettle();
        expect(route!.isActive, isFalse);
        expect(
          tester
              .widget<UserProfileSheet>(find.byType(UserProfileSheet))
              .initiallyExpanded,
          isTrue,
        );
        if (native) {
          expect(
            calls,
            containsAllInOrder(['dismiss', 'reveal', 'prepare', 'present']),
          );
          expect(expanded, [false, true]);
        }
        expect(find.text('Lead'), findsOneWidget);
        expect(find.byType(BackButton), findsNothing);
        if (!native) {
          expect(
            tester
                .widget<DraggableScrollableSheet>(
                  find.byType(DraggableScrollableSheet),
                )
                .initialChildSize,
            1.0,
          );
        }
        expect(find.text('Message'), findsOneWidget);
        if (hasPubkey) {
          final leadRoute = ModalRoute.of(
            tester.element(find.byType(UserProfileSheet)),
          );
          calls.clear();
          tester
              .widget<UserProfileSheet>(find.byType(UserProfileSheet))
              .onLead!((name: 'Scout', avatarUrl: null, pubkey: scout));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<UserProfileSheet>(find.byType(UserProfileSheet))
                .pubkey,
            scout,
          );
          expect(leadRoute!.isActive, isFalse);
          if (native) {
            expect(
              calls,
              containsAllInOrder(['dismiss', 'reveal', 'prepare', 'present']),
            );
            expect(expanded, [false, true, true]);
          }
          expect(
            tester
                .widget<UserProfileSheet>(find.byType(UserProfileSheet))
                .initiallyExpanded,
            isTrue,
          );
          expect(find.byType(BackButton), findsNothing);
        }
        Navigator.of(tester.element(find.byType(ProfileSheetLayout))).pop();
        await tester.pumpAndSettle();
        expect(
          find.byType(ProfileSheetLayout, skipOffstage: false),
          findsNothing,
        );
        expect(find.text('Open Scout'), findsOneWidget);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );
  }

  testWidgets(
    'copy feedback hides the native grabber until the last chip exits',
    (tester) async {
      const channel = MethodChannel('buzz/profile_sheet');
      final messenger = tester.binding.defaultBinaryMessenger;
      final visibility = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'height') {
          visibility.add(call.arguments['showGrabber'] as bool);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final offset = ValueNotifier(0.0);
      addTearDown(offset.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NativeProfileSheet(
              id: 1,
              expanded: true,
              offset: offset,
              child: const ProfileSheetLayout(
                hero: Text('Profile'),
                body: SizedBox(height: 900),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(visibility.last, isTrue);
      final context = tester.element(find.text('Profile'));
      showBuzzToast(context, 'Email copied');
      await tester.pumpAndSettle();
      expect(visibility.last, isFalse);
      await tester.pump(const Duration(seconds: 2));
      showBuzzToast(context, 'Public key copied');
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      expect(visibility.last, isFalse);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(visibility.last, isTrue);
    },
  );

  testWidgets('iOS profiles request native presentation before fallback', (
    tester,
  ) async {
    const nativeChannel = MethodChannel('buzz/profile_sheet');
    final calls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      calls.add(call.method);
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(nativeChannel, null));
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showUserProfileSheet(context, scout),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsOneWidget);
    expect(find.byType(DraggableScrollableSheet), findsOneWidget);
    expect(calls, ['prepare']);
    await tester.drag(
      find.byType(SingleChildScrollView).first,
      const Offset(0, 120),
    );
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'compact height includes a wrapping name and its action',
    (tester) async {
      const bridge = MethodChannel('buzz/profile_sheet');
      final native = defaultTargetPlatform == TargetPlatform.iOS;
      double? nativeHeight;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(bridge, (call) async {
        if (call.method == 'height') {
          nativeHeight = call.arguments['height'] as double;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
      final offset = ValueNotifier(0.0);
      addTearDown(offset.dispose);
      const profile = ProfileSheetLayout(
        hero: Column(
          children: [
            SizedBox(height: 108),
            Text('Robin Example', style: TextStyle(fontSize: 26)),
            Text('Message'),
          ],
        ),
        body: SizedBox(height: 800),
      );
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 320,
                  height: 600,
                  child: MediaQuery(
                    data: const MediaQueryData(
                      textScaler: TextScaler.linear(2),
                    ),
                    child: native
                        ? NativeProfileSheet(
                            id: 1,
                            expanded: false,
                            offset: offset,
                            child: profile,
                          )
                        : profile,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final actionBottom = tester.getBottomLeft(find.text('Message')).dy;
      final viewport = tester.getRect(find.byType(SingleChildScrollView).first);
      final height = native ? nativeHeight! : viewport.height;
      expect(actionBottom - viewport.top, lessThanOrEqualTo(height));
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets('Android dismisses a compact profile with a slow body drag', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showUserProfileSheet(context, scout),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    if (expressiveAndroid) {
      final sheet = tester.widget<DraggableScrollableSheet>(
        find.byType(DraggableScrollableSheet),
      );
      final controller = sheet.controller!;
      final compact = controller.size;
      final travel = controller.sizeToPixels(1 - compact);
      final viewport = find.byType(SingleChildScrollView).first;
      await tester.timedDrag(
        viewport,
        Offset(0, -travel * .65),
        const Duration(milliseconds: 400),
      );
      final released = controller.size;
      expect(released, inExclusiveRange(compact, 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.size, inExclusiveRange(released, 1));
      await tester.pumpAndSettle();
      expect(controller.size, 1);
      await tester.timedDrag(
        viewport,
        Offset(0, travel * .7),
        const Duration(milliseconds: 400),
      );
      await tester.pumpAndSettle();
      expect(controller.size, closeTo(compact, .001));
    }
    await tester.timedDrag(
      find.byType(SingleChildScrollView).first,
      const Offset(0, 96),
      const Duration(milliseconds: 600),
    );
    await tester.pumpAndSettle();
    expect(find.byType(UserProfileSheet), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('photo Back stays inside the left rail safe area', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(678, 466);
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
      left: 76,
    );
    addTearDown(tester.view.reset);
    var tapped = false;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: ProfileSheetLayout(
              hero: const Text('Scout'),
              body: const SizedBox(),
              initiallyExpanded: true,
              photoOpen: true,
              enlargedPhoto: const SizedBox.expand(),
              onPhotoBack: () => tapped = true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final back = find.byWidgetPredicate(
      (w) =>
          w is IosGlassNavigationButton &&
          w.icon == IosGlassNavigationIcon.back,
    );
    expect(tester.getTopLeft(back).dx, greaterThanOrEqualTo(76));
    tester.widget<IosGlassNavigationButton>(back).onPressed!();
    await tester.pumpAndSettle();
    expect(tapped, true);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('folded Duo profile fills the bottom inset behind its content', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    const channel = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    late Map request;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'prepare') request = call.arguments as Map;
      return call.method == 'prepare' || call.method == 'present';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(466, 678);
    tester.view.padding = const FakeViewPadding(right: 76, bottom: 34);
    tester.view.viewPadding = tester.view.padding;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userCacheProvider.overrideWith(
            () => _UserCache({
              scout: UserProfile(pubkey: scout, displayName: 'Scout'),
            }),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showUserProfileSheet(
                  context,
                  scout,
                  initiallyExpanded: true,
                ),
                child: const Text('Open profile'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open profile'));
    await tester.pumpAndSettle();
    final viewport = find.byType(SingleChildScrollView).first;
    expect(
      tester.getBottomRight(find.byType(ProfileSheetLayout)),
      const Offset(466, 678),
    );
    final padding = tester.widget<SingleChildScrollView>(viewport).padding!;
    expect(padding.resolve(TextDirection.ltr).bottom, 34);
    expect(padding.resolve(TextDirection.ltr).right, 76);
    expect(find.byType(NativeProfileSheet), findsOneWidget);
    final close = find.byKey(const ValueKey('buzz-sheet-ios-glass-close'));
    expect(close, findsNothing);
    expect(request['allowRailClose'], true);
    Future<void> moveClose(bool rail) async {
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('railOwnership', {'id': request['id'], 'inRail': rail}),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    tester.view.physicalSize = const Size(669, 951);
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
      top: 82,
    );
    await moveClose(false);
    expect(close, findsOneWidget);
    tester.view.physicalSize = const Size(678, 466);
    tester.view.padding = tester.view.viewPadding = const FakeViewPadding(
      left: 76,
    );
    await moveClose(true);
    expect(close, findsNothing);
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('railClose', {'id': request['id']}),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(find.byType(NativeProfileSheet), findsNothing);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'agent sheet keeps scroll content inside landscape and bottom insets',
    (tester) async {
      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(padding: EdgeInsets.fromLTRB(24, 0, 32, 18)),
              child: Scaffold(
                body: ProfileSheetLayout(
                  agent: true,
                  hero: Text('Agent'),
                  body: Text('Last field'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final view = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView).first,
      );
      expect(view.padding, const EdgeInsets.fromLTRB(24, 60, 32, 0));
      final bottom = tester.getBottomLeft(find.byWidget(view)).dy;
      expect(
        bottom,
        lessThanOrEqualTo(tester.getSize(find.byType(Scaffold)).height - 18),
      );
    },
  );

  testWidgets(
    'sheet opens at the end of the header and expands before scrolling',
    (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            userCacheProvider.overrideWith(
              () => _UserCache({
                scout: UserProfile(
                  pubkey: scout,
                  displayName: 'Scout',
                  nip05Handle: 'scout',
                  about: List.filled(12, 'Profile description').join('\n'),
                  avatarUrl:
                      'data:image/svg+xml,%3Csvg%20xmlns=%22http://www.w3.org/2000/svg%22%20viewBox=%220%200%201%201%22/%3E',
                ),
              }),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showUserProfileSheet(context, scout),
                  child: const Text('Open profile'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open profile'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Thinking'), findsNothing);
      expect(find.byType(NavigationBackdrop), findsNothing);
      final artwork = find.descendant(
        of: find.byKey(const ValueKey('profile-artwork-backdrop')),
        matching: find.byType(AvatarImageContent),
      );
      final portrait = find.descendant(
        of: find.byKey(const ValueKey('selected-profile-avatar')),
        matching: find.byType(AvatarImageContent),
      );
      expect(tester.getSize(artwork), tester.getSize(portrait));
      expect(
        tester.widget<AvatarImageContent>(artwork).imageUrl,
        tester.widget<AvatarImageContent>(portrait).imageUrl,
      );
      final cache = ProviderScope.containerOf(
        tester.element(find.byType(UserProfileSheet)),
      ).read(userStatusCacheProvider.notifier);
      final viewport = find.byType(SingleChildScrollView).first;
      final baseline = tester.getSize(viewport).height;
      cache.updateStatus(
        scout,
        const UserStatus(text: 'On a walk', emoji: '🌳', updatedAt: 1),
      );
      await tester.pumpAndSettle();
      expect(find.text('🌳 On a walk'), findsOneWidget);
      final oneLine = tester.getSize(viewport).height;
      expect(oneLine, greaterThan(baseline));
      cache.updateStatus(
        scout,
        const UserStatus(
          text: 'On a walk\nBack after lunch and available for questions later',
          emoji: '🌳',
          updatedAt: 2,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.getSize(viewport).height, closeTo(oneLine, .001));
      final ticker = tester
          .widgetList<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .singleWhere(
            (view) =>
                view.scrollDirection == Axis.horizontal &&
                view.controller != null,
          );
      await tester.pump(const Duration(milliseconds: 100));
      final start = ticker.controller!.offset;
      await tester.pump(const Duration(seconds: 1));
      expect(ticker.controller!.offset - start, closeTo(24, .1));
      cache.updateStatus(scout, null);
      await tester.pumpAndSettle();
      expect(find.text('🌳 On a walk'), findsNothing);
      expect(tester.getSize(viewport).height, closeTo(baseline, .001));
      expect(
        tester.getTopLeft(find.text('About')).dy,
        greaterThan(tester.getBottomLeft(viewport).dy),
      );
      final initialRect = tester.getRect(portrait);
      await tester.tap(portrait);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final enlarged = find.byKey(const ValueKey('enlarged-profile-portrait'));
      double visibleWidth() {
        final box = tester.renderObject<RenderBox>(enlarged);
        return (box.localToGlobal(Offset(box.size.width, 0)) -
                box.localToGlobal(Offset.zero))
            .distance;
      }

      final halfway = visibleWidth();
      await tester.pumpAndSettle();
      expect(halfway, greaterThan(initialRect.width));
      expect(visibleWidth(), greaterThan(halfway));
      expect(
        find.descendant(of: enlarged, matching: find.byType(ClipOval)),
        findsWidgets,
      );
      await tester.drag(enlarged, const Offset(0, 120));
      await tester.pumpAndSettle();
      expect(enlarged, findsNothing);
      expect(tester.getSize(portrait), initialRect.size);
      final sheet = tester.widget<DraggableScrollableSheet>(
        find.byType(DraggableScrollableSheet),
      );
      expect(sheet.controller!.size, closeTo(1, .001));
      expect(find.byType(NavigationBackdrop), findsOneWidget);
      final scroll = tester.widget<SingleChildScrollView>(viewport).controller!;
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      scroll.jumpTo(0);
      await tester.pump();
      final details = find.text('About');
      double headerOpacity() => tester
          .widget<Opacity>(
            find
                .ancestor(
                  of: find.byType(NavigationBackdrop),
                  matching: find.byType(Opacity),
                )
                .first,
          )
          .opacity;
      expect(headerOpacity(), 0);
      final detailsTop = tester.getTopLeft(details).dy;
      await tester.drag(viewport, const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(details).dy, lessThan(detailsTop));
      expect(headerOpacity(), greaterThan(0));
      final navigationName = find.byKey(
        const ValueKey('profile-navigation-name'),
      );
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump();
      expect(navigationName, findsNothing);
      scroll.jumpTo(0);
      await tester.pump();
      expect(navigationName, findsNothing);
      expect(sheet.controller!.size, closeTo(1, .001));
    },
  );

  testWidgets('a supplied context follows profile changes while open', (
    tester,
  ) async {
    final cache = _UserCache({
      scout: UserProfile(pubkey: scout, displayName: 'Scout'),
      other: UserProfile(pubkey: other, displayName: 'Scout'),
    });
    final verified = _VerifiedProfiles();
    late IdentityNames opened;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userCacheProvider.overrideWith(() => cache),
          verifiedProfilesProvider.overrideWith(() => verified),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Consumer(
            builder: (context, ref, _) {
              // The opener's context: both Scouts, so each has a suffix.
              opened = ref.read(identityNameSourcesProvider).scope([
                scout,
                other,
              ]);
              return Scaffold(
                body: UserProfileSheet(
                  pubkey: scout,
                  names: Provider.autoDispose<IdentityNames>(
                    (ref) => opened.withSources(
                      ref.watch(identityNameSourcesProvider),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();
    final suffixed = opened.labelFor(scout);
    expect(suffixed, startsWith('Scout · '));
    expect(find.text(suffixed), findsOneWidget);

    // The other Scout renames. The open sheet resolves the opener's context
    // against live facts, so its label no longer needs the suffix.
    cache.replace(UserProfile(pubkey: other, displayName: 'Renamed'));
    await tester.pump();
    expect(find.text('Scout'), findsOneWidget);
    expect(find.text(suffixed), findsNothing);

    // A community full name becomes the title, replacing the display name.
    for (final checked in [true, false]) {
      verified.replace({
        scout: VerifiedProfile(
          displayName: 'Scout',
          username: 'scout',
          fullName: 'Scout Example',
          issuerLabel: 'Block',
          verifiedAt: 1000000,
          checked: checked,
          multipleIssuers: false,
        ),
      });
      await tester.pump();
      final title = find.text('Scout Example');
      expect(title, findsOneWidget);
      expect(find.text('Scout'), findsNothing);
      expect(find.byKey(const ValueKey('verified-mark')), findsNothing);
      expect(find.textContaining('Name verified'), findsNothing);
      expect(find.textContaining('Last verified'), findsNothing);
      expect(find.textContaining('current account access'), findsNothing);
    }
    verified.replace({});
    await tester.pump();
    expect(find.text('Scout Example'), findsNothing);
    expect(find.text('Scout'), findsOneWidget);
  });
}
