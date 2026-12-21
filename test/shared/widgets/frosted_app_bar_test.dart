import 'package:buzz/shared/theme/expressive.dart';
import 'package:buzz/shared/widgets/navigation_backdrop.dart';
import 'package:flutter/services.dart';
import 'package:duo_kit/duo_kit.dart';
import 'package:buzz/shared/widgets/duo_toolbar.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/frosted_scaffold.dart';
import 'package:buzz/shared/widgets/frosted_scroll_under_scope.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  testWidgets(
    'Duo cover uses the chat chip while landscape and regular phones stack',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final (size, rail, inline) in [
        (const Size(466, 678), true, true),
        (const Size(951, 669), true, false),
        (const Size(390, 844), false, false),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.light(),
              home: DuoToolbarScope(
                active: true,
                strip: rail
                    ? FoldStrip(
                        side: FoldStripSide.right,
                        rect: Rect.fromLTWH(
                          size.width - 80,
                          0,
                          80,
                          size.height,
                        ),
                        topClearance: 170,
                        bottomClearance: 0,
                        isClearanceEstimated: true,
                      )
                    : null,
                contentInsets: EdgeInsets.only(right: rail ? 80 : 0),
                child: const FrostedScaffold(
                  appBar: FrostedAppBar(
                    nativeTitle: 'Chat',
                    nativeTitleAvatars: [IosNavigationAction(label: 'Chat')],
                  ),
                  body: SizedBox.expand(),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final params =
            tester
                    .widget<UiKitView>(find.byType(UiKitView).first)
                    .creationParams!
                as Map;
        expect(params['inlinePortrait'], inline);
        expect(params['coverPortrait'], inline);
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('Duo uses native pane treatment while title stays in content', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    try {
      for (final left in [false, true]) {
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.light(),
              home: DuoToolbarScope(
                active: true,
                strip: FoldStrip(
                  side: left ? FoldStripSide.left : FoldStripSide.right,
                  rect: Rect.fromLTWH(left ? 0 : 700, 0, 100, 600),
                  topClearance: 170,
                  bottomClearance: 0,
                  isClearanceEstimated: true,
                ),
                contentInsets: EdgeInsets.only(
                  left: left ? 100 : 0,
                  right: left ? 0 : 100,
                ),
                child: const FrostedScaffold(
                  appBar: FrostedAppBar(
                    nativeTitle: 'Solo',
                    nativeLargeTitle: true,
                  ),
                  body: SizedBox.expand(key: ValueKey('pane-body')),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(BackdropFilter), findsNothing);
        final header = tester.getRect(find.byType(IosNavigationBar));
        expect(header.left, 0);
        expect(header.right, 800);
        expect(
          tester
              .widget<IosNavigationBar>(find.byType(IosNavigationBar))
              .titleInsets,
          EdgeInsets.only(left: left ? 100 : 0, right: left ? 0 : 100),
        );
        final body = tester.getRect(find.byKey(const ValueKey('pane-body')));
        expect(body.left, left ? 100 : 0);
        expect(body.right, left ? 800 : 700);
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Duo keeps list actions in header and profile on aligned rail', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final active = ValueNotifier(true);
    final hasStrip = ValueNotifier(true);
    final listHeader = ValueNotifier(false);
    addTearDown(listHeader.dispose);
    addTearDown(active.dispose);
    addTearDown(hasStrip.dispose);
    var presses = 0;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => IosNavigationMetricsHost(
            child: MediaQuery(
              // The detail pane can be narrower than its window.
              data: MediaQuery.of(context).copyWith(size: const Size(400, 600)),
              child: child!,
            ),
          ),
          theme: AppTheme.light(),
          home: ListenableBuilder(
            listenable: Listenable.merge([active, hasStrip, listHeader]),
            builder: (context, _) => DuoToolbarScope(
              active: active.value,
              strip: hasStrip.value
                  ? const FoldStrip(
                      side: FoldStripSide.right,
                      rect: Rect.fromLTWH(700, 0, 100, 600),
                      topClearance: 170,
                      bottomClearance: 0,
                      isClearanceEstimated: true,
                    )
                  : null,
              child: Stack(
                children: [
                  FrostedAppBar(
                    nativeLargeTitle: listHeader.value,
                    nativeLeading: IosNavigationAction(
                      label: 'Community',
                      keepInHeaderOnDuo: !listHeader.value,
                      onPressed: () => presses++,
                    ),
                    nativeActions: [
                      IosNavigationAction(
                        label: 'Search',
                        keepInHeaderOnDuo: true,
                        onPressed: () => presses++,
                      ),
                      IosNavigationAction(
                        label: 'Inbox',
                        keepInHeaderOnDuo: true,
                        onPressed: () => presses++,
                      ),
                      IosNavigationAction(
                        label: 'Profile',
                        onPressed: () => presses++,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    for (final (index, label) in ['Profile'].indexed) {
      final control = find.byKey(ValueKey('duo-toolbar-$label'));
      expect(tester.getTopLeft(control), Offset(694, 118 + index * 60));
      expect(tester.getSize(control).height, 44);
      final view = tester.widget<UiKitView>(
        find.descendant(of: control, matching: find.byType(UiKitView)),
      );
      expect(view.creationParams, containsPair('standaloneControl', true));
      await _nativeAction(tester, control, 910 + index, 'leading');
    }
    expect(presses, 1);
    final header = tester
        .widgetList<IosNavigationBar>(find.byType(IosNavigationBar))
        .singleWhere((bar) => !bar.standaloneControl);
    expect(header.horizontalControls, isTrue);

    expect(header.alwaysFrosted, isTrue);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(tester.getSize(find.byWidget(header)).height, 68);
    expect(frostedAppBarHeight(tester.element(find.byWidget(header))), 68);
    expect(header.centerTitleInPane, isTrue);
    expect(header.leading!.label, 'Community');
    expect(header.actions.map((action) => action.label), ['Search', 'Inbox']);
    listHeader.value = true;
    await tester.pump();
    final listNavigation = tester.widget<IosNavigationBar>(
      find.byType(IosNavigationBar).first,
    );
    expect(listNavigation.horizontalControls, isTrue);
    expect(listNavigation.largeTitle, isTrue);
    expect(listNavigation.leading, isNull);
    listHeader.value = false;
    await tester.pump();

    final toolbarContext = tester.element(find.byType(FrostedAppBar));
    final view = View.of(toolbarContext);
    final windowSize = view.physicalSize / view.devicePixelRatio;
    IosNavigationMetrics.updateRail(toolbarContext, {
      'centerX': 740,
      'topClearance': 205,
      'windowWidth': windowSize.width,
      'windowHeight': windowSize.height,
    });
    await tester.pump();
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('duo-toolbar-Profile'))).dx,
      694,
    );
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('duo-toolbar-Profile'))).dy,
      118,
    );
    // A measurement from another pose must not move the current controls.
    IosNavigationMetrics.updateRail(toolbarContext, {
      'centerX': 500,
      'topClearance': 300,
      'windowWidth': windowSize.height,
      'windowHeight': windowSize.width,
    });
    await tester.pump();
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('duo-toolbar-Profile'))).dx,
      694,
    );
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('duo-toolbar-Profile'))).dy,
      118,
    );
    active.value = false;
    await tester.pump();
    expect(find.byKey(const ValueKey('duo-toolbar-Profile')), findsNothing);
    active.value = true;
    hasStrip.value = false;
    await tester.pump();
    expect(find.byType(IosNavigationBar), findsOneWidget);
    final restored = tester.widget<IosNavigationBar>(
      find.byType(IosNavigationBar),
    );
    expect(restored.centerTitleInPane, isFalse);
    expect(find.byKey(const ValueKey('duo-navigation-backdrop')), findsNothing);
    expect(restored.leading!.label, 'Community');
    expect(restored.actions.map((action) => action.label), [
      'Search',
      'Inbox',
      'Profile',
    ]);
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Duo Back follows pushed routes and action menus remain usable', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final navigator = GlobalKey<NavigatorState>();
    var chosen = false;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          navigatorKey: navigator,
          theme: AppTheme.light(),
          builder: (context, child) => DuoToolbarScope(
            strip: const FoldStrip(
              side: FoldStripSide.right,
              rect: Rect.fromLTWH(700, 0, 100, 600),
              topClearance: 170,
              bottomClearance: 0,
              isClearanceEstimated: true,
            ),
            active: true,
            child: child!,
          ),
          home: const Stack(children: [FrostedAppBar(nativeTitle: 'Home')]),
        ),
      ),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => Stack(
          children: [
            FrostedAppBar(
              nativeTitle: 'Conversation',
              nativeActions: [
                IosNavigationAction(
                  label: 'Options',
                  children: [
                    IosNavigationAction(
                      label: 'Choose assistant',
                      onPressed: () => chosen = true,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('duo-toolbar-Back'))).dy,
      118,
    );
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('duo-toolbar-Options'))).dy,
      178,
    );
    await _nativeAction(
      tester,
      find.byKey(const ValueKey('duo-toolbar-Options')),
      920,
      'leading.0',
    );
    expect(chosen, isTrue);
    await _nativeAction(
      tester,
      find.byKey(const ValueKey('duo-toolbar-Back')),
      921,
      'leading',
    );
    await tester.pumpAndSettle();
    expect(navigator.currentState!.canPop(), isFalse);
    expect(find.byKey(const ValueKey('duo-toolbar-Back')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('iOS conversations request a backdrop before scrolling', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Stack(
            children: [
              FrostedAppBar(
                title: Text('Alice'),
                nativeSubtitle: 'Online',
                alwaysFrosted: true,
              ),
            ],
          ),
        ),
      ),
    );
    final view = tester.widget<UiKitView>(find.byType(UiKitView));
    expect(view.creationParams, containsPair('alwaysFrosted', true));
    expect(view.creationParams, containsPair('subtitle', 'Online'));
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'conversation backdrop stays mounted across scroll and keyboard changes',
    (tester) async {
      final scrolled = ValueNotifier(false);
      addTearDown(scrolled.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: ValueListenableBuilder<bool>(
            valueListenable: scrolled,
            builder: (_, value, _) => FrostedScrollUnderScope(
              isScrolledUnder: value,
              child: const Stack(
                children: [
                  FrostedAppBar(
                    title: Text('Conversation'),
                    titleContentHeight: 104,
                    bottomHeight: 8,
                    nativeTitleAvatars: [IosNavigationAction(label: 'Alice')],
                    alwaysFrosted: true,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final backdrop = tester.element(find.byType(NavigationBackdrop));
      expect(tester.getSize(find.byType(NavigationBackdrop)).height, 128);
      expect(
        find.descendant(
          of: find.byType(NavigationBackdrop),
          matching: find.text('Conversation'),
        ),
        findsNothing,
      );
      final initial = tester
          .widget<Container>(
            find.byKey(const ValueKey('frosted-app-bar-background')),
          )
          .decoration;
      addTearDown(tester.view.reset);
      for (final under in [true, false, true, false]) {
        scrolled.value = under;
        tester.view.viewInsets = FakeViewPadding(bottom: under ? 300 : 0);
        await tester.pump();
        expect(tester.element(find.byType(NavigationBackdrop)), same(backdrop));
        expect(
          tester
              .widget<Container>(
                find.byKey(const ValueKey('frosted-app-bar-background')),
              )
              .decoration,
          initial,
        );
      }
    },
  );

  testWidgets('title row and reported height grow with accessible text', (
    tester,
  ) async {
    const titleStyle = TextStyle(fontSize: 22, height: 1.3);
    late double reportedHeight;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Builder(
            builder: (context) {
              reportedHeight = frostedAppBarHeight(
                context,
                titleStyle: titleStyle,
              );
              return const Stack(
                children: [
                  FrostedAppBar(title: Text('Search'), titleStyle: titleStyle),
                ],
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final clip = find.descendant(
      of: find.byType(FrostedAppBar),
      matching: find.byType(ClipRect),
    );
    expect(reportedHeight, greaterThan(48));
    expect(tester.getSize(clip).height, closeTo(reportedHeight, 0.01));
    expect(tester.getSize(find.text('Search')).height, greaterThan(48));
    expect(tester.takeException(), isNull);
  });

  testWidgets('custom multi-line title height matches reported height', (
    tester,
  ) async {
    const titleContentHeight = 64.0;
    late double reportedHeight;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) {
            reportedHeight = frostedAppBarHeight(
              context,
              titleContentHeight: titleContentHeight,
            );
            return const Stack(
              children: [
                FrostedAppBar(
                  titleContentHeight: titleContentHeight,
                  title: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [Text('Title'), Text('Subtitle')],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final clip = find.descendant(
      of: find.byType(FrostedAppBar),
      matching: find.byType(ClipRect),
    );
    expect(tester.getSize(clip).height, closeTo(reportedHeight, 0.01));
    expect(reportedHeight, closeTo(titleContentHeight + Grid.xs, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('centers a title between asymmetric navigation controls', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: const Stack(
          children: [
            FrostedAppBar(
              centerTitle: true,
              leading: SizedBox(width: 48, height: 48),
              title: Text('Profile', key: ValueKey('centered-title')),
              actions: [SizedBox(width: 96, height: 48)],
            ),
          ],
        ),
      ),
    );

    final titleRect = tester.getRect(
      find.byKey(const ValueKey('centered-title')),
    );
    expect(
      titleRect.center.dx,
      closeTo(
        tester.view.physicalSize.width / tester.view.devicePixelRatio / 2,
        0.01,
      ),
    );
  });

  group('a centered title between uneven controls', () {
    const leadingKey = ValueKey('uneven-leading');
    const actionsKey = ValueKey('uneven-actions');
    const titleKey = ValueKey('uneven-title');

    Future<void> pumpUnevenBar(
      WidgetTester tester, {
      required double width,
      double textScale = 1,
      // Test glyphs are square, so each letter is as wide as the font size.
      String title = 'Chats',
      bool fillWidth = false,
    }) async {
      tester.view.physicalSize =
          Size(width, 800) * tester.view.devicePixelRatio;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: MediaQuery(
            data: MediaQueryData(
              size: Size(width, 800),
              textScaler: TextScaler.linear(textScale),
            ),
            child: Stack(
              children: [
                FrostedAppBar(
                  centerTitle: true,
                  leading: const SizedBox(
                    key: leadingKey,
                    width: 48,
                    height: 48,
                  ),
                  title: fillWidth
                      ? SizedBox(
                          key: titleKey,
                          width: double.infinity,
                          child: Center(child: Text(title)),
                        )
                      : Text(title, key: titleKey),
                  actions: const [
                    SizedBox(key: actionsKey, width: 104, height: 48),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    bool clipped(WidgetTester tester) => tester
        .renderObject<RenderParagraph>(
          find.descendant(
            of: find.byKey(titleKey),
            matching: find.byType(RichText),
          ),
        )
        .didExceedMaxLines;

    void expectClearOfControls(WidgetTester tester) {
      final title = tester.getRect(find.byKey(titleKey));
      expect(
        title.left,
        greaterThanOrEqualTo(
          tester.getRect(find.byKey(leadingKey)).right + Grid.xs - 0.01,
        ),
      );
      expect(
        title.right,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(actionsKey)).left - Grid.xs + 0.01,
        ),
      );
    }

    testWidgets('stays exactly centered when it fits', (tester) async {
      await pumpUnevenBar(tester, width: 402, title: 'Chat');

      expect(
        tester.getRect(find.byKey(titleKey)).center.dx,
        closeTo(201, 0.01),
      );
      expect(clipped(tester), isFalse);
    });

    testWidgets('keeps a width-filling title centered', (tester) async {
      // Like a conversation title that centers its own content: it fills the
      // room it's given, so it keeps equal margins rather than shifting
      // toward the narrower side.
      await pumpUnevenBar(tester, width: 402, title: 'Chat', fillWidth: true);

      expect(tester.takeException(), isNull);
      final title = tester.getRect(find.byKey(titleKey));
      expect(title.center.dx, closeTo(201, 0.01));
      // Equal margins: as far from the actions as from the bar's left edge.
      expect(
        tester.getRect(find.byKey(actionsKey)).left - title.right,
        closeTo(Grid.xs, 0.01),
      );
      expectClearOfControls(tester);
      expect(tester.getRect(find.text('Chat')).center.dx, closeTo(201, 0.01));
    });

    group('when only its controls change width', () {
      // The controls rebuild on their own, so only the title row lays out
      // again, and the titles have to hear about the new room from it.
      Widget control(ValueListenable<double> width, Key key) =>
          ValueListenableBuilder<double>(
            valueListenable: width,
            builder: (_, width, _) =>
                SizedBox(key: key, width: width, height: 48),
          );

      Future<void> pumpBar(
        WidgetTester tester, {
        required ValueListenable<double> leading,
        required ValueListenable<double> actions,
        Widget? title,
        FrostedCollapsingTitle? collapsingTitle,
      }) async {
        tester.view.physicalSize =
            Size(400, 800) * tester.view.devicePixelRatio;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(),
            home: MediaQuery(
              data: const MediaQueryData(size: Size(400, 800)),
              child: Stack(
                children: [
                  FrostedAppBar(
                    centerTitle: true,
                    leading: control(leading, leadingKey),
                    title: title,
                    collapsingTitle: collapsingTitle,
                    bottomHeight: 56,
                    actions: [control(actions, actionsKey)],
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      testWidgets('a width-filling title stays centered', (tester) async {
        final leading = ValueNotifier(80.0);
        final actions = ValueNotifier(80.0);
        await pumpBar(
          tester,
          leading: leading,
          actions: actions,
          title: const SizedBox(
            key: titleKey,
            width: double.infinity,
            child: Center(child: Text('Chat')),
          ),
        );
        expect(
          tester.getRect(find.byKey(titleKey)).center.dx,
          closeTo(200, 0.01),
        );
        // The same total width, split unevenly: the free room is unchanged,
        // but the equal margins aren't.
        leading.value = 20;
        actions.value = 140;
        await tester.pumpAndSettle();
        expect(
          tester.getRect(find.byKey(titleKey)).center.dx,
          closeTo(200, 0.01),
        );
        expectClearOfControls(tester);
      });

      testWidgets('a collapsing title keeps clear of them', (tester) async {
        final leading = ValueNotifier(48.0);
        final actions = ValueNotifier(48.0);
        await pumpBar(
          tester,
          leading: leading,
          actions: actions,
          collapsingTitle: const FrostedCollapsingTitle(
            progress: 0.9,
            restHeight: 56,
            child: Text('A long collapsing title', key: titleKey),
          ),
        );
        expectClearOfControls(tester);
        actions.value = 160;
        await tester.pumpAndSettle();
        expectClearOfControls(tester);
        leading.value = 120;
        await tester.pumpAndSettle();
        expectClearOfControls(tester);
      });
    });

    testWidgets('shows in full on a narrow phone', (tester) async {
      await pumpUnevenBar(tester, width: 320);

      expect(clipped(tester), isFalse);
      expectClearOfControls(tester);
    });

    testWidgets('shows in full at large text', (tester) async {
      await pumpUnevenBar(tester, width: 402, textScale: 1.6);

      expect(clipped(tester), isFalse);
      expectClearOfControls(tester);
    });

    testWidgets('truncates but never disappears when space runs out', (
      tester,
    ) async {
      await pumpUnevenBar(tester, width: 320, textScale: 3, title: 'Messages');

      expect(clipped(tester), isTrue);
      expect(tester.getSize(find.byKey(titleKey)).width, greaterThan(40));
      expectClearOfControls(tester);
    });
  });

  testWidgets('uses the UIKit navigation bar back action on iOS', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const Stack(
                    children: [
                      FrostedAppBar(
                        title: Text(
                          'Destination',
                          key: ValueKey('destination-title'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    final nativeView = tester.widget<UiKitView>(find.byType(UiKitView));
    expect(nativeView.viewType, IosNavigationBar.viewType);
    final navigation = tester.widget<IosNavigationBar>(
      find.byType(IosNavigationBar),
    );
    expect(navigation.title, 'Destination');
    expect(navigation.onBack, isNotNull);
    navigation.onBack!();
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);
    expect(find.byType(IosNavigationBar), findsNothing);
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Android Back uses the round navigation surface', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const Stack(
                  children: [FrostedAppBar(title: Text('Destination'))],
                ),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    final backButton = tester.widget<IconButton>(
      find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == 'Back',
      ),
    );
    final colors = AppTheme.light().colorScheme;
    expect(backButton.color, colors.onSurface);
    expect(
      backButton.style?.backgroundColor?.resolve({}),
      expressiveAndroid ? const Color(0xfff5f5f6) : BuzzTokens.light.surfaceApp,
    );
    expect(backButton.style?.shape?.resolve({}), isA<CircleBorder>());
  });

  testWidgets('replaces native glass while a Flutter backdrop is active', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final suppressNativeView = ValueNotifier(false);
    addTearDown(suppressNativeView.dispose);
    var pressCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: IosGlassNavigationButton(
            icon: IosGlassNavigationIcon.back,
            semanticLabel: 'Back',
            onPressed: () => pressCount++,
            nativeViewSuppressed: suppressNativeView,
          ),
        ),
      ),
    );

    expect(find.byType(UiKitView), findsOneWidget);
    expect(
      find.byKey(const ValueKey('ios-glass-navigation-flutter-fallback')),
      findsNothing,
    );
    expect(find.bySemanticsLabel('Back'), findsNothing);

    suppressNativeView.value = true;
    await tester.pump();

    expect(find.byType(UiKitView), findsNothing);
    expect(
      find.byKey(const ValueKey('ios-glass-navigation-flutter-fallback')),
      findsOneWidget,
    );
    final fallbackFinder = find.bySemanticsLabel('Back');
    expect(fallbackFinder, findsOneWidget);
    final fallbackSemantics = tester.getSemantics(fallbackFinder);
    expect(fallbackSemantics.flagsCollection.isButton, isTrue);
    expect(
      fallbackSemantics.flagsCollection.isEnabled.toString(),
      'Tristate.isTrue',
    );
    expect(
      fallbackSemantics.getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
    );
    tester.binding.performSemanticsAction(
      SemanticsActionEvent(
        type: SemanticsAction.tap,
        viewId: tester.view.viewId,
        nodeId: fallbackSemantics.id,
      ),
    );
    await tester.pump();
    expect(pressCount, 1);

    suppressNativeView.value = false;
    await tester.pump();

    expect(find.byType(UiKitView), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'Android headers sharing a suppression notifier keep their own actions',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final suppressed = ValueNotifier(false);
      addTearDown(suppressed.dispose);
      final rebuildFirst = ValueNotifier(0);
      addTearDown(rebuildFirst.dispose);
      final navigator = GlobalKey<NavigatorState>();
      Finder call(String name, {bool skipOffstage = true}) =>
          find.byKey(ValueKey('call-$name'), skipOffstage: skipOffstage);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            navigatorKey: navigator,
            home: _SharedSuppressionPage(
              name: 'first',
              suppressed: suppressed,
              rebuild: rebuildFirst,
              action: true,
            ),
          ),
        ),
      );
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => _SharedSuppressionPage(
            name: 'second',
            suppressed: suppressed,
            action: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      rebuildFirst.value++;
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(call('second'), findsOneWidget);
      expect(call('first', skipOffstage: false), findsOneWidget);

      navigator.currentState!.pop();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(call('first'), findsOneWidget);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'iOS headers sharing a suppression notifier keep their own stand-ins',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final suppressed = ValueNotifier(false);
      addTearDown(suppressed.dispose);
      final navigator = GlobalKey<NavigatorState>();

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            navigatorKey: navigator,
            home: _SharedSuppressionPage(
              name: 'first',
              suppressed: suppressed,
              leading: true,
            ),
          ),
        ),
      );
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => _SharedSuppressionPage(
            name: 'second',
            suppressed: suppressed,
            leading: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      suppressed.value = true;
      await tester.pump();

      expect(tester.takeException(), isNull);
      for (final name in ['first', 'second']) {
        expect(
          find.byKey(ValueKey('leading-$name'), skipOffstage: false),
          findsOneWidget,
        );
      }
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );
}

/// A conversation-style page whose header, like every channel and thread
/// header, shares one suppression notifier with other mounted pages.
class _SharedSuppressionPage extends StatelessWidget {
  const _SharedSuppressionPage({
    required this.name,
    required this.suppressed,
    this.rebuild,
    this.action = false,
    this.leading = false,
  });

  final String name;
  final ValueListenable<bool> suppressed;
  final Listenable? rebuild;
  final bool action;
  final bool leading;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([rebuild]),
    builder: (context, _) => FrostedScaffold(
      appBar: FrostedAppBar(
        title: Text(name),
        nativeTitle: name,
        alwaysFrosted: true,
        nativeViewSuppressed: suppressed,
        leading: leading
            ? IconButton(
                key: ValueKey('leading-$name'),
                icon: const Icon(Icons.arrow_back),
                onPressed: () {},
              )
            : null,
        actions: [
          if (action)
            IconButton(
              key: ValueKey('call-$name'),
              icon: const Icon(Icons.call),
              onPressed: () {},
            ),
        ],
      ),
      body: Text('body $name'),
    ),
  );
}

Future<void> _nativeAction(
  WidgetTester tester,
  Finder control,
  int id,
  String action,
) async {
  final channel = MethodChannel('buzz/ios_navigation_bar/$id');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    channel,
    (_) async => null,
  );
  tester
      .widget<UiKitView>(
        find.descendant(of: control, matching: find.byType(UiKitView)),
      )
      .onPlatformViewCreated!(id);
  await tester.pump();
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall('action', action)),
    (_) {},
  );
  await tester.pump();
}
