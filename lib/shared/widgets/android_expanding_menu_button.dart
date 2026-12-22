import 'mobile_tab_footer_backdrop.dart' show toolbarSurface;
import 'package:buzz/shared/theme/expressive.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';
import '../theme/buzz_icons.dart';
import 'buzz_navigation_metrics.dart';
import 'navigation_button_surface.dart';
import 'agent_navigation_icon.dart';
import 'outer_shadow.dart';

class MenuSnapshotBoundary extends RepaintBoundary {
  const MenuSnapshotBoundary({super.key, required super.child});

  @override
  RenderRepaintBoundary createRenderObject(BuildContext context) =>
      _MenuSnapshotLayer();
}

class _MenuSnapshotLayer extends RenderRepaintBoundary {
  ui.Image captureBlurred() {
    final source = toImageSync(pixelRatio: 1);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawImage(
      source,
      Offset.zero,
      Paint()
        ..imageFilter = ui.ImageFilter.blur(
          sigmaX: 4,
          sigmaY: 4,
          tileMode: ui.TileMode.clamp,
        ),
    );
    final picture = recorder.endRecording();
    try {
      return picture.toImageSync(source.width, source.height);
    } finally {
      source.dispose();
      picture.dispose();
    }
  }
}

/// Expands an Android shortcut into a rounded, translucent action menu.
class AndroidExpandingMenuButton extends HookWidget {
  const AndroidExpandingMenuButton({
    required this.actions,
    this.label = 'New',
    this.expansionBoundsContext,
    this.trigger,
    this.backgroundColor,
    this.blurBackground = false,
    this.floating = false,
    this.fabMenu = false,
    this.width = 112,
    this.height = 56,
    this.dividerBefore = const {},
    this.sectionTitles = const {},
    this.mayOpen,
    super.key,
  });

  /// Optional control row whose bounds the expanded menu should cover.
  final BuildContext? expansionBoundsContext;
  final String label;
  final Widget? trigger;
  final Color? backgroundColor;
  final bool blurBackground;

  /// Lifts the trigger off the content it floats over.
  final bool floating;
  final bool fabMenu;
  final double width, height;
  final Set<int> dividerBefore;
  final Map<int, String> sectionTitles;

  final List<({String label, String symbol, VoidCallback? onPressed})> actions;

  /// Asked before the menu opens, since its route covers the page beneath.
  final bool Function()? mayOpen;

