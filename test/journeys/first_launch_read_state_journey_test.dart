import 'dart:convert';

import 'package:buzz/shared/read_state/read_state_format.dart';
import 'package:buzz/shared/read_state/read_state_manager.dart';
import 'package:buzz/shared/read_state/read_state_storage.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _launch = '22222222-2222-4222-8222-222222222222';
const _random = '33333333-3333-4333-8333-333333333333';
const _docs = '44444444-4444-4444-8444-444444444444';
const _relayUrl = 'https://relay.test';
const _notSyncing = 'Unread status isn’t syncing';

bool _snapshot(Map<String, dynamic> filter) =>
    filter['read_state_snapshot'] == 1;

/// Where this phone has saved [channel] as read, in its read-state journal.
Object? _savedReadMark(AppJourney app, String channel) {
  final key = '${app.relay.pubkey}:${Uri.encodeComponent(_relayUrl)}';
  final journal = ReadStateStorage(app.prefs).readJournal(key)!;
  return (journal['observed']! as Map)[channel];
}

void main() {
  testWidgets('a new phone whose first read-state load fails keeps what is '
      'really unread unread, across a restart and after the retry', (
    tester,
  ) async {
    late int docsReadAt;
    final app = await AppJourney.start(
      tester,
      channels: {
        _general: 'general',
        _launch: 'launch',
        _random: 'random',
        _docs: 'docs',
      },
      beforeLaunch: (app) {
        app.teammatePosts(_general, 'morning all', offline: true);
        app.teammatePosts(_random, 'lunch?', offline: true);
        // This phone alone read docs up to "draft one", then "draft two"
        // landed.
        docsReadAt = app
            .teammatePosts(_docs, 'draft one', offline: true)
            .createdAt;
        final readAt = DateTime.fromMillisecondsSinceEpoch(
          docsReadAt * 1000,
          isUtc: true,
        );
        app.prefs.setString(
          localReadStateKey(app.relay.pubkey, _relayUrl),
          jsonEncode({_docs: readAt.toIso8601String()}),
        );
        app.teammatePosts(_docs, 'draft two', offline: true);
        final seen = app.teammatePosts(_launch, 'plan v1', offline: true);
        // The person's laptop read launch up to "plan v1", then v2 landed.
        final keys = app.relay.keys;
        final crypto = ReadStateCrypto.tryCreate(
          nsec: keys.nsec,
          pubkey: keys.public,
        )!;
        app.relay.seed([
          app.relay.sign(
            kind: EventKind.readState,
            author: keys,
            createdAt: seen.createdAt,
            tags: [
              ['d', '${readStateDTagPrefix}laptop'],
              ['t', 'read-state'],
            ],
            content: crypto.encrypt(
              jsonEncode(
                ReadStateBlob(
                  clientId: 'laptop',
                  contexts: {_launch: seen.createdAt},
                ).toJson(),
              ),
            ),
          ),
        ]);
        app.teammatePosts(_launch, 'plan v2 is up', offline: true);
        // The read-state snapshot fails on first launch and on its retry.
        app.relay
          ..failQuery(_snapshot)
          ..failQuery(_snapshot);
      },
    );

    // The first channel list lands while read state cannot load.
    await app.openTab('Messages');
    expect(app.sees(_notSyncing), isTrue);
    expect(app.badges['launch'], 'Unread');

    // A teammate posts during the outage.
    app.teammatePosts(_general, 'standup moved to 10');
    await app.settle();
    expect(app.badges['general'], 'Unread');
    expect(app.badges['launch'], 'Unread');

    // Restart while the snapshot still fails.
    await app.quit();
    app.relay
      ..failQuery(_snapshot)
      ..failQuery(_snapshot);
    await app.launch();
    await app.openTab('Messages');
    expect(app.sees(_notSyncing), isTrue);
    expect(app.badges['launch'], 'Unread');
    expect(_savedReadMark(app, _docs), docsReadAt);

    // The relay recovers and the person taps the banner to retry: what was
    // really unread stays unread, history from before landing reads as read.
    await tester.tap(find.bySemanticsLabel(RegExp(_notSyncing)));
    await app.settle();
    expect(app.sees(_notSyncing), isFalse);
    expect(app.badges, {
      'general': 'Unread',
      'launch': 'Unread',
      'docs': 'Unread',
    });
    expect(_savedReadMark(app, _docs), docsReadAt);
    await app.quit();
  });
}
