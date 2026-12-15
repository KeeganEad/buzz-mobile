import 'dart:math' as math;

import '../../hosted/builderlab_account.dart' show AccountFailure;
import 'activity_client.dart';

const _backoffBase = Duration(seconds: 1);
const _backoffMax = Duration(minutes: 5);

/// The longest `Retry-After` honoured, so a huge one can't overflow a timer.
const _retryAfterMax = Duration(hours: 1);

/// A failure that may clear by itself: the network, a timeout (including
/// 408), the relay busy (429) or failing (5xx), or sign-in that couldn't
/// reach its server. Any other refusal, an account signed out or denied, or
/// a malformed answer won't.
bool isTransientActivityFailure(Object error) => switch (error) {
  BuzzV1Exception(:final status) =>
    status == 408 || status == 429 || status >= 500,
  AccountFailure.unavailable => true,
  AccountFailure() || FormatException() => false,
  _ => true,
};

/// Whether the relay itself named a wait: a 429 or any `Retry-After`. That
/// wait is honoured even when something else asks to try again sooner.
bool activityRetryAsked(Object error) =>
    error is BuzzV1Exception &&
    (error.status == 429 || (error.retryAfter ?? Duration.zero).inSeconds > 0);

/// The `Retry-After` in [error], clamped to an hour, or zero without one.
Duration activityRetryAfter(Object? error) => error is BuzzV1Exception
    ? Duration(
        milliseconds: math.min(
          error.retryAfter?.inMilliseconds ?? 0,
          _retryAfterMax.inMilliseconds,
        ),
      )
    : Duration.zero;

/// Exponential backoff with jitter after [failures] in a row (at least one),
/// or the relay's `Retry-After` in [error] when that is longer.
Duration activityRetryDelay(int failures, math.Random random, Object? error) {
  final exponent = math.min(math.max(failures - 1, 0), 20);
  final backoff = math.min(
    _backoffMax.inMilliseconds,
    _backoffBase.inMilliseconds * (1 << exponent),
  );
  final jittered = (backoff * (0.5 + random.nextDouble() / 2)).round();
  final asked = activityRetryAfter(error).inMilliseconds;
  return Duration(milliseconds: math.max(asked, jittered));
}

const _stepBackoffBase = Duration(seconds: 2);

/// The wait before retry [failures] (from 0) of a one-time step (the
/// carryover, the heal, a mute change): doubling from 2 s up to 5 minutes,
/// with jitter so many clients don't retry together.
Duration oneTimeBackoff(int failures, math.Random random) {
  final wait = math.min(
    _backoffMax.inMilliseconds,
    _stepBackoffBase.inMilliseconds * (1 << math.min(failures, 20)),
  );
  return Duration(
    milliseconds: (wait * (0.5 + random.nextDouble() / 2)).round(),
  );
}
