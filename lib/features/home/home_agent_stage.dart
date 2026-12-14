import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, lerpDouble;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../../shared/theme/buzz_icons.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/ios_composition_layer.dart';
import 'buzz_meadow.dart';

const _pullDistance = 150.0;
// One clock for the handoff. The flowers coast past the bee's landing.
const _coastDuration = Duration(milliseconds: 1040);
const _flight = Interval(0, .5);
const _headerIn = Interval(.1, .32, curve: Curves.easeOutCubic);

/// The briefing and voice stage share the same garden boundary, above the dock.
const homeGardenStart = .46;

/// One Home gesture in logical pixels. While held, follow the finger. On
/// release the bee settles at center and the garden carries the momentum.
class _GardenThrow {
  Offset pull = Offset.zero;
  Offset momentum = Offset.zero;
  Offset breeze = Offset.zero;
  double held = 0;

  void release(Offset velocity) {
    // At takeoff the first Bezier control point continues the finger's
    // velocity for a third of the 520 ms flight, bounded below in position().
    final speed = velocity.distance;
    final v = speed > 2600 ? velocity * (2600 / speed) : velocity;
    final seconds = _coastDuration.inMilliseconds * _flight.end / 1000;
    momentum = Offset(v.dx, math.min(0, v.dy)) * (seconds / 3);
  }

  Offset get projected => pull + momentum + const Offset(-52, -116);

  // While dragging, wake tracks the finger. Once the glide finishes it
  // controls the entire return trip, even after a very short initial flick.
  double portion(double progress, double coast) {
    if (held == 0) return progress;
    return (progress / lerpDouble(held, 1, coast)!).clamp(0.0, 1.0);
  }

  Offset travel(double progress, double coast) =>
      Offset.lerp(pull, projected, coast)! * portion(progress, coast);

  Offset position(
    Offset dock,
    Size field,
    double size,
    double progress,
    double t,
  ) {
    final edge = math.min(field.width / 2, size * .75 + Grid.xs);
    final top = (field.height - Grid.xxxl) * homeGardenStart + size * .75;
    // A long drag can continue scrolling the world past the flight area.
    final heldPoint = Offset(
      (dock.dx + pull.dx).clamp(edge, math.max(dock.dx, field.width - edge)),
      (dock.dy + pull.dy).clamp(math.min(top, dock.dy), dock.dy),
    );
    // The last two Bezier control points coincide for a soft landing.
    final center = field.center(Offset.zero);
    final lead = Offset(
      (heldPoint.dx + momentum.dx).clamp(edge, field.width - edge),
      (heldPoint.dy + momentum.dy).clamp(
        math.min(top, heldPoint.dy),
        heldPoint.dy,
      ),
    );
    final eased = t * t * (3 - 2 * t);
    final path =
        Offset.lerp(heldPoint, center, eased)! +
        (lead - heldPoint) * (3 * t * (1 - t) * (1 - t));
    return dock + (path - dock) * portion(progress, eased);
  }
}

/// Moves the same bee between its dock, the Home garden and other screens.
class HomeAgentStage extends HookWidget {
  const HomeAgentStage({
    required this.agentName,
    required this.onHome,
    required this.camera,
    required this.wake,
    required this.awake,
    required this.accent,
    required this.motion,
    required this.microphoneLevel,
    required this.onWake,
    required this.onDismiss,
    required this.onSettle,
    this.status,
    this.transcript,
    this.reply,
    this.dmNote,
    this.compact = false,
    this.onFinish,
    this.onTalk,
    this.onInterrupt,
    super.key,
  });

  final String agentName;
  final bool Function() onHome;
  final ValueNotifier<Offset> camera;
  final AnimationController wake;
  final bool awake;
  final Color accent;
  final BuzzBeeMotion motion;
  final ValueNotifier<double> microphoneLevel;
  final VoidCallback onWake;
  final VoidCallback onDismiss;
  final VoidCallback onSettle;
  final String? status;
  final String? transcript;
  final String? reply;
  final String? dmNote;
  final bool compact;
  final VoidCallback? onFinish;
  final VoidCallback? onTalk;
  final VoidCallback? onInterrupt;

