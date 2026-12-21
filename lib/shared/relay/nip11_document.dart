import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../http/app_http_client.dart';

const _maxDocumentBytes = 256 * 1024;

/// The relay answered its NIP-11 request with a status other than 200.
class Nip11StatusException extends http.ClientException {
  Nip11StatusException(this.statusCode, Uri uri)
    : super('NIP-11 status $statusCode', uri);

  final int statusCode;
}

/// How long a NIP-11 read may take, headers and body together.
const nip11Deadline = Duration(seconds: 10);

/// A decoded NIP-11 document and the transport's final response URL, if known.
class Nip11Document {
  const Nip11Document(this.document, {this.responseUrl});

  final Object? document;
  final Uri? responseUrl;

  /// Whether this document was received from [relay]'s own HTTPS origin.
  /// The original request URL is not evidence that a redirect stayed there.
  bool isFromHttpsOrigin(Uri relay) {
    final finalUrl = responseUrl;
    return finalUrl != null &&
        finalUrl.scheme == 'https' &&
        finalUrl.host.isNotEmpty &&
        finalUrl.userInfo.isEmpty &&
        relay.scheme == 'https' &&
        relay.host.isNotEmpty &&
        relay.userInfo.isEmpty &&
        finalUrl.origin == relay.origin;
  }
}

/// Reads and decodes the NIP-11 document at [uri] with a size cap. One
/// wall-clock deadline covers headers and the whole body, so a relay trickling
/// bytes cannot keep the read in flight forever. No credential goes on the
/// request. Throws on a non-200 status, an oversized body, the deadline or
/// malformed JSON.
Future<Nip11Document> fetchNip11Document(
  http.Client client,
  Uri uri, {
  Future<void>? cancel,
  Duration deadline = nip11Deadline,
  bool followRedirects = true,
}) async {
  final abort = Completer<void>();
  void stop() {
    if (!abort.isCompleted) abort.complete();
  }

  cancel?.then((_) => stop());
  final request = http.AbortableRequest('GET', uri, abortTrigger: abort.future)
    ..followRedirects = followRedirects
    ..headers['Accept'] = 'application/nostr+json';
  StreamIterator<List<int>>? body;
  Future<({List<int> bytes, Uri? responseUrl})> read() async {
    final response = await client.send(request);
    final iterator = body = StreamIterator(response.stream);
    if (response.statusCode != 200) {
      throw Nip11StatusException(response.statusCode, uri);
    }
    final bytes = <int>[];
    while (await iterator.moveNext()) {
      if (bytes.length + iterator.current.length > _maxDocumentBytes) {
        throw const FormatException('NIP-11 exceeds size limit');
      }
      bytes.addAll(iterator.current);
    }
    final responseUrl = switch (response) {
      http.BaseResponseWithUrl(:final url) => url,
      _ => null,
    };
    return (bytes: bytes, responseUrl: responseUrl);
  }

  try {
    final result = await read().timeout(deadline);
    return Nip11Document(
      jsonDecode(utf8.decode(result.bytes)),
      responseUrl: result.responseUrl,
    );
  } on TimeoutException {
    noteHttpDeadline(request);
    rethrow;
  } finally {
    if (!abort.isCompleted) abort.complete();
    unawaited(body?.cancel());
  }
}
