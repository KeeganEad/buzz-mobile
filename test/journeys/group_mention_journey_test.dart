import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:math' show max;

import 'package:buzz/app.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/widgets/inbox_read_swipe.dart';
import 'package:buzz/features/activity/inbox_read_state.dart';
import 'package:buzz/features/channels/text_outbox_provider.dart';
import 'package:buzz/shared/outbox/text_outbox_store.dart';
import 'package:buzz/features/home/catch_up_feed.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/features/activity/activity_reader_mentions.dart';
import 'package:clock/clock.dart' as fake;
import 'package:buzz/features/channels/mentions/mentionable_groups_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart' show Override;
import 'package:buzz/shared/profile/profile_event_parser.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/features/channels/message_mention_pill.dart';
import 'package:buzz/shared/drafts/compose_drafts_provider.dart';
import 'package:buzz/shared/mentions/mention_tags.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_discovery_fetch.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart'
    show QuietAgentConversation;
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/fake_relay.dart';
import '../helpers/relay_document.dart';
import 'app_journey.dart';
import 'quiet_agent_journey_support.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _eng = '22222222-2222-4222-8222-222222222222';
const _design = '33333333-3333-4333-8333-333333333333';
const _random = '44444444-4444-4444-8444-444444444444';
// A channel nothing mentions a group in.
const _projects = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
// A quiet channel: one old mention of a group, under many newer ones elsewhere.
const _quiet = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
// A mentionable group of 33, the phone among them: 32 others.
const _staff = '77777777-7777-4777-8777-777777777777';
// A group whose handle a person in general shares.
const _ops = '88888888-8888-4888-8888-888888888888';

/// How long the channel list takes to read again after a change it was
/// told about: its quiet wait, and the gap it keeps between reads.
const _listReads = Duration(seconds: 12);

/// Replaces [id]'s roster, as the relay does when its members change.
void _setRoster(
  FakeRelay relay,
  nostr.Keys relayKeys,
  String id,
  List<String> members, {
  required int at,
}) {
  relay.stored.removeWhere(
    (event) => event.kind == 39002 && event.getTagValue('d') == id,
  );
  relay.seed([
    relay.sign(
      kind: 39002,
      author: relayKeys,
      createdAt: at,
      tags: [
        ['d', id],
        ['t', 'group'],
        for (final member in members) ['p', member],
      ],
    ),
  ]);
}

String _manyGroup(int i) =>
    '99999999-9999-4999-8999-${i.toRadixString(16).padLeft(12, '0')}';

/// Stores [metadata] as the group's only kind:39000, as the relay does: it is
/// replaceable.
void _replaceMetadata(FakeRelay relay, NostrEvent metadata) {
  relay.stored.removeWhere(
    (event) =>
        event.kind == 39000 &&
        event.getTagValue('d') == metadata.getTagValue('d'),
  );
  relay.seed([metadata]);
}

/// How many queries the channel list's own roster read has made: the ones
/// for the viewer's memberships, which opt out of group rosters. Each read is
/// a page and the empty page after it.
int _listRosterQueries(FakeRelay relay) =>
    [for (final query in relay.queries) ...query]
        .where(
          (f) =>
              (f['kinds'] as List?)?.contains(39002) == true &&
              f['#p'] != null &&
              f['#t'] == null,
        )
        .length;

/// Whether [filter] names a group id among its `#h` channels.
bool _namesInH(Map<dynamic, dynamic> filter, Set<String> groups) =>
    ((filter['#h'] as List?) ?? const []).any(groups.contains);

