import 'dart:convert';
import 'dart:io' show HttpDate, HttpException;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../relay_call_error.dart';
import '../relay_http_query_client.dart';
import '../relay_query_response.dart';
import '../relay_session.dart' show buildNip98AuthHeader;
import 'activity_api.dart';

/// The most bytes one response may carry, compressed or inflated: a full
/// page of 500 rows with previews fits well inside it.
const buzzV1MaxResponseBytes = 4 * 1024 * 1024;
const buzzV1RequestTimeout = Duration(seconds: 15);

/// A `/buzz/v1` request the relay refused, with its error code and request id
/// when it sent them, and how long it asked to wait for a 429 or 503.
class BuzzV1Exception implements Exception {
  const BuzzV1Exception(
    this.status, {
    this.code,
    this.requestId,
    this.retryAfter,
  });

  final int status;
  final String? code;
  final String? requestId;
  final Duration? retryAfter;

  @override
  String toString() =>
      'BuzzV1Exception($status${code == null ? '' : ', $code'}'
      '${requestId == null ? '' : ', request $requestId'})';
}

/// The longest `Retry-After` kept: a larger one is read as this.
const retryAfterLimit = Duration(days: 1);

/// `Retry-After` in seconds or as an HTTP date, from zero to
/// [retryAfterLimit]; null when absent or unreadable.
Duration? parseRetryAfter(String? value, DateTime now) {
  if (value == null) return null;
  final trimmed = value.trim();
  if (RegExp(r'^-?\d+$').hasMatch(trimmed)) {
    if (trimmed.startsWith('-')) return Duration.zero;
    // Too many digits for an int is still a number of seconds, past the limit.
    final seconds = int.tryParse(trimmed) ?? retryAfterLimit.inSeconds;
    return Duration(seconds: math.min(seconds, retryAfterLimit.inSeconds));
  }
  try {
    final wait = HttpDate.parse(value).difference(now);
    if (wait.isNegative) return Duration.zero;
    return wait > retryAfterLimit ? retryAfterLimit : wait;
  } on FormatException {
    return null;
  } on HttpException catch (_) {
    return null;
  }
}

/// The relay's `{"error": {"code", "request_id"}}`, read leniently: a body
/// that isn't one leaves both null.
({String? code, String? requestId}) _errorBody(
  Uint8List bytes,
  String? contentType,
) {
  try {
    final body = jsonDecode(
      relayResponseText(
        bytes,
        contentType,
        maxInflatedBytes: buzzV1MaxResponseBytes,
      ),
    );
    final error = body is Map ? body['error'] : null;
    if (error is! Map) return (code: null, requestId: null);
    final code = error['code'];
    final requestId = error['request_id'];
    return (
      code: code is String ? code : null,
      requestId: requestId is String ? requestId : null,
    );
  } on Object {
    return (code: null, requestId: null);
  }
}

/// A 200 body as JSON. Past the byte cap it is [RelayResponseTooLarge];
/// anything else unreadable is an [ActivityFormatException].
Object? _decodeJson(Uint8List bytes, String? contentType) {
  try {
    return jsonDecode(
      relayResponseText(
        bytes,
        contentType,
        maxInflatedBytes: buzzV1MaxResponseBytes,
      ),
    );
  } on RelayResponseTooLarge {
    rethrow;
  } on FormatException {
    throw const ActivityFormatException();
  }
}

/// Runs a response decode, or a saved list's encode or decode, off the
/// calling isolate. Tests run it in place, since fake time never delivers
/// another isolate's result.
@visibleForTesting
Future<T> Function<T>(T Function() decode) debugRunBuzzV1Decode = Isolate.run;

/// Runs [work] off the calling isolate, as [debugRunBuzzV1Decode] does.
Future<T> runBuzzV1OffIsolate<T>(T Function() work) =>
    debugRunBuzzV1Decode(work);

