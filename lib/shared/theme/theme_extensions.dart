import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'buzz_tokens.dart';

/// Shared neutral background for mobile controls and selected tabs.
/// Desktop's quiet app gray (`--bg-app`), behind compact chrome controls.
Color neutralControlSurface(Brightness brightness) =>
    (brightness == Brightness.dark ? BuzzTokens.dark : BuzzTokens.light)
        .surfaceApp;

/// Local contrast for the contents of a selected Activity row.
class InboxSelection extends InheritedWidget {
  const InboxSelection({
    required this.selected,
    required super.child,
    super.key,
  });
  final bool selected;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<InboxSelection>()?.selected ??
      false;

  static Color fill(BuildContext context) => context.buzz.affordanceSubtle;

  static Color detailFill(BuildContext context) =>
      context.buzz.affordanceSelected;

  @override
  bool updateShouldNotify(InboxSelection oldWidget) =>
      selected != oldWidget.selected;
}

extension AppThemeExtension on BuildContext {
  ThemeData get theme => Theme.of(this);
  ColorScheme get colors => theme.colorScheme;

  /// The canvas behind the Android conversation sheet, rail and split Inbox.
  Color get conversationCanvas => theme.brightness == Brightness.dark
      ? buzz.surfacePopover
      : buzz.surfaceApp;

  Color get controlSurface => neutralControlSurface(theme.brightness);

  BorderSide get navigationControlStroke =>
      theme.platform == TargetPlatform.android
      ? BorderSide(color: colors.inverseSurface.withValues(alpha: .03))
      : BorderSide.none;

  /// Design-system text-tertiary (neutral-9), for quiet author labels.
  Color get tertiaryTextColor => theme.brightness == Brightness.dark
      ? const Color(0xFFA6A6A6)
      : const Color(0xFF8D8D8D);
  TextTheme get textTheme => theme.textTheme;

  AppColors get appColors {
    final ext = theme.extension<AppColors>();
    assert(ext != null, 'AppColors not found in ThemeData.extensions');
    return ext!;
  }
}
