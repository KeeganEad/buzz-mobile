import 'dart:async';
import 'dart:io' show SocketException;
import 'dart:math';

import 'package:cronet_http/cronet_http.dart' show CronetException;
import 'package:cupertino_http/cupertino_http.dart' show NSErrorClientException;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:objective_c/objective_c.dart'
    show NSError$Methods, NSStringToString;

import '../diagnostics/diagnostic_reporter.dart' show NetworkFailure;
import '../http/app_http_client.dart';
import 'relay_call_error.dart';
import 'relay_client.dart';
import 'relay_closed_policy.dart';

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
/// with nobody acting: a connection to the relay was refused or lost, or the
/// relay answered 408 or 500 and above.
///
/// A read over the socket has no status: the relay ends it with `CLOSED` and
/// a reason. It is retried when the session would send the same request
/// again for that reason ([RelayClosedClass.retryable]), and not after a
/// rate limit, whose pause the session's gate owns, or a refusal.
///
/// A timeout is not retried, since the read has already waited out a
/// deadline: its own, the native transport's or the socket's. Nor is the
/// relay's deadline for the query ([isRelayDeadlineError]), which it reports
/// as a 503 whose body says `query timed out`, or over the socket as a
/// `CLOSED` with that reason: the relay ran the query until it cut it off,
/// and would run the same query to the same end. Nor is 429,
/// whose pause the session's rate-limit gate owns, any other refusal (400,
/// 401, 403, 413, 422), an insecure connection, or a retired session's
/// [StateError]. A read its owner aborted is not wanted again, as on desktop.
///
/// Nor is a read from a device with no connection: each retry would fail at
/// once, and the read would only settle later. The transports say so in
/// different ways. `URLSession` and Cronet name it
/// ([isOfflineTransportError]), and `URLSession` has two more codes for a
/// device whose only network is a cellular one it may not send data on
/// ([isRetryableUrlErrorCode]). `dart:io` fails with no route to the relay's
/// address or, more often, at the host lookup that comes first. It carries
/// every request where there is no native session (Android without a Cronet
/// provider) as well as `http://` relays.
///
/// So a failed host lookup is not retried on any transport
/// ([isHostLookupFailure]). On `dart:io` it cannot be told from no
/// connection. Where it can, the name still did not resolve after the
/// system resolver's own attempts, as on a network with no way out or with
/// a relay that needs a VPN, and a second lookup a second later seldom
/// differs. The next keystroke reads again.
bool isRetryableRead(Object error) {
  // A ClientException, like the connection errors below.
  if (error is http.RequestAbortedException) return false;
  if (error is RelayException) {
    // A 503 like any other by its status; only its body tells them apart.
    if (isRelayDeadlineError(error)) return false;
    return error.statusCode == 408 || error.statusCode >= 500;
  }
  if (error is RelayClosedException) {
    return classifyRelayClosed(error.message) == RelayClosedClass.retryable;
  }
  if (error is TimeoutException) return false;
  if (isHostLookupFailure(error)) return false;
  // The native transports say why they failed. One that timed out, was
  // refused as insecure or gives no known reason is not a lost connection,
  // and one that says the device is offline has no connection to try again.
  if (error is NSErrorClientException) {
    final cause = error.error;
    return cause.domain.toDartString() == 'NSURLErrorDomain' &&
        isRetryableUrlErrorCode(cause.code);
  }
  if (error is CronetException) {
    return transportFailure(error) == TransportFailure.unreachable &&
        !isOfflineTransportError(error);
  }
  // `dart:io` says why by OS error code and message. Its HTTP client throws
  // a socket error that is also a ClientException, so this comes first.
  if (error is SocketException) {
    final failure = classifyTransportError(error);
    return failure != NetworkFailure.offline &&
        failure != NetworkFailure.timeout;
  }
  return error is http.ClientException;
}

/// Whether a read that `URLSession` failed with the `NSURLErrorDomain` [code]
/// is sent again: only when a connection to the relay was refused (-1004) or
/// lost (-1005).
///
/// The other codes that say the relay was not reached are given before any
/// connection to it is tried, and a second read a second later would be
/// given the same:
///
/// - -1009, not connected to the internet.
/// - -1018, international roaming off: the cellular network is a roaming
///   one, and data roaming is switched off.
/// - -1020, data not allowed: the cellular network allows no data
///   connection.
/// - -1003 and -1006, the relay's name was not resolved
///   ([isHostLookupFailure]).
///
/// The session does not wait for connectivity, so each fails the read at
/// once. Only a change of network or of the device's settings ends them.
@visibleForTesting
bool isRetryableUrlErrorCode(int code) => code == -1004 || code == -1005;

/// The quiet retries of one relay read: at most [readRetryCeilings.length],
/// each after a jittered wait, and none starting after [readRetryWindow].
///
/// Create one when the read is first sent, and ask [waitAfter] each time it
/// fails. The owner waits, sends the read again unless [isPastWindow], and
/// cancels the wait when the read is no longer wanted.
class ReadRetries {
  /// [random] draws the jitter and [stopwatch] measures the time since the
  /// read was first sent; tests supply both.
  ///
  /// The default is a `dart:core` [Stopwatch], which counts monotonic time.
  /// The system clock would not do: it can be set, by the user or by a time
  /// sync, and one set back during a read would let retries out after
  /// [readRetryWindow].
  ReadRetries({Random? random, Stopwatch? stopwatch})
    : _random = random ?? Random(),
      _sinceFirstRead = (stopwatch ?? Stopwatch())..start();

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
