import 'dart:math' as math;

const _backoffMax = Duration(minutes: 5);
const _stepBackoffBase = Duration(seconds: 2);

/// The wait before retry [failures] (from 0) of a one-time step such as the
/// carryover: doubling from 2 s up to 5 minutes, with jitter so many clients
/// don't retry together.
Duration oneTimeBackoff(int failures, math.Random random) {
  final wait = math.min(
    _backoffMax.inMilliseconds,
    _stepBackoffBase.inMilliseconds * (1 << math.min(failures, 20)),
  );
  return Duration(
    milliseconds: (wait * (0.5 + random.nextDouble() / 2)).round(),
  );
}
