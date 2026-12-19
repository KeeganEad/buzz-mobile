import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/deeplink/pending_deep_link_provider.dart';
import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/hosted/builderlab_build.dart';
import 'package:flutter_test/flutter_test.dart';

class _SignedOut extends AuthNotifier {
  _SignedOut(this.fail);
  final bool fail;
  @override
  Future<AuthState> build() async {
    if (fail) throw StateError('Cannot restore session');
    return const AuthState(status: AuthStatus.unauthenticated);
  }
}

void main() {
  const channel = '11111111-1111-4111-8111-111111111111';
  final message = 'a' * 64;
  final root = 'b' * 64;
  BuzzDeepLink? parse(String url, {bool internal = true}) => parseUniversalLink(
    Uri.parse(url),
    distribution: internal
        ? BuilderlabDistribution.internal
        : BuilderlabDistribution.public,
    domains: const ['chat.example.org'],
  );
  for (final fail in [false, true]) {
    test(
      'discard cold and warm taps after ${fail ? "failed" : "signed-out"} restoration',
      () async {
        PendingDeepLinkNotifier.debugUriStreamOverride = const Stream.empty();
        addTearDown(
          () => PendingDeepLinkNotifier.debugUriStreamOverride = null,
        );
        final container = ProviderContainer(
          overrides: [authProvider.overrideWith(() => _SignedOut(fail))],
        );
        addTearDown(container.dispose);
        final restore = container.read(authProvider.future);
        void tap() => container
            .read(pendingDeepLinkProvider.notifier)
            .openUniversalLink(
              Uri.parse('https://chat.example.org/open/channel/$channel'),
              distribution: BuilderlabDistribution.internal,
              domains: const ['chat.example.org'],
            );
        tap();
        tap();
        expect(
          container.read(pendingDeepLinkProvider)?.universalHost,
          'chat.example.org',
        );
        if (fail) {
          await expectLater(restore, throwsStateError);
        } else {
          await restore;
        }
        expect(container.read(pendingDeepLinkProvider), isNull);
        tap();
        expect(container.read(pendingDeepLinkProvider), isNull);
      },
    );
  }

  test('only the exact internal host can target a thread', () {
    final path = '/open/message?channel=$channel&id=$message&thread=$root';
    expect(
      parse('https://chat.example.org$path'),
      MessageDeepLink(
        universalHost: 'chat.example.org',
        channelId: channel,
        messageId: message,
        threadRootId: root,
      ),
    );
    for (final origin in [
      'http://chat.example.org',
      'https://a.chat.example.org',
      'https://chat.example.org.evil.test',
      'https://me@chat.example.org',
      'https://chat.example.org:444',
    ]) {
      expect(parse('$origin$path'), isNull, reason: origin);
    }
    for (final suffix in ['&id=$message', '#fragment', '&other=1', '&%FF=1']) {
      expect(parse('https://chat.example.org$path$suffix'), isNull);
    }
  });
  test('public links require a hosted subdomain and a conversation', () {
    const path = '/open/channel/$channel';
    expect(
      parse('https://a.chat.example.org$path', internal: false),
      const ChannelDeepLink(
        universalHost: 'a.chat.example.org',
        channelId: channel,
      ),
    );
    for (final host in [
      'chat.example.org',
      'badchat.example.org',
      '.chat.example.org',
      'a..chat.example.org',
      'a.chat.example.org.evil.test',
    ]) {
      expect(parse('https://$host$path', internal: false), isNull);
    }
    for (final path in [
      '/invite/code',
      '/open/repo',
      '/open/channel/%FF',
      '/open/channel/$channel?extra=1',
    ]) {
      expect(parse('https://a.chat.example.org$path', internal: false), isNull);
    }
  });
}
