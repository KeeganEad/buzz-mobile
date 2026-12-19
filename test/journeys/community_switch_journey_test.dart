import 'dart:async';
import 'dart:convert';

import 'package:buzz/app.dart';
import 'package:buzz/shared/relay/relay.dart' show EventKind;
import 'package:buzz/shared/widgets/native_profile_sheet.dart';
import 'package:buzz/shared/push/push_bridge.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/hosted/builderlab_build.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/features/home/catch_up_page.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/deeplink/pending_deep_link_provider.dart';
import 'package:buzz/shared/shortcuts/keyboard_shortcuts.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../helpers/fake_relay.dart';
import 'app_journey.dart';

const _channel = '11111111-1111-4111-8111-111111111111';
const _dm = '33333333-3333-4333-8333-333333333333';
const _otherChannel = '22222222-2222-4222-8222-222222222222';

Future<(AppJourney, FakeRelay, Community, Community)> _start(
  WidgetTester tester, {
  bool extraChats = false,
  bool sameKey = false,
}) async {
  late Community first, second;
  late FakeRelay other;
  Community community(String name, FakeRelay relay) => Community.create(
    name: name,
    relayUrl: 'https://$name.test',
    nsec: relay.keys.nsec,
    pubkey: relay.pubkey,
  );
  final app = await AppJourney.start(
    tester,
    channels: {_channel: 'general', if (extraChats) _otherChannel: 'projects'},
    useSavedCommunities: true,
    beforeLaunch: (app) {
      other = FakeRelay(keys: sameKey ? app.relay.keys : null);
      app.relay.otherHosts['second.test'] = other;
      if (extraChats) {
        final relay = app.relay;
        final members = [
          ['p', relay.pubkey],
          ['p', 'a' * 64],
        ];
        relay.seed([
          relay.sign(
            kind: 39000,
            tags: [
              ['d', _dm],
              ['t', 'dm'],
              ['name', 'Private chat'],
              ['private'],
              ...members,
            ],
          ),
          relay.sign(
            kind: 39002,
            tags: [
              ['d', _dm],
              ...members,
            ],
          ),
        ]);
      }
      first = community('first', app.relay);
      second = community('second', other);
      FlutterSecureStorage.setMockInitialValues({
        'buzz_communities': jsonEncode([first, second]),
        'buzz_active_community_id': first.id,
      });
    },
  );
  return (app, other, first, second);
}

void expectIsolated(FakeRelay other, Set<String> oldIds) {
  final requests = [...other.reqs, ...other.queries, ...other.published];
  for (final id in oldIds) {
    expect(requests.where((r) => jsonEncode(r).contains(id)), isEmpty);
  }
}

