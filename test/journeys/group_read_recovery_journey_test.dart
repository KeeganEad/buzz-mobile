import 'package:buzz/app.dart';
import 'package:buzz/shared/mentions/group_read.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../helpers/relay_document.dart';
import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _eng = '22222222-2222-4222-8222-222222222222';
// A channel the phone is not in.
const _elsewhere = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';

bool _marked(Map<String, dynamic> f) =>
    (f['#t'] as List?)?.contains('buzz:mentions') == true;

/// What the group read recovers when the relay closes its live stream and the
/// session retries it. The stream resumes from about the newest event it saw,
/// and a relay takes events signed up to 15 minutes earlier.
void main() {
  Future<AppJourney> start(WidgetTester tester) => AppJourney.start(
    tester,
    channels: {_general: 'general'},
    overrides: [
      relayDocumentOverride(
        () => Future.value(
          RelayInformation(
            self: nostr.Keys.generate().public,
            extensions: const {'buzz-mentionable-groups', 'buzz-live-mentions'},
            readerGroupMentions: readerGroupMentions,
          ),
        ),
      ),
    ],
    beforeLaunch: (app) => app.relay.readerGroups.add(_eng),
  );

  ProviderContainer containerOf(WidgetTester tester) =>
      ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );

  int groupReads(AppJourney app) =>
      app.relay.queries.where((filters) => filters.any(_marked)).length;

  /// A group mention in a channel the phone is not in, signed [ago].
  NostrEvent mention(AppJourney app, String text, {required Duration ago}) =>
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: text,
        createdAt: clock.now().subtract(ago).millisecondsSinceEpoch ~/ 1000,
        author: nostr.Keys.generate(),
        tags: [
          ['h', _elsewhere],
          ['g', _eng],
        ],
      );

  bool current(WidgetTester tester) =>
      containerOf(tester).read(readerMentionRowsProvider.notifier).current;

  List<String> rows(WidgetTester tester) => [
    for (final row in containerOf(tester).read(readerMentionRowsProvider).rows)
      row.content,
  ];

  const lost = 'error: live delivery interrupted; resubscribe';
  const tenMinutes = Duration(minutes: 10);

  testWidgets('mentions lost to an interrupted live stream are read, though '
      'signed before what it last saw', (tester) async {
    final app = await start(tester);
    app.relay.deliver(mention(app, '@eng live', ago: Duration.zero));
    await app.settle();
    expect(rows(tester), ['@eng live']);
    final before = groupReads(app);
    expect(current(tester), isTrue);
    // Lost with the close.
    app.relay
      ..seed([mention(app, '@eng lost', ago: tenMinutes)])
      ..closeLive(_marked, lost);
    await app.settle(const Duration(milliseconds: 300));
    expect(groupReads(app), before + 1);
    expect(rows(tester), ['@eng live', '@eng lost']);
    // Lost while it is down: a mark may not reach past what is shown.
    expect(current(tester), isFalse);
    app.relay.seed([mention(app, '@eng while down', ago: tenMinutes * 1.2)]);
    await app.settle(const Duration(seconds: 5));
    expect(groupReads(app), before + 2);
    expect(rows(tester), ['@eng live', '@eng lost', '@eng while down']);
    expect(current(tester), isTrue);
    // The stream is back.
    app.relay.deliver(mention(app, '@eng again', ago: Duration.zero));
    await app.settle();
    expect(rows(tester), contains('@eng again'));
    expect(
      containerOf(tester).read(groupReadStatusProvider),
      GroupReadStatus.settled,
    );
    await app.quit();
  });

  testWidgets('a stream retried several times is read as it goes and as it '
      'returns, not at each retry', (tester) async {
    final app = await start(tester);
    final before = groupReads(app);
    for (var i = 0; i < 3; i++) {
      app.relay.refuseReq(_marked, lost);
    }
    app.relay.closeLive(_marked, lost);
    await app.settle(const Duration(seconds: 5));
    expect(groupReads(app), before + 1);
    expect(current(tester), isFalse);
    app.relay.seed([mention(app, '@eng while down', ago: tenMinutes)]);
    await app.settle(const Duration(seconds: 60));
    expect(groupReads(app), before + 2);
    expect(rows(tester), ['@eng while down']);
    expect(current(tester), isTrue);
    await app.quit();
  });

  testWidgets('a stream cut again and again costs two reads each time, and '
      'shows what each return replays once history has it', (tester) async {
    final app = await start(tester);
    final before = groupReads(app);
    for (var cut = 1; cut <= 4; cut++) {
      app.relay
        ..lagReplica(reqs: false)
        ..seed([mention(app, '@eng cut $cut', ago: Duration.zero)])
        ..closeLive(_marked, lost);
      await app.settle(const Duration(milliseconds: 300));
      expect(app.relay.liveFilters.any((f) => f.any(_marked)), isFalse);
      for (var i = 0; i < 2000; i++) {
        if (app.relay.liveFilters.any((f) => f.any(_marked))) break;
        await tester.pump(const Duration(milliseconds: 2));
      }
      // The stream has replayed it; history has it a moment later.
      await tester.pump(const Duration(milliseconds: 25));
      app.relay.catchUpReplica();
      await app.settle();
      expect(groupReads(app), before + 2 * cut);
      expect(rows(tester), contains('@eng cut $cut'));
      expect(current(tester), isTrue);
    }
    await app.quit();
  });

  testWidgets('a stream refused for good on its retry is read once more', (
    tester,
  ) async {
    final app = await start(tester);
    final before = groupReads(app);
    app.relay
      ..refuseReq(_marked, 'restricted: not now')
      ..closeLive(_marked, lost);
    await app.settle(const Duration(milliseconds: 300));
    expect(groupReads(app), before + 1);
    app.relay.seed([mention(app, '@eng while down', ago: tenMinutes)]);
    await app.settle(const Duration(seconds: 10));
    expect(groupReads(app), before + 2);
    expect(rows(tester), ['@eng while down']);
    expect(current(tester), isTrue);
    await app.quit();
  });
}
