import 'package:buzz/shared/widgets/profile_workspace.dart';
import 'adaptive_conversation_pane.dart';
import 'bottom_up_page_route.dart';
import 'package:duo_kit/duo_kit.dart';

import 'duo_toolbar.dart';

import 'dart:async';
import 'dart:math' show max, min;

import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart' show CupertinoTheme;
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart'
    show
        BoxHitTestResult,
        BoxParentData,
        RenderProxyBox,
        RenderShiftedBox,
        TransformLayer;
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:buzz/shared/theme/buzz_icons.dart';

import '../theme/theme.dart';
import 'buzz_navigation_metrics.dart';
import 'directional_transition_scope.dart';
import 'frosted_scroll_under_scope.dart';
import 'ios_glass_navigation_button.dart';
import 'ios_glass_navigation_action.dart';
import 'ios_navigation_bar.dart';
import 'navigation_backdrop.dart';
import 'navigation_button_group.dart';
export 'buzz_navigation_metrics.dart' show androidNavigationButtonStyle;
export 'ios_navigation_bar.dart' show IosNavigationAction;

part 'frosted_app_bar/centered_navigation_layout.dart';
part 'frosted_title_room.dart';
part 'frosted_title_semantics.dart';

/// Space below the Android conversation toolbar controls.
double conversationNavigationBottomPadding(BuildContext context) =>
    Theme.of(context).platform == TargetPlatform.android ? Grid.xxs : 0;

/// Minimum height of the frosted app bar content area below the safe area.
const _kBarContentMinHeight = buzzNavigationRowHeight;

TextStyle _effectiveTitleStyle(BuildContext context, TextStyle? titleStyle) {
  final baseStyle =
      context.textTheme.titleSmall ??
      const TextStyle(fontSize: 16, height: 1.4);
  return baseStyle.copyWith(fontWeight: FontWeight.w600).merge(titleStyle);
}

double _barContentHeight(
  BuildContext context,
  TextStyle? titleStyle,
  double titleContentHeight,
) {
  final style = _effectiveTitleStyle(context, titleStyle);
  final scaledFontSize = MediaQuery.textScalerOf(
    context,
  ).scale(style.fontSize ?? 16);
  final scaledTitleHeight = scaledFontSize * (style.height ?? 1);
  final effectiveTitleHeight = titleContentHeight > scaledTitleHeight
      ? titleContentHeight
      : scaledTitleHeight;
  final accessibleHeight = Grid.xxs + effectiveTitleHeight + Grid.xxs;
  final strip =
      DuoToolbarScope.maybeStripOf(context) ?? FoldGeometry.of(context).strip;
  final minimumHeight =
      defaultTargetPlatform == TargetPlatform.iOS &&
          strip != null &&
          !isCompactDuoWindow(context)
      ? _nativeCompactHeight(context)
      : _kBarContentMinHeight;
  return accessibleHeight > minimumHeight ? accessibleHeight : minimumHeight;
}

/// Height for a compact title rail below the app bar's action row.
///
/// The rail normally stays at 40dp, but grows with an accessible title rather
/// than clipping text at larger system text sizes.
double frostedAppBarLowerTitleHeight(
  BuildContext context, {
  TextStyle? titleStyle,
}) {
  final style = _effectiveTitleStyle(context, titleStyle);
  final scaledFontSize = MediaQuery.textScalerOf(
    context,
  ).scale(style.fontSize ?? 16);
  final titleHeight = scaledFontSize * (style.height ?? 1);
  return titleHeight > 40 ? titleHeight : 40;
}

// Duo has no top status inset in the content panes. Reserve breathing room
// around the native 44-point controls instead of collapsing the header to them.
double _nativeCompactHeight(BuildContext context, [double titleHeight = 0]) {
  final strip = context.getInheritedWidgetOfExactType<DuoToolbarScope>() == null
      ? FoldGeometry.of(context).strip
      : DuoToolbarScope.maybeStripOf(context);
  final height = IosNavigationMetrics.of(context).compactHeight;
  return strip == null
      ? max(height, titleHeight)
      : max(height.clamp(44.0, double.infinity), titleHeight) +
            duoHeaderTopClearance;
}

/// The Duo cover has a side rail and a phone-sized window.
bool isIosDuoCover(BuildContext context) {
  if (defaultTargetPlatform != TargetPlatform.iOS) return false;
  final scope = DuoToolbarScope.maybeOf(context);
  final strip = scope == null ? FoldGeometry.of(context).strip : scope.strip;
  return strip != null && isCompactDuoWindow(context);
}

bool hasIosPortraitHeader(BuildContext context) {
  if (defaultTargetPlatform != TargetPlatform.iOS) return false;
  return IosNavigationMetrics.of(
        context,
      ).portraitHeaderFor(ProfileWorkspace.windowSizeOf(context)) !=
      null;
}

