import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/channel_ids_by_name_provider.dart';
import 'package:buzz/features/channels/message_content.dart';
import 'package:buzz/features/channels/message_mention_pill.dart';
import 'package:buzz/shared/custom_emoji/custom_emoji.dart';
import 'package:buzz/shared/custom_emoji/custom_emoji_provider.dart';
import 'package:buzz/shared/custom_emoji/custom_emoji_render.dart';
import 'package:buzz/shared/mentions/mention_identity_links.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/buzz_agent_icon.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _ChannelNames extends ChannelIdsByName {
  @override
  Map<String, String> build() => const {
    'general': '11111111-2222-4333-8444-555555555555',
  };
}

class _PreviewChannels extends ChannelsNotifier {
  @override
  Future<List<Channel>> build() async => [
    Channel(
      id: _dmId,
      name: 'DM',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: _alice,
      createdAt: DateTime(2026),
      memberCount: 2,
      isMember: true,
      participantPubkeys: [_alice, 'bc' * 32],
      participants: const ['Me', 'Jordan'],
    ),
  ];
}

const _dmId = '22222222-3333-4444-8555-666666666666';

const _alice =
    'a11ce00000000000000000000000000000000000000000000000000000000000';

Widget _testable(
  Widget child, {
  List<CustomEmoji> emoji = const [
    CustomEmoji(shortcode: 'wave', url: 'https://example.com/w.png'),
  ],
}) => ProviderScope(
  overrides: [
    channelIdsByNameProvider.overrideWith(_ChannelNames.new),
    channelsProvider.overrideWith(_PreviewChannels.new),
    myPubkeyProvider.overrideWithValue(_alice),
    customEmojiListProvider.overrideWithValue(emoji),
  ],
  child: MaterialApp(
    theme: AppTheme.light(),
    home: Scaffold(body: child),
  ),
);

String _plainText(WidgetTester tester) =>
    tester.widget<RichText>(find.byType(RichText).first).text.toPlainText();

