part of '../adaptive_conversation_pane.dart';

/// Resolve the hinge once in window coordinates, before any list narrows
/// MediaQuery. The shared divider stays put while the Inbox lists slide.
class DuoWorkspaceSplit extends HookConsumerWidget {
  const DuoWorkspaceSplit({
    required this.strip,
    required this.tablet,
    required this.pane,
    required this.child,
    super.key,
  });

  final ConversationPaneController? pane;
  final FoldStrip? strip;
  final bool tablet;
  final Widget child;

  static ({double divider, Rect? book})? of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_WorkspaceGeometry>()
      ?.geometry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final reduceMotion = reduceMotionOf(context);
    final rail = strip;
    final size = MediaQuery.sizeOf(context);
    final book = rail == null ? null : bookDivisionOf(context);
    final left = rail?.side == FoldStripSide.left ? rail!.width : 0.0;
    final split = tablet || rail != null;
    // Keep the native tabs and New comfortably spaced. On narrower iPads
    // give the conversation at least half the space after the divider.
    const tabletMinWidth = 394.5;
    final halfWidth = (size.width - 1) / 2;
    final min = tablet
        ? math.min(tabletMinWidth, halfWidth)
        : math.min(
            duoMessagesListWidth,
            (size.width - (rail?.width ?? 0) - 1) / 2,
          );
    final max = tablet ? halfWidth : math.max(min, size.width / 2 - left);
    const tabletKey = 'ipad.listWidth.v1';
    const duoKey = 'duo.listWidth.v1';
    final widthKey = tablet ? tabletKey : duoKey;
    final prefs = ref.watch(savedPrefsProvider);
    final duoWidth = useState(prefs.getDouble(duoKey));
    final tabletWidth = useState(prefs.getDouble(tabletKey));
    final preferred = tablet ? tabletWidth : duoWidth;
    final defaultWidth = tablet ? min : duoMessagesListWidth;
    final dragWidth = useState<double?>(null);
    final width = (dragWidth.value ?? preferred.value ?? defaultWidth).clamp(
      min,
      max,
    );
    final origin = useRef(0.0);
    useListenable(pane?._pushed);
    final pushed = pane?._pushed.value ?? false;
    final resizable =
        split &&
        book == null &&
        max > min &&
        !(defaultTargetPlatform == TargetPlatform.iOS && pushed);
    useEffect(() {
      if (!resizable) dragWidth.value = null;
      return null;
    }, [resizable]);
    // Only user adjustments change the preference. The hinge and window
    // bounds can temporarily override the saved width.
    void resize(double value) {
      final next = value.clamp(min, max);
      if (next == (preferred.value ?? defaultWidth).clamp(min, max)) return;
      preferred.value = next;
      unawaited(prefs.setDouble(widthKey, next));
    }

    String describe(double value) => '${value.clamp(min, max).round()} points';

    // The hidden cover divider is outside the unfolded list's valid range.
    // Start at the saved width and animate only within split mode.
    final wasSplit = usePrevious(split) ?? false;
    final resizingWindow = usePrevious(size.width) != size.width;
    return TweenAnimationBuilder<double>(
      tween: Tween(end: book?.center.dx ?? left + width),
      duration:
          wasSplit &&
              split &&
              !(tablet && resizingWindow) &&
              dragWidth.value == null &&
              !reduceMotion
          ? const Duration(milliseconds: 240)
          : Duration.zero,
      curve: Curves.easeInOutCubic,
      child: child,
      builder: (context, divider, child) => Stack(
        fit: StackFit.expand,
        children: [
          _WorkspaceGeometry(
            geometry: !split ? null : (divider: divider, book: book),
            child: child!,
          ),
          if (resizable)
            Positioned(
              // Leave the list side available for row swipes.
              left: divider,
              top: 0,
              bottom: 0,
              width: 12,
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
                    dragWidth.value = width;
                  },
                  onHorizontalDragUpdate: (details) {
                    dragWidth.value = (details.globalPosition.dx - origin.value)
                        .clamp(min, max);
                  },
                  onHorizontalDragEnd: (_) {
                    if (dragWidth.value case final value?) resize(value);
                    dragWidth.value = null;
                  },
                  onHorizontalDragCancel: () => dragWidth.value = null,
                  child: IgnorePointer(
                    child: Transform.translate(
                      offset: const Offset(-6, 0),
                      child: Center(
                        child: AnimatedOpacity(
                          opacity: dragWidth.value == null ? 0 : 1,
                          duration: reduceMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 120),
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
