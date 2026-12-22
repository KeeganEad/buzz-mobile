import 'package:buzz/shared/theme/expressive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';

import '../theme/theme.dart';
import 'buzz_navigation_metrics.dart' show buzzNavigationActionSize;

/// Height of an idle [BuzzSearchField].
const double buzzSearchIdleFieldHeight = 45;

/// Font size used for idle [BuzzSearchField] text.
const double buzzSearchIdleTextSize = 15;
const double _searchIdleIconSize = 26;

/// Base size for the Android search controls; search needs optical scaling.
const double buzzSearchControlIconSize = 24;
const double _searchCompactIconSize = 18;
const double _searchIdleIconInset = Grid.xxs;
const double _searchCompactTextInset =
    _searchIdleIconInset + _searchCompactIconSize + Grid.xxs;

double buzzSearchPageFieldHeight(
  BuildContext context, {
  double minimum = Grid.xl,
}) {
  final scaledFontSize = MediaQuery.textScalerOf(
    context,
  ).scale(buzzSearchIdleTextSize);
  final contentHeight =
      scaledFontSize * (20 / buzzSearchIdleTextSize) + Grid.xxs * 2;
  if (expressiveAndroid && minimum < 56) minimum = 56;
  return contentHeight > minimum ? contentHeight : minimum;
}

/// Buzz's global-search text field treatment, shared by search-like inputs.
class BuzzSearchField extends StatelessWidget {
  /// Creates a search field with Buzz's shared styling.
  const BuzzSearchField({
    required this.controller,
    required this.focusNode,
    required this.hintText,
    required this.iconColor,
    required this.inputColor,
    required this.placeholderColor,
    required this.surfaceColor,
    required this.isEditing,
    required this.reduceMotion,
    required this.motionDuration,
    required this.onTap,
    required this.onChanged,
    required this.onSubmitted,
    this.fieldKey = const Key('search-field'),
    this.cornerRadius,
    this.leadingControlSize,
    this.autocorrect = true,
    this.enableSuggestions = true,
    this.enabled = true,
    this.textInputAction = TextInputAction.search,
    super.key,
  });

  /// Navigation search fields share their colors, leading slot and capsule.
  factory BuzzSearchField.page(
    BuildContext context, {
    required TextEditingController controller,
    required FocusNode focusNode,
    required ValueChanged<String> onChanged,
    required ValueChanged<String> onSubmitted,
    required double height,
    bool embedded = true,
  }) {
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final leading = switch (defaultTargetPlatform) {
      TargetPlatform.iOS => buzzNavigationActionSize,
      TargetPlatform.android => height,
      _ => null,
    };
    final primary = navigationPrimaryForeground(context);
    return BuzzSearchField(
      controller: controller,
      focusNode: focusNode,
      leadingControlSize: embedded ? leading : null,
      cornerRadius: expressiveAndroid || (ios && embedded) ? height / 2 : null,
      hintText: 'Search',
      iconColor: primary,
      inputColor: primary,
      placeholderColor: navigationSecondaryForeground(context),
      surfaceColor: ios && !embedded
          ? Colors.transparent
          : lightHeaderFill(context) ?? navigationSearchSurface(context),
      isEditing: false,
      reduceMotion: true,
      motionDuration: Duration.zero,
      onTap: focusNode.requestFocus,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
    );
  }

  /// Controller that owns the field's editable text.
  final TextEditingController controller;

  /// Node that controls the field's focus.
  final FocusNode focusNode;

  /// Placeholder shown while the field is idle and empty.
  final String hintText;

  /// Color applied to the search icon.
  final Color iconColor;

  /// Color applied to entered text.
  final Color inputColor;

  /// Color applied to [hintText].
  final Color placeholderColor;

  /// Background color of the field.
  final Color surfaceColor;

  /// Overrides the platform radius when the field provides its own capsule.
  final double? cornerRadius;

  /// Align the magnifier with a square toolbar control.
  final double? leadingControlSize;

  /// Whether the field is in its compact editing state.
  final bool isEditing;

  /// Whether to suppress field animations for reduced-motion users.
  final bool reduceMotion;

  /// Duration used by the field's editing-state animation.
  final Duration motionDuration;

  /// Called when the field is tapped.
  final VoidCallback onTap;

  /// Called whenever the field's text changes.
  final ValueChanged<String> onChanged;

  /// Called when the user submits the field.
  final ValueChanged<String> onSubmitted;

  /// Key assigned to the underlying text field.
  final Key fieldKey;

  /// Whether the text field should autocorrect user input.
  final bool autocorrect;

  /// Whether the platform should offer text suggestions.
  final bool enableSuggestions;

  /// Whether the text field accepts user input.
  final bool enabled;

  /// Action displayed on the keyboard's submit key.
  final TextInputAction textInputAction;

