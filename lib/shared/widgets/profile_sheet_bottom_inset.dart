import 'package:flutter/widgets.dart';

/// Space reserved below the navigator by the persistent call controls.
class ProfileSheetBottomInset extends InheritedWidget {
  const ProfileSheetBottomInset({
    required this.height,
    required super.child,
    super.key,
  });
  final double height;
  static double of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ProfileSheetBottomInset>()
          ?.height ??
      0;
  @override
  bool updateShouldNotify(ProfileSheetBottomInset oldWidget) =>
      height != oldWidget.height;
}
