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
import 'magnetic_stack.dart';

class InboxReadSwipe extends HookWidget {
  const InboxReadSwipe({
    required this.id,
    required this.onAction,
    this.isRead = false,
    this.staysInPlace = false,
    this.backgroundKey,
    this.fadeOnRead = false,
    this.stack,
    this.position = 0,
    this.section = '',
    this.segmentRadius,
    this.segmentColor,
    super.key,
    required this.child,
  });
  final MagneticStack? stack;
  final int position;
  final String section;
  final BorderRadius? segmentRadius;
  final Color? segmentColor;
  final String id;
  final VoidCallback onAction;
  final bool isRead;
  final bool staysInPlace;
  final Key? backgroundKey;
  final bool fadeOnRead;
  final Widget child;

  /// Continue the check after Dismissible has taken the card offscreen.
  static Widget completedRead(BuildContext context) =>
      _indicator(context, amount: 1, isRead: false);

  @override
  Widget build(BuildContext context) {
    const threshold = .58;
    final gestureRead = useRef<VoidCallback?>(null);
    final progress = useValueNotifier(0.0);
    final pulse = useAnimationController(
      duration: const Duration(milliseconds: 180),
    );
    final reducedMotion = reduceMotionOf(context);
    final android = defaultTargetPlatform == TargetPlatform.android;
    final gestures = MediaQuery.gestureSettingsOf(context);
    final label = isRead ? 'Mark unread' : 'Mark read';
    // Keep the child mounted when the read state changes mid-gesture.
    final fade = fadeOnRead && !isRead && !reducedMotion;
    final content = ValueListenableBuilder<double>(
      valueListenable: progress,
      child: child,
      builder: (_, value, child) => Opacity(
        opacity: fade ? 1 - const Interval(threshold, 1).transform(value) : 1,
        child: child,
      ),
    );
    final radius = segmentRadius;
    final start = useRef(0.0);
    final ownsDrag = useRef(false);
    final group = stack;
    // A live feed can move or replace a row before the drag recognizer
    // receives its end event. Release its claim on the shared stack.
    useEffect(() {
      if (group == null || !android || radius == null) return null;
      return () {
        if (!ownsDrag.value) return;
        ownsDrag.value = false;
        gestureRead.value = null;
        group.cancelRemovedRow(id);
      };
    }, [group, id, position, section, android, radius != null]);
    final direction = Directionality.of(context) == TextDirection.rtl
        ? 1.0
        : -1.0;
    Widget feedback(double? reveal) => Container(
      key: backgroundKey,
      padding: EdgeInsetsDirectional.only(
        end: Grid.sm + (reveal == null ? 0 : 8),
      ),
      child: Align(
        alignment: AlignmentDirectional.centerEnd,
        child: ExcludeSemantics(
          child: AnimatedBuilder(
            animation: Listenable.merge([progress, pulse]),
            builder: (context, _) {
              final amount =
                  reveal ?? (progress.value / threshold).clamp(0.0, 1.0);
              return Opacity(
                opacity: amount,
                child: Transform.scale(
                  scale: reducedMotion
                      ? 1
                      : (.5 + .5 * amount) *
                            (1 + .12 * math.sin(math.pi * pulse.value)),
                  child: _indicator(context, amount: amount, isRead: isRead),
                ),
              );
            },
          ),
        ),
      ),
    );
    if (android && radius != null && group != null) {
      void claimDrag() {
        ownsDrag.value = group.begin(id, position, section, reducedMotion);
      }

      void cancelDrag() {
        if (!ownsDrag.value) return;
        ownsDrag.value = false;
        gestureRead.value = null;
        if (group.id == id) group.release(0, 0, null);
      }

      final content = MediaQueryOverride(
        transform: (media) => media.copyWith(gestureSettings: gestures),
        child: child,
      );
      final swipe = inboxGestureSlop(
        context,
        Semantics(
          customSemanticsActions: {
            CustomSemanticsAction(label: label): onAction,
          },
          child: GestureDetector(
            key: ValueKey(id),
            behavior: HitTestBehavior.opaque,
            dragStartBehavior: DragStartBehavior.down,
            // An exit can finish and regroup the feed before the drag
            // crosses touch slop. Hold it from down, even for a slow start.
            onHorizontalDragDown: (_) {
              if (group.exiting != null) claimDrag();
            },
            onHorizontalDragStart: (event) {
              if (!ownsDrag.value) claimDrag();
              if (!ownsDrag.value) return;
              start.value = event.globalPosition.dx;
              gestureRead.value = onAction;
            },
            onHorizontalDragUpdate: (event) {
              if (ownsDrag.value && group.id == id) {
                group.update(
                  direction * (event.globalPosition.dx - start.value),
                  event.sourceTimeStamp,
                );
              }
            },
            onHorizontalDragCancel: cancelDrag,
            onHorizontalDragEnd: (event) {
              if (ownsDrag.value && group.id == id) {
                final action = gestureRead.value!;
                group.release(
                  direction * (event.primaryVelocity ?? 0),
                  MediaQuery.sizeOf(context).width,
                  action,
                  staysInPlace: staysInPlace,
                );
              }
              ownsDrag.value = false;
            },
            child: HookBuilder(
              builder: (context) {
                // Rows outside the moving group retain their geometry and
                // skip the build, including the final return to rest.
                final (
                  active,
                  dx,
                  corners,
                  gap,
                  reveal,
                ) = useListenableSelector(group.frames, () {
                  final motion = group.motionFor(id);
                  return (
                    motion != null,
                    motion?.offset ?? group.pullAt(position, section),
                    group.cornersAt(position, section, radius),
                    motion?.gap ?? 0.0,
                    motion?.reveal ?? 0.0,
                  );
                });
                // Dim only the contents of the pulled row. Its surface stays
                // opaque so the read action never shows through the card.
                final fade = active && !reducedMotion
                    ? (dx / MediaQuery.sizeOf(context).width).clamp(0.0, .35)
                    : 0.0;
                return ClipRect(
                  child: Align(
                    alignment: Alignment.topCenter,
                    heightFactor: (1 - gap).clamp(0.0, 1.0),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          if (active && dx > 0)
                            Positioned.fill(
                              child: ClipRRect(
                                borderRadius: corners,
                                child: feedback(reveal),
                              ),
                            ),
                          Transform.translate(
                            offset: Offset(direction * dx, 0),
                            child: Material(
                              color: segmentColor,
                              animationDuration: Duration.zero,
                              borderRadius: corners,
                              clipBehavior: Clip.antiAlias,
                              child: SizedBox(
                                width: double.infinity,
                                child: Opacity(
                                  opacity: 1 - fade,
                                  child: content,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      // Flutter also calls drag end for an accepted, cancelled pointer.
      // Release without an action before that callback can commit the swipe.
      return Listener(onPointerCancel: (_) => cancelDrag(), child: swipe);
    }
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
            gestureRead.value ??= onAction;
          }
          progress.value = details.progress;
          if (details.reached == details.previousReached) return;
          if (details.reached) {
            HapticFeedback.mediumImpact();
            if (!reducedMotion) pulse.forward(from: 0);
          } else {
            pulse.reset();
          }
        },
        background: feedback(null),
        // The swipe lays its child out loosely; a short card still fills the row.
        child: SizedBox(
          width: double.infinity,
          child: android
              ? MediaQueryOverride(
                  transform: (media) =>
                      media.copyWith(gestureSettings: gestures),
                  child: content,
                )
              : content,
        ),
      ),
    );
    return inboxGestureSlop(context, swipe);
  }

  static Widget _indicator(
    BuildContext context, {
    required double amount,
    required bool isRead,
  }) {
    final accent = context.appColors.success;
    final label = isRead ? 'Mark unread' : 'Mark read';
    return FittedBox(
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
                    color: amount == 1 ? accent : Colors.transparent,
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
                  color: amount == 1 ? Colors.white : context.colors.primary,
                ),
              ],
            ),
          ),
          const SizedBox(height: Grid.quarter),
          Text(
            label,
            style: context.textTheme.labelSmall?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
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
