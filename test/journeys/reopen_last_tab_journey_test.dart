import 'package:buzz/app.dart';
import 'package:buzz/features/home/catch_up_feed.dart';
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
    await app.quit();
    await app.launch();
    expectOn('Messages');
    // Launching on Messages leaves Home's feed unloaded until it is opened.
    expect(homeLoaded(), isFalse);

    await app.openTab('Home');
    expect(homeLoaded(), isTrue);
    expect(app.sees(_caughtUp), isTrue);

    await app.quit();
    await app.launch();
    expectOn('Home');
    expect(app.sees(_caughtUp), isTrue);
    await app.quit();
  });
}
