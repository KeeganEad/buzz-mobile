import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/theme.dart';
import '../theme/profile_contrast.dart';

class ProfileSectionLabel extends StatelessWidget {
  const ProfileSectionLabel({
    super.key,
    required this.label,
    this.labelOverArtwork = true,
    this.title = false,
    this.translucent = false,
    this.textStyle,
    this.center = false,
    this.body = false,
    this.singleLine = false,
    this.fitTextWidth = false,
    this.opaqueTitle = false,
    this.messageTypography = false,
  });
  final String label;
  final TextStyle? textStyle;
  final bool fitTextWidth, opaqueTitle, messageTypography;
  final bool labelOverArtwork, title, translucent, center, body, singleLine;
  @override
  Widget build(BuildContext context) {
    final style =
        textStyle ??
        (title ? context.textTheme.titleLarge! : context.textTheme.labelMedium!)
            .copyWith(
              color: labelOverArtwork
                  ? context.colors.onSurface
                  : context.colors.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            );
    // Profile body copy sits on a flat sampled surface. Paint its tinted
    // glyphs in the text layer so a clock tick or a new sample is one repaint.
    final sampledBody =
        messageTypography &&
        labelOverArtwork &&
        defaultTargetPlatform == TargetPlatform.iOS;
    final text = Text(
      label,
      style: sampledBody
          ? style.copyWith(
              color: MediaQuery.highContrastOf(context)
                  ? profileForeground(context.colors.surface)
                  : profileBodyInk(context.colors.surface),
            )
          : style,
      maxLines: singleLine ? 1 : null,
      overflow: singleLine ? TextOverflow.ellipsis : null,
      textAlign: center ? TextAlign.center : TextAlign.start,
    );
    if (opaqueTitle || sampledBody) {
      return title ? Semantics(headingLevel: 2, child: text) : text;
    }
    if (!labelOverArtwork ||
        defaultTargetPlatform != TargetPlatform.iOS ||
        MediaQuery.highContrastOf(context)) {
      return title ? Semantics(headingLevel: 2, child: text) : text;
    }

    final size = MediaQuery.textScalerOf(context).scale(style.fontSize!);
    final dark = Theme.of(context).brightness == Brightness.dark;
    // Secondary vibrancy can lose contrast on mid-tone artwork. Use the
    // primary material with softer ink when half-white would be too faint.
    final surface = context.colors.surface;
    final secondary = Color.alphaBlend(const Color(0x80FFFFFF), surface);
    final strongerSecondary =
        translucent &&
        dark &&
        (secondary.computeLuminance() + .05) /
                (surface.computeLuminance() + .05) <
            4.5;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    return Semantics(
      headingLevel: title ? 2 : null,
      label: label,
      child: ExcludeSemantics(
        child: Stack(
          children: [
            SizedBox(
              width: singleLine || fitTextWidth ? null : double.infinity,
              child: Opacity(opacity: 0, child: text),
            ),
            Positioned.fill(
              child: IgnorePointer(
                child: UiKitView(
                  key: ValueKey((
                    label,
                    size,
                    dark,
                    rtl,
                    translucent,
                    strongerSecondary,
                    body,
                    context.colors.onSurface,
                    center,
                    style.fontWeight,
                    singleLine,
                    style.height,
                  )),
                  hitTestBehavior: PlatformViewHitTestBehavior.transparent,
                  viewType: 'buzz/profile_vibrant_label',
                  // This view draws beneath Flutter tap targets. Let the native sheet pan.
                  gestureBlockingPolicy:
                      UiKitViewGestureBlockingPolicy.doNotBlockGesture,
                  creationParamsCodec: const StandardMessageCodec(),
                  creationParams: {
                    'text': label,
                    'size': size,
                    'dark': dark,
                    'rtl': rtl,
                    'translucent': translucent,
                    'strongerSecondary': strongerSecondary,
                    'body': body,
                    'center': center,
                    'singleLine': singleLine,
                    'weight': style.fontWeight?.value ?? 400,
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
