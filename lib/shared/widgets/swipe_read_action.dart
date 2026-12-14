import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/buzz_icons.dart';
import '../theme/theme.dart';

const _actionInset = Grid.half;
const _commitThreshold = 0.58;
const _closingFlickSpeed = 200.0;

/// The row whose swipe is in progress or resting open. Starting a swipe
/// closes any other, so one row stays open at a time.
final _openRow = ValueNotifier<Object?>(null);

/// Swipe a conversation row toward its trailing edge to toggle its read
/// state, as Mail does: the row slides toward its empty trailing side and
/// the action appears at the leading edge. A short swipe rests open on the
/// action; a long or fast swipe commits it. Tap and long-press stay with
/// [child], so the swipe has one clear, easily undone outcome. Inside a
/// pushed route, the route's back swipe keeps its leading edge strip.
///
/// [child] must paint its own opaque background so the action stays hidden
/// until revealed.
class SwipeReadAction extends HookWidget {
  const SwipeReadAction({
    required this.isRead,
    required this.onMarkRead,
    required this.onMarkUnread,
    required this.contentPadding,
    required this.child,
    this.actionKey,
    this.backgroundKey,
    super.key,
  });

  /// Whether the row already reads as read; the swipe then marks it unread.
  final bool isRead;
  final VoidCallback onMarkRead;
  final VoidCallback onMarkUnread;

  /// The padding the row insets its content with; the action's icon lines
  /// up with the row's icons at its start side.
  final EdgeInsetsGeometry contentPadding;
  final Widget child;
  final Key? actionKey;
  final Key? backgroundKey;