void main() {
  testWidgets('a teammate mentions a group the phone is in, and the phone '
      'mentions a group back', (tester) async {
    final relayKeys = nostr.Keys.generate();
    final avery = nostr.Keys.generate();
    // In random with the phone, not in general and not in staff.
    final quinn = nostr.Keys.generate();
    // In general with the phone, and named like the group ops.
    final opsPerson = nostr.Keys.generate();
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final launchedAt = clock;
    // Newer than the last, and no older than the test's clock, which the
    // phone's live reads start from.
    int tick() =>
        clock = max(clock + 1, fake.clock.now().millisecondsSinceEpoch ~/ 1000);
    // When the relay's NIP-11 document arrives; the last step holds it back.
    var relayInfo = Completer<void>()..complete();
    final app = await AppJourney.start(
      tester,
      channels: {
        _general: 'general',
        _random: 'random',
        _projects: 'projects',
        _quiet: 'quiet',
      },
      overrides: [
        // Profile parsing is real, off the isolate fake async can't run.
        profileEventBatchParserProvider.overrideWithValue(
          (events) async => events.map(parseProfileEvent).toList(),
        ),
        // The relay's NIP-11 document: it signs as `relayKeys`, routes group
        // mentions, and reads the mentions of the reader's groups.
        relayDocumentOverride(
          () => relayInfo.future.then(
            (_) => RelayInformation(
              self: relayKeys.public,
              extensions: const {
                'buzz-mentionable-groups',
                'buzz-live-mentions',
              },
              readerGroupMentions: readerGroupMentions,
            ),
          ),
        ),
      ],
      beforeLaunch: (app) {
        NostrEvent group(String id, String handle, {bool mentionable = true}) =>
            app.relay.sign(
              kind: 39000,
              author: relayKeys,
              createdAt: launchedAt - 1000,
              tags: [
                ['d', id],
                ['name', handle],
                ['t', 'group'],
                if (mentionable) ['t', 'mentionable'],
                ['handle', handle],
                if (mentionable) ['mentionable'],
              ],
            );
        // The relay knows the phone is in eng and staff.
        app.relay.readerGroups.addAll({_eng, _staff});
        app.relay.seed([
          group(_eng, 'eng'),
          group(_staff, 'staff'),
          group(_ops, 'ops'),
          // 33 more groups than a message may mention, for the limit.
          for (var i = 0; i < 33; i++) group(_manyGroup(i), 'many$i'),
          // The phone has been in eng and staff since before the launch.
          for (final id in [_eng, _staff])
            app.relay.sign(
              kind: EventKind.memberAddedNotification,
              createdAt: launchedAt - 500,
              author: relayKeys,
              tags: [
                ['p', app.relay.pubkey],
                ['h', id],
                ['t', 'group'],
              ],
            ),
          app.relay.sign(
            kind: 39002,
            author: relayKeys,
            tags: [
              ['d', _staff],
              ['t', 'group'],
              ['p', app.relay.pubkey],
              ['p', avery.public],
              for (var i = 0; i < 31; i++) ['p', nostr.Keys.generate().public],
            ],
          ),
          app.relay.sign(
            kind: 39002,
            author: relayKeys,
            tags: [
              ['d', _ops],
              ['t', 'group'],
              ['p', avery.public],
            ],
          ),
          app.relay.sign(
            kind: 39002,
            createdAt: launchedAt + 5,
            tags: [
              ['d', _general],
              ['p', app.relay.pubkey],
              ['p', opsPerson.public],
            ],
          ),
          app.relay.sign(
            kind: 0,
            author: opsPerson,
            content: '{"name":"Ops","display_name":"Ops"}',
            tags: const [],
          ),
          app.relay.sign(
            kind: 39002,
            createdAt: launchedAt + 5,
            tags: [
              ['d', _random],
              ['p', app.relay.pubkey],
              ['p', quinn.public],
            ],
          ),
          app.relay.sign(
            kind: 0,
            author: quinn,
            content: '{"name":"Quinn","display_name":"Quinn"}',
            tags: const [],
          ),
          // Not mentionable: never offered, never a chip.
          group(_design, 'design', mentionable: false),
          app.relay.sign(
            kind: 39002,
            author: relayKeys,
            tags: [
              ['d', _eng],
              ['t', 'group'],
              ['p', app.relay.pubkey],
              ['p', avery.public],
            ],
          ),
        ]);
      },
    );
    await app.openTab('Messages');
    expect(app.badges, isEmpty);

    // A group mention reaches the phone as a mention of its own.
    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: '@eng please review the launch plan',
        createdAt: tick(),
        author: avery,
        tags: [
          ['h', _general],
          ['g', _eng],
        ],
      ),
    );
    await app.settle();
    expect(app.badges['general'], 'Needs your attention');

    // A group that isn't mentionable mentions nobody: ordinary unread.
    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: '@design have a look',
        createdAt: tick(),
        author: avery,
        tags: [
          ['h', _random],
          ['g', _design],
        ],
      ),
    );
    await app.settle();
    expect(app.badges['random'], 'Unread');

    // A dropped connection keeps the phone's groups: the mention keeps its
    // attention through the reconnect.
    app.relay.drop();
    await app.settle(const Duration(seconds: 10));
    expect(app.relay.sockets.length, greaterThan(1), reason: 'reconnected');
    expect(app.badges['general'], 'Needs your attention');

    await app.tapText('general');
    expect(app.sees('please review the launch plan'), isTrue);
    // The received group mention draws as the group's chip.
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is MessageMentionPill &&
            widget.pubkey == groupMentionKey(_eng) &&
            widget.label == 'eng',
      ),
      findsOneWidget,
    );

    // The phone mentions the group: one chip, sent as one `g` tag.
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(find.byType(TextField), '@en');
    await app.settle(const Duration(seconds: 1));
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    expect(
      find.descendant(of: popover, matching: find.text('group')),
      findsOneWidget,
    );
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(
      find.byType(TextField),
      '${tester.widget<TextField>(find.byType(TextField)).controller!.text}'
      'thanks all',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    // Avery is in the group but not in general: asked about, as a person
    // outside the conversation would be. Doing nothing still sends the
    // group mention, and adds no reference per member.
    app.expectSees(['1 member of @eng is not in this conversation']);
    await app.tapText('Do nothing');

    final sent = app.sent(EventKind.streamMessage).single;
    expect(sent.content, '@eng thanks all');
    expect(
      sent.tags
          .where((tag) => const {'g', 'p', 'mention'}.contains(tag[0]))
          .toList(),
      [
        ['g', _eng],
      ],
    );

    // A group of 33 with the phone in it, and one person outside the
    // conversation. The relay leaves the sender out of a group's push, so
    // the group reaches 32 people: 33 if Quinn is notified too, 32 if not.
    // Inviting notifies Quinn, so it is refused and nobody is added; doing
    // nothing names Quinn without notifying, so the message goes.
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    String draft() => tester.widget<TextField>(composer).controller!.text;
    await tester.enterText(composer, '@sta');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(
      find.descendant(of: popover, matching: find.text('staff')),
    );
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}and @Qui');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(
      find.descendant(of: popover, matching: find.text('Quinn')),
    );
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}standup moved');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    expect(app.sees('at most 32 people'), isFalse);
    await app.tapText('Invite');
    expect(app.sees('at most 32 people'), isTrue);
    expect(app.relay.published.where((event) => event.kind == 9000), isEmpty);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    await app.tapText('Do nothing');
    final within = app.sent(EventKind.streamMessage).last;
    expect(within.content, '@staff and @Quinn standup moved');
    expect(
      within.tags
          .where((tag) => const {'g', 'p', 'mention'}.contains(tag[0]))
          .toList(),
      [
        ['g', _staff],
        ['mention', quinn.public],
      ],
    );

    // An admin turns the group off while its chip sits in the composer: the
    // send reads the group again, and keeps `@eng` as text, no `g`. The relay stamps metadata when it
    // changes: now, and newer than the last.
    var metadataClock = launchedAt;
    NostrEvent engMetadata({required bool mentionable}) => app.relay.sign(
      kind: 39000,
      author: relayKeys,
      createdAt: metadataClock = max(
        metadataClock + 1,
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ),
      tags: [
        ['d', _eng],
        ['name', 'eng'],
        ['t', 'group'],
        if (mentionable) ['t', 'mentionable'],
        ['handle', 'eng'],
        if (mentionable) ['mentionable'],
      ],
    );
    // An admin edit: the relay stores fresh metadata. The phone is not told;
    // it reads the community's groups again on its next connection.
    Future<void> adminEditsEng({required bool mentionable}) async {
      _replaceMetadata(app.relay, engMetadata(mentionable: mentionable));
      app.relay.drop();
      await app.settle(_listReads);
    }

    Future<void> openComposer() async {
      if (find.byType(TextField).evaluate().isNotEmpty) return;
      await tester.tap(find.text('Message'));
      await app.settle(const Duration(seconds: 1));
    }

    await openComposer();
    await tester.enterText(find.byType(TextField), '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await adminEditsEng(mentionable: false);
    await tester.enterText(
      find.byType(TextField),
      '${tester.widget<TextField>(find.byType(TextField)).controller!.text}'
      'never mind',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    final textOnly = app.sent(EventKind.streamMessage).last;
    expect(textOnly.content, '@eng never mind');
    expect(textOnly.tags.where((tag) => tag[0] == 'g'), isEmpty);
    // Turned back on: offered again once the community's groups are read.
    await adminEditsEng(mentionable: true);
    await openComposer();
    await tester.enterText(find.byType(TextField), '@en');
    await app.settle();
    expect(
      find.descendant(of: popover, matching: find.text('group')),
      findsOneWidget,
    );
    await tester.enterText(find.byType(TextField), '');
    await app.settle(const Duration(seconds: 1));

    // The phone is in eng, whose member Avery is outside this channel. With
    // the prompt open an admin turns eng off, and the phone hears nothing of
    // it. The sender confirmed Avery, so Avery is added as shown, with no
    // second look at eng. The relay rejects the message for its `g` tag: the
    // send fails as any other, with the draft kept. Sending again reads eng
    // afresh, so it goes out as text and adds nobody more.
    await openComposer();
    await tester.enterText(find.byType(TextField), '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(
      find.byType(TextField),
      '${tester.widget<TextField>(find.byType(TextField)).controller!.text}'
      'while you were deciding',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    app.expectSees(['1 member of @eng is not in this conversation']);
    _replaceMetadata(app.relay, engMetadata(mentionable: false));
    bool namesEng(NostrEvent event) =>
        event.tags.any((tag) => tag[0] == 'g' && tag[1] == _eng);
    app.relay.rejectNext(groupTagRefusal, match: namesEng);
    await app.tapText('Invite');
    await app.settle(const Duration(milliseconds: 500));
    expect(app.sees('g tag must name a mentionable group'), isTrue);
    await app.settle(const Duration(milliseconds: 1500));
    expect(
      [
        for (final event in app.relay.published)
          if (event.kind == 9000) event.getTagValue('p'),
      ],
      [avery.public],
    );
    // The notice has gone, and the list has read eng again, before the send
    // button can be reached. The draft is kept.
    await app.settle(const Duration(seconds: 10));
    expect(
      find.textContaining('while you were deciding', findRichText: true),
      findsOneWidget,
    );
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    final disabled = app.sent(EventKind.streamMessage).last;
    expect(disabled.content, '@eng while you were deciding');
    expect(disabled.tags.where((tag) => tag[0] == 'g'), isEmpty);
    expect(
      app.relay.published.where((event) => event.kind == 9000),
      hasLength(1),
    );
    expect(app.sees('g tag must name a mentionable group'), isFalse);

    // Two groups, and only one of them is off: eng, which the phone is in,
    // and ops, which it is not. Sending reads both afresh, and sending
    // again keeps ops as a group and sends eng as text.
    await adminEditsEng(mentionable: true);
    await app.settle(const Duration(seconds: 10));
    await openComposer();
    await tester.enterText(find.byType(TextField), '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(
      find.byType(TextField),
      '${tester.widget<TextField>(find.byType(TextField)).controller!.text}'
      'and @ops',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('ops')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(
      find.byType(TextField),
      '${tester.widget<TextField>(find.byType(TextField)).controller!.text}'
      'one of us is off',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    app.expectSees(['1 member of @eng', '1 member of @ops']);
    _replaceMetadata(app.relay, engMetadata(mentionable: false));
    app.relay.rejectNext(groupTagRefusal, match: namesEng);
    await app.tapText('Invite');
    await app.settle(const Duration(milliseconds: 500));
    expect(app.sees('g tag must name a mentionable group'), isTrue);
    await app.settle(const Duration(seconds: 10));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    // Avery is asked about again here, since the roster read has not changed.
    await app.tapText('Do nothing');
    await app.settle();
    final oneOff = app.sent(EventKind.streamMessage).last;
    expect(oneOff.content, '@eng and @ops one of us is off');
    expect(
      oneOff.tags.where((tag) => tag[0] == 'g').map((tag) => tag[1]).toList(),
      [_ops],
    );
    // Back as it was for what follows.
    await adminEditsEng(mentionable: true);
    await app.settle(const Duration(seconds: 10));

    // A reply mentions the group in a thread the phone isn't in: only the
    // group makes it a mention.
    await app.openTab('Messages');
    final root = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'release checklist',
      createdAt: tick(),
      author: avery,
      tags: [
        ['h', _random],
      ],
    );
    app.relay.deliver(root);
    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: '@eng can someone sign off?',
        createdAt: tick(),
        author: avery,
        tags: [
          ['h', _random],
          ['e', root.id, '', 'root'],
          ['e', root.id, '', 'reply'],
          ['g', _eng],
        ],
      ),
    );
    await app.settle();
    expect(
      app.badges['random'],
      'Needs your attention',
      reason: app.screen.join(' | ').replaceAll('\n', ' '),
    );

    // Removed from the group: the relay no longer returns its mentions, so
    // the next one is ordinary unread, and Activity does not list it.
    _setRoster(app.relay, relayKeys, _eng, [avery.public], at: tick());
    app.relay.readerGroups.remove(_eng);
    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: '@eng anyone left?',
        createdAt: tick(),
        author: avery,
        tags: [
          ['h', _projects],
          ['g', _eng],
        ],
      ),
    );
    await app.settle();
    expect(app.badges['projects'], 'Unread');
    await app.openTab('Activity');
    expect(app.sees('anyone left?'), isFalse);
    expect(app.sees('can someone sign off?'), isTrue);

    // A message may mention at most 32 groups. 33 chips are refused before
    // any group's members are read or anyone is asked about.
    await app.openTab('Messages');
    await app.tapText('general');
    await openComposer();
    for (var i = 0; i < 33; i++) {
      await tester.enterText(composer, '${draft()}@many$i');
      await app.settle(const Duration(seconds: 1));
      await tester.tap(
        find.descendant(of: popover, matching: find.text('many$i')),
      );
      await app.settle(const Duration(seconds: 1));
    }
    await tester.enterText(composer, '${draft()}all hands');
    await app.settle(const Duration(seconds: 1));
    final sentBefore = app.sent(EventKind.streamMessage).length;
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    expect(app.sees('at most 32 groups'), isTrue);
    expect(app.sent(EventKind.streamMessage), hasLength(sentBefore));
    final manyIds = {for (var i = 0; i < 33; i++) _manyGroup(i)};
    Iterable<Map<dynamic, dynamic>> everyFilter() => [
      for (final query in app.relay.queries) ...query,
      for (final req in app.relay.reqs) ...req.skip(2).whereType<Map>(),
    ];
    expect(
      everyFilter().where(
        (filter) => ((filter['#d'] as List?) ?? const []).any(manyIds.contains),
      ),
      isEmpty,
      reason: 'no group roster is read for a send that is refused',
    );
    await tester.enterText(composer, '');
    await app.settle(const Duration(seconds: 1));

    // A group and a person with the same name in one message. The person is
    // written with their key, the group by its handle alone, and each still
    // draws as its own chip.
    await tester.enterText(composer, '@Op');
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '@ops');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('ops')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}and @Ops');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('Ops')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}please look');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    await app.tapText('Do nothing');
    final namesakes = app.sent(EventKind.streamMessage).last;
    expect(
      namesakes.content,
      '@ops and @Ops (${opsPerson.public}) please look',
    );
    expect(
      namesakes.tags
          .where((tag) => const {'g', 'p', 'mention'}.contains(tag[0]))
          .toList(),
      [
        ['p', opsPerson.public],
        ['g', _ops],
      ],
    );
    Finder chip(String key, String label) => find.byWidgetPredicate(
      (widget) =>
          widget is MessageMentionPill &&
          widget.pubkey == key &&
          widget.label == label,
    );
    // One in each message that names ops: this one and the two-group one.
    expect(chip(groupMentionKey(_ops), 'ops'), findsNWidgets(2));
    // The group keeps the bare handle, so the person's chip carries the
    // short form of their key.
    expect(
      chip(
        opsPerson.public,
        'Ops (${opsPerson.public.substring(0, 8)}…'
        '${opsPerson.public.substring(60)})',
      ),
      findsOneWidget,
    );

    // Two groups share Avery. Each group's entry counts its own members, and
    // Avery is added once.
    await openComposer();
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}and @ops');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('ops')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}share the notes');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    app.expectSees(['1 member of @eng', '1 member of @ops']);
    await app.tapText('Invite');
    await app.settle(const Duration(seconds: 2));
    expect(
      [
        for (final event in app.relay.published)
          if (event.kind == 9000) event.getTagValue('p'),
      ],
      [avery.public, avery.public, avery.public],
      reason: 'one add for Avery in each of the steps above, and one in this',
    );
    final shared = app.sent(EventKind.streamMessage).last;
    expect(
      shared.tags.where((tag) => tag[0] == 'g').map((tag) => tag[1]).toSet(),
      {_eng, _ops},
    );

    // The relay turns ops off after the picker listed it, and the phone is
    // not in it, so nothing tells the phone. The send reads the group again:
    // it goes as text, with no `g` and nobody invited for it.
    NostrEvent groupOff(String id, String handle) => app.relay.sign(
      kind: 39000,
      author: relayKeys,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60,
      tags: [
        ['d', id],
        ['name', handle],
        ['t', 'group'],
        ['handle', handle],
      ],
    );
    await openComposer();
    await tester.enterText(composer, '@ops');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('ops')));
    await app.settle(const Duration(seconds: 1));
    _replaceMetadata(app.relay, groupOff(_ops, 'ops'));
    await tester.enterText(composer, '${draft()}is closed');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    expect(app.sees('members of @ops'), isFalse);
    final closed = app.sent(EventKind.streamMessage).last;
    expect(closed.content, '@ops is closed');
    expect(closed.tags.where((tag) => tag[0] == 'g'), isEmpty);
    expect(
      app.relay.published.where((event) => event.kind == 9000),
      hasLength(3), // Avery, once in each step above.
    );

    // The relay can still refuse one: a group turned off between the read
    // and the send. The send says so, and sending again goes as text.
    final manyZero = _manyGroup(0);
    await openComposer();
    await tester.enterText(composer, '@many0');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(
      find.descendant(of: popover, matching: find.text('many0')),
    );
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}is closed');
    await app.settle(const Duration(seconds: 1));
    bool namesMany(NostrEvent event) =>
        event.tags.any((tag) => tag[0] == 'g' && tag[1] == manyZero);
    app.relay.rejectNext(groupTagRefusal, match: namesMany);
    app.relay.onPublish = (event) {
      if (namesMany(event)) {
        _replaceMetadata(app.relay, groupOff(manyZero, 'many0'));
      }
    };
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    expect(app.sees('g tag must name a mentionable group'), isTrue);
    app.relay.onPublish = null;
    // The notice goes away before the send button can be reached.
    await app.settle(const Duration(seconds: 10));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    final retried = app.sent(EventKind.streamMessage).last;
    expect(retried.content, '@many0 is closed');
    expect(retried.tags.where((tag) => tag[0] == 'g'), isEmpty);

    // The phone is added to eng again, and leaves a draft that mentions it
    // and a person this phone has not loaded. The draft's group key names no
    // profile, so it is never asked of the relay as an author.
    _setRoster(app.relay, relayKeys, _eng, [
      app.relay.pubkey,
      avery.public,
    ], at: tick());
    app.relay.readerGroups.add(_eng);
    await openComposer();
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}and @Qui');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(
      find.descendant(of: popover, matching: find.text('Quinn')),
    );
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(composer, '${draft()}tomorrow');
    await app.settle(const Duration(seconds: 2));

    // While the app is closed, messages mention the group. On the next launch
    // the relay's document arrives only after the first catch-up has read the
    // channels; the mentions Activity then reads earn attention.
    await app.quit();
    // Many mentions of eng in random, and one in a channel nothing else
    // mentions a group in.
    app.relay.seed([
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: '@eng the quiet one',
        createdAt: tick(),
        author: avery,
        tags: [
          ['h', _quiet],
          ['g', _eng],
        ],
      ),
      for (var i = 0; i < 60; i++)
        app.relay.sign(
          kind: EventKind.streamMessage,
          content: '@eng busy $i',
          createdAt: tick(),
          author: avery,
          tags: [
            ['h', _random],
            ['g', _eng],
          ],
        ),
    ]);
    relayInfo = Completer<void>();
    await app.launch();
    await app.openTab('Messages');
    // The row may also announce how many updates it holds.
    String? random() => app.badges.entries
        .where((entry) => entry.key.startsWith('random'))
        .map((entry) => entry.value)
        .firstOrNull;
    // The relay's document is not read yet: mentions are read as main reads
    // them, by `#p`, so a group mention is ordinary unread until it is.
    await app.settle();
    expect(random(), 'Unread');
    expect(app.badges['quiet'], 'Unread');
    relayInfo.complete();
    await app.settle(_listReads);
    expect(random(), 'Needs your attention');

    // The restored draft's group key and its person are both in the open
    // composer, and only real keys were ever asked for as authors.
    await app.tapText('general');
    await app.settle(const Duration(seconds: 2));
    // The restored draft shows collapsed; a tap opens it.
    await tester.tap(find.textContaining('tomorrow', findRichText: true));
    await app.settle(const Duration(seconds: 1));
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '@eng and @Quinn tomorrow',
    );
    final authors = [
      for (final filter in everyFilter())
        ...((filter['authors'] as List?) ?? const []).cast<String>(),
    ];
    expect(
      authors.where((author) => !RegExp(r'^[0-9a-f]{64}$').hasMatch(author)),
      isEmpty,
    );

    // Groups never entered the channel list's own reads and subscriptions:
    // no `#h` names one.
    final groupIds = {_eng, _staff, _ops, _design, ...manyIds};
    expect(everyFilter().where((f) => _namesInH(f, groupIds)), isEmpty);
    expect(app.badges.keys.where((name) => name.contains('eng')), isEmpty);

    // The restored draft is sent while eng is on, and the prompt asks about
    // eng's member and Quinn. While it is open an admin turns eng off, and
    // Invite still adds both, as shown: the message keeps its `g` tag, and
    // the relay, which here takes it, decides what to do with it.
    await app.settle(_listReads);
    // The relay applies an add to the channel's roster, as it would.
    app.relay.onPublish = (event) {
      if (event.kind != 9000) return;
      final channel = event.getTagValue('h');
      final roster = app.relay.stored.lastWhere(
        (stored) => stored.kind == 39002 && stored.getTagValue('d') == channel,
      );
      app.relay.stored.remove(roster);
      app.relay.seed([
        app.relay.sign(
          kind: 39002,
          createdAt: tick(),
          tags: [
            ...roster.tags,
            ['p', event.getTagValue('p')!],
          ],
        ),
      ]);
    };
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    expect(find.widgetWithText(TextButton, 'Invite'), findsOneWidget);
    await adminEditsEng(mentionable: false);
    await app.tapText('Invite');
    await app.settle(const Duration(seconds: 1));
    expect(
      [
        for (final event in app.relay.published)
          if (event.kind == 9000) event.getTagValue('p'),
      ],
      [quinn.public, avery.public],
    );
    final invited = app.sent(EventKind.streamMessage).last;
    expect(invited.content, '@eng and @Quinn tomorrow');
    expect(invited.tags.where((tag) => tag[0] == 'g').toList(), [
      ['g', _eng],
    ]);
    expect(invited.tags.where((tag) => tag[0] == 'p').toList(), [
      ['p', quinn.public],
    ]);
    await app.quit();
  });

  // The reads of group metadata by id that a send makes of the groups it names
  // (queries to the writer: a replica may not have heard of a change).
  bool sendTimeRead(Map<String, dynamic> filter) =>
      (filter['kinds'] as List?)?.contains(39000) == true &&
      (filter['#t'] as List?)?.contains('mentionable') == true &&
      filter['#d'] != null &&
      filter['consistency'] == 'strong';

  int sendTimeReads(FakeRelay relay) => [
    for (final query in relay.queries)
      for (final filter in query)
        if (sendTimeRead(filter)) filter,
  ].length;

  Future<void> resume(WidgetTester tester) async {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  // A refused send is a failed send: sending again reads the group again and
  // sends it as text, with a channel refresh in between or not.
  for (final refresh in [false, true]) {
    testWidgets(
      'a forum post the relay refuses for a group tag reads the group '
      'again, and sending again goes as text'
      '${refresh ? ', with a refresh before the retry' : ''}',
      (tester) async {
        const forum = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
        final relayKeys = nostr.Keys.generate();
        final avery = nostr.Keys.generate();
        var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final launchedAt = clock;
        NostrEvent engMetadata(FakeRelay relay, {required bool mentionable}) =>
            relay.sign(
              kind: 39000,
              author: relayKeys,
              createdAt: ++clock,
              tags: [
                ['d', _eng],
                ['name', 'eng'],
                ['t', 'group'],
                if (mentionable) ['t', 'mentionable'],
                ['handle', 'eng'],
                if (mentionable) ['mentionable'],
              ],
            );
        final app = await AppJourney.start(
          tester,
          channels: {forum: 'ideas'},
          overrides: [
            relayDocumentOverride(
              () => Future.value(
                RelayInformation(
                  self: relayKeys.public,
                  extensions: const {'buzz-mentionable-groups'},
                ),
              ),
            ),
          ],
          beforeLaunch: (app) {
            app.relay.stored.removeWhere(
              (event) => event.kind == 39000 && event.getTagValue('d') == forum,
            );
            app.relay.seed([
              app.relay.sign(
                kind: 39000,
                tags: [
                  ['d', forum],
                  ['name', 'ideas'],
                  ['t', 'forum'],
                  ['public'],
                ],
              ),
              engMetadata(app.relay, mentionable: true),
              app.relay.sign(
                kind: EventKind.forumPost,
                content: 'first post',
                createdAt: launchedAt - 100,
                author: avery,
                tags: [
                  ['h', forum],
                ],
              ),
              app.relay.sign(
                kind: 39002,
                author: relayKeys,
                tags: [
                  ['d', _eng],
                  ['t', 'group'],
                  ['p', app.relay.pubkey],
                  ['p', avery.public],
                ],
              ),
              app.relay.sign(
                kind: EventKind.memberAddedNotification,
                createdAt: launchedAt - 500,
                author: relayKeys,
                tags: [
                  ['p', app.relay.pubkey],
                  ['h', _eng],
                  ['t', 'group'],
                ],
              ),
            ]);
          },
        );
        // Mobile lists no forums: this one is reached from a mention of the
        // phone in a post, and answered in its thread.
        app.relay.deliver(
          app.relay.sign(
            kind: EventKind.forumPost,
            content: 'please weigh in',
            createdAt: ++clock,
            author: avery,
            tags: [
              ['h', forum],
              ['p', app.relay.pubkey],
            ],
          ),
        );
        await app.openTab('Activity');
        await app.tapText('All Activity');
        await app.tapText('please weigh in');
        await app.settle(const Duration(seconds: 3));
        await tester.tap(find.byTooltip('New post'));
        await app.settle(const Duration(seconds: 1));
        await tester.tap(find.text('Write your post…'));
        await app.settle(const Duration(seconds: 1));
        final composer = find.byType(TextField);
        final popover = find.byKey(
          const ValueKey('mention-suggestions-popover'),
        );
        await tester.enterText(composer, '@en');
        await app.settle(const Duration(seconds: 1));
        await tester.tap(
          find.descendant(of: popover, matching: find.text('eng')),
        );
        await app.settle(const Duration(seconds: 1));
        await tester.enterText(
          composer,
          '${tester.widget<TextField>(composer).controller!.text}new idea',
        );
        await app.settle(const Duration(seconds: 1));
        await tester.tap(find.byIcon(BuzzIcons.arrowUp));
        await app.settle();
        app.expectSees(['1 member of @eng is not in this conversation']);
        // An admin turns eng off with the prompt open, and the phone hears
        // nothing of it. The relay rejects the post for its `g` tag.
        _replaceMetadata(app.relay, engMetadata(app.relay, mentionable: false));
        app.relay.rejectNext(
          groupTagRefusal,
          match: (event) =>
              event.tags.any((tag) => tag[0] == 'g' && tag[1] == _eng),
        );
        final lists = _listRosterQueries(app.relay);
        final reads = sendTimeReads(app.relay);
        await app.tapText('Invite');
        await app.settle(const Duration(milliseconds: 500));
        expect(app.sees('g tag must name a mentionable group'), isTrue);
        await app.settle(const Duration(seconds: 1));
        expect(
          [
            for (final event in app.relay.published)
              if (event.kind == 9000) event.getTagValue('p'),
          ],
          [avery.public],
        );
        // The refusal is a failed send: the draft is back.
        expect(
          find.textContaining('new idea', findRichText: true),
          findsOneWidget,
        );
        // The refusal itself reads nothing.
        await app.settle(const Duration(seconds: 1));
        expect(sendTimeReads(app.relay), reads);
        if (refresh) {
          // A channel refresh in the middle changes nothing for the retry.
          await resume(tester);
          await app.settle(const Duration(seconds: 2));
        }
        // The next send reads the group once more, and sends it as text.
        final beforeRetry = sendTimeReads(app.relay);
        await tester.tap(find.byIcon(BuzzIcons.arrowUp));
        await app.settle(const Duration(seconds: 2));
        expect(sendTimeReads(app.relay), beforeRetry + 1);
        if (!refresh) {
          // No group read of the channel list.
          expect(_listRosterQueries(app.relay), lists);
        }
        final posts = app.sent(EventKind.forumPost);
        expect(posts, hasLength(2));
        expect(posts.last.content, '@eng new idea');
        expect(posts.last.tags.where((tag) => tag[0] == 'g'), isEmpty);
        expect(
          app.relay.published.where((event) => event.kind == 9000),
          hasLength(1),
        );
        await app.quit();
      },
    );
  }

  // A send reads the metadata of the groups it names, once, and nothing when
  // it names none.
  testWidgets('a send that names no group does no group read, and one that '
      'names a group does one', (tester) async {
    final relayKeys = nostr.Keys.generate();
    final avery = nostr.Keys.generate();
    final launchedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _random: 'random'},
      overrides: [
        relayDocumentOverride(
          () => Future.value(
            RelayInformation(
              self: relayKeys.public,
              extensions: const {'buzz-mentionable-groups'},
            ),
          ),
        ),
      ],
      beforeLaunch: (app) {
        app.relay.seed([
          app.relay.sign(
            kind: 39000,
            author: relayKeys,
            createdAt: launchedAt - 1000,
            tags: [
              ['d', _eng],
              ['name', 'eng'],
              ['t', 'group'],
              ['t', 'mentionable'],
              ['handle', 'eng'],
              ['mentionable'],
            ],
          ),
          app.relay.sign(
            kind: 39002,
            author: relayKeys,
            tags: [
              ['d', _eng],
              ['t', 'group'],
              ['p', app.relay.pubkey],
              ['p', avery.public],
            ],
          ),
          app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'morning',
            createdAt: launchedAt - 100,
            author: avery,
            tags: [
              ['h', _general],
            ],
          ),
          app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'standup notes',
            createdAt: launchedAt - 90,
            author: avery,
            tags: [
              ['h', _random],
            ],
          ),
        ]);
      },
    );
    await app.openTab('Messages');
    final reads = sendTimeReads(app.relay);
    await app.tapText('random');
    await app.send('a plain note');
    await app.settle(const Duration(seconds: 2));
    expect(app.sent(EventKind.streamMessage).single.content, 'a plain note');
    expect(sendTimeReads(app.relay), reads);
    await app.back();
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(find.byType(TextField), '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(seconds: 2));
    // Naming eng reads it once: the prompt asks about its members outside.
    expect(sendTimeReads(app.relay), reads + 1);
    app.expectSees(['1 member of @eng is not in this conversation']);
    await app.tapText('Do nothing');
    expect(sendTimeReads(app.relay), reads + 1);
    final sent = app.sent(EventKind.streamMessage).last;
    expect(sent.tags.where((tag) => tag[0] == 'g').toList(), [
      ['g', _eng],
    ]);
    await app.quit();
  });

  // A phone in eng, and a relay whose replicas can lag behind its writer.
  Future<
    ({
      AppJourney app,
      ProviderContainer container,
      nostr.Keys relayKeys,
      nostr.Keys avery,
      int clock,
    })
  >
  startInEng(WidgetTester tester, {List<Override> overrides = const []}) async {
    final relayKeys = nostr.Keys.generate();
    final avery = nostr.Keys.generate();
    final clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [
        ...overrides,
        relayDocumentOverride(
          () => Future.value(
            RelayInformation(
              self: relayKeys.public,
              extensions: const {'buzz-mentionable-groups'},
            ),
          ),
        ),
      ],
      beforeLaunch: (app) {
        app.relay.seed([
          app.relay.sign(
            kind: 39000,
            author: relayKeys,
            createdAt: clock - 1000,
            tags: [
              ['d', _eng],
              ['name', 'eng'],
              ['t', 'group'],
              ['t', 'mentionable'],
              ['handle', 'eng'],
              ['mentionable'],
            ],
          ),
          app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'morning',
            createdAt: clock - 100,
            author: avery,
            tags: [
              ['h', _general],
            ],
          ),
        ]);
        _setRoster(app.relay, relayKeys, _eng, [
          app.relay.pubkey,
          avery.public,
        ], at: clock);
      },
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    // The picker's groups are read once the phone is in a conversation.
    container.listen(mentionableGroupsProvider, (_, _) {});
    await app.settle(const Duration(seconds: 12));
    expect(container.read(mentionableGroupsProvider).value?[_eng], isNotNull);
    return (
      app: app,
      container: container,
      relayKeys: relayKeys,
      avery: avery,
      clock: clock,
    );
  }

  // Until the relay's document is read, it is not known whether it routes
  // group mentions, so a draft that names a group is not sent with its tag.
  testWidgets('a restored draft that names a group is not sent while the '
      'relay’s document is unread, and is sent once it is', (tester) async {
    final relayKeys = nostr.Keys.generate();
    final avery = nostr.Keys.generate();
    final clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var document = Completer<void>()..complete();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [
        relayDocumentOverride(
          () => document.future.then(
            (_) => RelayInformation(
              self: relayKeys.public,
              extensions: const {'buzz-mentionable-groups'},
            ),
          ),
        ),
      ],
      beforeLaunch: (app) {
        app.relay.seed([
          app.relay.sign(
            kind: 39000,
            author: relayKeys,
            createdAt: clock - 1000,
            tags: [
              ['d', _eng],
              ['name', 'eng'],
              ['t', 'group'],
              ['t', 'mentionable'],
              ['handle', 'eng'],
              ['mentionable'],
            ],
          ),
          app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'morning',
            createdAt: clock - 100,
            author: avery,
            tags: [
              ['h', _general],
            ],
          ),
        ]);
        _setRoster(app.relay, relayKeys, _eng, [
          app.relay.pubkey,
          avery.public,
        ], at: clock);
      },
    );
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(
      composer,
      '${tester.widget<TextField>(composer).controller!.text}hello',
    );
    await app.settle(const Duration(seconds: 2));
    // The draft is saved, and the document is slow when the app starts again.
    await app.quit();
    document = Completer<void>();
    await app.launch();
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.textContaining('hello', findRichText: true));
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(seconds: 2));
    expect(app.sees('Couldn’t check members'), isTrue);
    expect(app.relay.published.where((e) => e.kind == 9), isEmpty);
    // Read, the document lets the send through with its group.
    document.complete();
    await app.settle(const Duration(seconds: 3));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    app.expectSees(['1 member of @eng is not in this conversation']);
    await app.tapText('Do nothing');
    final sent = app.sent(EventKind.streamMessage).single;
    expect(sent.tags.where((tag) => tag[0] == 'g').toList(), [
      ['g', _eng],
    ]);
    await app.quit();
  });

  // A replica that still shows a group as off, when the writer has turned it
  // on, must not decide the send: the read is from the writer.
  testWidgets('a group a lagging replica still shows as off, and the writer '
      'shows as on, is sent as a group', (tester) async {
    final run = await startInEng(tester);
    final app = run.app;
    var clock = run.clock + 10;
    NostrEvent eng({required bool mentionable}) => app.relay.sign(
      kind: 39000,
      author: run.relayKeys,
      createdAt: ++clock,
      tags: [
        ['d', _eng],
        ['name', 'eng'],
        ['t', 'group'],
        if (mentionable) ['t', 'mentionable'],
        ['handle', 'eng'],
        if (mentionable) ['mentionable'],
      ],
    );
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    // Off, which a replica takes in, and on again, which only the writer has.
    _replaceMetadata(app.relay, eng(mentionable: false));
    app.relay.lagReplica();
    _replaceMetadata(app.relay, eng(mentionable: true));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    app.expectSees(['1 member of @eng is not in this conversation']);
    await app.tapText('Do nothing');
    final sent = app.sent(EventKind.streamMessage).single;
    expect(sent.tags.where((tag) => tag[0] == 'g').toList(), [
      ['g', _eng],
    ]);
    await app.quit();
  });

  // When the first read of the relay's document failed, Retry reads it again
  // at once instead of waiting for the next scheduled read (five minutes).
  // A draft edited while that read is out is not what Retry was tapped on: it
  // is not sent, and the edit stays in the editor.
  // Retry is of the draft that failed: written over after the failure, or
  // edited while the document is read, it sends nothing.
  for (final mode in ['plain', 'edited', 'replaced']) {
    final edited = mode == 'edited';
    final replaced = mode == 'replaced';
    testWidgets('Retry of a send that waits on a relay document that failed to '
        'load reads it again, '
        '${edited
            ? 'and sends nothing if the draft is edited meanwhile'
            : replaced
            ? 'and sends nothing if the draft was replaced before the tap'
            : 'and the send carries its group'}', (tester) async {
      final relayKeys = nostr.Keys.generate();
      final avery = nostr.Keys.generate();
      final clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var answers = true;
      var reads = 0;
      Completer<void>? hold;
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general'},
        overrides: [
          verifiedProfileDiscoveryFetchProvider.overrideWith(
            (ref) => () async {
              reads++;
              if (!answers) throw Exception('NIP-11 status 503');
              await hold?.future;
              return Nip11Document({
                'self': relayKeys.public,
                'supported_extensions': ['buzz-mentionable-groups'],
              });
            },
          ),
        ],
        beforeLaunch: (app) {
          app.relay.seed([
            app.relay.sign(
              kind: 39000,
              author: relayKeys,
              createdAt: clock - 1000,
              tags: [
                ['d', _eng],
                ['name', 'eng'],
                ['t', 'group'],
                ['t', 'mentionable'],
                ['handle', 'eng'],
                ['mentionable'],
              ],
            ),
            app.relay.sign(
              kind: EventKind.streamMessage,
              content: 'morning',
              createdAt: clock - 100,
              author: avery,
              tags: [
                ['h', _general],
              ],
            ),
          ]);
          _setRoster(app.relay, relayKeys, _eng, [
            app.relay.pubkey,
            avery.public,
          ], at: clock);
        },
      );
      await app.openTab('Messages');
      await app.tapText('general');
      await tester.tap(find.text('Message'));
      await app.settle(const Duration(seconds: 1));
      final composer = find.byType(TextField);
      final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
      await tester.enterText(composer, '@en');
      await app.settle(const Duration(seconds: 1));
      await tester.tap(
        find.descendant(of: popover, matching: find.text('eng')),
      );
      await app.settle(const Duration(seconds: 1));
      await tester.enterText(
        composer,
        '${tester.widget<TextField>(composer).controller!.text}hello',
      );
      await app.settle(const Duration(seconds: 2));
      // The draft is saved, and the document fails on the next start.
      await app.quit();
      answers = false;
      await app.launch();
      await app.openTab('Messages');
      await app.tapText('general');
      await tester.tap(find.textContaining('hello', findRichText: true));
      await app.settle(const Duration(seconds: 1));
      await tester.tap(find.byIcon(BuzzIcons.arrowUp));
      await app.settle(const Duration(seconds: 2));
      expect(app.sees('Couldn’t check members'), isTrue);
      expect(app.relay.published.where((e) => e.kind == 9), isEmpty);
      // The endpoint is back; Retry reads the document now, not in five minutes.
      answers = true;
      final before = reads;
      if (replaced) {
        // The draft is cleared and a plain note typed, with the error showing.
        await tester.enterText(find.byType(TextField), 'a plain note');
        await app.settle(const Duration(milliseconds: 500));
        await app.tapText('Retry');
        expect(reads, before);
        expect(app.relay.published.where((e) => e.kind == 9), isEmpty);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          'a plain note',
        );
        await app.quit();
        return;
      }
      if (edited) hold = Completer<void>();
      await app.tapText('Retry');
      if (edited) {
        await app.settle(const Duration(seconds: 1));
        await tester.enterText(find.byType(TextField), 'something else');
        await app.settle(const Duration(milliseconds: 500));
        hold!.complete();
        await app.settle(const Duration(seconds: 3));
        expect(reads, greaterThan(before));
        expect(app.relay.published.where((e) => e.kind == 9), isEmpty);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          'something else',
        );
        await app.quit();
        return;
      }
      await app.settle(const Duration(seconds: 2));
      expect(reads, greaterThan(before));
      app.expectSees(['1 member of @eng is not in this conversation']);
      await app.tapText('Do nothing');
      final sent = app.sent(EventKind.streamMessage).single;
      expect(sent.tags.where((tag) => tag[0] == 'g').toList(), [
        ['g', _eng],
      ]);
      await app.quit();
    });
  }

  // A failed send's row in the composer, as a recovered upload leaves one:
  // saved text that names eng, with a Retry of its own.
  Future<void> seedFailedRow(
    ({
      AppJourney app,
      ProviderContainer container,
      nostr.Keys relayKeys,
      nostr.Keys avery,
      int clock,
    })
    run,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'compose_drafts_v1:https://relay.test:${run.app.relay.pubkey}',
      jsonEncode([
        {
          'key': 'upload:row-1',
          'channel_id': _general,
          'text': '@eng from a row',
          'mentions': [
            {'start': 0, 'end': 4, 'pubkey': groupMentionKey(_eng)},
          ],
          'updated_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        },
      ]),
    );
    run.container.invalidate(composeDraftsProvider);
  }

  // A row's Retry and the composer's Send are different sends: one waiting on
  // its check of the groups does not hold up the other.
  testWidgets('a composer Send during a failed row’s check of its groups '
      'still sends', (tester) async {
    final run = await startInEng(tester);
    final app = run.app;
    await seedFailedRow(run);
    await app.openTab('Messages');
    await app.tapText('general');
    await app.settle(const Duration(seconds: 1));
    // The composer's draft is written first, so its revision is the one the
    // row's check starts under.
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(find.byType(TextField), 'a plain note');
    await app.settle(const Duration(milliseconds: 500));
    final held = app.relay.delayQuery(sendTimeRead);
    await tester.tap(find.bySemanticsLabel(RegExp('^Retry @eng')));
    await app.settle(const Duration(milliseconds: 500));
    expect(sendTimeReads(app.relay), 1);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(seconds: 1));
    expect(
      [for (final m in app.sent(EventKind.streamMessage)) m.content],
      ['a plain note'],
    );
    held.complete();
    await app.settle(const Duration(seconds: 1));
    await app.quit();
  });

  testWidgets('a failed row’s Retry during the composer’s check of its groups '
      'still runs', (tester) async {
    final run = await startInEng(tester);
    final app = run.app;
    await seedFailedRow(run);
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    final held = app.relay.delayQuery(sendTimeRead);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(milliseconds: 500));
    expect(sendTimeReads(app.relay), 1);
    await tester.tap(find.bySemanticsLabel(RegExp('^Retry @eng')));
    await app.settle(const Duration(milliseconds: 500));
    // The row's own check read the group too.
    expect(sendTimeReads(app.relay), 2);
    held.complete();
    await app.settle(const Duration(seconds: 1));
    await app.quit();
  });

  // The Retry a failed check of a row offers is the row's: typing in the
  // composer meanwhile does not take it away.
  testWidgets('typing in the composer before the Retry of a failed row’s '
      'check of its groups still sends the row', (tester) async {
    final relayKeys = nostr.Keys.generate();
    final avery = nostr.Keys.generate();
    final clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    var answers = false;
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [
        verifiedProfileDiscoveryFetchProvider.overrideWith(
          (ref) => () async {
            if (!answers) throw Exception('NIP-11 status 503');
            return Nip11Document({
              'self': relayKeys.public,
              'supported_extensions': ['buzz-mentionable-groups'],
            });
          },
        ),
      ],
      beforeLaunch: (app) {
        app.relay.seed([
          app.relay.sign(
            kind: 39000,
            author: relayKeys,
            createdAt: clock - 1000,
            tags: [
              ['d', _eng],
              ['name', 'eng'],
              ['t', 'group'],
              ['t', 'mentionable'],
              ['handle', 'eng'],
              ['mentionable'],
            ],
          ),
          app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'morning',
            createdAt: clock - 100,
            author: avery,
            tags: [
              ['h', _general],
            ],
          ),
        ]);
        _setRoster(app.relay, relayKeys, _eng, [
          app.relay.pubkey,
          avery.public,
        ], at: clock);
      },
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'compose_drafts_v1:https://relay.test:${app.relay.pubkey}',
      jsonEncode([
        {
          'key': 'upload:row-1',
          'channel_id': _general,
          'text': '@eng from a row',
          'mentions': [
            {'start': 0, 'end': 4, 'pubkey': groupMentionKey(_eng)},
          ],
          'updated_at': clock,
        },
      ]),
    );
    container.invalidate(composeDraftsProvider);
    await app.openTab('Messages');
    await app.tapText('general');
    await app.settle(const Duration(seconds: 1));
    // The relay's document is unread, so the check of the row's group fails.
    await tester.tap(find.bySemanticsLabel(RegExp('^Retry @eng')));
    await app.settle(const Duration(seconds: 2));
    expect(app.sees('Couldn’t check members'), isTrue);
    // Something typed in the composer, the endpoint back, and Retry on the
    // error: the row's, not the composer's.
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(find.byType(TextField), 'meanwhile');
    await app.settle(const Duration(milliseconds: 500));
    answers = true;
    await tester.tap(find.text('Retry').last);
    await app.settle(const Duration(seconds: 2));
    app.expectSees(['1 member of @eng is not in this conversation']);
    await app.tapText('Do nothing');
    final sent = app.sent(EventKind.streamMessage).single;
    expect(sent.content, '@eng from a row');
    expect(sent.tags.where((tag) => tag[0] == 'g').toList(), [
      ['g', _eng],
    ]);
    await app.quit();
  });

  // Inviting a group's members outside the channel adds each as main adds
  // someone named directly: an agent with the `bot` role, a person as a
  // member, each once.
  testWidgets('Invite adds a group’s outside agent as a bot and its outside '
      'person as a member', (tester) async {
    final run = await startInEng(tester);
    final app = run.app;
    final scout = nostr.Keys.generate();
    // The roster: the phone, Avery (a person) and Scout (an agent), neither
    // of the others in general.
    app.relay.stored.removeWhere(
      (event) => event.kind == 39002 && event.getTagValue('d') == _eng,
    );
    app.relay.seed([
      app.relay.sign(
        kind: 39002,
        author: run.relayKeys,
        createdAt: run.clock + 1,
        tags: [
          ['d', _eng],
          ['t', 'group'],
          ['p', app.relay.pubkey],
          ['p', run.avery.public, '', 'member'],
          ['p', scout.public, '', 'bot'],
        ],
      ),
    ]);
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(
      composer,
      '${tester.widget<TextField>(composer).controller!.text}standup',
    );
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    app.expectSees(['2 members of @eng are not in this conversation']);
    await app.tapText('Invite');
    await app.settle(const Duration(seconds: 2));
    final adds = {
      for (final event in app.relay.published)
        if (event.kind == 9000)
          event.getTagValue('p'): event.getTagValue('role'),
    };
    expect(adds, {scout.public: 'bot', run.avery.public: 'member'});
    expect(
      app.relay.published.where((event) => event.kind == 9000),
      hasLength(2),
    );
    await app.quit();
  });

  // A message that names a group, refused after a newer draft was started,
  // waits as a Not sent row with its group, and the newer draft stays in the
  // composer.
  testWidgets('a group mention refused late waits in Not sent with its group, '
      'beside the newer draft', (tester) async {
    // A real outbox, as on a phone: a refusal after a newer draft keeps the
    // refused message there.
    final directory = Directory.systemTemp.createTempSync('group-refused');
    addTearDown(() => directory.deleteSync(recursive: true));
    // The real-time waits below let platform calls the fake clock otherwise
    // holds back reach their plugins, which tests do not have.
    for (final name in const [
      'app_badge_plus',
      'com.llfbandit.app_links/events',
      'dev.fluttercommunity.plus/connectivity_status',
    ]) {
      final channel = MethodChannel(name);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
    }
    final run = await startInEng(
      tester,
      overrides: [
        textOutboxSupportedProvider.overrideWithValue(true),
        textOutboxScopeProvider.overrideWith(
          (ref) => (
            communityId: 'test-community',
            pubkey: ref.watch(myPubkeyProvider)!,
          ),
        ),
        textOutboxDirectoryProvider.overrideWith((_) async => directory),
      ],
    );
    // The outbox works in real time, off the test's fake clock.
    Future<void> waitFor(bool Function() ready, String what) async {
      final stopwatch = Stopwatch()..start();
      while (!ready()) {
        if (stopwatch.elapsed >= const Duration(seconds: 30)) {
          fail('Timed out waiting for $what');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
    }

    final app = run.app;
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    await tester.enterText(
      composer,
      '${tester.widget<TextField>(composer).controller!.text}refused later',
    );
    await app.settle(const Duration(seconds: 1));
    final answer = Completer<void>();
    app.relay.rejectNext(
      'restricted: not allowed here',
      after: answer.future,
      match: (event) => event.content == '@eng refused later',
    );
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle();
    await app.tapText('Do nothing');
    await tester.pump();
    if (find.byType(TextField).evaluate().isEmpty) {
      await tester.tap(find.text('Message'));
      await tester.pump(const Duration(milliseconds: 500));
    }
    await tester.enterText(find.byType(TextField), 'newer draft');
    await tester.pump();
    answer.complete();
    await waitFor(
      () => find.text('Not sent').evaluate().isNotEmpty,
      'the refused message to be kept',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'newer draft',
    );
    final refused = app
        .sent(EventKind.streamMessage)
        .where((event) => event.content == '@eng refused later')
        .single;
    expect(refused.tags.where((tag) => tag[0] == 'g').toList(), [
      ['g', _eng],
    ]);

    // Retry sends it again with its group.
    await app.settle(const Duration(seconds: 10));
    await tester.tap(find.bySemanticsLabel(RegExp('^Retry:? @eng')).first);
    await app.settle();
    if (app.sees('Do nothing')) await app.tapText('Do nothing');
    await waitFor(
      () =>
          app
              .sent(EventKind.streamMessage)
              .where((event) => event.content == '@eng refused later')
              .length ==
          2,
      'the retry',
    );
    await app.settle(const Duration(seconds: 2));
    final resent = app
        .sent(EventKind.streamMessage)
        .where((event) => event.content == '@eng refused later')
        .toList();
    expect(resent, hasLength(2));
    expect(resent.last.tags.where((tag) => tag[0] == 'g').toList(), [
      ['g', _eng],
    ]);
    await waitFor(
      () => find.text('Not sent').evaluate().isEmpty,
      'the row to go once it is sent',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'newer draft',
    );
    await app.quit();
  });

  // The check a send makes of its groups runs once for two taps.
  testWidgets('a second tap on Send, while the groups are being read for the '
      'first, reads nothing more', (tester) async {
    final run = await startInEng(tester);
    final app = run.app;
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    final reads = sendTimeReads(app.relay);
    final held = app.relay.delayQuery(sendTimeRead);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(milliseconds: 300));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(seconds: 1));
    expect(sendTimeReads(app.relay), reads + 1);
    held.complete();
    await app.settle();
    app.expectSees(['1 member of @eng is not in this conversation']);
    await app.tapText('Do nothing');
    expect(app.sent(EventKind.streamMessage), hasLength(1));
    await app.quit();
  });

  // A tap on a draft that has changed since is another send: the one waiting
  // on the group lookup stops, and the edited message goes out.
  testWidgets('Send tapped on an edited draft, while the groups of the first '
      'are being read, sends the edited one', (tester) async {
    final run = await startInEng(tester);
    final app = run.app;
    await app.openTab('Messages');
    await app.tapText('general');
    await tester.tap(find.text('Message'));
    await app.settle(const Duration(seconds: 1));
    final composer = find.byType(TextField);
    final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
    await tester.enterText(composer, '@en');
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: popover, matching: find.text('eng')));
    await app.settle(const Duration(seconds: 1));
    final held = app.relay.delayQuery(sendTimeRead);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(milliseconds: 300));
    await tester.enterText(composer, 'a plain note');
    await app.settle(const Duration(milliseconds: 300));
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await app.settle(const Duration(seconds: 1));
    expect(
      [for (final m in app.sent(EventKind.streamMessage)) m.content],
      ['a plain note'],
    );
    // The lookup of the first answers, too late for that draft.
    held.complete();
    await app.settle(const Duration(seconds: 2));
    // The first draft's prompt never comes up over the conversation that moved
    // on.
    expect(app.sees('1 member of @eng'), isFalse);
    expect(
      [for (final m in app.sent(EventKind.streamMessage)) m.content],
      ['a plain note'],
    );
    await app.quit();
  });

  // Whether the relay reads the mentions of the phone's groups (NIP-11
  // `live_mentions.reader_groups`) decides how the phone asks for its
  // mentions. With it, Activity's own live subscription and history read use
  // the relay's filter in place of `#p` alone, which returns them from every
  // channel, joined or not, and a live one reads Activity again, as a `p`
  // mention does; the phone keeps no roster of its groups. Without it, every
  // read is main's: `#p` alone, no marker.
  for (final readerGroups in [true, false]) {
    testWidgets('a group-only mention ${readerGroups ? 'is' : 'is not'} a '
        'mention where the relay ${readerGroups ? 'does' : 'does not'} read '
        'the mentions of the phone’s groups', (tester) async {
      final relayKeys = nostr.Keys.generate();
      final avery = nostr.Keys.generate();
      // An open channel the phone is not in.
      const launch = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
      var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      int tick() => clock = max(
        clock + 1,
        fake.clock.now().millisecondsSinceEpoch ~/ 1000,
      );
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general', _random: 'random'},
        overrides: [
          relayDocumentOverride(
            () => Future.value(
              RelayInformation(
                self: relayKeys.public,
                extensions: {
                  'buzz-mentionable-groups',
                  if (readerGroups) 'buzz-live-mentions',
                },
                readerGroupMentions: readerGroups ? readerGroupMentions : null,
              ),
            ),
          ),
        ],
        beforeLaunch: (app) {
          app.relay.readerGroups.add(_eng);
          app.relay.seed([
            app.relay.sign(
              kind: 39000,
              tags: [
                ['d', launch],
                ['name', 'launch'],
                ['t', 'stream'],
                ['public'],
              ],
            ),
            // Older, in the channel the phone is not in: one group mention
            // under a page of quiet agent messages that name the group too.
            _groupMention(
              app.relay,
              launch,
              'behind quiet',
              avery,
              clock - 3000,
            ),
            for (var i = 0; i < 50; i++)
              app.relay.sign(
                kind: EventKind.streamMessage,
                content: '@eng agents only $i',
                createdAt: clock - 2900 + i,
                author: avery,
                tags: [
                  ['h', launch],
                  ['g', _eng],
                  ['audience', 'agents'],
                ],
              ),
            // A direct mention older than thirty days: main's `#p` read has
            // no window, so it shows whatever the relay advertises.
            app.relay.sign(
              kind: EventKind.streamMessage,
              content: 'old direct',
              createdAt: clock - 40 * 24 * 3600,
              author: avery,
              tags: [
                ['h', launch],
                ['p', app.relay.pubkey],
              ],
            ),
            // Sent before the launch, in the channel the phone is not in.
            _groupMention(
              app.relay,
              launch,
              'stored launch note',
              avery,
              tick(),
            ),
          ]);
        },
      );
      await app.openTab('Messages');
      await app.settle();

      // Live, in a channel the phone is in and in one it is not.
      app.relay.deliver(
        _groupMention(app.relay, _general, 'live general note', avery, tick()),
      );
      app.relay.deliver(
        _groupMention(app.relay, launch, 'live launch note', avery, tick()),
      );
      await app.settle();
      expect(
        app.badges['general'],
        readerGroups ? 'Needs your attention' : 'Unread',
      );
      expect(app.badges.keys.where((name) => name.contains('launch')), isEmpty);

      // A kind-1 note that mentions the phone, a kind the relay's mentions
      // filter does not take: main's `#p` subscription still hears it, and
      // Activity reads it.
      app.relay.deliver(
        app.relay.sign(
          kind: 1,
          content: 'kind one note',
          createdAt: tick(),
          author: avery,
          tags: [
            ['p', app.relay.pubkey],
          ],
        ),
      );
      await app.settle();

      // Left: the relay no longer returns the group's mentions.
      app.relay.readerGroups.remove(_eng);
      app.relay.deliver(
        _groupMention(app.relay, _random, 'after leaving', avery, tick()),
      );
      await app.settle();
      expect(app.badges['random'], 'Unread');

      // Activity lists them as mentions, worded for a group the phone is in.
      await app.openTab('Activity');
      await app.settle();
      expect(app.sees("mentioned a group you're in"), readerGroups);
      final inbox = ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      ).read(inboxItemsProvider);
      final mentions = {
        for (final row in inbox)
          for (final item in row.groupItems)
            if (item.category == 'mention') item.content,
      };
      expect(mentions, {
        'old direct',
        'kind one note',
        if (readerGroups) ...{
          '@eng stored launch note',
          '@eng behind quiet',
          '@eng live general note',
          '@eng live launch note',
        },
      });
      expect([
        for (final row in inbox)
          for (final item in row.groupItems) item.content,
      ], isNot(contains('@eng after leaving')));

      final filters = [
        for (final query in app.relay.queries) ...query,
        for (final req in app.relay.reqs) ...req.skip(2).whereType<Map>(),
      ];
      bool marked(Map<dynamic, dynamic> filter) =>
          (filter['#t'] as List?)?.contains('buzz:mentions') == true;
      // Activity's own `#p` live subscription and history read stay as on
      // main, its kinds and no window, with or without the relay's filter.
      bool addressed(Map<dynamic, dynamic> filter) =>
          !marked(filter) &&
          filter['#p'] is List &&
          (filter['#p'] as List).contains(app.relay.pubkey) &&
          ((filter['kinds'] as List?)?.contains(1) ?? false);
      expect(
        [
          for (final req in app.relay.reqs)
            for (final filter in req.skip(2).whereType<Map>())
              if (addressed(filter) &&
                  ((filter['kinds'] as List?)?.contains(43001) ?? false))
                filter,
        ],
        isNotEmpty,
        reason: 'live #p',
      );
      expect(
        [
          for (final query in app.relay.queries)
            for (final filter in query)
              if (addressed(filter) && filter['since'] == null) filter,
        ],
        isNotEmpty,
        reason: 'history #p',
      );
      if (readerGroups) {
        // Each with the pair for exactly the phone, and no group named.
        final pairs = filters.where(marked).toList();
        expect(pairs, isNotEmpty);
        for (final filter in pairs) {
          // A history read always carries a window.
          if (filter['limit'] != 0 &&
              app.relay.queries.any((q) => q.contains(filter))) {
            expect(filter['since'], isNotNull, reason: '$filter');
          }
          expect(filter['#t'], readerMentionsMarkers);
          expect(filter['#p'], [app.relay.pubkey]);
          expect(filter['#g'], isNull);
        }
        expect(
          app.relay.reqs.where(
            (req) => req.skip(2).any((f) => marked(f as Map)),
          ),
          isNotEmpty,
          reason: 'live',
        );
        expect(
          app.relay.queries.where((query) => query.any(marked)),
          isNotEmpty,
          reason: 'history',
        );
      } else {
        expect(filters.where(marked), isEmpty);
      }
      // The relay's filter pages over HTTP history only: no REQ carries it
      // with a cursor.
      expect([
        for (final req in app.relay.reqs)
          for (final f in req.skip(2).whereType<Map>())
            if (marked(f) && f['before_id'] != null) f,
      ], isEmpty);
      if (readerGroups) {
        expect(
          [
            for (final query in app.relay.queries)
              for (final f in query)
                if (marked(f) && f['before_id'] != null) f,
          ],
          isNotEmpty,
          reason: 'paged past quiet posts',
        );
      }
      // No group is ever named, by `#g` or `#h`, nor its roster read.
      expect(filters.where((f) => f['#g'] != null), isEmpty);
      expect(filters.where((f) => _namesInH(f, {_eng})), isEmpty);

      // Joining again counts only what the relay receives from then on: the
      // mention sent while the phone was out stays out, after a fresh read
      // too. The relay decides this; the phone adds nothing back on a join.
      app.relay.readerGroups.add(_eng);
      await app.tapText('All Activity');
      final pairReads = app.relay.queries
          .where((q) => q.any((f) => marked(f)))
          .length;
      await tester
          .widget<RefreshIndicator>(find.byType(RefreshIndicator).first)
          .onRefresh();
      await app.settle();
      // A fresh read of the relay's mention rows too, where it has them.
      expect(
        app.relay.queries.where((q) => q.any((f) => marked(f))).length,
        readerGroups ? pairReads + 1 : pairReads,
      );
      expect([
        for (final row in ProviderScope.containerOf(
          tester.element(find.byType(App)),
          listen: false,
        ).read(inboxItemsProvider))
          for (final item in row.groupItems)
            if (item.category == 'mention') item.content,
      ], isNot(contains('@eng after leaving')));
      await app.quit();
    });
  }

  // The relay's mention rows are read apart from Activity's own sources and
  // merged in by id: ordinary rows and live delivery never wait on them, a
  // failed read keeps the last rows that loaded, and a DM's copy of a group
  // mention never displaces it.
  testWidgets('the relay’s mention rows join Activity apart from its own '
      'reads', (tester) async {
    final relayKeys = nostr.Keys.generate();
    final avery = nostr.Keys.generate();
    const launch = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
    const dm = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    int tick() =>
        clock = max(clock + 1, fake.clock.now().millisecondsSinceEpoch ~/ 1000);
    bool marked(Map<String, dynamic> f) =>
        (f['#t'] as List?)?.contains('buzz:mentions') == true;
    late Completer<void> slowPair;
    NostrEvent direct(FakeRelay relay, String text, [int? at]) => relay.sign(
      kind: EventKind.streamMessage,
      content: text,
      createdAt: at ?? tick(),
      author: avery,
      tags: [
        ['h', launch],
        ['p', relay.pubkey],
      ],
    );
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [
        relayDocumentOverride(
          () => Future.value(
            RelayInformation(
              self: relayKeys.public,
              extensions: const {
                'buzz-mentionable-groups',
                'buzz-live-mentions',
              },
              readerGroupMentions: readerGroupMentions,
            ),
          ),
        ),
      ],
      beforeLaunch: (app) {
        app.relay.readerGroups.add(_eng);
        app.relay.seed([
          app.relay.sign(
            kind: 39002,
            tags: [
              ['d', dm],
              ['p', app.relay.pubkey],
              ['p', avery.public],
            ],
          ),
          app.relay.sign(
            kind: 39000,
            tags: [
              ['d', dm],
              ['name', 'avery'],
              ['t', 'dm'],
              ['private'],
              ['p', app.relay.pubkey],
              ['p', avery.public],
            ],
          ),
          // Older than the live REQs' replay.
          _groupMention(
            app.relay,
            launch,
            'group in history',
            avery,
            clock - 100,
          ),
          // A DM that names only eng: DM history reads it as activity.
          _groupMention(app.relay, dm, 'group in our DM', avery, clock - 99),
          direct(app.relay, 'first direct', clock - 98),
        ]);
        // The first read of the relay's mention rows is slow.
        slowPair = app.relay.delayQuery(marked);
      },
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    await app.settle(const Duration(seconds: 1));
    Map<String, String> rows() => {
      for (final row in container.read(inboxItemsProvider))
        for (final item in row.groupItems) item.content: item.category,
    };
    // Activity's own rows and its `#p` live subscription do not wait on it.
    expect(rows()['first direct'], 'mention');
    expect(rows(), isNot(contains('@eng group in history')));
    expect(
      app.relay.reqs.where(
        (req) => req
            .skip(2)
            .whereType<Map<String, dynamic>>()
            .any(
              (f) =>
                  !marked(f) &&
                  ((f['kinds'] as List?)?.contains(43001) ?? false),
            ),
      ),
      isNotEmpty,
    );
    slowPair.complete();
    await app.openTab('Activity');
    await app.settle();
    expect(rows()['@eng group in history'], 'mention');
    // The DM's copy shows once, as the mention it is.
    expect(rows()['@eng group in our DM'], 'mention');

    // Live: a group mention reads the rows again.
    app.relay.deliver(
      _groupMention(app.relay, launch, 'group live', avery, tick()),
    );
    await app.settle();
    expect(rows()['@eng group live'], 'mention');

    // The next read of them fails, over HTTP: the rows that loaded stay, and
    // Activity's own rows still update.
    app.relay.failQuery(marked);
    app.relay.deliver(direct(app.relay, 'second direct'));
    await app.settle();
    expect(rows()['second direct'], 'mention');
    expect(rows()['@eng group in history'], 'mention');
    expect(rows()['@eng group live'], 'mention');
    expect(rows()['@eng group in our DM'], 'mention');

    // Its pages come from HTTP history only: no REQ carries the filter with a
    // cursor or a window.
    expect([
      for (final req in app.relay.reqs)
        for (final f in req.skip(2).whereType<Map<String, dynamic>>())
          if (marked(f) && (f['before_id'] != null || f['until'] != null)) f,
    ], isEmpty);
    await app.quit();
  });

  Future<AppJourney> startWithReaderGroups(
    WidgetTester tester, {
    void Function(AppJourney app)? beforeLaunch,
  }) => AppJourney.start(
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
    beforeLaunch: (app) {
      app.relay.readerGroups.add(_eng);
      beforeLaunch?.call(app);
    },
  );

  Map<String, String> inboxRows(WidgetTester tester) => {
    for (final row in ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    ).read(inboxItemsProvider))
      for (final item in row.groupItems) item.content: item.category,
  };

  bool markedFilter(Map<String, dynamic> f) =>
      (f['#t'] as List?)?.contains('buzz:mentions') == true;

  // Reads of the relay's mention rows run one at a time, a newer one queued
  // behind: an older answer that arrives late never undoes a newer one.
  testWidgets('a late first read of the relay’s mention rows does not undo '
      'the read a live mention made', (tester) async {
    final avery = nostr.Keys.generate();
    const launch = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
    late Completer<void> held;
    final app = await startWithReaderGroups(
      tester,
      beforeLaunch: (app) => held = app.relay.delayQuery(markedFilter),
    );
    await app.settle(const Duration(seconds: 1));
    final at = max(
      DateTime.now().millisecondsSinceEpoch ~/ 1000,
      fake.clock.now().millisecondsSinceEpoch ~/ 1000,
    );
    app.relay.deliver(_groupMention(app.relay, launch, 'live one', avery, at));
    await app.settle(const Duration(seconds: 1));
    held.complete();
    await app.settle();
    expect(inboxRows(tester)['@eng live one'], 'mention');
    await app.quit();
  });

  // The Activity page's pull to refresh reads the relay's mention rows again
  // too, so a first read that failed is made good without a live mention.
  testWidgets('a pull to refresh reads the relay’s mention rows again', (
    tester,
  ) async {
    final avery = nostr.Keys.generate();
    const launch = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
    final app = await startWithReaderGroups(
      tester,
      beforeLaunch: (app) => app.relay
        ..failQuery(markedFilter)
        ..refuseReq(markedFilter, 'restricted: not now'),
    );
    await app.openTab('Activity');
    await app.tapText('All Activity');
    await app.settle();
    final clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    app.relay.seed([
      _groupMention(app.relay, launch, 'missed group', avery, clock - 60),
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: 'missed direct',
        createdAt: clock - 59,
        author: avery,
        tags: [
          ['h', launch],
          ['p', app.relay.pubkey],
        ],
      ),
    ]);
    await tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator).first)
        .onRefresh();
    await app.settle();
    expect(inboxRows(tester), {
      '@eng missed group': 'mention',
      'missed direct': 'mention',
    });
    await app.quit();
  });

  // The relay's mention rows ask for the profiles that say whether their
  // senders are agents, the relayed-from one too, as Activity's own rows do,
  // so a quiet agent's group mention is filtered in a named conversation.
  for (final rowsFirst in [false, true]) {
    testWidgets(
      'the relay’s mention rows ask who their relayed senders are'
      '${rowsFirst ? ', when the conversation is named after they load' : ''}',
      (tester) async {
        final extension = QuietTestExtension();
        final tess = nostr.Keys.generate();
        final helper = nostr.Keys.generate();
        final document = Completer<void>();
        final app = await AppJourney.start(
          tester,
          channels: {_general: 'general'},
          overrides: [
            ...quietAgentOverrides(extension),
            relayDocumentOverride(
              () => document.future.then(
                (_) => RelayInformation(
                  self: nostr.Keys.generate().public,
                  extensions: const {
                    'buzz-mentionable-groups',
                    'buzz-live-mentions',
                  },
                  readerGroupMentions: readerGroupMentions,
                ),
              ),
            ),
          ],
          beforeLaunch: (app) {
            app.relay.readerGroups.add(_eng);
            final clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            // A reply naming only the group, in a thread the phone is not in:
            // the channel list keeps no unread for it, so only the relay's
            // mention rows hold it.
            final root = app.relay.sign(
              kind: EventKind.streamMessage,
              content: 'release thread',
              createdAt: clock - 120,
              author: tess,
              tags: [
                ['h', _general],
              ],
            );
            app.relay.seed([
              root,
              app.relay.sign(
                kind: EventKind.streamMessage,
                content: '@eng relayed',
                createdAt: clock - 60,
                author: tess,
                tags: [
                  ['h', _general],
                  ['e', root.id, '', 'root'],
                  ['e', root.id, '', 'reply'],
                  ['g', _eng],
                  ['relayed-from', helper.public],
                ],
              ),
            ]);
          },
        );
        await app.openTab('Messages');
        await app.settle(const Duration(seconds: 12));
        if (rowsFirst) {
          // The group reply loads as the only group row first; then the
          // conversation is named quiet and the group read refreshed, which
          // returns the same rows.
          document.complete();
          await app.settle(const Duration(seconds: 3));
          extension.name([const QuietAgentConversation.channel(_general)]);
          await app.settle();
          await ProviderScope.containerOf(
            tester.element(find.byType(App)),
            listen: false,
          ).read(readerMentionRowsProvider.notifier).refresh();
          await app.settle(const Duration(seconds: 3));
        } else {
          extension.name([const QuietAgentConversation.channel(_general)]);
          await app.settle();
          document.complete();
          await app.settle(const Duration(seconds: 3));
        }
        bool asksFor(String key) =>
            [
              for (final query in app.relay.queries) ...query,
              for (final req in app.relay.reqs) ...req.skip(2).whereType<Map>(),
            ].any(
              (f) =>
                  ((f['kinds'] as List?)?.contains(0) ?? false) &&
                  ((f['authors'] as List?)?.contains(key) ?? false),
            );
        expect(asksFor(helper.public), isTrue);
        await app.quit();
      },
    );
  }

  // A relay whose mentions filter takes none of Activity's mention kinds adds
  // nothing: the source is settled at once, asks nothing, and Activity
  // reaches its ordinary empty state.
  testWidgets('a mentions filter with none of Activity’s kinds is settled and '
      'asks nothing', (tester) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [
        relayDocumentOverride(
          () => Future.value(
            RelayInformation(
              self: nostr.Keys.generate().public,
              extensions: const {
                'buzz-mentionable-groups',
                'buzz-live-mentions',
              },
              readerGroupMentions: ReaderGroupMentions.fromJson({
                ...readerGroupsDescriptor,
                'kinds': [40003],
                'reader_groups': {
                  ...readerGroupsDescriptor['reader_groups']! as Map,
                  'kinds': [40003],
                },
              }),
            ),
          ),
        ),
      ],
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    await app.openTab('Activity');
    await app.tapText('All Activity');
    await app.settle();
    expect(container.read(groupReadStatusProvider), GroupReadStatus.settled);
    expect(app.sees('No activity yet'), isTrue);
    expect(container.read(catchUpCountReadyProvider), isTrue);
    expect(
      [
        for (final query in app.relay.queries) ...query,
        for (final req in app.relay.reqs) ...req.skip(2).whereType<Map>(),
      ].where((f) => (f['#t'] as List?)?.contains('buzz:mentions') ?? false),
      isEmpty,
    );
    await app.quit();
  });

  // Whether the reader's group mentions are known decides, in one place
  // (groupReadStatusProvider), how far a read mark may reach and whether
  // anything may look empty or caught up. Until the relay's document is read,
  // and while it has a group read that has not loaded, a swipe or Mark read
  // in any view marks only the messages shown, an empty filter shows loading
  // or Retry, and Home's count and the badge are not ready. Once settled,
  // or with no group read, it is main.
  //
  // The scenario: a thread the phone is not in, where `@eng` names only the
  // group and a later reply mentions the phone directly.
  for (final state in [
    'document unknown',
    'document failed',
    'group read pending',
    'group read failed',
    'settled',
    'no group read',
  ]) {
    for (final view in ['All', 'Threads', 'Mentions']) {
      for (final action in ['swipe', 'Mark read']) {
        testWidgets('group read $state: $action in $view', (tester) async {
          final avery = nostr.Keys.generate();
          var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          int tick() => clock = max(
            clock + 1,
            fake.clock.now().millisecondsSinceEpoch ~/ 1000,
          );
          final unsettled = !const {'settled', 'no group read'}.contains(state);
          // Pending: the document lands, and its read starts, once Activity
          // is open, so the held read is still out while the test acts.
          final documentReady = Completer<void>();
          if (state != 'group read pending') documentReady.complete();
          final app = await AppJourney.start(
            tester,
            channels: {_general: 'general'},
            overrides: [
              relayDocumentOverride(() {
                switch (state) {
                  case 'document unknown':
                    return Completer<RelayInformation>().future;
                  case 'document failed':
                    return Future.error(Exception('NIP-11 status 503'));
                  case 'no group read':
                    return Future.value(
                      RelayInformation(
                        self: nostr.Keys.generate().public,
                        extensions: const {'buzz-mentionable-groups'},
                      ),
                    );
                  default:
                    return documentReady.future.then(
                      (_) => RelayInformation(
                        self: nostr.Keys.generate().public,
                        extensions: const {
                          'buzz-mentionable-groups',
                          'buzz-live-mentions',
                        },
                        readerGroupMentions: readerGroupMentions,
                      ),
                    );
                }
              }),
            ],
            beforeLaunch: (app) {
              app.relay.readerGroups.add(_eng);
              if (state == 'group read failed') {
                app.relay
                  ..failQuery(markedFilter)
                  ..refuseReq(markedFilter, 'restricted: not now');
              }
            },
          );
          final container = ProviderScope.containerOf(
            tester.element(find.byType(App)),
            listen: false,
          );
          await app.openTab('Activity');
          await app.tapText('All Activity');
          Completer<void>? held;
          if (state == 'group read pending') {
            held = app.relay.delayQuery(markedFilter);
            documentReady.complete();
          }
          await app.settle(const Duration(seconds: 1));
          // Since the launch, in a thread the phone is not in: a reply that
          // names only eng, then one that mentions the phone.
          final root = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'release thread',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _general],
            ],
          );
          List<List<String>> reply() => [
            ['h', _general],
            ['e', root.id, '', 'root'],
            ['e', root.id, '', 'reply'],
          ];
          final eng = app.relay.sign(
            kind: EventKind.streamMessage,
            content: '@eng sign off?',
            createdAt: tick(),
            author: avery,
            tags: [
              ...reply(),
              ['g', _eng],
            ],
          );
          final direct = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'and you, please',
            createdAt: tick(),
            author: avery,
            tags: [
              ...reply(),
              ['p', app.relay.pubkey],
            ],
          );
          app.relay
            ..deliver(root)
            ..deliver(eng)
            ..deliver(direct);
          await app.settle(const Duration(seconds: 1));
          expect(container.read(groupReadStatusProvider), switch (state) {
            'group read failed' || 'document failed' => GroupReadStatus.failed,
            'settled' || 'no group read' => GroupReadStatus.settled,
            _ => GroupReadStatus.pending,
          });
          // Home's count and the badge wait for it.
          if (unsettled) {
            expect(container.read(catchUpCountReadyProvider), isFalse);
            // Attention rows wait too: no conversation's is in them yet.
            expect(
              (container.read(attentionGroupsProvider) ?? const [])
                  .expand((group) => group.events)
                  .where((event) => event.channelId == _general),
              isEmpty,
            );
          }

          Future<void> choose(String label) async {
            await tester.tap(find.byTooltip('Inbox options'));
            await app.settle(const Duration(milliseconds: 500));
            await tester.tap(find.text('Activity filters'));
            await app.settle(const Duration(milliseconds: 500));
            await tester.tap(find.byKey(ValueKey('activity-choice-$label')));
            await app.settle(const Duration(milliseconds: 300));
            final apply = find.byTooltip('Apply filters');
            if (apply.evaluate().isNotEmpty) await tester.tap(apply);
            await app.settle(const Duration(milliseconds: 500));
          }

          // An empty view: no DMs. Loading or Retry until settled.
          await choose('DMs');
          expect(app.sees('No direct messages yet'), !unsettled);
          expect(
            app.sees('Failed to load activity'),
            state == 'group read failed' || state == 'document failed',
          );

          await choose(view);
          final row = find.ancestor(
            of: find.byKey(ValueKey('inbox-row-${direct.id}')),
            matching: find.byWidgetPredicate(
              (widget) => widget is InboxReadSwipe && !widget.isRead,
            ),
          );
          if (action == 'swipe') {
            await tester.drag(row.first, const Offset(-600, 0));
          } else {
            await tester.longPress(row.first);
            await app.settle(const Duration(milliseconds: 500));
            await tester.tap(find.text('Mark as read'));
          }
          await app.settle(const Duration(seconds: 1));
          bool engRead() => isInboxEventRead(
            FeedItem(
              id: eng.id,
              kind: eng.kind,
              pubkey: eng.pubkey,
              content: eng.content,
              createdAt: eng.createdAt,
              channelId: _general,
              channelName: '',
              tags: eng.tags,
              category: 'mention',
            ),
            markerOf: container.read(readStateProvider).effectiveTimestamp,
          );
          // Unsettled: only the shown reply is read. Main moves the thread's
          // marker past the earlier reply.
          expect(engRead(), !unsettled);
          if (held != null) {
            // Once the read lands, `@eng` is listed, still unread.
            held.complete();
            await app.settle();
            expect(
              container.read(groupReadStatusProvider),
              GroupReadStatus.settled,
            );
            expect(inboxRows(tester)['@eng sign off?'], 'mention');
            expect(engRead(), isFalse);
          }
          await app.quit();
        });
      }
    }
  }

  // Read marks that reach past what is shown (a thread or conversation
  // marker) also wait for the group rows to be current: from a live
  // mention's notification until the last queued read finishes, and after a
  // failed re-read until one succeeds. Shown rows, counts and attention rows
  // stay as they are meanwhile.
  for (final failing in [false, true]) {
    testWidgets(
      failing
          ? 'after a failed re-read of the group rows, a swipe reads only what '
                'it shows until a read succeeds'
          : 'a swipe during a held re-read of the group rows reads only what '
                'it shows',
      (tester) async {
        final avery = nostr.Keys.generate();
        const launch = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
        var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int tick() => clock = max(
          clock + 1,
          fake.clock.now().millisecondsSinceEpoch ~/ 1000,
        );
        final app = await startWithReaderGroups(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(App)),
          listen: false,
        );
        await app.openTab('Activity');
        await app.tapText('All Activity');
        await app.settle();
        expect(
          container.read(groupReadStatusProvider),
          GroupReadStatus.settled,
        );

        Completer<void>? held;
        if (failing) {
          for (var i = 0; i < 2; i++) {
            app.relay
              ..failQuery(markedFilter)
              ..refuseReq(markedFilter, 'restricted: not now');
          }
        } else {
          held = app.relay.delayQuery(markedFilter);
        }
        // A live mention starts a re-read.
        app.relay.deliver(
          _groupMention(app.relay, launch, 'elsewhere', avery, tick()),
        );
        await app.settle(const Duration(seconds: 1));
        // In a thread the phone is not in: `@eng`, then a direct reply.
        final root = app.relay.sign(
          kind: EventKind.streamMessage,
          content: 'release thread',
          createdAt: tick(),
          author: avery,
          tags: [
            ['h', _general],
          ],
        );
        List<List<String>> reply() => [
          ['h', _general],
          ['e', root.id, '', 'root'],
          ['e', root.id, '', 'reply'],
        ];
        final eng = app.relay.sign(
          kind: EventKind.streamMessage,
          content: '@eng sign off?',
          createdAt: tick(),
          author: avery,
          tags: [
            ...reply(),
            ['g', _eng],
          ],
        );
        final direct = app.relay.sign(
          kind: EventKind.streamMessage,
          content: 'and you, please',
          createdAt: tick(),
          author: avery,
          tags: [
            ...reply(),
            ['p', app.relay.pubkey],
          ],
        );
        app.relay
          ..deliver(root)
          ..deliver(eng)
          ..deliver(direct);
        await app.settle(const Duration(seconds: 1));
        // The rows are not current: a mark may not reach past what shows.
        expect(
          container.read(readerMentionRowsProvider.notifier).current,
          isFalse,
        );
        // A held re-read is still settled, and the direct reply's
        // conversation an attention row. A failed one after a success is
        // failed until a read succeeds, as a failed source of Activity's own
        // leaves the count not final: no attention rows.
        expect(
          container.read(groupReadStatusProvider),
          failing ? GroupReadStatus.failed : GroupReadStatus.settled,
        );
        final attention = (container.read(attentionGroupsProvider) ?? const [])
            .expand((group) => group.events)
            .map((event) => event.id);
        expect(
          attention,
          failing ? isNot(contains(direct.id)) : contains(direct.id),
        );
        await tester.drag(
          find
              .ancestor(
                of: find.byKey(ValueKey('inbox-row-${direct.id}')),
                matching: find.byWidgetPredicate(
                  (widget) => widget is InboxReadSwipe && !widget.isRead,
                ),
              )
              .first,
          const Offset(-600, 0),
        );
        await app.settle(const Duration(seconds: 1));
        bool engRead() => isInboxEventRead(
          FeedItem(
            id: eng.id,
            kind: eng.kind,
            pubkey: eng.pubkey,
            content: eng.content,
            createdAt: eng.createdAt,
            channelId: _general,
            channelName: '',
            tags: eng.tags,
            category: 'mention',
          ),
          markerOf: container.read(readStateProvider).effectiveTimestamp,
        );
        expect(engRead(), isFalse);
        // A read that lands lists `@eng`, still unread, and the rows are
        // current again.
        if (held != null) {
          held.complete();
        } else {
          await tester
              .widget<RefreshIndicator>(find.byType(RefreshIndicator).first)
              .onRefresh();
        }
        await app.settle();
        expect(inboxRows(tester)['@eng sign off?'], 'mention');
        expect(engRead(), isFalse);
        expect(
          container.read(readerMentionRowsProvider.notifier).current,
          isTrue,
        );
        expect(
          container.read(groupReadStatusProvider),
          GroupReadStatus.settled,
        );
        await app.quit();
      },
    );
  }

  // The debounce: a swipe after a live group mention's notification and
  // before its re-read starts reads only what it shows.
  for (final dropped in [false, true]) {
    testWidgets(
      'a swipe in the live re-read debounce${dropped ? ', with the socket dropped,' : ''} reads only what it shows',
      (tester) async {
        final avery = nostr.Keys.generate();
        var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int tick() => clock = max(
          clock + 1,
          fake.clock.now().millisecondsSinceEpoch ~/ 1000,
        );
        final app = await startWithReaderGroups(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(App)),
          listen: false,
        );
        await app.openTab('Activity');
        await app.tapText('All Activity');
        await app.settle();
        final root = app.relay.sign(
          kind: EventKind.streamMessage,
          content: 'release thread',
          createdAt: tick(),
          author: avery,
          tags: [
            ['h', _general],
          ],
        );
        List<List<String>> reply() => [
          ['h', _general],
          ['e', root.id, '', 'root'],
          ['e', root.id, '', 'reply'],
        ];
        // `@eng` is older than the direct reply, but arrives after it is shown.
        final engAt = tick();
        final direct = app.relay.sign(
          kind: EventKind.streamMessage,
          content: 'and you, please',
          createdAt: tick(),
          author: avery,
          tags: [
            ...reply(),
            ['p', app.relay.pubkey],
          ],
        );
        app.relay
          ..deliver(root)
          ..deliver(direct);
        await app.settle();
        final eng = app.relay.sign(
          kind: EventKind.streamMessage,
          content: '@eng sign off?',
          createdAt: engAt,
          author: avery,
          tags: [
            ...reply(),
            ['g', _eng],
          ],
        );
        app.relay.deliver(eng);
        // The notification is in, the 50 ms debounce has not run out.
        await tester.pump(const Duration(milliseconds: 20));
        if (dropped) {
          // The socket drops inside the debounce, and the swipe comes before
          // the reconnect.
          app.relay.drop();
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(
          container.read(readerMentionRowsProvider.notifier).current,
          isFalse,
        );
        await tester.drag(
          find
              .ancestor(
                of: find.byKey(ValueKey('inbox-row-${direct.id}')),
                matching: find.byWidgetPredicate(
                  (widget) => widget is InboxReadSwipe && !widget.isRead,
                ),
              )
              .first,
          const Offset(-600, 0),
        );
        await app.settle(const Duration(seconds: 10));
        expect(inboxRows(tester)['@eng sign off?'], 'mention');
        expect(
          isInboxEventRead(
            FeedItem(
              id: eng.id,
              kind: eng.kind,
              pubkey: eng.pubkey,
              content: eng.content,
              createdAt: eng.createdAt,
              channelId: _general,
              channelName: '',
              tags: eng.tags,
              category: 'mention',
            ),
            markerOf: container.read(readStateProvider).effectiveTimestamp,
          ),
          isFalse,
        );
        await app.quit();
      },
    );
  }

  // A muted DM: a swipe of a newer direct mention while the group read is
  // pending leaves an older group mention in it unread.
  testWidgets('a muted DM keeps an unseen group mention unread when a newer '
      'direct mention is swiped while the group read is pending', (
    tester,
  ) async {
    final avery = nostr.Keys.generate();
    const dm = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    int tick() =>
        clock = max(clock + 1, fake.clock.now().millisecondsSinceEpoch ~/ 1000);
    final documentReady = Completer<void>();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [
        relayDocumentOverride(
          () => documentReady.future.then(
            (_) => RelayInformation(
              self: nostr.Keys.generate().public,
              extensions: const {
                'buzz-mentionable-groups',
                'buzz-live-mentions',
              },
              readerGroupMentions: readerGroupMentions,
            ),
          ),
        ),
      ],
      beforeLaunch: (app) {
        app.relay.readerGroups.add(_eng);
        app.relay.seed([
          app.relay.sign(
            kind: 39002,
            tags: [
              ['d', dm],
              ['p', app.relay.pubkey],
              ['p', avery.public],
            ],
          ),
          app.relay.sign(
            kind: 39000,
            tags: [
              ['d', dm],
              ['name', 'avery'],
              ['t', 'dm'],
              ['private'],
              ['p', app.relay.pubkey],
              ['p', avery.public],
            ],
          ),
        ]);
      },
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    container.read(channelMutesProvider.notifier).muteChannel(dm);
    await app.openTab('Activity');
    await app.tapText('All Activity');
    await app.settle();
    final eng = _groupMention(app.relay, dm, 'in our DM', avery, tick());
    final direct = app.relay.sign(
      kind: EventKind.streamMessage,
      content: 'you, specifically',
      createdAt: tick(),
      author: avery,
      tags: [
        ['h', dm],
        ['p', app.relay.pubkey],
      ],
    );
    app.relay
      ..deliver(eng)
      ..deliver(direct);
    // The document lands now, and its read is held.
    final held = app.relay.delayQuery(markedFilter);
    documentReady.complete();
    await app.settle(const Duration(seconds: 1));
    expect(container.read(groupReadStatusProvider), GroupReadStatus.pending);
    await tester.drag(
      find
          .ancestor(
            of: find.byKey(ValueKey('inbox-row-${direct.id}')),
            matching: find.byWidgetPredicate(
              (widget) => widget is InboxReadSwipe && !widget.isRead,
            ),
          )
          .first,
      const Offset(-600, 0),
    );
    await app.settle(const Duration(seconds: 1));
    held.complete();
    await app.settle();
    expect(
      isInboxEventRead(
        FeedItem(
          id: eng.id,
          kind: eng.kind,
          pubkey: eng.pubkey,
          content: eng.content,
          createdAt: eng.createdAt,
          channelId: dm,
          channelName: '',
          tags: eng.tags,
          category: 'mention',
        ),
        markerOf: container.read(readStateProvider).effectiveTimestamp,
      ),
      isFalse,
    );
    await app.quit();
  });

  // An empty Mentions filter, beside an unrelated DM row: Retry while the
  // group read has failed, its empty text once one has loaded.
  testWidgets('an empty Mentions filter offers Retry for a failed group read', (
    tester,
  ) async {
    final avery = nostr.Keys.generate();
    const dm = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
    var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    int tick() =>
        clock = max(clock + 1, fake.clock.now().millisecondsSinceEpoch ~/ 1000);
    final documentReady = Completer<void>();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: [
        relayDocumentOverride(
          () => documentReady.future.then(
            (_) => RelayInformation(
              self: nostr.Keys.generate().public,
              extensions: const {
                'buzz-mentionable-groups',
                'buzz-live-mentions',
              },
              readerGroupMentions: readerGroupMentions,
            ),
          ),
        ),
      ],
      beforeLaunch: (app) => app.relay.seed([
        app.relay.sign(
          kind: 39002,
          tags: [
            ['d', dm],
            ['p', app.relay.pubkey],
            ['p', avery.public],
          ],
        ),
        app.relay.sign(
          kind: 39000,
          tags: [
            ['d', dm],
            ['name', 'avery'],
            ['t', 'dm'],
            ['private'],
            ['p', app.relay.pubkey],
            ['p', avery.public],
          ],
        ),
      ]),
    );
    await app.openTab('Activity');
    await app.tapText('All Activity');
    await app.settle();
    app.relay.deliver(
      app.relay.sign(
        kind: EventKind.streamMessage,
        content: 'just saying hi',
        createdAt: tick(),
        author: avery,
        tags: [
          ['h', dm],
        ],
      ),
    );
    app.relay
      ..failQuery(markedFilter)
      ..refuseReq(markedFilter, 'restricted: not now');
    documentReady.complete();
    await app.settle(const Duration(seconds: 1));
    await tester.tap(find.byTooltip('Inbox options'));
    await app.settle(const Duration(milliseconds: 500));
    await tester.tap(find.text('Activity filters'));
    await app.settle(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const ValueKey('activity-choice-Mentions')));
    await app.settle(const Duration(milliseconds: 300));
    final apply = find.byTooltip('Apply filters');
    if (apply.evaluate().isNotEmpty) await tester.tap(apply);
    await app.settle(const Duration(milliseconds: 500));
    expect(inboxRows(tester)['just saying hi'], 'activity');
    expect(app.sees('Failed to load activity'), isTrue);
    expect(app.sees('No mentions yet'), isFalse);
    // Retry reads it again; once loaded, the filter is simply empty.
    await app.tapText('Retry');
    await app.settle();
    expect(app.sees('Failed to load activity'), isFalse);
    expect(app.sees('No mentions yet'), isTrue);
    await app.quit();
  });

  // A relay whose NIP-11 document cannot be read: the group read is failed,
  // Activity offers Retry, and pull to refresh asks for the document again;
  // once it answers with no group read, it is main.
  testWidgets('a relay document that fails, then answers, settles on refresh', (
    tester,
  ) async {
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      beforeLaunch: (app) => app.relay.documentStatus = 503,
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(App)),
      listen: false,
    );
    await app.openTab('Activity');
    await app.tapText('All Activity');
    await app.settle();
    expect(container.read(groupReadStatusProvider), GroupReadStatus.failed);
    expect(app.sees('Failed to load activity'), isTrue);
    expect(container.read(catchUpIncompleteProvider), isTrue);
    final reads = app.relay.documentReads;
    app.relay.documentStatus = 200;
    await tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator).first)
        .onRefresh();
    await app.settle();
    expect(app.relay.documentReads, greaterThan(reads));
    expect(container.read(groupReadStatusProvider), GroupReadStatus.settled);
    expect(app.sees('No activity yet'), isTrue);
    await app.quit();
  });

  // A failed read of the community's groups is said in the picker, with a
  // Retry, rather than shown as a community with no groups.
  // With [lookup], a send's read of one group lands in between, and the
  // picker still says the community's list could not be read.
  // With [withdrawn], the relay's document is read again without
  // mentionable groups: no list, so no failure to say.
  for (final (lookup, withdrawn) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    testWidgets('the picker says the groups could not be read, and Retry reads '
        'them again${lookup ? ', after a send reads one group' : ''}'
        '${withdrawn ? ', until the relay stops offering groups' : ''}', (
      tester,
    ) async {
      void Function()? stopRefusing;
      final relayKeys = nostr.Keys.generate();
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general'},
        overrides: [
          // Withdrawn, the relay's own document, read again on reconnect.
          if (!withdrawn)
            relayDocumentOverride(
              () => Future.value(
                RelayInformation(
                  self: relayKeys.public,
                  extensions: const {'buzz-mentionable-groups'},
                ),
              ),
            ),
        ],
        beforeLaunch: (app) {
          if (withdrawn) {
            app.relay.document = {
              'self': relayKeys.public,
              'supported_extensions': ['buzz-mentionable-groups'],
            };
          }
          app.relay.seed([
            app.relay.sign(
              kind: 39000,
              author: relayKeys,
              tags: [
                ['d', _eng],
                ['name', 'eng'],
                ['t', 'group'],
                ['t', 'mentionable'],
                ['handle', 'eng'],
                ['mentionable'],
              ],
            ),
          ]);
          app.teammatePosts(_general, 'morning', offline: true);
          stopRefusing = app.relay.refuseReqs(
            (filter) =>
                (filter['kinds'] as List?)?.contains(39000) == true &&
                (filter['#t'] as List?)?.contains('mentionable') == true &&
                filter['#d'] == null,
            'restricted: not now',
          );
        },
      );
      await app.settle(const Duration(seconds: 12));
      await app.openTab('Messages');
      await app.tapText('general');
      await tester.tap(find.text('Message'));
      await app.settle(const Duration(seconds: 2));
      await tester.enterText(find.byType(TextField), '@en');
      await app.settle(const Duration(seconds: 1));
      final popover = find.byKey(const ValueKey('mention-suggestions-popover'));
      expect(
        find.descendant(
          of: popover,
          matching: find.text('Could not load groups.'),
        ),
        findsOneWidget,
      );
      if (withdrawn) {
        final container = ProviderScope.containerOf(
          tester.element(find.byType(App)),
          listen: false,
        );
        app.relay
          ..document = {'self': relayKeys.public}
          ..drop();
        await app.settle();
        await tester.enterText(find.byType(TextField), '@e');
        await app.settle(const Duration(seconds: 1));
        await tester.enterText(find.byType(TextField), '@en');
        await app.settle(const Duration(seconds: 1));
        expect(container.read(mentionableGroupsEnabledProvider), isFalse);
        expect(container.read(mentionableGroupsFailedProvider), isFalse);
        expect(app.sees('Could not load groups.'), isFalse);
        stopRefusing!();
        await app.quit();
        return;
      }
      if (lookup) {
        final container = ProviderScope.containerOf(
          tester.element(find.byType(App)),
          listen: false,
        );
        expect(await readNamedGroups(container.read, {_eng}), {_eng: true});
        await tester.pump();
        // The send's lookup replaced none of the failure: the list is
        // still incomplete.
        expect(container.read(mentionableGroupsFailedProvider), isTrue);
        expect(
          find.descendant(
            of: popover,
            matching: find.text('Could not load groups.'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: popover, matching: find.text('Retry')),
          findsOneWidget,
        );
      }
      stopRefusing!();
      await tester.tap(
        find.descendant(of: popover, matching: find.text('Retry')),
      );
      await app.settle(const Duration(seconds: 2));
      expect(
        find.descendant(of: popover, matching: find.text('eng')),
        findsOneWidget,
      );
      expect(app.sees('Could not load groups.'), isFalse);
      await app.quit();
    });
  }
}

/// A message from [author] in [channel] that names only eng.
NostrEvent _groupMention(
  FakeRelay relay,
  String channel,
  String text,
  nostr.Keys author,
  int at,
) => relay.sign(
  kind: EventKind.streamMessage,
  content: '@eng $text',
  createdAt: at,
  author: author,
  tags: [
    ['h', channel],
    ['g', _eng],
  ],
);
