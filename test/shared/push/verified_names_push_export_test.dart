import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/push/push_bridge.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:buzz/shared/push/verified_names_push_export.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:buzz/shared/relay/relay_provider.dart';
import 'package:buzz/shared/settings/name_preference.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_discovery_fetch.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_proof.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../helpers/fake_relay.dart';
import '../verified_profiles/verified_profile_fixture.dart';

/// The "Show people by" choice without device storage.
class _Choice extends ShowFullNames {
  @override
  Future<void> select(bool full) async => state = full;
}

class _Harness {
  _Harness(
    this.async, {
    bool pushNotificationsEnabled = true,
    String relayUrl = 'https://relay.test',
  }) {
    community = Community(
      id: 'community-1',
      name: 'Test',
      relayUrl: relayUrl,
      nsec: relay.keys.nsec,
      pushNotificationsEnabled: pushNotificationsEnabled,
      addedAt: DateTime.utc(2026),
    );
    active = community;
    container = ProviderContainer(
      overrides: [
        ...relay.overrides,
        activeCommunityProvider.overrideWith((ref) async => active),
        showFullNamesProvider.overrideWith(_Choice.new),
        verifiedProfileDiscoveryFetchProvider.overrideWith(
          (ref) => () async {
            discoveryReads++;
            if (discoveryUnavailable) throw StateError('discovery unavailable');
            return Nip11Document(
              discovery,
              responseUrl: Uri.parse('https://relay.test/'),
            );
          },
        ),
        verifiedProfileProofCheckerProvider.overrideWithValue((events) async {
          proofAttempts++;
          await proofGate?.future;
          return [for (final e in events) hasVerifiedEventProof(e)];
        }),
        verifiedNamesPushEncoderProvider.overrideWithValue((request) async {
          encodeAttempts++;
          await encodeGate?.future;
          return verifiedNamesPushFrame(request);
        }),
        verifiedNamesPushWriterProvider.overrideWithValue((frame) async {
          writeAttempts++;
          await shareGate?.future;
          if (failures > 0) {
            failures--;
            throw StateError('bridge unavailable');
          }
          sent.add(jsonDecode(utf8.decode(frame)) as Map<String, Object?>);
        }),
      ],
    );
  }

  final FakeAsync async;
  final relay = FakeRelay();
  late final Community community;
  late Community? active;
  late final ProviderContainer container;
  Object discovery = discoveryDocument(authority);
  bool discoveryUnavailable = false;
  final sent = <Map<String, Object?>>[];
  int failures = 0;
  int proofAttempts = 0;
  int discoveryReads = 0;
  int writeAttempts = 0;
  int encodeAttempts = 0;
  Completer<void>? proofGate;
  Completer<void>? encodeGate;
  Completer<void>? shareGate;

  void settle([Duration duration = const Duration(milliseconds: 100)]) =>
      async.elapse(duration);

  /// Makes [next] the active community, as switching communities does.
  void switchTo(Community? next) {
    active = next;
    container.invalidate(activeCommunityProvider);
    settle();
  }

  void start(Iterable<String> subjects, {bool export = true}) {
    container.listen(activeCommunityProvider, (_, _) {});
    container.listen(verifiedProfilesProvider, (_, _) {});
    if (export) container.listen(verifiedNamesPushExportProvider, (_, _) {});
    settle();
    container.read(verifiedProfilesProvider.notifier).track(subjects);
    settle();
  }
}

void _exportTest(
  String name,
  void Function(_Harness h) body, {
  TargetPlatform platform = TargetPlatform.iOS,
  bool pushNotificationsEnabled = true,
  String relayUrl = 'https://relay.test',
  Map<String, String> sessions = const {'community-1': 'session-1'},
}) {
  test(name, () {
    debugDefaultTargetPlatformOverride = platform;
    buzzPushNotificationSessions.value = sessions;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      buzzPushNotificationSessions.value = const {};
    });
    fakeAsync((async) {
      final h = _Harness(
        async,
        pushNotificationsEnabled: pushNotificationsEnabled,
        relayUrl: relayUrl,
      );
      addTearDown(h.container.dispose);
      body(h);
    });
  });
}