  @override
  Widget build(BuildContext context) {
    // At rest the row is only open or closed; its width follows the current
    // padding. Only a drag holds a live offset, and the slide animates the
    // settle from it.
    final isOpen = useState(false);
    final dragReveal = useState<double?>(null);
    final openHapticFired = useRef(false);
    // Once a close begins the action stops being a button: it keeps the look
    // it had then, as decoration with nothing to tap, focus or activate.
    final readNow = useRef(isRead)..value = isRead;
    final closingIsRead = useRef(isRead);
    // The action's icon lines up with the row's icons, and the action stays
    // on screen. It rests open as wide as its touch target.
    final direction = Directionality.of(context);
    final padding = contentPadding.resolve(direction);
    final actionStart = math.max(
      0.0,
      (direction == TextDirection.ltr ? padding.left : padding.right) -
          (Grid.xl - Grid.inventoryIconSize) / 2,
    );
    final restingRevealWidth = actionStart + Grid.xl + _actionInset;
    final reveal =
        dragReveal.value ?? (isOpen.value ? restingRevealWidth : 0.0);

    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final swipeDirection = Directionality.of(context) == TextDirection.ltr
        ? 1.0
        : -1.0;
    // Every close goes through here, so it captures the look it starts with.
    void closeActions() {
      closingIsRead.value = readNow.value;
      dragReveal.value = null;
      isOpen.value = false;
    }

    final row = useMemoized(Object.new);
    useEffect(() {
      void closeIfOther() {
        if (_openRow.value != row) closeActions();
      }

      _openRow.addListener(closeIfOther);
      return () {
        _openRow.removeListener(closeIfOther);
        if (_openRow.value == row) _openRow.value = null;
      };
    }, const []);
    // Any movement of the list closes the open row, wherever the scroll
    // began: a drag, an animation or a jump all change its pixels. A layout
    // change that leaves them alone does not.
    final position = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
    final openedAt = useRef<double?>(null);
    useEffect(() {
      if (position == null) return null;
      void closeOnScroll() {
        final at = openedAt.value;
        if (_openRow.value == row && at != null && position.pixels != at) {
          closeActions();
          _openRow.value = null;
        }
      }

      position.addListener(closeOnScroll);
      return () => position.removeListener(closeOnScroll);
    }, [position]);
    void toggleReadState() {
      closeActions();
      isRead ? onMarkUnread() : onMarkRead();
    }

    // Only the open row's resting action can toggle it.
    void tapAction() {
      if (_openRow.value == row && isOpen.value && dragReveal.value == null) {
        toggleReadState();
      }
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final actionExtent = constraints.maxWidth;
        final actionLabel = isRead ? 'Mark unread' : 'Mark as read';
        final closing = reveal == 0;
        final pillIsRead = closing ? closingIsRead.value : isRead;
        final actionColor = pillIsRead
            ? context.colors.primary
            : context.appColors.success;
        // Assistive tech reaches the swipe as an action on the row.
        return Semantics(
          customSemanticsActions: {
            CustomSemanticsAction(label: actionLabel): toggleReadState,
          },
          // The pill is always exactly the strip the row has revealed, as
          // it drags, settles and rests.
          child: ClipRect(
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: reveal.clamp(0, actionExtent).toDouble()),
              duration: reducedMotion || dragReveal.value != null
                  ? Duration.zero
                  : const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              builder: (context, revealedWidth, slidingRow) => Stack(
                children: [
                  if (revealedWidth > 0)
                    PositionedDirectional(
                      top: 0,
                      start: 0,
                      bottom: 0,
                      width: revealedWidth,
                      child: Padding(
                        key: backgroundKey,
                        padding: EdgeInsetsDirectional.fromSTEB(
                          actionStart,
                          _actionInset,
                          _actionInset,
                          _actionInset,
                        ),
                        child: _SwipeActionButton(
                          key: actionKey,
                          color: actionColor,
                          foregroundColor: contrastForeground(actionColor),
                          icon: pillIsRead
                              ? BuzzIcons.mail
                              : BuzzIcons.mailOpen,
                          semanticLabel: pillIsRead
                              ? 'Mark unread'
                              : 'Mark as read',
                          onTap: closing ? null : tapAction,
                        ),
                      ),
                    ),
                  Transform.translate(
                    offset: Offset(swipeDirection * revealedWidth, 0),
                    child: slidingRow,
                  ),
                ],
              ),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) {
                  _openRow.value = row;
                  openedAt.value = position?.pixels;
                  dragReveal.value = reveal;
                  openHapticFired.value = false;
                },
                // A swipe another row has since taken over does nothing.
                onHorizontalDragUpdate: (details) {
                  final previous = dragReveal.value;
                  if (_openRow.value != row || previous == null) return;
                  final next = (previous + (details.delta.dx * swipeDirection))
                      .clamp(0, actionExtent)
                      .toDouble();
                  if (!openHapticFired.value &&
                      previous < restingRevealWidth &&
                      next >= restingRevealWidth) {
                    openHapticFired.value = true;
                    unawaited(HapticFeedback.selectionClick());
                  }
                  // Each crossing of the commit point ticks, either way.
                  final commitAt = actionExtent * _commitThreshold;
                  if ((previous < commitAt) != (next < commitAt)) {
                    unawaited(HapticFeedback.selectionClick());
                  }
                  dragReveal.value = next;
                },
                onHorizontalDragEnd: (details) {
                  final released = dragReveal.value;
                  dragReveal.value = null;
                  if (_openRow.value != row || released == null) return;
                  final velocity = details.primaryVelocity ?? 0;
                  // A flick toward closed always closes, whatever the
                  // distance it ends at.
                  if ((velocity * swipeDirection) < -_closingFlickSpeed) {
                    closeActions();
                    return;
                  }
                  final shouldCommit =
                      (velocity * swipeDirection) > 900 ||
                      released >= actionExtent * _commitThreshold;
                  if (shouldCommit) {
                    toggleReadState();
                  } else if ((velocity * swipeDirection) > 200 ||
                      released >= restingRevealWidth / 2) {
                    isOpen.value = true;
                  } else {
                    closeActions();
                  }
                },
                onHorizontalDragCancel: () {
                  if (_openRow.value != row) return;
                  closeActions();
                  _openRow.value = null;
                },
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SwipeActionButton extends StatelessWidget {
  final Color color;
  final Color foregroundColor;
  final IconData icon;
  final String semanticLabel;

  /// Null once the action is closing: it is then decoration only.
  final VoidCallback? onTap;

  const _SwipeActionButton({
    super.key,
    required this.color,
    required this.foregroundColor,
    required this.icon,
    required this.semanticLabel,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    // The icon shows once the action has room for it.
    final glyph = LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth < Grid.lg
          ? const SizedBox.shrink()
          : Center(
              child: Icon(
                icon,
                size: Grid.inventoryIconSize,
                color: foregroundColor,
              ),
            ),
    );
    final tap = onTap;
    return Material(
      color: color,
      borderRadius: BorderRadius.circular(Radii.full),
      clipBehavior: Clip.antiAlias,
      // Dropping the button also cancels any press already on it.
      child: tap == null
          ? ExcludeSemantics(child: glyph)
          : InkWell(
              onTap: tap,
              borderRadius: BorderRadius.circular(Radii.full),
              child: Semantics(
                button: true,
                label: semanticLabel,
                excludeSemantics: true,
                child: glyph,
              ),
            ),
    );
  }
}
