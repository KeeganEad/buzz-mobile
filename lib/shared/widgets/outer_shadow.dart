import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;

/// Paints [shadows] around [shape] only outside it, so a see-through glass
/// fill shows what's behind it instead of its own shadow.
class OuterShadow extends StatelessWidget {
  const OuterShadow({
    required this.shape,
    required this.shadows,
    required this.child,
    super.key,
  });

  final ShapeBorder shape;
  final List<BoxShadow> shadows;
  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _OuterShadowPainter(
      shape,
      shadows,
      Directionality.maybeOf(context),
    ),
    child: child,
  );
}

class _OuterShadowPainter extends CustomPainter {
  const _OuterShadowPainter(this.shape, this.shadows, this.direction);

  final ShapeBorder shape;
  final List<BoxShadow> shadows;
  final TextDirection? direction;

  @override
  void paint(Canvas canvas, Size size) {
    if (shadows.isEmpty) return;
    final rect = Offset.zero & size;
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(rect.inflate(size.longestSide + 200))
      ..addPath(
        shape.getOuterPath(rect, textDirection: direction),
        Offset.zero,
      );
    canvas
      ..save()
      ..clipPath(outside);
    for (final shadow in shadows) {
      final bounds = rect.shift(shadow.offset).inflate(shadow.spreadRadius);
      canvas.drawPath(
        shape.getOuterPath(bounds, textDirection: direction),
        shadow.toPaint(),
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OuterShadowPainter old) =>
      old.shape != shape ||
      old.direction != direction ||
      !listEquals(old.shadows, shadows);
}
