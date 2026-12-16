import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:buzz/shared/relay/read_retry.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:clock/clock.dart';
import 'package:cronet_http/cronet_http.dart' show NetworkException;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

// A failed relay read is sent again quietly at most three times, after waits
// of 0.5 to 1.0 times 1, 2 and 4 seconds, and never later than 10 seconds
// after it was first sent. Only a lost connection or a relay that was down
// earns a retry.

const _dropped = SocketException('Connection reset by peer');

/// The body of the relay's 503 for a query its statement deadline cancelled.
const _queryTimedOut = '{"error":"query timed out"}';

/// A socket failure as `dart:io`'s HTTP client throws it: a
/// [http.ClientException] that is also the [SocketException] it wraps, with
/// the OS error [code] and its text.
class _IoFailure extends http.ClientException implements SocketException {
  _IoFailure(super.message, String osMessage, int code)
    : osError = OSError(osMessage, code);

  @override
  final OSError osError;

  @override
  InternetAddress? get address => null;

  @override
  int? get port => null;

  @override
  String toString() =>
      'ClientException with SocketException: $message '
      '(OS Error: ${osError.message}, errno = ${osError.errorCode})';
}

/// Always draws [unit], which is in [0, 1).
class _Jitter implements Random {
  _Jitter(this.unit);

  final double unit;

  @override
  double nextDouble() => unit;

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  int nextInt(int max) => throw UnimplementedError();
}

/// A request Cronet failed with [errorCode], one of its `ERROR_*` constants.
class _CronetFailure implements NetworkException {
  _CronetFailure(this.errorCode);

  @override
  final int errorCode;

  @override
  int get cronetInternalErrorCode => 0;

  @override
  bool get immediatelyRetryable => false;

  @override
  String get message => 'Cronet error $errorCode';

  @override
  Uri? get uri => null;

  @override
  String toString() => message;
}

/// The waits a read gets when each attempt fails with the next of [errors],
/// [took] after the wait before it ended (or after the read was first sent).
/// Null where it is not sent again.
///
/// Each wait ends [late], as a timer held back does. The list stops at a wait
/// that ended after the window: the read is not sent again, so it does not
/// fail again.
List<int?> _waits({
  required double jitter,
  required List<Object> errors,
  Duration took = Duration.zero,
  Duration late = Duration.zero,
}) {
  var now = DateTime.utc(2026);
  final retries = ReadRetries(
    random: _Jitter(jitter),
    stopwatch: Clock(() => now).stopwatch(),
  );
  final waits = <int?>[];
  for (final error in errors) {
    now = now.add(took);
    final wait = retries.waitAfter(error);
    waits.add(wait?.inMilliseconds);
    if (wait == null) continue;
    now = now.add(wait + late);
    if (retries.isPastWindow) break;
  }
  return waits;
}