void main() {
  testWidgets('an unjoined community link leaves the profile open', (
    tester,
  ) async {
    final (app, _, _, _) = await _start(tester);
    final context = tester.element(find.byType(CatchUpPage));
    final links = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(pendingDeepLinkProvider.notifier);
    const bridge = MethodChannel('buzz/profile_sheet');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(bridge, (_) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
    final closed = showNativeProfileSheet<void>(
      context: context,
      builder: (_) => const Text('Open profile'),
      fallback: () async {},
    );
    await app.settle();
    app.expectSees(['Open profile']);
    links.openUniversalLink(
      Uri.parse('https://unjoined.test/open/channel/$_channel'),
      distribution: BuilderlabDistribution.public,
      domains: const ['test'],
    );
    await app.settle();
    app.expectSees(['Open profile']);
    dismissNativeProfilesForNavigation();
    await app.settle();
    await closed;
    await app.quit();
  });

  testWidgets('a hosted conversation link stays on the named community', (
    tester,
  ) async {
    final (app, other, first, _) = await _start(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    final links = container.read(pendingDeepLinkProvider.notifier);
    void follow(String host) => links.openUniversalLink(
      Uri.parse('https://$host.test/open/channel/$_channel'),
      distribution: BuilderlabDistribution.public,
      domains: const ['test'],
    );
    app.teammatePosts(_channel, 'First community only');
    follow('unjoined');
    await app.settle(const Duration(milliseconds: 500));
    expect(find.text('Community unavailable'), findsOneWidget);
    expect(container.read(activeCommunityProvider).value?.id, first.id);
    follow('first');
    await app.settle(const Duration(seconds: 6));
    app.expectSees(['First community only']);
    await app.send('My original message');
    await app.settle();
    await tester.longPress(
      find.text('My original message', findRichText: true).first,
    );
    await app.settle();
    await app.tapText('Edit message');
    await tester.enterText(
      find.byKey(const ValueKey('message-edit-field')),
      'Edited on first',
    );
    follow('second');
    await app.settle();
    await app.tapText('Save');
    app.expectSees(['Edited on first']);
    expect(
      app.relay.published.any(
        (event) => event.content.contains('Edited on first'),
      ),
      isTrue,
    );
    expect(
      other.published.where(
        (event) => event.content.contains('Edited on first'),
      ),
      isEmpty,
    );
    expect(container.read(activeCommunityProvider).value?.id, first.id);
    app.expectSees(['First community only']);
    expect(other.reqs, isEmpty);
    await app.quit();
  });

  testWidgets('a link to an unlisted open channel reads just its metadata', (
    tester,
  ) async {
    final (app, _, _, _) = await _start(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    app.relay.seed([
      app.relay.sign(
        kind: 39000,
        tags: [
          ['d', _otherChannel],
          ['name', 'projects'],
          ['t', 'stream'],
          ['public'],
        ],
      ),
    ]);
    app.teammatePosts(_otherChannel, 'Outside the list');
    final start = app.relay.reqs.length;
    container
        .read(pendingDeepLinkProvider.notifier)
        .openUniversalLink(
          Uri.parse('https://first.test/open/channel/$_otherChannel'),
          distribution: BuilderlabDistribution.public,
          domains: const ['test'],
        );
    await app.settle();
    app.expectSees(['Outside the list']);
    for (final req in app.relay.reqs.skip(start)) {
      for (final filter in req.skip(2).whereType<Map>()) {
        if ((filter['kinds'] as List?)?.contains(39002) ?? false) {
          expect(filter['#d'], [_otherChannel]);
        }
      }
    }
    await app.quit();
  });

  testWidgets('an offline link expires and a cached conversation still opens', (
    tester,
  ) async {
    final (app, _, _, _) = await _start(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    final auth = app.relay.holdAuth();
    app.relay.drop();
    await tester.pump();
    void follow(String id) => container
        .read(pendingDeepLinkProvider.notifier)
        .openUniversalLink(
          Uri.parse('https://first.test/open/channel/$id'),
          distribution: BuilderlabDistribution.public,
          domains: const ['test'],
        );
    follow(_otherChannel);
    await app.settle(const Duration(seconds: 11));
    app.expectSees(['Couldn’t open the conversation. Try the link again.']);
    expect(container.read(pendingDeepLinkProvider), isNull);
    follow(_channel);
    await app.settle();
    expect(container.read(pendingDeepLinkProvider), isNull);
    auth.complete();
    await app.settle();
    app.teammatePosts(_channel, 'Back online');
    await app.settle();
    app.expectSees(['Back online']);
    await app.quit();
  });

  testWidgets(
    'a notification can leave a disconnected community with a pending link',
    (tester) async {
      final (app, other, _, second) = await _start(tester);
      final target = other.sign(
        kind: EventKind.streamMessage,
        content: 'Only on second',
        tags: [
          ['h', _channel],
        ],
      );
      other.seed([
        other.sign(
          kind: 39002,
          tags: [
            ['d', _channel],
            ['p', other.pubkey],
          ],
        ),
        other.sign(
          kind: 39000,
          tags: [
            ['d', _channel],
            ['name', 'second-chat'],
            ['t', 'stream'],
            ['public'],
          ],
        ),
        target,
      ]);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );
      app.relay.drop();
      await tester.pump();
      container
          .read(pendingDeepLinkProvider.notifier)
          .openUniversalLink(
            Uri.parse('https://first.test/open/channel/$_otherChannel'),
            distribution: BuilderlabDistribution.public,
            domains: const ['test'],
          );
      await tester.pump();
      expect(
        container.read(pendingDeepLinkProvider)?.universalHost,
        'first.test',
      );
      addTearDown(() => pendingPushNotificationLink.value = null);
      pendingPushNotificationLink.value = MessageDeepLink(
        communityId: second.id,
        channelId: _channel,
        messageId: target.id,
      );
      await app.settle();
      expect(container.read(activeCommunityProvider).value?.id, second.id);
      app.expectSees(['Only on second']);
      await app.quit();
    },
  );

  for (final hidden in [true, false]) {
    testWidgets('a chat stays on its own relay when switching with the '
        '${hidden ? 'phone picker' : 'tablet shortcut'}', (tester) async {
      final (app, other, _, second) = await _start(tester, extraChats: !hidden);
      if (!hidden) {
        tester.view.physicalSize = const Size(1024, 768);
        await app.settle();
      }
      app.teammatePosts(_channel, 'Only in the first community');
      await app.openTab('Messages');
      await app.tapText('general');
      app.expectSees(['Only in the first community']);

      Future<void> shortcut(
        LogicalKeyboardKey key, {
        bool settle = true,
      }) async {
        final mod = commandIsShortcutModifier
            ? LogicalKeyboardKey.metaLeft
            : LogicalKeyboardKey.controlLeft;
        await tester.sendKeyDownEvent(mod);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(mod);
        if (settle) await app.settle();
      }

      Future<void> pick(String name) async {
        tester
            .widget<CatchUpPage>(find.byType(CatchUpPage))
            .communityActions
            .firstWhere((action) => action.label == 'Switch community')
            .onPressed();
        await app.settle();
        await app.tapText(name);
      }

      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );
      final oldIds = {_channel};
      if (hidden) {
        await app.openTab('Activity');
        final mention = app.teammatePosts(
          _channel,
          'Can you review this?',
          mentionsMe: true,
        );
        await app.settle();
        app.expectSees(['Can you review this?']);
        oldIds.add(mention.id);
        await pick('second');
      } else {
        // The old list is still interactive while a huddle finishes leaving.
        // Tap again before the new community takes over.
        final gate = Completer<void>();
        final remove = container
            .read(communityTransitionProvider)
            .register(() => gate.future);
        await shortcut(LogicalKeyboardKey.digit2);
        await app.tapText('general');
        gate.complete();
        remove();
      }
      // Include delayed resubscriptions, even when the new relay accepts
      // every request. Check all tags and HTTP history as well as live REQs.
      await app.settle(const Duration(seconds: 9));
      expect(other.reqs, isNotEmpty);
      expectIsolated(other, oldIds);

      if (hidden) {
        await pick('first');
      } else {
        await shortcut(LogicalKeyboardKey.digit1);

        // Activity has a chat, but Messages is empty. Release a tap in
        // Messages after storage changes, before Flutter draws a frame.
        app.teammatePosts(_otherChannel, 'A different conversation');
        final mention = app.teammatePosts(
          _channel,
          'Review the plan',
          mentionsMe: true,
        );
        await app.settle();
        await app.openTab('Activity');
        await app.tapText('All Activity');
        app.expectSees(['Review the plan']);
        await tester.tap(
          find
              .textContaining('Review the plan', findRichText: true)
              .hitTestable()
              .first,
        );
        await app.settle();
        app.expectSees(['Only in the first community']);
        await app.openTab('Messages');
        expect(app.sees('Only in the first community'), isFalse);
        app.expectSees(['projects']);
        final tap = await tester.startGesture(
          tester.getCenter(find.text('projects').first),
        );
        await shortcut(LogicalKeyboardKey.digit2, settle: false);
        await tester.idle();
        expect(container.read(activeCommunityProvider).isLoading, isTrue);
        final before = other.reqs.length;
        final pending = other.holdQuery();
        await tap.up();
        await app.settle(const Duration(milliseconds: 700));
        expect(app.sees('Review the plan'), isFalse);
        pending.complete();
        await app.settle(const Duration(seconds: 9));
        expect(other.reqs.length, greaterThan(before));
        oldIds.addAll([_otherChannel, mention.id, mention.pubkey]);
        expectIsolated(other, oldIds);
        await shortcut(LogicalKeyboardKey.digit1);

        // The same rows must also disappear while Activity is on screen.
        await app.openTab('Activity');
        app.expectSees(['Review the plan']);
        // An outgoing HTTP response arrives after B connects. Its filters
        // must never be retried as WebSocket requests on B.
        final outgoing = app.relay.holdQuery();
        final count = app.relay.queries.length;
        final refresh = container.read(activityProvider.notifier).refresh();
        await tester.idle();
        final heldFilters = app.relay.queries
            .skip(count)
            .expand((batch) => batch);
        expect(
          heldFilters.any((f) => f['#p']?.contains(app.relay.pubkey) == true),
          isTrue,
        );
        expect(heldFilters.any((f) => f['#h']?.contains(_dm) == true), isTrue);
        final delayed = other.holdQuery();
        await shortcut(LogicalKeyboardKey.digit2, settle: false);
        await app.settle(const Duration(milliseconds: 700));
        expect(container.read(activeCommunityProvider).value?.id, second.id);
        expect(app.sees('Review the plan'), isFalse);
        delayed.complete();
        await app.settle();
        outgoing.complete();
        await app.settle();
        await refresh;
        oldIds.addAll([_dm, app.relay.pubkey]);
        expectIsolated(other, oldIds);
        await shortcut(LogicalKeyboardKey.digit1);
        await app.openTab('Messages');

        // A linked conversation closes on the root navigator. Home can
        // already handle keys while that route is still animating out.
        for (final closing in [true, false]) {
          container
              .read(pendingDeepLinkProvider.notifier)
              .open(Uri.parse('buzz://channel/$_channel'));
          await app.settle();
          app.expectSees(['Only in the first community']);
          await shortcut(LogicalKeyboardKey.bracketLeft, settle: false);
          await tester.pump();
          await app.settle(Duration(milliseconds: closing ? 100 : 600));
          await shortcut(LogicalKeyboardKey.digit2);
          expect(container.read(activeCommunityProvider).value?.id, second.id);
          expectIsolated(other, oldIds);
          await shortcut(LogicalKeyboardKey.digit1);
        }
      }
      await app.openTab('Messages');
      await app.tapText('general');
      app.expectSees(['Only in the first community']);
      await app.quit();
    });
  }

  for (final midWait in [false, true]) {
    testWidgets('a switch finishes when the app is backgrounded '
        '${midWait ? 'during' : 'before'} the handoff frame', (tester) async {
      final (app, other, _, second) = await _start(tester);
      tester.view.physicalSize = const Size(1024, 768);
      await app.settle();
      final message = app.teammatePosts(_channel, 'Before locking');
      await app.openTab('Messages');
      await app.tapText('general');
      app.expectSees(['Before locking']);
      final oldIds = {_channel, message.id};
      if (midWait) {
        await app.openTab('Activity');
        final mention = app.teammatePosts(
          _channel,
          'Check this',
          mentionsMe: true,
        );
        await app.settle();
        app.expectSees(['Check this']);
        oldIds.add(mention.id);
      }
      final container = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );
      void background() {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
      }

      final switched = container
          .read(communityListProvider.notifier)
          .switchCommunity(second.id);
      if (midWait) {
        // Storage has switched and Home is waiting for its frame.
        await tester.binding.delayed(const Duration(milliseconds: 50));
        expect(container.read(activeCommunityProvider).isLoading, isTrue);
      }
      background();
      // No display frames arrive in the background.
      await tester.binding.delayed(const Duration(seconds: 2));
      await switched;
      final active = container.read(activeCommunityProvider);
      expect(active.isLoading, isFalse);
      expect(active.value?.id, second.id);

      expect(other.reqs, isNotEmpty);
      expectIsolated(other, oldIds);
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await app.settle();
      expect(other.reqs, isNotEmpty);
      expectIsolated(other, oldIds);
      await app.quit();
    });
  }

  testWidgets('a switch between communities with the same key sends nothing '
      'more to the one left behind', (tester) async {
    final (app, _, first, second) = await _start(tester, sameKey: true);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    await app.openTab('Messages');
    expect(container.read(activeCommunityProvider).value?.id, first.id);

    final firstRelay = app.relay;
    final requests = firstRelay.reqs.length;
    final queries = firstRelay.queries.length;
    await container
        .read(communityListProvider.notifier)
        .switchCommunity(second.id);
    await tester.idle();
    await app.settle();
    expect(container.read(activeCommunityProvider).value?.id, second.id);

    expect(firstRelay.reqs.skip(requests), isEmpty);
    expect(firstRelay.queries.skip(queries), isEmpty);
    await app.quit();
  });
}