  @override
  Widget build(BuildContext context) {
    final open = useState(false);
    // The menu sits on the root navigator, so it would outlive this button,
    // say when a community switch rebuilds the page under it. Close it along
    // with the button, after the frame, as a tab's own navigator once did.
    // The floating menu stores the button's opening rect. Dismiss it if
    // rotation or a resize moves the toolbar out from under that rect.
    final viewport = fabMenu ? MediaQuery.sizeOf(context) : null;
    final openRoute = useRef<_CreateMenuRoute?>(null);
    useEffect(
      () => () {
        final route = openRoute.value;
        if (route == null) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (route.isActive) route.navigator?.removeRoute(route);
        });
      },
      [viewport],
    );
    return IgnorePointer(
      ignoring: open.value,
      child: Opacity(
        // The FAB menu covers the trigger with an opaque, same-size circle.
        // Keep the trigger painted because route.completed fires a frame
        // after the overlay disappears. IgnorePointer still blocks taps.
        opacity: open.value && !fabMenu ? 0 : 1,
        child: NavigationButtonSurface(
          backgroundColor: backgroundColor,
          floating: floating,
          child: Builder(
            builder: (buttonContext) => Tooltip(
              message: label,
              child: TextButton(
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  foregroundColor: context.colors.onSurface,
                ),
                onPressed: () async {
                  if (mayOpen?.call() == false) return;
                  // Over the whole app, so a tab's own navigator never keeps
                  // it open under a tab bar that still takes taps.
                  final navigator = Navigator.of(context, rootNavigator: true);
                  final box = buttonContext.findRenderObject() as RenderBox;
                  final overlay =
                      navigator.overlay!.context.findRenderObject()
                          as RenderBox;
                  final rect = MatrixUtils.transformRect(
                    box.getTransformTo(overlay),
                    Offset.zero & box.size,
                  );
                  final expansionBox =
                      expansionBoundsContext?.findRenderObject() as RenderBox?;
                  final expansionBounds = expansionBox == null
                      ? null
                      : MatrixUtils.transformRect(
                          expansionBox.getTransformTo(overlay),
                          Offset.zero & expansionBox.size,
                        );
                  final captured = actions;
                  final route = _CreateMenuRoute(
                    anchor: rect,
                    fabMenu: fabMenu,
                    backgroundColor:
                        backgroundColor ?? context.buzz.glassFloating,
                    expansionBounds: expansionBounds,
                    label: label,
                    trigger: trigger ?? const _NewLabel(),
                    dividerBefore: dividerBefore,
                    sectionTitles: sectionTitles,
                    actions: captured,
                    reducedMotion: MediaQuery.disableAnimationsOf(context),
                    dismissLabel: MaterialLocalizations.of(
                      context,
                    ).modalBarrierDismissLabel,
                  );
                  unawaited(HapticFeedback.lightImpact());
                  open.value = true;
                  openRoute.value = route;
                  try {
                    final pushed = navigator.push<int>(route);
                    if (blurBackground) {
                      await WidgetsBinding.instance.endOfFrame;
                      if (context.mounted && route.isActive) {
                        route.snapshot.value = context
                            .findAncestorRenderObjectOfType<
                              _MenuSnapshotLayer
                            >()
                            ?.captureBlurred();
                      }
                    }
                    final index = await pushed;
                    await route.completed;
                    if (!context.mounted) return;
                    open.value = false;
                    if (index != null) captured[index].onPressed?.call();
                  } finally {
                    if (context.mounted) open.value = false;
                    if (openRoute.value == route) openRoute.value = null;
                  }
                },
                child: SizedBox(
                  width: width,
                  height: height,
                  child: Center(
                    child: _TriggerIcons(child: trigger ?? const _NewLabel()),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NewLabel extends StatelessWidget {
  const _NewLabel();
  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    children: const [
      Icon(BuzzIcons.plus, size: 24),
      SizedBox(width: Grid.xxs),
      Text('New'),
    ],
  );
}

class _CreateMenuRoute extends PopupRoute<int> {
  _CreateMenuRoute({
    required this.anchor,
    required this.fabMenu,
    required this.expansionBounds,
    required this.label,
    required this.trigger,
    required this.backgroundColor,
    required this.dividerBefore,
    required this.sectionTitles,
    required this.actions,
    required this.reducedMotion,
    required this.dismissLabel,
  });
  final snapshot = ValueNotifier<ui.Image?>(null);
  @override
  void dispose() {
    snapshot.value?.dispose();
    snapshot.dispose();
    super.dispose();
  }

  final Rect anchor;
  final bool fabMenu;
  final Rect? expansionBounds;
  final String label;
  final Widget trigger;
  final Color backgroundColor;
  final Set<int> dividerBefore;
  final Map<int, String> sectionTitles;
  final List<({String label, String symbol, VoidCallback? onPressed})> actions;
  final bool reducedMotion;
  final String dismissLabel;
  @override
  Color? get barrierColor => fabMenu ? const Color(0x52000000) : null;
  @override
  bool get barrierDismissible => true;
  @override
  String get barrierLabel => dismissLabel;
  @override
  Duration get transitionDuration =>
      Duration(milliseconds: reducedMotion ? 0 : 240);
  @override
  Duration get reverseTransitionDuration =>
      Duration(milliseconds: reducedMotion ? 0 : 180);

  Widget _fabActions(BuildContext context, Animation<double> animation) {
    final media = MediaQuery.of(context);
    final close = anchor;
    const gap = 20.0;
    final available = math.max(0.0, close.top - media.padding.top - gap - 8);
    final surface = context.buzz.surfacePopover;
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      label: label,
      explicitChildNodes: true,
      child: Stack(
        children: [
          Positioned(
            right: media.size.width - close.right,
            bottom: media.size.height - close.top + gap,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: available,
                maxWidth: math.max(0.0, close.right - media.padding.left - 12),
              ),
              child: SingleChildScrollView(
                reverse: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (i, action) in actions.indexed) ...[
                      if (i > 0) const SizedBox(height: 4),
                      AnimatedBuilder(
                        animation: animation,
                        builder: (context, child) {
                          final delay = (actions.length - 1 - i) * .08;
                          final t = Interval(
                            delay,
                            1,
                            curve: Curves.easeOutCubic,
                          ).transform(animation.value);
                          return Opacity(
                            opacity: t,
                            child: Transform.scale(
                              scale: .75 + .25 * t,
                              alignment: Alignment.bottomRight,
                              child: child,
                            ),
                          );
                        },
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: surface,
                            foregroundColor: context.colors.onSurface,
                            disabledBackgroundColor: surface,
                            minimumSize: const Size(0, 56),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 24,
                              vertical: 8,
                            ),
                            shape: const StadiumBorder(),
                            textStyle: context.textTheme.labelLarge?.copyWith(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          onPressed: action.onPressed == null
                              ? null
                              : () => Navigator.of(context).pop(i),
                          icon: Icon(switch (action.symbol) {
                            'message.circle' => BuzzIcons.messageCircle,
                            'number' => BuzzIcons.hash,
                            'person.circle' => BuzzIcons.userCircle,
                            'folder' => BuzzIcons.folder,
                            _ => BuzzIcons.plus,
                          }, size: 20),
                          label: Text(action.label),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          Positioned.fromRect(
            rect: close,
            child: Material(
              color: toolbarSurface(context),
              surfaceTintColor: Colors.transparent,
              shape: CircleBorder(side: context.navigationControlStroke),
              child: IconButton(
                key: const ValueKey('fab-menu-close'),
                tooltip: dismissLabel,
                onPressed: () => Navigator.of(context).pop(),
                icon: RotationTransition(
                  turns: Tween<double>(begin: 0, end: .125)
                      .chain(CurveTween(curve: Curves.easeInOutCubic))
                      .animate(animation),
                  child: IconTheme.merge(
                    data: IconThemeData(color: context.colors.onSurface),
                    child: trigger,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    if (fabMenu) return _fabActions(context, animation);
    final media = MediaQuery.of(context);
    final width = math.min(
      expansionBounds?.width ?? 240.0,
      media.size.width - media.padding.horizontal - Grid.lg,
    );
    final rowHeight = math.max(48.0, media.textScaler.scale(20) + Grid.sm);
    final sectionHeight = media.textScaler.scale(12) + Grid.sm;
    final height = math.min(
      actions.length * rowHeight +
          Grid.xs +
          dividerBefore.length +
          sectionTitles.length * sectionHeight,
      media.size.height - media.padding.vertical - Grid.lg,
    );
    final expandDown = anchor.center.dy < media.size.height / 2;
    final left =
        (expansionBounds?.left ??
                (expandDown
                    ? anchor.right - width
                    : anchor.center.dx - width / 2))
            .clamp(
              // Controls in a tablet's sidebar sit nearer the edge than the
              // usual gutter; the menu still lines up with them.
              math.min(
                media.padding.left + Grid.xs,
                math.max(
                  media.padding.left,
                  expansionBounds?.left ?? double.infinity,
                ),
              ),
              media.size.width - media.padding.right - Grid.xs - width,
            )
            .toDouble();
    final bottom = (expansionBounds ?? anchor).bottom
        .clamp(
          media.padding.top + Grid.xs + height,
          media.size.height - media.padding.bottom,
        )
        .toDouble();
    final top = expandDown
        ? anchor.top
              .clamp(
                media.padding.top,
                media.size.height - media.padding.bottom - height,
              )
              .toDouble()
        : bottom - height;
    final destination = Rect.fromLTWH(left, top, width, height);
    final menuRadius = BorderRadius.circular(
      expressiveAndroid ? Radii.dialog : Radii.navigationCapsule,
    );
    return AnimatedBuilder(
      animation: Listenable.merge([animation, snapshot]),
      builder: (context, _) {
        final t = Curves.easeOutCubic.transform(animation.value);
        final snapshot = this.snapshot.value;
        final rect = Rect.lerp(anchor, destination, t)!;
        final contentOpacity = ((t - .25) / .75).clamp(0.0, 1.0);
        return Stack(
          children: [
            if (snapshot != null && t > 0)
              Positioned.fill(
                child: IgnorePointer(
                  child: RawImage(
                    image: snapshot,
                    fit: BoxFit.fill,
                    opacity: AlwaysStoppedAnimation(t),
                  ),
                ),
              ),
            Positioned.fromRect(
              rect: rect,
              child: OuterShadow(
                shape: RoundedRectangleBorder(borderRadius: menuRadius),
                shadows:
                    BoxShadow.lerpList(
                      const [],
                      context.buzz.shadowFloating,
                      t,
                    ) ??
                    const [],
                child: ClipRRect(
                  borderRadius: menuRadius,
                  child: BackdropFilter(
                    enabled: !expressiveAndroid,
                    filter: ui.ImageFilter.blur(
                      sigmaX: BuzzTokens.blurFloating,
                      sigmaY: BuzzTokens.blurFloating,
                    ),
                    child: Material(
                      shape: RoundedRectangleBorder(
                        borderRadius: menuRadius,
                        side: expressiveAndroid
                            ? BorderSide.none
                            : BorderSide(color: context.buzz.rimLit),
                      ),
                      color: expressiveAndroid
                          ? context.buzz.surfacePopover
                          : backgroundColor,
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: IgnorePointer(
                              child: Opacity(
                                opacity: (1 - t * 4).clamp(0.0, 1.0),
                                child: Center(
                                  child: _TriggerIcons(child: trigger),
                                ),
                              ),
                            ),
                          ),
                          Positioned.fill(
                            child: OverflowBox(
                              alignment: expandDown
                                  ? Alignment.topCenter
                                  : Alignment.bottomCenter,
                              minWidth: width,
                              maxWidth: width,
                              minHeight: height,
                              maxHeight: height,
                              child: Opacity(
                                opacity: contentOpacity,
                                child: Semantics(
                                  scopesRoute: true,
                                  namesRoute: true,
                                  label: label,
                                  explicitChildNodes: true,
                                  child: SingleChildScrollView(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: Grid.xxs,
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        for (
                                          var i = 0;
                                          i < actions.length;
                                          i++
                                        ) ...[
                                          if (dividerBefore.contains(i))
                                            const Divider(height: 1),
                                          if (sectionTitles[i]
                                              case final title?)
                                            SizedBox(
                                              height: sectionHeight,
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: Grid.gutter,
                                                    ),
                                                child: Align(
                                                  alignment:
                                                      Alignment.centerLeft,
                                                  child: Semantics(
                                                    header: true,
                                                    child: Text(
                                                      title,
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        color: context
                                                            .colors
                                                            .onSurfaceVariant,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          SizedBox(
                                            height: rowHeight,
                                            child: InkWell(
                                              borderRadius: expressiveAndroid
                                                  ? BorderRadius.circular(
                                                      Radii.row,
                                                    )
                                                  : null,
                                              onTap:
                                                  actions[i].onPressed == null
                                                  ? null
                                                  : () => Navigator.of(
                                                      context,
                                                    ).pop(i),
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: Grid.gutter,
                                                    ),
                                                child: Row(
                                                  children: [
                                                    actions[i].symbol == 'agent'
                                                        ? const AgentNavigationIcon()
                                                        : Icon(switch (actions[i]
                                                              .symbol) {
                                                            '' => null,
                                                            'checkmark' =>
                                                              BuzzIcons.check,
                                                            'star' =>
                                                              Icons.star_border,
                                                            'info.circle' =>
                                                              Icons
                                                                  .info_outline,
                                                            'desktopcomputer' =>
                                                              Icons
                                                                  .desktop_windows_outlined,
                                                            'square.and.pencil' =>
                                                              BuzzIcons.edit,
                                                            'message.circle' =>
                                                              BuzzIcons
                                                                  .messageCircle,
                                                            'person.circle' =>
                                                              BuzzIcons
                                                                  .userCircle,
                                                            'folder' =>
                                                              BuzzIcons.folder,
                                                            'workspace' =>
                                                              BuzzIcons
                                                                  .workspace,
                                                            'folder.badge.plus' =>
                                                              BuzzIcons
                                                                  .folderPlus,
                                                            'bubble.left' =>
                                                              BuzzIcons
                                                                  .messageSquare,
                                                            'number' =>
                                                              BuzzIcons.hash,
                                                            'arrow.left.arrow.right' =>
                                                              BuzzIcons
                                                                  .arrowLeftRight,
                                                            'person.badge.plus' =>
                                                              BuzzIcons
                                                                  .userPlus,
                                                            'circle.lefthalf.filled' =>
                                                              BuzzIcons.sunMoon,
                                                            'person.2' =>
                                                              BuzzIcons.users,
                                                            'gearshape' =>
                                                              BuzzIcons
                                                                  .settings,
                                                            'puzzlepiece' =>
                                                              BuzzIcons.puzzle,
                                                            _ => BuzzIcons.plus,
                                                          }, size: 22),
                                                    const SizedBox(
                                                      width: Grid.sm,
                                                    ),
                                                    Expanded(
                                                      child: Text(
                                                        actions[i].label,
                                                        style: TextStyle(
                                                          color:
                                                              actions[i]
                                                                      .onPressed ==
                                                                  null
                                                              ? context
                                                                    .colors
                                                                    .onSurface
                                                                    .withValues(
                                                                      alpha: .4,
                                                                    )
                                                              : context
                                                                    .colors
                                                                    .onSurface,
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Draws a trigger's icon at the shared navigation glyph size, overriding the
/// smaller default a Material button gives its content, so it matches the tabs
/// beside it.
class _TriggerIcons extends StatelessWidget {
  const _TriggerIcons({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => IconTheme.merge(
    data: const IconThemeData(size: buzzNavigationIconSize),
    child: child,
  );
}
