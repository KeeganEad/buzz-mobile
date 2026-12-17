import 'package:buzz/shared/widgets/reduce_motion.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/buzz_icons.dart';
import '../theme/theme.dart';
import 'adaptive_conversation_pane.dart';

class InboxReadSwipe extends HookWidget {
  const InboxReadSwipe({
    required this.id,
    required this.onAction,
    this.captureAction,
    this.isRead = false,
    this.backgroundKey,
    super.key,
    required this.child,
  });
  final String id;
  final VoidCallback onAction;

  /// Capture state from non-reactive sources when the drag begins.
  final VoidCallback Function()? captureAction;
  final bool isRead;
  final Key? backgroundKey;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    const threshold = .58;
    final gestureRead = useRef<VoidCallback?>(null);
    final progress = useValueNotifier(0.0);
    final pulse = useAnimationController(
      duration: const Duration(milliseconds: 180),
    );
    final reducedMotion = reduceMotionOf(context);
    final accent = context.appColors.success;
    final android = defaultTargetPlatform == TargetPlatform.android;
    final gestures = MediaQuery.gestureSettingsOf(context);
    final label = isRead ? 'Mark unread' : 'Mark read';
    final swipe = Semantics(
      customSemanticsActions: {CustomSemanticsAction(label: label): onAction},
      child: Dismissible(
        dragStartBehavior: android
            ? DragStartBehavior.down
            : DragStartBehavior.start,
        key: ValueKey(id),
        direction: DismissDirection.endToStart,
        dismissThresholds: const {DismissDirection.endToStart: threshold},
        confirmDismiss: (_) async {
          (gestureRead.value ?? onAction)();
          gestureRead.value = null;
          return false;
        },
        onUpdate: (details) {
          if (details.progress == 0) {
            gestureRead.value = null;
          } else {
            gestureRead.value ??= captureAction?.call() ?? onAction;
          }
          progress.value = (details.progress / threshold).clamp(0.0, 1.0);
          if (details.reached == details.previousReached) return;
          if (details.reached) {
            HapticFeedback.mediumImpact();
            if (!reducedMotion) pulse.forward(from: 0);
          } else {
            pulse.reset();
          }
        },
        background: Padding(
          key: backgroundKey,
          padding: const EdgeInsetsDirectional.only(end: Grid.sm),
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: ExcludeSemantics(
              child: AnimatedBuilder(
                animation: Listenable.merge([progress, pulse]),
                builder: (context, _) {
                  final amount = progress.value;
                  return Opacity(
                    opacity: amount,
                    child: Transform.scale(
                      scale: reducedMotion
                          ? 1
                          : (.5 + .5 * amount) *
                                (1 + .12 * math.sin(math.pi * pulse.value)),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox.square(
                              dimension: 44,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  DecoratedBox(
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: amount == 1
                                          ? accent
                                          : Colors.transparent,
                                    ),
                                  ),
                                  CircularProgressIndicator(
                                    value: amount,
                                    strokeWidth: 2,
                                    strokeAlign: -1,
                                    color: accent,
                                    backgroundColor: Colors.transparent,
                                  ),
                                  Icon(
                                    isRead ? BuzzIcons.mail : BuzzIcons.check,
                                    size: 22,
                                    color: amount == 1
                                        ? Colors.white
                                        : context.colors.primary,
                                  ),
                                ],
                              ),
                            ),
                            ...[
                              const SizedBox(height: Grid.quarter),
                              Text(
                                label,
                                style: context.textTheme.labelSmall?.copyWith(
                                  color: context.colors.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        // The swipe lays its child out loosely; a short card still fills the row.
        child: SizedBox(
          width: double.infinity,
          child: android
              ? MediaQueryOverride(
                  transform: (media) =>
                      media.copyWith(gestureSettings: gestures),
                  child: child,
                )
              : child,
        ),
      ),
    );
    return inboxGestureSlop(context, swipe);
  }
}

/// Match the pager and row thresholds so the inner read swipe wins a slow
/// horizontal drag. Vertical scrolling keeps its normal Android touch slop.
Widget inboxGestureSlop(BuildContext context, Widget child) {
  if (defaultTargetPlatform != TargetPlatform.android) return child;
  final gestures = MediaQuery.gestureSettingsOf(context);
  return MediaQueryOverride(
    transform: (media) => media.copyWith(
      gestureSettings: DeviceGestureSettings(
        touchSlop: 2 * (gestures.touchSlop ?? kTouchSlop),
      ),
    ),
    child: child,
  );
}
