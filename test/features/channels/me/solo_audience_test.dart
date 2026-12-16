import 'package:buzz/features/channels/compose_bar.dart';
import 'package:buzz/features/channels/me/solo_audience.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';

const _viewer = 'viewer';

NostrEvent _message(
  String id, {
  String pubkey = _viewer,
  int createdAt = 1,
  int kind = EventKind.streamMessage,
  List<String> tagged = const [],
}) => NostrEvent(
  id: id,
  pubkey: pubkey,
  createdAt: createdAt,
  kind: kind,
  tags: [
    for (final key in tagged) ['p', key],
  ],
  content: '',
  sig: '',
);

void main() {
  group('seedSoloToolbar', () {
    final cases =
        <
          ({
            String name,
            List<NostrEvent> messages,
            Set<String> available,
            String? main,
            List<String> expected,
          })
        >[
          (
            name:
                'the selected top-bar agent wins over previously tagged agents',
            messages: [
              _message('last', tagged: ['b', 'c']),
            ],
            available: {'a', 'b', 'c'},
            main: 'a',
            expected: ['a'],
          ),
          (
            name: 'without a header selection the latest tagged agents win',
            messages: [
              _message('old', createdAt: 1, tagged: ['a']),
              _message('new', createdAt: 2, tagged: ['b', 'c']),
              _message('untagged', createdAt: 3),
            ],
            available: {'a', 'b', 'c'},
            main: null,
            expected: ['b', 'c'],
          ),
          (
            name: 'tags outside the chat\'s agents are ignored',
            messages: [
              _message('older', createdAt: 1, tagged: ['b']),
              _message('newer', createdAt: 2, tagged: ['gone', 'person']),
            ],
            available: {'a', 'b'},
            main: null,
            expected: ['b'],
          ),
          (
            name: 'other authors and non-message kinds do not seed',
            messages: [
              _message('theirs', pubkey: 'agent', createdAt: 5, tagged: ['b']),
              _message('reaction', createdAt: 6, kind: 7, tagged: ['b']),
            ],
            available: {'a', 'b'},
            main: 'a',
            expected: ['a'],
          ),
          (
            name: 'no tagged message falls back to the main agent',
            messages: [_message('plain')],
            available: {'a', 'b'},
            main: 'b',
            expected: ['b'],
          ),
          (
            name: 'a main agent no longer in the chat falls back to the first',
            messages: const [],
            available: {'a', 'b'},
            main: 'gone',
            expected: ['a'],
          ),
          (
            name: 'no main agent falls back to the first',
            messages: const [],
            available: {'a', 'b'},
            main: null,
            expected: ['a'],
          ),
          (
            name: 'no agents leaves the toolbar empty',
            messages: const [],
            available: <String>{},
            main: 'a',
            expected: const [],
          ),
        ];
    for (final c in cases) {
      test(c.name, () {
        expect(
          seedSoloToolbar(
            messages: c.messages,
            viewer: _viewer,
            available: c.available,
            main: c.main,
          ),
          c.expected,
        );
      });
    }
  });

  group('soloAudience', () {
    final cases =
        <
          ({
            String name,
            String text,
            List<({int start, String pubkey})> typed,
            List<String> toolbar,
            bool opensWithTag,
            List<String> recipients,
          })
        >[
          (
            name: 'no tags goes to the toolbar',
            text: 'hello',
            typed: const [],
            toolbar: ['a', 'b'],
            opensWithTag: false,
            recipients: ['a', 'b'],
          ),
          (
            name: 'an opening tag replaces the toolbar',
            text: '@C hello',
            typed: const [(start: 0, pubkey: 'c')],
            toolbar: ['a'],
            opensWithTag: true,
            recipients: ['c'],
          ),
          (
            name: 'leading spaces still open with the tag',
            text: '  @C hello @D',
            typed: const [(start: 11, pubkey: 'd'), (start: 2, pubkey: 'c')],
            toolbar: ['a'],
            opensWithTag: true,
            recipients: ['d', 'c'],
          ),
          (
            name: 'a tag after text joins the toolbar',
            text: 'ask @C',
            typed: const [(start: 4, pubkey: 'c')],
            toolbar: ['a'],
            opensWithTag: false,
            recipients: ['a', 'c'],
          ),
          (
            name: 'a person or other member opening the draft decides alone',
            text: '@Alice hi',
            typed: const [(start: 0, pubkey: 'person')],
            toolbar: ['a'],
            opensWithTag: true,
            recipients: ['person'],
          ),
          (
            name: 'a tag of someone outside the toolbar further in joins it',
            text: 'ask @Alice',
            typed: const [(start: 4, pubkey: 'person')],
            toolbar: ['a'],
            opensWithTag: false,
            recipients: ['a', 'person'],
          ),
          (
            name: 'a typed agent already in the toolbar is listed once',
            text: 'ask @A',
            typed: const [(start: 4, pubkey: 'a')],
            toolbar: ['a', 'b'],
            opensWithTag: false,
            recipients: ['a', 'b'],
          ),
        ];
    for (final c in cases) {
      test(c.name, () {
        final result = soloAudience(c.text, c.typed, c.toolbar);
        expect(result.opensWithTag, c.opensWithTag);
        expect(result.recipients, c.recipients);
      });
    }
  });
}
