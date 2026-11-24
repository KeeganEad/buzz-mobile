import 'package:buzz/features/channels/message_content/preview_text.dart';
import 'package:buzz/features/channels/message_media.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:flutter_test/flutter_test.dart';

const _alice =
    'a11ce00000000000000000000000000000000000000000000000000000000000';

const _channelId = '0b5e2c3a-1d4f-4a6b-9c8d-7e6f5a4b3c2d';
const _channelLink = 'buzz://channel/$_channelId';

List<PreviewPiece> _pieces(
  String content, {
  int maxLines = 2,
  Map<String, Set<String>> mentionBindings = const {},
  Map<String, String> mentionNames = const {},
  Map<String, String> mentionLabels = const {},
  Map<String, String> customEmoji = const {},
  Map<String, String> channelNames = const {},
}) => messagePreviewPieces(
  content,
  maxLines: maxLines,
  mentionBindings: mentionBindings,
  mentionNames: mentionNames,
  mentionLabels: mentionLabels,
  customEmoji: customEmoji,
  channelNames: channelNames,
);

String _text(String content, {int maxLines = 2}) => [
  for (final piece in _pieces(content, maxLines: maxLines))
    if (piece is PreviewText) piece.text else '<$piece>',
].join();

void main() {
  group('markup', () {
    for (final (name, source, expected) in [
      ('plain text', 'hello world', 'hello world'),
      ('heading', '## Release notes', 'Release notes'),
      ('block quote', '> > quoted', 'quoted'),
      ('bullet', '- item', 'item'),
      ('task', '- [x] done', 'done'),
      ('ordered item', '12. twelfth', 'twelfth'),
      ('bold', 'a **bold** word', 'a bold word'),
      ('italic', 'an *italic* and _under_ word', 'an italic and under word'),
      ('strike', '~~gone~~ now', 'gone now'),
      ('snake_case', 'call my_func_name now', 'call my_func_name now'),
      ('lone asterisk', '2 * 3 = 6', '2 * 3 = 6'),
      ('inline code', 'run `**not bold**` here', 'run **not bold** here'),
      ('unpaired backtick', 'a ` b **c**', 'a ` b c'),
      ('double-backtick code', 'x ``**a** `b` @c`` y', 'x **a** `b` @c y'),
      ('unmatched backtick run', 'a `` b `c` **d**', 'a `` b c d'),
      ('padded code span', '`` `x` ``', '`x`'),
      (
        'encoded label brackets',
        '[report &#91;Q4&#93;](https://x.y)',
        'report [Q4]',
      ),
      ('link', 'see [the docs](https://example.com)', 'see the docs'),
      ('bare link label', '[https://x.y](https://x.y)', 'https://x.y'),
      ('rule', 'above\n---\nbelow', 'above\nbelow'),
      ('table', '| a | b |\n|---|:-:|\n| 1 | 2 |', 'a  b\n1  2'),
      ('blank lines', 'one\n\n\ntwo', 'one\ntwo'),
      ('underline', 'an <u>important</u> note', 'an important note'),
      ('escaped emphasis', r'\*literal\* and \_x\_', '*literal* and _x_'),
      ('escaped backslash', r'a \\ b', r'a \ b'),
      ('escaped link opener', r'\[docs](https://x)', '[docs](https://x)'),
      ('escaped backticks', r'\`literal\` and `code`', '`literal` and code'),
    ]) {
      test(name, () => expect(_text(source), expected));
    }

    test('keeps fenced code literally without its fences', () {
      expect(_text('```dart\n**x** @y\n```\nafter'), '**x** @y\nafter');
    });

    test('a fence closes only at a bare fence line', () {
      expect(_text('```\n```not a close\n```\nafter'), '```not a close\nafter');
    });

    test('tilde and quoted fences keep their code literal too', () {
      expect(_text('~~~\n**x**\n~~~\nafter'), '**x**\nafter');
      expect(_text('> ```\n> **x**\n> ```\nafter'), '**x**\nafter');
      expect(_text('```\n> **x**\n```'), '> **x**');
      // A quoted closer doesn't end an unquoted fence.
      expect(_text('```\n> ```\n**x**\n```'), '> ```\n**x**');
      // A quoted fence ends with its blockquote, at a blank line.
      expect(_text('> ```\n> code\n**after**'), 'code\n**after**');
      expect(_text('> ```\n> code\n\n**after**'), 'code\nafter');
      // A quoted fence closes at a closer with or without the marker.
      expect(_text('> ```\ncode\n```\n**after**'), 'code\nafter');
      expect(_text('> ```\nx\n> ```\n> **y**'), 'x\ny');
      // A fence opened inside a blockquote is quoted without its own marker.
      expect(_text('> x\n~~~\n\n**after**'), 'x\nafter');
    });
  });

  group('line limit', () {
    test('the source prefix ends with the last line the preview reads', () {
      const content = '# a\n\n```\ncode\n```\nb\nc\nd\ne';
      expect(
        messagePreviewSource(content, maxLines: 2),
        '# a\n\n```\ncode\n```\nb',
      );
      expect(_text(messagePreviewSource(content, maxLines: 2)), 'a\ncode\n…');
    });

    test('the source prefix of a short message is the message', () {
      expect(messagePreviewSource('one\ntwo', maxLines: 2), 'one\ntwo');
      expect(messagePreviewSource('', maxLines: 2), '');
    });

    test('reads only maxLines + 1 kept lines', () {
      final content = List.generate(1000, (i) => 'line $i').join('\n');
      expect(_text(content), 'line 0\nline 1\n…');
    });

    test('dropped lines do not count', () {
      expect(_text('# a\n\n---\n- b\nc\nd'), 'a\nb\n…');
    });

    test('stops reading after a long run of lines that do not render', () {
      final content = '\n' * 1000000 + 'late';
      expect(_text(content), '');
      expect(
        messagePreviewSource(content, maxLines: 2).length,
        lessThan(20000),
      );
    });

    test('caps a very long line, and reads only its start', () {
      expect(_text('x' * 5000).length, 2000);
      expect(
        messagePreviewSource('x' * 128000, maxLines: 2).length,
        lessThanOrEqualTo(4000),
      );
    });
  });

  group('tokens', () {
    test('a bound mention becomes a chip with its display name', () {
      expect(
        _pieces(
          'hi @alice!',
          mentionBindings: {
            'alice': {_alice},
          },
          mentionNames: {_alice: 'Alice Smith'},
        ),
        [
          const PreviewText('hi '),
          const PreviewMention(
            pubkey: _alice,
            label: 'Alice Smith',
            semanticsLabel: 'Alice Smith',
          ),
          const PreviewText('!'),
        ],
      );
    });

    test('a bound mention keeps its chip before a suffix', () {
      expect(
        _pieces(
          "@alice's idea",
          mentionBindings: {
            'alice': {_alice},
          },
          mentionNames: {_alice: 'Alice'},
        ),
        [
          const PreviewMention(
            pubkey: _alice,
            label: 'Alice',
            semanticsLabel: 'Alice',
          ),
          const PreviewText("'s idea"),
        ],
      );
    });

    test('an ambiguous mention stays text', () {
      expect(
        _pieces(
          'hi @sam',
          mentionBindings: {
            'sam': {'a', 'b'},
          },
        ),
        [const PreviewText('hi @sam')],
      );
    });

    test('a mention inside emphasis or a link label is still a chip', () {
      final pieces = _pieces(
        '**@alice** [@alice](https://x.y)',
        mentionBindings: {
          'alice': {_alice},
        },
      );
      expect(pieces.whereType<PreviewMention>(), hasLength(2));
    });

    test('an escaped mention stays text', () {
      expect(
        _pieces(
          r'hi \@alice',
          mentionBindings: {
            'alice': {_alice},
          },
        ),
        [const PreviewText('hi @alice')],
      );
    });

    test('a mention in inline code stays text', () {
      expect(
        _pieces(
          '`@alice`',
          mentionBindings: {
            'alice': {_alice},
          },
        ),
        [const PreviewText('@alice')],
      );
    });

    test('the hidden overflow line builds no emoji', () {
      expect(
        _pieces(
          'one\n:wave:',
          maxLines: 1,
          customEmoji: {'wave': 'https://e/wave.png'},
        ).whereType<PreviewEmoji>(),
        isEmpty,
      );
    });

    test('known custom emoji become images, unknown stay text', () {
      expect(
        _pieces(
          ':nope:wave: :Wave:',
          customEmoji: {'wave': 'https://e/wave.png'},
        ),
        [
          const PreviewText(':nope'),
          const PreviewEmoji(shortcode: 'wave', url: 'https://e/wave.png'),
          const PreviewText(' '),
          const PreviewEmoji(shortcode: 'wave', url: 'https://e/wave.png'),
        ],
      );
    });

    test('channel tokens become chips, but not inside words or URLs', () {
      expect(
        _pieces(
          'see #general, a#b and x.y/#z',
          channelNames: {'general': 'c1'},
        ),
        [
          const PreviewText('see '),
          const PreviewChannel('general'),
          const PreviewText(', a#b and x.y/#z'),
        ],
      );
    });

    test('only known channels become chips', () {
      expect(
        _pieces(
          'took over #8700, see #general and #8774\'s #gen',
          channelNames: {'general': 'c1'},
        ),
        [
          const PreviewText('took over #8700, see '),
          const PreviewChannel('general'),
          const PreviewText(" and #8774's #gen"),
        ],
      );
      // A known prefix doesn't claim a longer unknown name; the longest known
      // name wins when both are known.
      expect(_pieces('#eng-ios', channelNames: {'eng': 'c1'}), [
        const PreviewText('#eng-ios'),
      ]);
      expect(
        _pieces('#eng-ios', channelNames: {'eng': 'c1', 'eng-ios': 'c2'}),
        [const PreviewChannel('eng-ios')],
      );
      expect(_pieces('see #8700 in #general'), [
        const PreviewText('see #8700 in #general'),
      ]);
    });

    test('channel tokens end at punctuation that follows a word', () {
      for (final (before, after) in [
        ('', "'s plan"),
        ('', '\u2019s plan'),
        ('"', '"'),
        ('\u201C', '\u201D'),
        ('\u2018', '\u2019'),
        ('\u00AB', '\u00BB'),
        ('', '\u2026'),
        ('', '\u2014next'),
        ('', '\u2013next'),
      ]) {
        expect(
          _pieces('see $before#general$after', channelNames: {'general': 'c1'}),
          [
            PreviewText('see $before'),
            const PreviewChannel('general'),
            PreviewText(after),
          ],
          reason: '$before#general$after',
        );
      }
    });

    test('a buzz channel link becomes a chip with the channel name', () {
      expect(
        _pieces(
          '[$_channelLink]($_channelLink)',
          channelNames: {'general': _channelId},
        ),
        [const PreviewChannel('general')],
      );
    });

    test(
      'canonical message links retain their destination for the preview label',
      () {
        final message = 'buzz://message?channel=$_channelId&id=${'ab' * 32}';
        const repo = 'buzz://repo?owner=$_alice&d=buzz';
        expect(
          _pieces(
            '[**$message**]($message) [$repo]($repo) [named]($message)',
            channelNames: {'general': _channelId},
          ),
          [
            isA<PreviewMessageLink>().having(
              (p) => p.link.messageId,
              'message ID',
              'ab' * 32,
            ),
            const PreviewText(' buzz named'),
          ],
        );
      },
    );

    test('links stay links when asked, with their emphasis', () {
      final message = 'buzz://message?channel=$_channelId&id=${'ab' * 32}';
      expect(
        messagePreviewPieces(
          '[**docs**](https://x.y/docs) [https://x.y/a_b_c](https://x.y/a_b_c) '
          '[$message]($message) [Team](buzz://channel/$_channelId) '
          '[Diagram](https://x.y/d.png) ![](https://x.y/a.png) '
          '**escalate** in _quiet ~~hours~~_',
          maxLines: 2,
          links: true,
        ),
        [
          const PreviewLink('docs', 'https://x.y/docs'),
          const PreviewText(' '),
          const PreviewLink('https://x.y/a_b_c', 'https://x.y/a_b_c'),
          const PreviewText(' '),
          PreviewLink(
            message,
            message,
            MessageDeepLink(channelId: _channelId, messageId: 'ab' * 32),
          ),
          const PreviewText(' '),
          const PreviewLink('Team', 'buzz://channel/$_channelId'),
          const PreviewText(' '),
          const PreviewLink('Diagram', 'https://x.y/d.png'),
          const PreviewText(' '),
          const PreviewMedia(MessageMediaKind.image),
          const PreviewText(' '),
          const PreviewText('escalate', PreviewEmphasis.bold),
          const PreviewText(' in '),
          const PreviewText('quiet hours', PreviewEmphasis.italic),
        ],
      );
    });

    test('emphasis around a link keeps its style', () {
      expect(
        messagePreviewPieces(
          '**See [docs](https://x.y/docs) for help**',
          maxLines: 2,
          links: true,
        ),
        [
          const PreviewText('See ', PreviewEmphasis.bold),
          const PreviewLink(
            'docs',
            'https://x.y/docs',
            null,
            PreviewEmphasis.bold,
          ),
          const PreviewText(' for help', PreviewEmphasis.bold),
        ],
      );
    });

    test('a struck-out link keeps its strike', () {
      expect(
        messagePreviewPieces(
          '~~[Old runbook](https://x.y/old)~~',
          maxLines: 2,
          links: true,
        ),
        [
          const PreviewLink(
            'Old runbook',
            'https://x.y/old',
            null,
            PreviewEmphasis.strikethrough,
          ),
        ],
      );
    });

    test('delimiters inside a link do not start emphasis', () {
      expect(
        messagePreviewPieces(
          '[Search](https://x.y/?q=*) *today*',
          maxLines: 2,
          links: true,
        ),
        [
          const PreviewLink('Search', 'https://x.y/?q=*'),
          const PreviewText(' '),
          const PreviewText('today', PreviewEmphasis.italic),
        ],
      );
    });

    test('only links the thread view can open become links', () {
      final pieces = messagePreviewPieces(
        '[add](buzz://add-community?relay=wss%3A%2F%2Fcommunity.example.org&name=Community) '
        '[repo](buzz://repo?owner=${'ab' * 32}&d=app) '
        '[bad](buzz://channel/%FF)',
        maxLines: 2,
        links: true,
      );
      expect(pieces.whereType<PreviewLink>(), isEmpty);
    });

    test('a link with no tap keeps its destination', () {
      const add =
          'buzz://add-community?relay=wss%3A%2F%2Fcommunity.example.org&name=Community';
      for (final (link, shown) in [
        ('[email us](mailto:team@x.com)', 'email us (mailto:team@x.com)'),
        ('[call](tel:+15551234567)', 'call (tel:+15551234567)'),
        ('[site](example.com)', 'site (example.com)'),
        ('[add]($add)', 'add ($add)'),
        ('[bad](buzz://channel/%FF)', 'bad (buzz://channel/%FF)'),
      ]) {
        expect(messagePreviewPieces(link, maxLines: 2, links: true), [
          PreviewText(shown),
        ], reason: link);
        expect(messagePreviewPieces(link, maxLines: 2), [
          PreviewText(shown.substring(0, shown.indexOf(' ('))),
        ], reason: link);
      }

      for (final repo in [
        'buzz://repo?owner=${'ab' * 32}&d=app',
        'buzz://repo?owner=${'ab' * 32}&d=app-__docs__',
      ]) {
        expect(
          messagePreviewPieces('[$repo]($repo)', maxLines: 2, links: true),
          [PreviewText(repo)],
          reason: repo,
        );
      }
    });

    test('escaped label text stays literal', () {
      expect(
        messagePreviewPieces(
          r'[a\_b \*c\*](https://x.y)',
          maxLines: 2,
          links: true,
        ),
        [const PreviewLink('a_b *c*', 'https://x.y')],
      );
    });

    test('media links become their kind', () {
      expect(_pieces('look ![](https://x.y/a.png) [clip](https://x.y/b.mp4)'), [
        const PreviewText('look '),
        const PreviewMedia(MessageMediaKind.image),
        const PreviewText(' '),
        const PreviewMedia(MessageMediaKind.video),
      ]);
    });

    test('media with no metadata or extension is the kind its label names', () {
      const url = 'https://x.y/media/abc';
      for (final (link, kind) in [
        ('![video]($url)', MessageMediaKind.video),
        ('![Clip.MOV]($url)', MessageMediaKind.video),
        ('![audio]($url)', MessageMediaKind.audio),
        ('![image]($url)', MessageMediaKind.image),
        ('![]($url)', MessageMediaKind.image),
        ('[voice-note-17.mp4]($url)', MessageMediaKind.audio),
      ]) {
        expect(_pieces(link), [PreviewMedia(kind)], reason: link);
      }
      expect(_pieces('[report.pdf]($url)'), [const PreviewText('report.pdf')]);
      // The extension still decides when the URL has one.
      expect(_pieces('![video](https://x.y/a.png)'), [
        const PreviewMedia(MessageMediaKind.image),
      ]);
    });
  });

  group('previewCutNear', () {
    test('cuts at the last whitespace, or hard without one', () {
      expect(previewCutNear('ab ' * 300, 600), 599);
      expect(previewCutNear('a' * 700, 600), 600);
    });

    test('keeps a Markdown link the cut would split whole', () {
      final link = '[docs](https://example.org/${'a' * 700})';
      expect(previewCutNear('see $link after', 600), 4 + link.length);
      final spaced = '[read the docs](https://example.org/d)';
      final source = '${'x' * 580}$spaced${'z' * 100}';
      expect(previewCutNear(source, 600), 580 + spaced.length);
    });

    test('moves before a split link that ends past 1200', () {
      final source = 'see [docs](https://example.org/${'a' * 1200}) after';
      expect(previewCutNear(source, 600), 4);
    });

    test('keeps a bare link the cut would split whole, up to 1200', () {
      final url = 'https://example.org/${'a' * 700}';
      expect(previewCutNear('see $url after', 600), 4 + url.length);
      final long = '${'x' * 590}https://example.org/${'a' * 700}';
      expect(previewCutNear(long, 600), 590);
    });

    test('reads a bracket inside a bare link as part of it', () {
      final url = 'https://example.org/?filter=[${'a' * 700}]';
      expect(previewCutNear('$url after', 600), url.length);
      // A bare-looking destination or label inside a link is no bare link.
      final long = '[b](https://example.org/${'a' * 1300})';
      expect(previewCutNear('[docs](https://example.org)$long', 600), 27);
      const label = '[https://example.org](https://example.org)';
      expect(previewCutNear('$label$long', 600), label.length);
    });

    test('never splits a surrogate pair', () {
      expect(previewCutNear('${'a' * 599}😀${'b' * 10}', 600), 599);
    });
  });

  test('an identity link previews the name its key resolves to', () {
    final link = '[@Prev\\.ious](nostr:${fullNpub(_alice)})';
    expect(_pieces('hi $link', mentionLabels: const {_alice: 'Current'}), [
      const PreviewText('hi '),
      const PreviewMention(
        pubkey: _alice,
        label: 'Current',
        semanticsLabel: 'Current',
      ),
    ]);
    // Unknown here (a nameless agent's compact npub is no name): the label
    // written into the link, escapes removed.
    expect(
      _pieces('hi $link'),
      _pieces('hi $link', mentionNames: {_alice: shortPubkey(_alice)}),
    );
    expect(_pieces('hi $link'), [
      const PreviewText('hi '),
      const PreviewMention(
        pubkey: _alice,
        label: 'Prev.ious',
        semanticsLabel: 'Prev.ious',
      ),
    ]);
  });

  test('a preview loads only the identity links it draws', () {
    final link = '[@Alice](nostr:${fullNpub(_alice)})';
    expect(messagePreviewIdentityKeys('hi $link', maxLines: 2), {_alice});
    // The last drawn line loads; the overflow line read past it doesn't.
    expect(messagePreviewIdentityKeys('one\n$link', maxLines: 2), {_alice});
    expect(messagePreviewIdentityKeys('one\ntwo\n$link', maxLines: 2), isEmpty);
    // A label with brackets draws a pill once normalized, so it loads too.
    expect(
      messagePreviewIdentityKeys(
        'hi [@Pat [QA]](nostr:${fullNpub(_alice)})',
        maxLines: 2,
      ),
      {_alice},
    );
    for (final content in [
      'hi `$link`',
      '```\n$link\n```',
      '~~~\n$link\n~~~',
      '> ```\n> $link\n> ```',
      '```\n> ```\n$link\n```',
      'one\ntwo\nthree\nfour\n$link',
      'plain',
    ]) {
      expect(
        messagePreviewIdentityKeys(content, maxLines: 2),
        isEmpty,
        reason: content,
      );
    }
  });

  test('a real name equal to a compact npub still names the link', () {
    final link = '[@Prev](nostr:${fullNpub(_alice)})';
    final name = shortPubkey(_alice);
    expect(
      _pieces('hi $link', mentionLabels: {_alice: name}).last,
      PreviewMention(pubkey: _alice, label: name, semanticsLabel: name),
    );
  });
}
