import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_discovery_fetch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final uri = Uri.parse('https://relay.example.com');

  test('a body that keeps trickling still hits the overall deadline', () async {
    var cancelled = false;
    final client = MockClient.streaming((request, _) async {
      late final StreamController<List<int>> body;
      body = StreamController<List<int>>(
        onListen: () {
          // Each chunk arrives well inside any per-chunk timeout.
          final timer = Timer.periodic(
            const Duration(milliseconds: 20),
            (_) => body.add(utf8.encode(' ')),
          );
          body.onCancel = () {
            cancelled = true;
            timer.cancel();
          };
        },
      );
      return http.StreamedResponse(body.stream, 200);
    });
    await expectLater(
      fetchNip11Document(
        client,
        uri,
        deadline: const Duration(milliseconds: 200),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await pumpEventQueue();
    expect(cancelled, isTrue);
  });

  test('a complete document is parsed', () async {
    final self = 'c' * 64;
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode({
          'self': self,
          'federated_identity': {
            'public_profile': {'kind': 30382, 'multiple_issuers': false},
          },
        }),
        200,
      ),
    );
    final result = parseVerifiedProfileDiscovery(
      await fetchNip11Document(client, uri),
    );
    expect(result, isA<VerifiedProfilesEnabled>());
    expect((result as VerifiedProfilesEnabled).authority.pubkey, self);
  });

  group('the discovery fetch provider', () {
    late _Session session;
    late Completer<void> answer;
    late int requests;
    late ProviderContainer container;

    setUp(() {
      session = _Session();
      answer = Completer<void>();
      requests = 0;
      container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_FixedRelayConfig.new),
          relaySessionProvider.overrideWith(() => session),
          verifiedProfileHttpClientProvider.overrideWithValue(
            MockClient((request) async {
              requests++;
              await answer.future;
              return http.Response(jsonEncode({'name': 'relay'}), 200);
            }),
          ),
        ],
      );
      addTearDown(container.dispose);
    });

    test('callers that ask while a request is pending share it', () async {
      final fetch = container.read(verifiedProfileDiscoveryFetchProvider);
      final first = fetch();
      final second = fetch();
      answer.complete();
      expect(await first, await second);
      expect(requests, 1, reason: 'one request while it was pending');
      await fetch();
      expect(requests, 2, reason: 'a later call asks again');
    });

    test('a reconnect starts a fresh request instead of sharing the old '
        "connection's", () async {
      final fetch = container.read(verifiedProfileDiscoveryFetchProvider);
      final first = fetch();
      await pumpEventQueue();
      expect(identical(fetch(), first), isTrue, reason: 'shared while up');
      session.status = SessionStatus.disconnected;
      session.status = SessionStatus.connected;
      final second = fetch();
      await pumpEventQueue();
      expect(identical(second, first), isFalse);
      expect(requests, 2);
      answer.complete();
      await Future.wait([first, second]);
    });

    test('a request started during an outage is not shared once the new '
        'connection is up', () async {
      final fetch = container.read(verifiedProfileDiscoveryFetchProvider);
      session.status = SessionStatus.reconnecting;
      final duringOutage = fetch();
      await pumpEventQueue();
      expect(identical(fetch(), duringOutage), isTrue, reason: 'shared');
      session.status = SessionStatus.connected;
      final second = fetch();
      await pumpEventQueue();
      expect(identical(second, duringOutage), isFalse);
      expect(requests, 2);
      answer.complete();
      await Future.wait([duringOutage, second]);
    });
  });
}

class _FixedRelayConfig extends RelayConfigNotifier {
  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example.com', nsec: null);
}

class _Session extends RelaySessionNotifier {
  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  set status(SessionStatus value) => state = SessionState(status: value);
}