void main() {
  testWidgets('renders chips and emoji in one capped paragraph', (
    tester,
  ) async {
    await tester.pumpWidget(
      _testable(
        const MessagePreview(
          content: '**Hi** @Alice :wave: see #general\nline two\nline three',
          mentionNames: {_alice: 'Alice'},
        ),
      ),
    );

    expect(find.byType(GptMarkdown), findsNothing);
    expect(find.byType(MessageMentionPill), findsOneWidget);
    expect(find.byType(CustomEmojiImage), findsOneWidget);
    expect(find.text('general'), findsOneWidget);
    final text = tester.widget<RichText>(find.byType(RichText).first);
    expect(text.maxLines, 2);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(_plainText(tester), startsWith('Hi '));
    expect(_plainText(tester), isNot(contains('**')));
  });

  testWidgets('message links show their channel inline in a passive preview', (
    tester,
  ) async {
    final url =
        'buzz://message?channel=11111111-2222-4333-8444-555555555555&id=${'ab' * 32}';
    await tester.pumpWidget(
      _testable(
        MessagePreview(
          content:
              'See $url and [the thread]($url). Or buzz://message?channel=$_dmId&id=$_alice.',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(_plainText(tester), 'See #general and the thread. Or Jordan.');
  });

  testWidgets('signed names that fold alike leave a plain mention as text', (
    tester,
  ) async {
    const sam =
        'd000000000000000000000000000000000000000000000000000000000000000';
    for (final names in [
      {sam: 'Sam', _alice: 'ſam'},
      {_alice: 'ſam', sam: 'Sam'},
    ]) {
      await tester.pumpWidget(
        _testable(
          MessagePreview(
            content: 'hi @Sam',
            mentionNames: names,
            tags: [
              for (final key in names.keys) ['p', key],
            ],
          ),
        ),
      );
      expect(find.byType(MessageMentionPill), findsNothing, reason: '$names');
      expect(_plainText(tester), 'hi @Sam');
    }
  });

  testWidgets('labels media by kind', (tester) async {
    await tester.pumpWidget(
      _testable(
        const MessagePreview(
          content: 'https://example.com/photo.jpg',
          tags: [
            ['imeta', 'url https://example.com/photo.jpg', 'm image/jpeg'],
          ],
        ),
      ),
    );

    expect(_plainText(tester), 'Image');
  });

  testWidgets('disposes every tap recognizer when a link repeats', (
    tester,
  ) async {
    final live = <Object>{};
    void track(ObjectEvent event) {
      if (event.object is! TapGestureRecognizer) return;
      if (event is ObjectCreated) live.add(event.object);
      if (event is ObjectDisposed) live.remove(event.object);
    }

    FlutterMemoryAllocations.instance.addListener(track);
    addTearDown(() => FlutterMemoryAllocations.instance.removeListener(track));
    await tester.pumpWidget(
      _testable(
        const MessagePreview(
          content: '[docs](https://example.org) [docs](https://example.org)',
          openLinks: true,
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox());

    expect(live, isEmpty);
  });

  testWidgets('a struck-out link is struck and still tappable', (tester) async {
    await tester.pumpWidget(
      _testable(
        const MessagePreview(
          content: '~~[Old runbook](https://example.org/old)~~',
          openLinks: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    TextSpan? link;
    tester.widget<RichText>(find.byType(RichText).first).text.visitChildren((
      span,
    ) {
      if (span is TextSpan && span.recognizer != null) link = span;
      return true;
    });
    expect(link?.text, 'Old runbook');
    expect(
      link?.style?.decoration,
      TextDecoration.combine([
        TextDecoration.underline,
        TextDecoration.lineThrough,
      ]),
    );
  });

  testWidgets('relay files stay readable text, web links stay tappable', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mediaGetAuthServiceProvider.overrideWithValue(
            MediaGetAuthService(
              baseUrl: 'https://relay.example.org',
              nsec: null,
            ),
          ),
        ],
        child: _testable(
          const MessagePreview(
            content:
                '[report.pdf](https://relay.example.org/media/report.pdf) '
                '[docs](https://example.org/docs)',
            openLinks: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      _plainText(tester),
      'report.pdf (https://relay.example.org/media/report.pdf) docs',
    );
    final tappable = <String?>[];
    tester.widget<RichText>(find.byType(RichText).first).text.visitChildren((
      span,
    ) {
      if (span is TextSpan && span.recognizer != null) tappable.add(span.text);
      return true;
    });
    expect(tappable, ['docs']);
  });

  testWidgets('a linked preview builds no emoji its line clip hides', (
    tester,
  ) async {
    for (final (content, shown) in [
      ('${'word ' * 40}:e0: :e1:', 0),
      (':e0: hello', 1),
      ('${'word ' * 40}:e1:', 0),
    ]) {
      await tester.pumpWidget(
        _testable(
          SizedBox(
            width: 200,
            child: MessagePreview(
              content: content,
              maxLines: 3,
              openLinks: true,
            ),
          ),
          emoji: const [
            CustomEmoji(shortcode: 'e0', url: 'https://example.com/e0.png'),
            CustomEmoji(shortcode: 'e1', url: 'https://example.com/e1.png'),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byType(CustomEmojiImage),
        findsNWidgets(shown),
        reason: content,
      );
    }
  });

  testWidgets('a linked preview parses at most 600 characters', (tester) async {
    final content = '_b ' * 2000;
    await tester.pumpWidget(
      _testable(MessagePreview(content: content, maxLines: 3, openLinks: true)),
    );
    final linked = _plainText(tester);
    expect(linked.length, lessThanOrEqualTo(601));
    expect(linked, endsWith('…'));

    await tester.pumpWidget(
      _testable(MessagePreview(content: content, maxLines: 3)),
    );
    expect(_plainText(tester).length, greaterThan(601));
  });

  testWidgets('a description with no whitespace is still capped', (
    tester,
  ) async {
    for (final content in ['[a](x' * 2000, '_b' * 2000]) {
      await tester.pumpWidget(
        _testable(
          MessagePreview(content: content, maxLines: 3, openLinks: true),
        ),
      );
      expect(
        _plainText(tester).length,
        lessThanOrEqualTo(1201),
        reason: content.substring(0, 5),
      );
    }
  });

  testWidgets('a bare link crossing the cut stays whole', (tester) async {
    final url = 'https://example.org/${'p' * 700}';
    await tester.pumpWidget(
      _testable(
        MessagePreview(content: 'See: $url', maxLines: 3, openLinks: true),
      ),
    );
    expect(_plainText(tester), 'See: $url');
  });

  testWidgets('a short label behind a long destination stays tappable', (
    tester,
  ) async {
    await tester.pumpWidget(
      _testable(
        MessagePreview(
          content:
              'See [docs](https://example.org/docs?token=${'a' * 650}) for setup',
          maxLines: 3,
          openLinks: true,
        ),
      ),
    );

    expect(_plainText(tester), 'See docs …');
    final tappable = <String?>[];
    tester.widget<RichText>(find.byType(RichText).first).text.visitChildren((
      span,
    ) {
      if (span is TextSpan && span.recognizer != null) tappable.add(span.text);
      return true;
    });
    expect(tappable, ['docs']);
  });

  testWidgets('the 600-character cut keeps links whole', (tester) async {
    await tester.pumpWidget(
      _testable(
        MessagePreview(
          content: '${'a ' * 290}https://example.org/${'p' * 200}',
          maxLines: 3,
          openLinks: true,
        ),
      ),
    );

    expect(_plainText(tester), isNot(contains('example.org')));
    expect(_plainText(tester), endsWith(' …'));
  });

  testWidgets('renders nothing for empty content', (tester) async {
    await tester.pumpWidget(_testable(const MessagePreview(content: '')));

    expect(find.byType(RichText), findsNothing);
  });

  testWidgets('a mention cut off by the ellipsis fetches no picture', (
    tester,
  ) async {
    const bob =
        'b0b0000000000000000000000000000000000000000000000000000000000000';
    final requests = <String>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          channelIdsByNameProvider.overrideWith(_ChannelNames.new),
          customEmojiListProvider.overrideWithValue(const []),
          myPubkeyProvider.overrideWithValue(_alice),
          userCacheProvider.overrideWith(_BobProfile.new),
          mediaGetAuthServiceProvider.overrideWithValue(
            MediaGetAuthService(
              baseUrl: 'https://relay.example.org',
              nsec: null,
            ),
          ),
          mediaDiskCacheProvider.overrideWithValue(null),
          mediaHttpClientProvider.overrideWithValue(
            MockClient((request) async {
              requests.add(request.url.toString());
              return http.Response('', 404);
            }),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: SizedBox(
              width: 180,
              child: MessagePreview(
                content:
                    'A long preview that wraps before the mention at the very '
                    'end of this one source line ${mentionIdentityLink('@Bob', bob)}',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(MessageMentionPill), findsOneWidget);
    expect(requests, isEmpty);
  });

  testWidgets('an agent chip is scaled once by its span', (tester) async {
    await tester.pumpWidget(
      _testable(
        const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(2)),
          child: MessagePreview(
            content: 'ask @Bot',
            mentionNames: {_alice: 'Bot'},
            agentMentionPubkeys: {_alice},
            tags: [
              ['p', _alice],
            ],
          ),
        ),
      ),
    );

    final style = tester.widget<MessageMentionPill>(
      find.byType(MessageMentionPill),
    );
    final icon = tester.widget<BuzzAgentIcon>(find.byType(BuzzAgentIcon));
    expect(icon.size, style.textStyle!.fontSize);
    expect(
      tester.getRect(find.byType(BuzzAgentIcon)).width,
      closeTo(2 * icon.size, 0.01),
    );
  });
}

class _BobProfile extends UserCacheNotifier {
  @override
  Map<String, UserProfile> build() => const {
    'b0b0000000000000000000000000000000000000000000000000000000000000':
        UserProfile(
          pubkey:
              'b0b0000000000000000000000000000000000000000000000000000000000000',
          avatarUrl: 'https://example.org/bob.png',
        ),
  };
}
