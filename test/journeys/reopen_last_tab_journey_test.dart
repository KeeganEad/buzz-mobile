import 'dart:async';
import 'dart:convert';

import 'package:buzz/app.dart';
import 'package:buzz/features/channels/channels_page.dart';
import 'package:buzz/features/home/catch_up_feed.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/home/saved_tab.dart';
import 'package:buzz/shared/community/paired_community_landing.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _caughtUp = 'You’re all caught up.';

void main() {
  testWidgets('a restart reopens the last tab, and Home loads only once it '
      'shows', (tester) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    void expectOn(String tab) => expect(
      tester.getSemantics(find.bySemanticsLabel(RegExp('^$tab(,|\$)')).last),
      isSemantics(isSelected: true),
    );
    bool homeLoaded() => ProviderScope.containerOf(
      tester.element(find.byType(App)),
    ).exists(catchUpFeedProvider);

    // A first launch has no saved tab and opens on Home.
    expectOn('Home');
    expect(app.sees(_caughtUp), isTrue);

    await app.openTab('Messages');
    await app.background();
    await app.quit();
    await app.launch();
    expectOn('Messages');
    // Launching on Messages leaves Home's feed unloaded until it is opened.
    expect(homeLoaded(), isFalse);

    await app.openTab('Home');
    expect(homeLoaded(), isTrue);
    expect(app.sees(_caughtUp), isTrue);

    await app.background();
    await app.quit();
    await app.launch();
    expectOn('Home');
    expect(app.sees(_caughtUp), isTrue);

    await app.quit();
  });

  // Launches on a saved Activity tab with nothing else saved, the relay
  // answering only once Activity shows, and Messages hidden behind it.
  Future<AppJourney> launchOnActivityCold(WidgetTester tester) async {
    FlutterSecureStorage.setMockInitialValues({
      'buzz_communities': jsonEncode([_community.toJson()]),
      'buzz_active_community_id': _community.id,
    });
    late Completer<void> reads;
    late Completer<void> queries;
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      beforeLaunch: (app) {
        app.prefs.setString(savedTabKey, 'activity');
        reads = app.relay.holdReq();
        queries = app.relay.holdQuery();
      },
    );
    reads.complete();
    queries.complete();
    await app.settle();
    return app;
  }

  testWidgets('a launch on Activity before anything loaded still offers New '
      'chat', (tester) async {
    final app = await launchOnActivityCold(tester);
    await tester.tap(find.byKey(const ValueKey('home-bottom-new')));
    await app.settle();
    for (final action in ['New chat', 'New workspace']) {
      expect(
        tester.getSemantics(find.bySemanticsLabel(action).last),
        isSemantics(hasTapAction: true),
        reason: action,
      );
    }
    await app.quit();
  });

  testWidgets('a community arriving after a launch on Activity lands', (
    tester,
  ) async {
    final app = await launchOnActivityCold(tester);
    // As after pairing.
    ProviderScope.containerOf(
      tester.element(find.byType(App)),
    ).read(pairedCommunityLandingProvider.notifier).request(_community);
    await app.settle(const Duration(seconds: 25));
    expect(app.sees('This community is taking longer to load.'), isFalse);
    expect(find.byType(CommunitySwitcherPage), findsNothing);
    await app.quit();
  });
}

final _community = Community(
  id: 'test',
  addedAt: DateTime(2026),
  name: 'Test',
  relayUrl: 'https://relay.test',
);
