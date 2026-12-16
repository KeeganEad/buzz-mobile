import 'dart:math' as math;

import 'package:duo_kit/duo_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'buzz_navigation_metrics.dart';
import 'buzz_search_field.dart';
import 'duo_toolbar.dart';
import 'filter_chip_bar.dart';
import 'frosted_app_bar.dart';
import 'frosted_scaffold.dart';
import 'ios_navigation_metrics.dart';

/// Space between a top-level header's controls row and the content below.
double get topLevelPageBottomPadding =>
    defaultTargetPlatform == TargetPlatform.iOS
    ? Grid.xxs + 2 * Grid.quarter
    : Grid.xxs;

/// The compact title every top-level tab shows in its header. iOS shows it
/// once the native large title has shrunk; Android shows it from the start.
TextStyle? topLevelPageTitleStyle(BuildContext context) =>
    context.textTheme.titleMedium?.copyWith(
      fontSize: 17,
      fontWeight: FontWeight.w600,
      color: navigationPrimaryForeground(context),
    );

// Inbox builds its tabs above the pane scope. Read the window there.
bool _usesDuoFilters(BuildContext context) =>
    defaultTargetPlatform == TargetPlatform.iOS &&
    ((DuoToolbarScope.maybeStripOf(context) ??
                FoldGeometry.of(context).strip) !=
            null ||
        hasIosPortraitHeader(context));

/// Fit the field beside the status cluster. The full-width filter row can
/// start once both the cluster and the field (including its gap) are clear.
EdgeInsets? duoPortraitSearchInsets(BuildContext context, double fieldHeight) {
  final view = View.of(context);
  final window = view.physicalSize / view.devicePixelRatio;
  final row = IosNavigationMetrics.of(context).portraitHeaderFor(window);
  if (row == null) return null;
  final top = math.max(0.0, row.center.dy - fieldHeight / 2);
  final bottom = math.max(
    phoneFilterTopGap,
    MediaQuery.paddingOf(context).top - top - fieldHeight,
  );
  return EdgeInsets.fromLTRB(
    row.left + Grid.gutter,
    top,
    window.width - row.right + Grid.gutter,
    bottom,
  );
}

double duoSearchFieldTop(BuildContext context, double fieldHeight) {
  final center = duoCoverCameraCenterY(context);
  if (center == null) {
    return isCompactDuoWindow(context) ? Grid.xs : duoHeaderTopClearance;
  }
  return math.max(
    0.0,
    center - fieldHeight / 2 - MediaQuery.paddingOf(context).top,
  );
}

/// On Duo, anchor all three filter rows to the field rather than UIKit's
/// measured bar height, which can change after the first frame.
double phoneFilterToolbarHeight(BuildContext context) {
  if (_usesDuoFilters(context)) {
    final fieldHeight = buzzSearchPageFieldHeight(
      context,
      minimum: buzzNavigationActionSize,
    );
    final portrait = duoPortraitSearchInsets(context, fieldHeight);
    if (portrait != null) {
      return portrait.vertical + fieldHeight - phoneFilterTopGap;
    }
    return MediaQuery.paddingOf(context).top +
        duoSearchFieldTop(context, fieldHeight) +
        fieldHeight;
  }
  return frostedAppBarHeight(
    context,
    titleStyle: topLevelPageTitleStyle(context),
    useNativeNavigation: false,
    alignWithStatusRegion: true,
  );
}

const phoneFilterTopGap = Grid.xxs + Grid.quarter;

/// Height of the filter chip row a top-level header carries under its title.
double topLevelFilterRowHeight(BuildContext context) {
  if (_usesDuoFilters(context)) {
    return FilterChipBar.slidingFilterHeight(context) + Grid.half * 2;
  }
  return math.max(48.0, MediaQuery.textScalerOf(context).scale(16) * 1.4 + 16) +
      Grid.xxs;
}

/// The room a top-level header reserves under its title row: its chips, when
/// it has [filters], and the gap before the content.
double topLevelPageBottomHeight(BuildContext context, {bool filters = false}) =>
    (filters ? topLevelFilterRowHeight(context) : 0) +
    topLevelPageBottomPadding;

