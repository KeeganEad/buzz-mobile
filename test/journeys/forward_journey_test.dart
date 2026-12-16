import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/forward/forward_models.dart';
import 'package:buzz/features/channels/forward/forward_sheet.dart';
import 'package:buzz/features/channels/text_outbox_provider.dart';
import 'package:buzz/shared/drafts/compose_drafts_provider.dart';
import 'package:buzz/shared/forward/forward_snapshot.dart';
import 'package:buzz/shared/me/default_agent.dart';
import 'package:buzz/shared/me/me_assistants.dart';
import 'package:buzz/shared/me/me_groups.dart';
import 'package:buzz/shared/me/me_sync.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/outbox/text_outbox_store.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart' show Override;
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _random = '22222222-2222-4222-8222-222222222222';
const _secret = '33333333-3333-4333-8333-333333333333';
const _solo = '44444444-4444-4444-8444-444444444444';
const _dm = '55555555-5555-4555-8555-555555555555';

NostrEvent _forwardTo(AppJourney app, String channel) => app
    .sent(EventKind.streamMessage)
    .singleWhere((e) => e.getTagValue('h') == channel);

/// The community the outbox saves under, which a journey can switch.
final _community = NotifierProvider<_Community, String>(_Community.new);

class _Community extends Notifier<String> {
  @override
  String build() => 'journey';

  void set(String id) => state = id;
}