void main() {
  test('a failed read waits a jittered 1, 2 and 4 seconds, inside 10', () {
    final dropped = List<Object>.filled(5, _dropped);
    final cases =
        <
          ({
            String name,
            double jitter,
            Duration took,
            List<Object> errors,
            List<int?> waits,
          })
        >[
          (
            name: 'the shortest waits are half the ceilings',
            jitter: 0,
            took: Duration.zero,
            errors: dropped,
            waits: [500, 1000, 2000, null, null],
          ),
          (
            name: 'the middle of the jitter',
            jitter: 0.5,
            took: Duration.zero,
            errors: dropped,
            waits: [750, 1500, 3000, null, null],
          ),
          (
            name: 'the longest waits stay under the ceilings',
            jitter: 0.998,
            took: Duration.zero,
            errors: dropped,
            waits: [999, 1998, 3996, null, null],
          ),
          (
            name: 'failures that each took a second leave time for all three',
            jitter: 0.5,
            took: const Duration(seconds: 1),
            errors: dropped,
            // The third wait ends 3 + 0.75 + 1.5 + 3 = 8.25 s in.
            waits: [750, 1500, 3000, null, null],
          ),
          (
            name: 'a wait that ends exactly 10 seconds in is taken',
            jitter: 0.25,
            took: const Duration(milliseconds: 1875),
            errors: dropped,
            // The third ends 3 x 1.875 + 0.625 + 1.25 + 2.5 = 10 s in.
            waits: [625, 1250, 2500, null, null],
          ),
          (
            name: 'a wait that would end after 10 seconds is not started',
            jitter: 0.25,
            took: const Duration(milliseconds: 1876),
            errors: dropped,
            // The third would end 10.003 s in.
            waits: [625, 1250, null, null, null],
          ),
          (
            name: 'a first failure that took the whole window ends the read',
            jitter: 0,
            took: const Duration(milliseconds: 9501),
            errors: dropped,
            waits: [null, null, null, null, null],
          ),
          (
            name: 'a refusal after a retry ends the read',
            jitter: 0,
            took: Duration.zero,
            errors: [_dropped, RelayException(403, ''), _dropped],
            // The refused retry is still one of the three.
            waits: [500, null, 1000],
          ),
        ];
    for (final c in cases) {
      expect(
        _waits(jitter: c.jitter, errors: c.errors, took: c.took),
        c.waits,
        reason: c.name,
      );
    }

    // A timer held back fires late, so a wait can end after the 10 seconds
    // it was due to end inside. The first wait here is 500 ms. One that ends
    // exactly 10 seconds in is followed by the read, which fails again with
    // no time left for another wait. One that ends a millisecond later is
    // followed by nothing.
    for (final (late, waits) in const [
      (Duration(milliseconds: 9500), [500, null]),
      (Duration(milliseconds: 9501), [500]),
    ]) {
      expect(
        _waits(jitter: 0, errors: [_dropped, _dropped], late: late),
        waits,
        reason: 'a first wait that ends $late late',
      );
    }
  });

  test('the 10 seconds are counted by a stopwatch, not the system clock', () {
    // The zone's clock stands for the system clock, which can be set. With
    // no stopwatch supplied, the count never reads it: under a clock that
    // throws when read, the count is started and read both ways. What it
    // comes to is not asserted, since that is real time, which a stalled
    // test would stretch.
    expect(
      () => withClock(Clock(() => throw StateError('the clock was read')), () {
        final retries = ReadRetries(random: _Jitter(0));
        return (retries.isPastWindow, retries.waitAfter(_dropped));
      }),
      returnsNormally,
    );

    // A supplied stopwatch is the one that counts. A clock set back a minute
    // does not reopen a window that its 10,001 ms have closed.
    var counted = DateTime.utc(2026);
    var system = DateTime.utc(2026);
    withClock(Clock(() => system), () {
      final retries = ReadRetries(
        random: _Jitter(0),
        stopwatch: Clock(() => counted).stopwatch(),
      );
      counted = counted.add(const Duration(milliseconds: 10001));
      system = system.subtract(const Duration(minutes: 1));
      expect(retries.isPastWindow, isTrue);
      expect(retries.waitAfter(_dropped), isNull);
    });
  });

  test('only a lost connection or an unavailable relay is read again', () {
    final cases = <(Object error, bool retried)>[
      (_dropped, true),
      (http.ClientException('Connection closed before full header'), true),
      (RelayException(408, ''), true),
      (RelayException(500, ''), true),
      (RelayQueryException(503, 'unavailable'), true),
      (RelayException(599, ''), true),
      // A 503 whose body names any other error is still an unavailable relay.
      (RelayQueryException(503, '{"error":"database unavailable"}'), true),
      // The deadline's words under another status are not the deadline.
      (RelayException(500, _queryTimedOut), true),
      // A read over the socket ends with CLOSED and a reason: an error the
      // relay may not repeat, or no reason it names.
      (RelayClosedException(RelayCall.history, 'error: unavailable'), true),
      (RelayClosedException(RelayCall.history, 'closed by relay'), true),
      // The native transport was refused the connection, or lost it.
      (_CronetFailure(7), true),
      (_CronetFailure(8), true),
      // The device has no connection: a retry would fail at once.
      (_CronetFailure(2), false),
      // The native transport timed out, or gave no known reason.
      (_CronetFailure(6), false),
      (_CronetFailure(10), false),
      // dart:io, which carries every request on a device with no native
      // session, was refused the connection or lost it. The codes are
      // Linux's (Android) and then Darwin's.
      (_IoFailure('Connection refused', 'Connection refused', 111), true),
      (_IoFailure('Connection refused', 'Connection refused', 61), true),
      (
        _IoFailure('Connection reset by peer', 'Connection reset by peer', 104),
        true,
      ),
      (
        _IoFailure('Connection reset by peer', 'Connection reset by peer', 54),
        true,
      ),
      // dart:io with no connection: no route to the relay's address.
      (_IoFailure('Connection failed', 'Network is unreachable', 101), false),
      (_IoFailure('Connection failed', 'Network is unreachable', 51), false),
      (
        const SocketException(
          'Connection failed',
          osError: OSError('Network is unreachable', 101),
        ),
        false,
      ),
      // dart:io timed out connecting.
      (_IoFailure('Connection timed out', 'Connection timed out', 110), false),
      (_IoFailure('Connection failed', 'Operation timed out', 60), false),
      (const SocketException('HTTP connection timed out after 0:00:08'), false),
      // The relay's name was not resolved, which is also how dart:io usually
      // fails with no connection. Not read again, whichever transport says
      // so: Cronet, then dart:io on Android, on Darwin and unwrapped.
      (_CronetFailure(1), false),
      (
        _IoFailure(
          "Failed host lookup: 'relay.example.org'",
          'No address associated with hostname',
          7,
        ),
        false,
      ),
      (
        _IoFailure(
          "Failed host lookup: 'relay.example.org'",
          'nodename nor servname provided, or not known',
          8,
        ),
        false,
      ),
      (
        const SocketException(
          "Failed host lookup: 'relay.example.org'",
          osError: OSError('Temporary failure in name resolution', -3),
        ),
        false,
      ),
      // The read has already waited out its own deadline.
      (TimeoutException('Relay request timed out'), false),
      (RelayTimeoutException(RelayCall.query, 'Relay query timed out'), false),
      // Or the relay's: it ran the query until its deadline cut it off, and
      // answers 503 with this body. A search throws the second; the first is
      // its base, which other relay reads throw.
      (RelayException(503, _queryTimedOut), false),
      (RelayQueryException(503, _queryTimedOut), false),
      // Its owner aborted it: the answer is no longer wanted.
      (http.RequestAbortedException(), false),
      // The session's rate-limit gate owns this pause.
      (RelayException(429, 'rate-limited: retry in 5s'), false),
      (RelayException(400, ''), false),
      (RelayException(401, ''), false),
      (RelayException(403, ''), false),
      (RelayException(404, ''), false),
      (RelayException(413, ''), false),
      (RelayException(422, ''), false),
      // The same over the socket: a rate limit, refusals, and the relay's
      // own deadline for the query, which the same read would meet again.
      (
        RelayClosedException(RelayCall.history, 'rate-limited: slow down'),
        false,
      ),
      (RelayClosedException(RelayCall.history, 'restricted: no'), false),
      (RelayClosedException(RelayCall.history, 'auth-required: sign'), false),
      (RelayClosedException(RelayCall.history, 'invalid: bad filter'), false),
      (
        RelayClosedException(RelayCall.history, 'error: query timed out'),
        false,
      ),
      // A retired session, an insecure connection and a bad answer.
      (StateError('Relay query belongs to a retired session'), false),
      (const HandshakeException('bad certificate'), false),
      (const FormatException('not JSON'), false),
    ];
    for (final (error, retried) in cases) {
      expect(isRetryableRead(error), retried, reason: '$error');
      expect(
        ReadRetries(random: _Jitter(0)).waitAfter(error),
        retried ? const Duration(milliseconds: 500) : null,
        reason: '$error',
      );
    }

    // URLSession, by the NSURLErrorDomain code of its error. Only a
    // connection to the relay that was refused or lost is read again.
    const urlCodes = <(int code, bool retried, String name)>[
      (-1004, true, 'cannot connect to host'),
      (-1005, true, 'network connection lost'),
      // The device has no connection it may use: a retry would fail at once.
      (-1009, false, 'not connected to the internet'),
      (-1018, false, 'international roaming off'),
      (-1020, false, 'cellular data not allowed'),
      // The relay's name was not resolved.
      (-1003, false, 'cannot find host'),
      (-1006, false, 'DNS lookup failed'),
      // A timeout, an insecure connection and codes that give no reason.
      (-1001, false, 'timed out'),
      (-1200, false, 'secure connection failed'),
      (-1202, false, 'server certificate untrusted'),
      (-1019, false, 'call is active'),
      (-999, false, 'cancelled'),
    ];
    for (final (code, retried, name) in urlCodes) {
      expect(isRetryableUrlErrorCode(code), retried, reason: '$code, $name');
    }
  });
}