double _rowTop(
  BuildContext context,
  double height,
  bool alignWithStatusRegion,
) {
  final camera = alignWithStatusRegion ? duoCoverCameraCenterY(context) : null;
  final safeTop = MediaQuery.paddingOf(context).top;
  return camera == null ? safeTop : max(safeTop, camera - height / 2);
}

/// Returns the total height of the [FrostedAppBar] including safe area padding.
///
/// Use this to add top spacing to body content so it starts below the bar.
/// Pass the same [titleStyle] and [titleContentHeight] to the bar and this
/// helper when customizing them.
double frostedAppBarHeight(
  BuildContext context, {
  double bottomHeight = 0,
  TextStyle? titleStyle,
  double titleContentHeight = 0,
  bool nativeLargeTitle = false,
  bool useNativeNavigation = true,
  bool alignWithStatusRegion = false,
}) {
  final portraitHeader =
      alignWithStatusRegion && defaultTargetPlatform == TargetPlatform.iOS
      ? IosNavigationMetrics.of(
          context,
        ).portraitHeaderFor(ProfileWorkspace.windowSizeOf(context))
      : null;
  if (portraitHeader != null && useNativeNavigation) {
    return max(MediaQuery.paddingOf(context).top, portraitHeader.bottom) +
        (nativeLargeTitle
            ? IosNavigationMetrics.of(context).largeTitleHeight
            : 0) +
        bottomHeight;
  }
  if (portraitHeader != null) {
    return portraitHeader.top +
        _barContentHeight(context, titleStyle, titleContentHeight) +
        bottomHeight;
  }
  if (useNativeNavigation && defaultTargetPlatform == TargetPlatform.iOS) {
    return MediaQuery.paddingOf(context).top +
        _nativeCompactHeight(context, titleContentHeight) +
        (nativeLargeTitle
            ? IosNavigationMetrics.of(context).largeTitleHeight
            : 0) +
        bottomHeight;
  }
  final height = _barContentHeight(context, titleStyle, titleContentHeight);
  return _rowTop(context, height, alignWithStatusRegion) +
      height +
      bottomHeight;
}

/// A frosted-glass floating app bar designed to sit inside a [Stack].
///
/// Renders as a [Positioned] widget pinned to the top of its parent Stack.
/// Content scrolls underneath with a translucent backdrop blur effect.
class FrostedAppBar extends StatelessWidget {
  /// Widget displayed on the leading (left) side. If null and the navigator
  /// can pop, a back button is shown automatically.
  final Widget? leading;

  /// Whether to infer a back button from the current navigator.
  final bool automaticallyImplyLeading;

  /// Play a selection click when the inferred Material Back button is pressed.
  final bool hapticOnBack;

  /// Widget displayed in the center/title area.
  final Widget? title;

  /// Whether [title] is centered in the full bar rather than flowing after the
  /// leading control. Page titles should keep the default; identity-style
  /// headers can opt out.
  final bool centerTitle;

  /// Optional style merged over the default title style.
  final TextStyle? titleStyle;

  /// Scaled height needed by a custom title with multiple text lines.
  ///
  /// Pass the same value to [frostedAppBarHeight] when spacing body content.
  final double titleContentHeight;

  /// A scroll-driven large title that collapses into the centered title
  /// row, drawn over the toolbar and its bottom extension. Only used with
  /// [centerTitle].
  final FrostedCollapsingTitle? collapsingTitle;

  /// Optional content displayed below the title row in the same surface.
  final Widget? bottom;

  /// Height reserved for [bottom].
  final double bottomHeight;

  /// Use the native scroll edge without a permanent material tint.
  final bool prefersSoftTopEdge;

  /// Whether content scrolls under the whole header, [bottom] included,
  /// with no surface. Once content is under it, it fades out toward the top
  /// of the screen, so the glass controls sit over it. From iOS 26 UIKit
  /// draws that edge for native bars with a soft top edge; elsewhere Flutter
  /// draws it.
  final bool seeThrough;

  /// Widgets displayed on the trailing (right) side.
  final List<Widget> actions;

  /// Horizontal inset for the app bar's leading, title, and actions.
  final double? horizontalInset;

  /// Color applied to icons in the app bar.
  final Color? iconColor;

  /// Whether to apply the translucent blur treatment behind the app bar.
  ///
  /// The backdrop stays clear at rest. This enables the treatment when the
  /// surrounding scroll scope reports content beneath the controls.
  final bool frosted;

  /// Keeps the backdrop stable regardless of scroll state on both platforms.
  /// Conversation headers use this while their timeline and composer resize.
  final bool alwaysFrosted;

  /// Explicit UIKit title for headers whose Flutter title is a custom widget.
  final String? nativeTitle;

  /// Optional second line and action for a native channel title.
  final String? nativeSubtitle;

  /// Retention disclosure displayed by the native conversation title. It is a
  /// listenable so a countdown can tick in the header alone.
  final ValueListenable<String?>? nativeEphemeralLabel;

