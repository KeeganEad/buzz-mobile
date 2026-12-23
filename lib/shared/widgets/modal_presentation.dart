import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show Drag;
import 'package:duo_kit/duo_kit.dart';
import 'package:flutter/material.dart';

import '../theme/theme.dart';
import '../theme/buzz_icons.dart';
import 'buzz_sheet_close_button.dart';
import 'buzz_sheet_header.dart';
import 'native_profile_sheet.dart';
import 'profile_workspace.dart';
import 'ios_composition_layer.dart';
import 'duo_toolbar.dart';
import 'ios_navigation_bar.dart';
import 'buzz_titled_sheet_layout.dart';
import 'concentric_sheet_surface.dart';

/// Shared motion for occasional modal UI.
///
/// The strong ease-out makes entrances respond immediately, while the shorter
/// exit keeps dismissals from feeling sluggish.
const buzzModalAnimationStyle = AnimationStyle(
  curve: Cubic(0.23, 1, 0.32, 1),
  duration: Duration(milliseconds: 280),
  reverseCurve: Cubic(0.77, 0, 0.175, 1),
  reverseDuration: Duration(milliseconds: 220),
);

typedef SheetConfirmation<T> = ({
  String label,
  T result,
  Listenable changes,
  bool Function() visible,
});

/// Shows a bottom sheet with Buzz's shared motion and sheet chrome.
///
/// Sheets include the shared close control by default. On iOS, the surface
/// uses native concentric corners when available and paints a requested drag
/// handle inside the shared header so its spacing is consistent on every
/// platform.
/// Set [useDuoFullWidth] to false for a bounded sheet with local controls
/// in the nearest navigator (unless [useRootNavigator] is explicitly true).
/// Set [padHorizontal] to false when the content paints behind the Duo rail
/// and reserves its own horizontal safe area.
/// Set [padBottom] to false when the content owns its bottom edge spacing.
Future<T?> showBuzzModalBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  String? title,
  Color? backgroundColor,
  String? barrierLabel,
  double? elevation,
  ShapeBorder? shape,
  Clip? clipBehavior,
  BoxConstraints? constraints,
  Color? barrierColor,
  bool nativeIosBarrier = false,
  bool detentCorners = false,
  bool nativeDuoProfile = false,
  ({Rect rect, GlobalKey key, String? imageUrl})? avatarOrigin,
  bool initiallyExpanded = false,
  bool useMediumDetent = false,
  bool isScrollControlled = false,
  double scrollControlDisabledMaxHeightRatio = 9.0 / 16.0,
  bool useRootNavigator = false,
  bool useDuoFullWidth = true,
  bool isDismissible = true,
  bool enableDrag = true,
  bool? showDragHandle,
  SheetConfirmation<T>? confirmation,
  bool showCloseButton = true,
  bool showRailCloseButton = false,
  bool useSafeArea = false,
  bool padBottom = true,
  bool padHorizontal = true,
  RouteSettings? routeSettings,
  AnimationController? transitionAnimationController,
  Offset? anchorPoint,
  AnimationStyle? sheetAnimationStyle,
  bool? requestFocus,
}) {
  final isIos = defaultTargetPlatform == TargetPlatform.iOS;
  final localProfile = ProfileWorkspace.inViewport(context);
  final initialStrip = !localProfile && useDuoFullWidth
      ? DuoToolbarScope.maybeOf(context)?.strip ??
            FoldGeometry.of(context).strip
      : null;
  final startsFullWidth = initialStrip != null;
  final theme = Theme.of(context);
  // Explicitly colored sheets (for example the dark Huddle drawer) own their
  // complete surface treatment. Standard utility sheets use the quieter page
  // canvas and promote their controls onto the base app surface.
  final sheetTheme = backgroundColor == null
      ? utilitySheetThemeData(theme)
      : theme;
  final surfaceColor =
      backgroundColor ??
      sheetTheme.bottomSheetTheme.modalBackgroundColor ??
      sheetTheme.bottomSheetTheme.backgroundColor ??
      sheetTheme.colorScheme.surface;
  final reduceMotion = MediaQuery.disableAnimationsOf(context);

  Widget buildSheet(BuildContext sheetContext) {
    // Read the current window on every posture change. Keeping these values
    // outside the builder leaves Close owned by a rail that may disappear.
    final strip = localProfile
        ? null
        : DuoToolbarScope.maybeOf(sheetContext)?.strip ??
              FoldGeometry.of(sheetContext).strip;
    final fullWidth = strip != null && useDuoFullWidth;
    final confirm = confirmation == null || !confirmation.visible()
        ? null
        : IosNavigationAction(
            label: confirmation.label,
            symbol: 'checkmark',
            onPressed: () =>
                Navigator.of(sheetContext).pop(confirmation.result),
          );
    final currentTheme = detentCorners ? Theme.of(sheetContext) : sheetTheme;
    final currentSurface = detentCorners
        ? utilitySurfaceThemeData(currentTheme).scaffoldBackgroundColor
        : surfaceColor;
    final surface = _SheetLocalSafeArea(
      localize: strip != null && !fullWidth,
      child: DuoToolbarScope(
        strip: strip,
        active: true,
        child: DuoToolbarPortal(
          strip: isIos && fullWidth ? strip : null,
          active: ModalRoute.isCurrentOf(sheetContext) ?? true,
          actions: [
            if (showCloseButton || showRailCloseButton)
              IosNavigationAction(
                label: 'Close ${title ?? 'sheet'}',
                symbol: 'xmark',
                onPressed: () => Navigator.of(sheetContext).pop(),
              ),
            ?confirm,
          ],
          child: DuoSheetCloseScope(
            inRail:
                isIos && fullWidth && (showCloseButton || showRailCloseButton),
            child: Theme(
              data: currentTheme,
              child: Builder(
                builder: (themedContext) => ConcentricSheetSurface(
                  enabled: isIos,
                  detentCorners: detentCorners,
                  padding: fullWidth
                      ? EdgeInsets.zero
                      : const EdgeInsets.only(
                          left: Grid.xxs,
                          right: Grid.xxs,
                          bottom: Grid.xxs,
                        ),
                  color: currentSurface,
                  child: SafeArea(
                    top: false,
                    bottom: false,
                    // The cover rail survives even when an ancestor has
                    // consumed MediaQuery.padding. SafeArea takes the larger
                    // inset, so an intact rail is never counted twice.
                    minimum:
                        fullWidth &&
                            padHorizontal &&
                            isCompactDuoWindow(sheetContext)
                        ? EdgeInsets.only(
                            left: strip.side == FoldStripSide.left
                                ? strip.width
                                : 0,
                            right: strip.side == FoldStripSide.right
                                ? strip.width
                                : 0,
                          )
                        : EdgeInsets.zero,
                    left: (fullWidth || localProfile) && padHorizontal,
                    right: (fullWidth || localProfile) && padHorizontal,
                    child: _SheetContent(
                      title: title,
                      hasConfirmation:
                          confirmation != null && !(isIos && fullWidth),
                      confirm: isIos && fullWidth ? null : confirm,
                      showCloseButton: showCloseButton,
                      showDragHandle: showDragHandle == true,
                      surfaceColor: currentSurface,
                      // Keep the entire scroll viewport above gesture navigation. The
                      // inner builder sees a consumed bottom inset, so sheet-local safe
                      // areas and scroll padding do not reserve that system inset twice.
                      child: SafeArea(
                        top: false,
                        left: false,
                        right: false,
                        bottom: padBottom,
                        child: Padding(
                          padding: EdgeInsets.only(
                            bottom: padBottom ? Grid.half : 0,
                          ),
                          child: Builder(builder: builder),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final content = useMediumDetent ? _MediumSheet(child: surface) : surface;
    if (!isIos || !useDuoFullWidth) return content;
    // The route cannot change useSafeArea after presentation. Apply it here
    // so rail-owned sheets can use the full window after unfolding.
    final media = MediaQuery.of(sheetContext);
    final window = MediaQueryData.fromView(View.of(sheetContext));
    return MediaQuery(
      data: media.copyWith(
        padding: media.padding.copyWith(
          top: useSafeArea && !fullWidth
              ? window.padding.top
              : media.padding.top,
        ),
      ),
      child: SafeArea(
        top: useSafeArea && !fullWidth,
        left: useSafeArea && !fullWidth,
        right: useSafeArea && !fullWidth,
        bottom: false,
        child: Align(
          alignment: Alignment.bottomCenter,
          widthFactor: 1,
          heightFactor: 1,
          child: ConstrainedBox(
            constraints:
                constraints ??
                (fullWidth
                    ? const BoxConstraints(maxWidth: double.infinity)
                    : sheetTheme.bottomSheetTheme.constraints ??
                          BoxConstraints(
                            maxWidth: sheetTheme.useMaterial3
                                ? 640
                                : double.infinity,
                          )),
            child: content,
          ),
        ),
      ),
    );
  }

  Widget sheetBuilder(BuildContext context) => confirmation == null
      ? buildSheet(context)
      : ListenableBuilder(
          listenable: confirmation.changes,
          builder: (context, _) => buildSheet(context),
        );

  Future<T?> flutterSheet() {
    if (isIos && nativeIosBarrier) {
      final navigator = Navigator.of(context, rootNavigator: !localProfile);
      final localizations = MaterialLocalizations.of(context);
      return navigator.push(
        _NativeBarrierSheetRoute<T>(
          builder: sheetBuilder,
          capturedThemes: InheritedTheme.capture(
            from: context,
            to: navigator.context,
          ),
          isScrollControlled: isScrollControlled,
          isDismissible: isDismissible,
          enableDrag: enableDrag,
          barrierLabel: barrierLabel ?? localizations.scrimLabel,
          barrierOnTapHint: localizations.scrimOnTapHint(
            localizations.bottomSheetLabel,
          ),
          scrimColor:
              barrierColor ??
              theme.bottomSheetTheme.modalBarrierColor ??
              Colors.black54,
          sheetAnimationStyle: reduceMotion
              ? AnimationStyle.noAnimation
              : (sheetAnimationStyle ?? buzzModalAnimationStyle),
        ),
      );
    }
    return showModalBottomSheet<T>(
      context: context,
      builder: sheetBuilder,
      backgroundColor: isIos || title != null
          ? Colors.transparent
          : surfaceColor,
      barrierLabel: barrierLabel,
      elevation: elevation,
      shape: shape,
      clipBehavior: isIos ? Clip.none : clipBehavior,
      // The route must permit expansion; the builder owns the live width cap.
      constraints: isIos && useDuoFullWidth
          ? const BoxConstraints(maxWidth: double.infinity)
          : constraints,
      barrierColor: barrierColor,
      isScrollControlled: isScrollControlled,
      scrollControlDisabledMaxHeightRatio: scrollControlDisabledMaxHeightRatio,
      useRootNavigator:
          !localProfile &&
          ((isIos && useDuoFullWidth) || startsFullWidth || useRootNavigator),
      isDismissible: isDismissible,
      enableDrag: enableDrag,
      // The shared header owns the handle so Android does not reserve a second
      // handle band above the title row and iOS keeps it inside its native inset.
      showDragHandle: false,
      useSafeArea: isIos && useDuoFullWidth ? false : useSafeArea,
      routeSettings: routeSettings,
      transitionAnimationController: transitionAnimationController,
      anchorPoint: anchorPoint,
      sheetAnimationStyle: reduceMotion
          ? AnimationStyle.noAnimation
          : (sheetAnimationStyle ?? buzzModalAnimationStyle),
      requestFocus: requestFocus,
    );
  }

  if (isIos && detentCorners && (!startsFullWidth || nativeDuoProfile)) {
    final view = View.of(context);
    final window = view.physicalSize / view.devicePixelRatio;
    // In portrait the inner display's status cluster moves above the sheet.
    final portraitCluster =
        window.height > window.width &&
        view.viewPadding.top / view.devicePixelRatio > 50;
    final centered =
        nativeDuoProfile &&
        window.shortestSide >= 600 &&
        (startsFullWidth || portraitCluster);
    return showNativeProfileSheet<T>(
      avatarOrigin: centered ? null : avatarOrigin,
      allowRailClose:
          nativeDuoProfile &&
          showRailCloseButton &&
          (startsFullWidth || centered),
      initiallyInRail: startsFullWidth && !centered,
      context: context,
      builder: builder,
      centered: centered,
      initiallyExpanded: centered || initiallyExpanded,
      fallback: flutterSheet,
    );
  }
  final parentProfile = NativeProfileSheet.maybeOf(context);
  if (isIos && parentProfile != null && !parentProfile.expanded) {
    final origin = ModalRoute.of(context);
    return parentProfile.expand().then((_) {
      if (!context.mounted || origin?.isCurrent != true) {
        return Future<T?>.value();
      }
      return flutterSheet();
    });
  }
  return flutterSheet();
}

/// Match the native two-thirds detent. Dragging past it to the minimum
/// dismisses the route. The list consumes upward drags once fully expanded.
class _MediumSheet extends StatelessWidget {
  const _MediumSheet({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: .67,
      minChildSize: .34,
      snap: true,
      snapSizes: const [.67],
      builder: (context, scroll) {
        // Forward drags outside the list (including the grabber) to the
        // same scroll position so both surfaces snap to the same heights.
        Drag? drag;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onVerticalDragStart: (details) {
            drag = scroll.position.drag(details, () => drag = null);
          },
          onVerticalDragUpdate: (details) => drag?.update(details),
          onVerticalDragEnd: (details) => drag?.end(details),
          onVerticalDragCancel: () => drag?.cancel(),
          child: PrimaryScrollController(controller: scroll, child: child),
        );
      },
    );
  }
}

/// Paint the section sheet's dimming in the barrier entry, above Home's
/// retained UIKit controls and below the sheet's own controls.
class _NativeBarrierSheetRoute<T> extends ModalBottomSheetRoute<T> {
  _NativeBarrierSheetRoute({
    required super.builder,
    required super.capturedThemes,
    required super.isScrollControlled,
    required super.isDismissible,
    required super.enableDrag,
    required super.barrierLabel,
    required super.barrierOnTapHint,
    required super.sheetAnimationStyle,
    required this.scrimColor,
  }) : super(
         modalBarrierColor: Colors.transparent,
         backgroundColor: Colors.transparent,
         showDragHandle: false,
         constraints: const BoxConstraints(maxWidth: double.infinity),
       );

  final Color scrimColor;

  @override
  Widget buildModalBarrier() => Stack(
    fit: StackFit.expand,
    children: [
      IgnorePointer(
        child: FadeTransition(
          opacity: animation!.drive(CurveTween(curve: barrierCurve)),
          child: IosCompositionLayer(
            color: scrimColor,
            child: const SizedBox(),
          ),
        ),
      ),
      super.buildModalBarrier(),
    ],
  );
}

/// Window insets only apply where they intersect a centered sheet's bounds.
class _SheetLocalSafeArea extends StatelessWidget {
  const _SheetLocalSafeArea({required this.localize, required this.child});

  final bool localize;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!localize) return child;
    return LayoutBuilder(
      builder: (context, constraints) {
        final media = MediaQuery.of(context);
        final margin = (media.size.width - constraints.maxWidth) / 2;
        EdgeInsets localInsets(EdgeInsets insets) => insets.copyWith(
          left: (insets.left - margin).clamp(0.0, double.infinity),
          right: (insets.right - margin).clamp(0.0, double.infinity),
        );
        return DuoToolbarScope(
          strip: null,
          active: true,
          child: MediaQuery(
            data: media.copyWith(
              padding: localInsets(media.padding),
              viewPadding: localInsets(media.viewPadding),
            ),
            child: child,
          ),
        );
      },
    );
  }
}

class _SheetContent extends StatelessWidget {
  const _SheetContent({
    required this.child,
    required this.title,
    required this.hasConfirmation,
    required this.confirm,
    required this.showCloseButton,
    required this.showDragHandle,
    required this.surfaceColor,
  });

  final Widget child;
  final String? title;
  final bool hasConfirmation;
  final IosNavigationAction? confirm;
  final bool showCloseButton;
  final bool showDragHandle;
  final Color surfaceColor;

  @override
  Widget build(BuildContext context) {
    if (title == null || !showCloseButton) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showCloseButton)
            BuzzSheetHeader(title: title, showDragHandle: showDragHandle)
          else if (showDragHandle)
            const Padding(
              padding: EdgeInsets.only(top: Grid.xxs, bottom: Grid.xs),
              child: _StandaloneSheetDragHandle(),
            ),
          Flexible(child: child),
        ],
      );
    }

    return BuzzTitledSheetLayout(
      title: title!,
      leading: hasConfirmation ? const BuzzSheetCloseButton() : null,
      trailing: !hasConfirmation
          ? null
          : confirm == null
          ? const SizedBox.shrink()
          : IconButton.filled(
              style: IconButton.styleFrom(
                backgroundColor: context.colors.primary,
                foregroundColor: context.colors.onPrimary,
              ),
              tooltip: confirm!.label,
              onPressed: confirm!.onPressed,
              icon: const Icon(BuzzIcons.check),
            ),
      showDragHandle: showDragHandle,
      surfaceColor: surfaceColor,
      child: child,
    );
  }
}

class _StandaloneSheetDragHandle extends StatelessWidget {
  const _StandaloneSheetDragHandle();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      container: true,
      button: true,
      onTap: () => Navigator.of(context).pop(),
      child: Container(
        key: const ValueKey('buzz-sheet-drag-handle'),
        width: 32,
        height: 4,
        decoration: BoxDecoration(
          color: context.colors.onSurfaceVariant.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(Radii.full),
        ),
      ),
    );
  }
}

/// Shows a dialog with Buzz's shared motion, respecting reduced-motion settings.
Future<T?> showBuzzDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  String? barrierLabel,
  bool useSafeArea = true,
  bool useRootNavigator = true,
  RouteSettings? routeSettings,
  Offset? anchorPoint,
  TraversalEdgeBehavior? traversalEdgeBehavior,
  bool fullscreenDialog = false,
  bool? requestFocus,
  AnimationStyle? animationStyle,
}) {
  final reduceMotion = MediaQuery.disableAnimationsOf(context);

  return showDialog<T>(
    context: context,
    builder: builder,
    barrierDismissible: barrierDismissible,
    barrierColor: barrierColor,
    barrierLabel: barrierLabel,
    useSafeArea: useSafeArea,
    useRootNavigator: useRootNavigator && !ProfileWorkspace.inViewport(context),
    routeSettings: routeSettings,
    anchorPoint: anchorPoint,
    traversalEdgeBehavior: traversalEdgeBehavior,
    fullscreenDialog: fullscreenDialog,
    requestFocus: requestFocus,
    animationStyle: reduceMotion
        ? AnimationStyle.noAnimation
        : (animationStyle ?? buzzModalAnimationStyle),
  );
}
