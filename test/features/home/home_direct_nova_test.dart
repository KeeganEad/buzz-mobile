import 'dart:async';
import 'dart:convert';

import 'package:buzz/features/home/home_conversation.dart';
import 'package:buzz/features/home/home_direct_nova.dart';
import 'package:buzz/features/home/home_navigation_agent.dart';
import 'package:buzz/shared/relay/relay.dart' show myPubkeyProvider;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'the personal OpenAI connection sends only the data needed for speech and navigation',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final container = ProviderContainer(
        overrides: [
          homeDirectNovaEnabledProvider.overrideWithValue(true),
          myPubkeyProvider.overrideWithValue('personal-preview-profile'),
        ],
      );
      addTearDown(container.dispose);
      const fixtureKey = 'sk-test-fixture-for-direct-nova';
      final key = container.read(homeNovaKeyProvider)!;
      final cancelled = Completer<void>();
      final noSound = container.read(homeNovaSpeechProvider)!;
      await expectLater(
        noSound('Testing.', cancelled.future),
        emitsError(isStateError),
      );
      expect(await container.read(homeNovaConfiguredProvider.future), isFalse);

      await key.save(fixtureKey);
      container.invalidate(homeNovaConfiguredProvider);
      expect(await container.read(homeNovaConfiguredProvider.future), isTrue);
      expect(container.read(homeConversationProvider), isNull);
      final result = await http.runWithClient(
        () => container
            .read(homeNovaSpeechProvider)!('Testing Nova.', cancelled.future)
            .expand((chunk) => chunk)
            .toList(),
        () => MockClient((request) async {
          expect(
            request.url,
            Uri.parse('https://api.openai.com/v1/audio/speech'),
          );
          expect(request.method, 'POST');
          expect(request.followRedirects, isFalse);
          expect(request.headers['authorization'], 'Bearer $fixtureKey');
          expect(jsonDecode(request.body), containsPair('voice', 'nova'));
          expect(
            jsonDecode(request.body),
            containsPair('input', 'Testing Nova.'),
          );
          expect(
            jsonDecode(request.body),
            containsPair('response_format', 'pcm'),
          );
          return http.Response.bytes([2, 4, 6, 8], 200);
        }),
      );
      expect(result, [2, 4, 6, 8]);

      final interpretNavigation = container.read(
        homeNavigationInterpreterProvider,
      )!;
      for (final (action, target, expected)
          in <(String, String, HomeNavigationIntent?)>[
            (
              'screen',
              'settings',
              (action: HomeNavigationAction.screen, target: 'settings'),
            ),
            ('screen', 'https://example.com', null),
            ('screen', 'channel', null),
            (
              'answerInPlace',
              'launch',
              (action: HomeNavigationAction.answerInPlace, target: null),
            ),
            (
              'guide',
              'activity',
              (action: HomeNavigationAction.guide, target: 'activity'),
            ),
            ('guide', 'unknown', null),
            (
              'findConversation',
              'the demo',
              (action: HomeNavigationAction.findConversation, target: null),
            ),
          ]) {
        final result = await http.runWithClient(
          () => interpretNavigation(
            request: 'Can you show my app preferences?',
            screen: 'channel',
            hasRecentLink: true,
            suggestedScreen: HomeDestination.activity,
            cancelled: cancelled.future,
          ),
          () => MockClient((request) async {
            expect(
              request.url,
              Uri.parse('https://api.openai.com/v1/responses'),
            );
            expect(request.followRedirects, isFalse);
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            expect(body['store'], isFalse);
            expect(jsonDecode(body['input'] as String), {
              'screen': 'channel',
              'has_recent_buzz_link': true,
              'suggested_screen': 'activity',
              'request': 'Can you show my app preferences?',
            });
            return http.Response(
              jsonEncode({
                'status': 'completed',
                'output': [
                  {
                    'type': 'function_call',
                    'name': 'navigate',
                    'arguments': jsonEncode({
                      'action': action,
                      'target': target,
                    }),
                  },
                ],
              }),
              200,
            );
          }),
        );
        expect(result, expected);
      }

      await key.remove();
      await expectLater(
        noSound('Testing.', cancelled.future),
        emitsError(isStateError),
      );
    },
  );
}
