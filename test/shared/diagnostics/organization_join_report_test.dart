import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/diagnostics/diagnostic_startup.dart';
import 'package:buzz/shared/hosted/account_identity_store.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/organization_join_failure.dart';
import 'package:buzz/shared/hosted/self_hosted_entry.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// A failed organization join, read back as the serialized event, so its
/// cause is a fixed value and the member can be found without the error text.
void main() {
  late _MemoryTransport transport;
  late Hub hub;

  setUp(() {
    transport = _MemoryTransport();
    final options = SentryFlutterOptions();
    configureDiagnostics(options, 'https://key@example.org/1');
    options
      ..transport = transport
      ..sendClientReports = false;
    hub = Hub(options);
  });
  tearDown(() => hub.close());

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

  test('a report is tagged with its step and cause, is about the bound key, '
      'and is grouped by step and cause', () async {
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
