part of '../profile_workspace.dart';

class _WorkspaceSize extends InheritedWidget {
  const _WorkspaceSize({
    required this.size,
    this.profile = false,
    required super.child,
  });
  final Size size;
  final bool profile;
  @override
  bool updateShouldNotify(_WorkspaceSize oldWidget) =>
      size != oldWidget.size || profile != oldWidget.profile;
}
