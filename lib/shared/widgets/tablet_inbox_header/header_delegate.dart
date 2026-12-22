part of '../tablet_inbox_header.dart';

class _TabletHeaderDelegate extends SliverPersistentHeaderDelegate {
  _TabletHeaderDelegate(this.header, this.minExtent, this.strip);
  final TabletInboxHeader header;
  @override
  final double minExtent;
  final double strip;
  @override
  double get maxExtent => minExtent + strip + header.dateGap;
  @override
  bool shouldRebuild(_TabletHeaderDelegate oldDelegate) =>
      header != oldDelegate.header ||
      minExtent != oldDelegate.minExtent ||
      strip != oldDelegate.strip;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final position = Scrollable.of(context).position;
    final offset = position.hasPixels ? position.pixels : 0.0;
    final depth = (offset / Grid.sm).clamp(0.0, 1.0);
    final visible = strip == 0
        ? 0.0
        : (1 - shrinkOffset / strip).clamp(0.0, 1.0);
    final tint = header.surface.withValues(alpha: .8 * depth);
    // Keep a single blur. End it on the exact surface used by the date,
    // then let the letters pass through a fixed band beneath the controls.
    // The mask is spatial, so reversing the scroll also reverses the reveal.
    final overlap = header.hasDates ? inboxDateOverlap * depth : 0.0;
    final solid = header.surface.withValues(alpha: depth);
    return Stack(
      fit: StackFit.expand,
      children: [
        // A Flutter backdrop over a UIKit video creates a second, rectangular
        // blur confined to the video. Sample the whole Updates pane in UIKit.
        if (!header.hasDates && defaultTargetPlatform == TargetPlatform.iOS)
          IgnorePointer(
            child: ExcludeSemantics(
              child: _ToolbarMaterialFade(
                depth: depth,
                animate: header.isUpdates && !reduceMotionOf(context),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    UiKitView(
                      key: ValueKey(context.theme.brightness),
                      viewType: IosNavigationBar.viewType,
                      creationParams: {
                        'materialOnly': true,
                        'dark': context.theme.brightness == Brightness.dark,
                      },
                      creationParamsCodec: const StandardMessageCodec(),
                    ),
                    ColoredBox(color: header.surface.withValues(alpha: .8)),
                  ],
                ),
              ),
            ),
          )
        else
          Positioned.fill(
            bottom: overlap,
            child: IgnorePointer(
              child: ClipRect(
                child: BackdropFilter(
                  key: const ValueKey('inbox-toolbar-blur'),
                  enabled: depth > 0,
                  filter: ImageFilter.blur(
                    sigmaX: 16 * depth,
                    sigmaY: 16 * depth,
                  ),
                  child: DecoratedBox(
                    decoration: overlap == 0
                        ? BoxDecoration(color: tint)
                        : BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [tint, solid],
                              stops: const [.7, 1],
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        if (overlap > 0)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: overlap,
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('inbox-date-transition'),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [solid, header.surface.withValues(alpha: 0)],
                  ),
                ),
              ),
            ),
          ),
        FixedDuringInboxSwipe(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                height: minExtent,
                child: Stack(children: [header.toolbar]),
              ),
              if (header.segments case final control?)
                Positioned(
                  left: 0,
                  right: 0,
                  top: minExtent,
                  bottom: header.dateGap,
                  child: ClipRect(
                    child: Stack(
                      children: [
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          height: strip,
                          child: IgnorePointer(
                            ignoring: visible < .5,
                            child: Opacity(opacity: visible, child: control),
                          ),
                        ),
                        if (offset <= 1)
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: Container(
                              key: const ValueKey('activity-rest-divider'),
                              height:
                                  1 / MediaQuery.devicePixelRatioOf(context),
                              color: context.colors.outlineVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