/// Where a top-level page's content starts below its header at rest, so the
/// first row of Activity, Messages and Agents lines up. On iOS that clears
/// the large title; Android has none. A header with [filters] also clears
/// its chips.
double topLevelPageContentTop(BuildContext context, {bool filters = false}) {
  final bottomHeight = topLevelPageBottomHeight(context, filters: filters);
  return defaultTargetPlatform == TargetPlatform.iOS
      ? frostedAppBarHeight(
          context,
          bottomHeight: bottomHeight,
          nativeLargeTitle: true,
          alignWithStatusRegion: true,
        )
      : frostedAppBarHeight(
          context,
          bottomHeight: bottomHeight,
          titleStyle: topLevelPageTitleStyle(context),
          alignWithStatusRegion: true,
        );
}

/// A top-level header's bottom area: its [filters] chips, if any, above the
/// gap before the content. The chips are part of the header, so they stay
/// under the title as the page scrolls, on the header's own surface.
Widget topLevelPageHeaderBottom(BuildContext context, {Widget? filters}) {
  if (filters == null) return const SizedBox.expand();
  return Align(
    alignment: Alignment.topCenter,
    child: SizedBox(
      width: double.infinity,
      height: topLevelFilterRowHeight(context),
      child: filters,
    ),
  );
}

/// The page frame every top-level tab shares, so Activity, Messages and
/// Agents line up: the community menu, global actions and one compact title.
///
/// iOS uses the native large-title bar Messages uses: the title shrinks as
/// the list scrolls. Android draws one small toolbar row, with the title
/// beside the community menu. [body] lays out its own top space from
/// [topLevelPageContentTop], like a [FrostedScaffold] body.
class TopLevelPageScaffold extends StatelessWidget {
  const TopLevelPageScaffold({
    required this.title,
    required this.body,
    this.leading,
    this.actions = const [],
    this.filters,
    super.key,
  });

  /// Filter chips the header carries under its title. They stay there as
  /// the page scrolls; [body] then starts below them, from
  /// [topLevelPageContentTop] with `filters: true`.
  final Widget? filters;

  final String title;
  final Widget? leading;
  final List<Widget> actions;
  final Widget body;

  @override
  Widget build(BuildContext context) {
    final titleStyle = topLevelPageTitleStyle(context);
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return FrostedScaffold(
        backgroundColor: context.colors.surface,
        appBar: FrostedAppBar(
          nativeTitle: title,
          nativeLargeTitleWithActions: true,
          nativeLargeTitle: true,
          alignWithStatusRegion: true,
          automaticallyImplyLeading: false,
          horizontalInset: Grid.gutter,
          frosted: true,
          alwaysFrosted: true,
          centerTitle: true,
          leading: leading,
          actions: actions,
          title: Text(title, style: titleStyle),
          titleStyle: titleStyle,
          bottomHeight: topLevelPageBottomHeight(
            context,
            filters: filters != null,
          ),
          bottom: topLevelPageHeaderBottom(context, filters: filters),
          seeThrough: true,
        ),
        body: body,
      );
    }
    // Keep the header and body clear of a landscape cutout. A Duo rail is
    // applied by the scaffold itself.
    final safe = MediaQuery.paddingOf(context);
    final rail = duoContentInsetsOf(context);
    final cutout = EdgeInsets.only(
      left: math.max(0.0, safe.left - rail.left),
      right: math.max(0.0, safe.right - rail.right),
    );
    return ColoredBox(
      color: context.colors.surface,
      child: Padding(
        padding: cutout,
        // The insets are applied here, so the body doesn't apply them again.
        child: MediaQuery.removePadding(
          context: context,
          removeLeft: true,
          removeRight: true,
          child: FrostedScaffold(
            backgroundColor: context.colors.surface,
            appBar: FrostedAppBar(
              automaticallyImplyLeading: false,
              horizontalInset: Grid.gutter,
              leading: leading,
              actions: actions,
              title: Semantics(
                header: true,
                child: Padding(
                  padding: EdgeInsetsDirectional.only(
                    start: leading == null ? 0 : Grid.xxs,
                  ),
                  child: Text(title),
                ),
              ),
              titleStyle: titleStyle,
              bottomHeight: topLevelPageBottomHeight(
                context,
                filters: filters != null,
              ),
              bottom: topLevelPageHeaderBottom(context, filters: filters),
              seeThrough: true,
            ),
            body: body,
          ),
        ),
      ),
    );
  }
}
