part of '../compose_bar.dart';

bool _androidMediaPickerOpen(_AttachmentSurface surface) =>
    defaultTargetPlatform == TargetPlatform.android &&
    (surface == _AttachmentSurface.camera ||
        surface == _AttachmentSurface.photos);

/// Height of the conversation fade behind the composer with the keyboard up.
const _keyboardUpBackdropHeight = 100.0;

/// Compact offset the recording composer's side gutters are derived from.
const _recordingGutterVerticalOffset = Grid.twelve + Grid.quarter;

class _ComposerDockFrame extends HookWidget {
  final Animation<double> expansionAnimation;
  final bool solo;
  final bool forceFullWidth;
  final bool hasDraft;
  final bool mediaPickerOpen;
  final bool reducedMotion;
  final Widget child;

  const _ComposerDockFrame({
    required this.expansionAnimation,
    required this.solo,
    required this.forceFullWidth,
    required this.hasDraft,
    required this.mediaPickerOpen,
    required this.reducedMotion,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final expandDock = forceFullWidth || mediaPickerOpen;
    final widthTransition = useAnimationController(
      duration: reducedMotion
          ? Duration.zero
          : const Duration(milliseconds: 200),
      reverseDuration: reducedMotion
          ? Duration.zero
          : const Duration(milliseconds: 140),
      initialValue: expandDock ? 1 : 0,
    );
    // A draft that arrives at rest, such as an agent prefill once the
    // members load, widens the composer instead of jumping it.
    final draftWidth = useAnimationController(
      duration: reducedMotion
          ? Duration.zero
          : const Duration(milliseconds: 200),
      initialValue: hasDraft ? 1 : 0,
    );
    useEffect(() {
      // An expanded composer is already full width: snap, don't tick.
      if (expansionAnimation.value >= 1) {
        draftWidth.value = hasDraft ? 1 : 0;
      } else {
        hasDraft ? draftWidth.forward() : draftWidth.reverse();
      }
      return null;
    }, [hasDraft, reducedMotion]);
    useEffect(() {
      if (expandDock) {
        widthTransition.value = math.max(
          widthTransition.value,
          expansionAnimation.value.clamp(0.0, 1.0),
        );
        widthTransition.forward();
      } else {
        widthTransition.reverse();
      }
      return null;
    }, [expandDock, reducedMotion]);
    // The compact composer settles part of the way into the bottom safe
    // area. On iOS that is the home indicator's empty band; on Android it is
    // the navigation bar (buttons or a gesture handle), so there the composer
    // drops only through its own gutter and stays clear of it.
    // Align the resting 44-point row with the sidebar tabs. Use the
    // workspace width since the detail pane alone can be phone-sized.
    final besideTabs =
        defaultTargetPlatform == TargetPlatform.iOS &&
        ConversationPaneScope.maybeOf(context) != null &&
        DuoToolbarScope.maybeStripOf(context) == null &&
        usesConversationPanes(
          context,
          windowSize: ProfileWorkspace.windowSizeOf(context),
        );
    final compactVerticalOffset = besideTabs
        ? MediaQuery.viewPaddingOf(context).bottom +
              Grid.xxs +
              22.0 -
              (mobileTabBarBottom(context) + mobileTabBarHeight / 2)
        : defaultTargetPlatform == TargetPlatform.android
        ? Grid.xxs
        : Grid.twelve + Grid.quarter;
    final appView = View.of(context);
    // The recorder's side gutters follow the screen's rounded corners, so
    // they come from the device's own bottom inset. A tab bar under the
    // composer also widens the dock's padding and would crowd the recorder.
    final cornerInset = math.min(
      MediaQuery.viewPaddingOf(context).bottom,
      appView.viewPadding.bottom / appView.devicePixelRatio,
    );
    // Uses the shared offset so the recording composer keeps its width on Android.
    final visibleBottomGutter = math.max(
      Grid.twelve,
      cornerInset + Grid.xxs - _recordingGutterVerticalOffset,
    );
    final recordingGutterDelta = visibleBottomGutter - Grid.twelve;
    // A stacked tab row adds its clearance to the device safe area.
    final stacked =
        expressiveToolbar &&
        MediaQuery.viewPaddingOf(context).bottom - cornerInset >=
            floatingRowHeight;
    final soloFade = expressiveToolbar && solo && !stacked;
    // Extend the chat fade one resting composer height above the controls.
    final restingBackdropHeight =
        mobileTabFooterBackdropHeight(context) +
        (stacked ? floatingRowHeight : 0) +
        (expressiveToolbar ? 54.0 : 0);
    // The fade gives up one point per point of keyboard travel until it
    // reaches its keyboard-up height, so it is continuous while the keyboard
    // opens, closes or changes height. Clamping here also means the dock only
    // rebuilds while the fade is actually changing.
    final fadeTravel = restingBackdropHeight - _keyboardUpBackdropHeight;
    double fadeInset(double physicalInset) =>
        math.min(physicalInset / appView.devicePixelRatio, fadeTravel);
    final keyboardFadeInset = useState(fadeInset(appView.viewInsets.bottom));
    // Hidden behind another tab, the dock stops following the keyboard and
    // catches up when it shows again.
    final shown = ConversationPaneScope.isShownOf(context);
    useEffect(() {
      if (!shown || soloFade) return null;
      keyboardFadeInset.value = fadeInset(appView.viewInsets.bottom);
      final observer = _ComposerKeyboardMetricsObserver(
        view: appView,
        onKeyboardShown: () {},
        onKeyboardHidden: () {},
        // View insets are physical pixels; the fade is logical.
        onKeyboardInsetChanged: (inset) =>
            keyboardFadeInset.value = fadeInset(inset),
      );
      WidgetsBinding.instance.addObserver(observer);
      return () {
        WidgetsBinding.instance.removeObserver(observer);
        observer.dispose();
      };
    }, [appView, fadeTravel, shown, soloFade]);
    final backdropHeight = restingBackdropHeight - keyboardFadeInset.value;
    final bottomDepth = expressiveToolbar && !soloFade
        ? FrostedScrollUnderScope.maybeOf(context)?.bottomDepth
        : null;
    final backdrop = IgnorePointer(
      key: const ValueKey('composer-footer-gradient'),
      child: MobileTabFooterBackdrop(
        height: soloFade ? double.infinity : backdropHeight,
      ),
    );
    return Stack(
      clipBehavior: Clip.none,
      children: [
        // Solo has no tab row. Keep the fade in the measured dock and the
        // gap below the Latest button, even when the timeline is scrolled.
        if (soloFade)
          Positioned(
            left: 0,
            right: 0,
            top: -Grid.xs,
            bottom: 0,
            child: backdrop,
          )
        else if (bottomDepth == null)
          Positioned(left: 0, right: 0, bottom: 0, child: backdrop)
        else
          // Keep the dock and its siblings out of scroll-driven layout.
          // The painter grows the visible fade within a fixed layer.
          Positioned.fill(
            child: IgnorePointer(
              key: const ValueKey('composer-footer-gradient'),
              child: LayoutBuilder(
                builder: (context, constraints) => OverflowBox(
                  alignment: Alignment.bottomCenter,
                  minHeight: backdropHeight,
                  maxHeight: backdropHeight,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _ScrollFade(
                        bottomDepth,
                        constraints.maxHeight,
                        mobileTabFooterBackdropGradient(context),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        Padding(
          padding: EdgeInsets.only(
            left: composerHorizontalGutter,
            right: composerHorizontalGutter,
            bottom: MediaQuery.viewPaddingOf(context).bottom + Grid.xxs,
          ),
          child: Align(
            heightFactor: 1,
            alignment: Alignment.bottomCenter,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final restingInset = closedComposerExtraInset(
                  constraints.maxWidth,
                );
                return AnimatedBuilder(
                  animation: Listenable.merge([
                    expansionAnimation,
                    widthTransition,
                    draftWidth,
                  ]),
                  child: child,
                  builder: (context, child) {
                    final widthProgress = math.max(
                      expansionAnimation.value.clamp(0.0, 1.0),
                      widthTransition.value,
                    );
                    final expansionProgress = expansionAnimation.value.clamp(
                      0.0,
                      1.0,
                    );
                    final compactPositionProgress = 1 - expansionProgress;
                    final draftProgress = Curves.easeOutCubic.transform(
                      draftWidth.value,
                    );
                    return Transform.translate(
                      key: const ValueKey('composer-position-transition'),
                      offset: Offset(
                        0,
                        compactVerticalOffset * compactPositionProgress,
                      ),
                      child: Padding(
                        key: const ValueKey('composer-recording-outer-gutter'),
                        padding: EdgeInsets.symmetric(
                          horizontal: forceFullWidth
                              ? recordingGutterDelta * compactPositionProgress
                              : restingInset *
                                    (1 - draftProgress) *
                                    (defaultTargetPlatform ==
                                            TargetPlatform.android
                                        ? 1 - widthProgress
                                        : compactPositionProgress),
                        ),
                        child: FractionallySizedBox(
                          key: const ValueKey('composer-width-transition'),
                          widthFactor:
                              collapsedComposerWidthFactor +
                              (1 - collapsedComposerWidthFactor) *
                                  math.max(widthProgress, draftProgress),
                          child: child,
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _ScrollFade extends CustomPainter {
  _ScrollFade(this.depth, this.dockHeight, this.gradient)
    : super(repaint: depth);

  final ValueListenable<double> depth;
  final double dockHeight;
  final LinearGradient gradient;

  @override
  void paint(Canvas canvas, Size size) {
    final top = math.max(0.0, size.height - dockHeight - depth.value);
    final rect = Rect.fromLTRB(0, top, size.width, size.height);
    canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
  }

  @override
  bool shouldRepaint(_ScrollFade old) =>
      old.depth != depth ||
      old.dockHeight != dockHeight ||
      old.gradient != gradient;
}

class _ComposerOverlayPortal extends StatelessWidget {
  final _InputTool? inputTool;
  final OverlayPortalController controller;
  final ValueListenable<_AttachmentSurface> attachmentSurface;
  final bool reducedMotion;
  final Widget Function(_AttachmentSurface surface) buildOverlayPanel;
  final VoidCallback onDismissAttachmentSurface;
  final Widget child;

  const _ComposerOverlayPortal({
    required this.inputTool,
    required this.controller,
    required this.attachmentSurface,
    required this.reducedMotion,
    required this.buildOverlayPanel,
    required this.onDismissAttachmentSurface,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final suppressed =
        defaultTargetPlatform == TargetPlatform.iOS ||
        (defaultTargetPlatform == TargetPlatform.android &&
            attachmentSurface.value != _AttachmentSurface.closed) ||
        (inputTool != null && inputTool != _InputTool.keyboard);
    return OverlayPortal.overlayChildLayoutBuilder(
      controller: controller,
      overlayChildBuilder: (context, layoutInfo) {
        if (suppressed) return const SizedBox.shrink();
        final composerOrigin = MatrixUtils.transformPoint(
          layoutInfo.childPaintTransform,
          Offset.zero,
        );
        return ValueListenableBuilder<_AttachmentSurface>(
          valueListenable: attachmentSurface,
          builder: (context, surface, _) {
            final surfaceDuration = reducedMotion
                ? Duration.zero
                : Duration(
                    milliseconds:
                        surface == _AttachmentSurface.camera ||
                            surface == _AttachmentSurface.photos
                        ? 320
                        : 250,
                  );
            final expandedSurfaceCoversComposer =
                surface == _AttachmentSurface.camera ||
                surface == _AttachmentSurface.photos;
            final surfaceLeft = expandedSurfaceCoversComposer
                ? Grid.twelve
                : composerOrigin.dx;
            final surfaceWidth = expandedSurfaceCoversComposer
                ? layoutInfo.overlaySize.width - (Grid.twelve * 2)
                : layoutInfo.childSize.width;
            final overlayAnchorY =
                composerOrigin.dy +
                (expandedSurfaceCoversComposer
                    ? layoutInfo.childSize.height + Grid.twelve
                    : 0);
            return Stack(
              children: [
                if (surface != _AttachmentSurface.closed)
                  Positioned(
                    left: 0,
                    top: 0,
                    right: 0,
                    height: composerOrigin.dy,
                    child: ExcludeSemantics(
                      child: GestureDetector(
                        key: const ValueKey('attachment-dismiss-barrier'),
                        behavior: HitTestBehavior.opaque,
                        onTap: onDismissAttachmentSurface,
                      ),
                    ),
                  ),
                AnimatedPositioned(
                  duration: surfaceDuration,
                  curve:
                      surface == _AttachmentSurface.camera ||
                          surface == _AttachmentSurface.photos
                      ? const Cubic(0.34, 1.25, 0.64, 1)
                      : const Cubic(0.22, 1, 0.36, 1),
                  left: surfaceLeft,
                  bottom: layoutInfo.overlaySize.height - overlayAnchorY,
                  width: surfaceWidth,
                  child: ConstrainedBox(
                    // The suggestions grow upward from the composer, so cap
                    // them at the space above it. A short view, such as
                    // landscape with the keyboard up, then keeps the top row
                    // on screen instead of honoring a reserved height.
                    constraints: BoxConstraints(
                      maxHeight: surface == _AttachmentSurface.closed
                          ? math.max(
                              0,
                              overlayAnchorY -
                                  MediaQuery.paddingOf(context).top,
                            )
                          : double.infinity,
                    ),
                    child: ClipRect(
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: Grid.xxs),
                        child: buildOverlayPanel(surface),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
      child: child,
    );
  }
}
