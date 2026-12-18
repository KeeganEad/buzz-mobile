import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_discovery_fetch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _FixedRelayConfig extends RelayConfigNotifier {
  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example', nsec: null);
}

void main() {
  test('callers that ask while a request is pending share it', () async {
    final answer = Completer<void>();
    var requests = 0;
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfig.new),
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
    final fetch = container.read(verifiedProfileDiscoveryFetchProvider);

    final first = fetch();
    final second = fetch();
    answer.complete();
    expect(await first, await second);
    expect(requests, 1, reason: 'one request while it was pending');

    await fetch();
    expect(requests, 2, reason: 'a later call asks again');
  });
}