  /// Reactive counterpart avatar and presence badge for a native DM title.
  final IosNavigationAction? nativeTitleAvatar;

  /// Portraits floating above a DM title; empty for ordinary channel headers.
  final List<IosNavigationAction> nativeTitleAvatars;

  /// A Flutter title that manages its own portraits above the label.
  final bool stackedTitle;
  final double? nativeTitleMaxWidth;
  final Color? nativeTitlePresenceColor;

  /// Shows a refresh bar in the native iOS title capsule.
  final bool nativeTitleRefreshing;
  final VoidCallback? onNativeTitlePressed;
  final String? nativeTitleAccessibilityLabel;

  /// Whether UIKit should expand the title at the top of the page.
  final bool nativeLargeTitle;

  /// Keeps custom Home controls beside the system navigation title.
  final bool nativeLargeTitleWithActions;
  final bool alignLargeTitleWithActions;
  final bool centerLargeTitleBelowActions;
  final bool nativePaneSoftEdge;
  final bool leadingInlineTitleOnDuo;

  /// Aligns a full-width native backdrop title with the inset page content.
  final EdgeInsets nativeTitleInsets;

  /// Whether UIKit owns the title and actions. Custom Flutter layouts still
  /// use the native soft backdrop on iOS.
  final bool useNativeNavigation;

  /// Places the header beside the unfolded portrait status cluster.
  final bool alignWithStatusRegion;

  /// Duration for coordinated native header and overlapping control movement.
  final Duration nativeLayoutDuration;

  /// Native replacement for a custom leading widget.
  final IosNavigationAction? nativeLeading;

  /// Native replacements for composite Flutter actions, including menus.
  final List<IosNavigationAction>? nativeActions;

  /// Reports when native header images and layout are ready to reveal.
  final ValueChanged<bool>? onNativeReadyChanged;

  /// Keeps the native bar's view when a re-keyed page rebuilds this header.
  final GlobalKey? nativeBarKey;

  /// Uses a composable Flutter header while a backdrop covers the native view.
  final ValueListenable<bool>? nativeViewSuppressed;

  /// Projects controls into Duo's rail without a header over the content.
  final bool railOnly;

  const FrostedAppBar({
    super.key,
    this.nativeTitle,
    this.nativeSubtitle,
    this.nativeEphemeralLabel,
    this.nativeTitleAvatar,
    this.nativeTitleAvatars = const [],
    this.stackedTitle = false,
    this.nativeTitleMaxWidth,
    this.nativeTitlePresenceColor,
    this.nativeTitleRefreshing = false,
    this.onNativeTitlePressed,
    this.nativeTitleAccessibilityLabel,
    this.nativeLargeTitle = false,
    this.nativeLargeTitleWithActions = false,
    this.alignLargeTitleWithActions = false,
    this.centerLargeTitleBelowActions = false,
    this.nativePaneSoftEdge = false,
    this.leadingInlineTitleOnDuo = false,
    this.nativeTitleInsets = EdgeInsets.zero,
    this.useNativeNavigation = true,
    this.alignWithStatusRegion = false,
    this.nativeLayoutDuration = Duration.zero,
    this.nativeLeading,
    this.nativeActions,
    this.onNativeReadyChanged,
    this.nativeBarKey,
    this.nativeViewSuppressed,
    this.railOnly = false,
    this.leading,
    this.automaticallyImplyLeading = true,
    this.hapticOnBack = false,
    this.title,
    this.centerTitle = false,
    this.titleStyle,
    this.titleContentHeight = 0,
    this.collapsingTitle,
    this.bottom,
    this.bottomHeight = 0,
    this.prefersSoftTopEdge = false,
    this.seeThrough = false,
    this.actions = const [],
    this.horizontalInset,
    this.iconColor,
    this.frosted = true,
    this.alwaysFrosted = false,
  }) : assert(bottom == null || bottomHeight > 0);

  @override
  Widget build(BuildContext context) {
    final suppression = nativeViewSuppressed;
    final ephemeralLabel = nativeEphemeralLabel;
    if (defaultTargetPlatform == TargetPlatform.iOS &&
        (suppression != null || ephemeralLabel != null)) {
      return ListenableBuilder(
        listenable: Listenable.merge([suppression, ephemeralLabel]),
        builder: (context, _) {
          final suppressed = suppression?.value ?? false;
          if (suppression == null || !useNativeNavigation || railOnly) {
            return _build(context, suppressed);
          }
          // The native bar stays alive offstage under the Flutter stand-in,
          // which borrows its controls: re-creating their views when the
          // cover lifts can empty iOS's accessibility tree. This builder's
          // element, one per mounted header, keys the borrowed controls.
          return _build(
            context,
            false,
            slotOwner: context,
            standIn: suppressed
                ? _build(context, true, slotOwner: context)
                : null,
          );
        },
      );
    }
    return _build(context, false);
  }

