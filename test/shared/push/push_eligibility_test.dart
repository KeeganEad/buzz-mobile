import 'dart:convert';
import 'dart:io';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/push/push_wake_resolver.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../helpers/push_wake_fixture.dart';

void main() {
  test(
    'one wake claims only the eligible message, even when it is older',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'wake-eligibility-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final fixture = PushWakeFixture(directory);
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final older = relay.message(
        dm,
        friend,
        'allowed',
        age: const Duration(seconds: 2),
      );
      final newer = relay.message(
        dm,
        friend,
        'muted',
        age: const Duration(seconds: 1),
      );
      final community = relay.community;
      final state = community.pushSubscriptionState;
      final lease = 'a' * 32;
      final opted = community.copyWith(
        pushSubscriptionState: state.withAccepted(
          subscriptions: state.authoritative,
          generation: 1,
          eligibilityInstallationId: lease,
        ),
      );
      var allowed = [older.id];
      var status = 200;
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        if (request.url.path == '/query') return relay.handle(request);
        requests.add(request);
        return http.Response(
          jsonEncode({'eligible_event_ids': allowed}),
          status,
        );
      });
      Future<List<String>> wake() async {
        final result = await resolvePushWake(
          store: fixture.openStore(),
          loadCommunities: () async => [Community.fromJson(opted.toJson())],
          httpClient: client,
          now: () => pushWakeClock,
          relayHeaders: (_) async => {'Nostr-Federated-Identity': 'test'},
        );
        return result.notifications.map((n) => n.eventId).toList();
      }

      final first = await wake();
      final request = requests.single;
      expect(
        request.url.toString(),
        '${community.relayUrl}/buzz/v1/push/eligible',
      );
      expect(request.method, 'POST');
      expect(request.headers['Nostr-Federated-Identity'], 'test');
      expect(jsonDecode(request.body), {
        'installation_id': lease,
        'event_ids': [older.id, newer.id],
      });
      final auth = jsonDecode(
        utf8.decode(
          base64.decode(request.headers['Authorization']!.split(' ').last),
        ),
      );
      expect(
        auth['tags'],
        contains(
          equals(['payload', sha256.convert(request.bodyBytes).toString()]),
        ),
      );
      expect(first, [older.id]);
      allowed = [];
      expect(await wake(), isEmpty);
      allowed = [newer.id, newer.id];
      expect(await wake(), isEmpty);
      allowed = [newer.id];
      status = 404;
      expect(await wake(), isEmpty);
      status = 503;
      expect(await wake(), isEmpty);
      status = 200;
      expect(await wake(), [newer.id]);
      expect(await wake(), isEmpty);
    },
  );
}
