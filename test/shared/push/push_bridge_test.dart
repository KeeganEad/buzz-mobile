import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/hosted/hosted_environment.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/push/push_bridge.dart';
import 'package:buzz/shared/push/ios_push_lifecycle.dart';
import 'package:buzz/shared/push/push_subscription.dart';
import 'package:buzz/shared/relay/relay_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _channel = MethodChannel('buzz/push');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    apnsDeviceToken.value = null;
    apnsRegistrationError.value = null;
    iosPushFailureReason.value = null;
    iosPushRetry.value = 0;
    pushEndpointGrants.value = const [];
    pushEndpointGrantError.value = null;
    pushCommunitySnapshotError.value = null;
    pushLeaseCleanupError.value = null;
    pendingPushNotificationLink.value = null;
    installBuzzPushMethodHandler();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    FlutterSecureStorage.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = null;
  });

  test('captures APNs token success and clears the previous error', () async {
    apnsRegistrationError.value = 'old error';
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _channel.name,
          _channel.codec.encodeMethodCall(
            const MethodCall('apnsTokenChanged', {'token': '01ab'}),
          ),
          (_) {},
        );
    expect(apnsDeviceToken.value, '01ab');
    expect(apnsRegistrationError.value, isNull);
  });

  test(
    'starts native permission and APNs registration without a result gate',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            expect(call.method, 'startRegistration');
            return null;
          });

      await startBuzzPushRegistration();
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    test('purges and restores age-restricted notifications on '
        '${platform.name}', () async {
      debugDefaultTargetPlatformOverride = platform;
      final methods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            methods.add(call.method);
            expect(call.arguments, isNull);
            return null;
          });

      await purgeAgeRestrictedBuzzNotifications();
      await restoreAgeRestrictedBuzzNotifications();

      expect(methods, [
        'purgeAgeRestrictedNotifications',
        'restoreAgeRestrictedNotifications',
      ]);
    });
  }

  test('reads and exposes persisted endpoint grants on iOS', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
      expect(call.method, 'endpointGrants');
      expect(call.arguments, {
        'gatewayUrl': Env.pushGatewayUrl,
        'pushLifecycleEpoch': 'epoch-one',
      });
      return [_grantMap('opaque-grant')];
    });

    final grants = await readBuzzPushEndpointGrants();

    expect(grants, hasLength(1));
    expect(grants.single.relayOrigin, 'wss://relay.example');
    expect(grants.single.relayPubkey, 'a' * 64);
    expect(grants.single.installationId, 'c' * 32);
    expect(grants.single.endpointGrant, 'opaque-grant');
    expect(grants.single.endpointHash, 'b' * 64);
    expect(grants.single.endpointEpoch, 1);
    expect(grants.single.generation, 1);
    expect(grants.single.expiresAt, 1752624000);
    expect(pushEndpointGrants.value.single.endpointGrant, 'opaque-grant');
    expect(pushEndpointGrantError.value, isNull);
  });

  test(
    'debug enrollment carries the configured relay and gateway URLs',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final methods = <String>[];
      final enrollmentArguments = <Object?>[];
      final snapshotArguments = <Object?>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        methods.add(call.method);
        if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
        if (call.method == 'enrollPush') {
          enrollmentArguments.add(call.arguments);
          return _grantMap('new-grant');
        }
        if (call.method == 'endpointGrants') {
          return [_grantMap('new-grant')];
        }
        if (call.method == 'syncPushSnapshot') {
          if ((call.arguments as Map)['section'] == 'communities') {
            snapshotArguments.add(call.arguments);
          }
          return null;
        }
        fail('Unexpected method ${call.method}');
      });

      final firstGrant = await enrollBuzzPush(
        'wss://relay.example/',
        'https://gateway-one.example/',
      );
      final secondGrant = await enrollBuzzPush(
        'wss://relay.example/',
        'https://gateway-two.example/',
        communitiesForSnapshotRefresh: [
          Community(
            id: 'community-id',
            name: 'Community',
            relayUrl: 'wss://relay.example/',
            pubkey: 'd' * 64,
            pushNotificationsEnabled: true,
            addedAt: DateTime.fromMillisecondsSinceEpoch(0),
          ),
        ],
      );

      expect(firstGrant!.endpointGrant, 'new-grant');
      expect(secondGrant!.endpointGrant, 'new-grant');
      expect(enrollmentArguments, [
        {
          'relayUrl': 'wss://relay.example/',
          'gatewayUrl': 'https://gateway-one.example/',
          'pushLifecycleEpoch': 'epoch-one',
        },
        {
          'relayUrl': 'wss://relay.example/',
          'gatewayUrl': 'https://gateway-two.example/',
          'pushLifecycleEpoch': 'epoch-one',
        },
      ]);
      expect(methods, [
        'resolvePushLifecycle',
        'enrollPush',
        'resolvePushLifecycle',
        'resolvePushLifecycle',
        'endpointGrants',
        'resolvePushLifecycle',
        'resolvePushLifecycle',
        'resolvePushLifecycle',
        'enrollPush',
        'resolvePushLifecycle',
        'resolvePushLifecycle',
        'endpointGrants',
        'resolvePushLifecycle',
        'syncPushSnapshot',
        'resolvePushLifecycle',
        'resolvePushLifecycle',
        'resolvePushLifecycle',
        'syncPushSnapshot',
        'resolvePushLifecycle',
      ]);
      expect(snapshotArguments, [
        {
          'section': 'communities',
          'communities': [
            {
              'id': 'community-id',
              'name': 'Community',
              'relayUrl': 'wss://relay.example/',
              'pubkey': 'd' * 64,
              'policies': <Object?>[],
            },
          ],
          'signingKeys': <String, String>{},
          'pushLifecycleEpoch': 'epoch-one',
        },
      ]);
      expect(pushEndpointGrants.value.single.endpointGrant, 'new-grant');
    },
  );

  test('delayed enrollment cannot restore credentials after a newer membership '
      'export, even if its stale policies would fail', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    for (final signOut in [false, true]) {
      for (final stalePoliciesFail in [false, true]) {
        final enrollmentStarted = Completer<void>();
        final enrollmentReply = Completer<Map<String, Object>>();
        final shared = <Map<dynamic, dynamic>>[];
        final stale = _snapshotCommunity(
          'removed',
        ).copyWith(pushLifecycleEpoch: stalePoliciesFail ? 'old-epoch' : null);
        final joined = _snapshotCommunity('joined').copyWith(
          nsec: nostr.Nip19.encode(
            prefix: nostr.Nip19Prefix.nsec,
            data: '2' * 64,
          ),
        );
        final current = signOut ? <Community>[] : [joined];
        final currentKeys = signOut ? <String, String>{} : {'joined': '2' * 64};
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_channel, (call) async {
              if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
              if (call.method == 'enrollPush') {
                enrollmentStarted.complete();
                return enrollmentReply.future;
              }
              if (call.method == 'endpointGrants') {
                return [_grantMap('late-grant')];
              }
              expect(call.method, 'syncPushSnapshot');
              shared.add(call.arguments as Map);
              return null;
            });

        final enrollment = enrollBuzzPush(
          'wss://relay.example/',
          'https://gateway.example/',
          communitiesForSnapshotRefresh: [stale],
        );
        await enrollmentStarted.future;
        await registerBuzzPushCommunitySnapshot(current);
        final writesBeforeReply = shared.length;
        expect(shared.last['signingKeys'], currentKeys);

        enrollmentReply.complete(_grantMap('late-grant'));
        final grant = await enrollment;

        expect(grant!.endpointGrant, 'late-grant');
        expect(pushEndpointGrants.value.single.endpointGrant, 'late-grant');
        expect(shared, hasLength(writesBeforeReply));
        expect(shared.last['signingKeys'], currentKeys);
        expect(pushCommunitySnapshotError.value, isNull);
      }
    }
  });

  test(
    'native lifecycle failure never replays grants or starts enrollment',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final methods = <String>[];
      Object? failure;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            methods.add(call.method);
            if (call.method == 'resolvePushLifecycle') {
              if (failure != null) throw failure;
              return _lifecycleMap();
            }
            if (call.method == 'endpointGrants') {
              return [_grantMap('old-grant')];
            }
            fail('Unexpected method ${call.method}');
          });
      await readBuzzPushEndpointGrants();
      expect(pushEndpointGrants.value.single.endpointGrant, 'old-grant');

      for (final error in [
        PlatformException(code: 'keychain_unavailable'),
        MissingPluginException('lifecycle unavailable'),
      ]) {
        failure = error;
        methods.clear();
        await expectLater(readBuzzPushEndpointGrants(), throwsA(anything));
        expect(pushEndpointGrants.value, isEmpty);
        expect(pushEndpointGrantError.value, isNotNull);
        await expectLater(
          enrollBuzzPush('wss://relay.example/', 'https://gateway.example/'),
          throwsA(anything),
        );
        expect(methods, ['resolvePushLifecycle', 'resolvePushLifecycle']);
        expect(iosPushFailureReason.value, buzzIosPushFailure(error).reason);
      }
    },
  );

  test('an epoch change during native work never exposes its grant', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final methods = <String>[];
    for (final operation in ['endpointGrants', 'enrollPush']) {
      var epoch = 'epoch-one';
      methods.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            methods.add(call.method);
            if (call.method == 'resolvePushLifecycle') {
              return _lifecycleMap(epoch: epoch);
            }
            expect(call.method, operation);
            expect((call.arguments as Map)['pushLifecycleEpoch'], 'epoch-one');
            // Native has awaited enrollment / storage while continuity changes.
            epoch = 'epoch-two';
            return operation == 'endpointGrants'
                ? [_grantMap('stale-grant')]
                : _grantMap('stale-grant');
          });
      await expectLater(
        operation == 'endpointGrants'
            ? readBuzzPushEndpointGrants()
            : enrollBuzzPush(
                'wss://relay.example/',
                'https://gateway.example/',
              ),
        throwsA(isA<IosPushLifecycleException>()),
      );
      expect(pushEndpointGrants.value, isEmpty);
      expect(methods, [
        'resolvePushLifecycle',
        operation,
        'resolvePushLifecycle',
      ]);
    }
  });

  test(
    'unavailable startup suppresses policy but maintains signing keys',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final community = _snapshotCommunity('visible');
      final shared = <Object?>[];
      final methods = <String>[];
      for (final missingPlugin in [false, true]) {
        for (final maintenanceFails in [false, true]) {
          methods.clear();
          shared.clear();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_channel, (call) async {
                methods.add(call.method);
                if (call.method == 'resolvePushLifecycle') {
                  if (missingPlugin) {
                    throw MissingPluginException('unavailable');
                  }
                  throw PlatformException(code: 'keychain_unavailable');
                }
                expect(call.method, 'syncPushSnapshot');
                shared.add(call.arguments);
                if (maintenanceFails &&
                    (call.arguments as Map)['section'] == 'communities') {
                  throw PlatformException(code: 'maintenance');
                }
                return null;
              });
          await expectLater(
            registerBuzzPushCommunitySnapshot([community]),
            throwsA(
              missingPlugin
                  ? isA<MissingPluginException>()
                  : isA<PlatformException>().having(
                      (error) => error.code,
                      'code',
                      'keychain_unavailable',
                    ),
            ),
          );
          expect(shared, [
            {
              'section': 'signingKeys',
              'signingKeys': {'visible': '1' * 64},
            },
            {
              'section': 'communities',
              'communities': <Object?>[],
              'signingKeys': {'visible': '1' * 64},
            },
          ]);
          expect(methods.last, 'syncPushSnapshot');
          expect(methods, [
            'syncPushSnapshot',
            'resolvePushLifecycle',
            'syncPushSnapshot',
          ]);
        }
      }
    },
  );

  test('snapshot prepares hidden memberships before partial legacy adoption '
      'and never trusts a portable policy over the overlay', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final visible = _snapshotCommunity('visible');
    final hidden = _snapshotCommunity('hidden');
    FlutterSecureStorage.setMockInitialValues({
      'buzz_communities': jsonEncode([visible.toJson(), hidden.toJson()]),
    });
    final shared = <Map<dynamic, dynamic>>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
          expect(call.method, 'syncPushSnapshot');
          if ((call.arguments as Map)['section'] == 'communities') {
            shared.add(call.arguments as Map);
          }
          return null;
        });

    await registerBuzzPushCommunitySnapshot([visible]);
    final preparedHidden = await iosPushLifecycle.prepare(hidden);
    expect(
      preparedHidden.pushLeaseInstallationId,
      hidden.pushLeaseInstallationId,
    );
    expect(preparedHidden.pushSubscriptionState.acceptedGeneration, 7);
    expect(shared.single['pushLifecycleEpoch'], 'epoch-one');
    final firstPolicy =
        ((shared.single['communities'] as List).single as Map)['policies'];
    expect(firstPolicy, isNotEmpty);

    await registerBuzzPushCommunitySnapshot([
      visible.copyWith(
        pushSubscriptionState: const BuzzPushLeaseSubscriptionState.desired(),
        pushLeaseInstallationId: 'f' * 32,
      ),
    ]);
    expect(
      ((shared.last['communities'] as List).single as Map)['policies'],
      firstPolicy,
    );

    // A runtime object from an old epoch is rejected, not silently re-prepared.
    await expectLater(
      registerBuzzPushCommunitySnapshot([
        visible,
        preparedHidden.copyWith(pushLifecycleEpoch: 'old-epoch'),
      ]),
      throwsA(isA<IosPushLifecycleException>()),
    );
    expect(shared.last['communities'], isEmpty);
    expect(shared.last.containsKey('pushLifecycleEpoch'), isFalse);
  });

  test('quarantined legacy opt-outs preserve healthy policies and every key '
      'without authorizing old cleanup', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final healthy = _snapshotCommunity('visible');
    final baseline = _snapshotCommunity('pending');
    final optedOut = _snapshotCommunity(
      'disabled',
    ).copyWith(pushNotificationsEnabled: false);
    for (final cursorOnly in [false, true]) {
      final pending = baseline.copyWith(
        pushNotificationsEnabled: false,
        pushSubscriptionState: cursorOnly
            ? baseline.pushSubscriptionState.withReservedGeneration(10)
            : baseline.pushSubscriptionState.withPendingTombstone(10),
      );
      final communities = [healthy, pending, optedOut];
      FlutterSecureStorage.setMockInitialValues({
        'buzz_communities': jsonEncode([
          for (final community in communities) community.toJson(),
        ]),
      });
      pushLeaseCleanupError.value = null;
      final shared = <Map<dynamic, dynamic>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
            // Neither enrollment nor a cleanup request may escape this path.
            expect(call.method, 'syncPushSnapshot');
            shared.add(call.arguments as Map);
            return null;
          });

      await registerBuzzPushCommunitySnapshot(communities);

      final keys = {
        for (final community in communities) community.id: '1' * 64,
      };
      expect(shared.first, {'section': 'signingKeys', 'signingKeys': keys});
      final policy = shared.where((call) => call['section'] == 'communities');
      expect(policy, hasLength(1));
      expect(policy.single['pushLifecycleEpoch'], 'epoch-one');
      expect(policy.single['signingKeys'], keys);
      final exported = (policy.single['communities'] as List).cast<Map>();
      expect(exported.map((community) => community['id']), ['visible']);
      expect(exported.single['policies'], isNotEmpty);
      expect(pushLeaseCleanupError.value, contains('Pre-overlay cleanup'));
      expect(pushCommunitySnapshotError.value, isNull);

      final quarantined = await iosPushLifecycle.quarantined();
      expect(quarantined, hasLength(1));
      expect(
        quarantined.single.state.toJson(),
        Community.fromJson(pending.toJson()).pushSubscriptionState.toJson(),
      );
      final prepared = await iosPushLifecycle.prepare(pending);
      await expectLater(
        iosPushLifecycle.authorizeAddress(
          prepared.pubkey!,
          prepared.relayUrl,
          prepared.pushLeaseInstallationId!,
          expectedEpoch: prepared.pushLifecycleEpoch,
        ),
        throwsA(isA<IosPushLifecycleQuarantined>()),
      );
    }
  });

  test('native, storage and stale-epoch failures are not mistaken for '
      'individual quarantine', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final healthy = _snapshotCommunity('visible');
    final baseline = _snapshotCommunity('pending');
    final pending = baseline.copyWith(
      pushNotificationsEnabled: false,
      pushSubscriptionState: baseline.pushSubscriptionState
          .withPendingTombstone(10),
    );
    for (final failure in ['native', 'storage', 'epoch']) {
      FlutterSecureStorage.setMockInitialValues({});
      var failing = false;
      var resolutions = 0;
      final shared = <Map<dynamic, dynamic>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'resolvePushLifecycle') {
              if (failing && ++resolutions == 2) {
                switch (failure) {
                  case 'native':
                    throw PlatformException(code: 'keychain_unavailable');
                  case 'storage':
                    await const FlutterSecureStorage().write(
                      key: SecureIosPushLifecycleStore.storageKey,
                      value: '{',
                    );
                  case 'epoch':
                    return _lifecycleMap(epoch: 'epoch-two');
                }
              }
              return _lifecycleMap();
            }
            expect(call.method, 'syncPushSnapshot');
            shared.add(call.arguments as Map);
            return null;
          });
      final prepared = await iosPushLifecycle.prepareAll([pending, healthy]);
      failing = true;

      await expectLater(
        registerBuzzPushCommunitySnapshot(prepared),
        throwsA(switch (failure) {
          'native' => isA<PlatformException>(),
          'storage' => isA<FormatException>(),
          _ => isA<IosPushLifecycleException>(),
        }),
      );

      expect(shared.first, {
        'section': 'signingKeys',
        'signingKeys': {'visible': '1' * 64, 'pending': '1' * 64},
      });
      final policies = shared.where((call) => call['section'] == 'communities');
      expect(policies, hasLength(1));
      expect(policies.single['communities'], isEmpty);
      expect(policies.single.containsKey('pushLifecycleEpoch'), isFalse);
    }
  });

  test('a community that opted out enrolls nothing', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final methods = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          methods.add(call.method);
          return null;
        });

    final grant = await enrollBuzzPush(
      'wss://relay.example/',
      'https://gateway.example/',
      stillWanted: () => false,
    );

    expect(grant, isNull);
    expect(methods, isEmpty);
  });

  test(
    'iOS enrollment exposes sanitized refusals and clears on success',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final reporter = _RecordingDiagnostics();
      Object? failure;
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
            if (call.method == 'enrollPush') {
              calls++;
              if (failure != null) throw failure;
              return _grantMap('new-grant');
            }
            if (call.method == 'endpointGrants') {
              return [_grantMap('new-grant')];
            }
            fail('Unexpected method ${call.method}');
          });
      pushUnavailableReason.value = 'Android reason unchanged';
      addTearDown(() => pushUnavailableReason.value = null);
      for (final error in [
        PlatformException(
          code: 'push_gateway_rejected',
          message: 'private-response-body',
          details: {'status': 409, 'body': 'private-response-body'},
        ),
        PlatformException(
          code: 'push_gateway_rejected',
          details: {'status': 403},
        ),
        PlatformException(code: 'dev_enrollment_failed'),
      ]) {
        failure = error;
        await expectLater(
          enrollBuzzPush(
            'wss://relay.example/',
            'https://gateway.example/',
            diagnostics: reporter,
          ),
          throwsA(isA<PlatformException>()),
        );
        expect(iosPushFailureReason.value, buzzIosPushFailure(error).reason);
        expect(
          iosPushFailureReason.value,
          isNot(contains('private-response-body')),
        );
        expect(pushUnavailableReason.value, 'Android reason unchanged');
      }
      expect(calls, 3);
      expect(reporter.operations, isEmpty);
      final retry = iosPushRetry.value;
      retryIosPushSetup();
      expect(iosPushFailureReason.value, isNull);
      expect(iosPushRetry.value, retry + 1);
      iosPushFailureReason.value = 'Previous failure';
      failure = null;
      await enrollBuzzPush('wss://relay.example/', 'https://gateway.example/');
      expect(iosPushFailureReason.value, isNull);
      expect(calls, 4);
    },
  );

  test('a gateway reply the app cannot read is reported and still fails '
      'enrollment', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
          throw PlatformException(code: 'gateway_response_invalid');
        });
    final reporter = _RecordingDiagnostics();

    await expectLater(
      enrollBuzzPush(
        'wss://relay.example/',
        'https://gateway.example/',
        diagnostics: reporter,
      ),
      throwsA(isA<PlatformException>()),
    );

    expect(reporter.operations, [DiagnosticOperation.pushGatewayResponse]);
  });

  test('routine enrollment failures are not reported', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final reporter = _RecordingDiagnostics();

    for (final code in [
      'dev_enrollment_failed',
      'missing_apns_token',
      'enrollment_in_progress',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'resolvePushLifecycle') return _lifecycleMap();
            throw PlatformException(code: code);
          });
      await expectLater(
        enrollBuzzPush(
          'wss://relay.example/',
          'https://gateway.example/',
          diagnostics: reporter,
        ),
        throwsA(isA<PlatformException>()),
      );
    }

    expect(reporter.operations, isEmpty);
  });

  test('shares and clears the hosted session with the extension', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final shared = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          expect(call.method, 'syncPushSnapshot');
          shared.add(call.arguments);
          return null;
        });

    for (final credential in ['session-credential', null]) {
      await shareHostedSessionWithNotifications(
        origin: Uri.parse('https://app.example'),
        credential: credential,
        relayDomains: const ['communities.example'],
        communityDomain: 'communities.example',
      );
    }

    expect(shared, [
      for (final credential in ['session-credential', null])
        {
          'section': 'hostedSession',
          'origin': 'https://app.example',
          'credential': credential,
          'relayDomains': ['communities.example'],
          'communityDomain': 'communities.example',
        },
    ]);
  });

  test(
    'a build without hosted relay auth clears a shared hosted session',
    () async {
      expect(HostedRelayAuth.configured && HostedEnvironment.enabled, isFalse);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final shared = <Object?>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            shared.add((call.arguments as Map)['credential']);
            return null;
          });
      final container = ProviderContainer();
      addTearDown(container.dispose);

      // A copy an earlier flag-on build shared is removed instead of kept.
      await container.read(builderlabAccountProvider).onSessionChanged!('live');
      expect(shared, [null]);
    },
  );

  test('exposes APNs registration failure', () async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _channel.name,
          _channel.codec.encodeMethodCall(
            const MethodCall('apnsRegistrationFailed', {'message': 'denied'}),
          ),
          (_) {},
        );
    expect(apnsRegistrationError.value, 'denied');
  });

  test('routes a warm notification response with opaque IDs', () async {
    final response = Completer<ByteData?>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _channel.name,
          _channel.codec.encodeMethodCall(
            MethodCall('notificationOpened', {
              'eventId': 'MESSAGE-ID',
              'communityId': 'community-id',
              'channelId': 'CHANNEL/GENERAL',
            }),
          ),
          response.complete,
        );

    final envelope = await response.future;
    expect(envelope, isNotNull);
    expect(_channel.codec.decodeEnvelope(envelope!), 'handled');
    expect(
      pendingPushNotificationLink.value,
      MessageDeepLink(
        communityId: 'community-id',
        channelId: 'CHANNEL/GENERAL',
        messageId: 'MESSAGE-ID',
      ),
    );
  });

  test(
    'preserves the exact reply and containing thread on a warm tap',
    () async {
      final response = Completer<ByteData?>();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            _channel.name,
            _channel.codec.encodeMethodCall(
              const MethodCall('notificationOpened', {
                'eventId': 'older-reply',
                'communityId': 'community-id',
                'channelId': 'channel-id',
                'threadRootId': 'direct-parent',
              }),
            ),
            response.complete,
          );
      expect(
        _channel.codec.decodeEnvelope((await response.future)!),
        'handled',
      );
      expect(
        pendingPushNotificationLink.value,
        const MessageDeepLink(
          communityId: 'community-id',
          channelId: 'channel-id',
          messageId: 'older-reply',
          threadRootId: 'direct-parent',
        ),
      );
    },
  );

  for (final invalidThread in ['', 42]) {
    test('rejects malformed thread ID $invalidThread', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            _channel,
            (_) async => {
              'eventId': 'reply',
              'communityId': 'community',
              'channelId': 'channel',
              'threadRootId': invalidThread,
            },
          );
      await syncPendingBuzzPushNotificationResponse();
      expect(pendingPushNotificationLink.value, isNull);
    });
  }

  test('rejects a notification response with an empty channel ID', () async {
    final response = Completer<ByteData?>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _channel.name,
          _channel.codec.encodeMethodCall(
            MethodCall('notificationOpened', {
              'eventId': 'message-id',
              'communityId': 'community-id',
              'channelId': '',
            }),
          ),
          response.complete,
        );

    final envelope = await response.future;
    expect(envelope, isNotNull);
    expect(_channel.codec.decodeEnvelope(envelope!), 'ignored');
    expect(pendingPushNotificationLink.value, isNull);
  });

  test(
    'rejects a notification response with a non-string message ID',
    () async {
      final response = Completer<ByteData?>();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            _channel.name,
            _channel.codec.encodeMethodCall(
              MethodCall('notificationOpened', {
                'eventId': 42,
                'communityId': 'community-id',
                'channelId': 'channel-id',
              }),
            ),
            response.complete,
          );

      final envelope = await response.future;
      expect(envelope, isNotNull);
      expect(_channel.codec.decodeEnvelope(envelope!), 'ignored');
      expect(pendingPushNotificationLink.value, isNull);
    },
  );

  test('rejects a notification response with an absent message ID', () async {
    final response = Completer<ByteData?>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          _channel.name,
          _channel.codec.encodeMethodCall(
            const MethodCall('notificationOpened', {
              'communityId': 'community-id',
              'channelId': 'channel-id',
            }),
          ),
          response.complete,
        );

    final envelope = await response.future;
    expect(envelope, isNotNull);
    expect(_channel.codec.decodeEnvelope(envelope!), 'ignored');
    expect(pendingPushNotificationLink.value, isNull);
  });

  test('pulls a cold-start notification response from native iOS', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          expect(call.method, 'takePendingNotificationResponse');
          return {
            'eventId': 'b' * 64,
            'threadRootId': 'a' * 64,
            'communityId': 'community-id',
            'channelId': '123e4567-e89b-42d3-a456-426614174000',
          };
        });

    await syncPendingBuzzPushNotificationResponse();

    expect(
      pendingPushNotificationLink.value,
      MessageDeepLink(
        communityId: 'community-id',
        channelId: '123e4567-e89b-42d3-a456-426614174000',
        messageId: 'b' * 64,
        threadRootId: 'a' * 64,
      ),
    );
  });

  test(
    'pulls a cold-start notification response from native Android',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            expect(call.method, 'takePendingNotificationResponse');
            return {
              'eventId': 'b' * 64,
              'communityId': 'community-id',
              'channelId': '123e4567-e89b-42d3-a456-426614174000',
            };
          });

      await syncPendingBuzzPushNotificationResponse();

      expect(
        pendingPushNotificationLink.value,
        MessageDeepLink(
          communityId: 'community-id',
          channelId: '123e4567-e89b-42d3-a456-426614174000',
          messageId: 'b' * 64,
        ),
      );
    },
  );
}

