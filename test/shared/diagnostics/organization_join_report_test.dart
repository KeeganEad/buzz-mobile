import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/diagnostics/diagnostic_startup.dart';
import 'package:buzz/shared/diagnostics/sentry_diagnostic_reporter.dart';
import 'package:buzz/shared/hosted/account_identity_store.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/organization_join_failure.dart';
import 'package:buzz/shared/hosted/self_hosted_entry.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// A failed organization join, read back as the serialized event, so its
/// cause is a fixed value and the member can be found without the error text.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _MemoryTransport transport;
  late Hub hub;

  setUp(() async {
    transport = _MemoryTransport();
    final options = SentryFlutterOptions();
    configureDiagnostics(options, 'https://key@example.org/1');
    options
      ..transport = transport
      ..sendClientReports = false;
    hub = Hub(options);
    await hub.configureScope((scope) async {
      await scope.setUser(SentryUser(id: 'previous'));
      await scope.setTag('install.id', 'installation');
      await scope.addBreadcrumb(
        Breadcrumb(category: 'network', message: 'lookup'),
      );
    });
  });
  tearDown(() => hub.close());

  test('direct 403 hints never split the issue', () async {
    for (final hint in [null, ...DenialHint.values]) {
      await hub.captureException(
        OrganizationJoinFailure(
          step: OrganizationJoinStep.identityLookup,
          cause: 'account.denied.http403',
          hint: hint,
        ),
        stackTrace: StackTrace.current,
      );
      final sent = transport.events.single;
      expect(sent['tags']['join.cause'], 'account.denied.http403');
      expect(sent['tags']['join.hint'], hint?.name);
      expect(sent['fingerprint'], [
        'join.step:identityLookup',
        'join.cause:account.denied.http403',
      ]);
      transport.events.clear();
    }
  });

  // Each row is the error the join caught, what the account client recorded
  // about its last failed request, and the cause the report carries.
  final rows =
      <
        ({
          Object error,
          String? unavailable,
          ({String path, int status, String? reason})? rejected,
          String cause,
        })
      >[
        (
          error: AccountFailure.unavailable,
          unavailable: 'unreachable',
          rejected: null,
          cause: 'account.unavailable.unreachable',
        ),
        (
          error: AccountFailure.unavailable,
          unavailable: null,
          rejected: null,
          cause: 'account.unavailable.unknown',
        ),
        (
          error: AccountFailure.rejected,
          unavailable: null,
          rejected: (path: '/v1/example', status: 422, reason: 'pubkey_taken'),
          cause: 'account.rejected.http422.pubkey_taken',
        ),
        (
          error: AccountFailure.rejected,
          unavailable: null,
          rejected: (path: '/v1/example', status: 404, reason: null),
          cause: 'account.rejected.http404',
        ),
        (
          error: AccountFailure.signedOut,
          unavailable: null,
          rejected: null,
          cause: 'account.signedOut',
        ),
        (
          error: AccountIdentityFailure.unreadable,
          unavailable: null,
          rejected: null,
          cause: 'identity.unreadable',
        ),
        (
          error: RelayEntryRefused(failure: NetworkFailure.timeout),
          unavailable: null,
          rejected: null,
          cause: 'relay.timeout',
        ),
        (
          error: RelayEntryRefused(),
          unavailable: null,
          rejected: null,
          cause: 'relay.closed',
        ),
        (
          error: TimeoutException(null),
          unavailable: null,
          rejected: null,
          cause: 'timedOut',
        ),
        (
          error: const FormatException('member text'),
          unavailable: null,
          rejected: null,
          cause: 'other.FormatException',
        ),
      ];
  for (final row in rows) {
    test('${row.error.runtimeType} is reported as ${row.cause}', () {
      final account =
          BuilderlabAccountClient(
              httpClient: MockClient((_) async => http.Response('{}', 500)),
              accountOrigin: Uri.parse('https://id.example.org'),
            )
            ..lastUnavailableCause = row.unavailable
            ..lastRejectedRequest = row.rejected;
      addTearDown(account.dispose);
      expect(OrganizationJoinFailure.causeOf(row.error, account), row.cause);
    });
  }

  test(
    'join reports omit URL and email subjects throughout the event',
    () async {
      for (final subject in [
        'https://example.org/id?token=private#fragment',
        'private@example.org',
        'id#fragment',
        'id?',
        'id#',
      ]) {
        await hub.captureException(
          OrganizationJoinFailure(
            step: OrganizationJoinStep.identityLookup,
            cause: 'account.denied',
            subject: subject,
          ),
          stackTrace: StackTrace.current,
        );
        final event = transport.events.single;
        expect(event['tags'], isNot(contains('account.subject')));
        expect(jsonEncode(event), isNot(contains('private')));
        expect(jsonEncode(event), isNot(contains('fragment')));
        transport.events.clear();
      }
    },
  );

  test(
    'lookup and recheck keep only their own status and validated Ray ID',
    () async {
      final reporter = SentryDiagnosticReporter(hub: hub);
      const valid = '0123456789ABCDEF-SFO';
      for (final (header, status, cause) in [
        (valid, 403, 'account.denied.http401.sessionCheck403'),
        (valid, 401, 'account.signedOut'),
        (valid, null, 'account.unavailable.timedOut'),
        (
          '0123456789abcdef-SFO?secret',
          null,
          'account.denied.http401.validSession',
        ),
        (
          '0123456789abcdef,private',
          null,
          'account.denied.http401.validSession',
        ),
        (null, null, 'account.denied.http401.validSession'),
      ]) {
        reporter.reportError(
          OrganizationJoinFailure(
            step: OrganizationJoinStep.identityLookup,
            subject: 'member',
            cause: cause,
            refusals: [
              IdentityRefusal(sessionCheck: false, status: 401, cfRay: header),
              if (status != null)
                IdentityRefusal(
                  sessionCheck: true,
                  status: status,
                  cfRay: 'abcdef0123456789',
                ),
            ],
          ),
          StackTrace.current,
          operation: DiagnosticOperation.organizationJoin,
        );
        await pumpEventQueue();
        final sent = transport.events.single;
        expect(sent['exception'], isNotNull);
        expect(sent['tags']['account.subject'], 'member');
        expect(sent['tags']['install.id'], 'installation');
        expect(sent['breadcrumbs'].single['message'], 'lookup');
        expect(jsonEncode(sent), isNot(contains('previous')));
        expect(sent['contexts']['identity_lookup'], {
          'http_status': 401,
          if (header == valid) 'cf_ray': '0123456789abcdef',
        });
        expect(sent['tags']['join.cause'], cause);
        expect(
          sent['contexts']['session_check'],
          status == null
              ? isNull
              : {'http_status': status, 'cf_ray': 'abcdef0123456789'},
        );
        sent['contexts'].remove('session_check');
        sent['contexts'].remove('identity_lookup');
        final remaining = jsonEncode(sent);
        expect(remaining, isNot(contains('abcdef0123456789')));
        expect(remaining, isNot(contains('0123456789abcdef')));
        if (header != null) expect(remaining, isNot(contains(header)));
        transport.events.clear();
      }
    },
  );

  for (final asserted in [false, true]) {
    test(
      'late assertion cannot replace the new session key (asserted $asserted)',
      () async {
        final old = nostr.Keys.generate();
        final current = nostr.Keys.generate();
        final origin = Uri.parse('https://id.example.org');
        final started = Completer<void>();
        final delayed = Completer<http.Response>();
        final account = BuilderlabAccountClient(
          accountOrigin: origin,
          httpClient: MockClient((request) async {
            final subject = request.headers['X-BB-Session-Credential'];
            if (request.url.path.endsWith('/auth/me')) {
              return http.Response(
                jsonEncode({
                  'subject': subject,
                  'expires_at': DateTime.now()
                      .toUtc()
                      .add(const Duration(days: 1))
                      .toIso8601String(),
                }),
                200,
              );
            }
            expect(request.url.path, endsWith('/identity/assertions'));
            if (subject == 'first') {
              started.complete();
              return delayed.future;
            }
            return http.Response('{}', 200);
          }),
        );
        addTearDown(account.dispose);
        Future<void> signIn(String subject) async {
          FlutterSecureStorage.setMockInitialValues({
            'buzz_hosted_session_id_example_org_v1': jsonEncode({
              'origin': origin.toString(),
              'subject': subject,
              'credential': subject,
            }),
          });
          expect((await account.restore())?.subject, subject);
        }

        await signIn('first');
        const relay = 'wss://relay.example.org';
        final pending = account.relayAssertion(
          relay,
          old.nsec,
          expectedSubject: 'first',
        );
        await started.future;
        await account.clearLocalSession();
        await signIn('second');
        final session = account.account!;
        if (asserted) {
          await account.relayAssertion(
            relay,
            current.nsec,
            expectedSubject: 'second',
          );
        }
        delayed.complete(http.Response('{}', 200));
        await pending;
        await hub.captureException(
          OrganizationJoinFailure(
            step: asserted
                ? OrganizationJoinStep.communityPrepare
                : OrganizationJoinStep.identityLookup,
            cause: asserted ? 'relay.closed' : 'account.denied',
            subject: session.subject,
            pubkey: account.assertedPubkeyFor(session),
          ),
          stackTrace: StackTrace.current,
        );
        final event = transport.events.single;
        expect(event['tags']['account.subject'], 'second');
        expect(event['user']?['id'], asserted ? current.public : null);
        expect(jsonEncode(event), isNot(contains(old.public)));
      },
    );
  }

  test('a report is tagged with its step and cause, is about the bound key, '
      'and is grouped by step and cause', () async {
    await hub.captureException(
      OrganizationJoinFailure(
        step: OrganizationJoinStep.identityLookup,
        cause: 'account.unavailable.timedOut',
      ),
      stackTrace: StackTrace.current,
    );
    expect(jsonEncode(transport.events.single), isNot(contains('previous')));
    transport.events.clear();
    const pubkey =
        'aa00000000000000000000000000000000000000000000000000000000000001';
    await hub.captureException(
      OrganizationJoinFailure(
        step: OrganizationJoinStep.identityLookup,
        cause: 'account.unavailable.timedOut',
        pubkey: pubkey,
      ),
      stackTrace: StackTrace.current,
    );
    final sent = transport.events.single;
    expect(sent['tags']['join.step'], 'identityLookup');
    expect(sent['tags']['join.cause'], 'account.unavailable.timedOut');
    expect(sent['user']['id'], pubkey);
    expect(sent['fingerprint'], [
      '{{ default }}',
      'join.step:identityLookup',
      'join.cause:account.unavailable.timedOut',
    ]);
  });
}

class _MemoryTransport implements Transport {
  final events = <Map<String, dynamic>>[];

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    for (final item in envelope.items) {
      if (item.header.type != 'event') continue;
      final bytes = await item.dataFactory();
      events.add(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
    }
    return envelope.header.eventId;
  }
}
