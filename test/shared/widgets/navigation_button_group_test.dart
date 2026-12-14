import 'dart:async';

import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/buzz_navigation_metrics.dart';
import 'package:buzz/shared/widgets/frosted_app_bar.dart';
import 'package:buzz/shared/widgets/frosted_scaffold.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz/shared/widgets/ios_glass_navigation_button.dart';
import 'package:buzz/shared/widgets/navigation_button_group.dart';
import 'package:buzz/shared/widgets/navigation_icon_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

NavigationIconButton _icon(String label, [VoidCallback? onPressed]) =>
    NavigationIconButton(
      icon: IosGlassNavigationIcon.search,
      materialIcon: BuzzIcons.search,
      semanticLabel: label,
      onPressed: onPressed ?? () {},
    );

void main() {
  group('joinNavigationButtons', () {
    test('joins neighbouring icon buttons and drops the spacer', () {
      final joined = joinNavigationButtons([
        _icon('Filter'),
        const SizedBox(width: Grid.xs),
        _icon('Search'),
      ]);
      expect(joined, hasLength(1));
      final group = joined.single as NavigationButtonGroup;
      expect(group.items.map((item) => item.semanticLabel), [
        'Filter',
        'Search',
      ]);
    });

    test('leaves a lone icon button and anything else on its own', () {
      const avatar = SizedBox.square(dimension: 44, child: Placeholder());
      final joined = joinNavigationButtons([
        _icon('Search'),
        const SizedBox(width: Grid.xs),
        _icon('Inbox'),
        const SizedBox(width: Grid.xs),
        avatar,
      ]);
      expect(joined, hasLength(3));
      expect(joined[0], isA<NavigationButtonGroup>());
      expect(joined[1], isA<SizedBox>());
      expect(joined[2], same(avatar));
      final single = _icon('Search');
      expect(joinNavigationButtons([single]), [single]);
    });

    test('iOS actions reach in by their joined width', () {
      expect(
        iosNavigationActionsExtent([
          _icon('A'),
          const SizedBox(width: Grid.xs),
          _icon('B'),
        ]),
        2 * buzzNavigationActionSize,
      );
      expect(
        iosNavigationActionsExtent([
          const SizedBox.square(dimension: 44, child: Placeholder()),
          const SizedBox(width: Grid.xs),
          _icon('Search'),
        ]),
        2 * buzzNavigationActionSize + Grid.xs,
      );
    });

    test('a button between two others breaks the run', () {
      final joined = joinNavigationButtons([
        _icon('A'),
        const SizedBox(width: Grid.xs),
        TextButton(onPressed: () {}, child: const Text('Done')),
        const SizedBox(width: Grid.xs),
        _icon('B'),
      ]);
      expect(joined.whereType<NavigationButtonGroup>(), isEmpty);
      expect(joined, hasLength(5));
    });
  });

  testWidgets(
    'Android header draws neighbouring icons as one pill of round-button '
    'height, each half its own button',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final pressed = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Stack(
            children: [
              FrostedAppBar(
                title: const Text('Messages'),
                actions: [
                  _icon('Messages options', () => pressed.add('options')),
                  const SizedBox(width: Grid.xs),
                  _icon('Search', () => pressed.add('search')),
                ],
              ),
            ],
          ),
        ),
      );
      final pill = find.byType(NavigationButtonGroup);
      expect(pill, findsOneWidget);
      expect(
        tester.getSize(pill),
        const Size(
          2 * androidNavigationActionSize,
          androidNavigationActionSize,
        ),
      );
      await tester.tap(find.byTooltip('Messages options'));
      await tester.tap(find.byTooltip('Search'));
      expect(pressed, ['options', 'search']);
      // Still two separate buttons to a screen reader.
      for (final label in ['Messages options', 'Search']) {
        expect(
          tester.getSemantics(find.byTooltip(label)),
          isSemantics(tooltip: label, isButton: true),
        );
      }
      semantics.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  group('iOS glass pill', () {
    late List<int> created;
    late Map<int, List<String>> sent;

    setUp(() {
      created = [];
      sent = {};
    });

    void mockPlatformViews(WidgetTester tester) {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          final id = (call.arguments as Map)['id'] as int;
          created.add(id);
          final channel = MethodChannel(
            '${NavigationButtonGroup.viewType}/$id',
          );
          messenger.setMockMethodCallHandler(channel, (call) async {
            sent.putIfAbsent(id, () => []).add(call.method);
            return null;
          });
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
    }

    // Delivers a press from the native view, as UIKit would.
    Future<void> nativePress(WidgetTester tester, int viewId, int index) =>
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          '${NavigationButtonGroup.viewType}/$viewId',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('pressed', index),
          ),
          (_) {},
        );

    testWidgets(
      'a covering route keeps the native view offstage and alive, so it '
      'comes back as the same view',
      (tester) async {
        mockPlatformViews(tester);
        final presses = <String>[];
        final dark = ValueNotifier(false);
        addTearDown(dark.dispose);
        final navigator = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          ValueListenableBuilder<bool>(
            valueListenable: dark,
            builder: (context, isDark, _) => MaterialApp(
              navigatorKey: navigator,
              theme: isDark ? AppTheme.dark() : AppTheme.light(),
              home: Center(
                child: NavigationButtonGroup(
                  items: [
                    _icon(
                      'Messages options',
                      () => presses.add('options'),
                    ).groupItem,
                    _icon('Search', () => presses.add('search')).groupItem,
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(created, hasLength(1));
        final first = created.single;
        expect(sent[first], ['setAppearance']);
        await nativePress(tester, first, 1);
        expect(presses, ['search']);

        unawaited(
          navigator.currentState!.push(
            MaterialPageRoute<void>(builder: (_) => const SizedBox()),
          ),
        );
        await tester.pumpAndSettle();
        // Offstage: not painted, so the native view leaves the screen.
        expect(find.byType(UiKitView), findsNothing);
        expect(find.byType(UiKitView, skipOffstage: false), findsOneWidget);
        // It stays alive and keeps up with the theme while covered.
        dark.value = true;
        await tester.pumpAndSettle();
        expect(sent[first]!.length, greaterThan(1));
        expect(sent[first]!.toSet(), {'setAppearance'});

        navigator.currentState!.pop();
        await tester.pumpAndSettle();
        // Re-creating native views as a route pops can empty iOS's
        // accessibility tree, so the same view comes back.
        expect(created, [first]);
        await nativePress(tester, first, 0);
        expect(presses, ['search', 'options']);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'the collapsed title keeps clear of the pill, not of two circles and a '
      'gap, at 1.5x text',
      (tester) async {
        mockPlatformViews(tester);
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.light(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(1.5)),
                child: child!,
              ),
              home: IosNavigationMetricsHost(
                child: FrostedScaffold(
                  appBar: FrostedAppBar(
                    nativeTitle: 'Messages',
                    nativeLargeTitle: true,
                    nativeLargeTitleWithActions: true,
                    actions: [
                      _icon('Messages options'),
                      const SizedBox(width: Grid.xs),
                      _icon('Search'),
                    ],
                  ),
                  body: const SizedBox.expand(),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final bar = tester.widget<IosNavigationBar>(
          find.byType(IosNavigationBar),
        );
        expect(
          bar.compactTitleClearance,
          Grid.xxs + 2 * buzzNavigationActionSize,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'a changed label makes a new native view so VoiceOver hears it',
      (tester) async {
        mockPlatformViews(tester);
        Widget pill(String label) => MaterialApp(
          theme: AppTheme.light(),
          home: Center(
            child: NavigationButtonGroup(
              items: [_icon(label).groupItem, _icon('Search').groupItem],
            ),
          ),
        );
        await tester.pumpWidget(pill('Activity'));
        await tester.pump();
        expect(created, hasLength(1));
        await tester.pumpWidget(pill('Activity, unread items'));
        await tester.pump();
        expect(created, hasLength(2));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  });
}
