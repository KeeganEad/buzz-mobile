import 'package:buzz/shared/theme/expressive.dart';
import 'package:flutter/material.dart';

import '../theme/theme.dart';

/// Shared geometry for page and sheet navigation chrome.
const double buzzNavigationRowHeight = 56;

/// Touch-target size for navigation actions such as Back, Close, and Set.
const double buzzNavigationActionSize = 44;

/// Glyph size inside navigation controls, matching the native iOS glass
/// buttons and tab bar.
const double buzzNavigationIconSize = 24;

/// Community avatar diameter inside a [buzzNavigationActionSize] control.
const double buzzNavigationAvatarSize = 36;

/// Diameter of the standalone glass controls on the Duo cover rail.
const double duoCoverRailActionSize = 48;

/// Diameter of Android's round navigation controls: Material's 48dp minimum
/// touch target.
const double androidNavigationActionSize = 48;

/// Round Material action containers shared by Android navigation headers,
/// with iOS's glyph size and surface.
ButtonStyle androidNavigationButtonStyle(BuildContext context) =>
    IconButton.styleFrom(
      backgroundColor: lightHeaderFill(context) ?? context.buzz.surfaceApp,
      foregroundColor: context.buzz.textNavigation,
      side: headerButtonStroke(context),
      shape: const CircleBorder(),
      padding: EdgeInsets.zero,
      iconSize: buzzNavigationIconSize,
      minimumSize: const Size.square(androidNavigationActionSize),
      fixedSize: const Size.square(androidNavigationActionSize),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
