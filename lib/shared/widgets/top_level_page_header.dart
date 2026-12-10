import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'duo_toolbar.dart';
import 'frosted_app_bar.dart';
import 'frosted_scaffold.dart';

/// Space between a top-level header's controls row and the content below.
const double _headerBottomPadding = Grid.xxs + 2 * Grid.quarter;

/// Where a top-level page's content starts below [TopLevelPageScaffold]'s
/// header, so a page's first row (Activity's filters) lines up with the
/// Messages filter chips, which tuck their list up under the large title.
double topLevelPageContentTop(BuildContext context) =>
    defaultTargetPlatform == TargetPlatform.iOS
    ? frostedAppBarHeight(
        context,
        bottomHeight: _headerBottomPadding,
        nativeLargeTitle: true,
        alignWithStatusRegion: true,
      )
    : MediaQuery.paddingOf(context).top +
          kToolbarHeight +
          _androidTitleHeight(context);

double _androidTitleHeight(BuildContext context) {
  final style = _titleStyle(context);
  return MediaQuery.textScalerOf(context).scale(style?.fontSize ?? 32) *
          (style?.height ?? 1.25) +
      Grid.xs;
}

TextStyle? _titleStyle(BuildContext context) => context.textTheme.headlineLarge
    ?.copyWith(fontWeight: FontWeight.w700, color: context.colors.onSurface);

/// The page frame every top-level tab shares, so Home, Activity, Messages and
/// Agents line up: the community menu, global actions and a large title.
///
/// iOS uses the native large-title bar Messages uses. Android draws the same
/// controls row with the title below it. [body] lays out its own top space
/// from [topLevelPageContentTop], like a [FrostedScaffold] body.
class TopLevelPageScaffold extends StatelessWidget {
  const TopLevelPageScaffold({
    required this.title,
    required this.body,
    this.leading,
    this.actions = const [],
    this.pinLargeTitle = false,
    super.key,
  });

  /// Keeps iOS's large title expanded however far [body] scrolls. For a body
  /// whose own first row, such as Activity's filters, stays put under the
  /// header: a collapsing title would leave a gap above it. A body that
  /// scrolls from under the header, like Agents, leaves this off and
  /// collapses the title with its content.
  final bool pinLargeTitle;

  final String title;
  final Widget? leading;
  final List<Widget> actions;
  final Widget body;

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final compactTitleStyle = context.textTheme.titleMedium?.copyWith(
        fontSize: 17,
        fontWeight: FontWeight.w600,
        color: navigationPrimaryForeground(context),
      );
      return FrostedScaffold(
        navigationScrollOffset: pinLargeTitle
            ? const AlwaysStoppedAnimation(0.0)
            : null,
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
          title: Text(title, style: compactTitleStyle),
          titleStyle: compactTitleStyle,
          bottomHeight: _headerBottomPadding,
          bottom: const SizedBox.expand(),
        ),
        body: body,
      );
    }
    final top = MediaQuery.paddingOf(context).top;
    // Keep the header and body clear of a landscape cutout and a Duo rail.
    final safe = MediaQuery.paddingOf(context);
    final rail = duoContentInsetsOf(context);
    final sideInsets = EdgeInsets.only(
      left: math.max(safe.left, rail.left),
      right: math.max(safe.right, rail.right),
    );
    return Material(
      color: context.colors.surface,
      child: Padding(
        padding: sideInsets,
        // The insets are applied here, so the body doesn't apply them again.
        child: MediaQuery.removePadding(
          context: context,
          removeLeft: true,
          removeRight: true,
          child: Stack(
            children: [
              Positioned.fill(child: body),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: topLevelPageContentTop(context),
                child: ColoredBox(
                  color: context.colors.surface,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      Grid.gutter,
                      top,
                      Grid.gutter,
                      0,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          height: kToolbarHeight,
                          child: Row(
                            children: [?leading, const Spacer(), ...actions],
                          ),
                        ),
                        Semantics(
                          header: true,
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _titleStyle(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
