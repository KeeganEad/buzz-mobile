import 'package:buzz/features/channels/forward/forward_models.dart';
import 'package:buzz/features/channels/forward/forward_sheet.dart';
import 'package:buzz/shared/forward/forward_snapshot.dart';
import 'package:buzz/shared/me/default_agent.dart';
import 'package:buzz/shared/me/me_assistants.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _random = '22222222-2222-4222-8222-222222222222';
const _secret = '33333333-3333-4333-8333-333333333333';

NostrEvent _forwardTo(AppJourney app, String channel) => app
    .sent(EventKind.streamMessage)
    .singleWhere((e) => e.getTagValue('h') == channel);

void main() {
  testWidgets('forward a message to another channel with a note, retrying '
      'after a refusal without sending it twice', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
    );
    app.teammatePosts(_general, 'the offsite is on friday');
    await app.openTab('Messages');
    await app.tapText('general');

    await tester.longPress(find.text('the offsite is on friday'));
    await app.settle();
    app.expectSees(['Forward']);
    await app.tapText('Forward');

    // Before typing, the picker lists recent conversations.
    app.expectSees(['Forward to', 'general', 'random']);
    await app.tapText('random');
    app.expectSees(['random', 'the offsite is on friday']);

    app.relay.rejectNext('blocked: slow down');
    await app.tapText('Add a note (optional)');
    await tester.enterText(
      find.byType(TextField),
      'thought you would want this',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();

    // The refusal leaves the sheet open with the note kept, so it can be
    // sent again.
    app.expectSees(['blocked: slow down']);
    expect(find.text('thought you would want this'), findsWidgets);
    final refused = _forwardTo(app, _random);

    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();

    final accepted = app
        .sent(EventKind.streamMessage)
        .where((e) => e.getTagValue('h') == _random)
        .toList();
    expect(accepted, hasLength(2));
    expect(accepted.last.id, refused.id, reason: 'the retry reuses the event');
    final event = accepted.last;
    expect(
      event.content,
      startsWith('thought you would want this\n\nForwarded message from '),
    );
    expect(event.content, endsWith('> the offsite is on friday'));
    expect(event.tags.where((t) => t.first == 'buzz:forward'), hasLength(1));
    expect(app.relay.stored.where((e) => e.id == event.id), hasLength(1));
    app.expectSees(['Forwarded to random']);

    // It is in the other channel for everyone.
    await app.back();
    await app.tapText('random');
    app.expectSees([
      'thought you would want this',
      'Forwarded message from',
      'the offsite is on friday',
    ]);
    await app.quit();
  });

  testWidgets('forward to two people opens their DM and mentions one in the '
      'note, telling a private source it is being shared', (tester) async {
    final ada = nostr.Keys.generate();
    final grace = nostr.Keys.generate();
    final app = await AppJourney.start(
      tester,
      channels: {_secret: 'secret plans'},
      private: {_secret},
      beforeLaunch: (app) {
        for (final (keys, name) in [
          (ada, 'Ada Example'),
          (grace, 'Grace Example'),
        ]) {
          app.relay.seed([
            app.relay.sign(
              kind: 0,
              author: keys,
              tags: const [],
              content:
                  '{"name":"${name.split(' ').first.toLowerCase()}",'
                  '"display_name":"$name"}',
            ),
          ]);
        }
      },
    );
    app.teammatePosts(_secret, 'the launch date moved');
    await app.openTab('Messages');
    await app.tapText('secret plans');
    await tester.longPress(find.text('the launch date moved'));
    await app.settle();
    await app.tapText('Forward');

    // Typing searches people. Each pick becomes a chip.
    await tester.enterText(find.byKey(const Key('forward-search')), 'exam');
    await app.settle();
    app.expectSees(['Ada Example', 'Grace Example']);
    await tester.tap(find.byKey(Key('forward-person-${ada.public}')));
    await app.settle();
    await tester.enterText(find.byKey(const Key('forward-search')), 'grace');
    await app.settle();
    await tester.tap(find.byKey(Key('forward-person-${grace.public}')));
    await app.settle();
    app.expectSees(['Remove Ada Example', 'Remove Grace Example']);
    await tester.tap(find.byKey(const Key('forward-next')));
    await app.settle();

    app.expectSees([
      'Ada Example and Grace Example',
      'Ada Example and Grace Example will be able to read this message, '
          'even if they can’t see where it came from.',
    ]);

    await app.tapText('Add a note (optional)');
    await tester.enterText(find.byType(TextField), 'fyi @ada');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.text('Ada Example').last);
    await app.settle();
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();

    final dm = app.sent(41010).single;
    // Never with history, which would join people to an existing DM.
    expect(dm.tags.where((t) => t.first == 'history'), isEmpty);
    expect(
      dm.tags.where((t) => t.first == 'p').map((t) => t[1]),
      unorderedEquals([ada.public, grace.public]),
    );
    final forwarded = app
        .sent(EventKind.streamMessage)
        .singleWhere((e) => e.tags.any((t) => t.first == 'buzz:forward'));
    expect(forwarded.getTagValue('h'), isNot(_secret));
    expect(
      forwarded.tags.where((t) => t.first == 'p').map((t) => t[1]),
      contains(ada.public),
    );
    expect(forwarded.content, contains('Ada Example'));
    expect(forwarded.content, endsWith('> the launch date moved'));
    app.expectSees(['Forwarded to Ada Example and Grace Example']);

    // The relay holds it in the DM of exactly these three people.
    final dmId = forwarded.getTagValue('h');
    expect(app.relay.stored.map((e) => e.id), contains(forwarded.id));
    final roster = app.relay.stored.singleWhere(
      (e) => e.kind == 39002 && e.getTagValue('d') == dmId,
    );
    expect(
      roster.tags.where((t) => t.first == 'p').map((t) => t[1]),
      unorderedEquals([app.relay.pubkey, ada.public, grace.public]),
    );
    await app.quit();
  });

  testWidgets('forward to a new Solo chat: the picker pins it above recent '
      'conversations, search narrows them, and the request names the Bestie', (
    tester,
  ) async {
    final bestie = nostr.Keys.generate().public;
    final sent = _RecordingSender();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      overrides: [
        defaultAgentProvider.overrideWith((ref) => Stream.value(bestie)),
        meAssistantsProvider.overrideWith(
          (ref) async => [
            AgentDirectoryEntry(pubkey: bestie, displayName: 'Bestie'),
          ],
        ),
        forwardSenderProvider.overrideWithValue((_) => sent),
      ],
    );
    app.teammatePosts(_general, 'worth a second look');
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.longPress(find.text('worth a second look'));
    await app.settle();
    await app.tapText('Forward');

    // Before typing: New Solo chat, then the Bestie, then recent chats.
    double top(Key key) => tester.getTopLeft(find.byKey(key)).dy;
    expect(
      top(const Key('forward-new-solo')),
      lessThan(top(const Key('forward-bestie'))),
    );
    expect(
      top(const Key('forward-bestie')),
      lessThan(top(const Key('forward-row-$_general'))),
    );
    expect(
      top(const Key('forward-row-$_general')),
      lessThan(top(const Key('forward-row-$_random'))),
      reason: 'recent conversations are newest first',
    );

    // Typing narrows the conversations.
    await tester.enterText(find.byKey(const Key('forward-search')), 'rand');
    await app.settle();
    expect(app.sees('random'), isTrue);
    expect(app.sees('general'), isFalse);
    await tester.enterText(find.byKey(const Key('forward-search')), '');
    await app.settle();

    await tester.tap(find.byKey(const Key('forward-new-solo')));
    await app.settle();
    app.expectSees(['New Solo chat', 'worth a second look']);
    // The source is a channel everyone can read, so no privacy line.
    expect(find.byKey(const Key('forward-disclosure')), findsNothing);

    await app.tapText('Add a note (optional)');
    await tester.enterText(find.byType(TextField), 'what do you think?');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();

    final request = sent.requests.single;
    expect(request.target, isA<ForwardNewSoloTarget>());
    expect((request.target as ForwardNewSoloTarget).agent.pubkey, bestie);
    expect(request.event.content, startsWith('what do you think?\n\n'));
    // The note, not the quoted copy, names the chat.
    expect(request.note, 'what do you think?');
    expect(request.event.content, endsWith('> worth a second look'));
    expect(
      request.event.tags.where((t) => t.first == forwardTagName),
      hasLength(1),
    );
    app.expectSees(['Forwarded to New Solo chat']);
    await app.quit();
  });

  testWidgets('a forward in flight holds the sheet open, so a failure keeps '
      'the note for another try', (tester) async {
    final sender = _HeldSender();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      overrides: [forwardSenderProvider.overrideWithValue((_) => sender)],
    );
    app.teammatePosts(_general, 'keep this one');
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.longPress(find.text('keep this one'));
    await app.settle();
    await app.tapText('Forward');
    await app.tapText('random');
    await app.tapText('Add a note (optional)');
    await tester.enterText(find.byType(TextField), 'do not lose me');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    expect(sender.pending, isNotNull);

    // Close, Change and a drag down all leave the sheet where it is.
    await tester.tap(find.byTooltip('Close sheet'));
    await app.settle();
    await tester.tap(find.byKey(const Key('forward-change-destination')));
    await app.settle();
    await tester.fling(
      find.byKey(const Key('forward-destination')),
      const Offset(0, 600),
      2000,
    );
    await app.settle();
    expect(find.byKey(const Key('forward-destination')), findsOneWidget);

    sender.pending!.completeError(Exception('relay unreachable'));
    await app.settle();
    expect(find.byKey(const Key('forward-destination')), findsOneWidget);
    expect(find.text('do not lose me'), findsWidgets);

    // Once the send has ended, Close works again.
    await tester.tap(find.byTooltip('Close sheet'));
    await app.settle();
    expect(find.byKey(const Key('forward-destination')), findsNothing);
    await app.quit();
  });
}

class _HeldSender implements ForwardSender {
  Completer<ForwardDelivery>? pending;

  @override
  Future<ForwardDelivery> send(ForwardRequest request) =>
      (pending = Completer<ForwardDelivery>()).future;
}

class _RecordingSender implements ForwardSender {
  final requests = <ForwardRequest>[];

  @override
  Future<ForwardDelivery> send(ForwardRequest request) async {
    requests.add(request);
    return ForwardDelivery(channelId: 'new', label: request.target.label);
  }
}
