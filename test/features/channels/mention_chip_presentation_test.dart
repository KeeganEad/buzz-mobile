import 'dart:async';
import 'dart:ui' as ui;

import 'package:buzz/features/channels/message_content.dart';
import 'package:buzz/features/channels/message_mention_pill.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/widgets/avatar_image.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _personKey =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _agentKey =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

class _Profiles extends UserCacheNotifier {
  @override
  Map<String, UserProfile> build() => const {
    _personKey: UserProfile(
      pubkey: _personKey,
      avatarUrl: 'https://example.org/bob.png',
    ),
  };
}

class _TwoProfiles extends UserCacheNotifier {
  @override
  Map<String, UserProfile> build() => const {
    'bob': UserProfile(
      pubkey: 'bob',
      avatarUrl: 'https://example.org/swap-bob.png',
    ),
    'alice': UserProfile(
      pubkey: 'alice',
      avatarUrl: 'https://example.org/swap-alice.png',
    ),
  };
}

const _alice =
    'a1000000000000000000000000000000000000000000000000000000000000aa';

class _Alice extends UserCacheNotifier {
  @override
  Map<String, UserProfile> build() => const {
    _alice: UserProfile(pubkey: _alice, displayName: 'Alice'),
  };
}

void main() {
  testWidgets(
    'mentions follow identity, bubble, and appearance while staying tappable',
    (tester) async {
      final profiles = userCacheProvider.overrideWith(_Profiles.new);
      final container = ProviderContainer(
        overrides: [myPubkeyProvider.overrideWithValue(_agentKey), profiles],
      );
      addTearDown(container.dispose);
      String? tapped;
      const names = {_agentKey: 'Helper', _personKey: 'Bob Smith'};
      for (final brightness in Brightness.values) {
        for (final own in [false, true]) {
          final theme = mobileAppearanceTheme(brightness, '#c0a2f1');
          final chat = theme.extension<ChatColors>()!;
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: theme,
                home: Scaffold(
                  body: MediaQuery(
                    data: const MediaQueryData(
                      size: Size(800, 600),
                      textScaler: TextScaler.linear(2),
                    ),
                    child: AppMarkdownTheme(
                      child: SizedBox(
                        width: 320,
                        child: MessageContent(
                          content: '@Helper @Bob Smith',
                          mentionLabels: const {
                            _personKey: 'Bob Smith',
                            _agentKey: 'Bob Smith',
                          },
                          tags: const [
                            ['p', _personKey],
                            ['p', _agentKey],
                          ],
                          agentMentionPubkeys: const {_agentKey},
                          mentionNames: names,
                          bubble: true,
                          ownMessage: own,
                          onMentionTap: (key) => tapped = key,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          Color fill(String key) {
            final pill = find.byWidgetPredicate(
              (w) => w is MessageMentionPill && w.pubkey == key,
            );
            final box = tester.widget<Container>(
              find.descendant(of: pill, matching: find.byType(Container)).first,
            );
            return (box.decoration! as BoxDecoration).color!;
          }

          expect(
            fill(_agentKey),
            own ? chatCodeTint(chat.foreground, .18) : chat.outgoing,
          );
          expect(
            fill(_personKey),
            own
                ? chatCodeTint(chat.foreground, .18)
                : (brightness == Brightness.dark
                      ? Colors.white.withValues(alpha: .16)
                      : Colors.black.withValues(alpha: .10)),
          );
          final chips = find.byType(MessageMentionPill);
          expect(
            tester.widget<MessageMentionPill>(chips.first).isAgent,
            isTrue,
          );
          expect(
            tester.widget<MessageMentionPill>(chips.last).isAgent,
            isFalse,
          );
          Rect paintedChip(Finder chip) => tester.getRect(
            find
                .descendant(of: chip, matching: find.byType(DecoratedBox))
                .first,
          );
          final agentRect = paintedChip(chips.first);
          final personRect = paintedChip(chips.last);
          expect(
            agentRect.right < personRect.left ||
                agentRect.bottom < personRect.top,
            isTrue,
          );
          final portrait = tester.widget<AvatarImage>(find.byType(AvatarImage));
          expect(portrait.imageUrl, 'https://example.org/bob.png');
          expect(portrait.isAgent, isFalse);
          tapped = null;
          await tester.tap(chips.last);
          expect(tapped, _personKey);
          expect(tester.takeException(), isNull);

          // Switching identity updates already-parsed spans, without new content.
          container.updateOverrides([
            profiles,
            myPubkeyProvider.overrideWithValue(_personKey),
          ]);
          await tester.pump();
          if (!own) {
            expect(fill(_personKey), chat.outgoing);
            expect(fill(_agentKey), isNot(chat.outgoing));
          }
          container.updateOverrides([
            profiles,
            myPubkeyProvider.overrideWithValue(_agentKey),
          ]);
          await tester.pump();
        }
      }
    },
  );

  testWidgets(
    'a chip that changes identity drops the previous portrait while the next loads',
    (tester) async {
      final requests = <String>[];
      final responses = <String, Completer<http.Response>>{};
      final pubkey = ValueNotifier('bob');
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Colors.red, BlendMode.src);
      final recorded = recorder.endRecording();
      final pixel = recorded.toImageSync(1, 1);
      recorded.dispose();
      addTearDown(pixel.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            myPubkeyProvider.overrideWithValue('viewer'),
            userCacheProvider.overrideWith(_TwoProfiles.new),
            mediaGetAuthServiceProvider.overrideWithValue(
              MediaGetAuthService(
                baseUrl: 'https://relay.example.org',
                nsec: null,
              ),
            ),
            mediaDiskCacheProvider.overrideWithValue(null),
            mediaHttpClientProvider.overrideWithValue(
              MockClient((request) {
                final url = request.url.toString();
                requests.add(url);
                return responses
                    .putIfAbsent(url, Completer<http.Response>.new)
                    .future;
              }),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: ValueListenableBuilder(
                valueListenable: pubkey,
                builder: (context, key, _) => MessageMentionPill(
                  label: key,
                  pubkey: key,
                  isAgent: false,
                  candidateAvatar: 'https://example.org/old.png',
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(requests, ['https://example.org/swap-bob.png']);
      final image = tester.widget<Image>(find.byType(Image));
      image.image
          .resolve(
            createLocalImageConfiguration(tester.element(find.byType(Image))),
          )
          .completer!
          // Completes Bob's load without decoding bytes.
          // ignore: invalid_use_of_protected_member
          .setImage(ImageInfo(image: pixel.clone()));
      await tester.pump();
      final bob = tester.widget<RawImage>(find.byType(RawImage)).image;
      expect(bob, isNotNull);

      pubkey.value = 'alice';
      await tester.pump();
      expect(requests.last, 'https://example.org/swap-alice.png');
      expect(find.byType(RawImage), findsNothing);
      expect(find.text('A'), findsOneWidget);

      for (final response in responses.values) {
        if (!response.isCompleted) response.complete(http.Response('', 404));
      }
      await tester.pumpAndSettle();
      expect(find.text('A'), findsOneWidget);
      ProviderScope.containerOf(tester.element(find.byType(MessageMentionPill)))
          .read(userCacheProvider.notifier)
          .put(const UserProfile(pubkey: 'alice'));
      await tester.pump();
      expect(
        tester.widget<AvatarImage>(find.byType(AvatarImage)).imageUrl,
        isNull,
      );
      expect(find.text('A'), findsOneWidget);
    },
  );

  testWidgets(
    'a name the message tagged only as a reference draws as not notified',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final link = '[@Alice](nostr:${fullNpub(_alice)!})';
      // Each row: the message's tags, whether the view marks names it didn't
      // notify, whether it's an edit, and whether Bob's text mention and
      // Alice's identity link draw as not notified.
      final rows = <(String, List<List<String>>, bool, bool, bool, bool)>[
        (
          'reference tag only',
          [
            ['h', 'room'],
            ['mention', _personKey],
          ],
          true,
          false,
          true,
          true,
        ),
        (
          // Home cards, statuses and previews: their tags aren't the
          // original message's recipients.
          "a view that doesn't mark them",
          [
            ['h', 'room'],
            ['mention', _personKey],
          ],
          false,
          false,
          false,
          false,
        ),
        (
          // Untagged text isn't a message's, so it can't say whom it notified.
          'no tags',
          const [],
          true,
          false,
          false,
          false,
        ),
        (
          'both tagged p',
          [
            ['h', 'room'],
            ['p', _personKey],
            ['mention', _personKey],
            ['p', _alice],
          ],
          true,
          false,
          false,
          false,
        ),
        (
          // Notifications match a `p` key in any case.
          'an uppercase p key',
          [
            ['h', 'room'],
            ['mention', _personKey],
            ['p', _alice.toUpperCase()],
          ],
          true,
          false,
          true,
          false,
        ),
        (
          // Owner attribution names who owns a workflow's message; the relay
          // adds a plain `p` tag when the workflow notifies its owner.
          "a workflow's owner attribution",
          [
            ['h', 'room'],
            ['buzz:workflow', 'true'],
            ['p', _personKey, '', 'owner'],
          ],
          true,
          false,
          true,
          true,
        ),
        (
          // A forward quotes the original without its recipients.
          'a forward',
          [
            ['h', 'room'],
            ['buzz:forward', 'f' * 64],
          ],
          true,
          false,
          false,
          false,
        ),
        (
          "a thread reply's channel copy",
          [
            ['h', 'room'],
            ['mention', _personKey],
            ['buzz:sent-from-thread', 'f' * 64],
          ],
          true,
          false,
          false,
          false,
        ),
        (
          'an edit, whose tags name no one',
          [
            ['h', 'room'],
            ['e', 'f' * 64],
          ],
          true,
          true,
          false,
          false,
        ),
      ];
      final theme = mobileAppearanceTheme(Brightness.light, '#c0a2f1');
      final chat = theme.extension<ChatColors>()!;
      for (final (name, tags, marks, edited, bobQuiet, aliceQuiet) in rows) {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              // The viewer is Bob: a name of yours the message didn't notify
              // loses the self highlight.
              myPubkeyProvider.overrideWithValue(_personKey),
              userCacheProvider.overrideWith(_Alice.new),
            ],
            child: MaterialApp(
              theme: theme,
              home: Scaffold(
                body: AppMarkdownTheme(
                  child: MessageContent(
                    content: '@Bob Smith and $link',
                    tags: tags,
                    marksUnnotified: marks,
                    edited: edited,
                    mentionNames: const {
                      _personKey: 'Bob Smith',
                      _alice: 'Alice',
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        void expectPill(String label, String key, bool quiet) {
          final pill = find.byWidgetPredicate(
            (w) => w is MessageMentionPill && w.pubkey == key,
          );
          expect(pill, findsOneWidget, reason: name);
          final box = tester.widget<Container>(
            find.descendant(of: pill, matching: find.byType(Container)).first,
          );
          final fill = (box.decoration! as BoxDecoration).color!;
          final dashed = tester
              .widgetList<CustomPaint>(
                find.descendant(of: pill, matching: find.byType(CustomPaint)),
              )
              .any((paint) => paint.foregroundPainter != null);
          expect(dashed, quiet, reason: '$name: $label outline');
          expect(
            // The pill's label joins the text around it in one node.
            find.bySemanticsLabel(RegExp("$label wasn't notified")),
            quiet ? findsOneWidget : findsNothing,
            reason: name,
          );
          if (quiet) {
            expect(fill, Colors.transparent, reason: name);
            final ink = tester
                .widget<Text>(
                  find.descendant(of: pill, matching: find.text(label)),
                )
                .style!
                .color!;
            expect(
              _contrast(ink, receivedMessageSurface(Brightness.light)),
              greaterThanOrEqualTo(4.5),
              reason: '$name: $label ink',
            );
          } else if (key == _personKey) {
            expect(fill, chat.outgoing, reason: '$name: self highlight');
          }
        }

        expectPill('Bob Smith', _personKey, bobQuiet);
        expectPill('Alice', _alice, aliceQuiet);
      }
      semantics.dispose();
    },
  );

  test('a name that wasn\'t notified stays readable on every bubble', () {
    for (final brightness in Brightness.values) {
      for (final choice in chatColorChoices) {
        final theme = mobileAppearanceTheme(brightness, choice.wireValue);
        final chat = theme.extension<ChatColors>()!;
        final received = receivedMessageSurface(brightness);
        final where = '${choice.name} ${brightness.name}';
        for (final (surface, foreground, bubble) in [
          (chat.outgoing, chat.foreground, 'own'),
          (received, theme.colorScheme.onSurface, 'received'),
        ]) {
          expect(
            _contrast(quietMentionInk(foreground, surface), surface),
            greaterThanOrEqualTo(4.5),
            reason: '$where $bubble bubble',
          );
        }
        // Still muted next to a notified name on a received bubble.
        expect(
          quietMentionInk(theme.colorScheme.onSurface, received),
          isNot(theme.colorScheme.onSurface),
          reason: where,
        );
      }
    }
  });

  testWidgets('a dashed outline repaints one path it already built', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: mobileAppearanceTheme(Brightness.light, '#c0a2f1'),
          home: Scaffold(
            body: Column(
              children: [
                for (final key in ['a' * 64, 'b' * 64])
                  MessageMentionPill(
                    pubkey: key,
                    label: 'Same Width',
                    isAgent: false,
                    quiet: true,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    final painters = [
      for (final paint in tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byType(MessageMentionPill),
          matching: find.byType(CustomPaint),
        ),
      ))
        ?paint.foregroundPainter,
    ];
    expect(painters, hasLength(2));
    final size = tester.getSize(find.byType(MessageMentionPill).first);
    final canvas = _PathRecorder();
    for (final painter in [...painters, ...painters]) {
      painter.paint(canvas, size);
    }
    // One draw per paint, and every pill of this size shares its path.
    expect(canvas.paths, hasLength(4));
    expect(canvas.paths.toSet(), hasLength(1));
  });

  testWidgets('a line with a mention is as tall as a plain line', (
    tester,
  ) async {
    for (final scale in [1.0, 1.353]) {
      double height() => tester.getSize(find.byType(MessageContent)).height;
      Future<void> pump(String content) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [userCacheProvider.overrideWith(_Alice.new)],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: Scaffold(
                body: MediaQuery(
                  data: MediaQueryData(
                    size: const Size(800, 600),
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: AppMarkdownTheme(
                    child: SizedBox(
                      width: 600,
                      child: MessageContent(
                        content: content,
                        tags: const [
                          ['p', _alice],
                        ],
                        mentionNames: const {_alice: 'Alice'},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pump('Ask Alice about this.');
      final plain = height();
      await pump('Ask @Alice about this.');
      expect(find.byType(MessageMentionPill), findsOneWidget);
      expect(height(), plain, reason: 'at $scale×');
    }
  });
}

double _contrast(Color a, Color b) {
  final x = a.computeLuminance() + .05;
  final y = b.computeLuminance() + .05;
  return x > y ? x / y : y / x;
}

class _PathRecorder implements Canvas {
  final paths = <Path>[];

  @override
  void drawPath(Path path, Paint paint) => paths.add(path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
