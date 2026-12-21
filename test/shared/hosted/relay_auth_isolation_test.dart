import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_environment.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/hosted/builderlab_build.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import '../../helpers/fake_relay.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nostr/nostr.dart' as nostr;
import '../../helpers/test_assertion.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final keys = nostr.Keys(
    '0000000000000000000000000000000000000000000000000000000000000001',
  );
  final organization = Uri.parse('https://block.example.com');
  const relayHost = 'buzz.block.example.com';
  const orgSessionKey = 'buzz_hosted_session_block_example_com_v1';
  final expiry = DateTime.now().toUtc().add(const Duration(days: 1));

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  http.Response me() => http.Response(
    jsonEncode({'subject': 'member', 'expires_at': expiry.toIso8601String()}),
    200,
  );

  Future<void> saveMember() async {
    await const FlutterSecureStorage().write(
      key: 'buzz_hosted_session_app_builderlab_xyz_v1',
      value: jsonEncode({
        'origin': BuilderlabAccountClient.origin.toString(),
        'credential': 'secret',
        'subject': 'member',
        'expires_at': expiry.toIso8601String(),
      }),
    );
  }

  for (final probeFirst in [true, false]) {
    test(
      'slashless admission shares active denial, probe first: $probeFirst',
      () async {
        await saveMember();
        var lookups = 0;
        final client = BuilderlabAccountClient(
          httpClient: MockClient((request) async {
            if (request.url.path.endsWith('/auth/me')) return me();
            lookups++;
            return http.Response('{}', 403);
          }),
        );
        addTearDown(client.dispose);
        await client.restore();
        const origin = 'https://active.communities.buzz.xyz';
        final active = RelayConfig(baseUrl: '$origin/', nsec: keys.nsec);
        final probe = RelayConfig(baseUrl: origin, nsec: keys.nsec);
        final discovery = Completer<bool>();
        final auth = HostedRelayAuth(
          client,
          enabled: true,
          activeConfig: () => active,
          discover: (_) => discovery.future,
        );
        addTearDown(auth.dispose);
        final calls = [
          for (final config in probeFirst ? [probe, active] : [active, probe])
            expectLater(
              auth.headers(config, fresh: true),
              throwsA(AccountFailure.denied),
            ),
        ];
        discovery.complete(true);
        await Future.wait(calls);
        expect(lookups, 1);
        expect(auth.failedRelay, active.baseUrl);
        expect(auth.failedPubkey, keys.public);
        auth.connected(const RelayConfig(baseUrl: origin));
        expect(auth.failure, AccountFailure.denied);
        auth.connected(probe);
        expect(auth.failure, isNull);
      },
      skip: !HostedEnvironment.enabled,
    );
  }

  for (final order in [
    'old first',
    'active first',
    'same relay denial',
    'late refusal',
    'candidate last',
  ]) {
    test('hosted recovery during discovery: $order', () async {
      await saveMember();
      var lookups = 0;
      final client = BuilderlabAccountClient(
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/auth/me')) return me();
          lookups++;
          return http.Response('{}', 403);
        }),
      );
      addTearDown(client.dispose);
      await client.restore();
      final old = RelayConfig(
        baseUrl: 'https://old.communities.buzz.xyz',
        nsec: keys.nsec,
      );
      final active = RelayConfig(
        baseUrl: 'https://active.communities.buzz.xyz',
        nsec: keys.nsec,
      );
      final pending = <String, Completer<bool>>{};
      final auth = HostedRelayAuth(
        client,
        enabled: true,
        activeConfig: () => active,
        discover: (origin) {
          final gate = Completer<bool>();
          pending[origin.host] = gate;
          return gate.future;
        },
      );
      addTearDown(auth.dispose);
      final same = order == 'same relay denial';
      if (same) {
        final prime = expectLater(
          auth.headers(active),
          throwsA(AccountFailure.denied),
        );
        pending['active.communities.buzz.xyz']!.complete(true);
        await prime;
      }
      final refused = order == 'late refusal';
      final candidate = order == 'candidate last';
      final expected = refused || candidate
          ? AccountFailure.denied
          : AccountFailure.signedOut;
      final waiter = refused
          ? expectLater(
              auth.headers(old, fresh: true),
              throwsA(AccountFailure.denied),
            )
          : null;
      final calls = {
        for (final config in [
          if (!same && !candidate) old,
          active,
          if (candidate) old,
        ])
          Uri.parse(config.baseUrl).host: expectLater(
            auth.headers(config, fresh: true),
            throwsA(expected),
          ),
      };
      if (same) {
        await expectLater(auth.headers(active), throwsA(AccountFailure.denied));
        expect(auth.failure, AccountFailure.denied);
      }
      if (!refused && !candidate) await client.clearLocalSession();
      for (final host
          in refused || candidate || order == 'active first'
              ? calls.keys.toList().reversed
              : calls.keys) {
        pending[host]!.complete(true);
        await calls[host];
      }
      await waiter;
      if (refused) expect(lookups, 2);
      expect(auth.failedRelay, active.baseUrl);
      expect(auth.failure, expected);
    }, skip: !HostedEnvironment.enabled);
  }

  for (final stage in [
    'discovery',
    'assertion',
    'exchange',
    'exchange and reconnect',
    'exchange then pause',
    'exchange with hold',
    'expired restore',
    'expired restore with media',
    'expired restore with media retry',
    'expired restore with media failures',
    'exchange with media failures',
    'exchange with invalid assertion',
    'expired restore with newer denial',
    'expired restore with newer denial then restore',
    'switch',
    'switch during discovery',
    'first sign-in',
    'queued sign-in',
    'renew assertion',
    'renew twice',
    'renew discovery',
    'renew and reconnect',
    'explicit reconnect',
    'simultaneous discovery and reconnect',
    'failed discovery',
  ]) {
    testWidgets('hosted socket recovery during $stage', (tester) async {
      final invalid = stage == 'exchange with invalid assertion';
      final paused = stage == 'exchange then pause';
      final held = stage == 'exchange with hold';
      final newerDenial = stage.startsWith('expired restore with newer denial');
      final expired = stage.startsWith('expired restore');
      final queued = stage == 'queued sign-in';
      final twice = stage == 'renew twice';
      final late = stage == 'renew assertion' || twice;
      final switching = stage.startsWith('switch');
      final exchanging = stage.startsWith('exchange');
      final renewal = stage.startsWith('renew');
      final racing = stage == 'simultaneous discovery and reconnect';
      final explicit = !racing && stage.endsWith('reconnect');
      final first =
          queued ||
          stage == 'first sign-in' ||
          stage == 'explicit reconnect' ||
          racing;
      final failed = stage == 'failed discovery';
      if (!first) await saveMember();
      final started = Completer<void>();
      final release = Completer<void>();
      Future<void> pause(String at) async {
        if (at != stage || started.isCompleted) return;
        started.complete();
        await release.future;
      }

      var elapsed = Duration.zero;
      final mediaErrors = <int>[];
      final issued = <String>[];
      final second = Completer<void>();
      final client = BuilderlabAccountClient(
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/auth/me')) {
            if (expired &&
                request.headers['X-BB-Session-Credential'] == 'secret') {
              return http.Response('{}', 401);
            }
            if (request.headers['X-BB-Session-Credential'] == 'other') {
              return http.Response(
                jsonEncode({
                  'subject': 'other',
                  'expires_at': expiry.toIso8601String(),
                }),
                200,
              );
            }
            return me();
          }
          if (path.endsWith('/login/exchange')) {
            if (queued) await pause(stage);
            return http.Response(
              jsonEncode({
                'session_credential': 'renewed',
                'expires_at': expiry.toIso8601String(),
              }),
              200,
            );
          }
          if (path.endsWith('/nostr-identities/current')) {
            if (mediaErrors.isNotEmpty) {
              return http.Response('{}', mediaErrors.removeAt(0));
            }
            if (exchanging || stage == 'switch') await pause(stage);
            if (request.headers['X-BB-Session-Credential'] == 'other') {
              return http.Response('{"identity":null}', 200);
            }
            return http.Response(
              jsonEncode({
                'identity': {'pubkey_hex': keys.public},
              }),
              200,
            );
          }
          if (!path.endsWith('/identity/assertions')) {
            return http.Response('{}', 404);
          }
          final credential = request.headers['X-BB-Session-Credential']!;
          issued.add(credential);
          if (invalid && issued.length == 1) return http.Response('{}', 200);
          await pause(late ? stage : 'assertion');
          if (twice && issued.length == 2) await second.future;
          return http.Response(
            jsonEncode({
              'assertion': testAssertion(credential),
              'nostr_pubkey': keys.public,
              'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 120,
            }),
            200,
          );
        }),
      );
      var discoveries = 0;
      final auth = HostedRelayAuth(
        client,
        enabled: true,
        elapsed: () => elapsed,
        discover: (_) async {
          discoveries++;
          if (!queued &&
              !late &&
              !exchanging &&
              stage != 'switch' &&
              stage != 'assertion') {
            await pause(stage);
          }
          if (failed) throw Exception('offline');
          return true;
        },
      );
      final fake = FakeRelay(keys: keys);
      final container = ProviderContainer(
        overrides: [
          relaySessionProvider.overrideWith(() => fake.session),
          relayConfigProvider.overrideWith(() => _HostedConfig(keys.nsec)),
          authProvider.overrideWith(_SignedIn.new),
          hostedRelayAuthProvider.overrideWithValue(auth),
        ],
      );
      Future<void> readMedia(AccountFailure? retained) async {
        final config = container.read(relayConfigProvider);
        final media = Uri.parse('${config.baseUrl}/media');
        elapsed = const Duration(minutes: 3);
        if (stage.endsWith('failures')) {
          mediaErrors.addAll([403, 503]);
        } else if (stage.endsWith('retry')) {
          mediaErrors.add(503);
        }
        for (final code in mediaErrors.toList()) {
          final error = code == 403
              ? AccountFailure.denied
              : AccountFailure.unavailable;
          await expectLater(auth.headersForUrl(config, media), throwsA(error));
          expect(auth.failure, error);
        }
        final headers = await auth.headersForUrl(config, media);
        expect(
          headers['Nostr-Federated-Identity'],
          'Bearer ${testAssertion("renewed")}',
        );
        expect(fake.sockets.single.isOpen, retained == null);
        expect(discoveries, 1);
        expect(auth.failure, retained);
      }

      try {
        if (!expired) await client.restore();
        await container.read(authProvider.future);
        final login = queued
            ? client.exchange(code: 'code', verifier: 'a' * 43)
            : null;
        container.listen(relaySessionProvider, (_, _) {});
        await tester.pump();
        expect(started.isCompleted, isTrue);
        if (expired) {
          final restore = client.restore();
          final signIn = client.exchange(code: 'code', verifier: 'a' * 43);
          expect(await restore, isNull);
          expect((await signIn).subject, 'member');
          if (newerDenial) {
            auth.rejected(
              container.read(relayConfigProvider),
              'new',
              terminal: true,
            );
            if (stage.endsWith('then restore')) await client.restore();
          }
        } else if (exchanging || first || renewal) {
          if (!queued) await client.exchange(code: 'code', verifier: 'a' * 43);
        } else {
          await client.clearLocalSession();
          if (switching) {
            await const FlutterSecureStorage().write(
              key: 'buzz_hosted_session_app_builderlab_xyz_v1',
              value: jsonEncode({
                'origin': BuilderlabAccountClient.origin.toString(),
                'credential': 'other',
                'subject': 'other',
                'expires_at': expiry.toIso8601String(),
              }),
            );
            expect((await client.restore())?.subject, 'other');
          }
        }
        final releaseHold = held
            ? fake.session.holdForBackgroundWork(const Duration(seconds: 30))
            : null;
        if (paused || held) {
          fake.session.onAppPaused();
          await tester.pump(const Duration(seconds: 5));
        }
        release.complete();
        if (login != null) await login;
        if (racing) {
          scheduleMicrotask(
            () => unawaited(
              container.read(relaySessionProvider.notifier).reconnect(),
            ),
          );
        }
        await tester.pump();
        if (invalid) {
          await tester.pump(const Duration(seconds: 3));
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.disconnected,
          );
          expect(auth.failure, AccountFailure.invalidResponse);
          expect(issued, ['renewed']);
          await readMedia(AccountFailure.invalidResponse);
          unawaited(fake.session.reconnect());
          await tester.pump();
          expect(fake.sockets.last.isOpen, isTrue);
          expect(discoveries, 2);
          expect(auth.failure, isNull);
        } else if (held) {
          expect(fake.sockets.single.isOpen, isTrue);
          expect(issued, ['renewed']);
          releaseHold!();
          await tester.pump(const Duration(seconds: 5));
          expect(fake.sockets.single.isOpen, isFalse);
        } else if (paused) {
          await tester.pump(const Duration(seconds: 3));
          expect(issued, isEmpty);
          expect(fake.sockets.single.isOpen, isFalse);
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.disconnected,
          );
          fake.session.onAppResumed();
          await tester.pump();
          expect(fake.sockets.last.isOpen, isTrue);
          expect(issued, ['renewed']);
        } else if (twice) {
          expect(issued, ['secret', 'renewed']);
          await client.exchange(code: 'again', verifier: 'a' * 43);
          second.complete();
          await tester.pump();
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.reconnecting,
          );
          expect(discoveries, 1);
          expect(issued, ['secret', 'renewed']);
          await tester.pump(const Duration(seconds: 3));
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.connected,
          );
          expect(discoveries, 2);
          expect(issued, ['secret', 'renewed', 'renewed']);
        } else if (failed) {
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.reconnecting,
          );
          expect(auth.failure, isNull);
          expect(issued, isEmpty);
        } else if (exchanging || first || renewal) {
          expect(discoveries, racing ? 2 : 1);
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.connected,
          );
          if (explicit) {
            unawaited(
              container.read(relaySessionProvider.notifier).reconnect(),
            );
            await tester.pump();
            expect(
              container.read(relaySessionProvider).status,
              SessionStatus.connected,
            );
            expect(discoveries, 2);
          }
          await tester.pump(const Duration(seconds: 3));
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.connected,
          );
          expect(discoveries, explicit || racing ? 2 : 1);
          expect(issued, [if (late) 'secret', 'renewed']);
          if (stage == 'exchange with media failures') await readMedia(null);
          expect(
            fake.sockets.last.headers['Nostr-Federated-Identity'],
            'Bearer ${testAssertion("renewed")}',
          );
        } else {
          expect(
            container.read(relaySessionProvider).status,
            SessionStatus.disconnected,
          );
          if (switching || expired) {
            await tester.pump(const Duration(seconds: 3));
            expect(issued, isEmpty);
            expect(discoveries, 1);
            expect(
              auth.failure,
              newerDenial ? AccountFailure.denied : AccountFailure.unavailable,
            );
            expect(
              auth.failedRelay,
              container.read(relayConfigProvider).baseUrl,
            );
            expect(auth.failedPubkey, keys.public);
            if (stage.startsWith('expired restore with media')) {
              await readMedia(AccountFailure.unavailable);
            }
            if (expired) {
              unawaited(fake.session.reconnect());
              await tester.pump();
              expect(fake.sockets.last.isOpen, isTrue);
              expect(issued, ['renewed']);
              expect(discoveries, 2);
              expect(auth.failure, isNull);
            }
            return;
          }
          expect(auth.failure, AccountFailure.signedOut);
          expect(auth.failedRelay, container.read(relayConfigProvider).baseUrl);
          expect(auth.failedPubkey, keys.public);
        }
      } finally {
        container.dispose();
        auth.dispose();
        client.dispose();
      }
    }, skip: !HostedEnvironment.enabled);
  }

  test('hosted denial survives a queued same-credential restore', () async {
    await const FlutterSecureStorage().write(
      key: 'buzz_hosted_session_app_builderlab_xyz_v1',
      value: jsonEncode({
        'origin': BuilderlabAccountClient.origin.toString(),
        'credential': 'secret',
        'subject': 'member',
        'expires_at': expiry.toIso8601String(),
      }),
    );
    final started = Completer<void>();
    final delayed = Completer<http.Response>();
    var restoring = false;
    final client = BuilderlabAccountClient(
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/auth/me')) {
          if (!restoring) return me();
          started.complete();
          return delayed.future;
        }
        expect(request.url.path, endsWith('/nostr-identities/current'));
        return http.Response('{}', 403);
      }),
    );
    addTearDown(client.dispose);
    final auth = HostedRelayAuth(
      client,
      enabled: true,
      discover: (_) async => true,
    );
    addTearDown(auth.dispose);
    final relay = RelayConfig(
      baseUrl: 'https://team.communities.buzz.xyz',
      nsec: keys.nsec,
    );
    await client.restore();
    restoring = true;
    final restore = client.restore();
    await started.future;
    final denied = expectLater(
      auth.headers(relay),
      throwsA(AccountFailure.denied),
    );
    await pumpEventQueue();
    delayed.complete(me());
    await restore;
    await denied;
    expect(auth.failure, AccountFailure.denied);
    expect(auth.failedRelay, relay.baseUrl);
    expect(auth.failedPubkey, keys.public);
  }, skip: !HostedEnvironment.enabled);

  test(
    'a stalled organization issuer never delays a hosted relay',
    () async {
      final hostedRelay = RelayConfig(
        baseUrl: 'https://team.communities.buzz.xyz',
        nsec: keys.nsec,
      );
      final orgRelay = RelayConfig(
        baseUrl: 'https://$relayHost',
        nsec: keys.nsec,
      );
      for (final (origin, key) in [
        (organization, orgSessionKey),
        (
          BuilderlabAccountClient.origin,
          'buzz_hosted_session_app_builderlab_xyz_v1',
        ),
      ]) {
        await const FlutterSecureStorage().write(
          key: key,
          value: jsonEncode({
            'origin': origin.toString(),
            'credential': 'secret',
            'subject': 'member',
            'expires_at': expiry.toIso8601String(),
          }),
        );
      }
      final stalled = Completer<http.Response>();
      BuilderlabAccountClient client({required bool stall}) =>
          BuilderlabAccountClient(
            accountOrigin: stall ? organization : null,
            httpClient: MockClient((request) async {
              return switch (request.url.path) {
                '/api/goose/v1/auth/me' => me(),
                '/api/goose/v1/buzz/nostr-identities/current' => http.Response(
                  jsonEncode({
                    'identity': {'pubkey_hex': keys.public},
                  }),
                  200,
                ),
                '/api/goose/v1/buzz/identity/assertions' =>
                  stall
                      ? stalled.future
                      : http.Response(
                          jsonEncode({
                            'assertion': testAssertion('hosted-token'),
                            'nostr_pubkey': keys.public,
                            'expires_at':
                                DateTime.now().millisecondsSinceEpoch ~/ 1000 +
                                120,
                          }),
                          200,
                        ),
                _ => http.Response('{}', 404),
              };
            }),
          );
      final auth = HostedRelayAuth(
        client(stall: false),
        activeConfig: () => hostedRelay,
        organization: client(stall: true),
        organizationRelay: (relay) =>
            BuilderlabBuild.matchesRelay(relay, [relayHost]),
        enabled: true,
        discover: (_) async => true,
      );
      final orgHeaders = auth.headers(orgRelay);
      await pumpEventQueue();
      expect(
        await auth.headers(hostedRelay).timeout(const Duration(seconds: 2)),
        {'Nostr-Federated-Identity': 'Bearer ${testAssertion('hosted-token')}'},
      );
      // The hosted relay then refuses this key.
      auth.rejected(
        hostedRelay,
        'Bearer ${testAssertion('hosted-token')}',
        terminal: true,
      );
      stalled.complete(http.Response('{}', 503));
      await expectLater(orgHeaders, throwsA(isA<AccountFailure>()));
      // The stale organization failure never hides the hosted recovery.
      expect(auth.failedRelay, hostedRelay.baseUrl);
      expect(auth.failure, AccountFailure.denied);
      auth.dispose();
    },
    // Hosted relays are protected only in builds with authentication domains.
    skip: !HostedEnvironment.enabled,
  );
}

class _HostedConfig extends RelayConfigNotifier {
  _HostedConfig(this.nsec);
  final String nsec;
  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://team.communities.buzz.xyz', nsec: nsec);
}

class _SignedIn extends AuthNotifier {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated);
}