void main() {
  test('a disabled export clears with no authority and no entries', () {
    final request = (
      communityId: 'community-1',
      relayUrl: 'https://relay.test',
      account: 'f' * 64,
      notificationSessionId: 'session-1',
      fullNames: true,
      export: const VerifiedProfileExport.disabled(
        discoveryOrigin: 'https://relay.test',
        authorityConfirmedAt: 1797300000000,
      ),
    );
    final payload = verifiedNamesPushPayload(request);
    expect(payload, {
      'section': 'verifiedNames',
      'communityId': 'community-1',
      'notificationSessionId': 'session-1',
      'relayUrl': 'https://relay.test',
      'account': 'f' * 64,
      'discoveryOrigin': 'https://relay.test',
      'authority': null,
      'authorityConfirmedAt': 1797300000000,
      'disabled': true,
      'fullNames': true,
      'heads': <Object>[],
      'absent': <Object>[],
    });
    expect(
      jsonDecode(utf8.decode(verifiedNamesPushFrame(request))),
      payload,
      reason: 'the frame is the payload as UTF-8 JSON',
    );
  });

  test('the fingerprint follows the payload, except for its times', () {
    final head = signedProjection(profileTags(subjectA));
    final resigned = signedProjection(profileTags(subjectA));
    final newer = signedProjection(
      profileTags(subjectA, name: 'Ada King'),
      createdAt: 2001,
    );
    VerifiedProfileConfirmation confirmed(
      NostrEvent? head, {
      String? pubkey,
      int at = 1797300000001,
    }) => VerifiedProfileConfirmation(
      pubkey: pubkey ?? subjectA,
      head: head,
      confirmedAt: at,
    );
    VerifiedProfileExport export(
      List<VerifiedProfileConfirmation> confirmations, {
      String? signer,
      int at = 1797300000000,
    }) => VerifiedProfileExport(
      authority: signer ?? authority.pubkey,
      discoveryOrigin: 'https://relay.test',
      authorityConfirmedAt: at,
      confirmations: confirmations,
    );
    final absentB = confirmed(null, pubkey: subjectB);
    final exports = [
      export([confirmed(head), absentB]),
      // The payload lists heads, then absences, so this one is equal.
      export([absentB, confirmed(head)]),
      export([confirmed(resigned), absentB]),
      export([confirmed(newer), absentB]),
      export([confirmed(head, at: 1797300000002), absentB]),
      export([confirmed(head), confirmed(null, pubkey: subjectB, at: 2)]),
      export([confirmed(null), absentB]),
      export([confirmed(head)]),
      export(const []),
      export([confirmed(head), absentB], signer: 'c' * 64),
      export([confirmed(head), absentB], at: 1797300000009),
      const VerifiedProfileExport.disabled(
        discoveryOrigin: 'https://relay.test',
        authorityConfirmedAt: 1797300000000,
      ),
    ];
    VerifiedNamesPushRequest requestFor(
      (String, bool) sign,
      VerifiedProfileExport value,
    ) => (
      communityId: 'community-1',
      relayUrl: 'https://relay.test',
      account: 'f' * 64,
      notificationSessionId: sign.$1,
      fullNames: sign.$2,
      export: value,
    );
    // The extension measures each name's age from its own confirmation, and
    // a newer time alone waits for a renewal, so times are left out.
    String timeless(Map<String, Object?> payload) => jsonEncode({
      for (final MapEntry(:key, :value) in payload.entries)
        if (key != 'authorityConfirmedAt')
          key: value is List
              ? [
                  for (final entry in value)
                    {...entry as Map}..remove('confirmedAt'),
                ]
              : value,
    });
    final cases = [
      for (final session in ['session-1', 'session-2'])
        for (final fullNames in [false, true])
          for (final value in exports)
            (
              payload: jsonEncode(
                verifiedNamesPushPayload(
                  requestFor((session, fullNames), value),
                ),
              ),
              timeless: timeless(
                verifiedNamesPushPayload(
                  requestFor((session, fullNames), value),
                ),
              ),
              fingerprint: verifiedNamesPushFingerprint(
                requestFor((session, fullNames), value),
              ),
            ),
    ];
    for (final a in cases) {
      for (final b in cases) {
        expect(
          a.fingerprint == b.fingerprint,
          a.timeless == b.timeless,
          reason: '${a.payload}\nvs\n${b.payload}',
        );
      }
    }
    expect(
      cases.map((c) => c.timeless).toSet().length,
      greaterThan(exports.length),
      reason: 'the table covers distinct payloads',
    );
    expect(
      cases.map((c) => c.payload).toSet().length,
      greaterThan(cases.map((c) => c.timeless).toSet().length),
      reason: 'and payloads that differ only in their times',
    );
  });

  _exportTest('shares confirmed names once, after the burst settles', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA, subjectB]);
    expect(h.sent, isEmpty, reason: 'still within the debounce');

    h.settle(verifiedNamesPushExportDebounce);
    final payload = h.sent.single;
    expect(payload['section'], 'verifiedNames');
    expect(payload['communityId'], 'community-1');
    expect(payload['notificationSessionId'], 'session-1');
    expect(payload['relayUrl'], 'https://relay.test');
    expect(payload['account'], h.relay.keys.public);
    expect(payload['discoveryOrigin'], 'https://relay.test');
    expect(payload['authority'], authority.pubkey);
    expect(payload['authorityConfirmedAt'], isA<int>());
    expect(payload['disabled'], isFalse);
    final head = (payload['heads']! as List).single as Map;
    expect((head['event'] as Map)['tags'], contains(equals(['d', subjectA])));
    expect(head['confirmedAt'], isA<int>());
    final absent = (payload['absent']! as List).single as Map;
    expect(absent['pubkey'], subjectB);
    expect(absent['confirmedAt'], isA<int>());
  });

  _exportTest('a changed name choice re-sends the same heads once', (h) {
    h.relay.seed([
      signedProjection(profileTags(subjectA, fullName: 'Ada Lovelace King')),
    ]);
    h.start([subjectA, subjectB]);
    h.settle(verifiedNamesPushExportDebounce);
    final first = h.sent.single;
    expect(first['fullNames'], isFalse);
    final choice = h.container.read(showFullNamesProvider.notifier);

    choice.select(true);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(2));
    final full = h.sent.last;
    expect(full['fullNames'], isTrue);
    expect(full['heads'], first['heads'], reason: 'the same heads and times');
    expect(full['absent'], first['absent']);
    expect(h.discoveryReads, 1, reason: 'nothing was reread');

    h.settle(const Duration(minutes: 1));
    expect(h.sent, hasLength(2), reason: 'it goes once');

    // A choice changed and changed back before the next share is no news.
    choice.select(false);
    choice.select(true);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(2));

    choice.select(false);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(3));
    expect(h.sent.last['fullNames'], isFalse);
    expect(h.sent.last['heads'], first['heads']);
  });

  _exportTest('a reread renews names only once they are an hour newer', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    final first = (h.sent.single['heads']! as List).single as Map;
    final encodes = h.encodeAttempts;

    // A discovery refresh confirms the same signer again, which changes no
    // name the extension shows.
    h.settle(const Duration(minutes: 5));
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.discoveryReads, 2, reason: 'discovery was refreshed');
    expect(h.sent, hasLength(1));
    expect(h.encodeAttempts, encodes, reason: 'noticing that encodes nothing');

    // A reconnect rereads A and confirms it again, but not an hour later.
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    final directory = h.container.read(verifiedProfilesProvider.notifier);
    expect(
      directory
          .confirmedExport(h.container.read(relayConfigProvider))!
          .confirmations
          .single
          .confirmedAt,
      greaterThan(first['confirmedAt']! as int),
    );
    expect(h.sent, hasLength(1));

    h.settle(const Duration(hours: 1));
    expect(h.sent, hasLength(1), reason: 'without a reread, nothing is newer');
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    expect(h.sent, hasLength(2));
    final renewed = (h.sent.last['heads']! as List).single as Map;
    expect(renewed['event'], first['event']);
    expect(
      renewed['confirmedAt']! as int,
      greaterThanOrEqualTo(
        (first['confirmedAt']! as int) +
            verifiedNamesPushRenewal.inMilliseconds,
      ),
    );
  });

  _exportTest('a name a search moved goes out with its next confirmation', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    final first = (h.sent.single['heads']! as List).single as Map;

    // A search finds A renamed. A's head moves at once, with its old time,
    // so the extension hides the name until the relay confirms the new one.
    final renamed = signedProjection(
      profileTags(subjectA, name: 'Ada King'),
      createdAt: 2100,
    );
    h.relay.seed([renamed]);
    unawaited(
      h.container.read(verifiedProfilesProvider.notifier).searched([renamed]),
    );
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(2));
    final moved = (h.sent.last['heads']! as List).single as Map;
    expect((moved['event'] as Map)['id'], renamed.id);
    expect(moved['confirmedAt'], first['confirmedAt']);

    // A reread a minute later confirms it, which goes out without waiting
    // for the hourly renewal.
    h.settle(const Duration(minutes: 1));
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    expect(h.sent, hasLength(3));
    final confirmed = (h.sent.last['heads']! as List).single as Map;
    expect((confirmed['event'] as Map)['id'], renamed.id);
    expect(
      confirmed['confirmedAt']! as int,
      greaterThan(first['confirmedAt']! as int),
    );
  });

  _exportTest('a newer head is shared again', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(1));

    h.relay.deliver(
      signedProjection(retractionTags(subjectA), createdAt: 2200),
    );
    h.settle(); // Let the relay event arrive before timing the debounce.
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(2));
    final head = (h.sent.last['heads']! as List).single as Map;
    expect((head['event'] as Map)['created_at'], 2200);
  });

  _exportTest('a frame built for a replaced signer is never sent', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent.single['authority'], authority.pubkey);

    // A newer head starts a frame, held while it is built.
    final held = h.encodeGate = Completer<void>();
    h.relay.deliver(
      signedProjection(retractionTags(subjectA), createdAt: 2200),
    );
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.encodeAttempts, 2);

    // The relay rotates its signer before the frame is ready.
    final other = VerifiedProfileAuthority(
      pubkey: relayKeysOther().public,
      multipleIssuers: false,
    );
    h.discovery = discoveryDocument(other);
    h.settle(const Duration(minutes: 5));
    h.encodeGate = null;
    held.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);

    expect(h.sent.skip(1).map((p) => p['authority']), [
      other.pubkey,
    ], reason: 'the frame for the old signer is worked out again');
  });

  _exportTest('a frame built before its sign-in started over is never sent', (
    h,
  ) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(1));

    // A newer head starts a frame, held while it is built.
    final held = h.encodeGate = Completer<void>();
    h.relay.deliver(
      signedProjection(retractionTags(subjectA), createdAt: 2200),
    );
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.encodeAttempts, 2);

    // The sign-in changes and comes back before the frame is ready, so its
    // facts are forgotten.
    buzzPushNotificationSessions.value = const {'community-1': 'session-2'};
    h.settle();
    buzzPushNotificationSessions.value = const {'community-1': 'session-1'};
    h.settle();
    h.encodeGate = null;
    held.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);

    expect(
      h.sent,
      hasLength(1),
      reason: 'facts confirmed before the sign-in started over are not shared',
    );
  });

  _exportTest('leaving a community still tells its sign-in what changed', (h) {
    final elsewhere = Community(
      id: 'community-2',
      name: 'Other',
      relayUrl: 'https://other.test',
      nsec: relayKeysOther().nsec,
      pushNotificationsEnabled: true,
      addedAt: DateTime.utc(2026),
    );
    h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(1));

    // A withdraws, and the user switches communities within the debounce.
    // The extension keeps showing this community's names, so the withdrawal
    // still goes to its sign-in. Its first write fails, so it goes again
    // ahead of the next share.
    h.relay.deliver(
      signedProjection(retractionTags(subjectA), createdAt: 2200),
    );
    h.settle();
    h.failures = 1;
    h.switchTo(elsewhere);
    expect(h.writeAttempts, 2);
    expect(h.sent, hasLength(1), reason: 'the farewell failed');
    h.settle(verifiedNamesPushExportDebounce * 2);

    expect(h.sent, hasLength(2));
    final farewell = h.sent.last;
    expect(farewell['communityId'], 'community-1');
    expect(farewell['notificationSessionId'], 'session-1');
    final head = (farewell['heads']! as List).single as Map;
    expect((head['event'] as Map)['created_at'], 2200);

    // Back here, the new sign-in is told the signer. The relay then rotates
    // it, which confirms no name yet, and the write telling the extension
    // fails before the user leaves again. The farewell has no names to
    // carry, but it still tells the sign-in, or the extension would keep
    // showing names the old signer confirmed.
    final directory = h.container.read(verifiedProfilesProvider.notifier);
    final config = h.container.read(relayConfigProvider);
    h.switchTo(h.community);
    h.settle(const Duration(minutes: 5));
    expect(h.sent, hasLength(3));
    expect(h.sent.last['communityId'], 'community-1');
    expect(h.sent.last['authority'], authority.pubkey);
    final other = VerifiedProfileAuthority(
      pubkey: relayKeysOther().public,
      multipleIssuers: false,
    );
    final rotating = h.sent.length;
    final reads = h.relay.holdReq();
    final queries = h.relay.holdQuery();
    h.failures = 99;
    h.discovery = discoveryDocument(other);
    h.settle(const Duration(minutes: 5));
    expect(directory.confirmedExport(config)?.authority, other.pubkey);
    expect(directory.confirmedExport(config)?.confirmations, isEmpty);
    expect(h.sent, hasLength(rotating), reason: 'the rotation write failed');
    h.failures = 0;
    h.switchTo(elsewhere);
    h.settle(verifiedNamesPushExportDebounce * 2);

    expect(h.sent, hasLength(rotating + 1));
    final rotation = h.sent.last;
    expect(rotation['communityId'], 'community-1');
    expect(rotation['authority'], other.pubkey);
    expect(rotation['heads'] as List, isEmpty);
    expect(rotation['absent'] as List, isEmpty);

    // Back again, the relay rotates back before this sign-in is told
    // anything, and the user leaves. The farewell still tells it, since it
    // may hold another signer's names from before.
    h.failures = 99;
    h.switchTo(h.community);
    h.discovery = discoveryDocument(authority);
    h.settle(const Duration(minutes: 5));
    expect(directory.confirmedExport(config)?.authority, authority.pubkey);
    expect(directory.confirmedExport(config)?.confirmations, isEmpty);
    expect(h.sent, hasLength(rotating + 1), reason: 'nothing was told');
    h.failures = 0;
    h.switchTo(elsewhere);
    h.settle(verifiedNamesPushExportDebounce * 2);

    expect(h.sent, hasLength(rotating + 2));
    expect(h.sent.last['communityId'], 'community-1');
    expect(h.sent.last['authority'], authority.pubkey);
    expect(h.sent.last['heads'] as List, isEmpty);
    reads.complete();
    queries.complete();

    // Back again, the relay turns the feature off, and discovery fails
    // before the extension hears it. Nothing confirmed is left to hand over,
    // but the disable still goes.
    h.switchTo(h.community);
    h.settle(verifiedNamesPushExportDebounce * 2);
    final disabling = h.sent.length;
    h.failures = 99;
    h.discovery = <String, Object>{};
    h.settle(const Duration(minutes: 5));
    h.discoveryUnavailable = true;
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    expect(directory.confirmedExport(config), isNull);
    expect(h.sent, hasLength(disabling), reason: 'the disable write failed');
    h.failures = 0;
    h.switchTo(elsewhere);
    h.settle(verifiedNamesPushExportDebounce * 2);

    expect(h.sent, hasLength(disabling + 1));
    expect(h.sent.last['communityId'], 'community-1');
    expect(h.sent.last['disabled'], isTrue);
  });

  _exportTest('a failed farewell never goes out after newer names', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    h.relay.deliver(
      signedProjection(retractionTags(subjectA), createdAt: 2200),
    );
    h.settle();
    h.failures = 2;
    h.switchTo(null);
    expect(h.sent, hasLength(1), reason: 'the farewell failed');

    // The user is back before the next share, which sends the farewell
    // first. It fails again, and by then the sign-in has started over, so
    // it is dropped rather than sent after what the sign-in now shares.
    final gate = h.proofGate = Completer<void>();
    h.switchTo(h.community);
    h.settle(verifiedNamesPushExportDebounce * 2);
    h.settle(const Duration(minutes: 5));
    expect(h.writeAttempts, greaterThan(3));
    final heads = [
      for (final payload in h.sent.skip(1)) ...payload['heads']! as List,
    ];
    expect(heads, isEmpty, reason: 'nothing is confirmed since A withdrew');
    gate.complete();
    h.settle(const Duration(minutes: 5));

    // A renames, and the farewell telling this sign-in fails. The user comes
    // back within the debounce, a new connection confirms A's next name at
    // once, and the user leaves again before any share, so a newer farewell
    // goes while the failed one is still kept. The kept one goes first, and
    // if it fails again, the newer write drops it: it never lands after the
    // newer names.
    final elsewhere = Community(
      id: 'community-2',
      name: 'Other',
      relayUrl: 'https://other.test',
      nsec: relayKeysOther().nsec,
      pushNotificationsEnabled: true,
      addedAt: DateTime.utc(2026),
    );
    for (final (:failures, :renamed, :delivered) in [
      (failures: 1, renamed: 2300, delivered: [2300, 2400]),
      (failures: 2, renamed: 2500, delivered: [2600]),
    ]) {
      h.switchTo(h.community);
      unawaited(h.relay.session.reconnect());
      h.settle(const Duration(minutes: 5));
      h.relay.deliver(
        signedProjection(
          profileTags(subjectA, name: 'Ada $renamed'),
          createdAt: renamed,
        ),
      );
      h.settle();
      final from = h.sent.length;
      h.failures = failures;
      h.switchTo(elsewhere);
      h.relay.seed([
        signedProjection(
          profileTags(subjectA, name: 'Ada ${renamed + 100}'),
          createdAt: renamed + 100,
        ),
      ]);
      h.switchTo(h.community);
      unawaited(h.relay.session.reconnect());
      h.settle();
      h.switchTo(elsewhere);
      h.settle(verifiedNamesPushExportDebounce * 2);
      expect(
        [
          for (final payload in h.sent.skip(from))
            for (final head in payload['heads']! as List)
              ((head as Map)['event'] as Map)['created_at'],
        ],
        delivered,
        reason: 'a kept farewell never lands after newer names',
      );
    }
  });

  _exportTest(
    'a share queued before a switch never lands ahead of its farewell',
    (h) {
      final elsewhere = Community(
        id: 'community-2',
        name: 'Other',
        relayUrl: 'https://other.test',
        nsec: relayKeysOther().nsec,
        pushNotificationsEnabled: true,
        addedAt: DateTime.utc(2026),
      );
      h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
      h.start([subjectA]);
      h.settle(verifiedNamesPushExportDebounce);
      expect(h.sent, hasLength(1));

      // A rename is being written when A renames again, so the share for the
      // second rename waits behind that write.
      final held = h.shareGate = Completer<void>();
      for (final renamed in [2100, 2200]) {
        h.relay.deliver(
          signedProjection(
            profileTags(subjectA, name: 'Ada $renamed'),
            createdAt: renamed,
          ),
        );
        h.settle();
        h.settle(verifiedNamesPushExportDebounce);
      }
      expect(h.writeAttempts, 2, reason: 'the second share waits');

      // While it waits, the user leaves, so the farewell carrying the second
      // rename queues behind it, and comes back, where A renames again. The
      // waiting share must not send that newer name ahead of the farewell.
      h.switchTo(elsewhere);
      h.switchTo(h.community);
      unawaited(h.relay.session.reconnect());
      h.settle(const Duration(minutes: 5));
      h.relay.deliver(
        signedProjection(
          profileTags(subjectA, name: 'Ada 2300'),
          createdAt: 2300,
        ),
      );
      h.settle();
      h.shareGate = null;
      held.complete();
      h.settle(verifiedNamesPushExportDebounce * 2);

      expect(
        [
          for (final payload in h.sent)
            for (final head in payload['heads']! as List)
              ((head as Map)['event'] as Map)['created_at'],
        ],
        [2000, 2100, 2200, 2300],
        reason: 'the farewell lands ahead of newer names',
      );
    },
  );

  _exportTest('a kept farewell never replays after a share to its sign-in', (
    h,
  ) {
    // A rejoin is another community on the same relay and key, with a
    // sign-in of its own.
    final rejoined = Community(
      id: 'community-3',
      name: 'Rejoined',
      relayUrl: 'https://relay.test',
      nsec: h.relay.keys.nsec,
      pushNotificationsEnabled: true,
      addedAt: DateTime.utc(2026),
    );
    final elsewhere = Community(
      id: 'community-2',
      name: 'Other',
      relayUrl: 'https://other.test',
      nsec: relayKeysOther().nsec,
      pushNotificationsEnabled: true,
      addedAt: DateTime.utc(2026),
    );
    h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(1));

    // A renames, and the farewell telling this sign-in fails. A new
    // connection confirms A's names for the rejoined sign-in at once, and
    // its farewell fails too, before any share, so both are kept.
    h.relay.deliver(
      signedProjection(
        profileTags(subjectA, name: 'Ada 2100'),
        createdAt: 2100,
      ),
    );
    h.settle();
    h.failures = 1;
    h.switchTo(rejoined);
    unawaited(h.relay.session.reconnect());
    h.settle();
    h.failures = 1;
    h.switchTo(elsewhere);
    expect(h.sent, hasLength(1), reason: 'both farewells failed');
    expect(h.writeAttempts, 3);

    // The next share sends both again. This sign-in's fails once more, and
    // the user comes back to it while the rejoined one is still being
    // written. This sign-in's newer names then go out, and its kept farewell
    // must never land after them.
    final first = h.shareGate = Completer<void>();
    h.failures = 1;
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.writeAttempts, 4, reason: 'the first kept farewell waits');
    final second = h.shareGate = Completer<void>();
    first.complete();
    h.settle();
    expect(h.writeAttempts, 5, reason: 'the second kept farewell waits');
    h.switchTo(h.community);
    unawaited(h.relay.session.reconnect());
    h.settle(const Duration(minutes: 5));
    h.relay.deliver(
      signedProjection(
        profileTags(subjectA, name: 'Ada 2300'),
        createdAt: 2300,
      ),
    );
    h.settle();
    h.shareGate = null;
    second.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);

    final heads = [
      for (final payload in h.sent)
        if (payload['notificationSessionId'] == 'session-1')
          for (final head in payload['heads']! as List)
            ((head as Map)['event'] as Map)['created_at'],
    ];
    final after = heads.skipWhile((createdAt) => createdAt != 2300).toList();
    expect(after, [
      2300,
    ], reason: 'the kept farewell never lands after the newer names');
  }, sessions: const {'community-1': 'session-1', 'community-3': 'session-3'});

  _exportTest('a farewell goes only to a sign-in the extension still holds', (
    h,
  ) {
    h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);

    // A rename is being written when A withdraws and the user switches, so
    // the farewell waits for that write.
    final held = h.shareGate = Completer<void>();
    h.relay.deliver(
      signedProjection(profileTags(subjectA, name: 'Ada K'), createdAt: 2100),
    );
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.writeAttempts, 2);
    h.relay.deliver(
      signedProjection(retractionTags(subjectA), createdAt: 2200),
    );
    h.settle();
    h.switchTo(null);

    // The extension drops that sign-in before the farewell can go.
    buzzPushNotificationSessions.value = const {};
    h.settle();
    h.shareGate = null;
    held.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);
    expect(h.writeAttempts, 2, reason: 'nothing more goes to that sign-in');
  });

  _exportTest('a disable seen before a send goes out ahead of later names', (
    h,
  ) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent.single['disabled'], isFalse);

    // The relay turns the feature off, then on again before the next send:
    // the connection drops, so the disabled export is never flushed.
    h.discovery = <String, Object>{};
    h.settle(const Duration(minutes: 5));
    h.discovery = discoveryDocument(authority);
    h.relay.drop();
    h.settle(const Duration(seconds: 10));

    expect([for (final p in h.sent) p['disabled']], [false, true, false]);
    final names = h.sent.last;
    expect(names['heads']! as List, hasLength(1));
  });

  _exportTest('a coalesced signer rotation still reaches the receiver', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent.single['authority'], authority.pubkey);

    final heldShare = h.shareGate = Completer<void>();
    h.relay.deliver(
      signedProjection(profileTags(subjectA, name: 'Ada K'), createdAt: 2100),
    );
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.writeAttempts, 2);
    expect(h.sent, hasLength(1), reason: 'a names write is pending');

    final other = VerifiedProfileAuthority(
      pubkey: relayKeysOther().public,
      multipleIssuers: false,
    );
    h.discovery = discoveryDocument(other);
    h.settle(const Duration(minutes: 5));
    final directory = h.container.read(verifiedProfilesProvider.notifier);
    final config = h.container.read(relayConfigProvider);
    expect(directory.confirmedExport(config)?.authority, other.pubkey);

    h.discovery = discoveryDocument(authority);
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    expect(directory.confirmedExport(config)?.authority, authority.pubkey);
    expect(h.writeAttempts, 2, reason: 'writes are serialized');

    heldShare.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);
    final transitions = <Object?>[];
    for (final sent in h.sent) {
      final signer = sent['authority'];
      if (transitions.isEmpty || transitions.last != signer) {
        transitions.add(signer);
      }
    }
    expect(
      transitions,
      [authority.pubkey, other.pubkey, authority.pubkey],
      reason: 'this wire format needs the intervening authority to reset names',
    );
  });

  _exportTest('unavailable discovery does not cancel a confirmed disable', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent.single['disabled'], false);
    expect(h.sent.single['heads'] as List, hasLength(1));

    final heldShare = h.shareGate = Completer<void>();
    h.relay.deliver(
      signedProjection(profileTags(subjectA, name: 'Ada K'), createdAt: 2100),
    );
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.writeAttempts, 2);
    expect(h.sent, hasLength(1));

    h.discovery = <String, Object>{};
    h.settle(const Duration(minutes: 5));
    final directory = h.container.read(verifiedProfilesProvider.notifier);
    final config = h.container.read(relayConfigProvider);
    final disable = directory.confirmedExport(config, limit: 0);
    expect(disable?.disabled, true, reason: 'successful same-origin disable');

    h.discoveryUnavailable = true;
    final readsBeforeDrop = h.discoveryReads;
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    expect(h.discoveryReads, readsBeforeDrop + 1);
    expect(directory.confirmedExport(config), isNull);
    expect(h.writeAttempts, 2, reason: 'the writer is still busy');
    final requests = (h.discoveryReads, h.relay.reqs.length);

    heldShare.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);
    expect((h.discoveryReads, h.relay.reqs.length), requests);
    final clears = h.sent.where((p) => p['disabled'] == true);
    expect(
      clears.map((p) => p['authorityConfirmedAt']),
      [disable!.authorityConfirmedAt],
      reason:
          'deliver the existing clear without turning a failed read into a fact',
    );
    expect(clears.single['heads'] as List, isEmpty);
    expect(clears.single['absent'] as List, isEmpty);
    expect(clears.single['notificationSessionId'], 'session-1');
  });

  _exportTest('a queued positive does not follow a newer disable', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent.single['authority'], authority.pubkey);

    final heldShare = h.shareGate = Completer<void>();
    h.relay.deliver(
      signedProjection(profileTags(subjectA, name: 'Ada K'), createdAt: 2100),
    );
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    final other = VerifiedProfileAuthority(
      pubkey: relayKeysOther().public,
      multipleIssuers: false,
    );
    h.discovery = discoveryDocument(other);
    h.settle(const Duration(minutes: 5));
    final directory = h.container.read(verifiedProfilesProvider.notifier);
    final config = h.container.read(relayConfigProvider);
    expect(directory.confirmedExport(config)?.authority, other.pubkey);

    h.discovery = discoveryDocument(authority);
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    expect(
      directory.confirmedExport(config)?.confirmations.single.head?.createdAt,
      2100,
    );
    final heldReset = h.shareGate = Completer<void>();
    heldShare.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);
    expect(
      h.writeAttempts,
      3,
      reason: 'the intermediate authority write is held',
    );
    expect(h.sent, hasLength(2));

    h.discovery = <String, Object>{};
    h.relay.drop();
    h.settle(const Duration(seconds: 10));
    expect(directory.confirmedExport(config, limit: 0)?.disabled, true);

    heldReset.complete();
    h.settle(verifiedNamesPushExportDebounce * 2);
    expect(h.sent.skip(2).map((p) => p['authority']), [
      other.pubkey,
      null,
    ], reason: 'do not start the stale positive after a known disable');
    expect(h.sent.last['disabled'], true);
  });

  _exportTest('a failed share is sent again on the next change', (h) {
    h.failures = 1;
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, isEmpty);

    h.settle(const Duration(minutes: 5));
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(1));
  });

  _exportTest(
    'a new notification session cannot inherit the prior authority observation',
    (h) {
      h.relay.seed([signedProjection(profileTags(subjectA))]);
      h.start([subjectA]);
      h.settle(verifiedNamesPushExportDebounce);
      expect(h.sent.single['notificationSessionId'], 'session-1');

      buzzPushNotificationSessions.value = const {'community-1': 'session-2'};
      h.settle(verifiedNamesPushExportDebounce);
      expect(h.sent.map((p) => p['notificationSessionId']), [
        'session-1',
      ], reason: 'the old discovery result was not confirmed under session-2');
    },
  );

  _exportTest(
    'a proof started for a previous native session cannot name a sender in the next session',
    (h) {
      final old = signedProjection(profileTags(subjectA));
      h.relay.seed([old]);
      final gate = h.proofGate = Completer<void>();
      h.start([subjectA]);
      expect(h.proofAttempts, 1);
      expect(h.sent, isEmpty);

      buzzPushNotificationSessions.value = const {'community-1': 'session-2'};
      gate.complete();
      h.settle(verifiedNamesPushExportDebounce * 2);
      final newSessionHeads = [
        for (final payload in h.sent)
          if (payload['notificationSessionId'] == 'session-2')
            ...payload['heads']! as List<Object?>,
      ];
      expect(
        newSessionHeads,
        isEmpty,
        reason: 'a new receipt is not a new sender confirmation',
      );
    },
  );

  _exportTest('nothing is shared before the extension confirms a session', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, isEmpty);
    expect(h.proofAttempts, 1);
    final requests = h.relay.reqs.length;

    // No proof work for a label began under this receipt.
    buzzPushNotificationSessions.value = const {'community-1': 'session-1'};
    h.settle(verifiedNamesPushExportDebounce * 2);
    expect(
      h.relay.reqs.length,
      requests,
      reason: 'receipts do not reread names',
    );
    final earlierHeads = [
      for (final p in h.sent) ...p['heads']! as List<Object?>,
    ];
    expect(
      earlierHeads,
      isEmpty,
      reason: 'a first receipt does not authorize relabeling earlier proof',
    );

    // The first discovery refresh after the late receipt confirms the signer
    // under it, but no name: the frame carries the signer and no heads, and
    // the extension keeps the labels it already holds for this sign-in until
    // a frame with names arrives.
    h.settle(const Duration(minutes: 5));
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.discoveryReads, greaterThan(1), reason: 'discovery was refreshed');
    final refresh = h.sent.single;
    expect(refresh['notificationSessionId'], 'session-1');
    expect(refresh['authority'], authority.pubkey);
    expect(refresh['disabled'], isFalse);
    expect(
      refresh['heads'],
      isEmpty,
      reason: 'the refresh names no one, so it is no new window',
    );
    expect(refresh['absent'], isEmpty);
  }, sessions: const {});

  _exportTest('export reuses foreground discovery, lookups, and proofs', (h) {
    (int, int, int) traffic(_Harness run) =>
        (run.discoveryReads, run.relay.reqs.length, run.proofAttempts);

    (int, int, int) exercise(_Harness run, {required bool export}) {
      buzzPushNotificationSessions.value = const {};
      run.relay.seed([signedProjection(profileTags(subjectA))]);
      run.start(const [], export: export);
      run.settle(verifiedNamesPushExportDebounce);
      expect(traffic(run), (0, 0, 0));
      run.container.read(verifiedProfilesProvider.notifier).track([subjectA]);
      run.settle();
      final beforeReceipt = traffic(run);
      expect(beforeReceipt, (1, 1, 1));

      buzzPushNotificationSessions.value = const {'community-1': 'session-1'};
      run.settle(verifiedNamesPushExportDebounce * 2);
      expect(traffic(run), beforeReceipt);
      buzzPushNotificationSessions.value = const {'community-1': 'session-2'};
      run.settle(verifiedNamesPushExportDebounce * 2);
      expect(traffic(run), beforeReceipt);

      run.settle(const Duration(minutes: 5));
      run.relay.deliver(
        signedProjection(retractionTags(subjectA), createdAt: 2200),
      );
      run.settle();
      run.settle(verifiedNamesPushExportDebounce * 2);
      return traffic(run);
    }

    final control = _Harness(h.async);
    final withoutExport = exercise(control, export: false);
    control.container.dispose();
    final withExport = exercise(h, export: true);
    expect(withExport, withoutExport);
    expect(withExport, (2, 1, 2));
    expect(h.sent.last['notificationSessionId'], 'session-2');
    expect(h.sent.last['heads'] as List, hasLength(1));
  });

  _exportTest('nothing is shared while notifications are off', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, isEmpty);
  }, pushNotificationsEnabled: false);

  _exportTest('an unconfirmed opt-out keeps getting corrections', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA), createdAt: 2000)]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(1));

    // Turning notifications off keeps the sign-in until the relay confirms
    // the opt-out, and the extension can still show notifications meanwhile.
    h.switchTo(
      h.community.copyWith(
        pushNotificationsEnabled: false,
        pushSubscriptionState: h.community.pushSubscriptionState
            .withPendingTombstone(1),
      ),
    );
    h.relay.deliver(
      signedProjection(retractionTags(subjectA), createdAt: 2200),
    );
    h.settle(); // Let the relay event arrive before timing the debounce.
    h.settle(verifiedNamesPushExportDebounce);
    expect(
      h.sent,
      hasLength(2),
      reason: 'the withdrawal reaches the extension',
    );
    final head = (h.sent.last['heads']! as List).single as Map;
    expect((head['event'] as Map)['created_at'], 2200);
    expect(h.sent.last['notificationSessionId'], 'session-1');

    // Once the relay confirms the opt-out, the community leaves the
    // extension's snapshot, and with it its notification session.
    h.switchTo(
      h.community.copyWith(
        pushNotificationsEnabled: false,
        pushSubscriptionState: const BuzzPushLeaseSubscriptionState.desired(),
      ),
    );
    buzzPushNotificationSessions.value = const {};
    h.relay.deliver(signedProjection(profileTags(subjectA), createdAt: 2400));
    h.settle();
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, hasLength(2), reason: 'a confirmed opt-out gets nothing');
  });

  _exportTest('nothing is shared for a community the session does not follow', (
    h,
  ) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, isEmpty);
  }, relayUrl: 'https://other.test');

  _exportTest('nothing is shared off iOS', (h) {
    h.relay.seed([signedProjection(profileTags(subjectA))]);
    h.start([subjectA]);
    h.settle(verifiedNamesPushExportDebounce);
    expect(h.sent, isEmpty);
  }, platform: TargetPlatform.android);
}
