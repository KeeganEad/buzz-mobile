import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:buzz/shared/http/app_http_client.dart';
import 'package:buzz/shared/relay/relay_http_query_client.dart';
import 'package:buzz/shared/relay/relay_query_response.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('the default transport honors http.runWithClient', () async {
    final requests = <http.Request>[];
    final response = await http.runWithClient(
      () => RelayHttpQueryClient().post(
        Uri.parse('https://relay.example/query'),
        headers: const {'Content-Type': 'application/json'},
        body: const [],
        timeout: const Duration(seconds: 5),
      ),
      () => MockClient((request) async {
        requests.add(request);
        return http.Response('[]', 200);
      }),
    );

    expect(response.body, '[]');
    expect(requests.single.headers['Accept-Encoding'], 'gzip');
  });

  // `dart:io` inflates on the calling isolate, so the default transport
  // leaves its gzip bodies for the decoder: with no native session, and for
  // the cleartext relay a native session hands to `dart:io`.
  for (final native in [false, true]) {
    test(
      'the default transport leaves a gzip body for the decoder, '
      '${native ? 'beside a native session' : 'with no native session'}',
      () async {
        final compressed = gzip.encode(utf8.encode('[]'));
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final asked = <String?>[];
        server.listen((request) async {
          asked.add(request.headers.value(HttpHeaders.acceptEncodingHeader));
          request.response
            ..headers.set(HttpHeaders.contentEncodingHeader, 'gzip')
            ..headers.contentType = ContentType.json
            ..add(compressed);
          await request.response.close();
        });
        var sessionRequests = 0;
        if (native) {
          debugSetNativeHttpSession(
            HttpTraffic.api,
            MockClient((_) async {
              sessionRequests++;
              return http.Response('', 500);
            }),
          );
          addTearDown(() => debugSetNativeHttpSession(HttpTraffic.api, null));
        }

        final client = RelayHttpQueryClient();
        addTearDown(client.close);
        final url = Uri.parse('http://127.0.0.1:${server.port}/query');
        final posted = await client.post(
          url,
          headers: const {'Content-Type': 'application/json'},
          body: const [],
          timeout: const Duration(seconds: 5),
        );
        final bounded = await client.sendBounded(
          http.Request('GET', url),
          maxBytes: 1024,
          timeout: const Duration(seconds: 5),
          call: null,
        );

        for (final response in [posted, bounded]) {
          expect(response.bodyBytes, compressed);
          expect(
            relayResponseText(
              response.bodyBytes,
              response.headers['content-type'],
            ),
            '[]',
          );
        }
        expect(asked.first, 'gzip');
        expect(sessionRequests, 0);
      },
    );
  }

  test('a timed-out request is aborted, not left running', () async {
    final aborted = Completer<void>();
    final client = RelayHttpQueryClient(
      client: _HangingClient(onAbort: aborted.complete),
    );

    await expectLater(
      client.post(
        Uri.parse('https://relay.example/query'),
        headers: const {},
        body: const [],
        timeout: const Duration(milliseconds: 10),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await aborted.future.timeout(const Duration(seconds: 5));
  });

  test('a timed-out bounded request is aborted, not left running', () async {
    final aborted = Completer<void>();
    final client = RelayHttpQueryClient(
      client: _HangingClient(onAbort: aborted.complete),
    );

    await expectLater(
      client.sendBounded(
        http.Request('GET', Uri.parse('https://relay.example/')),
        maxBytes: 1024,
        timeout: const Duration(milliseconds: 10),
        call: null,
      ),
      throwsA(isA<TimeoutException>()),
    );
    await aborted.future.timeout(const Duration(seconds: 5));
  });

  test('an oversized bounded response is aborted before it is read', () async {
    Future<void>? aborted;
    final client = RelayHttpQueryClient(
      client: MockClient.streaming((request, _) async {
        aborted = (request as http.Abortable).abortTrigger;
        return http.StreamedResponse(
          StreamController<List<int>>().stream,
          200,
          contentLength: 4096,
        );
      }),
    );

    await expectLater(
      client.sendBounded(
        http.Request('GET', Uri.parse('https://relay.example/')),
        maxBytes: 1024,
        timeout: const Duration(seconds: 5),
        call: null,
      ),
      throwsA(isA<FormatException>()),
    );
    await aborted!.timeout(const Duration(seconds: 1));
  });

  test(
    'sendBounded reassembles a multi-chunk body byte-for-byte up to maxBytes',
    () async {
      final chunks = <Uint8List>[
        Uint8List.fromList([0x01, 0x02, 0x03]),
        Uint8List.fromList([0x10, 0x20, 0x30, 0x40]),
        Uint8List.fromList([0xfe, 0xff]),
      ];
      final client = RelayHttpQueryClient(
        client: MockClient.streaming((request, _) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(chunks),
            200,
          );
        }),
      );

      final response = await client.sendBounded(
        http.Request('GET', Uri.parse('https://relay.example/query')),
        maxBytes: 9,
        timeout: const Duration(seconds: 5),
        call: null,
      );

      expect(
        response.bodyBytes,
        orderedEquals([0x01, 0x02, 0x03, 0x10, 0x20, 0x30, 0x40, 0xfe, 0xff]),
      );
    },
  );

  test(
    'sendBounded aborts when streamed chunks exceed maxBytes without contentLength',
    () async {
      Future<void>? aborted;
      final client = RelayHttpQueryClient(
        client: MockClient.streaming((request, _) async {
          aborted = (request as http.Abortable).abortTrigger;
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable([
              Uint8List.fromList([1, 2, 3, 4]),
              Uint8List.fromList([5, 6, 7, 8, 9, 10]),
            ]),
            200,
          );
        }),
      );

      await expectLater(
        client.sendBounded(
          http.Request('GET', Uri.parse('https://relay.example/query')),
          maxBytes: 9,
          timeout: const Duration(seconds: 5),
          call: null,
        ),
        throwsA(isA<RelayResponseTooLarge>()),
      );
      await aborted!.timeout(const Duration(seconds: 1));
    },
  );

  test(
    'sendBounded copies each chunk as it arrives and returns an exact buffer',
    () async {
      // One read buffer the transport reuses for every chunk, as a transport
      // is free to do: each chunk is a short view over it.
      final readBuffer = Uint8List(64 * 1024);
      Stream<List<int>> body() async* {
        for (var chunk = 0; chunk < 4; chunk++) {
          readBuffer.fillRange(0, 3, chunk + 1);
          yield Uint8List.sublistView(readBuffer, 0, 3);
        }
        // Whatever arrives next overwrites the buffer.
        readBuffer.fillRange(0, 3, 0xff);
      }

      final client = RelayHttpQueryClient(
        client: MockClient.streaming(
          (request, _) async => http.StreamedResponse(body(), 200),
        ),
      );

      final response = await client.sendBounded(
        http.Request('GET', Uri.parse('https://relay.example/query')),
        maxBytes: 12,
        timeout: const Duration(seconds: 5),
        call: null,
      );

      expect(response.bodyBytes, [1, 1, 1, 2, 2, 2, 3, 3, 3, 4, 4, 4]);
      // Nothing but the body is kept alive or copied to another isolate.
      expect(response.bodyBytes.buffer.lengthInBytes, 12);
    },
  );
}

/// Never responds; reports when the request's abort trigger fires.
class _HangingClient extends http.BaseClient {
  _HangingClient({required this.onAbort});

  final void Function() onAbort;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final trigger = (request as http.Abortable).abortTrigger;
    trigger?.then((_) => onAbort());
    return Completer<http.StreamedResponse>().future;
  }
}
