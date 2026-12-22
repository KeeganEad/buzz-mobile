import 'dart:convert';

import 'package:buzz/app.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../shared/relay/buzz_v1/fake_buzz_v1_relay.dart';
import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';

bool _signal(Map<String, dynamic> filter) =>
    (filter['kinds'] as List?)?.contains(EventKind.readStateSignal) ?? false;

void main() {
  testWidgets('relay unreads stay idle at sign-in until a consumer listens, '
      'then ask again for a refused read-state signal when it reconnects, and '
      'read again only for a signal matching the relay author and recipient', (
    tester,
  ) async {
    BuzzV1ActivitySwitch.debugEnabledOverride = true;
    addTearDown(() => BuzzV1ActivitySwitch.debugEnabledOverride = null);
    final relayKeys = nostr.Keys.generate();
    late final FakeBuzzV1Relay activity;
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      beforeLaunch: (app) {
        activity = FakeBuzzV1Relay(pubkey: app.relay.pubkey);
        app.relay.refuseReq(_signal, 'restricted: not yet');
      },
      overrides: [
        communityListProvider.overrideWith(_Communities.new),
        hostedHttpClientFactoryProvider.overrideWithValue(
          ({
            HttpTraffic traffic = HttpTraffic.api,
            bool Function()? canSend,
            bool Function()? canPost,
          }) => MockClient((request) async {
            if (request.url.path != '/') {
              return activity.client.get(request.url, headers: request.headers);
            }
            return http.Response(
              jsonEncode({
                'self': relayKeys.public,
                'buzz_v1': {'version': 2, 'base_path': '/buzz/v1'},
                'supported_extensions': ['buzz-v1-read-state-signal'],
              }),
              200,
            );
          }),
        ),
      ],
    );
    Iterable<Object?> asked() => app.relay.reqs.where(
      (req) => req.skip(2).cast<Map<String, dynamic>>().any(_signal),
    );
    expect(activity.requests, isEmpty);
    expect(asked(), isEmpty);

    final sub = ProviderScope.containerOf(
      tester.element(find.byType(App)),
    ).listen(buzzV1ActivityProvider, (_, _) {});
    addTearDown(sub.close);
    await app.settle();
    expect(activity.requests, hasLength(1));
    expect(asked(), hasLength(1));

    app.relay.drop();
    await app.settle(const Duration(seconds: 30));
    expect(asked(), hasLength(2));

    Future<int> readsAfterSignal(
      nostr.Keys author, {
      required String to,
    }) async {
      final before = activity.requests.length;
      app.relay.deliver(
        app.relay.sign(
          kind: EventKind.readStateSignal,
          author: author,
          tags: [
            ['p', to],
          ],
        ),
      );
      await app.settle();
      return activity.requests.length - before;
    }

    expect(
      await readsAfterSignal(nostr.Keys.generate(), to: app.relay.pubkey),
      0,
    );
    expect(
      await readsAfterSignal(relayKeys, to: nostr.Keys.generate().public),
      0,
    );
    expect(await readsAfterSignal(relayKeys, to: app.relay.pubkey), 1);
    await app.quit();
  });
}

/// The community this phone is signed in to, as the journey's config has it.
class _Communities extends CommunityListNotifier {
  @override
  Future<List<Community>> build() => SynchronousFuture([
    Community.create(
      name: 'relay',
      relayUrl: ref.read(relayConfigProvider).baseUrl,
      nsec: ref.read(relayConfigProvider).nsec,
    ),
  ]);
}
