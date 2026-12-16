part of '../adaptive_conversation_pane.dart';

/// Resolve the hinge once in window coordinates, before any list narrows
/// MediaQuery. The shared divider stays put while the Inbox lists slide.
class DuoWorkspaceSplit extends HookWidget {
  const DuoWorkspaceSplit({
    required this.strip,
    required this.child,
    super.key,
  });

  final FoldStrip? strip;
  final Widget child;

  static ({double divider, Rect? book})? of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_WorkspaceGeometry>()
      ?.geometry;

  @override
  Widget build(BuildContext context) {
    final rail = strip;
    final size = MediaQuery.sizeOf(context);
    final book = rail == null ? null : bookDivisionOf(context);
    final left = rail?.side == FoldStripSide.left ? rail!.width : 0.0;
    final min = math.min(
      duoMessagesListWidth,
      (size.width - (rail?.width ?? 0) - 1) / 2,
    );
    final max = math.max(min, size.width / 2 - left);
    final preferred = useState(duoMessagesListWidth);
    final width = preferred.value.clamp(min, max);
    final dragging = useState(false);
    final origin = useRef(0.0);
    final resizable = rail != null && book == null && max > min;
    useEffect(() {
      if (!resizable) dragging.value = false;
      return null;
    }, [resizable]);
    void resize(double value) => preferred.value = value.clamp(min, max);
    String describe(double value) => '${value.clamp(min, max).round()} points';

    return TweenAnimationBuilder<double>(
      tween: Tween(end: book?.center.dx ?? left + width),
      duration:
          rail != null &&
              !dragging.value &&
              !MediaQuery.disableAnimationsOf(context)
          ? const Duration(milliseconds: 240)
          : Duration.zero,
      curve: Curves.easeInOutCubic,
      child: child,
      builder: (context, divider, child) => Stack(
        fit: StackFit.expand,
        children: [
          _WorkspaceGeometry(
            geometry: rail == null ? null : (divider: divider, book: book),
            child: child!,
          ),
          if (resizable)
            Positioned(
              left: divider - 12,
              top: 0,
              bottom: 0,
              width: 24,
              child: Semantics(
                label: 'List width',
                value: describe(width),
                increasedValue: width < max ? describe(width + 24) : null,
                decreasedValue: width > min ? describe(width - 24) : null,
                onIncrease: width < max ? () => resize(width + 24) : null,
                onDecrease: width > min ? () => resize(width - 24) : null,
                child: GestureDetector(
                  key: const ValueKey('duo-divider'),
                  behavior: HitTestBehavior.translucent,
                  excludeFromSemantics: true,
                  dragStartBehavior: DragStartBehavior.down,
                  onHorizontalDragStart: (details) {
                    origin.value = details.globalPosition.dx - width;
                    dragging.value = true;
                  },
                  onHorizontalDragUpdate: (details) =>
                      resize(details.globalPosition.dx - origin.value),
                  onHorizontalDragEnd: (_) => dragging.value = false,
                  onHorizontalDragCancel: () => dragging.value = false,
                  child: IgnorePointer(
                    child: Center(
                      child: AnimatedOpacity(
                        opacity: dragging.value ? 1 : 0,
                        duration: const Duration(milliseconds: 120),
                        child: Container(
                          width: 5,
                          height: 44,
                          decoration: BoxDecoration(
                            color: context.colors.onSurfaceVariant,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _WorkspaceGeometry extends InheritedWidget {
  const _WorkspaceGeometry({required this.geometry, required super.child});
  final ({double divider, Rect? book})? geometry;

  @override
  bool updateShouldNotify(_WorkspaceGeometry oldWidget) =>
      geometry != oldWidget.geometry;
}
