import 'package:buzz/features/profile/presence_cache_provider.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_sections/pin_shortcuts.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/shared/widgets/dm_header_cluster.dart';
import 'package:buzz/shared/widgets/dm_header_portrait.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:flutter/material.dart';
import 'package:buzz/shared/widgets/duo_toolbar.dart';
import 'package:buzz/shared/widgets/pin_shortcut_grid.dart';
import 'package:duo_kit/duo_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  testWidgets('selected DM ring opens around presence with rounded ends', (
    tester,
  ) async {
    final pane = ConversationPaneController()
      ..open('dm', (_) => const SizedBox());
    addTearDown(pane.dispose);
    final dm = Channel(
      id: 'dm',
      name: 'Alex',
      channelType: 'dm',
      participantPubkeys: const ['owner', 'peer'],
      description: '',
      createdBy: 'owner',
      createdAt: DateTime(2026),
      memberCount: 2,
      visibility: 'private',
      isMember: true,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          presentedPresenceProvider.overrideWithValue({'peer': 'online'}),
          presenceCacheProvider.overrideWith(_PinTestPresence.new),
        ],
        child: ConversationPaneScope(
          controller: pane,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: DuoToolbarScope(
                active: true,
                strip: null,
                showsAdjacentConversation: true,
                child: HomePins(
                  duoPins: true,
                  channels: [
                    dm,
                    Channel(
                      id: 'group',
                      name: 'Group',
                      channelType: 'dm',
                      participantPubkeys: const ['owner', 'peer', 'another'],
                      description: '',
                      createdBy: 'owner',
                      createdAt: DateTime(2026),
                      memberCount: 3,
                      visibility: 'private',
                      isMember: true,
                    ),
                  ],
                  viewer: 'owner',
                  label: (c) => c.name,
                  onOpen: (c) => pane.open(c.id, (_) => const SizedBox()),
                  onLongPress: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final halo = find.byKey(const ValueKey('selected-pin-ring'));
    expect(tester.widget<Opacity>(halo).opacity, .5);
    final mask = find
        .descendant(of: halo, matching: find.byType(ClipPath))
        .first;
    final size = tester.getSize(mask);
    final path = tester.widget<ClipPath>(mask).clipper!.getClip(size);
    final center = size.center(Offset.zero);
    expect(path.contains(Offset(center.dx, 1)), isTrue);
    expect(
      path.contains(center + Offset.fromDirection(.7854, center.dx - 1)),
      isFalse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Group'));
    await tester.pump();
    expect(
      find.descendant(of: halo, matching: find.byType(ImageFiltered)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: halo, matching: find.byType(DmHeaderCluster)),
      findsOneWidget,
    );
    final portraits = tester.widgetList<DmHeaderPortrait>(
      find.descendant(of: halo, matching: find.byType(DmHeaderPortrait)),
    );
    expect(portraits, hasLength(2));
    expect(portraits.every((portrait) => !portrait.animate), isTrue);
    pane.clear();
    await tester.pump();
    expect(halo, findsNothing);
  });
  testWidgets('closed Duo pins scroll under either side of the rail', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(466, 678);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final left in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DuoToolbarScope(
              key: ValueKey(left),
              active: true,
              strip: FoldStrip(
                side: left ? FoldStripSide.left : FoldStripSide.right,
                rect: Rect.fromLTWH(left ? 0 : 406, 0, 60, 678),
                topClearance: 100,
                bottomClearance: 0,
                isClearanceEstimated: false,
              ),
              contentInsets: EdgeInsets.only(
                left: left ? 60 : 0,
                right: left ? 0 : 60,
              ),
              child: PinShortcutGrid<String>(
                duoPins: true,
                items: List.generate(10, (i) => 'Pin $i'),
                label: (s) => s,
                idOf: (s) => s,
                onOpen: (_) {},
                onLongPress: (_) {},
                artwork: (_) => const Icon(Icons.chat),
                decorate: (_, child) => child,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final viewport = find.byType(SingleChildScrollView);
      expect(tester.getRect(viewport).left, 0);
      expect(tester.getRect(viewport).right, 466);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('Pin 0'))).dx,
        Grid.gutter + (left ? 60 : 0),
      );
      await tester.drag(viewport, const Offset(-800, 0));
      await tester.pumpAndSettle();
      expect(
        tester.getTopRight(find.byKey(const ValueKey('Pin 9'))).dx,
        466 - Grid.gutter - (left ? 0 : 60),
      );
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  testWidgets('open Duo pins scroll to the Messages pane edges', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(951, 669);
    addTearDown(tester.view.reset);
    var pins = List.generate(30, (i) => 'Pin $i');
    late StateSetter updatePins;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Align(
            alignment: Alignment.centerLeft,
            child: SizedBox(
              width: 360,
              child: DuoToolbarScope(
                active: true,
                strip: const FoldStrip(
                  side: FoldStripSide.right,
                  rect: Rect.fromLTWH(891, 0, 60, 669),
                  topClearance: 100,
                  bottomClearance: 0,
                  isClearanceEstimated: false,
                ),
                child: StatefulBuilder(
                  builder: (_, setState) {
                    updatePins = setState;
                    return PinShortcutGrid<String>(
                      duoPins: true,
                      items: pins,
                      label: (s) => s,
                      idOf: (s) => s,
                      onOpen: (_) {},
                      onLongPress: (_) {},
                      artwork: (id) =>
                          Icon(Icons.chat, key: ValueKey('$id-art')),
                      decorate: (_, child) => child,
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final viewport = find.byType(SingleChildScrollView);
    expect(tester.getRect(viewport).left, 0);
    expect(tester.getRect(viewport).right, 360);
    expect(find.byKey(const ValueKey('Pin 29-art')), findsNothing);
    expect(find.bySemanticsLabel('Open pinned Pin 29'), findsOneWidget);
    final first = tester.element(find.byKey(const ValueKey('Pin 0-art')));
    final position = tester
        .widget<SingleChildScrollView>(viewport)
        .controller!
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('Pin 29-art')), findsOneWidget);
    expect(
      tester.element(find.byKey(const ValueKey('Pin 0-art'))),
      same(first),
    );
    expect(
      tester.getTopRight(find.byKey(const ValueKey('Pin 29'))).dx,
      360 - Grid.gutter,
    );
    expect(find.byKey(const ValueKey('Pin 15-art')), findsNothing);
    updatePins(() => pins = pins.sublist(14, 17));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(position.pixels, 0);
    for (final id in pins) {
      expect(find.byKey(ValueKey('$id-art')), findsOneWidget);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  testWidgets(
    'pins appear only when there are conversation destinations',
    (tester) async {
      tester.view.physicalSize = const Size(420, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Channel channel(int index) => Channel(
        id: 'channel-$index',
        name: 'General $index',
        description: '',
        createdBy: 'owner',
        createdAt: DateTime(2026),
        memberCount: 1,
        visibility: 'open',
        channelType: 'stream',
        isMember: true,
      );
      String? held;
      var pins = <Channel>[];
      late StateSetter updatePins;
      final pane = ConversationPaneController();
      addTearDown(pane.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pinMemberSnapshotProvider.overrideWith(
              (ref, id) => [
                for (final key in ['alice', 'bob'])
                  ChannelMember(
                    pubkey: key,
                    role: 'member',
                    joinedAt: DateTime(2026),
                  ),
              ],
            ),
          ],
          child: ConversationPaneScope(
            controller: pane,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) {
                    updatePins = setState;
                    return HomePins(
                      channels: pins,
                      viewer: 'owner',
                      label: (c) => c.name,
                      onLongPress: (channel) => held = channel.id,
                      onOpen: (c) => pane.open(c.id, (_) => const SizedBox()),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.getSize(find.byType(HomePins)).height, 0);
      updatePins(() => pins = List.generate(5, channel));
      await tester.pump();
      expect(find.bySemanticsLabel(RegExp('Add pin, slot')), findsNothing);
      await tester.pump(const Duration(milliseconds: 90));
      final entering = find
          .descendant(
            of: find.byKey(const ValueKey('channel-0')),
            matching: find.byType(Transform),
          )
          .first;
      expect(tester.widget<Transform>(entering).transform.entry(0, 0), 0);
      await tester.pump(const Duration(milliseconds: 190));
      await tester.pump(const Duration(milliseconds: 90));
      expect(
        tester.widget<Transform>(entering).transform.entry(0, 0),
        inExclusiveRange(0, 1),
      );
      await tester.pumpAndSettle();
      final filled = find.bySemanticsLabel(RegExp('Open pinned General'));
      final first = find.byKey(const ValueKey('channel-0'));
      final last = find.byKey(const ValueKey('channel-4'));
      final viewport = find.descendant(
        of: find.byType(HomePins),
        matching: find.byType(Scrollable),
      );
      expect(tester.getRect(viewport).left, 0);
      expect(tester.getRect(viewport).right, 420);
      final rowTop = tester.getTopLeft(first).dy;
      await tester.drag(first, const Offset(-300, 0));
      await tester.pumpAndSettle();
      expect(tester.getTopRight(last).dx, lessThan(420));
      expect(tester.getTopLeft(last).dy, rowTop);
      await tester.tap(find.text('General 4'));
      expect(pane.selectedId, 'channel-4');
      pane.clear();
      await tester.pump();
      final ring = find.byKey(const ValueKey('selected-pin-ring'));
      expect(ring, findsNothing);
      await tester.drag(last, const Offset(300, 0));
      await tester.pumpAndSettle();
      final caption = find.text('General 0');
      expect(caption, findsOneWidget);
      expect(tester.getCenter(caption).dx, tester.getCenter(filled.first).dx);
      await tester.longPress(caption);
      expect(held, 'channel-0');
      expect(pane.selectedId, isNull);
      await tester.tap(filled.first);
      await tester.pump();
      expect(ring, findsNothing);
      expect(pane.selectedId, 'channel-0');
      final formerFirst = tester.getTopLeft(filled.first);
      final nextPin = find.bySemanticsLabel('Open pinned General 1');
      final originalNext = tester.getTopLeft(nextPin);
      updatePins(() => pins = pins.sublist(1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      expect(
        tester.widget<Transform>(entering).transform.entry(0, 0),
        inExclusiveRange(0, 1),
      );
      expect(tester.getTopLeft(nextPin), originalNext);
      await tester.pump(const Duration(milliseconds: 190));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('channel-0')), findsNothing);
      expect(
        tester.getTopLeft(find.bySemanticsLabel('Open pinned General 1')),
        formerFirst,
      );
      final retainedPortrait = find
          .descendant(
            of: find.byKey(const ValueKey('channel-1')),
            matching: find.byType(DmHeaderPortrait),
          )
          .first;
      final portraitElement = tester.element(retainedPortrait);
      updatePins(() => pins = pins.take(2).toList());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 280));
      await tester.pumpAndSettle();
      expect(tester.element(retainedPortrait), same(portraitElement));
      expect(tester.getCenter(filled.first).dx, 115);
      expect(tester.getCenter(filled.last).dx, 305);
      updatePins(() => pins = pins.take(1).toList());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 280));
      await tester.pumpAndSettle();
      expect(tester.getCenter(filled.first).dx, 210);
      updatePins(() => pins = []);
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(HomePins)).height, 0);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}

class _PinTestPresence extends PresenceCacheNotifier {
  @override
  Map<String, String> build() => {};
  @override
  void Function() track(List<String> pubkeys) => () {};
}
