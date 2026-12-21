import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/relay/nip11_document.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _FinalUrlResponse extends http.StreamedResponse
    implements http.BaseResponseWithUrl {
  _FinalUrlResponse(this.url, http.BaseRequest request)
    : super(Stream.value(utf8.encode('{}')), 200, request: request);

  @override
  final Uri url;
}

class _ReceiptSession extends http.BaseClient {
  _ReceiptSession(this.finalUrl);

  final Uri finalUrl;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      _FinalUrlResponse(finalUrl, request);
}

void main() {
  final uri = Uri.parse('https://relay.example.com');

  test('a body that keeps trickling still hits the overall deadline', () async {
    var cancelled = false;
    final client = MockClient.streaming((request, _) async {
      late final StreamController<List<int>> body;
      body = StreamController<List<int>>(
        onListen: () {
          // Each chunk arrives well inside any per-chunk timeout.
          final timer = Timer.periodic(
            const Duration(milliseconds: 20),
            (_) => body.add(utf8.encode(' ')),
          );
          body.onCancel = () {
            cancelled = true;
            timer.cancel();
          };
        },
      );
      return http.StreamedResponse(body.stream, 200);
    });
    await expectLater(
      fetchNip11Document(
        client,
        uri,
        deadline: const Duration(milliseconds: 200),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await pumpEventQueue();
    expect(cancelled, isTrue);
  });

  test('only the final HTTPS relay origin can establish provenance', () async {
    for (final (finalUrl, trusted) in [
      (uri, true),
      (uri.resolve('/info'), true),
      (uri.replace(port: 443), true),
      (uri.replace(port: 8443), false),
      (uri.replace(host: 'other.example.com'), false),
      (uri.replace(scheme: 'http'), false),
      (uri.replace(userInfo: 'someone'), false),
    ]) {
      final client = SharedSessionClient(_ReceiptSession(finalUrl));
      try {
        final receipt = await fetchNip11Document(client, uri);
        expect(receipt.responseUrl, finalUrl);
        expect(receipt.isFromHttpsOrigin(uri), trusted, reason: '$finalUrl');
      } finally {
        client.close();
      }
    }
  });

  test('a complete document is parsed', () async {
    final self = 'c' * 64;
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode({
          'self': self,
          'federated_identity': {
            'public_profile': {'kind': 30382, 'multiple_issuers': false},
          },
        }),
        200,
      ),
    );
    final receipt = await fetchNip11Document(client, uri);
    expect(receipt.isFromHttpsOrigin(uri), isFalse);
    final result = parseVerifiedProfileDiscovery(receipt.document);
    expect(result, isA<VerifiedProfilesEnabled>());
    expect((result as VerifiedProfilesEnabled).authority.pubkey, self);
  });
}