// A page is up to 1 MiB and 500 rows, read on start, reconnect and
// foreground, so inflating, UTF-8 decoding, JSON parsing and row checks run
// off the calling isolate, as `decodeRelayQueryResponse` does. Takes only the
// bytes and content type so the isolate closure cannot capture the client.
Future<ActivityPage> _decodeActivityPage(
  Uint8List bytes,
  String? contentType,
) => debugRunBuzzV1Decode(
  () => parseActivityPage(_decodeJson(bytes, contentType)),
);

Future<FollowPage> _decodeFollowPage(Uint8List bytes, String? contentType) =>
    debugRunBuzzV1Decode(
      () => parseFollowPage(_decodeJson(bytes, contentType)),
    );

Future<IntentResponse> _decodeIntentResponse(
  Uint8List bytes,
  String? contentType,
  int count,
) => debugRunBuzzV1Decode(
  () => parseIntentResponse(_decodeJson(bytes, contentType), count),
);

/// One person's `/buzz/v1` requests to one relay. Every attempt is signed
/// afresh with NIP-98 over the exact URL, query included, and the method; a
/// POST also signs its body's hash.
class BuzzV1Client {
  BuzzV1Client({
    required Uri relayOrigin,
    required String nsec,
    required String pubkey,
    required RelayHttpQueryClient http,
  }) : _base = relayOrigin,
       _nsec = nsec,
       _pubkey = pubkey,
       _http = http;

  final Uri _base;
  final String _nsec;
  final String _pubkey;
  final RelayHttpQueryClient _http;

  Uri _url(String pathAndQuery) =>
      _base.resolve('$buzzV1BasePath$pathAndQuery');

  /// Page one, the page after [before], or what changed since [since].
  Future<ActivityPage> activity({String? since, String? before}) async {
    final response = await _send(
      'GET',
      activityQuery(since: since, before: before),
    );
    return _decodeActivityPage(
      response.bodyBytes,
      response.headers['content-type'],
    );
  }

  /// The thread follows that changed after [after]; 0 reads all of them.
  Future<FollowPage> follows(int after) async {
    final response = await _send('GET', followsQuery(after));
    return _decodeFollowPage(
      response.bodyBytes,
      response.headers['content-type'],
    );
  }

  /// Sends up to [activityMaxIntents] intents; outcomes come back in order.
  Future<IntentResponse> readState(List<ReadIntent> intents) async {
    if (intents.isEmpty || intents.length > activityMaxIntents) {
      throw ArgumentError.value(intents.length, 'intents');
    }
    final body = {
      'intents': [for (final intent in intents) intent.toWire()],
    };
    final response = await _send('POST', '/me/read-state', body: body);
    return _decodeIntentResponse(
      response.bodyBytes,
      response.headers['content-type'],
      intents.length,
    );
  }

  Future<http.Response> _send(
    String method,
    String pathAndQuery, {
    Object? body,
  }) async {
    final url = _url(pathAndQuery);
    final bytes = body == null ? const <int>[] : utf8.encode(jsonEncode(body));
    final request = http.Request(method, url)
      ..headers.addAll({
        'Authorization': buildNip98AuthHeader(
          method: method,
          url: url.toString(),
          bodyBytes: bytes,
          nsec: _nsec,
          pubkey: _pubkey,
        ),
        'Accept': 'application/json',
        'Accept-Encoding': 'gzip',
        if (body != null) 'Content-Type': 'application/json',
      });
    if (body != null) request.bodyBytes = bytes;
    final response = await _http.sendBounded(
      request,
      maxBytes: buzzV1MaxResponseBytes,
      timeout: buzzV1RequestTimeout,
      call: RelayCall.query,
    );
    if (response.statusCode != 200) {
      final bytes = response.bodyBytes;
      final type = response.headers['content-type'];
      final error = await runBuzzV1OffIsolate(() => _errorBody(bytes, type));
      throw BuzzV1Exception(
        response.statusCode,
        code: error.code,
        requestId: error.requestId,
        retryAfter: parseRetryAfter(
          response.headers['retry-after'],
          clock.now(),
        ),
      );
    }
    return response;
  }

  void close() => _http.close();
}