  @override
  Widget build(BuildContext context) {
    final android = defaultTargetPlatform == TargetPlatform.android;
    final idleIconSize = android
        ? buzzSearchControlIconSize * 0.75
        : leadingControlSize == null
        ? _searchIdleIconSize
        : leadingControlSize! / 2;
    final inset = leadingControlSize == null
        ? _searchIdleIconInset
        : (leadingControlSize! - idleIconSize) / 2;
    final idleTextInset = inset + idleIconSize + Grid.xxs;
    final square = android ? leadingControlSize : null;
    final textInset =
        square ?? (isEditing ? _searchCompactTextInset : idleTextInset);
    final searchIcon = Padding(
      padding: square == null
          ? EdgeInsets.only(left: inset)
          : const EdgeInsets.all(Grid.quarter),
      child: AnimatedScale(
        duration: reduceMotion ? Duration.zero : motionDuration,
        curve: Curves.easeInOutCubic,
        scale: isEditing ? _searchCompactIconSize / idleIconSize : 1,
        child: Icon(
          BuzzIcons.search,
          key: const Key('search-moving-icon'),
          size: idleIconSize,
          color: iconColor,
        ),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: surfaceColor,
        border: expressiveAndroid
            ? null
            : Border.fromBorderSide(context.navigationControlStroke),
        borderRadius: expressiveAndroid && cornerRadius == null
            ? filledFieldShape.borderRadius
            : BorderRadius.circular(
                cornerRadius ?? (android ? Radii.full : Radii.lg),
              ),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: double.infinity,
                height: android ? double.infinity : null,
                child: TextField(
                  key: fieldKey,
                  controller: controller,
                  focusNode: focusNode,
                  autocorrect: autocorrect,
                  enableSuggestions: enableSuggestions,
                  enabled: enabled,
                  decoration: InputDecoration(
                    hintText: isEditing ? null : hintText,
                    hintStyle: searchInputTextStyle.copyWith(
                      color: placeholderColor,
                      fontSize: buzzSearchIdleTextSize,
                      height: 20 / buzzSearchIdleTextSize,
                    ),
                    filled: expressiveAndroid ? false : null,
                    constraints: expressiveAndroid
                        ? const BoxConstraints()
                        : null,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    isDense: true,
                    prefixIcon: square != null
                        ? const SizedBox.expand()
                        : android
                        ? Align(
                            alignment: Alignment.centerLeft,
                            child: searchIcon,
                          )
                        : null,
                    prefixIconConstraints: android
                        ? BoxConstraints.tightFor(
                            // Material adds a 4 dp gap after the prefix.
                            width: square == null
                                ? textInset
                                : textInset - Grid.half,
                            height: double.infinity,
                          )
                        : null,
                    contentPadding: EdgeInsets.only(
                      left: android ? 0 : textInset,
                      right: Grid.xxs,
                      top: isEditing ? Grid.xxs : 0,
                      bottom: isEditing ? Grid.xxs : 0,
                    ),
                  ),
                  style: searchInputTextStyle.copyWith(color: inputColor),
                  textAlignVertical: TextAlignVertical.center,
                  textAlign: TextAlign.start,
                  textInputAction: textInputAction,
                  onTap: onTap,
                  onChanged: onChanged,
                  onSubmitted: onSubmitted,
                ),
              ),
            ),
          ),
          if (square != null)
            PositionedDirectional(
              start: 0,
              top: 0,
              child: IgnorePointer(
                child: SizedBox.square(
                  key: const Key('search-leading-slot'),
                  dimension: square,
                  child: Center(child: searchIcon),
                ),
              ),
            )
          else if (!android)
            IgnorePointer(
              child: Align(alignment: Alignment.centerLeft, child: searchIcon),
            ),
        ],
      ),
    );
  }
}

/// The trailing control shares the field's height, fill and reveal animation.
Widget androidSearchAction(
  BuildContext context, {
  required bool visible,
  required String tooltip,
  required VoidCallback onPressed,
}) => TweenAnimationBuilder<double>(
  tween: Tween(end: visible ? 1.0 : 0.0),
  duration: MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 220),
  curve: Curves.easeInOutCubic,
  builder: (context, t, child) => t == 0
      ? const SizedBox.shrink()
      : IgnorePointer(
          ignoring: !visible,
          child: Align(
            widthFactor: t,
            alignment: Alignment.centerRight,
            child: Opacity(
              opacity: t,
              child: Transform.scale(scale: t, child: child),
            ),
          ),
        ),
  child: Padding(
    padding: const EdgeInsets.only(left: Grid.xxs),
    child: SizedBox.square(
      dimension: buzzSearchPageFieldHeight(context),
      child: IconButton(
        tooltip: tooltip,
        onPressed: onPressed,
        style: IconButton.styleFrom(
          side: context.navigationControlStroke,
          backgroundColor:
              lightHeaderFill(context) ?? navigationSearchSurface(context),
          foregroundColor: navigationPrimaryForeground(context),
        ),
        icon: const Icon(BuzzIcons.x, size: buzzSearchControlIconSize),
      ),
    ),
  ),
);
