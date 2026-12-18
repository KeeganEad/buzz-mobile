part of '../profile_workspace.dart';

class _SizedViewport extends StatelessWidget {
  const _SizedViewport({required this.size, required this.child});
  final Size? size;
  final Widget child;
  @override
  Widget build(BuildContext context) => OverflowBox(
    alignment: Alignment.topLeft,
    minWidth: size?.width,
    maxWidth: size?.width,
    minHeight: size?.height,
    maxHeight: size?.height,
    child: child,
  );
}
