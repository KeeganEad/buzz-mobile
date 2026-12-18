import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:flutter_hooks/flutter_hooks.dart';
import '../../shared/widgets/reduce_motion.dart';

/// Roll only changed digits. Keep the surrounding text on its baseline.
class RollingCount extends HookWidget {
  const RollingCount({
    required this.count,
    required this.style,
    required this.hasUpdates,
    this.prefix = '',
    this.suffix = '',
    this.semanticsLabel,
    super.key,
  });
  final int count;
  final TextStyle style;
  final bool hasUpdates;
  final String prefix, suffix;
  final String? semanticsLabel;
  @override
  Widget build(BuildContext context) {
    final reduced = reduceMotionOf(context);
    final route = ModalRoute.of(context);
    final uncovered = useState(true);
    final cover = route?.secondaryAnimation;
    useEffect(() {
      void update(AnimationStatus status) {
        uncovered.value = status == AnimationStatus.dismissed;
      }

      if (cover != null) update(cover.status);
      cover?.addStatusListener(update);
      return () => cover?.removeStatusListener(update);
    }, [cover]);
    final current = route?.isCurrent ?? true;

    final roll = useAnimationController(
      duration: const Duration(milliseconds: 220),
      initialValue: 1,
    );
    final watching =
        current &&
        hasUpdates &&
        uncovered.value &&
        TickerMode.valuesOf(context).enabled;
    // Keep the last displayed value while a conversation or another tab covers us.
    final lastVisible = useRef<int?>(null);
    final displayed = watching || reduced ? count : lastVisible.value ?? count;
    final text = '$prefix$displayed$suffix';
    final from = useRef(count);
    useEffect(() {
      final before = lastVisible.value;
      if (watching) lastVisible.value = count;
      if (watching && !reduced && before != null && before != count) {
        from.value = before;
        roll.forward(from: 0);
      } else {
        roll.value = 1;
      }
      return null;
    }, [count, watching, reduced]);

    return AnimatedBuilder(
      animation: roll,
      builder: (context, _) {
        if (roll.isCompleted) {
          return Text(text, style: style, semanticsLabel: semanticsLabel);
        }
        final before = from.value.toString();
        final after = count.toString();
        final width = math.max(before.length, after.length);
        final oldDigits = before.padLeft(width);
        final newDigits = after.padLeft(width);
        final t = Curves.easeOutCubic.transform(roll.value);
        final direction = count > from.value ? 1.0 : -1.0;
        Widget digit(String value, double offset, double alpha) =>
            FractionalTranslation(
              translation: Offset(0, offset),
              child: Opacity(
                opacity: alpha,
                child: Text(value.trim(), style: style),
              ),
            );
        final digits = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < width; i++)
              if (oldDigits[i] == newDigits[i])
                Text(newDigits[i], style: style)
              else
                ClipRect(
                  child: Stack(
                    children: [
                      digit(oldDigits[i], -direction * t, 1 - t),
                      digit(newDigits[i], direction * (1 - t), t),
                    ],
                  ),
                ),
          ],
        );
        final painter = TextPainter(
          text: TextSpan(text: after, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final targetWidth = painter.width;
        painter.dispose();
        return Text.rich(
          TextSpan(
            children: [
              TextSpan(text: prefix),
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                child: SizedBox(
                  width: targetWidth,
                  child: ClipRect(
                    child: OverflowBox(
                      alignment: AlignmentDirectional.centerEnd,
                      maxWidth: double.infinity,
                      fit: OverflowBoxFit.deferToChild,
                      child: digits,
                    ),
                  ),
                ),
              ),
              TextSpan(text: suffix),
            ],
          ),
          style: style,
          semanticsLabel: semanticsLabel ?? text,
        );
      },
    );
  }
}
