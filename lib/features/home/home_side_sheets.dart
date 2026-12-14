import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../../shared/theme/theme.dart';
import '../../shared/widgets/ios_composition_layer.dart';

enum HomeSide { messages, activity }

/// Keeps the Messages workspace mounted for drafts, links and app shortcuts.
class HomeSideSheets extends HookWidget {
  const HomeSideSheets({
    required this.side,
    required this.voiceRaised,
    required this.onChange,
    required this.home,
    required this.messages,
    required this.activity,
    super.key,
  });

  final HomeSide? side;
  final bool voiceRaised;
  final bool Function(HomeSide?) onChange;
  final Widget home;
  final Widget messages;
  final Widget activity;

  @override
  Widget build(BuildContext context) {
    final motion = useAnimationController(
      duration: const Duration(milliseconds: 230),
    );
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final drawing = useState(HomeSide.messages);
    final drag = useRef<double?>(null);

    void settle(HomeSide? target) {
      final value = target == null ? 0.0 : 1.0;
      if (reducedMotion) {
        motion.value = value;
      } else {
        motion.animateTo(value, curve: Curves.easeOutCubic);
      }
    }

    useEffect(() {
      if (side != null) drawing.value = side!;
      settle(side);
      return null;
    }, [side, reducedMotion]);
    final progress = useAnimation(motion);

    return PopScope(
      canPop: side == null || voiceRaised,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && side != null && !voiceRaised) onChange(null);
      },
      child: LayoutBuilder(
        builder: (context, box) {
          final width = box.maxWidth;
          final visible = progress > 0;
          final left = drawing.value == HomeSide.messages;
          Widget edge(HomeSide edgeSide) {
            final opening = side == null;
            final isLeft = edgeSide == HomeSide.messages;
            final sign = opening
                ? (isLeft ? 1 : -1)
                : (side == HomeSide.messages ? -1 : 1);
            final target = opening ? edgeSide : null;
            final label = opening
                ? (isLeft ? 'Open Messages' : 'Open Activity')
                : (side == HomeSide.messages
                      ? 'Close Messages'
                      : 'Close Activity');
            return Positioned(
              top: MediaQuery.paddingOf(context).top + Grid.xxl,
              bottom: MediaQuery.paddingOf(context).bottom + Grid.xxl,
              left: isLeft ? 0 : null,
              right: isLeft ? null : 0,
              width: Grid.lg,
              child: Semantics(
                label: label,
                button: true,
                onTap: () => onChange(target),
                child: GestureDetector(
                  key: ValueKey('home-edge-${edgeSide.name}'),
                  behavior: HitTestBehavior.translucent,
                  dragStartBehavior: DragStartBehavior.down,
                  onHorizontalDragStart: (_) {
                    motion.stop();
                    drag.value = 0;
                    if (opening) {
                      drawing.value = edgeSide;
                      motion.value = 0;
                    }
                  },
                  onHorizontalDragUpdate: (details) {
                    final distance =
                        (drag.value ?? 0) + details.delta.dx * sign;
                    drag.value = distance;
                    final fraction = (distance / width).clamp(0.0, 1.0);
                    motion.value = opening ? fraction : 1 - fraction;
                  },
                  onHorizontalDragEnd: (details) {
                    final distance = drag.value ?? 0;
                    drag.value = null;
                    if (distance >= 40 ||
                        (distance >= 22 &&
                            (details.primaryVelocity ?? 0) * sign >= 450)) {
                      if (!onChange(target)) settle(side);
                    } else {
                      settle(side);
                    }
                  },
                  onHorizontalDragCancel: () {
                    drag.value = null;
                    settle(side);
                  },
                ),
              ),
            );
          }

          Widget panel({required HomeSide position, required Widget child}) {
            final shown = visible && drawing.value == position;
            return Offstage(
              offstage: !shown,
              child: ExcludeFocus(
                excluding: side != position,
                child: ExcludeSemantics(
                  excluding: side != position,
                  child: FractionalTranslation(
                    translation: Offset(
                      (position == HomeSide.messages ? -1 : 1) * (1 - progress),
                      0,
                    ),
                    child: child,
                  ),
                ),
              ),
            );
          }

          return ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ExcludeSemantics(
                  excluding: side != null,
                  child: ExcludeFocus(
                    excluding: side != null,
                    child: FractionalTranslation(
                      translation: Offset(progress * (left ? 1 : -1), 0),
                      child: home,
                    ),
                  ),
                ),
                panel(position: HomeSide.messages, child: messages),
                if (visible && !left)
                  panel(
                    position: HomeSide.activity,
                    child: IosCompositionLayer(
                      color: context.colors.surface,
                      child: activity,
                    ),
                  ),
                if (side == null || side == HomeSide.activity)
                  edge(HomeSide.messages),
                if (side == null || side == HomeSide.messages)
                  edge(HomeSide.activity),
              ],
            ),
          );
        },
      ),
    );
  }
}
