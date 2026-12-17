import 'package:buzz/shared/extensions/app_extension_host.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz/shared/extensions/quiet_agent_scopes.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:buzz_extension_api/testing.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _channel = '11111111-1111-4111-8111-111111111111';
final _root = 'a' * 64;
const _me = ExtensionIdentity(pubkey: 'me', relayUrl: 'wss://relay.example');
const _other = ExtensionIdentity(
  pubkey: 'other',
  relayUrl: 'wss://relay.example',
);

void main() {
  test('scopes keep channels and well-formed thread roots only', () {
    final scopes = QuietAgentScopes.of([
      const QuietAgentConversation.channel(''),
      QuietAgentConversation.thread(_channel, _root),
      QuietAgentConversation.thread('other', 'A' * 64),
      const QuietAgentConversation.thread('other', 'not-a-root'),
    ]);
    expect(scopes.names(_channel), isTrue);
    expect(scopes.names('other'), isFalse);
    expect(scopes.covers(_channel, _root), isTrue);
    expect(scopes.covers(_channel, 'b' * 64), isFalse);
    expect(QuietAgentScopes.of(const []), same(QuietAgentScopes.none));
    expect(
      QuietAgentScopes.of([QuietAgentConversation.thread(_channel, _root)]),
      scopes,
    );
  });

  test('values for another identity, and extensions that throw, name '
      'nothing; the others still apply and each is asked once', () {
    final errors = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = errors.add;
    addTearDown(() => FlutterError.onError = previous);

    final good = _Extension('test.good');
    final throwing = _Extension('test.throwing', throws: true);
    final identity = _Identity(_me);
    final container = ProviderContainer(
      overrides: [
        buzzExtensionsProvider.overrideWithValue([throwing, good]),
        extensionHostProvider.overrideWithValue(FakeExtensionHost()),
        extensionIdentityProvider.overrideWith((ref) => identity.value),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(quietAgentScopesProvider, (_, _) {});
    addTearDown(sub.close);

    expect(sub.read(), QuietAgentScopes.none);
    expect(errors, hasLength(1));

    good.value.value = const QuietAgentConversations(
      identity: _other,
      conversations: [QuietAgentConversation.channel(_channel)],
    );
    expect(sub.read().names(_channel), isFalse);

    good.value.value = const QuietAgentConversations(
      identity: _me,
      conversations: [QuietAgentConversation.channel(_channel)],
    );
    expect(sub.read().names(_channel), isTrue);

    identity.value = _other;
    container.invalidate(extensionIdentityProvider);
    expect(sub.read().names(_channel), isFalse);
    expect(good.asked, 1);
    expect(throwing.asked, 1);
  });
}

class _Identity {
  _Identity(this.value);
  ExtensionIdentity? value;
}

final class _Extension extends BuzzExtension {
  _Extension(this.id, {this.throws = false});

  @override
  final String id;
  final bool throws;
  final value = ValueNotifier<QuietAgentConversations?>(null);
  var asked = 0;

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => const [];

  @override
  ValueListenable<QuietAgentConversations?> quietAgentConversations(
    ExtensionHost host,
  ) {
    asked++;
    if (throws) throw StateError('broken extension');
    return value;
  }
}
