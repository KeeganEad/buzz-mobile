part of '../thread_detail_page.dart';

/// The keyboard and composer geometry, which changes on every frame they
/// animate.
///
/// Only the list's padding and Latest follow it frame by frame, through
/// [_ThreadObstruction]. The page reads it when it acts, so it does not
/// rebuild for each frame.
class _ThreadGeometry {
  /// The composer dock's height, less its bottom safe area where
  /// [ComposerDockSizeReporter.timelineAddsSafeArea].
  final dock = ValueNotifier(0.0);

  /// The keyboard height as of the latest build of [_ThreadObstruction].
  double keyboard = 0;

  /// What covers the bottom of the list: the dock and the part of the bottom
  /// safe area the keyboard leaves. Without a composer, rows and Latest still
  /// clear the safe area.
  double bottomObstruction({
    required bool reservesComposer,
    required double safeBottom,
  }) => !reservesComposer
      ? safeBottom
      : ComposerDockSizeReporter.timelineAddsSafeArea
      ? dock.value + math.max(0.0, safeBottom - keyboard)
      : dock.value;

  void dispose() => dock.dispose();
}

/// Hands the current bottom obstruction to the list and Latest below.
///
/// It sits above the Scaffold, where the keyboard inset is still visible,
/// and rebuilds alone for each keyboard or dock frame; [child] is the page's
/// own subtree, so only its dependents rebuild.
class _ThreadObstruction extends HookWidget {
  const _ThreadObstruction({
    required this.geometry,
    required this.reservesComposer,
    required this.safeBottom,
    required this.child,
  });

  final _ThreadGeometry geometry;
  final bool reservesComposer;
  final double safeBottom;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    useValueListenable(geometry.dock);
    geometry.keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return _ThreadBottomInset(
      bottom: geometry.bottomObstruction(
        reservesComposer: reservesComposer,
        safeBottom: safeBottom,
      ),
      child: child,
    );
  }
}

class _ThreadBottomInset extends InheritedWidget {
  const _ThreadBottomInset({required this.bottom, required super.child});

  final double bottom;

  static double of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ThreadBottomInset>()!.bottom;

  @override
  bool updateShouldNotify(_ThreadBottomInset oldWidget) =>
      bottom != oldWidget.bottom;
}

/// Places Latest just above the bottom obstruction.
class _ThreadLatestPosition extends StatelessWidget {
  const _ThreadLatestPosition({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
    left: 0,
    right: 0,
    bottom: _ThreadBottomInset.of(context) + Grid.xs,
    child: child,
  );
}

/// What restarts the reading dwell: the list moving, and the dock resizing,
/// which uncovers rows without moving them because the composer overlays the
/// list.
Listenable _useDwellInputs(
  ItemPositionsListener positions,
  _ThreadGeometry geometry,
) => useMemoized(
  () => Listenable.merge([positions.itemPositions, geometry.dock]),
  [positions, geometry],
);
