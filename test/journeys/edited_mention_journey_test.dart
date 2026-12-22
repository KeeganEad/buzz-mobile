import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _launch = '22222222-2222-4222-8222-222222222222';

void main() {
  testWidgets('a teammate edits posts that mentioned me: Activity shows the '
      'new text, and reads edits only for the rows on screen', (tester) async {
    final relayKeys = nostr.Keys.generate();
    var keyReads = 0;
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _launch: 'launch'},
      private: {_general},
      overrides: [
        relayAuthorProvider.overrideWith((ref, url) async {
          keyReads++;
          return relayKeys.public;
        }),
      ],
    );
    final avery = nostr.Keys.generate();
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    NostrEvent sign(
      int kind,
      String content,
      List<List<String>> tags, [
      String channel = _general,
    ]) => app.relay.sign(
      kind: kind,
      content: content,
      createdAt: ++clock,
      author: avery,
      tags: [
        ['h', channel],
        ...tags,
      ],
    );
    NostrEvent mention(String text, [String channel = _general]) =>
        sign(EventKind.streamMessage, text, [
          ['p', app.relay.pubkey],
        ], channel);
    NostrEvent edit(NostrEvent message, String text) =>
        sign(EventKind.streamMessageEdit, text, [
          ['e', message.id],
        ], message.channelId!);
    NostrEvent withdraw(NostrEvent edit) => sign(EventKind.deletion, '', [
      ['e', edit.id],
    ]);
    Future<void> arrives(NostrEvent event) async {
      app.relay.deliver(event);
      await app.settle();
    }

    bool readsEdits(Map<String, dynamic> filter) =>
        '${filter['kinds']}' == '[${EventKind.streamMessageEdit}]';

    // Activity's reads: edits alone, or the deletions of an edit.
    var counted = 0;
    List<List<Map<String, dynamic>>> newReads() {
      final all = [
        for (final query in app.relay.queries)
          if (query.first['kinds'] case [EventKind.streamMessageEdit])
            query
          else if (query.first
              case {
                'kinds': [EventKind.deletion, EventKind.nip29DeleteEvent],
                '#e': final List<dynamic> ids,
              }
              when app.relay.stored.any(
                (e) =>
                    e.kind == EventKind.streamMessageEdit && ids.contains(e.id),
              ))
            query,
      ];
      final fresh = all.skip(counted).toList();
      counted = all.length;
      return fresh;
    }

    Future<void> reconnect() async {
      final sockets = app.relay.sockets.length;
      app.relay.drop();
      await app.settle(const Duration(seconds: 30));
      expect(app.relay.sockets.length, greaterThan(sockets));
    }

    Future<void> pull(String text) async {
      await tester.fling(find.text(text), const Offset(0, 400), 1000);
      await app.settle();
    }

    await app.openTab('Activity');
    await app.tapText('All Activity');
    final plan = mention('can you take the launch plan?');
    await arrives(plan);
    app.expectSees(['can you take the launch plan?']);
    expect(newReads(), hasLength(1));

    // Live edits and deletions show without a request.
    final done = edit(plan, 'never mind, Blake has it');
    await arrives(done);
    app.expectSees(['never mind, Blake has it']);
    expect(app.sees('can you take the launch plan?'), isFalse);
    await arrives(withdraw(done));
    app.expectSees(['can you take the launch plan?']);
    final again = edit(plan, 'Blake took the launch plan');
    await arrives(again);
    app.expectSees(['Blake took the launch plan']);
    expect(newReads(), isEmpty);

    // The relay posted this one for Avery, whose edit counts once the relay's
    // key is known.
    final posted = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'weekly report is due',
      createdAt: ++clock,
      author: relayKeys,
      tags: [
        ['h', _general],
        ['p', app.relay.pubkey],
        ['actor', avery.public],
      ],
    );
    await arrives(posted);
    await arrives(edit(posted, 'weekly report is in'));
    app.expectSees(['weekly report is in']);
    expect(newReads(), hasLength(1));

    // With another tab open, new mentions, a rotation and a reconnect cost no
    // reads. Opening Activity then reads every row, whatever its channel, in
    // one request, including an edit missed while disconnected.
    await app.openTab('Messages');
    expect(
      find.text('weekly report is in', findRichText: true, skipOffstage: false),
      findsOneWidget,
    );
    final budget = mention('please review the budget', _launch);
    await arrives(budget);
    keyReads = 0;
    Future<void> rotate() async {
      tester.view.physicalSize = const Size(844, 390);
      await app.settle();
      tester.view.physicalSize = const Size(390, 844);
      await app.settle();
    }

    app.relay.seed([
      edit(budget, 'budget is done, thanks'),
      edit(plan, 'launch plan moved to May'),
    ]);
    final offline = app.relay.holdAuth();
    app.relay.drop();
    await app.settle(const Duration(seconds: 9));
    await rotate();
    offline.complete();
    await app.settle();
    await rotate();
    expect(newReads(), isEmpty);
    expect(keyReads, 0);
    await app.openTab('Activity');
    app.expectSees([
      'budget is done, thanks',
      'launch plan moved to May',
      'weekly report is in',
    ]);
    expect(newReads(), [
      [
        allOf(
          containsPair('#e', unorderedEquals([budget.id, plan.id, posted.id])),
          containsPair('#h', unorderedEquals([_launch, _general])),
        ),
      ],
    ]);

    // A reconnect with Activity open reads them once more, and asks about
    // deletions only when a known edit is gone.
    final monday = edit(plan, 'launch plan moved to Monday');
    await arrives(monday);
    app.expectSees(['launch plan moved to Monday']);
    await reconnect();
    app.expectSees(['launch plan moved to Monday']);
    expect(newReads(), hasLength(1));
    app.relay.seed([withdraw(monday)]);
    await reconnect();
    app.expectSees(['launch plan moved to May']);
    expect(newReads(), hasLength(2));

    // A failed refresh keeps the text, and so does one while disconnected,
    // which reads once the connection is back.
    app.relay.seed([edit(plan, 'launch plan is final')]);
    app.relay.failQuery(readsEdits);
    await pull('launch plan moved to May');
    app.expectSees(['launch plan moved to May', 'budget is done, thanks']);
    newReads();
    final auth = app.relay.holdAuth();
    app.relay.drop();
    await app.settle(const Duration(seconds: 9));
    await pull('launch plan moved to May');
    app.expectSees(['launch plan moved to May', 'budget is done, thanks']);
    expect(newReads(), isEmpty);
    auth.complete();
    await app.settle();
    app.expectSees(['launch plan is final']);
    expect(newReads(), hasLength(1));

    // An edit withdrawn while a read that includes it is on its way stays
    // withdrawn.
    final cancelled = edit(plan, 'launch plan is cancelled');
    app.relay.seed([cancelled]);
    final read = app.relay.holdQuery(matching: readsEdits);
    await pull('launch plan is final');
    final withdrawal = withdraw(cancelled);
    await arrives(withdrawal);
    // The relay answered before it stored the deletion.
    app.relay.stored.remove(withdrawal);
    read.complete();
    await app.settle();
    app.relay.seed([withdrawal]);
    app.expectSees(['launch plan is final']);

    app.relay.seed([edit(plan, 'launch plan shipped')]);
    await pull('launch plan is final');
    app.expectSees(['launch plan shipped']);

    // A mention arrives while the read of another is held. That one fails,
    // and the new mention is still read.
    final failing = app.relay.holdQuery(matching: readsEdits);
    app.relay.failQuery(readsEdits);
    await arrives(mention('first of two'));
    newReads();
    final late = mention('second of two');
    app.relay.seed([edit(late, 'second, edited')]);
    await arrives(late);
    expect(newReads(), isEmpty);
    failing.complete();
    await app.settle();
    app.expectSees(['first of two', 'second, edited']);
    expect(newReads(), hasLength(1));

    // More edits than one read returns: withdrawing the newest reads the one
    // before it.
    final noisy = mention('noisy plan', _launch);
    final before = edit(noisy, 'noisy plan, second draft');
    final busy = mention('busy plan');
    final draft = edit(busy, 'busy draft');
    final newest = edit(noisy, 'noisy plan, third draft');
    app.relay.seed([
      before,
      for (var i = 0; i < 1000; i++)
        NostrEvent(
          id: '$i'.padLeft(64, '0'),
          pubkey: draft.pubkey,
          createdAt: draft.createdAt,
          kind: draft.kind,
          tags: draft.tags,
          content: draft.content,
          sig: '',
        ),
      newest,
    ]);
    // Both rows show at once, so one read covers them.
    await app.openTab('Messages');
    app.relay.deliver(noisy);
    await arrives(busy);
    await app.openTab('Activity');
    app.expectSees(['noisy plan, third draft', 'busy draft']);
    newReads();
    await arrives(withdraw(newest));
    app.expectSees(['noisy plan, second draft']);
    expect(newReads(), hasLength(1));

    // A later subscription delivers the withdrawn edit again.
    await reconnect();
    await arrives(newest);
    app.expectSees(['noisy plan, second draft']);

    // Row actions use the text shown. A private channel's chat quotes it.
    await tester.longPress(find.text('launch plan shipped'));
    await app.settle();
    await app.tapText('Start Solo chat');
    expect(find.textContaining('launch plan shipped'), findsWidgets);
    expect(find.textContaining('can you take the launch plan?'), findsNothing);
    await app.back();
    await arrives(edit(plan, ''));
    expect(app.sees('launch plan'), isFalse);
    await tester.longPress(find.text('No additional details.'));
    await app.settle();
    expect(find.text('Open conversation'), findsOneWidget);
    expect(find.text('Start Solo chat'), findsNothing);
    await tester.tapAt(const Offset(200, 20));
    await app.settle();

    await app.quit();
    await app.launch();
    await app.openTab('Activity');
    app.expectSees(['budget is done, thanks', 'No additional details.']);
    expect(app.sees('please review the budget'), isFalse);
    await app.quit();
  });
}
