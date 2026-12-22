part of '../home_page.dart';

Size _workspaceSize(Size size, double rail) =>
    Size(size.width - rail, size.height);

double _androidFoldRailWidth(BuildContext context) {
  final size = MediaQuery.sizeOf(context);
  final width = 76.0 + MediaQuery.viewPaddingOf(context).right;
  // Leave room for both panes and keep ordinary tablets on their bottom bar.
  if (size.width - width < 640) return 0;
  return MediaQuery.displayFeaturesOf(context).any(
        (feature) =>
            feature.type == DisplayFeatureType.fold ||
            feature.type == DisplayFeatureType.hinge,
      )
      ? width
      : 0;
}

// Android decodes a new list on each keyboard frame. MediaQuery compares
// this aspect by identity, so preserve it while the geometry is unchanged.
class _StableDisplayFeatures extends HookWidget {
  const _StableDisplayFeatures({required this.child});

  static Widget wrap(Widget child) =>
      defaultTargetPlatform == TargetPlatform.android
      ? _StableDisplayFeatures(child: child)
      : child;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final features = useRef(media.displayFeatures);
    if (!listEquals(features.value, media.displayFeatures)) {
      features.value = media.displayFeatures;
    }
    return MediaQuery(
      data: media.copyWith(displayFeatures: features.value),
      child: child,
    );
  }
}

class _AndroidFoldWorkspace extends HookWidget {
  const _AndroidFoldWorkspace({
    required this.pane,
    required this.railWidth,
    required this.chatOpen,
    required this.visible,
    required this.profile,
    required this.tabs,
    required this.newButton,
    required this.destinations,
    required this.mayCover,
    required this.child,
  });

  final ConversationPaneController pane;
  final double railWidth;
  final bool chatOpen;
  final bool visible;
  final Widget Function() profile;
  final Widget Function(Axis) tabs;
  final Widget Function(ValueChanged<bool>) newButton;
  final List<HostedExtensionDestination> destinations;
  final bool Function() mayCover;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final huddle = useValueNotifier<({String label, VoidCallback? onPressed})?>(
      null,
    );
    final features = MediaQuery.displayFeaturesOf(context);
    final paneWidth = MediaQuery.sizeOf(context).width - railWidth;
    // A camera entirely in the rail cannot cover the chat.
    final paneFeatures = useMemoized(
      () => railWidth == 0
          ? features
          : features
                .where(
                  (feature) =>
                      feature.type != DisplayFeatureType.cutout ||
                      feature.bounds.left < paneWidth,
                )
                .toList(growable: false),
      [features, paneWidth, railWidth],
    );
    final navigation = railWidth > 0 && visible ? tabs(Axis.vertical) : null;
    final create = navigation == null ? null : newButton((_) {});
    // The sliver receives the actual height left after safe areas, the
    // keyboard and the optional actions. Reuse controls between slot changes.
    int? slots;
    Widget? strip;
    // Keep the pane subtree mounted across folds. Only the available width changes.
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          right: railWidth,
          child: MediaQueryOverride(
            transform: (media) => railWidth == 0
                ? media
                : media
                      .removePadding(removeRight: true)
                      .copyWith(
                        size: _workspaceSize(media.size, railWidth),
                        displayFeatures: paneFeatures,
                      ),
            child: ConversationRailBackScope(
              enabled: railWidth > 0 && visible,
              huddle: huddle,
              child: child,
            ),
          ),
        ),
        if (railWidth > 0 && visible)
          Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: railWidth,
            child: Material(
              key: const ValueKey('android-fold-rail'),
              color: chatOpen
                  ? context.conversationCanvas
                  : context.colors.surface,
              child: ConversationHeaderSurface(
                buttonColor: chatOpen
                    ? context.colors.surface
                    : context.buzz.affordanceSubtle,
                child: _RailInsets(
                  child: CustomScrollView(
                    primary: false,
                    slivers: [
                      SliverToBoxAdapter(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            KeyedSubtree(
                              key: const ValueKey('home-rail-profile'),
                              child: profile(),
                            ),
                            if (chatOpen)
                              ValueListenableBuilder(
                                valueListenable: huddle,
                                builder: (context, action, _) => action == null
                                    ? const SizedBox.shrink()
                                    : Padding(
                                        padding: const EdgeInsets.only(
                                          top: Grid.sm,
                                        ),
                                        child: IconButton(
                                          key: const ValueKey(
                                            'channel-huddle-button',
                                          ),
                                          tooltip: action.label,
                                          style: androidNavigationButtonStyle(
                                            context,
                                          ),
                                          icon: const Icon(
                                            BuzzIcons.headphones,
                                            size: 22,
                                          ),
                                          onPressed: action.onPressed,
                                        ),
                                      ),
                              ),
                            if (chatOpen)
                              ValueListenableBuilder(
                                valueListenable: pane.railRoute,
                                builder: (context, route, _) {
                                  if (route == null) {
                                    return const SizedBox.shrink();
                                  }
                                  return Padding(
                                    padding: const EdgeInsets.only(
                                      top: Grid.sm,
                                    ),
                                    child: IconButton(
                                      tooltip: 'Back',
                                      style: androidNavigationButtonStyle(
                                        context,
                                      ),
                                      icon: const Icon(BuzzIcons.chevronLeft),
                                      onPressed: () {
                                        if (route.isCurrent &&
                                            route.navigator ==
                                                pane.detailNavigator) {
                                          pane.maybePopConversation();
                                        }
                                      },
                                    ),
                                  );
                                },
                              ),
                          ],
                        ),
                      ),
                      SliverLayoutBuilder(
                        builder: (context, constraints) {
                          const reserved =
                              MessagesNavigationBar.androidRailHeight +
                              Grid.xxs +
                              floatingRowHeight;
                          final room =
                              constraints.viewportMainAxisExtent -
                              constraints.precedingScrollExtent -
                              reserved;
                          final count = (room ~/ (floatingRowHeight + Grid.xs))
                              .clamp(0, destinations.length);
                          if (slots != count) {
                            slots = count;
                            strip = ExtensionDestinationStrip(
                              destinations: destinations.take(count).toList(),
                              axis: Axis.vertical,
                              size: floatingRowHeight,
                              floating: true,
                              canOpen: mayCover,
                            );
                          }
                          return SliverFillRemaining(
                            hasScrollBody: false,
                            child: Column(
                              children: [
                                strip!,
                                const Spacer(),
                                navigation!,
                                const SizedBox(height: Grid.xxs),
                                create!,
                              ],
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _RailInsets extends StatelessWidget {
  const _RailInsets({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final safe = MediaQuery.viewPaddingOf(context);
    return Padding(
      padding: EdgeInsets.only(
        top:
            safe.top +
            (buzzNavigationRowHeight - androidNavigationActionSize) / 2,
        right: safe.right,
        bottom:
            math.max(safe.bottom, MediaQuery.viewInsetsOf(context).bottom) +
            Grid.xs,
      ),
      child: child,
    );
  }
}
