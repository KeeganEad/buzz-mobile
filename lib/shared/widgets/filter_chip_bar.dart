import 'package:buzz/shared/widgets/reduce_motion.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import 'anchored_popover_menu.dart';
import 'ios_glass_navigation_button.dart';
import 'ios_message_create_button.dart';

import '../theme/buzz_icons.dart';
import '../theme/theme.dart';

/// A single entry in a [FilterChipBar].
class FilterChipItem<T> {
  /// Value identifying this chip; compared against the bar's `selected`.
  final T id;

  /// Visible label.
  final String label;

  /// Optional leading icon.
  final IconData? icon;

  /// Optional count appended to the label as " (n)".
  final int? count;

  /// Keeps unread activity visible when its inventory is filtered out.
  final bool hasUnread;

  /// Choices this chip opens, marked with a chevron. A pick reports through
  /// its own callback instead of the bar's `onSelected`.
  final List<({String label, VoidCallback onPressed})>? menu;

  /// The menu choice currently in effect, shown checked.
  final int? menuCheckedIndex;

  /// Shows this chip's selected fill on its own terms, for rows of
  /// independent filters; otherwise it's selected when it matches the bar's
  /// `selected`.
  final bool? selected;

  /// Handles a tap instead of the bar's `onSelected`, as a toggle does.
  final VoidCallback? onPressed;

  /// Accessible name when it should say more than the label.
  final String? semanticLabel;

  /// Identifies the chip's control, for tests and focus.
  final Key? key;

  const FilterChipItem({
    required this.id,
    required this.label,
    this.icon,
    this.count,
    this.hasUnread = false,
    this.menu,
    this.menuCheckedIndex,
    this.selected,
    this.onPressed,
    this.semanticLabel,
    this.key,
  });
}

/// A horizontally-scrolling row of Material [FilterChip]s.
///
/// This is the single shared filter/segment selector used across Search and
/// Activity. It relies on the app's `chipTheme` for styling so every screen
/// looks identical — do not hand-roll chip rows elsewhere.
class FilterChipBar<T> extends StatelessWidget {
  final List<FilterChipItem<T>> items;

  /// The chip shown selected; null when each item sets its own `selected`.
  final T? selected;
  final ValueChanged<T> onSelected;

  /// When enabled, every chip shares the width rather than scrolling.
  final bool expandItems;

  /// Uses native glass capsules on iOS for navigation-style filters.
  final bool useNativeGlass;

  /// A sliding fill for exclusive choices or separate fills for independent menus.
  final bool sliding;

  /// Optional outline for Material capsules.
  final BorderSide side;

  /// Optical adjustment for the visible label within its centered layout box.
  final Offset labelOffset;

  /// Minimum visible capsule height; the hit target may be larger.
  final double minControlHeight;

  /// Material density applied to each chip.
  final VisualDensity visualDensity;

  /// Vertical padding around the content inside each chip.
  final double chipVerticalPadding;

  /// Vertical spacing around the chip row.
  final double barVerticalPadding;

  /// Horizontal spacing around the chip row.
  final double horizontalPadding;

  const FilterChipBar({
    super.key,
    required this.items,
    required this.selected,
    required this.onSelected,
    this.expandItems = false,
    this.useNativeGlass = false,
    this.sliding = false,
    this.side = BorderSide.none,
    this.labelOffset = Offset.zero,
    this.minControlHeight = 0,
    this.visualDensity = VisualDensity.compact,
    this.chipVerticalPadding = Grid.quarter,
    this.barVerticalPadding = Grid.xxs,
    this.horizontalPadding = Grid.gutter,
  });

