import 'dart:convert';

import 'package:buzz/shared/forward/forward_snapshot.dart';
import 'package:flutter_test/flutter_test.dart';

/// Vectors pinned against Buzz desktop's `forwarded-message.ts` and its
/// tests: the content a receiver accepts is byte-exact, so each expectation
/// here is the string desktop produces.
final author = 'b' * 64;
final reader = 'c' * 64;
final hidden = 'd' * 64;
final sourceId = 'a' * 64;

ForwardPayload snap(
  String content, {
  List<List<String>> tags = const [],
  Map<String, String> names = const {},
  String authorName = 'Original Author',
}) => snapshotForForward(
  id: sourceId,
  channelId: 'private-source',
  authorPubkey: author,
  authorName: authorName,
  createdAt: 100,
  content: content,
  tags: tags,
  mentionNames: names,
);

void main() {
  group('forwardLiteral', () {
    for (final (input, expected) in [
      ('plain words', 'plain words'),
      (r'\`*_{}[]<>()#+-.!|~', r'\\\`\*\_\{\}\[\]\<\>\(\)\#\+\-\.\!\|\~'),
      ('Dr. Who', r'Dr\. Who'),
      ('A*B*', r'A\*B\*'),
    ]) {
      test(input, () => expect(forwardLiteral(input), expected));
    }
  });

  group('content a desktop reader accepts', () {
    final base = ForwardSnapshot(
      id: sourceId,
      channelId: 'source',
      authorId: author,
      authorName: 'Original Author',
      createdAt: 100,
      content: 'Read **this**',
    );
    final cases = <(String, ForwardSnapshot, String, String)>[
      (
        'no note',
        base,
        '',
        'Forwarded message from Original Author · '
            '1970-01-01T00:01:40.000Z\n\n> Read **this**',
      ),
      (
        'note is written literally by the caller',
        base,
        'Please read\\.',
        'Please read\\.\n\n'
            'Forwarded message from Original Author · '
            '1970-01-01T00:01:40.000Z\n\n> Read **this**',
      ),
      (
        'multiline body keeps empty lines as "> "',
        ForwardSnapshot(
          id: sourceId,
          channelId: 'source',
          authorId: author,
          authorName: 'A*B*',
          createdAt: 1765706400,
          content: 'one\n\ntwo',
        ),
        '',
        'Forwarded message from A\\*B\\* · '
            '2025-12-14T10:00:00.000Z\n\n> one\n> \n> two',
      ),
      (
        'workflow attribution',
        ForwardSnapshot(
          id: sourceId,
          channelId: 'source',
          authorId: author,
          authorName: 'Kai',
          createdAt: 0,
          content: 'x',
          workflow: true,
        ),
        '',
        'Forwarded message from Workflow · owned by Kai · '
            '1970-01-01T00:00:00.000Z\n\n> x',
      ),
    ];
    for (final (name, snapshot, note, expected) in cases) {
      test(name, () {
        expect(snapshot.body(note), expected);
        final tags = [snapshot.tag];
        final read = readForward(tags, expected)!;
        expect(read.snapshot, snapshot);
        expect(read.note, note);
      });
    }
  });

  test('the tag carries the snapshot as JSON in desktop key order', () {
    final tag = snap('Hello', names: {}).snapshot.tag;
    expect(tag.sublist(0, 2), ['buzz:forward', '1']);
    expect(
      tag[2],
      '{"id":"$sourceId","channelId":"private-source","authorId":"$author",'
      '"authorName":"Original Author","createdAt":100,"content":"Hello",'
      '"attachmentUrls":[],"mentionLabels":[],"emoji":[]}',
    );
  });

  group('a reader ignores the tag when', () {
    final snapshot = ForwardSnapshot(
      id: sourceId,
      channelId: 'private-source',
      authorId: author,
      authorName: 'Author',
      createdAt: 100,
      content: 'Text',
    );
    String body() => snapshot.body('Note');
    final json = jsonEncode(snapshot.toJson());
    Map<String, Object?> with_(Map<String, Object?> extra) => {
      ...snapshot.toJson(),
      ...extra,
    };
    final cases = <(String, List<List<String>>, String)>[
      ('the body was changed', [snapshot.tag], 'Tampered body'),
      (
        'the version is not 1',
        [
          ['buzz:forward', '2', json],
        ],
        body(),
      ),
      ('the tag is repeated', [snapshot.tag, snapshot.tag], body()),
      (
        'the JSON is malformed',
        [
          ['buzz:forward', '1', '{'],
        ],
        body(),
      ),
      (
        'createdAt is negative',
        [
          [
            'buzz:forward',
            '1',
            jsonEncode(with_({'createdAt': -1})),
          ],
        ],
        body(),
      ),
      for (final handle in [
        7,
        {'toLowerCase': 1},
        'Not A Handle',
      ])
        (
          'the handle is $handle',
          [
            [
              'buzz:forward',
              '1',
              jsonEncode(
                with_({
                  'mentionLabels': [
                    {
                      'id': author,
                      'names': ['A'],
                      'handle': handle,
                    },
                  ],
                }),
              ),
            ],
          ],
          body(),
        ),
    ];
    for (final (name, tags, content) in cases) {
      test(name, () => expect(readForward(tags, content), isNull));
    }
  });

  test('a forward drops verification a copy claims for its labels', () {
    final snapshot = ForwardSnapshot(
      id: sourceId,
      channelId: 'source',
      authorId: author,
      authorName: 'Author',
      createdAt: 100,
      content: '@Kai Rivers',
      mentionLabels: [
        ForwardMentionLabel(id: reader, names: const ['Kai Rivers']),
      ],
      emoji: const [],
    );
    final claimed = {
      ...snapshot.toJson(),
      'mentionLabels': [
        {
          'id': reader,
          'names': ['Kai Rivers'],
          'verified': ['kai'],
        },
      ],
    };
    final read = readForward([
      ['buzz:forward', '1', jsonEncode(claimed)],
    ], snapshot.body(''))!;
    expect(read.snapshot.mentionLabels, snapshot.mentionLabels);
  });

  group('snapshotForForward', () {
    test('a workflow message is attributed to the workflow owner', () {
      final owner = 'e' * 64;
      final tags = [
        ['buzz:workflow', 'true'],
        ['p', owner, '', 'owner'],
      ];
      expect(workflowOwner(tags), owner);
      expect(
        workflowOwner([
          ['p', owner, '', 'owner'],
        ]),
        isNull,
      );
      expect(
        workflowOwner([
          ['buzz:workflow', 'true'],
        ]),
        isNull,
      );

      final snapshot = snapshotForForward(
        id: sourceId,
        channelId: 'private-source',
        authorPubkey: owner,
        authorName: 'Ops',
        createdAt: 100,
        content: 'Deploy finished',
        tags: tags,
        workflow: true,
      ).snapshot;
      expect(snapshot.authorId, owner);
      expect(jsonDecode(snapshot.tag[2]), containsPair('workflow', true));
      expect(
        snapshot.body(''),
        'Forwarded message from Workflow · owned by Ops · '
        '1970-01-01T00:01:40.000Z\n\n> Deploy finished',
      );
    });

    test('copies attachments and never copies recipients', () {
      final imeta = [
        'imeta',
        'url https://example.org/photo.png',
        'm image/png',
      ];
      final payload = snap(
        'Read **this**',
        tags: [
          ['h', 'private-source'],
          ['p', reader],
          ['mention', reader],
          imeta,
        ],
      );
      expect(
        payload.tags.where((t) => t[0] == 'p' || t[0] == 'mention'),
        isEmpty,
      );
      expect(payload.tags, contains(imeta));
      expect(payload.snapshot.attachmentUrls, [
        'https://example.org/photo.png',
      ]);
      expect(payload.tags.where((t) => t[0] == 'buzz:forward'), hasLength(1));
    });

    test('flattens a forward of a forward to the original', () {
      final first = snap('Updated').snapshot;
      final received = [first.tag];
      final again = snapshotForForward(
        id: 'e' * 64,
        channelId: 'destination',
        authorPubkey: reader,
        authorName: 'Forwarder',
        createdAt: 200,
        content: first.body('First note'),
        tags: received,
      );
      expect(again.snapshot.id, sourceId);
      expect(again.snapshot.authorId, author);
      expect(again.snapshot.content, 'Updated');
      expect(again.tags.where((t) => t[0] == 'buzz:forward'), hasLength(1));
    });

    test('keeps only the imeta a flattened forward owns', () {
      final owned = [
        'imeta',
        'url https://example.org/photo.png',
        'm image/png',
      ];
      final first = snap('x', tags: [owned]).snapshot;
      final other = [
        'imeta',
        'url https://example.org/mine.png',
        'm image/png',
      ];
      final again = snapshotForForward(
        id: 'e' * 64,
        channelId: 'third',
        authorPubkey: reader,
        authorName: 'Forwarder',
        createdAt: 200,
        content: first.body('Mine'),
        tags: [first.tag, owned, other],
      );
      expect(again.tags, contains(owned));
      expect(jsonEncode(again.tags), isNot(contains('mine.png')));
    });

    test('refuses an oversized message', () {
      expect(
        () => snap('界' * 12000),
        throwsA(
          isA<ForwardProblem>().having(
            (e) => e.message,
            'message',
            'This message is too long to forward. Copy its link instead.',
          ),
        ),
      );
    });

    test('keeps external Markdown media as text, with no imeta', () {
      const file = 'image?id=123';
      final payload = snap(
        'See diagram\n\n![diagram](https://example.org/$file)',
      );
      expect(payload.snapshot.attachmentUrls, ['https://example.org/$file']);
      expect(payload.tags.where((t) => t[0] == 'imeta'), isEmpty);
    });

    test('refuses relay media no imeta admits', () {
      expect(
        () => snap('![photo](https://relay.example/media/${'a' * 64}.png)'),
        throwsA(
          isA<ForwardProblem>().having(
            (e) => e.message,
            'message',
            contains('attachment that can’t be forwarded'),
          ),
        ),
      );
    });

    test('admits relay media through a root-relative imeta', () {
      final hash = 'a' * 64;
      final imeta = ['imeta', 'url /media/$hash.png', 'm image/png', 'x $hash'];
      final payload = snap(
        '![photo](https://relay.example/media/$hash.png)',
        tags: [imeta],
      );
      expect(payload.tags, contains(imeta));
    });

    test('carries custom emoji as emoji, not as uploads', () {
      final url = 'https://relay.example/media/${'a' * 64}.gif';
      final payload = snap(
        'Cheers :party:',
        tags: [
          ['emoji', 'party', url],
        ],
      );
      expect(payload.tags, contains(equals(['emoji', 'party', url])));
      expect(payload.tags.where((t) => t[0] == 'imeta'), isEmpty);
      expect(
        () => snap(
          '![x]($url) :party:',
          tags: [
            ['emoji', 'party', url],
          ],
        ),
        throwsA(isA<ForwardProblem>()),
      );
    });

    test('freezes names for a mention and omits automatic recipients', () {
      final payload = snap(
        'Hello @Visible',
        names: {reader: 'Visible'},
        tags: [
          ['p', hidden],
          ['p', reader],
        ],
      );
      expect(payload.snapshot.mentionLabels, [
        ForwardMentionLabel(id: reader, names: const ['Visible']),
      ]);
      expect(jsonEncode(payload.tags), isNot(contains(hidden)));
    });

    test('strips a key qualifier from the shown name', () {
      final payload = snap('@A*B* ($reader) hi', names: {reader: 'A*B*'});
      expect(payload.snapshot.mentionLabels, [
        ForwardMentionLabel(id: reader, names: const ['A*B*']),
      ]);
    });

    for (final (name, body, visible) in <(String, String, bool)>[
      ('comment', '<!-- @Secret -->', false),
      ('definition title', '[ref]: https://example.org "@Secret"', false),
      ('inline code', '`@Secret`', false),
      ('fenced code', '```text\n@Secret\n```', false),
      ('link text', '[@Secret](https://example.org)', false),
      ('link URL', '[link](https://example.org/@Secret)', false),
      ('reference link', '[@Secret][ref]\n\n[ref]: https://example.org', false),
      ('bare URL', 'https://example.org/@Secret', false),
      ('visible prose', 'Hello @Secret', true),
      ('visible emphasis', '**@Secret**', true),
    ]) {
      test('copies only rendered bindings: $name', () {
        final labels = [
          ForwardMentionLabel(id: reader, names: const ['Visible']),
          ForwardMentionLabel(id: hidden, names: const ['Secret']),
        ];
        final expected = visible ? labels : labels.sublist(0, 1);
        final first = snap(
          'Hello @Visible\n\n$body',
          names: {reader: 'Visible', hidden: 'Secret'},
        );
        expect(first.snapshot.mentionLabels, expected);
        // An older copy can already carry the hidden binding; flattening
        // sanitizes it again without any profile.
        final legacy = ForwardSnapshot(
          id: sourceId,
          channelId: 'private-source',
          authorId: author,
          authorName: 'Author',
          createdAt: 100,
          content: first.snapshot.content,
          mentionLabels: labels,
          emoji: const [],
        );
        final second = snapshotForForward(
          id: 'e' * 64,
          channelId: 'destination',
          authorPubkey: reader,
          authorName: 'Forwarder',
          createdAt: 101,
          content: legacy.body(''),
          tags: [legacy.tag],
        );
        expect(second.snapshot.mentionLabels, expected);
        expect(
          second.tags.where((t) => t[0] == 'p' || t[0] == 'mention'),
          isEmpty,
        );
      });
    }

    test('keeps a verified handle through a second forward', () {
      final first = ForwardSnapshot(
        id: sourceId,
        channelId: 'source',
        authorId: author,
        authorName: 'Author',
        createdAt: 100,
        content: '@asmith, and @asmith ($hidden)',
        mentionLabels: [
          ForwardMentionLabel(
            id: reader,
            names: const ['asmith'],
            handle: 'asmith',
          ),
          ForwardMentionLabel(id: hidden, names: const ['asmith']),
        ],
        emoji: const [],
      );
      final second = snapshotForForward(
        id: 'e' * 64,
        channelId: 'third',
        authorPubkey: reader,
        authorName: 'Forwarder',
        createdAt: 101,
        content: first.body(''),
        tags: [first.tag],
      );
      expect(second.snapshot.mentionLabels, first.mentionLabels);
    });
  });

  group('composeForward', () {
    final payload = snap('Read **this**');
    final quote = payload.snapshot.quote;

    test('writes a plain note literally', () {
      final event = composeForward(payload, '  Please read. (soon)  ');
      expect(event.content, 'Please read\\. \\(soon\\)\n\n$quote');
      expect(event.tags, payload.tags);
    });

    test('writes a note with mentions as Markdown', () {
      final event = composeForward(
        payload,
        'Hi @Visible, **see this**',
        noteTags: [
          ['mention', reader],
        ],
        hasMentions: true,
      );
      expect(event.content, 'Hi @Visible, **see this**\n\n$quote');
      expect(event.tags, contains(equals(['mention', reader])));
    });

    test('sends just the quote for an empty note', () {
      expect(composeForward(payload, '   ').content, quote);
    });

    test('keeps note emoji the snapshot lacks', () {
      final withEmoji = snap(
        ':party:',
        tags: [
          ['emoji', 'party', 'https://example.org/p.png'],
        ],
      );
      final event = composeForward(
        withEmoji,
        ':wave:',
        noteTags: [
          ['emoji', 'party', 'https://example.org/p.png'],
          ['emoji', 'wave', 'https://example.org/w.png'],
          ['imeta', 'url https://example.org/x.png'],
        ],
      );
      expect(event.tags.where((t) => t[0] == 'emoji').map((t) => t[1]), [
        'party',
        'wave',
      ]);
      expect(event.tags.where((t) => t[0] == 'imeta'), isEmpty);
    });

    test('refuses a note that makes the event too big', () {
      final big = snap('x' * 14500);
      expect(
        () => composeForward(big, 'y' * 4000),
        throwsA(isA<ForwardProblem>()),
      );
    });
  });
}
