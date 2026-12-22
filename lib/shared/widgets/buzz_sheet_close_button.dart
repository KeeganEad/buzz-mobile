import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';

import '../theme/theme.dart';
import 'buzz_navigation_metrics.dart';
import 'ios_glass_navigation_button.dart';

class BuzzSheetCloseButton extends StatelessWidget {
  const BuzzSheetCloseButton({super.key, this.onClose, this.controlSize = 40});
  final double controlSize;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    void closeSheet() {
      unawaited(HapticFeedback.lightImpact());
      if (onClose != null) {
        onClose!();
      } else {
        Navigator.of(context).pop();
      }
    }

    if (Theme.of(context).platform == TargetPlatform.iOS) {
      return IosGlassNavigationButton(
        key: const ValueKey('buzz-sheet-ios-glass-close'),
        icon: IosGlassNavigationIcon.close,
        semanticLabel: 'Close sheet',
        onPressed: closeSheet,
        width: buzzNavigationActionSize,
        height: buzzNavigationActionSize,
        controlSize: controlSize,
        foregroundColor: context.colors.primary,
      );
    }

    return SizedBox.square(
      dimension: Theme.of(context).platform == TargetPlatform.android
          ? Grid.xl
          : buzzNavigationActionSize,
      child: IconButton(
        tooltip: 'Close sheet',
        onPressed: closeSheet,
        style: IconButton.styleFrom(
          padding: EdgeInsets.zero,
          side: context.navigationControlStroke,
          backgroundColor: context.colors.surfaceContainerHighest,
          foregroundColor: context.colors.primary,
          shape: Theme.of(context).platform == TargetPlatform.android
              ? const CircleBorder()
              : RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(Radii.dialog),
                ),
        ),
        icon: const Icon(BuzzIcons.x, size: 24),
      ),
    );
  }
}