  @override
  Widget build(BuildContext context) {
    final frame = useMemoized(() => ValueNotifier(0));
    useEffect(() => frame.dispose, [frame]);
    final reduce = MediaQuery.disableAnimationsOf(context);
    final flight = useRef(_GardenThrow());
    final cancelled = useRef(false);
    final coast = useAnimationController(
      // Closing a detail sheet remounts an already open conversation.
      initialValue: awake ? 1 : 0,
      duration: _coastDuration,
    );
    final movement = useMemoized(() => Listenable.merge([wake, coast]), [
      wake,
      coast,
    ]);
    double glide() {
      final remaining = 1 - coast.value;
      return 1 - remaining * remaining;
    }

    void pan() {
      final path = flight.value;
      camera.value = reduce || wake.value == 0 || !onHome()
          ? Offset.zero
          : path.travel(wake.value, glide()) * .48 + path.breeze * wake.value;
    }

    useEffect(() {
      movement.addListener(pan);
      return () => movement.removeListener(pan);
    }, [movement, camera, reduce, onHome]);
    final lifecycle = useAppLifecycleState();
    final animate =
        awake &&
        motion != BuzzBeeMotion.resting &&
        TickerMode.valuesOf(context).enabled &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        !MediaQuery.disableAnimationsOf(context);
    useEffect(() {
      if (!animate) return null;
      final thinking = motion == BuzzBeeMotion.thinking;
      final start = thinking ? 0 : frame.value;
      var previous = start;
      // Step the small dot sprite at 30 fps only during active voice states.
      final ticker = Timer.periodic(const Duration(milliseconds: 33), (tick) {
        final ms = start + tick.tick * 33;
        if (!compact && onHome()) {
          final elapsed = ms - previous;
          if (thinking) {
            final from = previous ~/ 2500 == ms ~/ 2500
                ? previous
                : ms - ms % 2500;
            flight.value.breeze += BuzzBee.travel(ms) - BuzzBee.travel(from);
          } else {
            flight.value.breeze +=
                Offset(2 * math.sin(ms / 1800), -7) * (elapsed / 1000);
          }
          pan();
        }
        previous = ms;
        frame.value = ms;
      });
      return ticker.cancel;
    }, [frame, animate, motion, compact]);

    Widget bee(Size size, Color color) => RepaintBoundary(
      child: CustomPaint(
        size: size,
        painter: BuzzBee(
          color,
          motion: animate ? motion : BuzzBeeMotion.resting,
          frame: animate ? frame : null,
          microphoneLevel: microphoneLevel,
        ),
      ),
    );

    final onFaceTap = onFinish ?? onInterrupt ?? onTalk;
    final tapLabel = onFinish != null
        ? 'Finish voice command'
        : onInterrupt != null
        ? 'Interrupt reply and talk'
        : 'Talk to $agentName';
    if (compact) {
      return SafeArea(
        child: Align(
          alignment: Alignment.bottomRight,
          child: Padding(
            padding: const EdgeInsets.only(right: Grid.sm, bottom: Grid.xxs),
            child: Semantics(
              button: true,
              label: tapLabel,
              child: IconButton.filled(
                onPressed: onFaceTap,
                style: IconButton.styleFrom(
                  minimumSize: const Size.square(Grid.xxl),
                  backgroundColor: accent,
                  foregroundColor: Colors.black,
                ),
                icon: bee(
                  const Size(Grid.lg, Grid.md),
                  onFaceTap == null
                      ? Theme.of(context).colorScheme.onSurface
                      : Colors.black,
                ),
              ),
            ),
          ),
        ),
      );
    }
    void update(DragUpdateDetails details) {
      wake.value = (wake.value - details.delta.dy / _pullDistance).clamp(0, 1);
    }

    void launch(Offset velocity) {
      if (onHome() && !reduce) {
        flight.value.release(velocity);
        unawaited(coast.forward(from: 0));
      }
      onWake();
    }

    void end(DragEndDetails details) {
      if (cancelled.value) {
        onSettle();
      } else if (!awake && wake.value >= 0.22) {
        launch(details.velocity.pixelsPerSecond);
      } else if (awake && wake.value <= 0.72) {
        onDismiss();
      } else {
        onSettle();
      }
    }

    final dock = GestureDetector(
      key: const ValueKey('home-agent-dock'),
      dragStartBehavior: DragStartBehavior.down,
      onPanStart: (_) {
        if (!awake) {
          flight.value = _GardenThrow();
          coast.reset();
        }
      },
      onPanUpdate: (details) {
        if (!awake && onHome() && !reduce) {
          final path = flight.value;
          path.pull += details.delta;
          path.held = (-path.pull.dy / _pullDistance).clamp(0, 1);
          wake.value = path.held;
        } else {
          update(details);
        }
      },
      onPanEnd: end,
      onPanCancel: onSettle,
      child: awake
          ? IconButton.filled(
              tooltip: 'Dock $agentName',
              autofocus: true,
              onPressed: onDismiss,
              style: IconButton.styleFrom(
                minimumSize: const Size.square(Grid.xxl),
                backgroundColor: accent,
                foregroundColor: Colors.black,
              ),
              icon: const Icon(BuzzIcons.x),
            )
          : Semantics(
              button: true,
              label: 'Wake $agentName',
              hint: 'Pull up to talk',
              onTap: () {
                flight.value = _GardenThrow();
                launch(Offset.zero);
              },
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: accent,
                  shape: BoxShape.circle,
                ),
                child: const SizedBox.square(dimension: Grid.xxl),
              ),
            ),
    );

    final keyboard = awake ? 0.0 : MediaQuery.viewInsetsOf(context).bottom;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tint = darkColorScheme.scrim.withValues(alpha: dark ? .48 : .76);
    final backdrop = AnimatedBuilder(
      animation: wake,
      builder: (_, child) {
        if ((wake.value == 0 && !awake) || onHome()) {
          return const SizedBox.shrink();
        }
        // The conversation spans several UIKit and Flutter surfaces. A
        // Flutter filter can only sample the current composition slice.
        final shade = Opacity(opacity: wake.value, child: child);
        const blurKey = ValueKey('home-agent-blur');
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle.light,
          child: defaultTargetPlatform == TargetPlatform.iOS
              ? IosCompositionLayer.blurred(key: blurKey, child: shade)
              : ClipRect(
                  child: BackdropFilter(
                    key: blurKey,
                    filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                    child: shade,
                  ),
                ),
        );
      },
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: const Alignment(0, -.12),
            radius: .55,
            colors: [
              Color.alphaBlend(accent.withValues(alpha: .10), tint),
              tint,
            ],
          ),
        ),
      ),
    );
    final entrance = awake && onHome() && !reduce
        ? coast.drive(CurveTween(curve: _headerIn))
        : const AlwaysStoppedAnimation(1.0);
    final controls = Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final dockCenter = Offset(
              constraints.maxWidth - Grid.sm - Grid.xxl / 2,
              constraints.maxHeight - Grid.xxs - Grid.xxl / 2,
            );
            final height = math.max(0.0, constraints.maxHeight - Grid.xxxl);
            final center = Offset(constraints.maxWidth / 2, height / 2);
            final beeHeight = math.min(100.0, height * .19);
            final gap = beeHeight * .8;
            return Stack(
              fit: StackFit.expand,
              children: [
                if (awake)
                  GestureDetector(
                    key: const ValueKey('home-agent-face'),
                    behavior: HitTestBehavior.opaque,
                    dragStartBehavior: DragStartBehavior.down,
                    onVerticalDragUpdate: update,
                    onVerticalDragEnd: end,
                    onVerticalDragCancel: onSettle,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Grid.sm,
                        0,
                        Grid.sm,
                        Grid.xxxl,
                      ),
                      child: FadeTransition(
                        opacity: wake,
                        child: FadeTransition(
                          opacity: entrance,
                          child: _conversation(
                            context,
                            gap,
                            height,
                            animate ? frame : null,
                          ),
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  right: Grid.sm,
                  bottom: Grid.xxs,
                  child: FadeTransition(
                    opacity: awake
                        ? entrance
                        : wake.drive(
                            Tween(
                              begin: 1.0,
                              end: 0.0,
                            ).chain(CurveTween(curve: const Interval(0, .36))),
                          ),
                    child: dock,
                  ),
                ),
                AnimatedBuilder(
                  animation: movement,
                  builder: (context, child) {
                    final progress = wake.value;
                    final garden = onHome();
                    final size = garden ? math.min(68.0, beeHeight) : beeHeight;
                    final target = garden
                        ? constraints.biggest.center(Offset.zero)
                        : center;
                    final t = _flight.transform(coast.value);
                    final point = garden && !reduce
                        ? flight.value.position(
                            dockCenter,
                            constraints.biggest,
                            size,
                            progress,
                            t,
                          )
                        : Offset.lerp(dockCenter, target, progress)! -
                              Offset(
                                0,
                                reduce
                                    ? 0
                                    : Grid.lg * math.sin(math.pi * progress),
                              );
                    final lift = garden && !reduce
                        ? math.sin(math.pi * t) * progress
                        : 0.0;
                    final spread = progress + .08 * lift;
                    final width = lerpDouble(Grid.lg, size * 1.44, spread)!;
                    final spriteHeight = lerpDouble(Grid.md, size, spread)!;
                    final sprite = Semantics(
                      button: onFaceTap != null,
                      label: onFaceTap == null ? null : tapLabel,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onFaceTap,
                        dragStartBehavior: DragStartBehavior.down,
                        onVerticalDragUpdate: update,
                        onVerticalDragEnd: end,
                        onVerticalDragCancel: onSettle,
                        child: bee(
                          Size(width, spriteHeight),
                          Color.lerp(
                            Colors.black,
                            accent,
                            (progress * 4).clamp(0, 1),
                          )!,
                        ),
                      ),
                    );
                    // Quiet the flowers immediately under the moving dots.
                    final flying = garden && (awake || progress > 0);
                    final foreground = flying
                        ? DecoratedBox(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color: darkColorScheme.surfaceContainerLow
                                      .withValues(alpha: progress),
                                  spreadRadius: Grid.half,
                                  blurRadius: Grid.xs,
                                ),
                              ],
                            ),
                            child: sprite,
                          )
                        : sprite;
                    return Positioned(
                      left: point.dx - width / 2,
                      top: point.dy - spriteHeight / 2,
                      child: IgnorePointer(
                        ignoring: onFaceTap == null,
                        child: Transform.rotate(
                          angle:
                              (flight.value.momentum.dx / 620 - .08).clamp(
                                -.28,
                                .28,
                              ) *
                              lift,
                          child: foreground,
                        ),
                      ),
                    );
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        backdrop,
        FocusScope(
          canRequestFocus: awake,
          onKeyEvent: (_, event) {
            if (awake &&
                event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              onDismiss();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          // Flutter can report a cancelled, already accepted pan as a drag
          // end with zero velocity. Never treat an interruption as a release.
          child: Listener(
            onPointerDown: (_) => cancelled.value = false,
            onPointerCancel: (_) => cancelled.value = true,
            child: controls,
          ),
        ),
      ],
    );
  }

  Widget _conversation(
    BuildContext context,
    double gap,
    double height,
    ValueNotifier<int>? frame,
  ) {
    final garden = onHome();
    final align = garden ? TextAlign.start : TextAlign.center;
    final axis = garden
        ? CrossAxisAlignment.stretch
        : CrossAxisAlignment.center;
    final theme = AppTheme.dark();
    final type = theme.textTheme;
    final muted = theme.colorScheme.onSurfaceVariant;
    final hasText = transcript != null || reply != null || dmNote != null;
    final heading = Column(
      crossAxisAlignment: axis,
      children: [
        Row(
          mainAxisAlignment: garden
              ? MainAxisAlignment.start
              : MainAxisAlignment.center,
          children: [
            RepaintBoundary(
              child: CustomPaint(
                key: const ValueKey('home-voice-meter'),
                size: const Size(Grid.xl, Grid.md),
                painter: _VoiceMeter(accent, motion, frame, microphoneLevel),
              ),
            ),
            const SizedBox(width: Grid.twelve),
            Flexible(
              child: Semantics(
                header: true,
                child: Text(
                  agentName,
                  textAlign: align,
                  style: type.titleSmall!.copyWith(color: accent),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: Grid.xxs),
        Semantics(
          liveRegion: true,
          child: HomeReveal(
            key: ValueKey(status),
            child: Text(
              status ?? 'Tap the bee to talk',
              textAlign: align,
              style: hasText
                  ? type.titleSmall!.copyWith(color: muted)
                  : type.headlineLarge,
            ),
          ),
        ),
      ],
    );
    final answer = HomeReveal(
      key: ValueKey((transcript, reply, dmNote)),
      child: Column(
        crossAxisAlignment: axis,
        children: [
          for (final line in [?dmNote, ?reply])
            Padding(
              padding: const EdgeInsets.only(bottom: Grid.twelve),
              child: Semantics(
                liveRegion: true,
                child: Text(line, textAlign: align, style: type.titleLarge),
              ),
            ),
          if (transcript case final heard?)
            Text(
              heard,
              textAlign: align,
              style: reply == null
                  ? type.titleLarge
                  : type.bodyLarge!.copyWith(color: muted),
            ),
        ],
      ),
    );
    if (garden) {
      return Align(
        alignment: Alignment.topCenter,
        child: SizedBox(
          width: 600 - 2 * Grid.sm,
          height: height * homeGardenStart,
          child: SingleChildScrollView(
            primary: false,
            key: ValueKey((transcript, reply, dmNote)),
            padding: const EdgeInsets.only(top: Grid.md, bottom: Grid.xs),
            child: Column(
              crossAxisAlignment: axis,
              children: [
                heading,
                const SizedBox(height: Grid.xs),
                answer,
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      children: [
        Expanded(
          child: Center(
            child: SingleChildScrollView(primary: false, child: heading),
          ),
        ),
        SizedBox(height: gap * 2),
        Expanded(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540),
            child: SingleChildScrollView(
              primary: false,
              key: ValueKey((transcript, reply, dmNote)),
              child: answer,
            ),
          ),
        ),
      ],
    );
  }
}

/// Matches the meadow dots and shares the bee's clock. Only the listening
/// pattern uses microphone input. Playback is a pulse, not a second mic.
class _VoiceMeter extends CustomPainter {
  _VoiceMeter(this.color, this.motion, this.frame, this.level)
    : super(repaint: frame);

  final Color color;
  final BuzzBeeMotion motion;
  final ValueNotifier<int>? frame;
  final ValueNotifier<double> level;

  @override
  void paint(Canvas canvas, Size size) {
    final time = (frame?.value ?? 0) / 175;
    final paint = Paint()..color = color;
    final volume = frame == null
        ? .5
        : math.sqrt((level.value * 5).clamp(0.0, 1.0));
    for (var x = -4; x <= 4; x++) {
      final wave = .5 + .5 * math.cos(x * 1.2 - time);
      final envelope = 1 - x.abs() / 5;
      final amplitude = switch (motion) {
        BuzzBeeMotion.listening => volume * (2 + wave) * envelope,
        BuzzBeeMotion.thinking => wave * wave,
        BuzzBeeMotion.speaking => (1 + wave * 2) * envelope,
        BuzzBeeMotion.resting => 0.0,
      };
      for (var y = -3; y <= 3; y++) {
        final strength = (1 + amplitude - y.abs()).clamp(0.0, 1.0);
        if (strength == 0) continue;
        canvas.drawCircle(
          size.center(Offset(x * 5.5, y * 4.5)),
          1.8 * strength,
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_VoiceMeter old) =>
      old.motion != motion ||
      old.color != color ||
      old.frame != frame ||
      old.level != level;
}

/// A short entrance without keeping stale speech or old counts on screen.
class HomeReveal extends StatelessWidget {
  const HomeReveal({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      builder: (_, value, child) => Transform.translate(
        offset: Offset(0, Grid.xxs * (1 - value)),
        child: Opacity(opacity: value, child: child),
      ),
      child: child,
    );
  }
}
