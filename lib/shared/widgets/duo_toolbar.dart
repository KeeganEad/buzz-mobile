import 'package:buzz/shared/widgets/profile_workspace.dart';
import 'package:duo_kit/duo_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'ios_navigation_bar.dart';

/// The rail height each of a pane's leading slots takes above its toolbar
/// actions.
const duoToolbarSlotExtent = 60.0;
const _duoToolbarActionExtent = 44.0;
const _duoToolbarActionGap = 16.0;

/// The height [count] toolbar actions take down the rail.
double duoToolbarActionsExtent(int count) => count <= 0
    ? 0
    : count * _duoToolbarActionExtent + (count - 1) * _duoToolbarActionGap;

/// Rail top clearance on Duo's inner display until UIKit reports its regions.
/// The package estimate describes the cover display's taller status cluster.
const double duoInnerDisplayEstimatedRailClearance = 110;

/// The open display has one rail for the whole window. Use the fold strip
/// shared by both tabs, including before a native header reports its geometry.
Offset duoRailAnchor(
  Size window,
  FoldStrip strip,
  IosNavigationMetrics metrics,
) {
  if (window.shortestSide >= 600 && window.width > window.height) {
    final clearance = strip.isClearanceEstimated
        ? duoInnerDisplayEstimatedRailClearance
        : strip.topClearance;
    final inward = strip.side == FoldStripSide.left ? 6.0 : -6.0;
    return Offset(
      strip.rect.center.dx + inward,
      strip.rect.top + clearance + 8,
    );
  }
  final top = metrics.windowSize == window ? metrics.railTopClearance : null;
  return Offset(
    metrics.railCenter(window, strip.rect.center.dx),
    strip.rect.top + (top == null ? strip.topClearance : top + 12),
  );
}

/// Space above the 44-point controls of an iOS pane header on Duo.
///
/// Duo panes report no top safe area, so headers reserve this room below the
/// window's top edge. The native bar in `IosNavigationBar.swift` uses the same
/// value.
const double duoHeaderTopClearance = 24;

/// The open Duo uses phone navigation in portrait. Its tall status inset
/// distinguishes it from a tablet before UIKit measures the header.
bool usesPhoneHomeToolbar(BuildContext context, {Size? windowSize}) {
  final size = windowSize ?? MediaQuery.sizeOf(context);
  return defaultTargetPlatform == TargetPlatform.iOS &&
      (size.shortestSide < 600 ||
          (size.height >= size.width &&
              MediaQuery.viewPaddingOf(context).top > 50));
}

/// Whether Duo controls should use the compact cover arrangement.
bool isCompactDuoWindow(BuildContext context) {
  // Subscribe to resizing even inside a pane whose MediaQuery is narrower.
  MediaQuery.sizeOf(context);
  return ProfileWorkspace.windowSizeOf(context).shortestSide < 600;
}

/// Center of the closed Duo's camera in portrait, in window coordinates.
double? duoCoverCameraCenterY(BuildContext context) {
  if (defaultTargetPlatform != TargetPlatform.iOS ||
      !isCompactDuoWindow(context)) {
    return null;
  }
  final size = View.of(context).physicalSize;
  if (size.width >= size.height) return null;
  final fold = FoldGeometry.of(context);
  final strip = DuoToolbarScope.maybeStripOf(context) ?? fold.strip;
  if (strip == null) return null;
  for (final rect in fold.occlusions) {
    if (strip.rect.overlaps(rect) &&
        rect.width > 0 &&
        (rect.width - rect.height).abs() < 1 &&
        rect.center.dy < 100) {
      return rect.center.dy;
    }
  }
  // Some iOS versions report only the strip. Use duo_kit's cover dimensions.
  return 29.3 + 37 / 2;
}

/// Carries window geometry through the independently sized conversation panes.
class DuoToolbarScope extends InheritedModel<Object> {
  const DuoToolbarScope({
    required this.strip,
    required this.active,
    this.showsAdjacentConversation = false,
    this.besideConversation = false,
    this.contentInsets = EdgeInsets.zero,
    this.leadingSlots = 0,
    required super.child,
    super.key,
  });

  final FoldStrip? strip;
  final bool active;
  final bool showsAdjacentConversation;

  /// Whether this is the list pane laid out beside the conversation pane,
  /// whether or not a conversation is selected.
  final bool besideConversation;
  final EdgeInsets contentInsets;

  /// Space above detail actions for the workspace's persistent rail controls.
  final int leadingSlots;

  static const Object _stripAspect = #strip;
  static const Object _adjacentAspect = #adjacent;
  static const Object _besideAspect = #beside;

  static DuoToolbarScope? maybeOf(BuildContext context) =>
      InheritedModel.inheritFrom<DuoToolbarScope>(context);