  /// The two-panel Messages list, whose expanded title centers in its pane.
  bool _isSplitMessages(BuildContext context, FoldStrip? strip) {
    return nativeLargeTitleWithActions &&
        (nativeLargeTitle || nativeTitle == '') &&
        strip != null &&
        usesConversationPanes(
          context,
          strip: strip,
          windowSize: ProfileWorkspace.windowSizeOf(context),
        );
  }

  bool _centersExpandedTitle({
    required bool splitMessages,
    required FoldStrip? strip,
    required Rect? portraitHeader,
  }) =>
      splitMessages ||
      (centerLargeTitleBelowActions && strip == null) ||
      (nativeLargeTitleWithActions && portraitHeader != null);

  /// The native bar's size and offset at [scrollOffset]. [bottom] hangs from
  /// its end, and so does the Flutter stand-in's while a route covers the
  /// page, so [bottom] holds still through a push or a back-swipe.
  /// How far the native bar sits from its resting place while the large
  /// title is fully expanded. It eases to zero as the title collapses.
  double _expandedNativeBarTop(bool centerExpandedTitle) =>
      nativeLargeTitleWithActions && !centerExpandedTitle
      ? centerLargeTitleBelowActions
            ? Grid.quarter
            : alignLargeTitleWithActions
            ? Grid.xxs - buzzNavigationActionSize
            : Grid.xxs
      : 0.0;

  ({double extra, double barHeight, double barTop, double bottomLift})
  _nativeBarGeometry(
    BuildContext context,
    double scrollOffset, {
    required Rect? portraitHeader,
    required bool centerExpandedTitle,
  }) {
    final largeTitleHeight = IosNavigationMetrics.of(context).largeTitleHeight;
    final extra = nativeLargeTitle
        ? (largeTitleHeight - scrollOffset).clamp(0.0, largeTitleHeight)
        : 0.0;
    final barHeight = portraitHeader == null
        ? MediaQuery.paddingOf(context).top +
              _nativeCompactHeight(context, titleContentHeight) +
              extra
        : max(MediaQuery.paddingOf(context).top, portraitHeader.bottom) + extra;
    // Without a large title (iPhone landscape) both are 0; 0 / 0 is NaN.
    final barTop = extra > 0
        ? _expandedNativeBarTop(centerExpandedTitle) *
              (extra / largeTitleHeight)
        : 0.0;
    // A large title raised into the actions row takes [bottom] with it, so
    // the content below it doesn't open a gap or slide under it.
    final bottomLift = alignLargeTitleWithActions ? min(0.0, barTop) : 0.0;
    return (
      extra: extra,
      barHeight: barHeight,
      barTop: barTop,
      bottomLift: bottomLift,
    );
  }

  /// Keys [child] so it moves between the native bar and its Flutter
  /// stand-in, keeping its native views, rather than being rebuilt.
  ///
  /// [owner] identifies one mounted header, so headers sharing a suppression
  /// notifier never share keys. Without an owner (no stand-in to move into,
  /// as on Android) [child] stays unkeyed.
  Widget _slot(Object? owner, String slot, Widget child) {
    if (owner == null) return child;
    return KeyedSubtree(key: _SlotKey(slot, owner), child: child);
  }

