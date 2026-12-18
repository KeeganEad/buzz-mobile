import 'package:buzz/shared/push/push_snapshot.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('push community snapshot carries flattened resolution policies', () {
    final subscription = buildDesiredBuzzPushSubscriptions(
      myPubkey: 'a' * 64,
    ).single;
    final snapshot = BuzzPushCommunitySnapshot(
      id: 'community',
      name: 'Team',
      relayUrl: 'https://relay.example.com',
      pubkey: 'a' * 64,
      subscriptions: [subscription],
    );

    final decoded = BuzzPushCommunitySnapshot.fromJson(snapshot.toJson());

    expect(decoded.toJson(), snapshot.toJson());
    expect(decoded.subscriptions, hasLength(1));
    expect(
      (snapshot.toJson()['policies'] as List).single,
      isNot(contains('groups')),
    );

    // A lease that opted into group push tells the extension so.
    final grouped = BuzzPushCommunitySnapshot.fromJson({
      ...snapshot.toJson(),
      'groupsInstallationId': 'a' * 32,
      'policies': BuzzPushCommunitySnapshot(
        id: 'community',
        name: 'Team',
        relayUrl: 'https://relay.example.com',
        subscriptions: [subscription.withGroups()],
      ).toJson()['policies'],
    });
    expect((grouped.toJson()['policies'] as List).single['groups'], isTrue);
    expect(buzzPushLeaseOptsIntoGroups(grouped.subscriptions), isTrue);
    expect(grouped.toJson()['groupsInstallationId'], 'a' * 32);
  });
}
