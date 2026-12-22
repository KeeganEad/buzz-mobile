import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'profile_workspace.dart';

/// A closed device reports no fold in MediaQuery, including on cold launch.
/// Cache only the hardware capability. Re-evaluate the window on each resize.
class AndroidFoldable extends InheritedWidget {
  const AndroidFoldable({required super.child, super.key});

  static Future<bool> detect() async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await const MethodChannel(
            'buzz/form_factor',
          ).invokeMethod<bool>('hasHinge') ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static bool compactOf(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.android ||
        context.dependOnInheritedWidgetOfExactType<AndroidFoldable>() == null) {
      return false;
    }
    // Both passport and tall covers can be compact width. Reserve the
    // inline pill for windows shorter than 18:10, independent of density.
    final size = ProfileWorkspace.windowSizeOf(context);
    return size.width < 600 && size.height < size.width * 1.8;
  }

  @override
  bool updateShouldNotify(AndroidFoldable oldWidget) => false;
}
