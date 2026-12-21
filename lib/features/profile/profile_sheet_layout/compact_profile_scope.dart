part of '../profile_sheet_layout.dart';

class _CompactProfileScope extends InheritedWidget {
  const _CompactProfileScope({required this.visibility, required super.child});

  final double visibility;

  @override
  bool updateShouldNotify(_CompactProfileScope oldWidget) =>
      visibility != oldWidget.visibility;
}