Community _snapshotCommunity(String id) {
  final subscriptions = buildDesiredBuzzPushSubscriptions(myPubkey: 'd' * 64);
  return Community(
    id: id,
    name: id,
    relayUrl: 'wss://relay.example/',
    pubkey: 'd' * 64,
    nsec: nostr.Nip19.encode(prefix: nostr.Nip19Prefix.nsec, data: '1' * 64),
    pushNotificationsEnabled: true,
    pushLeaseInstallationId: (id == 'visible' ? 'a' : 'b') * 32,
    pushSubscriptionState: BuzzPushLeaseSubscriptionState.accepted(
      desired: subscriptions,
      acceptedSubscriptions: subscriptions,
      acceptedGeneration: 7,
      generationCursor: 7,
    ),
    addedAt: DateTime.fromMillisecondsSinceEpoch(0),
  );
}

Map<String, Object> _lifecycleMap({String epoch = 'epoch-one'}) => {
  'epoch': epoch,
  'adoptLegacy': true,
  'installationIds': <String, String>{},
};

Map<String, Object> _grantMap(String endpointGrant) => {
  'relayOrigin': 'wss://relay.example',
  'relayPubkey': 'a' * 64,
  'installationId': 'c' * 32,
  'endpointGrant': endpointGrant,
  'endpointHash': 'b' * 64,
  'endpointEpoch': 1,
  'generation': 1,
  'expiresAt': 1752624000,
};

class _RecordingDiagnostics extends NoopDiagnosticReporter {
  final operations = <DiagnosticOperation>[];

  @override
  void reportError(
    Object error,
    StackTrace? stackTrace, {
    required DiagnosticOperation operation,
  }) => operations.add(operation);
}
