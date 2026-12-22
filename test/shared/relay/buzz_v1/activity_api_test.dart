import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_buzz_v1_relay.dart';

void main() {
  group('NIP-11 discovery', () {
    final cases = <String, (Object?, bool)>{
      'version 2 at /buzz/v1': (
        {
          'buzz_v1': {'version': 2, 'base_path': '/buzz/v1', 'max_rows': 500},
        },
        true,
      ),
      'absent': (<String, Object?>{'name': 'relay'}, false),
      'version 1': (
        {
          'buzz_v1': {'version': 1, 'base_path': '/buzz/v1'},
        },
        false,
      ),
      'version 3': (
        {
          'buzz_v1': {'version': 3, 'base_path': '/buzz/v1'},
        },
        false,
      ),
      'version as text': (
        {
          'buzz_v1': {'version': '2', 'base_path': '/buzz/v1'},
        },
        false,
      ),
      'another base path': (
        {
          'buzz_v1': {'version': 2, 'base_path': '/v1'},
        },
        false,
      ),
      'not an object': ('buzz_v1', false),
      'descriptor not an object': ({'buzz_v1': true}, false),
    };
    for (final MapEntry(key: name, value: (info, want)) in cases.entries) {
      test(name, () => expect(buzzV1Advertised(info), want));
    }

    test('the read-state signal is offered only where it is listed, with '
        'the relay key that signs it', () {
      String? author(Object? extensions, {Object? self}) => buzzV1SignalAuthor({
        'supported_extensions': extensions,
        'self': self ?? hex('a'),
      });
      const signal = 'buzz-v1-read-state-signal';
      expect(author(['nip-er', signal]), hex('a'));
      expect(author(['buzz-v1-carry-state']), isNull);
      expect(author(signal), isNull);
      expect(author([signal], self: 'not a key'), isNull);
      expect(buzzV1SignalAuthor(null), isNull);
    });
  });

  group('rows', () {
    final channel = channelRow('general', at: 10, unread: true);
    final thread = threadRow(hex('a'), 'general', at: 11);

    test('a channel row keeps everything but the preview text', () {
      final row = parseActivityRow(channel)!;
      expect(row.key, 'channel:general');
      expect(row.channelId, 'general');
      expect(row.unread, isTrue);
      expect(row.preview!.pubkey, hex('b'));
      expect(row.toWire()['preview'], {
        'id': hex('e'),
        'pubkey': hex('b'),
        'created_at': 10,
      });
    });

    test('a thread row is keyed by its root', () {
      final row = parseActivityRow(thread)!;
      expect(row.key, 'thread:${hex('a')}');
      expect(row.channelId, 'general');
      expect(row.rootId, hex('a'));
      expect(parseActivityRow(row.toWire())!.toWire(), row.toWire());
    });

    test('a well-formed row of an unknown kind is skipped', () {
      expect(parseActivityRow({...channel, 'kind': 'forum'}), isNull);
      final page = parseActivityPage({
        'rows': [
          {...channel, 'kind': 'forum'},
          channel,
        ],
      });
      expect(page.rows.map((row) => row.key), ['channel:general']);
    });

    final malformed = <String, Map<String, Object?>>{
      'thread root differs from id': {...thread, 'root_id': hex('c')},
      'thread id not hex': {...thread, 'id': 'general', 'root_id': 'general'},
      'channel id with a slash': {...channel, 'id': 'a/b'},
      'negative at': {...channel, 'at': -1},
      'unread as text': {...channel, 'unread': 'yes'},
      'unknown state': {...channel, 'state': 'archived'},
      'preview author not hex': {
        ...channel,
        'preview': {'id': hex('e'), 'pubkey': 'npub', 'created_at': 1},
      },
      'kind missing': {...channel}..remove('kind'),
    };
    for (final MapEntry(key: name, value: row) in malformed.entries) {
      test('fails the whole page: $name', () {
        expect(
          () => parseActivityPage({
            'rows': [channel, row],
          }),
          throwsA(isA<ActivityFormatException>()),
        );
      });
    }
  });

  group('pages', () {
    test('reads totals, cursor, marker and removals', () {
      final page = parseActivityPage({
        'rows': [],
        'removed': [
          {'kind': 'channel', 'id': 'old'},
          {'kind': 'forum', 'id': 'skipped'},
          {'kind': 'thread', 'id': hex('a')},
        ],
        'totals': {
          'channel': 1,
          'dm': 2,
          'solo': 0,
          'thread': 3,
          'mention': 99,
        },
        'next': 'abc_-1',
        'marker': '17.3',
      });
      expect(page.removed, ['channel:old', 'thread:${hex('a')}']);
      expect(page.totals!.toWire()['mention'], 99);
      expect(page.next, 'abc_-1');
      expect(page.marker, '17.3');
      expect(page.reset, isFalse);
    });

    final malformed = <String, Map<String, Object?>>{
      'rows missing': {},
      'cursor with a slash': {'rows': [], 'next': 'a/b'},
      'missing marker fields': {'rows': [], 'marker': '.'},
      'overflowing marker': {'rows': [], 'marker': '1.9223372036854775808'},
      'marker with letters': {'rows': [], 'marker': '1a'},
      'totals missing a kind': {
        'rows': [],
        'totals': {'channel': 1, 'dm': 0, 'solo': 0, 'thread': 0},
      },
      'reset as text': {'rows': [], 'reset': 'true'},
      'removed entry without id': {
        'rows': [],
        'removed': [
          {'kind': 'channel'},
        ],
      },
    };
    for (final MapEntry(key: name, value: page) in malformed.entries) {
      test('fails: $name', () {
        expect(
          () => parseActivityPage(page),
          throwsA(isA<ActivityFormatException>()),
        );
      });
    }
  });

  test('list queries: page one, the next page, or since alone', () {
    expect(activityQuery(), '/me/activity?limit=500');
    expect(activityQuery(before: 'c1'), '/me/activity?limit=500&before=c1');
    expect(activityQuery(since: '4.2'), '/me/activity?since=4.2');
    expect(
      () => activityQuery(since: '4.2', before: 'c1'),
      throwsArgumentError,
    );
  });

  group('intents', () {
    test('wire shapes', () {
      expect(const ReadIntent.markThrough('general', 'm1').toWire(), {
        'type': 'mark_through',
        'target': {'channel_id': 'general'},
        'message_id': 'm1',
      });
      expect(const ReadIntent.markRead('g', 'm', rootId: 'r').toWire(), {
        'type': 'mark_read',
        'target': {'channel_id': 'g', 'root_id': 'r'},
        'message_id': 'm',
      });
      expect(const ReadIntent.markUnread('g').toWire(), {
        'type': 'mark_unread',
        'target': {'channel_id': 'g'},
      });
      expect(
        const ReadIntent.carryUnread('g').toWire()['type'],
        'carry_unread',
      );
      expect(const ReadIntent.setState('g', muted: true).toWire(), {
        'type': 'set_state',
        'target': {'channel_id': 'g'},
        'state': 'muted',
      });
    });

    test('outcomes come back in request order; missing ones are unknown', () {
      final response = parseIntentResponse({
        'outcomes': [
          {'status': 'applied'},
          {'status': 'blocked'},
          {'status': 'invalid'},
        ],
        'rows': [
          channelRow('general', at: 1),
          {'kind': 'channel'},
        ],
      }, 4);
      expect(response.outcomes, [
        IntentOutcome.applied,
        IntentOutcome.blocked,
        IntentOutcome.invalid,
        IntentOutcome.unknown,
      ]);
      expect(response.rows.single.key, 'channel:general');
    });

    test('more outcomes than intents are all unknown', () {
      final response = parseIntentResponse({
        'outcomes': [
          {'status': 'applied'},
          {'status': 'applied'},
        ],
      }, 1);
      expect(response.outcomes, [IntentOutcome.unknown]);
    });

    test('an outcome not in the relay\'s tagged shape is unknown', () {
      final response = parseIntentResponse({
        'outcomes': [
          'applied',
          {'status': 'retired'},
          {'state': 'applied'},
        ],
      }, 3);
      expect(response.outcomes, List.filled(3, IntentOutcome.unknown));
    });
  });
}
