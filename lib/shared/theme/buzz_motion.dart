import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

/// Shared motion for Buzz's own animations, so moments that mean the same
/// thing move the same way.
abstract final class BuzzMotion {
  /// AndroidX Material 3 Expressive default spatial spring.
  static const expansion = Duration(milliseconds: 420);
  static final Curve expansionCurve = SpringCurve(
    duration: expansion,
    stiffness: 380,
    dampingRatio: .8,
  );

  /// A selection that travels to a new place, such as the tab bar's fill:
  /// starts fast, so it keeps up with the content that already changed, and
  /// settles softly with no visible overshoot.
  static const Duration selection = Duration(milliseconds: 320);

  /// The curve paired with [selection].
  static final Curve selectionCurve = SpringCurve(
    duration: selection,
    stiffness: 420,
    dampingRatio: 0.9,
  );

  /// A press that squeezes and springs back, with a small, lively overshoot
  /// on release. Paired with [selection]'s duration.
  static final Curve pressCurve = SpringCurve(
    duration: selection,
    stiffness: 520,
    dampingRatio: 0.6,
  );

  /// A large-title header finishing its collapse or expansion after the
  /// finger lifts halfway through, as UIKit does: quick, with no overshoot.
  static const Duration headerSettle = Duration(milliseconds: 260);

  /// The curve paired with [headerSettle].
  static final Curve headerSettleCurve = SpringCurve(
    duration: headerSettle,
    stiffness: 480,
    dampingRatio: 1,
  );
}

/// A critically or near-critically damped spring sampled as a [Curve], for
/// widgets that take a duration and curve. Normalized so it ends exactly at 1.
class SpringCurve extends Curve {
  SpringCurve({
    required Duration duration,
    double stiffness = 400,
    double dampingRatio = 0.9,
  }) : _seconds = duration.inMicroseconds / Duration.microsecondsPerSecond,
       _simulation = SpringSimulation(
         SpringDescription.withDampingRatio(
           mass: 1,
           stiffness: stiffness,
           ratio: dampingRatio,
         ),
         0,
         1,
         0,
       );

  final double _seconds;
  final SpringSimulation _simulation;

  @override
  double transformInternal(double t) =>
      _simulation.x(t * _seconds) / _simulation.x(_seconds);
}