/// The message outbox, saved in a fresh folder as on a phone.
List<Override> _outbox() {
  final root = Directory.systemTemp.createTempSync('forward-outbox');
  addTearDown(() => root.deleteSync(recursive: true));
  // The outbox needs real async time, which also lets these app plugins
  // reach their channels.
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  for (final name in [
    'com.llfbandit.app_links/events',
    'dev.fluttercommunity.plus/connectivity_status',
  ]) {
    // Left in place: the app cancels these streams after the test ends.
    messenger.setMockStreamHandler(
      EventChannel(name),
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  }
  const badge = MethodChannel('app_badge_plus');
  messenger.setMockMethodCallHandler(badge, (_) async => null);
  return [
    textOutboxSupportedProvider.overrideWithValue(true),
    textOutboxDirectoryProvider.overrideWith((_) async => root),
    textOutboxScopeProvider.overrideWith((ref) {
      final pubkey = ref.watch(myPubkeyProvider);
      final community = ref.watch(_community);
      return pubkey == null ? null : (communityId: community, pubkey: pubkey);
    }),
  ];
}

/// Pumps until [ready], giving the outbox's database isolate real time to
/// answer in between. Bounded by real time, since a slow machine needs more
/// rounds.
Future<void> _until(AppJourney app, bool Function() ready) async {
  final waited = Stopwatch()..start();
  while (!ready() && waited.elapsed < const Duration(seconds: 30)) {
    await app.tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await app.settle(const Duration(milliseconds: 200));
  }
  expect(ready(), isTrue, reason: 'timed out waiting');
}

/// Switches the app to another community, as a notification for one does:
/// the relay and the outbox scope both change.
Future<TextOutboxScope> _switchCommunity(
  AppJourney app,
  ProviderContainer container,
) async {
  final config = container.read(relayConfigProvider);
  final pubkey = container.read(textOutboxScopeProvider)!.pubkey;
  container
      .read(relayConfigProvider.notifier)
      .update(baseUrl: 'https://other.test', nsec: config.nsec);
  container.read(_community.notifier).set('elsewhere');
  await app.settle();
  return (communityId: 'elsewhere', pubkey: pubkey);
}

/// Fails unless nothing was opened, forwarded or saved in either outbox.
Future<void> _expectNothingForwarded(
  AppJourney app,
  ProviderContainer container,
  List<TextOutboxScope> scopes,
) async {
  expect(app.sent(41010), isEmpty, reason: 'no DM is opened');
  expect(
    app
        .sent(EventKind.streamMessage)
        .where((e) => e.tags.any((t) => t.first == forwardTagName)),
    isEmpty,
  );
  for (final scope in scopes) {
    final saved = container.listen(
      textOutboxMessagesProvider(scope),
      (_, _) {},
    );
    await _until(app, () => saved.read().hasValue);
    expect(saved.read().value, isEmpty);
    saved.close();
  }
}

/// Starts the app with the Solo chat [_solo] holding the viewer and [agent].
/// [creator] owns it (the viewer by default); [solo] false makes it an old
/// mobile chat with no Solo marker.
Future<AppJourney> _startSolo(
  WidgetTester tester, {
  required String agent,
  String? creator,
  bool solo = true,
  List<Override> overrides = const [],
}) => AppJourney.start(
  tester,
  channels: {_general: 'general'},
  beforeLaunch: (app) => app.relay.seed([
    app.relay.sign(
      kind: 39002,
      tags: [
        ['d', _solo],
        ['p', app.relay.pubkey],
        ['p', agent],
      ],
    ),
    app.relay.sign(
      kind: 39000,
      tags: [
        ['d', _solo],
        ['name', 'design chat'],
        ['t', 'stream'],
        if (solo) ['t', 'buzz.solo'],
        ['private'],
        ['P', creator ?? app.relay.pubkey],
      ],
    ),
  ]),
  overrides: [
    ..._outbox(),
    meAssistantsProvider.overrideWith(
      (ref) => Future.value([
        AgentDirectoryEntry(pubkey: agent, displayName: 'Helper'),
      ]),
    ),
    meAssistantOwnershipProvider.overrideWith((ref, _) async => true),
    ...overrides,
  ],
);

/// Opens the forward note for a teammate's message into [_solo], and
/// returns the note's text as the sheet starts it.
Future<String> _openSoloNote(WidgetTester tester, AppJourney app) async {
  app.teammatePosts(_general, 'can you summarize this?');
  await app.openTab('Messages');
  await app.tapText('general');
  await tester.longPress(find.text('can you summarize this?'));
  await app.settle();
  await app.tapText('Forward');
  await tester.tap(find.byKey(const Key('forward-row-$_solo')));
  await app.settle();
  return _noteText(tester, app);
}

/// The note's text, opening the composer first.
Future<String> _noteText(WidgetTester tester, AppJourney app) async {
  final collapsed = _inSheet(
    find.byKey(const ValueKey('collapsed-composer-input')),
  );
  if (collapsed.evaluate().isNotEmpty) {
    await tester.tap(collapsed);
    await app.settle();
  }
  return tester
      .widget<TextField>(_inSheet(find.byType(TextField)))
      .controller!
      .text;
}

Finder _inSheet(Finder finder) =>
    find.descendant(of: find.byType(ForwardSheet), matching: finder);

/// Sets the note to [text] and sends the forward into [_solo].
Future<NostrEvent> _sendSoloNote(
  WidgetTester tester,
  AppJourney app,
  String text,
) async {
  await tester.enterText(_inSheet(find.byType(TextField)), text);
  await app.settle(const Duration(seconds: 1));
  await tester.tap(find.byIcon(BuzzIcons.arrowUp));
  await _until(
    app,
    () => app
        .sent(EventKind.streamMessage)
        .any((e) => e.getTagValue('h') == _solo),
  );
  return _forwardTo(app, _solo);
}

/// Forwards to Grace through the DM [_dm], which the app cached while it
/// was with Ada, nameless: the relay replaced her with Grace since. With
/// [staleSnapshot], the app read the DM's roster then and has since refreshed
/// the channel list; otherwise only the list is stale. [mention] mentions
/// Grace in the note. Returns the forward and Grace's key.
Future<(NostrEvent, String)> _forwardIntoChangedDm(
  WidgetTester tester, {
  required bool staleSnapshot,
  required bool mention,
}) async {
  final ada = nostr.Keys.generate();
  final grace = nostr.Keys.generate();
  late NostrEvent oldRoster;
  final app = await AppJourney.start(
    tester,
    channels: {_general: 'general'},
    overrides: _outbox(),
    beforeLaunch: (app) {
      oldRoster = app.relay.sign(
        kind: 39002,
        createdAt: 1000,
        tags: [
          ['d', _dm],
          ['p', app.relay.pubkey, '', 'member'],
          ['p', ada.public, '', 'member'],
        ],
      );
      app.relay.seed([
        oldRoster,
        app.relay.sign(
          kind: 39000,
          tags: [
            ['d', _dm],
            ['name', 'DM'],
            ['t', 'dm'],
            ['private'],
            ['p', app.relay.pubkey],
            ['p', ada.public],
          ],
        ),
        app.relay.sign(
          kind: 0,
          author: grace,
          tags: const [],
          content: '{"name":"grace","display_name":"Grace Example"}',
        ),
      ]);
    },
  );
  final container = ProviderScope.containerOf(
    tester.element(find.byType(Scaffold).first),
  );
  if (staleSnapshot) {
    final roster = container.listen(channelMembersProvider(_dm), (_, _) {});
    await _until(app, () => roster.read().hasValue);
    roster.close();
    await app.settle();
  }
  app.relay.stored.remove(oldRoster);
  app.relay.seed([
    app.relay.sign(
      kind: 39002,
      createdAt: 2000,
      tags: [
        ['d', _dm],
        ['p', app.relay.pubkey, '', 'member'],
        ['p', grace.public, '', 'member'],
      ],
    ),
  ]);
  if (staleSnapshot) {
    await container.read(channelsProvider.notifier).refresh();
    await app.settle();
    expect(
      container
          .read(channelsProvider.notifier)
          .cachedMembersForChannel(_dm)
          .map((m) => m.pubkey),
      contains(grace.public),
    );
  }

  app.teammatePosts(_general, 'the launch date moved');
  await app.openTab('Messages');
  await app.tapText('general');
  await tester.longPress(find.text('the launch date moved'));
  await app.settle();
  await app.tapText('Forward');
  await tester.enterText(find.byKey(const Key('forward-search')), 'grace');
  await app.settle();
  await tester.tap(find.byKey(Key('forward-person-${grace.public}')));
  await app.settle();
  final readsBefore = app.relay.reqs.length;
  await tester.tap(find.byKey(const Key('forward-next')));
  await app.settle();
  await app.tapText('Add a note (optional)');
  if (mention) {
    await tester.enterText(find.byType(TextField), 'fyi @grace');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.text('Grace Example').last);
  } else {
    await tester.enterText(find.byType(TextField), 'fyi');
  }
  await app.settle();
  await tester.tap(find.byIcon(BuzzIcons.arrowUp));
  await _until(
    app,
    () => app
        .sent(EventKind.streamMessage)
        .any((e) => e.tags.any((t) => t.first == 'buzz:forward')),
  );
  await app.settle();
  final forwarded = app
      .sent(EventKind.streamMessage)
      .singleWhere((e) => e.tags.any((t) => t.first == 'buzz:forward'));
  expect(forwarded.getTagValue('h'), _dm);
  // Opening the DM reads its roster once; the queued send reads no other.
  final rosterReads = app.relay.reqs
      .skip(readsBefore)
      .where(
        (req) => req
            .skip(2)
            .whereType<Map>()
            .any(
              (f) =>
                  ((f['kinds'] as List?)?.contains(39002) ?? false) &&
                  ((f['#d'] as List?)?.contains(_dm) ?? false),
            ),
      );
  expect(rosterReads, hasLength(1));
  await app.quit();
  return (forwarded, grace.public);
}

