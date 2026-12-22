import 'package:buzz/shared/widgets/expressive_list.dart';
import 'mobile_tab_footer_backdrop.dart' show expressiveToolbar;
import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'profile_section_label.dart';
import 'flat_list_sections.dart';
export 'profile_section_label.dart';
export 'flat_list_sections.dart';
import 'app_list_inset.dart';
import 'profile_glass_surface.dart';

/// A group of list rows in a rounded container, with an optional [label] above
/// it. Rows inside are hairline-separated and inset to the card rather than the
/// page, via [AppListInset].
class AppListCard extends StatelessWidget {
  const AppListCard({
    super.key,
    this.label,
    this.labelOverArtwork = false,
    this.outlined = false,
    this.profileGlass = false,
    this.dividerIndent,
    this.iconColumnWidth,
    this.sheetActions = false,
    this.clipBehavior = Clip.antiAlias,
    this.verticalPadding = Grid.xxs,
    this.horizontalPadding = Grid.gutter,
    required this.children,
  });

  const AppListCard.sheet({
    super.key,
    this.labelOverArtwork = false,
    this.outlined = false,
    this.profileGlass = false,
    this.label,
    this.dividerIndent,
    this.clipBehavior = Clip.antiAlias,
    this.horizontalPadding = Grid.gutter,
    required this.children,
  }) : sheetActions = true,
       iconColumnWidth = Grid.md,
       verticalPadding = Grid.twelve;

  /// Rendered above the card in sentence case, as written — no uppercasing.
  final String? label;
  final bool labelOverArtwork;
  final bool outlined;
  final bool profileGlass;
  final Clip clipBehavior;

  /// Separator inset from the card edge. Defaults to the standard row label
  /// column, clearing a leading icon. Icon-free cards can pass [_inset] so
  /// separators align with their row content on both sides.
  final double? dividerIndent;
  final double? iconColumnWidth;
  final bool sheetActions;

  /// Outer padding above and below this section.
  ///
  /// Adjacent cards contribute this padding from both sides. For example,
  /// passing [Grid.twelve] creates a 24dp rhythm between grouped surfaces.
  final double verticalPadding;

  /// Outer horizontal inset; use zero inside an already padded sheet.
  final double horizontalPadding;

  final List<Widget> children;

  static const _inset = Grid.xs;

  @override
  Widget build(BuildContext context) {
    final flat =
        context.dependOnInheritedWidgetOfExactType<FlatListSections>() != null;
    final segmented = expressiveToolbar && !profileGlass;
    final separated = <Widget>[];
    for (var index = 0; index < children.length; index++) {
      if (segmented) {
        separated.add(
          segmentedRow(
            context,
            index,
            children.length,
            SizedBox(width: double.infinity, child: children[index]),
            inset: 0,
          ),
        );
        continue;
      }
      if (index > 0) {
        separated.add(
          Divider(
            height: 1,
            thickness: 1,
            indent: dividerIndent ?? _inset + (iconColumnWidth ?? 22) + Grid.xs,
            endIndent: _inset,
            // The scheme's own border tokens are derived from the page surface,
            // which lands them within a few levels of the card fill — invisible.
            // Tinting with the text color instead keeps the hairline readable on
            // the card in both brightnesses.
            color: context.colors.onSurface.withValues(alpha: 0.07),
          ),
        );
      }
      separated.add(children[index]);
    }

    final card = Material(
      // The softest step on the elevation ramp — a rung below the home tab
      // bar's active pill (primaryContainer, see PR #2810), since a
      // full-width card at the pill's contrast reads heavier than the pill
      // does. The dividers carry the group structure, so the fill only has
      // to separate the card from the page.
      color: segmented || flat || profileGlass
          ? Colors.transparent
          : context.colors.surfaceContainerHighest,
      shape: segmented || flat
          ? const Border()
          : outlined
          ? RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(Radii.container),
              side: BorderSide(
                color: context.colors.inverseSurface.withValues(alpha: .07),
                width: 1,
                strokeAlign: BorderSide.strokeAlignInside,
              ),
            )
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(Radii.container),
            ),
      // Keeps row ripples inside the rounded corners.
      clipBehavior: clipBehavior,
      child: AppListInset(
        horizontal: _inset,
        sheetActions: sheetActions,
        iconColumnWidth: iconColumnWidth,
        child: Column(mainAxisSize: MainAxisSize.min, children: separated),
      ),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(
        horizontalPadding,
        verticalPadding,
        horizontalPadding,
        verticalPadding,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (label != null)
            Padding(
              padding: const EdgeInsets.only(left: Grid.half, bottom: Grid.xxs),
              child: ProfileSectionLabel(
                label: label!,
                labelOverArtwork: labelOverArtwork,
              ),
            ),
          if (profileGlass)
            ProfileGlassSurface(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(Radii.container),
              ),
              dark: Theme.of(context).brightness == Brightness.dark,
              child: card,
            )
          else
            card,
        ],
      ),
    );
  }
}
