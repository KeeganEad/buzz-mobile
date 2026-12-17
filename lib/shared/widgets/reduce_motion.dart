import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Whether motion should be reduced: Android's Remove animations, or iOS
/// Reduce Motion, which Flutter reports only as an accessibility feature.
bool reduceMotionOf(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context) ||
    (defaultTargetPlatform == TargetPlatform.iOS &&
        View.of(context).platformDispatcher.accessibilityFeatures.reduceMotion);
