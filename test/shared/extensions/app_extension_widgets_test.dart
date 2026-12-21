import 'package:buzz/shared/extensions/app_extension_host.dart';
import 'package:buzz/shared/extensions/app_extension_widgets.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz/shared/identity_names/identity_names.dart';
import 'package:buzz/shared/identity_names/identity_names_provider.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/widgets/avatar_image.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:buzz_extension_api/testing.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../helpers/widget_helpers.dart';

const _member =
    'aa'
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _agent =
    'bb'
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _unnamed =
    'cc'
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

void main() {
  testWidgets('lent widgets name people as the app does and render plain '
      'Markdown', (tester) async {
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          userCacheProvider.overrideWith(_Profiles.new),
          // The member calls themself "CEO", which the verified directory
          // corrects; the agent has only a directory entry.
          identityNameSourcesProvider.overrideWithValue(
            IdentityNameSources(
              profiles: _profiles,
              verifiedNames: const {_member: 'Riley Verified'},
              agentPubkeys: const {_agent},
              agentDisplayNames: const {_agent: 'Scout'},
            ),
          ),
          knownAgentPubkeysProvider.overrideWithValue(const {_agent}),
          agentDirectoryPicturesProvider.overrideWithValue(const {
            _agent: 'https://example.com/scout.png',
          }),
        ],
        child: Column(
          children: [
            const AppExtensionWidgets().displayName(_member),
            const AppExtensionWidgets().displayName(_agent.toUpperCase()),
            const AppExtensionWidgets().avatar(_agent),
            const AppExtensionWidgets().avatar(_member),
            const AppExtensionWidgets().avatar(_unnamed),
            const AppExtensionWidgets().markdown(
              '**Hello** [@CEO](nostr:npub1example) and [a site](https://example.com) '
              '[no host](https:///nowhere) '
              '![a picture](https://example.com/picture.png)',
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Riley Verified'), findsOneWidget);
    expect(find.text('CEO'), findsNothing);
    expect(find.text('Scout'), findsOneWidget);
    expect(
      tester.widget<AvatarImage>(find.byType(AvatarImage).first).imageUrl,
      'https://example.com/scout.png',
    );
    // Without a picture, a named identity shows its name's initial and an
    // unnamed one its key's, not the "N" of its compact npub, at any text
    // scale.
    for (final initial in ['R', 'C']) {
      expect(
        tester.widget<Text>(find.text(initial)).textScaler,
        TextScaler.noScaling,
      );
    }
    expect(find.text('N'), findsNothing);

    // An identity link is only its label, in the body text's own style, so
    // it can't pass for a resolved identity; a web link is still a link.
    final body = tester
        .widget<RichText>(
          find.byWidgetPredicate(
            (widget) =>
                widget is RichText &&
                widget.text.toPlainText().contains('@CEO'),
          ),
        )
        .text;
    TextStyle? styleOf(String text) {
      TextStyle? found;
      body.visitChildren((span) {
        if (span is TextSpan && span.text == text) found = span.style;
        return found == null;
      });
      return found;
    }

    final context = tester.element(find.text('Scout'));
    expect(styleOf('@CEO')?.color, Theme.of(context).colorScheme.onSurface);
    expect(styleOf('no host')?.color, Theme.of(context).colorScheme.onSurface);
    expect(
      styleOf('a site')?.color,
      isNot(Theme.of(context).colorScheme.onSurface),
    );
    // A picture is its address, never fetched.
    expect(find.text('https://example.com/picture.png'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(GptMarkdown),
        matching: find.byType(Image),
      ),
      findsNothing,
    );
  });

  testWidgets('a lent name only a background read cached is preloaded, so '
      'its verified name is tracked', (tester) async {
    final cache = _SeenProfiles();
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          userCacheProvider.overrideWith(() => cache),
          identityNameSourcesProvider.overrideWithValue(
            IdentityNameSources(profiles: _profiles),
          ),
        ],
        child: const AppExtensionWidgets().displayName(_member),
      ),
    );
    await tester.pumpAndSettle();
    expect(cache.preloaded, contains(_member));
  });

  test('a repeated destination is reported and left out', () {
    final reported = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = previous);
    final container = ProviderContainer(
      overrides: [
        extensionHostProvider.overrideWithValue(FakeExtensionHost()),
        buzzExtensionsProvider.overrideWithValue(const [_TwinExtension()]),
      ],
    );
    addTearDown(container.dispose);

    final destinations = container.read(extensionDestinationsProvider);

    expect(destinations.map((hosted) => hosted.destination.label), ['First']);
    expect(
      reported.single.exception.toString(),
      contains('extension-destination-example.twins-home'),
    );
  });

  testWidgets('the fake host lets an extension test drive it', (tester) async {
    const alice = ExtensionIdentity(pubkey: _member, relayUrl: 'wss://a.test');
    final host = FakeExtensionHost(identity: alice);
    final events = <String>[];
    var stored = 0;
    var ended = false;
    host
        .subscribe(const [
          ExtensionFilter(kinds: [1]),
        ], onStoredEventsDelivered: () => stored = events.length)
        .listen(
          (event) => events.add(event.content),
          onDone: () => ended = true,
        );
    final subscription = host.subscriptions.single;
    expect(subscription.filters.single.kinds, [1]);
    expect(subscription.verified, isFalse);
    host.subscribe(const [
      ExtensionFilter(kinds: [1]),
    ], verified: true);
    expect(host.subscriptions.last.verified, isTrue);
    host.subscriptions.last.close();
    subscription
      ..add(_event('stored'))
      ..storedEventsDelivered()
      ..add(_event('live'));
    await tester.pump();
    expect(events, ['stored', 'live']);
    expect(stored, 1);

    final published = await host.publish(
      const ExtensionUnsignedEvent(kind: 1, tags: [], content: 'hi'),
    );
    expect(published.pubkey, _member);
    expect(host.published.single.content, 'hi');
    host.failNextPublish(const ExtensionPublishRejected('blocked'));
    await expectLater(
      host.publish(
        const ExtensionUnsignedEvent(kind: 1, tags: [], content: 'again'),
      ),
      throwsA(isA<ExtensionPublishRejected>()),
    );

    // Signing out ends open subscriptions and is heard on identityChanges.
    final identities = <ExtensionIdentity?>[];
    host.identityChanges.listen(identities.add);
    host.identity = null;
    await tester.pump();
    expect(ended, isTrue);
    expect(subscription.isClosed, isTrue);
    expect(host.subscriptions, isEmpty);
    expect(identities, [null]);
    await expectLater(
      host.subscribe(const [
        ExtensionFilter(kinds: [1]),
      ]),
      emitsError(isA<StateError>()),
    );
  });
}