  @override
  Widget build(BuildContext context) {
    if (sliding) return _slidingBar(context);
    if (useNativeGlass && defaultTargetPlatform == TargetPlatform.iOS) {
      final widths = [
        for (final item in items)
          nativeGlassChipWidth(context, item.label, menu: item.menu != null),
      ];
      final height = math.max(
        MediaQuery.textScalerOf(context).scale(16) * 1.4 + 16,
        math.max(48.0, minControlHeight),
      );
      return LayoutBuilder(
        builder: (context, constraints) {
          final available = constraints.maxWidth - horizontalPadding * 2;
          final required =
              widths.fold(0.0, (sum, width) => sum + width) +
              Grid.xxs * (items.length - 1);
          final extra = expandItems && available > required
              ? (available - required) / items.length
              : 0.0;
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            padding: EdgeInsets.symmetric(
              horizontal: horizontalPadding,
              vertical: barVerticalPadding,
            ),
            child: Row(
              children: [
                for (var index = 0; index < items.length; index++) ...[
                  if (index > 0) const SizedBox(width: Grid.xxs),
                  if (items[index].menu case final menu?)
                    _RevealWhenSelected(
                      selected: _isSelected(items[index]),
                      label: items[index].label,
                      margin: horizontalPadding,
                      child: SizedBox(
                        height: height,
                        child: Center(
                          child: IosMessageCreateButton(
                            key: items[index].key,
                            label: items[index].label,
                            icon: 'chevronDown',
                            iconSize: Grid.menuChevronSize,
                            showIconWithLabel: true,
                            eagerGestures: false,
                            accessibilityLabel:
                                items[index].semanticLabel ??
                                items[index].label,
                            width: widths[index] + extra,
                            height: math
                                .max(height - 8, minControlHeight)
                                .toDouble(),
                            plain: false,
                            fillWidth: true,
                            deferMenuActions: false,
                            selected: _isSelected(items[index]),
                            foregroundColor: context.colors.primary,
                            selectedIndex: items[index].menuCheckedIndex,
                            actions: [
                              for (final choice in menu)
                                (
                                  label: choice.label,
                                  symbol: '',
                                  onPressed: choice.onPressed,
                                ),
                            ],
                          ),
                        ),
                      ),
                    )
                  else
                    Badge(
                      isLabelVisible: items[index].hasUnread,
                      alignment: Alignment.topRight,
                      offset: const Offset(-6, 6),
                      child: IosGlassNavigationButton(
                        key: items[index].key,
                        icon: IosGlassNavigationIcon.more,
                        label: items[index].label,
                        semanticLabel: items[index].hasUnread
                            ? '${items[index].semanticLabel ?? items[index].label}, unread'
                            : items[index].semanticLabel ?? items[index].label,
                        onPressed: () => _press(items[index]),
                        isSelected: _isSelected(items[index]),
                        width: widths[index] + extra,
                        height: height,
                        controlSize: math
                            .max(height - 8, minControlHeight)
                            .toDouble(),
                        fillWidth: true,
                        foregroundColor: context.colors.primary,
                      ),
                    ),
                ],
              ],
            ),
          );
        },
      );
    }
    final chips = [
      for (var index = 0; index < items.length; index++) ...[
        if (index > 0) const SizedBox(width: Grid.xxs),
        if (expandItems)
          Expanded(child: _chip(context, items[index], fillWidth: true))
        else
          _RevealWhenSelected(
            selected: _isSelected(items[index]),
            label: items[index].label,
            margin: horizontalPadding,
            child: _chip(context, items[index]),
          ),
      ],
    ];