List<String> _pTags(NostrEvent event) => [
  for (final t in event.tags)
    if (t.first == 'p') t[1],
];

void main() {
  testWidgets('forward a message to another channel with a note: the sheet '
      'closes once it is saved, and a refusal leaves it to retry in that '
      'channel', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      overrides: _outbox(),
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

    // Only the forward: other publishes, like read state, pass.
    app.relay.rejectNext(
      'blocked: slow down',
      match: (e) =>
          e.kind == EventKind.streamMessage && e.getTagValue('h') == _random,
    );
    await app.tapText('Add a note (optional)');
    await tester.enterText(
      find.byType(TextField),
      'thought you would want this',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    // Saved in the outbox, so the sheet closes and the outbox sends it.
    await _until(
      app,
      () => find.byKey(const Key('forward-destination')).evaluate().isEmpty,
    );
    app.expectSees(['Sending to random']);
    await _until(
      app,
      () => app
          .sent(EventKind.streamMessage)
          .any((e) => e.getTagValue('h') == _random),
    );
    final refused = _forwardTo(app, _random);

    // The refusal shows in the other channel, with the note kept to retry.
    // Nothing reached random yet, so it is under See all.
    await app.back();
    await app.tapText('See all');
    await app.tapText('random');
    await _until(app, () => app.sees('Not sent'));
    app.expectSees(['thought you would want this']);
    expect(
      app.relay.stored.map((e) => e.id),
      isNot(contains(refused.id)),
      reason: 'the relay refused the forward itself',
    );
    await tester.tap(find.text('Retry'));
    await _until(app, () => !app.sees('Not sent'));

    final event = app
        .sent(EventKind.streamMessage)
        .where((e) => e.getTagValue('h') == _random)
        .last;
    expect(event.id, refused.id, reason: 'the retry reuses the event');
    expect(
      event.content,
      startsWith('thought you would want this\n\nForwarded message from '),
    );
    expect(event.content, endsWith('> the offsite is on friday'));
    expect(event.tags.where((t) => t.first == 'buzz:forward'), hasLength(1));
    expect(app.relay.stored.where((e) => e.id == event.id), hasLength(1));

    // It is in the other channel for everyone.
    app.expectSees(['Forwarded message from', 'the offsite is on friday']);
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
      overrides: _outbox(),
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
    // The sheet closes at once; check the brief notice before it fades.
    await _until(
      app,
      () => find.byKey(const Key('forward-destination')).evaluate().isEmpty,
    );
    app.expectSees(['Sending to Ada Example and Grace Example']);
    await _until(
      app,
      () => app
          .sent(EventKind.streamMessage)
          .any((e) => e.tags.any((t) => t.first == 'buzz:forward')),
    );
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
    // Opening the DM read its roster; the queued send starts no other read
    // or live subscription for it.
    final rosterReads = app.relay.reqs.where(
      (req) => req
          .skip(2)
          .whereType<Map>()
          .any(
            (f) =>
                ((f['kinds'] as List?)?.contains(39002) ?? false) &&
                ((f['#d'] as List?)?.contains(dmId) ?? false),
          ),
    );
    expect(rosterReads, hasLength(lessThanOrEqualTo(1)));
    await app.quit();
  });

  for (final staleSnapshot in [true, false]) {
    final stale = staleSnapshot
        ? 'a stale roster snapshot'
        : 'a stale channel list';
    testWidgets('a forward to people whose DM changed, over $stale, wakes no '
        'one for a plain note', (tester) async {
      final (event, _) = await _forwardIntoChangedDm(
        tester,
        staleSnapshot: staleSnapshot,
        mention: false,
      );
      expect(_pTags(event), isEmpty);
    });

    testWidgets('a forward to people whose DM changed, over $stale, wakes '
        'only who the note mentions', (tester) async {
      final (event, grace) = await _forwardIntoChangedDm(
        tester,
        staleSnapshot: staleSnapshot,
        mention: true,
      );
      expect(_pTags(event), [grace]);
    });
  }

  testWidgets('a switch to another community while the sheet is open stops '
      'the forward: nothing opens, sends or waits in either outbox', (
    tester,
  ) async {
    final ada = nostr.Keys.generate();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: _outbox(),
      beforeLaunch: (app) => app.relay.seed([
        app.relay.sign(
          kind: 0,
          author: ada,
          tags: const [],
          content: '{"name":"ada","display_name":"Ada Example"}',
        ),
      ]),
    );
    app.teammatePosts(_general, 'only for this community');
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.longPress(find.text('only for this community'));
    await app.settle();
    await app.tapText('Forward');
    await tester.enterText(find.byKey(const Key('forward-search')), 'ada');
    await app.settle();
    await tester.tap(find.byKey(Key('forward-person-${ada.public}')));
    await app.settle();
    await tester.tap(find.byKey(const Key('forward-next')));
    await app.settle();

    final container = ProviderScope.containerOf(
      tester.element(find.byKey(const Key('forward-destination'))),
    );
    final before = container.read(textOutboxScopeProvider)!;
    final after = await _switchCommunity(app, container);

    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await _until(app, () => app.sees('The community changed'));
    expect(find.byKey(const Key('forward-destination')), findsOneWidget);
    await _expectNothingForwarded(app, container, [before, after]);
    await app.quit();
  });

  testWidgets('a long-press menu left open across a community switch '
      'forwards nothing: Forward opens no sheet', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      overrides: _outbox(),
    );
    app.teammatePosts(_general, 'stay in this community');
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.longPress(find.text('stay in this community'));
    await app.settle();
    app.expectSees(['Forward']);

    final container = ProviderScope.containerOf(
      tester.element(find.text('Forward')),
    );
    final before = container.read(textOutboxScopeProvider)!;
    final after = await _switchCommunity(app, container);
    await app.tapText('Forward');

    expect(find.byKey(const Key('forward-search')), findsNothing);
    expect(app.sees('Forward to'), isFalse);
    await _expectNothingForwarded(app, container, [before, after]);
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
        forwardSenderProvider.overrideWithValue((_, _) => sent),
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
    app.expectSees(['Sending to New Solo chat']);
    await app.quit();
  });

  testWidgets('a forward into your Solo chat starts the note with a mention '
      'of its agent, without waiting on a refused roster read', (tester) async {
    final agent = nostr.Keys.generate().public;
    final app = await _startSolo(tester, agent: agent);
    // The chat's roster is already cached; a refused fresh read must not hold
    // the sheet.
    for (var i = 0; i < 20; i++) {
      app.relay.refuseReq(
        (filter) => (filter['kinds'] as List?)?.contains(39002) ?? false,
        'restricted: try later',
      );
    }
    final prefill = await _openSoloNote(tester, app);
    expect(prefill, startsWith('@'));
    expect(prefill, endsWith(' '));

    final event = await _sendSoloNote(tester, app, '${prefill}thoughts?');
    expect(event.content, startsWith('${prefill}thoughts?\n\nForwarded '));
    expect(event.tags.where((t) => t.first == 'p').map((t) => t[1]), [agent]);
    expect(find.byType(ForwardSheet), findsNothing);
    await app.quit();
  });

  testWidgets('an untouched prefilled mention takes the agent\'s name once '
      'its profile arrives', (tester) async {
    final agent = nostr.Keys.generate().public;
    final app = await _startSolo(tester, agent: agent);
    final prefill = await _openSoloNote(tester, app);
    expect(prefill, startsWith('@'));
    expect(prefill, isNot('@Helper '));

    ProviderScope.containerOf(tester.element(find.byType(ForwardSheet)))
        .read(userCacheProvider.notifier)
        .put(UserProfile(pubkey: agent, displayName: 'Helper'));
    await app.settle();
    expect(await _noteText(tester, app), '@Helper ');

    final event = await _sendSoloNote(tester, app, '@Helper thoughts?');
    expect(event.tags.where((t) => t.first == 'p').map((t) => t[1]), [agent]);
    await app.quit();
  });

  testWidgets('a deleted prefilled mention stays deleted when the agent\'s '
      'profile arrives', (tester) async {
    final agent = nostr.Keys.generate().public;
    final app = await _startSolo(tester, agent: agent);
    expect(await _openSoloNote(tester, app), startsWith('@'));
    await tester.enterText(_inSheet(find.byType(TextField)), '');
    await app.settle();

    ProviderScope.containerOf(tester.element(find.byType(ForwardSheet)))
        .read(userCacheProvider.notifier)
        .put(UserProfile(pubkey: agent, displayName: 'Helper'));
    await app.settle();
    expect(await _noteText(tester, app), isEmpty);

    final event = await _sendSoloNote(tester, app, 'thoughts?');
    expect(event.tags.where((t) => t.first == 'p'), isEmpty);
    await app.quit();
  });

  testWidgets('an old mobile Solo chat starts the note with its agent', (
    tester,
  ) async {
    final agent = nostr.Keys.generate().public;
    final app = await _startSolo(
      tester,
      agent: agent,
      solo: false,
      overrides: [
        meGroupsProvider.overrideWith(
          (ref) => Stream.value(const MeGroups(channels: [_solo])),
        ),
      ],
    );
    final prefill = await _openSoloNote(tester, app);
    expect(prefill, startsWith('@'));

    final event = await _sendSoloNote(tester, app, '${prefill}thoughts?');
    expect(event.tags.where((t) => t.first == 'p').map((t) => t[1]), [agent]);
    await app.quit();
  });

  testWidgets('a prefilled mention is no draft until edited, an untouched one '
      'leaves with the Solo chat, and a deleted one wakes no one', (
    tester,
  ) async {
    final agent = nostr.Keys.generate().public;
    final app = await _startSolo(tester, agent: agent);
    expect(await _openSoloNote(tester, app), startsWith('@'));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ForwardSheet)),
    );
    // An untouched prefill takes no slot from the saved drafts.
    expect(
      container
          .read(composeDraftsProvider)
          .where((d) => d.key.startsWith('forward-note:')),
      isEmpty,
    );

    Future<void> pick(String channel) async {
      await tester.tap(find.byKey(const Key('forward-change-destination')));
      await app.settle();
      await tester.tap(find.byKey(Key('forward-row-$channel')));
      await app.settle();
    }

    await pick(_general);
    expect(await _noteText(tester, app), isEmpty);
    await pick(_solo);
    expect(await _noteText(tester, app), startsWith('@'));

    // An edited note is the viewer's own and stays across a change.
    await tester.enterText(_inSheet(find.byType(TextField)), 'thoughts?');
    await app.settle(const Duration(seconds: 1));
    await pick(_general);
    expect(await _noteText(tester, app), 'thoughts?');
    await pick(_solo);
    expect(await _noteText(tester, app), 'thoughts?');

    final event = await _sendSoloNote(tester, app, 'thoughts?');
    expect(event.content, startsWith('thoughts?\n\nForwarded message from '));
    expect(event.tags.where((t) => t.first == 'p'), isEmpty);
    await app.quit();
  });

  testWidgets('someone else\'s Solo chat starts an empty note and wakes no '
      'agent', (tester) async {
    final agent = nostr.Keys.generate().public;
    final app = await _startSolo(
      tester,
      agent: agent,
      creator: nostr.Keys.generate().public,
    );
    expect(await _openSoloNote(tester, app), isEmpty);

    final event = await _sendSoloNote(tester, app, 'thoughts?');
    expect(event.tags.where((t) => t.first == 'p'), isEmpty);
    await app.quit();
  });

  testWidgets('a forward in flight holds the sheet open, so a failure keeps '
      'the note for another try', (tester) async {
    final sender = _HeldSender();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      overrides: [forwardSenderProvider.overrideWithValue((_, _) => sender)],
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
