import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The dotted PhoneOS meadow blooms as the active relay gets busier.
class BuzzMeadow extends CustomPainter {
  BuzzMeadow({required this.bloom, required this.accent, this.camera})
    : super(repaint: camera);

  final ValueNotifier<Offset>? camera;

  final double bloom;
  final Color accent;

  static double density(int messages) =>
      .34 + .66 * (math.log(messages + 1) / math.log(501)).clamp(0, 1);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || bloom == 0) return;
    final ink = Paint();
    final pan = camera?.value ?? Offset.zero;
    // As in PhoneOS, seed each tile in world coordinates. Crossing a screen
    // edge reveals more garden without reseeding the visible flowers.
    const pitch = 37.0;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (final layer in const [.45, 1.0]) {
      final origin = pan * layer;
      final firstRow = (origin.dy / pitch).floor() - 1;
      final firstCol = (origin.dx / pitch).floor() - 1;
      final lastRow = firstRow + (size.height / pitch).ceil() + 2;
      final lastCol = firstCol + (size.width / pitch).ceil() + 2;
      for (var row = firstRow; row <= lastRow; row++) {
        for (var col = firstCol; col <= lastCol; col++) {
          double hash(int k) {
            final v =
                math.sin(col * 127.1 + row * 311.7 + k * 74.7) * 43758.5453;
            return v - v.floor();
          }

          final radius = 3 + hash(4) * 7;
          if ((radius < 6) != (layer < 1)) continue;
          final wx = (col + .2 + hash(2) * .6) * pitch;
          final wy = (row + .2 + hash(3) * .6) * pitch;
          final x = wx - origin.dx;
          final y = wy - origin.dy;
          final angle = hash(5) * math.pi;
          final light = hash(6);
          final path = .52 + .25 * math.sin(wy / size.height * 6 + .4);
          final bank = ((wx / size.width - path).abs() * 3).clamp(0.0, 1.0);
          final edge = (y / size.height * 4).clamp(0.0, 1.0);
          final strength = .15 + .85 * bank;
          final opening =
              ((bloom * strength - hash(1)) * 6).clamp(0.0, 1.0) * edge;
          if (x > size.width - 116 && y > size.height - 120) continue;
          final center = Offset(x, y);
          ink.color = accent.withValues(
            alpha: (.16 + .42 * light) * edge * bloom,
          );
          canvas.drawCircle(center, .6 + light * .7, ink);
          if (opening == 0) continue;
          final color = light > .78 ? Colors.white : accent;
          ink.color = color.withValues(alpha: (.38 + .62 * light) * opening);
          final petals = radius > 7 ? 8 : 6;
          for (var petal = 0; petal < petals; petal++) {
            final a = angle + petal * 2 * math.pi / petals;
            final offset = Offset.fromDirection(
              a,
              radius * (.65 + .35 * opening),
            );
            canvas.drawCircle(center + offset, radius * .25 * opening, ink);
          }
          ink.color = (light > .78 ? accent : Colors.white).withValues(
            alpha: opening * .85,
          );
          canvas.drawCircle(center, radius * .21, ink);
        }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(BuzzMeadow oldDelegate) =>
      oldDelegate.bloom != bloom ||
      oldDelegate.accent != accent ||
      oldDelegate.camera != camera;
}

enum BuzzBeeMotion { resting, listening, thinking, speaking }

/// The bee mark and conversation poses from PhoneOS Buzz mode.
class BuzzBee extends CustomPainter {
  BuzzBee(
    this.color, {
    this.motion = BuzzBeeMotion.resting,
    this.frame,
    this.microphoneLevel,
  }) : super(repaint: frame);

  final Color color;
  final BuzzBeeMotion motion;
  final ValueNotifier<int>? frame;
  final ValueNotifier<double>? microphoneLevel;

  // The camera travels in the direction the bee faces, slowing to land
  // after 1.6 seconds and holding still while the bee turns.
  static const _headings = [-1, 0, 1, 0];
  static Offset travel(int ms) {
    final heading = _headings[(ms ~/ 2500) % _headings.length];
    final p = ((ms % 2500) / 1600).clamp(0.0, 1.0);
    return Offset.fromDirection((heading - 2) * math.pi / 4, 130 * p * (2 - p));
  }

  static const _rows = [
    '.....#.#.....',
    '......#......',
    '....#####....',
    '.##.#.#.#.##.',
    '###.#.#.#.###',
    '###.#...#.###',
    '.##.#.#.#.##.',
    '....#...#....',
    '.....###.....',
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final pitch = math.min(
      size.width / _rows.first.length,
      size.height / _rows.length,
    );
    final ms = frame?.value ?? 0;
    final leg = ms % 2500;
    final working = motion == BuzzBeeMotion.thinking;
    final flying = working && leg < 1600;
    final level = microphoneLevel?.value.clamp(0.0, 1.0) ?? 0.0;
    final fold = flying
        ? const [0, 1, 2, 1][(ms ~/ 110) % 4]
        : motion == BuzzBeeMotion.listening && level > 0.3
        ? (ms ~/ 160) % 2
        : 0;
    final mouth = motion == BuzzBeeMotion.speaking
        ? 0.55 + 0.45 * math.sin(ms / 58) * math.cos(ms / 117)
        : 0.0;
    final nod = switch (motion) {
      BuzzBeeMotion.listening => math.sin(ms / 350) * (0.3 + level),
      BuzzBeeMotion.thinking => flying ? math.sin(ms / 100) * 0.22 : 0.0,
      BuzzBeeMotion.speaking => math.sin(ms / 420) * 0.28,
      BuzzBeeMotion.resting => 0.0,
    };
    final ink = Paint()..color = color;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2 + nod * pitch);
    final unit = working ? pitch * 0.65 : pitch;
    canvas.scale(unit);
    if (working) {
      const headings = _headings;
      final index = (ms ~/ 2500) % headings.length;
      final turn = Curves.easeInOut.transform(
        ((leg - 2100) / 400).clamp(0.0, 1.0),
      );
      final heading =
          headings[index] +
          (headings[(index + 1) % headings.length] - headings[index]) * turn;
      canvas.rotate(heading * math.pi / 4);
    }
    for (var y = 0; y < _rows.length; y++) {
      for (var x = 0; x < _rows[y].length; x++) {
        final column = x - 6;
        final row = y - 4;
        if (_rows[y][x] != '#' || column.abs() >= 7 - fold) continue;
        if (mouth > .3 && row == 2 && column.abs() <= 1) continue;
        canvas.drawCircle(
          Offset(
            column.toDouble(),
            row.toDouble() + (row >= 2 ? mouth * .6 : 0),
          ),
          .39,
          ink,
        );
      }
    }
    if (frame != null && ms % 3800 >= 3670) {
      canvas.drawCircle(const Offset(-1, -1), .39, ink);
      canvas.drawCircle(const Offset(1, -1), .39, ink);
    }
    if (flying) {
      for (var lane = -1; lane <= 1; lane++) {
        final pulse = (ms / 520 + lane * .33) % 1;
        ink.color = color.withValues(
          alpha: color.a * .45 * math.sin(math.pi * pulse),
        );
        for (var dot = 0; dot < 3; dot++) {
          canvas.drawCircle(
            Offset(lane * 1.4, 5 + pulse * 2 + dot * .9),
            .28,
            ink,
          );
        }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(BuzzBee oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.motion != motion ||
      oldDelegate.frame != frame ||
      oldDelegate.microphoneLevel != microphoneLevel;
}
