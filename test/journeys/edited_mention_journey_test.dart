import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';

void main() {
  testWidgets('a teammate edits a post that mentioned me: Activity shows the '
      'new text, live and after a relaunch', (tester) async {
    final app = await AppJourney.start(tester, channels: {_general: 'general'});
    await app.openTab('Activity');

    final avery = nostr.Keys.generate();
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final ping = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'can you take the launch plan?',
      createdAt: ++clock,
      author: avery,
      tags: [
        ['h', _general],
        ['p', app.relay.pubkey],
      ],
    );
    app.relay.deliver(ping);
    await app.settle();
    app.expectSees(['can you take the launch plan?']);

    NostrEvent edit(NostrEvent message, String content) => app.relay.sign(
      kind: EventKind.streamMessageEdit,
      content: content,
      createdAt: ++clock,
      author: avery,
      tags: [
        ['h', _general],
        ['e', message.id],
      ],
    );
    final firstEdit = edit(ping, 'never mind, Blake has the launch plan');
    app.relay.deliver(firstEdit);
    await app.settle();
    app.expectSees(['never mind, Blake has the launch plan']);
    expect(app.sees('can you take the launch plan?'), isFalse);

    // Deleting the edit brings the original back.
    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.deletion,
        content: '',
        createdAt: ++clock,
        author: avery,
        tags: [
          ['h', _general],
          ['e', firstEdit.id],
        ],
      ),
    );
    await app.settle();
    app.expectSees(['can you take the launch plan?']);
    app.relay.deliver(edit(ping, 'never mind, Blake has the launch plan'));
    await app.settle();
    app.expectSees(['never mind, Blake has the launch plan']);

    // With Activity closed, a new mention and its edit cost no edit reads;
    // the row reads its edit once Activity opens.
    int editReads(String id) =>
        [
          ...app.relay.queries.expand((filters) => filters),
          for (final req in app.relay.reqs)
            ...req.skip(2).whereType<Map<String, dynamic>>(),
        ].where((filter) {
          final kinds = filter['kinds'] as List?;
          final targets = filter['#e'] as List?;
          return (kinds?.contains(EventKind.streamMessageEdit) ?? false) &&
              (targets?.contains(id) ?? false);
        }).length;
    await app.openTab('Messages');
    final later = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'please review the budget',
      createdAt: ++clock,
      author: avery,
      tags: [
        ['h', _general],
        ['p', app.relay.pubkey],
      ],
    );
    app.relay.deliver(later);
    await app.settle();
    app.relay.seed([edit(later, 'budget is done, thanks')]);
    await app.settle();
    expect(editReads(later.id), 0);
    await app.openTab('Activity');
    expect(editReads(later.id), 1);
    app.expectSees(['budget is done, thanks']);

    // An edit made while the connection was down shows after the reconnect.
    app.relay.seed([edit(later, 'budget moved to next week')]);
    app.relay.drop();
    await app.settle();
    expect(app.relay.sockets.length, greaterThan(1), reason: 'reconnected');
    app.expectSees(['budget moved to next week']);

    // So does one made while another filter showed.
    app.relay.seed([edit(later, 'budget moved to Monday')]);
    await chooseType(app, 'Drafts');
    expect(app.sees('budget is done, thanks'), isFalse);
    app.relay.drop();
    await app.settle();
    expect(app.relay.sockets.length, greaterThan(2), reason: 'reconnected');
    await chooseType(app, 'All');
    app.expectSees(['budget moved to Monday']);

    // Pull-to-refresh reads it again too.
    app.relay.seed([edit(later, 'budget is back on for Friday')]);
    await tester.fling(
      find.text('budget moved to Monday'),
      const Offset(0, 400),
      1000,
    );
    await app.settle();
    app.expectSees(['budget is back on for Friday']);

    // A refresh whose edit read fails keeps the text shown.
    app.relay.failQuery(
      (filter) =>
          (filter['kinds'] as List?)?.contains(EventKind.streamMessageEdit) ??
          false,
    );
    await tester.fling(
      find.text('budget is back on for Friday'),
      const Offset(0, 400),
      1000,
    );
    await app.settle();
    app.expectSees(['budget is back on for Friday']);

    await app.quit();
    await app.launch();
    await app.openTab('Activity');
    app.expectSees(['never mind, Blake has the launch plan']);
    expect(app.sees('can you take the launch plan?'), isFalse);
    await app.quit();
  });
}

Future<void> chooseType(AppJourney app, String label) async {
  await app.tester.tap(find.byKey(const ValueKey('activity-type-menu')));
  await app.settle();
  await app.tester.tap(
    find.descendant(
      of: find.byKey(const ValueKey('activity-type-popover')),
      matching: find.text(label),
    ),
  );
  await app.settle();
}
