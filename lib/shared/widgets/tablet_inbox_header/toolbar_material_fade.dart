part of '../tablet_inbox_header.dart';

/// A fling can skip the entire scroll-driven fade in one frame. Follow the
/// finger on the way in and ease the material and tint out together.
class _ToolbarMaterialFade extends HookWidget {
  const _ToolbarMaterialFade({
    required this.depth,
    required this.animate,
    required this.child,
  });
  final double depth;
  final bool animate;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final opacity = useAnimationController(initialValue: depth);
    useEffect(() {
      if (animate && depth < opacity.value) {
        opacity.animateTo(
          depth,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      } else {
        opacity.value = depth;
      }
      return null;
    }, [depth, animate]);
    return FadeTransition(
      key: const ValueKey('updates-toolbar-blur'),
      opacity: opacity,
      child: child,
    );
  }
}
