import 'dart:async';
import 'dart:io' show SocketException;
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:cronet_http/cronet_http.dart' show CronetException;
import 'package:cupertino_http/cupertino_http.dart' show NSErrorClientException;
import 'package:http/http.dart' as http;

import '../http/app_http_client.dart';
import 'relay_client.dart';

/// The longest wait before each quiet retry of a relay read, as on desktop
/// (buzz-app `read-retry.ts`): the first three ceilings of session recovery.
const readRetryCeilings = [
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
];

/// No quiet retry is sent later than this after the read was first sent.
const readRetryWindow = Duration(seconds: 10);

/// Whether a relay read that failed with [error] can succeed when sent again
/// with nobody acting: the connection failed, or the relay answered 408 or
/// 500 and above.
///
/// A timeout is not retried, since the read has already waited out its own
/// deadline. Nor is 429, whose pause the session's rate-limit gate owns, any
/// other refusal (400, 401, 403, 413, 422), an insecure connection, or a
/// retired session's [StateError]. A read its owner aborted is not wanted
/// again, as on desktop. Nor is a read from a device with no connection
/// ([isOfflineTransportError]): each retry would fail at once, and the read
/// would only settle later.
bool isRetryableRead(Object error) {
  // A ClientException, like the connection errors below.
  if (error is http.RequestAbortedException) return false;
  if (error is RelayException) {
    return error.statusCode == 408 || error.statusCode >= 500;
  }
  if (error is TimeoutException) return false;
  // The native transports say why they failed. One that timed out, was
  // refused as insecure or gives no known reason is not a lost connection,
  // and one that says the device is offline has no connection to try again.
  if (error is NSErrorClientException || error is CronetException) {
    return transportFailure(error) == TransportFailure.unreachable &&
        !isOfflineTransportError(error);
  }
  return error is SocketException || error is http.ClientException;
}

/// The quiet retries of one relay read: at most [readRetryCeilings.length],
/// each after a jittered wait, and none starting after [readRetryWindow].
///
/// Create one when the read is first sent, and ask [waitAfter] each time it
/// fails. The owner waits, sends the read again unless [isPastWindow], and
/// cancels the wait when the read is no longer wanted.
class ReadRetries {
  /// [random] draws the jitter and [clock] measures the time since the read
  /// was first sent; tests supply both.
  ReadRetries({Random? random, Clock? clock})
    : _random = random ?? Random(),
      _sinceFirstRead = (clock ?? _zoneClock).stopwatch()..start();

  final Random _random;
  final Stopwatch _sinceFirstRead;
  var _retries = 0;

  /// How long to wait before sending again a read that failed with [error],
  /// or null when it is not sent again: [error] is not retryable
  /// ([isRetryableRead]), every retry is used, or the wait would end after
  /// [readRetryWindow].
  ///
  /// The wait is the retry's ceiling times 0.5 to 1.0, so clients that lost
  /// the relay together do not return together.
  Duration? waitAfter(Object error) {
    if (_retries >= readRetryCeilings.length || !isRetryableRead(error)) {
      return null;
    }
    final wait = readRetryCeilings[_retries] * (0.5 + _random.nextDouble() / 2);
    if (_sinceFirstRead.elapsed + wait > readRetryWindow) return null;
    _retries++;
    return wait;
  }

  /// Whether [readRetryWindow] has passed since the read was first sent. The
  /// owner asks when a wait ends, and sends nothing when it has.
  ///
  /// [waitAfter] gives no wait that is due to end after the window, but a
  /// wait can end later than it was due: a timer does not fire while its
  /// isolate is busy or the app is suspended, and fires when that ends.
  bool get isPastWindow => _sinceFirstRead.elapsed > readRetryWindow;
}

/// The current zone's clock, which a test's fake time replaces.
Clock get _zoneClock => clock;
