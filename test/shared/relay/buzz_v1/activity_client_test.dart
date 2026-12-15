import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:isolate';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:buzz/shared/relay/relay_query_response.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'fake_buzz_v1_relay.dart';

// A BIP-340 test vector key, not anyone's account.
final _keys = nostr.Keys(
  'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
);
const _relayUrl = 'https://relay.example.org';

void main() {
  late FakeBuzzV1Relay relay;

  setUp(() => relay = FakeBuzzV1Relay(pubkey: _keys.public));

  BuzzV1Client client([FakeBuzzV1Relay? to]) => BuzzV1Client(
    relayOrigin: Uri.parse(_relayUrl),
    nsec: _keys.nsec,
    pubkey: _keys.public,
    http: RelayHttpQueryClient(client: (to ?? relay).client),
  );

  test(
    'every request carries fresh NIP-98 over the exact URL and method',
    () async {
      // On a real isolate, so a row with its preview and an outcome cross it.
      _decodeInIsolate();
      relay.put(channelRow('general', at: 1));
      final api = client();
      final page = await api.activity();
      await api.activity(before: '1');
      await api.activity(since: page.marker);
      final response = await api.readState([
        const ReadIntent.markThrough('general', 'm1'),
      ]);

      expect(relay.refusedAuth, 0);
      expect(relay.authEventIds.toSet(), hasLength(4));
      expect(relay.requests.map((r) => '${r.method} ${r.url}'), [
        'GET $_relayUrl/buzz/v1/me/activity?limit=500',
        'GET $_relayUrl/buzz/v1/me/activity?limit=500&before=1',
        'GET $_relayUrl/buzz/v1/me/activity?since=${page.marker}',
        'POST $_relayUrl/buzz/v1/me/read-state',
      ]);
      expect(page.rows.single.key, 'channel:general');
      expect(response.outcomes, [IntentOutcome.applied]);
      expect(relay.intents.single, containsPair('type', 'mark_through'));
    },
  );

  test('a request signed by another key is refused with its code', () async {
    final other = FakeBuzzV1Relay(pubkey: hex('c'));
    await expectLater(
      client(other).activity(),
      throwsA(
        isA<BuzzV1Exception>()
            .having((e) => e.status, 'status', 401)
            .having((e) => e.code, 'code', 'unauthorized')
            .having((e) => e.requestId, 'request id', 'r-auth'),
      ),
    );
  });

  test('429 and 503 carry the Retry-After the relay asked for', () async {
    relay.queued
      ..add(
        http.Response(
          '{"error":{"code":"rate_limited","request_id":"r1"}}',
          429,
          headers: {'retry-after': '30'},
        ),
      )
      ..add(http.Response('busy', 503))
      ..add(
        http.Response(
          '{"error":{"code":"rate_limited","request_id":"r1"},'
          '"p":"${'x' * relayErrorBodyMaxBytes}"}',
          429,
          headers: {'retry-after': '30'},
        ),
      );
    final api = client();
    await expectLater(
      api.activity(),
      throwsA(
        isA<BuzzV1Exception>()
            .having((e) => e.code, 'code', 'rate_limited')
            .having((e) => e.retryAfter, 'wait', const Duration(seconds: 30)),
      ),
    );
    // A body that isn't the error shape still fails with its status.
    await expectLater(
      api.activity(),
      throwsA(
        isA<BuzzV1Exception>()
            .having((e) => e.status, 'status', 503)
            .having((e) => e.code, 'code', isNull)
            .having((e) => e.retryAfter, 'wait', isNull),
      ),
    );
    // An error body past the limit is not read. The status and wait are kept.
    await expectLater(
      api.activity(),
      throwsA(
        isA<BuzzV1Exception>()
            .having((e) => e.status, 'status', 429)
            .having((e) => e.code, 'code', isNull)
            .having((e) => e.requestId, 'request id', isNull)
            .having((e) => e.retryAfter, 'wait', const Duration(seconds: 30)),
      ),
    );
  });

  test('Retry-After reads seconds or an HTTP date, never negative', () {
    final now = DateTime.utc(2026, 12, 10, 12);
    expect(parseRetryAfter('5', now), const Duration(seconds: 5));
    expect(parseRetryAfter('-5', now), Duration.zero);
    expect(
      parseRetryAfter('Thu, 10 Dec 2026 12:01:00 GMT', now),
      const Duration(minutes: 1),
    );
    expect(
      parseRetryAfter('Thu, 10 Dec 2026 11:00:00 GMT', now),
      Duration.zero,
    );
    expect(parseRetryAfter('9223372036854775807', now), retryAfterLimit);
    expect(parseRetryAfter('99999999999999999999', now), retryAfterLimit);
    expect(
      parseRetryAfter('Thu, 10 Dec 2099 12:00:00 GMT', now),
      retryAfterLimit,
    );
    expect(parseRetryAfter('soon', now), isNull);
    expect(parseRetryAfter(null, now), isNull);
  });

  test(
    'a gzip page is inflated; a body that is not JSON is malformed',
    () async {
      // On a real isolate, so the page and both error types cross it intact.
      _decodeInIsolate();
      relay.queued
        ..add(
          http.Response.bytes(
            gzip.encode(utf8.encode(jsonEncode({'rows': [], 'marker': '1.0'}))),
            200,
          ),
        )
        ..add(http.Response('<html>', 200))
        ..add(
          http.Response.bytes(
            gzip.encode(List.filled(buzzV1MaxResponseBytes + 1, 0x20)),
            200,
          ),
        );
      final api = client();
      expect((await api.activity()).marker, '1.0');
      await expectLater(
        api.activity(),
        throwsA(isA<ActivityFormatException>()),
      );
      await expectLater(api.activity(), throwsA(isA<RelayResponseTooLarge>()));
    },
  );

  // A zero timer queued as the response is handed over runs before the result
  // only if decoding leaves the calling isolate's event loop free.
  for (final (name, call) in [
    ('activity', (BuzzV1Client api) => api.activity()),
    (
      'readState',
      (BuzzV1Client api) =>
          api.readState([const ReadIntent.markThrough('general', 'm1')]),
    ),
  ]) {
    test('$name decodes its response off the calling isolate', () async {
      _decodeInIsolate();
      final order = <String>[];
      final api = BuzzV1Client(
        relayOrigin: Uri.parse(_relayUrl),
        nsec: _keys.nsec,
        pubkey: _keys.public,
        http: RelayHttpQueryClient(
          client: MockClient((request) async {
            Timer.run(() => order.add('event loop'));
            return http.Response(
              jsonEncode({
                'rows': [],
                'marker': '1.0',
                'outcomes': [
                  {'status': 'applied'},
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        ),
      );
      addTearDown(api.close);
      await call(api);
      order.add('decoded');
      expect(order, ['event loop', 'decoded']);
    });
  }

  test('read-state takes 1 to 100 intents', () async {
    final api = client();
    const intent = ReadIntent.markUnread('general');
    expect(() => api.readState([]), throwsArgumentError);
    expect(
      () => api.readState(List.filled(activityMaxIntents + 1, intent)),
      throwsArgumentError,
    );
    expect(relay.requests, isEmpty);
  });
}

/// Puts decoding back on its own isolate for one test; the test config runs
/// it in place so fake time can deliver it.
void _decodeInIsolate() {
  final prior = debugRunBuzzV1Decode;
  debugRunBuzzV1Decode = Isolate.run;
  addTearDown(() => debugRunBuzzV1Decode = prior);
}
