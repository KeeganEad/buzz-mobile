import 'package:flutter/material.dart';

double profileContrast(Color a, Color b) {
  final x = a.computeLuminance() + .05;
  final y = b.computeLuminance() + .05;
  return x > y ? x / y : y / x;
}

Color profileForeground(Color surface) =>
    profileContrast(Colors.white, surface) >
        profileContrast(Colors.black, surface)
    ? Colors.white
    : Colors.black;

/// Retain a visible hint of the sampled hue within the small-text contrast budget.
Color profileBodyInk(Color surface) {
  final base = profileForeground(surface);
  final hue = HSLColor.fromColor(surface);
  if (hue.saturation < .015) return base;
  final tint = hue.withSaturation(1).withLightness(.5).toColor();
  for (var percent = 30; percent > 0; percent--) {
    final ink = Color.alphaBlend(tint.withValues(alpha: percent / 100), base);
    if (profileContrast(ink, surface) >= 4.5) return ink;
  }
  return base;
}
