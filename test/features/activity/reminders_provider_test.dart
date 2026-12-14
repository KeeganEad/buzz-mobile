import 'dart:convert';

import 'package:buzz/features/activity/reminders_provider.dart';
import 'package:buzz/shared/crypto/nip44.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

NostrEvent reminderEvent({
  List<List<String>> tags = const [],
  String content = 'ciphertext',
  int createdAt = 100,
}) => NostrEvent(
  id: 'ev1',
  pubkey: 'pk1',
  createdAt: createdAt,
  kind: kindEventReminder,
  tags: tags,
  content: content,
  sig: '',
);

void main() {
  group('parseNotBefore', () {
    test('accepts plain unix seconds', () {
      expect(parseNotBefore('1753400000'), 1753400000);
      expect(parseNotBefore('0'), 0);
    });

    test('rejects malformed values', () {
      expect(parseNotBefore('01'), isNull);
      expect(parseNotBefore('-5'), isNull);
      expect(parseNotBefore('12.5'), isNull);
      expect(parseNotBefore('abc'), isNull);
      expect(parseNotBefore(''), isNull);
    });
  });

  group('parseReminderContent', () {
    test('parses a well-formed reminder with target', () {
      final parsed = parseReminderContent(
        jsonEncode({
          'status': 'pending',
          'note': 'follow up',
          'target': {
            'eventId': 'ev1',
            'channelId': 'ch1',
            'preview': 'hello',
            'authorPubkey': 'pk1',
          },
        }),
      );
      expect(parsed, isNotNull);
      expect(parsed!.status, 'pending');
      expect(parsed.note, 'follow up');
      expect(parsed.target?.eventId, 'ev1');
      expect(parsed.target?.channelId, 'ch1');
      expect(parsed.label, isNull);
    });

    test('keeps a valid label id', () {
      for (final label in [
        'bookmark',
        'read-later',
        '0b8e2a3c-1d4f-4a5b-8c6d-7e8f9a0b1c2d',
        'a' * 64,
      ]) {
        final parsed = parseReminderContent(
          jsonEncode({'status': 'pending', 'note': 'hi', 'label': label}),
        );
        expect(parsed?.label, label);
      }
    });

    test('accepts a note-only reminder', () {
      final parsed = parseReminderContent(
        jsonEncode({'status': 'pending', 'note': 'water plants'}),
      );
      expect(parsed?.note, 'water plants');
      expect(parsed?.target, isNull);
    });

    test('fails closed on off-shape content', () {
      expect(parseReminderContent('not json'), isNull);
      expect(parseReminderContent('[]'), isNull);
      expect(parseReminderContent(jsonEncode({'status': 'snoozed'})), isNull);
      // No target and no note is meaningless.
      expect(parseReminderContent(jsonEncode({'status': 'pending'})), isNull);
      // Labels are stable ids, not display names (desktop fails closed too).
      for (final label in ['', 'Reply later', 'a' * 65, 1]) {
        expect(
          parseReminderContent(
            jsonEncode({'status': 'pending', 'note': 'hi', 'label': label}),
          ),
          isNull,
          reason: '$label',
        );
      }
      // Target missing required fields.
      expect(
        parseReminderContent(
          jsonEncode({
            'status': 'pending',
            'target': {'eventId': 'ev1'},
          }),
        ),
        isNull,
      );
    });
  });

  group('decodeReminderEvent', () {
    final plaintext = jsonEncode({
      'status': 'pending',
      'note': 'hi',
      'label': 'bookmark',
    });

    test('decodes d-tag, not_before, and decrypted content', () {
      final reminder = decodeReminderEvent(
        reminderEvent(
          tags: [
            ['d', 'rem1'],
            ['not_before', '1753400000'],
          ],
        ),
        decrypt: (_) => plaintext,
      );
      expect(reminder, isNotNull);
      expect(reminder!.id, 'rem1');
      expect(reminder.notBefore, 1753400000);
      expect(reminder.status, 'pending');
      expect(reminder.label, 'bookmark');
      expect(reminder.isDue(1753400001), isTrue);
      expect(reminder.isDue(1753399999), isFalse);
    });

    test('requires a d tag', () {
      expect(
        decodeReminderEvent(reminderEvent(), decrypt: (_) => plaintext),
        isNull,
      );
    });

    test('fails closed when decryption throws', () {
      expect(
        decodeReminderEvent(
          reminderEvent(
            tags: [
              ['d', 'rem1'],
            ],
          ),
          decrypt: (_) => throw StateError('bad ciphertext'),
        ),
        isNull,
      );
    });
  });

  group('RemindersNotifier.currentLabel', () {
    final keys = nostr.Keys.generate();
    final conversationKey = getConversationKey(keys.secret, keys.public);

    NostrEvent head(
      Map<String, Object?> content, {
      String dTag = 'reminder-d1',
      String? pubkey,
    }) => NostrEvent(
      id: 'head-event',
      pubkey: pubkey ?? keys.public,
      createdAt: 200,
      kind: kindEventReminder,
      tags: [
        ['d', dTag],
      ],
      content: nip44Encrypt(conversationKey, jsonEncode(content)),
      sig: '',
    );

    ({ProviderContainer container, _QuerySession session}) setUp(
      List<NostrEvent> events,
    ) {
      final session = _QuerySession(events);
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(() => _Config(keys.nsec)),
          myPubkeyProvider.overrideWithValue(keys.public),
          relaySessionProvider.overrideWith(() => session),
        ],
      );
      addTearDown(container.dispose);
      return (container: container, session: session);
    }

    Future<String?> currentLabel(ProviderContainer container) =>
        container.read(remindersProvider.notifier).currentLabel('reminder-d1');

    test('reads only that record from the writer', () async {
      final (:container, :session) = setUp(const []);
      await currentLabel(container);
      final filter = session.queries.single.single.toJson();
      expect(filter, {
        'kinds': [kindEventReminder],
        'limit': 1,
        'authors': [keys.public],
        '#d': ['reminder-d1'],
        'consistency': 'strong',
      });
    });

    test('returns null when the record no longer exists', () async {
      final (:container, session: _) = setUp(const []);
      expect(await currentLabel(container), isNull);
    });

    test('returns the head label whatever its status', () async {
      for (final status in ['pending', 'done', 'cancelled']) {
        final (:container, session: _) = setUp([
          head({'status': status, 'note': 'hi', 'label': 'read-later'}),
        ]);
        expect(await currentLabel(container), 'read-later');
      }
      final (:container, session: _) = setUp([
        head({'status': 'pending', 'note': 'hi'}),
      ]);
      expect(await currentLabel(container), isNull);
    });

    test('throws when the head cannot be trusted', () async {
      for (final event in [
        head({'status': 'pending', 'note': 'hi', 'label': 'Not A Label'}),
        head({'status': 'pending', 'note': 'hi'}, dTag: 'other-d'),
        head({
          'status': 'pending',
          'note': 'hi',
        }, pubkey: nostr.Keys.generate().public),
      ]) {
        final (:container, session: _) = setUp([event]);
        await expectLater(currentLabel(container), throwsStateError);
      }
    });
  });
}

class _Config extends RelayConfigNotifier {
  _Config(this.nsec);

  final String nsec;

  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example', nsec: nsec);
}

class _QuerySession extends RelaySessionNotifier {
  _QuerySession(this.events);

  final List<NostrEvent> events;
  final queries = <List<NostrFilter>>[];

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    queries.add(filters);
    return events;
  }
}