  Widget _build(
    BuildContext context,
    bool nativeSuppressed, {
    Widget? standIn,
    Object? slotOwner,
  }) {
    final controlsInStandIn = standIn != null;
    final horizontalInset =
        this.horizontalInset ??
        (Theme.of(context).platform == TargetPlatform.android
            ? Grid.gutter
            : Grid.xxs);
    final railInsets = duoContentInsetsOf(context);
    if (useNativeNavigation &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        !nativeSuppressed) {
      if (ConversationPaneScope.isReplacedBaseRouteOf(context)) {
        return standIn ?? const SizedBox.shrink();
      }
      final toolbarScope = DuoToolbarScope.maybeOf(context);
      final strip = toolbarScope == null
          ? FoldGeometry.of(context).strip
          : toolbarScope.strip;
      final leadingAction = nativeLeading ?? _nativeAction(leading);
      final onBack =
          automaticallyImplyLeading &&
              leading == null &&
              Navigator.canPop(context)
          ? () {
              Navigator.of(context).maybePop();
            }
          : null;
      final trailingActions =
          nativeActions ??
          actions.map(_nativeAction).whereType<IosNavigationAction>().toList();
      final stripActions = <IosNavigationAction>[
        if (leadingAction != null && !leadingAction.keepInHeaderOnDuo)
          leadingAction
        else if (leadingAction == null && onBack != null)
          IosNavigationAction(
            label: 'Back',
            symbol: 'chevron.backward',
            onPressed: onBack,
          ),
        ...trailingActions.where((action) => !action.keepInHeaderOnDuo),
      ];
      final toolbarActive =
          (toolbarScope?.active ?? true) &&
          ((ModalRoute.isCurrentOf(context) ?? true) ||
              BottomUpPageRoute.hasRetainedControls(ModalRoute.of(context)));
      if (railOnly && strip != null) {
        return Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: DuoToolbarPortal(
            strip: strip,
            active: toolbarActive,
            actions: stripActions,
            child: NavigationBackdrop(
              child: SizedBox(height: MediaQuery.paddingOf(context).top),
            ),
          ),
        );
      }
      final offset = IosNavigationScrollScope.maybeOf(context);
      // The bar reads the scroll offset itself, so scrolling rebuilds only
      // the frame around it, not its native payload.
      final portraitHeader = alignWithStatusRegion
          ? IosNavigationMetrics.of(
              context,
            ).portraitHeaderFor(ProfileWorkspace.windowSizeOf(context))
          : null;
      final portraitTitleRow = nativeLargeTitleWithActions
          ? portraitHeader
          : null;
      final splitMessages = _isSplitMessages(context, strip);
      final insetNativeBar =
          nativeLargeTitleWithActions &&
          portraitTitleRow == null &&
          !(strip != null && isCompactDuoWindow(context));
      final centerExpandedTitle = _centersExpandedTitle(
        splitMessages: splitMessages,
        strip: strip,
        portraitHeader: portraitHeader,
      );
      var actionsTop =
          MediaQuery.paddingOf(context).top +
          (_barContentHeight(context, titleStyle, titleContentHeight) - 44) / 2;
      if (nativeLargeTitleWithActions && strip != null) {
        final camera = duoCoverCameraCenterY(context);
        if (camera != null) actionsTop = camera - buzzNavigationActionSize / 2;
      }
      if (splitMessages) {
        // Match the gap from the portrait controls to the large-title area.
        actionsTop =
            MediaQuery.paddingOf(context).top +
            _nativeCompactHeight(context, titleContentHeight) -
            buzzNavigationActionSize -
            Grid.twelve;
      }
      if (portraitHeader != null) actionsTop = portraitHeader.center.dy - 22;
      final softTopEdge =
          prefersSoftTopEdge ||
          nativeLargeTitleWithActions ||
          (nativePaneSoftEdge && strip != null);
      final nativeBar = IosNavigationBar(
        externalExpandedTitle: centerExpandedTitle,
        key: nativeBarKey ?? ConversationPaneScope.nativeHeaderKeyOf(context),
        centerTitleInPane:
            (portraitTitleRow != null || strip != null) && !nativeLargeTitle,
        titleInsets: portraitTitleRow != null
            ? EdgeInsets.only(
                left: portraitTitleRow.left + nativeTitleInsets.left,
                right:
                    max(
                      0,
                      MediaQuery.sizeOf(context).width - portraitTitleRow.right,
                    ) +
                    nativeTitleInsets.right,
              )
            : nativeTitleInsets == EdgeInsets.zero
            ? railInsets
            : nativeTitleInsets,
        alignCollapsedTitleToLeading:
            portraitTitleRow == null &&
            strip != null &&
            (leadingInlineTitleOnDuo ||
                (nativeLargeTitle &&
                    (!nativeLargeTitleWithActions ||
                        alignLargeTitleWithActions))),
        prefersSoftTopEdge: softTopEdge,
        leadingTitleRowTop: nativeLargeTitleWithActions ? actionsTop : null,
        // The compact title cancels the bar's shift so it fades in place.
        leadingTitleRowLift: _expandedNativeBarTop(centerExpandedTitle),
        // Flutter draws the leading button and the actions in the title row,
        // so keep a scaled compact title clear of both groups. Each clearance
        // ends at its group's outer edge, measured from the actions as they
        // are drawn (joined pills included); the native bar adds the same gap
        // past either side.
        compactTitleClearance:
            nativeLargeTitleWithActions && portraitTitleRow == null
            ? horizontalInset + iosNavigationActionsExtent(actions)
            : null,
        compactTitleLeadingClearance:
            nativeLargeTitleWithActions && portraitTitleRow == null
            ? horizontalInset + (leading == null ? 0 : buzzNavigationActionSize)
            : null,
        leadingTitleTopPadding: strip == null ? 0 : 24,
        horizontalControls:
            strip != null &&
            ((leadingAction?.keepInHeaderOnDuo ?? false) ||
                trailingActions.any((action) => action.keepInHeaderOnDuo)),
        onReadyChanged: onNativeReadyChanged,
        title: nativeTitle ?? (title is Text ? (title as Text).data ?? '' : ''),
        subtitle: nativeSubtitle,
        ephemeralLabel: nativeEphemeralLabel?.value,
        titleAvatar: nativeTitleAvatar,
        titleAvatars: nativeTitleAvatars,
        coverPortrait: nativeTitleAvatars.isNotEmpty && isIosDuoCover(context),
        titleMaxWidth: nativeTitleMaxWidth,
        titlePresenceColor: nativeTitlePresenceColor,
        titleRefreshing: nativeTitleRefreshing,
        onTitlePressed: onNativeTitlePressed,
        titleAccessibilityLabel: nativeTitleAccessibilityLabel,
        largeTitle: nativeLargeTitle,
        alwaysFrosted: alwaysFrosted || strip != null,
        foregroundColor: iconColor,
        leading: portraitTitleRow != null && leading != null
            ? null
            : strip == null || (leadingAction?.keepInHeaderOnDuo ?? false)
            ? leadingAction
            : null,
        onBack: strip == null ? onBack : null,
        actions: strip == null
            ? trailingActions
            : trailingActions
                  .where((action) => action.keepInHeaderOnDuo)
                  .toList(),
      );
      Widget buildNative(double scrollOffset) {
        // Scrolling tracks the finger directly; only the search focus change
        // uses the coordinated layout transition.
        final layoutDuration = nativeLargeTitle && scrollOffset > 0
            ? Duration.zero
            : nativeLayoutDuration;
        final largeTitleHeight = IosNavigationMetrics.of(
          context,
        ).largeTitleHeight;
        final (
          :extra,
          :barHeight,
          barTop: nativeBarTop,
          :bottomLift,
        ) = _nativeBarGeometry(
          context,
          scrollOffset,
          portraitHeader: portraitHeader,
          centerExpandedTitle: centerExpandedTitle,
        );
        return AnimatedPositioned(
          duration: layoutDuration,
          curve: Curves.easeInOutCubic,
          top: 0,
          left: 0,
          right: 0,
          height: barHeight + bottomLift + bottomHeight,
          child: DuoToolbarPortal(
            strip: strip,
            active: toolbarActive && !controlsInStandIn,
            actions: stripActions,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // Once content scrolls under, it fades out toward the top of
                // the screen across the whole header, as on Android. From
                // iOS 26 UIKit draws a soft scroll edge for these bars, so
                // Flutter leaves it to UIKit. The slot stays fixed so the
                // native bar above is never rebuilt.
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: barHeight + bottomLift + bottomHeight,
                  // Fade the edge in over the first stretch of scroll so it
                  // never pops on or off at the top.
                  child:
                      seeThrough &&
                          scrollOffset > 0 &&
                          !controlsInStandIn &&
                          !(softTopEdge &&
                              IosNavigationMetrics.of(context).systemScrollEdge)
                      ? IgnorePointer(
                          child: Opacity(
                            opacity: (scrollOffset / Grid.xs).clamp(0.0, 1.0),
                            child: NavigationBackdrop(
                              fade: true,
                              fadeFrom: barHeight + bottomLift,
                              suppressNativeView: true,
                              child: const SizedBox.expand(),
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                Positioned(
                  top: nativeBarTop,
                  left: insetNativeBar ? railInsets.left : 0,
                  right: insetNativeBar ? railInsets.right : 0,
                  height: barHeight,
                  child: Offstage(
                    offstage: controlsInStandIn,
                    child: nativeBar,
                  ),
                ),
                if (centerExpandedTitle && extra > 0 && !controlsInStandIn)
                  Positioned(
                    left: Grid.xs + (splitMessages ? railInsets.left : 0),
                    right: Grid.xs + (splitMessages ? railInsets.right : 0),
                    top: actionsTop + buzzNavigationActionSize,
                    // Centered in the title's own space, above [bottom].
                    bottom: bottomHeight,
                    child: IgnorePointer(
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Opacity(
                          opacity: (extra / (largeTitleHeight * .65)).clamp(
                            0.0,
                            1.0,
                          ),
                          child: _pageHeading(
                            child: Text(
                              nativeTitle ?? '',
                              key: const ValueKey('expanded-navigation-title'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: CupertinoTheme.of(context)
                                  .textTheme
                                  .navLargeTitleTextStyle
                                  .copyWith(
                                    color:
                                        iconColor ?? context.colors.onSurface,
                                    leadingDistribution:
                                        TextLeadingDistribution.even,
                                  ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (nativeLargeTitleWithActions &&
                    leading != null &&
                    !controlsInStandIn)
                  PositionedDirectional(
                    top: actionsTop,
                    start: horizontalInset + railInsets.left,
                    height: 44,
                    child: _slot(slotOwner, 'leading', leading!),
                  ),
                if (nativeLargeTitleWithActions && !controlsInStandIn)
                  PositionedDirectional(
                    top: actionsTop,
                    end:
                        horizontalInset +
                        (portraitHeader == null
                            ? railInsets.right
                            : max(
                                0.0,
                                MediaQuery.sizeOf(context).width -
                                    portraitHeader.right,
                              )),
                    height: 44,
                    child: _slot(
                      slotOwner,
                      'actions',
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: joinNavigationButtons(actions),
                      ),
                    ),
                  ),
                if (bottom != null && !controlsInStandIn)
                  AnimatedPositioned(
                    duration: layoutDuration,
                    curve: Curves.easeInOutCubic,
                    top: barHeight + bottomLift,
                    left: 0,
                    right: 0,
                    height: bottomHeight,
                    child: Padding(
                      padding: railInsets,
                      child: bottom is SizedBox
                          ? _slot(slotOwner, 'bottom', bottom!)
                          : ColoredBox(
                              // See-through, it still catches taps beside the
                              // chips, as Android's bar does.
                              color: seeThrough
                                  ? Colors.transparent
                                  : context.colors.surface,
                              child: _slot(slotOwner, 'bottom', bottom!),
                            ),
                    ),
                  ),
                ?standIn,
              ],
            ),
          ),
        );
      }

      return offset == null
          ? buildNative(0)
          : ValueListenableBuilder<double>(
              valueListenable: offset,
              builder: (context, value, child) => buildNative(value),
            );
    }
    // While a route covers the page, Flutter stands in for the native bar,
    // so it follows the scroll offset the native bar would.
    final offset = nativeSuppressed && useNativeNavigation
        ? IosNavigationScrollScope.maybeOf(context)
        : null;
    if (offset == null) {
      return _buildFlutter(
        context,
        nativeSuppressed: nativeSuppressed,
        slotOwner: slotOwner,
        horizontalInset: horizontalInset,
        railInsets: railInsets,
      );
    }
    return ValueListenableBuilder<double>(
      valueListenable: offset,
      builder: (context, scrollOffset, _) => _buildFlutter(
        context,
        nativeSuppressed: nativeSuppressed,
        slotOwner: slotOwner,
        horizontalInset: horizontalInset,
        railInsets: railInsets,
        scrollOffset: scrollOffset,
      ),
    );
  }

  Widget _buildFlutter(
    BuildContext context, {
    required bool nativeSuppressed,
    required Object? slotOwner,
    required double horizontalInset,
    required EdgeInsets railInsets,
    double scrollOffset = 0,
  }) {
    final portraitHeader =
        alignWithStatusRegion && defaultTargetPlatform == TargetPlatform.iOS
        ? IosNavigationMetrics.of(
            context,
          ).portraitHeaderFor(ProfileWorkspace.windowSizeOf(context))
        : null;
    final scrollUnder = FrostedScrollUnderScope.maybeOf(context);
    final isScrolledUnder =
        alwaysFrosted || (scrollUnder?.isScrolledUnder ?? false);
    final paintsFrost = frosted && isScrolledUnder;
    final canPop = Navigator.canPop(context);
    final effectiveTitleStyle = _effectiveTitleStyle(context, titleStyle);
    final barContentHeight =
        portraitHeader != null &&
            title == null &&
            collapsingTitle == null &&
            !useNativeNavigation
        ? portraitHeader.height
        : _barContentHeight(context, titleStyle, titleContentHeight);
    final topPadding =
        portraitHeader?.top ??
        _rowTop(
          context,
          barContentHeight,
          alignWithStatusRegion && !useNativeNavigation,
        );
    // Standing in for the native bar, [bottom] stays where the native bar
    // put it, so it doesn't jump while a route covers the page.
    final double bottomTop;
    if (nativeSuppressed && useNativeNavigation) {
      final toolbarScope = DuoToolbarScope.maybeOf(context);
      final strip = toolbarScope == null
          ? FoldGeometry.of(context).strip
          : toolbarScope.strip;
      final native = _nativeBarGeometry(
        context,
        scrollOffset,
        portraitHeader: portraitHeader,
        centerExpandedTitle: _centersExpandedTitle(
          splitMessages: _isSplitMessages(context, strip),
          strip: strip,
          portraitHeader: portraitHeader,
        ),
      );
      bottomTop = native.barHeight + native.bottomLift - topPadding;
    } else {
      bottomTop = barContentHeight;
    }
    final usesAutomaticIosGlassBackButton =
        !nativeSuppressed &&
        leading == null &&
        automaticallyImplyLeading &&
        canPop &&
        Theme.of(context).platform == TargetPlatform.iOS;
    final effectiveIconColor = iconColor ?? context.colors.primary;

    final effectiveLeading =
        (leading == null ? null : _slot(slotOwner, 'leading', leading!)) ??
        (automaticallyImplyLeading && canPop
            ? usesAutomaticIosGlassBackButton
                  ? IosGlassNavigationButton(
                      icon: IosGlassNavigationIcon.back,
                      semanticLabel: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                      width: iosGlassChannelHeaderLeadingWidth,
                      buttonCenterX: iosGlassChannelHeaderButtonCenterX,
                      foregroundColor: effectiveIconColor,
                    )
                  : SizedBox(
                      width: 48,
                      height: 48,
                      child: IconButton(
                        onPressed: () {
                          if (hapticOnBack) {
                            unawaited(HapticFeedback.selectionClick());
                          }
                          Navigator.of(context).pop();
                        },
                        color: defaultTargetPlatform == TargetPlatform.android
                            ? context.colors.onSurface
                            : effectiveIconColor,
                        style: defaultTargetPlatform == TargetPlatform.android
                            ? androidNavigationButtonStyle(context)
                            : null,
                        icon: const Icon(BuzzIcons.chevronLeft),
                        tooltip: 'Back',
                      ),
                    )
            : null);

    final rowEndInset =
        horizontalInset +
        (portraitHeader == null
            ? 0
            : max(
                0.0,
                MediaQuery.sizeOf(context).width - portraitHeader.right,
              ));
    final hasPortraits = stackedTitle || nativeTitleAvatars.isNotEmpty;
    final row = SizedBox(
      height: barContentHeight,
      child: Padding(
        padding: EdgeInsets.only(left: horizontalInset, right: rowEndInset),
        child: IconTheme.merge(
          data: IconThemeData(color: effectiveIconColor),
          child: _CenteredNavigationLayout(
            centerOffset:
                portraitHeader != null &&
                    centerTitle &&
                    (effectiveLeading == null || actions.isEmpty)
                ? (MediaQuery.sizeOf(context).width - portraitHeader.right) / 2
                : 0,
            leading: effectiveLeading,
            topAlignedActions: hasPortraits,
            title: title == null
                ? null
                : _pageHeading(
                    child: DefaultTextStyle.merge(
                      style: effectiveTitleStyle,
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      textAlign: centerTitle
                          ? TextAlign.center
                          : TextAlign.start,
                      child: centerTitle
                          ? title!
                          : Padding(
                              padding: EdgeInsets.only(
                                left: effectiveLeading != null
                                    ? usesAutomaticIosGlassBackButton
                                          ? iosGlassChannelHeaderTitleSpacing
                                          : defaultTargetPlatform ==
                                                    TargetPlatform.android &&
                                                hasPortraits
                                          ? 16
                                          : 0
                                    : horizontalInset < Grid.gutter
                                    ? Grid.gutter - horizontalInset
                                    : 0,
                                right:
                                    actions.isEmpty &&
                                        horizontalInset < Grid.gutter
                                    ? Grid.gutter - horizontalInset
                                    : 0,
                              ),
                              child: title!,
                            ),
                    ),
                  ),
            actions: actions.isEmpty
                ? null
                : _slot(
                    slotOwner,
                    'actions',
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: joinNavigationButtons(actions),
                    ),
                  ),
            centered: centerTitle,
            // Text is sized to its content, so filling its room means it's
            // too long, and it keeps the extra room rather than being cut
            // shorter.
            titleIsText: title is Text || title is RichText,
            rowStart: horizontalInset,
            rowEndInset: rowEndInset,
            collapsingTitle: collapsingTitle,
          ),
        ),
      ),
    );
    final titleRow = _titleRowSemantics(
      row,
      title == null && collapsingTitle == null ? nativeTitle : null,
    );
    final contentBody = bottomHeight > 0
        ? SizedBox(
            height: max(barContentHeight, bottomTop) + bottomHeight,
            child: Stack(
              children: [
                Positioned(top: 0, left: 0, right: 0, child: titleRow),
                if (bottom != null)
                  Positioned(
                    top: bottomTop,
                    left: 0,
                    right: 0,
                    height: bottomHeight,
                    child: _slot(slotOwner, 'bottom', bottom!),
                  ),
              ],
            ),
          )
        : titleRow;

    final content = DirectionalTransitionMotion(
      transformKey: const ValueKey(
        'frosted-app-bar-content-transition-transform',
      ),
      opacityKey: const ValueKey('frosted-app-bar-content-transition-opacity'),
      child: defaultTargetPlatform == TargetPlatform.android
          ? IconButtonTheme(
              data: IconButtonThemeData(
                style: androidNavigationButtonStyle(context),
              ),
              child: contentBody,
            )
          : contentBody,
    );

    final background = Container(
      key: const ValueKey('frosted-app-bar-background'),
      padding: railInsets.copyWith(top: topPadding),
      decoration: const BoxDecoration(),
      child: content,
    );

    if (defaultTargetPlatform == TargetPlatform.android && hasPortraits) {
      return Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: Stack(
          children: [
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: topPadding + barContentHeight + bottomHeight,
              child: IgnorePointer(
                child: NavigationBackdrop(
                  active: paintsFrost,
                  child: const SizedBox.expand(),
                ),
              ),
            ),
            background,
          ],
        ),
      );
    }

    final child = NavigationBackdrop(
      active: paintsFrost,
      fade: seeThrough,
      prefersSoftTopEdge: prefersSoftTopEdge,
      fadeFrom: topPadding + bottomTop,
      suppressNativeView: nativeSuppressed,
      // Without a native bar, the edge's view is the one to keep.
      nativeBarKey: useNativeNavigation ? null : nativeBarKey,
      child: background,
    );

    return Positioned(top: 0, left: 0, right: 0, child: child);
  }
}
