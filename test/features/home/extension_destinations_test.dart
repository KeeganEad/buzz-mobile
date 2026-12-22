import 'dart:async';
import 'dart:math';

import 'package:buzz/features/channels/channels_page.dart';
import 'package:buzz/features/home/messages_navigation_bar.dart';
import 'package:buzz/shared/widgets/mobile_tab_footer_backdrop.dart';
import 'package:buzz/shared/extensions/app_extension_host.dart';
import 'package:buzz/shared/extensions/extension_destination_button.dart';
import 'package:buzz/shared/widgets/ios_message_create_button.dart';
import 'package:buzz/shared/extensions/extension_destination_page.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/widgets/duo_toolbar.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';
import '../../helpers/widget_helpers.dart';
import 'extension_home_support.dart';

const _counterId = 'extension-destination-example.counter-counter';
const _tally = 'example.counter';
const _bonus = 'example.bonus';

void main() {
  testWidgets('extension destinations join the tab bar only when compiled in', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.reset);

    // With no extensions, the tab bar is exactly the tabs and New beside
    // them.
    await tester.pumpWidget(await extensionHome(const []));
    await tester.pumpAndSettle();
    expect(find.byType(ExtensionDestinationButton), findsNothing);
    expect(find.bySemanticsIdentifier(RegExp('^extension-')), findsNothing);
    final newButton = find.byKey(const ValueKey('home-bottom-new'));
    expect(
      tester.getTopLeft(newButton).dx -
          tester.getTopRight(find.byType(MessagesNavigationBar)).dx,
      expressiveToolbar ? Grid.xxs : Grid.xs,
    );
    await tester.pumpWidget(const SizedBox.shrink());

    await tester.pumpWidget(await extensionHome(const [_CounterExtension()]));
    await tester.pumpAndSettle();
    final entry = find.bySemanticsIdentifier(_counterId);
    expect(entry, findsOneWidget);
    expect(tester.getSemantics(entry).label, 'Counter');
    // It sits between the tabs and New.
    final tabs = tester.getRect(find.byType(MessagesNavigationBar));
    final button = tester.getRect(find.byType(ExtensionDestinationButton));
    expect(button.left - tabs.right, Grid.xs);
    expect(
      tester.getTopLeft(newButton).dx - button.right,
      expressiveToolbar ? Grid.xxs : Grid.xs,
    );

    // Signed out of every community, the host refuses to read for anyone.
    // The page's header already clears the status bar, so the extension's
    // content sees no top inset to clear again.
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('Counter'), findsWidgets);
    expect(find.text('Acting as null'), findsOneWidget);
    expect(find.text('Top inset: 0.0'), findsOneWidget);
    expect(find.textContaining('No active identity'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(MessagesNavigationBar), findsOneWidget);

    // The bar stays up over a phone chat. While the chat holds work, such as
    // a voice note still recording, opening a destination would cover the
    // chat and discard it, so neither a tap nor an assistive tap opens one.
    tester
        .widget<MessagesNavigationBar>(find.byType(MessagesNavigationBar))
        .selectTab(MobileTab.messages);
    await tester.pumpAndSettle();
    // Stands in for a voice note that is still recording.
    var recording = true;
    tester
        .widget<AdaptiveConversationPane>(find.byType(AdaptiveConversationPane))
        .controller
        .open(
          'sample',
          (_) => HookBuilder(
            builder: (context) {
              usePinPopGuard(
                context,
                () => recording,
                lostWhenCovered: () => recording,
              );
              return const Scaffold(body: Text('Conversation'));
            },
          ),
        );
    await tester.pumpAndSettle();
    final assistiveEntry = find.semantics.byPredicate(
      (node) => node.identifier == _counterId,
    );
    await tester.tap(entry);
    await tester.pumpAndSettle();
    tester.semantics.tap(assistiveEntry);
    await tester.pumpAndSettle();
    expect(find.text('Acting as null'), findsNothing);
    expect(find.text('Conversation'), findsOneWidget);
    // Once the work is done, the destination opens over the chat.
    recording = false;
    tester.semantics.tap(assistiveEntry);
    await tester.pumpAndSettle();
    expect(find.text('Acting as null'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Conversation'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());

    // Only the destinations that leave every tab a full touch target get a
    // button: here the first. The tabs keep the room they have beside one
    // destination, and every destination opens from the community menu.
    await tester.pumpWidget(await extensionHome(const [_ManyExtension()]));
    await tester.pumpAndSettle();
    expect(find.byType(ExtensionDestinationButton), findsOneWidget);
    expect(
      find.bySemanticsIdentifier('extension-destination-example.many-1'),
      findsOneWidget,
    );
    expect(tester.getRect(find.byType(MessagesNavigationBar)), tabs);
    _expectFullTabs(tester);
    await _openFromCommunityMenu(tester, 'Destination 1');
    await _openFromCommunityMenu(tester, 'Destination 5');
    semantics.dispose();
  });

  testWidgets('a narrow phone keeps full tabs and lists destinations in the '
      'community menu', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);
    for (final width in [
      335.0,
      336.0,
      360.0,
      367.0,
      368.0,
      375.0,
      376.0,
      390.0,
      412.0,
    ]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pumpWidget(await extensionHome(const [_CounterExtension()]));
      await tester.pumpAndSettle();
      // Android aligns the group to the composer with 36 dp side insets.
      final minimumWidth = expressiveToolbar ? 368 : 336;
      expect(
        find.byType(ExtensionDestinationButton),
        width < minimumWidth ? findsNothing : findsOneWidget,
        reason: '$width',
      );
      _expectFullTabs(tester);
      await _openFromCommunityMenu(tester, 'Counter');
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('extension destinations fit the iOS list pane and Duo rail', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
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
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // A narrow window splits evenly. The default iPad pane fits one
    // extension and widening it in portrait makes room for a second.
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 20);
    tester.view.padding = tester.view.viewPadding;
    for (final (width, buttons) in [(640.0, 0), (820.0, 1)]) {
      tester.view.physicalSize = Size(width, 1180);
      await tester.pumpWidget(await extensionHome(const [_ManyExtension()]));
      await tester.pumpAndSettle();
      expect(find.byType(ExtensionDestinationButton), findsNWidgets(buttons));
      final tabs = tester.getRect(find.byType(MessagesNavigationBar).first);
      final compose = tester.getRect(
        find.byKey(const ValueKey('home-bottom-new')),
      );
      expect(
        tabs.width,
        greaterThanOrEqualTo(MessagesNavigationBar.minStretchedWidth),
      );
      expect(tabs.right, lessThan(compose.left));
      expect(compose.right, lessThanOrEqualTo(width == 820 ? 394.5 : 319.5));
      if (width == 820) {
        final divider = find.byKey(const ValueKey('duo-divider'));
        expect(tester.getTopLeft(divider).dx, 394.5);
        await tester.drag(divider, const Offset(40, 0));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(divider).dx, 409.5);
        expect(find.byType(ExtensionDestinationButton), findsNWidgets(2));
      }
      await _openFromCommunityMenu(tester, 'Destination 5');
      await tester.pumpWidget(const SizedBox.shrink());
    }

    // On an open Duo, a chat's three toolbar actions start below the rail's
    // buttons. The three-tab rail fits one extension at 669 points and
    // both at 800 points. Both remain in the community menu.
    tester.view.viewPadding = const FakeViewPadding(right: 76);
    tester.view.padding = tester.view.viewPadding;
    for (final (height, buttons) in [(669.0, 1), (800.0, 2)]) {
      tester.view.physicalSize = Size(951, height);
      await tester.pumpWidget(await extensionHome(const [_ManyExtension(2)]));
      await tester.pumpAndSettle();
      expect(
        find.byType(ExtensionDestinationButton),
        findsNWidgets(buttons),
        reason: '$height',
      );
      final menuLabels = [
        for (final menu in tester.widgetList<IosMessageCreateButton>(
          find.byType(IosMessageCreateButton),
        ))
          if (menu.accessibilityLabel == 'Community menu')
            for (final action in menu.actions) action.label,
      ];
      expect(
        menuLabels,
        containsAll(['Destination 1', 'Destination 2']),
        reason: '$height',
      );
      tester
          .widget<MessagesNavigationBar>(
            find.byType(MessagesNavigationBar).first,
          )
          .selectTab(MobileTab.messages);
      await tester.pumpAndSettle();
      ConversationPaneScope.maybeOf(
        tester.element(find.byType(ChannelsPage)),
      )!.open(
        'sample',
        (context) => DuoToolbarPortal(
          strip: DuoToolbarScope.maybeStripOf(context),
          active: true,
          actions: const [
            IosNavigationAction(label: 'Details', icon: Icons.info_outline),
            IosNavigationAction(label: 'Huddle', icon: Icons.headphones),
            IosNavigationAction(label: 'Search', icon: Icons.search),
          ],
          child: const ColoredBox(color: Colors.white),
        ),
      );
      await tester.pumpAndSettle();
      final tabsTop = tester
          .getRect(find.byType(MessagesNavigationBar).first)
          .top;
      var top = 0.0;
      if (buttons > 0) {
        top = tester
            .getRect(
              find.bySemanticsIdentifier(
                'extension-destination-example.many-$buttons',
              ),
            )
            .bottom;
      }
      for (final label in ['Details', 'Huddle', 'Search']) {
        final action = tester.getRect(
          find.byKey(ValueKey('duo-toolbar-$label')),
        );
        expect(action.height, 44, reason: '$height $label');
        expect(action.top, greaterThanOrEqualTo(top), reason: '$height');
        expect(
          action.bottom,
          lessThanOrEqualTo(tabsTop),
          reason: '$height $label',
        );
        top = action.bottom;
      }
      if (buttons > 0) {
        await tester.tap(
          find.bySemanticsIdentifier('extension-destination-example.many-1'),
        );
        await tester.pumpAndSettle();
        expect(find.byType(ExtensionDestinationPage), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
    semantics.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('an extension reads and publishes as the active identity', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    // The session's wall clock, which the test moves on to model a stream
    // that stays live long after its newest event.
    var wallOffset = Duration.zero;
    final relay = FakeRelay(now: () => DateTime.now().add(wallOffset));
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    relay.seed([
      relay.sign(
        kind: 1,
        content: 'from another member',
        createdAt: now - 60,
        tags: [
          ['t', _tally],
        ],
      ),
      // Only the second filter matches this one.
      relay.sign(
        kind: 7,
        createdAt: now - 50,
        tags: [
          ['t', _bonus],
        ],
      ),
      // Both filters match this one; it still counts once.
      relay.sign(
        kind: 7,
        createdAt: now - 40,
        tags: [
          ['t', _tally],
          ['t', _bonus],
        ],
      ),
    ]);
    await _pumpCounterHost(tester, relay);
    await tester.pumpAndSettle();

    // The replay stalls partway and the connection drops; the reconnect's
    // replay stalls too, and then the session is rebuilt. Until EOSE, both
    // the reconnect and the reopen ask for the whole history again, not just
    // what is newer than the events seen, and only then are stored events
    // delivered.
    relay
      ..stallReplay(_tally$, after: 1)
      ..stallReplay(_tally$, after: 2);
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(find.text('Acting as ${relay.pubkey}'), findsOneWidget);
    expect(find.text('Count: 1'), findsOneWidget);
    relay.drop();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('Count: 2'), findsOneWidget);
    expect(find.textContaining('Stored:'), findsNothing);
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).invalidate(relaySessionProvider);
    await tester.pumpAndSettle();
    expect(find.text('Count: 3'), findsOneWidget);
    expect(find.text('from another member'), findsOneWidget);
    expect(find.text('Stored: 3 (1 signal)'), findsOneWidget);
    // All filters travel in one REQ each time. Omitted filter fields stay off
    // the wire, and tag letters gain `#`.
    final opened = _tallyReqs(relay.reqs).toList();
    expect(opened, hasLength(3));
    expect(
      opened,
      everyElement(
        equals([
          {
            '#t': [_tally],
          },
          {
            'kinds': [7],
            '#t': [_bonus],
          },
          {
            'kinds': [5],
            '#t': [_tally],
          },
          {
            'kinds': [9],
            'limit': 0,
            '#t': [_tally],
          },
        ]),
      ),
    );

    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    final mine = relay.published.single;
    expect(mine.pubkey, relay.pubkey);
    expect(mine.content, 'tap');
    expect(mine.tags, [
      ['t', _tally],
    ]);
    expect(find.text('Published ${mine.id}'), findsOneWidget);
    // The relay's echo of our own event arrives once, live.
    expect(find.text('Count: 4'), findsOneWidget);

    // A live-only filter's events can carry older timestamps.
    relay.deliver(
      relay.sign(
        kind: 9,
        createdAt: now - 30,
        tags: [
          ['t', _tally],
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Count: 5'), findsOneWidget);

    // The same event twice in one second is one event: both calls complete.
    await tester.tap(find.text('Add twice'));
    await tester.pumpAndSettle();
    final twice = relay.published.last;
    expect(relay.published, hasLength(2));
    expect(find.text('Published ${twice.id} twice'), findsOneWidget);
    expect(find.text('Count: 6'), findsOneWidget);

    // Nothing new arrives for 20 minutes while the stream stays live; the
    // relay's answer to the next publish is the last thing it hears.
    wallOffset = const Duration(minutes: 20);
    relay.rejectNext('blocked: not allowed');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.text('Rejected: blocked: not allowed'), findsOneWidget);
    expect(find.text('Count: 6'), findsOneWidget);

    // Offline, publishing fails as retryable, not as signed out.
    relay.drop();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Unavailable: Relay unavailable'), findsOne);
    // Back online, every filter but the live-only one resumes from the
    // session's own resume point instead of fetching history again: the end
    // of the live window, which is later than the newest event, and the
    // same for a filter nothing has matched.
    final reqsBefore = relay.reqs.length;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    final resumed = _tallyReqs(relay.reqs.skip(reqsBefore)).single;
    final liveWindowEnd = resumed.first['since'] as int;
    expect(
      liveWindowEnd,
      greaterThanOrEqualTo(now + 20 * 60 - relayLiveWindowSkewSeconds),
    );
    expect(resumed, _resumedFrom(liveWindowEnd));
    expect(find.text('Count: 6'), findsOneWidget);

    // A session rebuilt for the same identity drops its REQs. The stream
    // reopens on the new one from where it was, without repeating what it
    // already showed or signalling stored events again.
    final rebuiltAt = relay.reqs.length;
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).invalidate(relaySessionProvider);
    await tester.pumpAndSettle();
    // It has only its own record: shortly before the newest event it saw.
    final newest = relay.stored
        .where((event) => event.tags.any((t) => t[1] == _tally))
        .map((event) => event.createdAt)
        .reduce(max);
    expect(_tallyReqs(relay.reqs.skip(rebuiltAt)), [
      _resumedFrom(newest - relayReplaySkewSeconds),
    ]);
    expect(find.text('Count: 6'), findsOneWidget);
    expect(find.text('Stored: 3 (1 signal)'), findsOneWidget);
    relay.deliver(
      relay.sign(
        kind: 7,
        content: 'from a third member',
        createdAt: now,
        tags: [
          ['t', _tally],
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Count: 7'), findsOneWidget);

    // That member's fast clock dated it ahead of now. A rebuild resumes from
    // no later than when it arrived, so the other filters' on-time events
    // aren't skipped.
    final skewedAt = relay.reqs.length;
    relay.deliver(
      relay.sign(
        kind: 9,
        createdAt: now + 600,
        tags: [
          ['t', _tally],
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Count: 8'), findsOneWidget);
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).invalidate(relaySessionProvider);
    await tester.pumpAndSettle();
    final reopened = _tallyReqs(relay.reqs.skip(skewedAt)).single;
    final reopenedFrom = reopened.first['since'] as int;
    expect(reopenedFrom, greaterThanOrEqualTo(now - relayReplaySkewSeconds));
    expect(
      reopenedFrom,
      // The host's clock, which the test's pumps move on.
      lessThanOrEqualTo(
        clock.now().millisecondsSinceEpoch ~/ 1000 - relayReplaySkewSeconds,
      ),
    );
    expect(reopened, _resumedFrom(reopenedFrom));

    // Leaving the destination cancels the stream, which closes its REQ.
    expect(relay.liveFilters.where(_tallies), hasLength(1));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(relay.liveFilters.where(_tallies), isEmpty);

    // A refused REQ ends the stream with one typed error.
    relay.refuseReq(_tally$, 'restricted: not a member');
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Errors: 1. Relay closed the subscription: restricted: not a member; '
        'subscription ended',
      ),
      findsOneWidget,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Signing out ends the stream, so nothing read for the identity reaches
    // the extension afterwards, not even an event a paused listener had yet
    // to take, released in the same turn as the sign-out, before the host
    // has heard of it. It ends while offline too.
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(find.text('Count: 8'), findsOneWidget);
    await tester.tap(find.text('Pause'));
    relay.deliver(
      relay.sign(
        kind: 1,
        createdAt: now,
        tags: [
          ['t', _tally],
        ],
      ),
    );
    await tester.pumpAndSettle();
    relay.drop();
    await tester.pump();
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).read(relayConfigProvider.notifier).update(baseUrl: 'https://relay.test');
    _press(tester, 'Resume');
    await tester.pumpAndSettle();
    expect(find.text('Subscription ended'), findsOneWidget);
    expect(find.text('Count: 8'), findsOneWidget);
    expect(find.text('Acting as null'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a covered extension page still ends at an identity change', (
    tester,
  ) async {
    final relay = FakeRelay();
    await _pumpCounterHost(tester, relay);
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.text('Add')),
    );
    final identities = <String?>[];
    final heard = container
        .read(extensionHostProvider)
        .identityChanges
        .listen((identity) => identities.add(identity?.pubkey));
    addTearDown(heard.cancel);

    // The extension opens a page of its own over its destination, which
    // pauses everything under it. Switching key on the same relay still
    // reaches the extension and ends the old key's subscription at once.
    unawaited(
      Navigator.of(tester.element(find.text('Add'))).push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Tally details')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final other = nostr.Keys.generate();
    container
        .read(relayConfigProvider.notifier)
        .update(baseUrl: 'https://relay.test', nsec: other.nsec);
    await tester.pumpAndSettle();
    expect(find.text('Tally details'), findsOneWidget);
    expect(identities, [other.public]);
    expect(
      find.text('Subscription ended', skipOffstage: false),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('an identical publish joins only one sent to the same session', (
    tester,
  ) async {
    final relay = FakeRelay();
    await _pumpCounterHost(tester, relay);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ExtensionDestinationButton)),
    );
    final host = container.read(extensionHostProvider);
    final event = ExtensionUnsignedEvent(
      kind: 1,
      tags: const [
        ['t', _tally],
      ],
      content: 'once per relay',
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    final held = relay.holdOk();
    final first = host.publish(event);
    Object? firstError;
    unawaited(first.then<void>((_) {}, onError: (Object e) => firstError = e));
    await tester.pump();
    expect(relay.published, hasLength(1));

    // The session is replaced, as by a switch to another relay, while the
    // first is still waiting for its answer. The same event again is sent
    // through the new session instead of taking the old session's answer.
    container.invalidate(relaySessionProvider);
    Object? second;
    unawaited(
      host
          .publish(event)
          .then<void>(
            (value) => second = value,
            onError: (Object e) => second = e,
          ),
    );
    await tester.pumpAndSettle();
    expect(firstError, isA<RelayAckLostError>());
    expect(relay.published, hasLength(2));
    held.complete();
    await tester.pumpAndSettle();
    expect(second, isA<ExtensionEvent>());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a subscription stays within what the relay sends', (
    tester,
  ) async {
    final relay = FakeRelay();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final replay = maxExtensionFilters * 1000;
    NostrEvent event(int i, int createdAt) => NostrEvent(
      id: i.toRadixString(16).padLeft(64, '0'),
      pubkey: relay.pubkey,
      createdAt: createdAt,
      kind: 1,
      tags: const [
        ['t', _tally],
      ],
      content: '',
      sig: '0' * 128,
    );
    void rebuild() => ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).invalidate(relaySessionProvider);
    // The largest replay, newest first, after which the relay stops without
    // the rest or EOSE, as it may when it falls behind.
    final history = [for (var i = 0; i <= replay; i++) event(i, now - i)];
    relay
      ..seed(history)
      ..stallReplay(_tally$, after: replay);
    await _pumpCounterHost(tester, relay);
    await tester.tap(find.bySemanticsIdentifier(_counterId));
    await tester.pumpAndSettle();
    expect(find.text('Count: $replay'), findsOneWidget);
    expect(find.textContaining('Stored:'), findsNothing);

    // After a live event, a rebuilt session asks for the whole replay again,
    // and none of it repeats.
    relay.deliver(event(replay + 1, now - 2 * replay));
    await tester.pumpAndSettle();
    relay.stallReplay(_tally$, after: replay);
    rebuild();
    await tester.pumpAndSettle();
    expect(find.text('Count: ${replay + 1}'), findsOneWidget);

    // The stream remembers only so much. After twice the replay, the first
    // id it saw is forgotten, so the next replay's first, newest event is no
    // longer a repeat.
    for (var i = 0; i < replay; i++) {
      relay.deliver(event(replay + 2 + i, now - 2 * replay));
    }
    await tester.pumpAndSettle();
    expect(find.text('Count: ${2 * replay + 1}'), findsOneWidget);
    relay.stallReplay(_tally$, after: 1);
    rebuild();
    await tester.pumpAndSettle();
    expect(find.text('Count: ${2 * replay + 2}'), findsOneWidget);
    // The session stops waiting for an EOSE that never comes.
    await tester.pump(const Duration(seconds: 1));

    // More filters than the relay accepts fail at once instead of waiting
    // for an answer that never comes.
    final host = ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).read(extensionHostProvider);
    expect(
      () => host.subscribe([
        for (var i = 0; i <= maxExtensionFilters; i++)
          const ExtensionFilter(kinds: [1]),
      ]),
      throwsArgumentError,
    );

    // An error a paused listener has yet to take is not delivered after the
    // identity changes either.
    await tester.tap(find.text('Pause'));
    relay.closeLive(_tally$, 'restricted: not a member');
    await tester.pumpAndSettle();
    ProviderScope.containerOf(
      tester.element(find.text('Add')),
    ).read(relayConfigProvider.notifier).update(baseUrl: 'https://relay.test');
    _press(tester, 'Resume');
    await tester.pumpAndSettle();
    expect(find.text('Subscription ended'), findsOneWidget);
    expect(find.textContaining('Errors:'), findsNothing);
  });
}

/// Presses the button labelled [label] at once, in the current turn, unlike
/// a tap, which lets pending work run first.
void _press(WidgetTester tester, String label) => tester
    .widget<TextButton>(find.widgetWithText(TextButton, label))
    .onPressed!();

/// The counter extension's destination button, signed in on [relay].
Future<void> _pumpCounterHost(WidgetTester tester, FakeRelay relay) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    WidgetHelpers.testable(
      overrides: [
        ...relay.overrides,
        savedPrefsProvider.overrideWithValue(prefs),
        appLifecycleProvider.overrideWith(ResumedLifecycle.new),
        buzzExtensionsProvider.overrideWithValue(const [_CounterExtension()]),
      ],
      child: Consumer(
        builder: (context, ref, _) => Center(
          child: Row(
            children: [
              for (final destination in ref.watch(
                extensionDestinationsProvider,
              ))
                ExtensionDestinationButton(destination: destination),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

bool _tally$(Map<String, dynamic> filter) =>
    filter['#t'] is List && filter['#t'][0] == _tally;

/// The filters of each REQ for the counter's subscription.
Iterable<List<Map<String, dynamic>>> _tallyReqs(Iterable<List<dynamic>> reqs) =>
    reqs
        .map((req) => req.skip(2).cast<Map<String, dynamic>>().toList())
        .where(_tallies);

/// The REQ filters of a subscription resumed from [since].
List<Map<String, dynamic>> _resumedFrom(int since) => [
  {
    '#t': [_tally],
    'since': since,
  },
  {
    'kinds': [7],
    '#t': [_bonus],
    'since': since,
  },
  {
    'kinds': [5],
    '#t': [_tally],
    'since': since,
  },
  {
    'kinds': [9],
    'limit': 0,
    '#t': [_tally],
  },
];

bool _tallies(List<Map<String, dynamic>> filters) => filters.any(_tally$);

/// Opens the destination [label] from the community menu, then closes it.
/// iOS draws the menu natively, so this runs the menu's own action.
Future<void> _openFromCommunityMenu(WidgetTester tester, String label) async {
  expect(tester.takeException(), isNull);
  final action = communityMenuActions(
    tester,
  ).firstWhere((action) => action.label == label);
  expect(action.symbol, 'puzzlepiece');
  action.onPressed!();
  await tester.pumpAndSettle();
  final page = find.byType(ExtensionDestinationPage);
  expect(page, findsOneWidget, reason: label);
  // iOS draws its back button natively, so pop the page directly.
  Navigator.of(tester.element(page)).pop();
  await tester.pumpAndSettle();
}

/// Expects each Material tab in the bar to keep a full touch target.
void _expectFullTabs(WidgetTester tester) {
  final bar = find.byType(MessagesNavigationBar).first;
  for (final label in ['Activity', 'Messages', 'Search']) {
    final tab = find.descendant(
      of: bar,
      matching: find.bySemanticsLabel(label),
    );
    expect(
      tester.getSize(tab).width,
      greaterThanOrEqualTo(kMinInteractiveDimension),
      reason: label,
    );
  }
}

/// A fictional extension: a shared tally anyone in the community can add to.
final class _CounterExtension extends BuzzExtension {
  const _CounterExtension();

  @override
  String get id => 'example.counter';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    ExtensionDestination(
      id: 'counter',
      label: 'Counter',
      icon: Icons.exposure_plus_1,
      builder: (_) => _CounterPage(host: host),
    ),
  ];
}

/// A fictional extension with more destinations than fit in a tab row.
final class _ManyExtension extends BuzzExtension {
  const _ManyExtension([this.count = 5]);

  final int count;

  @override
  String get id => 'example.many';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    for (var index = 1; index <= count; index++)
      ExtensionDestination(
        id: '$index',
        label: 'Destination $index',
        icon: Icons.star_outline,
        builder: (_) => Text('Destination $index'),
      ),
  ];
}

class _CounterPage extends HookWidget {
  const _CounterPage({required this.host});

  final ExtensionHost host;

  @override
  Widget build(BuildContext context) {
    final events = useState(const <ExtensionEvent>[]);
    final status = useState('');
    final stored = useState<int?>(null);
    final signals = useState(0);
    final errors = useState(0);
    final subscription = useState<StreamSubscription<ExtensionEvent>?>(null);
    useEffect(() {
      final listening = host
          .subscribe(
            const [
              // Any kind: a tally may come from any client.
              ExtensionFilter(
                tags: {
                  't': [_tally],
                },
              ),
              ExtensionFilter(
                kinds: [7],
                tags: {
                  't': [_bonus],
                },
              ),
              // Nothing ever matches this one.
              ExtensionFilter(
                kinds: [5],
                tags: {
                  't': [_tally],
                },
              ),
              // Live only: a resumed subscription leaves it unnarrowed.
              ExtensionFilter(
                kinds: [9],
                tags: {
                  't': [_tally],
                },
                limit: 0,
              ),
            ],
            onStoredEventsDelivered: () {
              stored.value = events.value.length;
              signals.value++;
            },
          )
          .listen(
            (event) => events.value = [...events.value, event],
            onError: (Object error) {
              errors.value++;
              status.value = 'Errors: ${errors.value}. $error';
            },
            onDone: () => status.value = status.value.isEmpty
                ? 'Subscription ended'
                : '${status.value}; subscription ended',
          );
      subscription.value = listening;
      return listening.cancel;
    }, [host]);
    Future<void> publish(Future<String> Function() send) async {
      try {
        status.value = await send();
      } on ExtensionPublishRejected catch (rejection) {
        status.value = 'Rejected: ${rejection.message}';
      } on ExtensionRelayUnavailable catch (error) {
        status.value = 'Unavailable: $error';
      } on StateError catch (error) {
        status.value = 'Signed out: $error';
      } catch (error) {
        status.value = '$error';
      }
    }

    Future<void> add() => publish(() async {
      final event = await host.publish(
        const ExtensionUnsignedEvent(
          kind: 1,
          tags: [
            ['t', _tally],
          ],
          content: 'tap',
        ),
      );
      return 'Published ${event.id}';
    });
    Future<void> addTwice() => publish(() async {
      final event = ExtensionUnsignedEvent(
        kind: 1,
        tags: const [
          ['t', _tally],
        ],
        content: 'twice',
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      final [first, second] = await Future.wait([
        host.publish(event),
        host.publish(event),
      ]);
      return first.id == second.id
          ? 'Published ${first.id} twice'
          : 'Published two different events';
    });

    return Column(
      children: [
        Text('Acting as ${host.identity?.pubkey}'),
        Text('Top inset: ${MediaQuery.paddingOf(context).top}'),
        Text('Count: ${events.value.length}'),
        if (stored.value != null)
          Text('Stored: ${stored.value} (${signals.value} signal)'),
        for (final event
            in events.value
                .where((event) => event.content.isNotEmpty)
                .take(1)) ...[
          host.widgets.avatar(event.pubkey),
          host.widgets.displayName(event.pubkey),
          host.widgets.markdown(event.content),
        ],
        TextButton(onPressed: add, child: const Text('Add')),
        TextButton(onPressed: addTwice, child: const Text('Add twice')),
        TextButton(
          onPressed: () => subscription.value?.pause(),
          child: const Text('Pause'),
        ),
        TextButton(
          onPressed: () => subscription.value?.resume(),
          child: const Text('Resume'),
        ),
        Text(status.value),
      ],
    );
  }
}