    if (expandItems) {
      // Each chip carries the row's vertical padding inside its touch
      // target, so taps above and below a chip still reach it.
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
        child: Row(children: chips),
      );
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
      child: Row(children: chips),
    );
  }

  static final iosLabelStyle = filterChipTextStyle.copyWith(
    fontSize: 17,
    fontWeight: FontWeight.w500,
  );
  static Color inactiveLabelColor(BuildContext context) =>
      context.colors.onSurface.withValues(alpha: .56);

  static double slidingFilterHeight(BuildContext context) {
    final size = defaultTargetPlatform == TargetPlatform.iOS
        ? iosLabelStyle.fontSize!
        : 16.0;
    return math.max(
      48.0,
      MediaQuery.textScalerOf(context).scale(size) * 1.4 + 16,
    );
  }

  Widget _slidingBar(BuildContext context) {
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final labelStyle = ios
        ? iosLabelStyle
        : filterChipTextStyle.copyWith(
            fontSize: 16,
            fontWeight: FontWeight.w600,
          );
    final height = slidingFilterHeight(context);
    final widths = [
      for (final item in items)
        nativeGlassChipWidth(
          context,
          item.label,
          menu: item.menu != null,
          labelStyle: labelStyle,
        ),
    ];

    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 280);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.symmetric(
        horizontal: horizontalPadding,
        vertical: barVerticalPadding,
      ),
      child: Stack(
        children: [
          for (final (active, choice) in items.indexed)
            if (_isSelected(choice))
              AnimatedPositionedDirectional(
                key: const ValueKey('filter-selection'),
                duration: duration,
                curve: Curves.easeOut,
                start: widths
                    .take(active)
                    .fold<double>(0, (x, w) => x + w + Grid.xxs),
                width: widths[active],
                top: Grid.half,
                bottom: Grid.half,
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: Color.alphaBlend(
                      context.colors.onSurface.withValues(
                        alpha: context.theme.brightness == Brightness.dark
                            ? .12
                            : .05,
                      ),
                      context.colors.surface.withValues(alpha: 1),
                    ),
                    shape: const StadiumBorder(),
                  ),
                ),
              ),
          Row(
            children: [
              for (final (index, item) in items.indexed) ...[
                if (index > 0) const SizedBox(width: Grid.xxs),
                _RevealWhenSelected(
                  selected: _isSelected(item),
                  label: item.label,
                  margin: horizontalPadding,
                  child: Builder(
                    builder: (anchor) {
                      void activate() => item.menu == null
                          ? _press(item)
                          : _openMenu(anchor, item);
                      final color = _isSelected(item)
                          ? context.colors.onSurface
                          : inactiveLabelColor(context);
                      if (ios && item.menu != null) {
                        // Keep the pill in Flutter and let UIKit present the menu.
                        return IosMessageCreateButton(
                          key: item.key,
                          label: item.label,
                          labelFontSize: labelStyle.fontSize!,
                          labelFontWeight: labelStyle.fontWeight!,
                          icon: 'chevronDown',
                          iconSize: Grid.menuChevronSize,
                          showIconWithLabel: true,
                          eagerGestures: false,
                          accessibilityLabel: item.semanticLabel ?? item.label,
                          width: widths[index],
                          height: height,
                          fillWidth: true,
                          deferMenuActions: false,
                          foregroundColor: color,
                          selected: _isSelected(item),
                          tintsSelection: false,
                          selectedIndex: item.menuCheckedIndex,
                          actions: [
                            for (final choice in item.menu!)
                              (
                                label: choice.label,
                                symbol: '',
                                onPressed: choice.onPressed,
                              ),
                          ],
                        );
                      }
                      return Semantics(
                        key: item.key,
                        button: true,
                        selected: _isSelected(item),
                        label: item.semanticLabel ?? item.label,
                        onTap: activate,
                        excludeSemantics: true,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: activate,
                          child: SizedBox(
                            width: widths[index],
                            height: height,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                AnimatedDefaultTextStyle(
                                  duration: duration,
                                  curve: Curves.easeOut,
                                  style: labelStyle.copyWith(color: color),
                                  child: Text(item.label),
                                ),
                                if (item.menu != null) ...[
                                  const SizedBox(width: Grid.half),
                                  Icon(
                                    BuzzIcons.chevronDown,
                                    size: Grid.menuChevronSize,
                                    color: color,
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  bool _isSelected(FilterChipItem<T> item) =>
      item.selected ?? selected == item.id;

  void _press(FilterChipItem<T> item) =>
      item.onPressed != null ? item.onPressed!() : onSelected(item.id);

  Widget _chip(
    BuildContext context,
    FilterChipItem<T> item, {
    bool fillWidth = false,
  }) {
    final isSelected = _isSelected(item);
    final text = item.count != null
        ? '${item.label} (${item.count})'
        : item.label;
    final fg = isSelected
        ? context.colors.onPrimary
        : context.colors.onSurfaceVariant;
    final labelStyle = filterChipTextStyle.copyWith(
      color: fg,
      leadingDistribution: defaultTargetPlatform == TargetPlatform.android
          ? TextLeadingDistribution.even
          : null,
      fontWeight: isSelected ? FontWeight.w500 : FontWeight.w400,
    );
    final label = item.menu != null
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(text, style: labelStyle),
              const SizedBox(width: Grid.half),
              Icon(
                BuzzIcons.chevronDown,
                size: Grid.menuChevronSize,
                color: fg,
              ),
            ],
          )
        : item.icon != null
        ? Row(
            mainAxisSize: fillWidth ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(item.icon, size: 14, color: fg),
              const SizedBox(width: Grid.half),
              if (fillWidth)
                Flexible(
                  child: Text(
                    text,
                    textAlign: TextAlign.center,
                    style: labelStyle,
                  ),
                )
              else
                Text(text, style: labelStyle),
            ],
          )
        : Text(
            text,
            textAlign: fillWidth ? TextAlign.center : TextAlign.start,
            style: labelStyle,
          );
    final sizedLabel = minControlHeight > 0
        ? ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(
                0,
                minControlHeight - chipVerticalPadding * 2,
              ),
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Transform.translate(offset: labelOffset, child: label),
            ),
          )
        : label;
    final centeredLabel = Align(
      alignment: Alignment.center,
      widthFactor: fillWidth ? null : 1,
      heightFactor: 1,
      child: sizedLabel,
    );
    final semanticLabel = item.semanticLabel ?? text;
    // A menu anchors to the painted chip, so keep its context.
    late BuildContext chipContext;
    void activate() =>
        item.menu == null ? _press(item) : _openMenu(chipContext, item);
    // The touch target takes in the row's vertical padding, so it grows
    // without moving or resizing anything painted. The chip announces its
    // own name, such as "Activity type, All", not only its label.
    final chip = Semantics(
      key: item.key,
      label: item.hasUnread ? '$semanticLabel, unread' : semanticLabel,
      button: true,
      selected: isSelected,
      onTap: activate,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: activate,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: barVerticalPadding),
          child: Align(
            widthFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: minControlHeight),
              child: Builder(
                builder: (context) {
                  chipContext = context;
                  return FilterChip(
                    selected: isSelected,
                    showCheckmark: false,
                    shape:
                        useNativeGlass ||
                            defaultTargetPlatform == TargetPlatform.android
                        ? const StadiumBorder()
                        : RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(Radii.lg),
                          ),
                    side: side,
                    label: fillWidth
                        ? SizedBox(width: double.infinity, child: centeredLabel)
                        : centeredLabel,
                    labelPadding: EdgeInsets.zero,
                    onSelected: (_) => item.menu == null
                        ? _press(item)
                        : _openMenu(chipContext, item),
                    padding: EdgeInsets.symmetric(
                      horizontal: fillWidth ? Grid.quarter : Grid.twelve,
                      vertical: chipVerticalPadding,
                    ),
                    visualDensity: minControlHeight > 0
                        ? VisualDensity.standard
                        : visualDensity,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );

    final control = fillWidth
        ? SizedBox(width: double.infinity, child: chip)
        : chip;
    if (!item.hasUnread) return control;
    return Badge(child: control);
  }

  Future<void> _openMenu(BuildContext context, FilterChipItem<T> item) async {
    final menu = item.menu!;
    final picked = await showAnchoredPopoverContent<int>(
      context: context,
      width: 240,
      alignment: AnchoredPopoverAlignment.start,
      menuPadding: const EdgeInsets.all(appMenuInset),
      items: [
        for (var index = 0; index < menu.length; index++)
          // Rows close the menu through its own route.
          Builder(
            builder: (rowContext) => AppMenuRow(
              label: menu[index].label,
              selected: index == item.menuCheckedIndex,
              useSelectionCheckmark:
                  defaultTargetPlatform == TargetPlatform.android,
              onTap: () => Navigator.of(rowContext).pop(index),
            ),
          ),
      ],
    );
    if (picked != null) menu[picked].onPressed();
  }
}

/// Scrolls a chip fully into view when it becomes selected or its label
/// changes while selected, as a menu chip's does when a choice renames it.
class _RevealWhenSelected extends HookWidget {
  const _RevealWhenSelected({
    required this.selected,
    required this.label,
    required this.margin,
    required this.child,
  });

  final bool selected;
  final String label;

  /// Space kept visible beside the chip once revealed.
  final double margin;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = reduceMotionOf(context);
    useEffect(() {
      if (!selected) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        final box = context.findRenderObject();
        if (box is! RenderBox || !box.hasSize) return;
        // Reveal the chip with the bar's gutter beside it, so it never lands
        // flush against the screen edge and the next control still peeks in.
        box.showOnScreen(
          rect: Rect.fromLTRB(
            -margin,
            0,
            box.size.width + margin,
            box.size.height,
          ),
          duration: reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        );
      });
      return null;
    }, [selected, label]);
    return child;
  }
}
