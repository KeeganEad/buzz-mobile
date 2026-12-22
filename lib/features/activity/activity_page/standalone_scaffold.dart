part of '../activity_page.dart';

/// Activity opened on its own, outside the Inbox tabs.
class _StandaloneActivityScaffold extends StatelessWidget {
  const _StandaloneActivityScaffold({
    required this.showClose,
    required this.filters,
    required this.body,
  });

  final bool showClose;
  final Widget filters;
  final Widget body;

  @override
  Widget build(BuildContext context) {
    final headerTitleStyle = context.textTheme.titleMedium?.copyWith(
      fontSize: 22,
      fontWeight: FontWeight.w600,
      color: navigationPrimaryForeground(context),
    );
    final strip = DuoToolbarScope.maybeStripOf(context);
    final view = View.of(context);
    final windowSize = view.physicalSize / view.devicePixelRatio;
    final measurePortrait =
        defaultTargetPlatform == TargetPlatform.iOS &&
        windowSize.width >= 600 &&
        windowSize.height > windowSize.width;
    final portraitHeader = measurePortrait
        ? IosNavigationMetrics.of(context).portraitHeaderFor(windowSize)
        : null;
    final closeInRail =
        showClose &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        strip != null &&
        usesConversationPanes(context, strip: strip, windowSize: windowSize);
    // Duo reports no top safe area beside its strip. Clear the window edge
    // as the other Duo pane headers do, on the cover and the wide layout.
    final headerTop =
        defaultTargetPlatform == TargetPlatform.iOS && strip != null
        ? duoHeaderTopClearance
        : Grid.xxs;
    return IosScrollToTop(
      child: Scaffold(
        backgroundColor: context.colors.surface,
        body: SafeArea(
          top: !measurePortrait,
          bottom: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Stack(
                children: [
                  if (measurePortrait)
                    const Positioned.fill(
                      child: IgnorePointer(
                        child: ExcludeSemantics(
                          child: IosNavigationBar(
                            title: '',
                            backdropOnly: true,
                          ),
                        ),
                      ),
                    ),
                  if (closeInRail)
                    FrostedAppBar(
                      nativeTitle: '',
                      railOnly: true,
                      automaticallyImplyLeading: false,
                      nativeLeading: IosNavigationAction(
                        label: 'Close activity',
                        symbol: 'xmark',
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ),
                  Padding(
                    padding: EdgeInsets.only(
                      top:
                          portraitHeader?.top ??
                          (measurePortrait
                              ? MediaQuery.paddingOf(context).top
                              : 0),
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight:
                            portraitHeader?.height ?? headerTop + 44 + Grid.xxs,
                      ),
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: Grid.gutter,
                          right:
                              Grid.gutter +
                              (portraitHeader == null
                                  ? 0
                                  : max(
                                      0.0,
                                      MediaQuery.sizeOf(context).width -
                                          portraitHeader.right,
                                    )),
                          top: portraitHeader == null ? headerTop : 0,
                          bottom: portraitHeader == null ? Grid.xxs : 0,
                        ),
                        child: Row(
                          children: [
                            if (showClose && !closeInRail)
                              defaultTargetPlatform == TargetPlatform.iOS
                                  ? Padding(
                                      padding: const EdgeInsets.only(
                                        right: Grid.twelve,
                                      ),
                                      child: IosGlassNavigationButton(
                                        icon: IosGlassNavigationIcon.close,
                                        semanticLabel: 'Close activity',
                                        width: 44,
                                        height: 44,
                                        controlSize: 44,
                                        foregroundColor:
                                            navigationPrimaryForeground(
                                              context,
                                            ),
                                        onPressed: () =>
                                            Navigator.of(context).pop(),
                                      ),
                                    )
                                  : IconButton(
                                      tooltip: 'Close activity',
                                      style: androidNavigationButtonStyle(
                                        context,
                                      ),
                                      icon: const Icon(BuzzIcons.x),
                                      onPressed: () =>
                                          Navigator.of(context).pop(),
                                    ),
                            if (showClose &&
                                !closeInRail &&
                                defaultTargetPlatform == TargetPlatform.android)
                              const SizedBox(width: Grid.twelve),
                            Expanded(
                              child: Text('Activity', style: headerTitleStyle),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              filters,
              Expanded(
                child: TopEdgeFade(
                  key: const ValueKey('activity-content-viewport'),
                  child: body,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