  /// The enclosing pane's [strip], depending on nothing else.
  ///
  /// [active] flips whenever a route covers the pane, so geometry readers
  /// such as headers and page lists use this to avoid rebuilding with it.
  static FoldStrip? maybeStripOf(BuildContext context) =>
      InheritedModel.inheritFrom<DuoToolbarScope>(
        context,
        aspect: _stripAspect,
      )?.strip;

  /// Whether the adjacent pane shows the selected conversation, depending on
  /// nothing else, so pins don't rebuild when [active] flips under a route.
  static bool showsAdjacentConversationOf(BuildContext context) =>
      InheritedModel.inheritFrom<DuoToolbarScope>(
        context,
        aspect: _adjacentAspect,
      )?.showsAdjacentConversation ??
      false;

  /// Whether the enclosing pane is the list beside the conversation pane,
  /// depending on nothing else.
  static bool besideConversationOf(BuildContext context) =>
      InheritedModel.inheritFrom<DuoToolbarScope>(
        context,
        aspect: _besideAspect,
      )?.besideConversation ??
      false;

  @override
  bool updateShouldNotify(DuoToolbarScope oldWidget) =>
      showsAdjacentConversation != oldWidget.showsAdjacentConversation ||
      besideConversation != oldWidget.besideConversation ||
      strip != oldWidget.strip ||
      active != oldWidget.active ||
      contentInsets != oldWidget.contentInsets ||
      leadingSlots != oldWidget.leadingSlots;

  @override
  bool updateShouldNotifyDependent(
    DuoToolbarScope oldWidget,
    Set<Object> dependencies,
  ) =>
      (dependencies.contains(_stripAspect) && strip != oldWidget.strip) ||
      (dependencies.contains(_adjacentAspect) &&
          showsAdjacentConversation != oldWidget.showsAdjacentConversation) ||
      (dependencies.contains(_besideAspect) &&
          besideConversation != oldWidget.besideConversation) ||
      (dependencies.contains(#contentInsets) &&
          contentInsets != oldWidget.contentInsets);
}

/// Content clearance for a pane, or a full-window route outside a pane.
EdgeInsets duoContentInsetsOf(BuildContext context) {
  final pane = InheritedModel.inheritFrom<DuoToolbarScope>(
    context,
    aspect: #contentInsets,
  );
  if (pane != null) return pane.contentInsets;
  final strip = FoldGeometry.of(context).strip;
  return EdgeInsets.only(
    left: strip?.side == FoldStripSide.left ? strip!.width : 0,
    right: strip?.side == FoldStripSide.right ? strip!.width : 0,
  );
}

/// Projects the current route's controls into the window's side strip.
/// The portal retains route ownership and inherited providers for callbacks.
class DuoToolbarPortal extends HookConsumerWidget {
  const DuoToolbarPortal({
    required this.strip,
    required this.active,
    required this.actions,
    required this.child,
    super.key,
  });

  final FoldStrip? strip;
  final bool active;
  final List<IosNavigationAction> actions;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final portal = useMemoized(() => OverlayPortalController()..show());
    return OverlayPortal(
      overlayLocation: OverlayChildLocation.rootOverlay,
      controller: portal,
      overlayChildBuilder: (context) {
        final strip = this.strip;
        if (strip == null || actions.isEmpty) {
          return const SizedBox.shrink();
        }
        final windowSize = ProfileWorkspace.windowSizeOf(context);
        final anchor = duoRailAnchor(
          windowSize,
          strip,
          IosNavigationMetrics.of(context),
        );
        final actionOffset =
            (DuoToolbarScope.maybeOf(context)?.leadingSlots ?? 0) *
            duoToolbarSlotExtent;
        final topClearance = anchor.dy - strip.rect.top + actionOffset;
        return Positioned(
          left: anchor.dx - strip.width / 2,
          top: anchor.dy + actionOffset,
          width: strip.width,
          child: Offstage(
            offstage: !active,
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              removeBottom: true,
              removeLeft: true,
              removeRight: true,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight:
                      (strip.rect.height -
                              topClearance -
                              strip.bottomClearance -
                              220)
                          .clamp(0.0, double.infinity),
                ),
                child: SingleChildScrollView(
                  primary: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final (index, action) in actions.indexed) ...[
                        if (index > 0)
                          const SizedBox(height: _duoToolbarActionGap),
                        SizedBox(
                          key: ValueKey('duo-toolbar-${action.label}'),
                          height: _duoToolbarActionExtent,
                          child: IosNavigationBar(
                            title: '',
                            standaloneControl: true,
                            leading: action,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
      child: child,
    );
  }
}

/// Marks sheets whose default Close action is supplied by the Duo rail.
class DuoSheetCloseScope extends InheritedWidget {
  const DuoSheetCloseScope({
    required this.inRail,
    required super.child,
    super.key,
  });

  final bool inRail;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<DuoSheetCloseScope>()
          ?.inRail ??
      false;

  @override
  bool updateShouldNotify(DuoSheetCloseScope oldWidget) =>
      inRail != oldWidget.inRail;
}
