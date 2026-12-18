import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:buzz/shared/relay/relay_query_response.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/profile_event_parser.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/fake_relay.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final status in [200, 503]) {
    for (final compressed in [false, true]) {
      test(
        'grant rejects oversized body (status $status, gzip $compressed)',
        () async {
          final chunk = Uint8List(64 * 1024)..fillRange(0, 64 * 1024, 32);
          final body = Stream<List<int>>.fromIterable([
            for (var i = 0; i < 128; i++) chunk,
            [91, 93],
          ]);
          final client = MockClient.streaming(
            (_, _) async => http.StreamedResponse(
              compressed ? body.transform(gzip.encoder) : body,
              status,
            ),
          );
          final container = ProviderContainer(
            overrides: [
              relayConfigProvider.overrideWith(_Config.new),
              authProvider.overrideWith(_PendingAuth.new),
              relaySessionProvider.overrideWith(
                () => RelaySessionNotifier(httpClient: client),
              ),
            ],
          );
          addTearDown(container.dispose);
          final session = container.read(relaySessionProvider.notifier);
          await expectLater(
            session.queryInBackground(const [], () => true),
            throwsA(isA<RelayResponseTooLarge>()),
          );
        },
      );
    }
  }

  test('a throttled grant leaves foreground delivery available', () async {
    final relay = FakeRelay();
    final container = ProviderContainer(overrides: relay.overrides);
    addTearDown(container.dispose);
    final connected = Completer<void>();
    container.listen(relaySessionProvider, (_, state) {
      if (state.status == SessionStatus.connected && !connected.isCompleted) {
        connected.complete();
      }
    }, fireImmediately: true);
    await connected.future;
    final session = container.read(relaySessionProvider.notifier);
    final filter = NostrFilter(kinds: const [9], limit: 1);
    relay.failQuery(
      (f) => f['limit'] == 1,
      status: 429,
      body: '{"error":"rate-limited: quota exceeded; retry in 4s"}',
    );
    await expectLater(
      session.queryInBackground([filter], () => true),
      throwsA(
        isA<RelayQueryException>().having((e) => e.statusCode, 'status', 429),
      ),
    );
    expect(session.canReadLinkPreviews, isTrue);
  });

  test(
    'a retired grant cannot merge a profile or block a foreground lookup',
    () async {
      final relay = FakeRelay();
      final peer = nostr.Keys.generate();
      relay.seed([
        relay.sign(kind: 0, author: peer, tags: [], content: '{"name":"Peer"}'),
      ]);
      final grant = relay.sign(kind: 0, tags: [], content: '{"name":"Agent"}');
      final entered = Completer<void>();
      final release = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          ...relay.overrides,
          profileEventBatchParserProvider.overrideWithValue((events) async {
            if (events.single.id == grant.id) {
              entered.complete();
              await release.future;
            }
            return parseProfileEventBatch(events);
          }),
        ],
      );
      addTearDown(container.dispose);
      final cache = container.read(userCacheProvider.notifier);
      var active = true;
      final result = cache.resolve(
        [grant.pubkey],
        read: (_, _) async => [grant],
        ensureCurrent: () {
          if (!active) throw StateError('expired');
        },
      );
      await entered.future;
      active = false;
      final retired = expectLater(result, throwsStateError);
      try {
        expect(
          (await cache.resolve([peer.public]))[peer.public]?.displayName,
          'Peer',
        );
      } finally {
        release.complete();
      }
      await retired;
      expect(cache.state[grant.pubkey], isNull);
    },
  );
}

class _Config extends RelayConfigNotifier {
  @override
  RelayConfig build() => RelayConfig(
    baseUrl: 'https://relay.example',
    nsec: nostr.Keys.generate().nsec,
  );
}

class _PendingAuth extends AuthNotifier {
  @override
  Future<AuthState> build() => Completer<AuthState>().future;
}
