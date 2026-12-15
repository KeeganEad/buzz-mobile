import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _random = '22222222-2222-4222-8222-222222222222';

void main() {
  testWidgets('archive leaves the list at once, Undo brings it back, and a '
      'rejected archive returns the conversation with a toast', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      // Recent activity keeps both in view rather than behind See all.
      beforeLaunch: (app) {
        // The person holding the phone owns general, so they may archive it.
        app.relay.seed([
          app.relay.sign(
            kind: 39002,
            createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1,
            tags: [
              ['d', _general],
              ['p', app.relay.pubkey, '', 'owner'],
            ],
          ),
        ]);
        app.teammatePosts(_general, 'morning all', offline: true);
        app.teammatePosts(_random, 'lunch?', offline: true);
      },
    );
    await app.openTab('Messages');
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60;
    bool listed(String name) =>
        find.text(name).hitTestable().evaluate().isNotEmpty;

    // The relay republishes the channel's metadata once it applies an archive.
    void republish({required bool archived}) => app.relay.deliver(
      app.relay.sign(
        kind: 39000,
        createdAt: ++clock,
        tags: [
          ['d', _general],
          ['name', 'general'],
          ['t', 'stream'],
          ['public'],
          if (archived) ['archived', 'true'],
        ],
      ),
    );

    Future<void> archiveGeneral() async {
      await app.tapText('general');
      await tester.tap(
        find.byKey(const ValueKey('channel-header-settings-trigger')),
      );
      await app.settle(const Duration(seconds: 1));
      await tester.scrollUntilVisible(
        find.text('Archive conversation').hitTestable(),
        200,
        scrollable: find.descendant(
          of: find.byKey(const ValueKey('channel-details-page-list')),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.tap(find.text('Archive conversation'));
    }

    // The relay is slow to answer, yet the chat is gone from the list as soon
    // as the screens are back.
    final ok = app.relay.holdOk();
    await archiveGeneral();
    await app.settle(const Duration(seconds: 1));
    expect(listed('general'), isFalse);
    expect(listed('random'), isTrue);
    expect(find.text('Conversation archived'), findsOneWidget);
    final archive = app.sent(9002).single;
    expect(archive.getTagValue('archived'), 'true');
    republish(archived: true);
    ok.complete();
    await app.settle(const Duration(seconds: 1));
    expect(listed('general'), isFalse);

    // Undo brings it straight back, then unarchives it on the relay.
    final undoOk = app.relay.holdOk();
    await tester.tap(find.text('Undo'));
    await app.settle(const Duration(seconds: 1));
    expect(listed('general'), isTrue);
    expect(app.sent(9002).last.getTagValue('archived'), 'false');
    republish(archived: false);
    undoOk.complete();
    await app.settle();
    expect(listed('general'), isTrue);

    // A rejected archive brings the chat back and says so.
    app.relay.rejectNext(
      'restricted: not allowed',
      match: (event) => event.kind == 9002,
    );
    await archiveGeneral();
    await app.settle(const Duration(milliseconds: 300));
    await app.settle(const Duration(seconds: 1));
    expect(listed('general'), isTrue);
    expect(
      find.text('Couldn’t archive conversation. Try again.'),
      findsOneWidget,
    );
    await app.settle(const Duration(seconds: 7));
    await app.quit();
  });

  testWidgets('a rename shows before the relay answers, and a rejected one '
      'puts the old name back with a toast', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      beforeLaunch: (app) {
        app.relay.seed([
          app.relay.sign(
            kind: 39002,
            createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1,
            tags: [
              ['d', _general],
              ['p', app.relay.pubkey, '', 'owner'],
            ],
          ),
        ]);
        app.teammatePosts(_general, 'morning all', offline: true);
      },
    );
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(
      find.byKey(const ValueKey('channel-header-settings-trigger')),
    );
    await app.settle(const Duration(seconds: 1));

    Future<void> rename(String name) async {
      await tester.tap(find.text('Edit').first);
      await app.settle(const Duration(seconds: 1));
      await tester.enterText(
        find.byKey(const ValueKey('manage-channel-name')),
        name,
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('manage-channel-save-details')),
      );
    }

    // The editor closes and settings shows the new name while the relay is
    // still answering.
    final ok = app.relay.holdOk();
    await rename('launch');
    await app.settle(const Duration(seconds: 1));
    expect(find.byKey(const ValueKey('manage-channel-name')), findsNothing);
    expect(find.text('launch'), findsWidgets);
    expect(app.sent(9002).single.getTagValue('name'), 'launch');
    app.relay.deliver(
      app.relay.sign(
        kind: 39000,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60,
        tags: [
          ['d', _general],
          ['name', 'launch'],
          ['t', 'stream'],
          ['public'],
        ],
      ),
    );
    ok.complete();
    await app.settle();
    expect(find.text('launch'), findsWidgets);

    // A rejected rename goes back to the last name the relay accepted.
    app.relay.rejectNext(
      'restricted: not allowed',
      match: (event) => event.kind == 9002,
    );
    await rename('ship it');
    await app.settle(const Duration(seconds: 1));
    expect(find.text('ship it'), findsNothing);
    expect(find.text('launch'), findsWidgets);
    expect(find.text('Couldn\u2019t save changes'), findsOneWidget);
    await app.settle(const Duration(seconds: 7));

    // The rejected text comes back when the editor opens again.
    await tester.tap(find.text('Edit').first);
    await app.settle(const Duration(seconds: 1));
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('manage-channel-name')))
          .controller
          ?.text,
      'ship it',
    );
    await app.quit();
  });

  testWidgets('a confirmed delete leaves the list at once, and a rejected one '
      'brings the conversation back with a toast', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      beforeLaunch: (app) {
        app.relay.seed([
          app.relay.sign(
            kind: 39002,
            createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1,
            tags: [
              ['d', _general],
              ['p', app.relay.pubkey, '', 'owner'],
            ],
          ),
        ]);
        app.teammatePosts(_general, 'morning all', offline: true);
        app.teammatePosts(_random, 'lunch?', offline: true);
      },
    );
    await app.openTab('Messages');
    bool listed(String name) =>
        find.text(name).hitTestable().evaluate().isNotEmpty;

    Future<void> deleteGeneral() async {
      await app.tapText('general');
      await tester.tap(
        find.byKey(const ValueKey('channel-header-settings-trigger')),
      );
      await app.settle(const Duration(seconds: 1));
      await tester.scrollUntilVisible(
        find.text('Delete conversation').hitTestable(),
        200,
        scrollable: find.descendant(
          of: find.byKey(const ValueKey('channel-details-page-list')),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.tap(find.text('Delete conversation'));
      await app.settle(const Duration(seconds: 1));
      // Delete still asks first.
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    }

    // A rejected delete brings the chat back and says so.
    app.relay.rejectNext(
      'restricted: not allowed',
      match: (event) => event.kind == 9008,
    );
    await deleteGeneral();
    await app.settle(const Duration(seconds: 1));
    expect(app.sent(9008), hasLength(1));
    expect(listed('general'), isTrue);
    expect(
      find.text('Couldn\u2019t delete conversation. Try again.'),
      findsOneWidget,
    );
    await app.settle(const Duration(seconds: 7));

    // The chat is gone as soon as the screens are back, before the relay
    // answers.
    final ok = app.relay.holdOk();
    await deleteGeneral();
    await app.settle(const Duration(seconds: 1));
    expect(app.sent(9008), hasLength(2));
    expect(listed('general'), isFalse);
    expect(listed('random'), isTrue);
    // The relay forgets the group once it applies the delete.
    app.relay.stored.removeWhere(
      (event) =>
          event.kind >= 39000 &&
          event.kind <= 39003 &&
          event.getTagValue('d') == _general,
    );
    ok.complete();
    await app.settle();
    expect(listed('general'), isFalse);
    await app.quit();
  });
}
