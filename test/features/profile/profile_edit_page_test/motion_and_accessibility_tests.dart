part of '../profile_edit_page_test.dart';

void runProfileEditMotionAndAccessibilityTests() {
  testWidgets('photo editor remains usable on a compact large-type viewport', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 568);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [profileProvider.overrideWith(_FakeProfileNotifier.new)],
        child: const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(2)),
          child: ProfileEditPage(startInPhotoEditor: true),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('avatar-editor-scroll-view')),
      findsOneWidget,
    );

    await tester.drag(
      find.byKey(const ValueKey('avatar-editor-scroll-view')),
      const Offset(0, 1000),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('plays an animated avatar on the profile and image editor', (
    tester,
  ) async {
    const avatar =
        'https://relay.example/poster.png#buzz-anim=https%3A%2F%2Frelay.example%2Fanimation.png';
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          profileProvider.overrideWith(
            () => _FakeProfileNotifier(
              profile: const UserProfile(
                pubkey: 'aabb',
                displayName: 'Alice',
                about: 'Building Buzz',
                avatarUrl: avatar,
              ),
            ),
          ),
        ],
        child: const ProfileEditPage(),
      ),
    );
    await tester.pump();

    expect(find.byType(PlayingAvatarImage), findsOneWidget);
    expect(find.byType(ProgressiveAnimatedAvatar), findsOneWidget);

    await tester.tap(find.text('Edit Photo'));
    await tester.pump();
    expect(find.byType(PlayingAvatarImage), findsOneWidget);
    expect(find.byType(ProgressiveAnimatedAvatar), findsOneWidget);
  });

  testWidgets('shows only the animated-avatar poster with Reduce Motion', (
    tester,
  ) async {
    const avatar =
        'https://relay.example/poster.png#buzz-anim=https%3A%2F%2Frelay.example%2Fanimation.png';
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          profileProvider.overrideWith(
            () => _FakeProfileNotifier(
              profile: const UserProfile(
                pubkey: 'aabb',
                displayName: 'Alice',
                avatarUrl: avatar,
              ),
            ),
          ),
        ],
        child: const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: ProfileEditPage(),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(ProgressiveAnimatedAvatar), findsNothing);
    expect(
      tester.widget<AvatarImage>(find.byType(AvatarImage)).imageUrl,
      'https://relay.example/poster.png',
    );
  });

  testWidgets('uses high-contrast inverse colors for avatar action icons', (
    tester,
  ) async {
    final theme = AppTheme.dark();
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Row(
            children: [
              Expanded(
                child: AvatarEditorOptionButton(
                  icon: Icons.palette,
                  label: 'Inactive',
                  selected: false,
                  onTap: () {},
                ),
              ),
              Expanded(
                child: AvatarEditorOptionButton(
                  icon: Icons.face,
                  label: 'Active',
                  selected: true,
                  onTap: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    );

    expect(
      tester.widget<Icon>(find.byIcon(Icons.palette)).color,
      theme.colorScheme.onSurface,
    );
    expect(
      tester.widget<Icon>(find.byIcon(Icons.face)).color,
      theme.colorScheme.surface,
    );
    final selectedSemantics = tester.widget<Semantics>(
      find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == 'Active',
      ),
    );
    expect(selectedSemantics.properties.button, isTrue);
    expect(selectedSemantics.properties.selected, isTrue);
  });

  testWidgets('uses liquid-glass avatar rail icons on iOS', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(
      WidgetHelpers.testable(
        child: Row(
          children: [
            Expanded(
              child: AvatarEditorOptionButton(
                icon: Icons.palette,
                iosIcon: IosGlassNavigationIcon.palette,
                label: 'Background',
                selected: true,
                onTap: () {},
              ),
            ),
            Expanded(
              child: AvatarEditorOptionButton(
                icon: Icons.face,
                iosIcon: IosGlassNavigationIcon.emoji,
                label: 'Emoji',
                selected: false,
                onTap: () {},
              ),
            ),
          ],
        ),
      ),
    );

    final nativeIcons = tester
        .widgetList<UiKitView>(find.byType(UiKitView))
        .map((view) => view.creationParams as Map<String, Object>)
        .map((params) => params['icon'])
        .toList();
    expect(nativeIcons, containsAll(['palette', 'emoji']));
    final selectedControls = tester
        .widgetList<UiKitView>(find.byType(UiKitView))
        .map((view) => view.creationParams as Map<String, Object>)
        .where((params) => params['selected'] == true)
        .toList();
    expect(selectedControls.single['icon'], 'palette');
    expect(
      selectedControls.single['foregroundColor'],
      AppTheme.light().colorScheme.primary.toARGB32(),
    );
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('doubles the avatar rail icon-to-label spacing', (tester) async {
    await tester.pumpWidget(
      WidgetHelpers.testable(
        child: AvatarEditorOptionButton(
          icon: Icons.palette,
          label: 'Background',
          selected: false,
          onTap: () {},
        ),
      ),
    );

    final surface = find.byType(AnimatedContainer);
    expect(
      tester.getRect(find.text('Background')).top -
          tester.getRect(surface).bottom,
      avatarEditorOptionLabelGap,
    );
  });
}