ExtensionEvent _event(String content) => ExtensionEvent(
  id: content.padLeft(64, '0'),
  pubkey: _agent,
  kind: 1,
  createdAt: 0,
  tags: const [],
  content: content,
  sig: '',
);

const _profiles = {_member: UserProfile(pubkey: _member, displayName: 'CEO')};

class _Profiles extends UserCacheNotifier {
  @override
  Map<String, UserProfile> build() => _profiles;

  @override
  UserProfile? get(String pubkey) => _profiles[pubkey];

  @override
  Future<bool> preload(List<String> pubkeys) async => true;
}

/// Profiles only a background read cached: preloads are recorded.
class _SeenProfiles extends _Profiles {
  final preloaded = <String>{};

  @override
  bool needsSeenTracking(String pubkey) => !preloaded.contains(pubkey);

  @override
  Future<bool> preload(List<String> pubkeys) async {
    preloaded.addAll(pubkeys);
    return true;
  }
}

/// An extension that lists the same destination twice.
final class _TwinExtension extends BuzzExtension {
  const _TwinExtension();

  @override
  String get id => 'example.twins';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    for (final label in ['First', 'Second'])
      ExtensionDestination(
        id: 'home',
        label: label,
        icon: Icons.home_outlined,
        builder: (_) => Text(label),
      ),
  ];
}
