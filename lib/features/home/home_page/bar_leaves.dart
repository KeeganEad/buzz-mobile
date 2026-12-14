part of '../home_page.dart';

/// Builds [builder] with whether Home's native controls may show: Home is the
/// current route and nothing is covering it.
///
/// Only this leaf depends on Home's route, so a route or sheet opening above
/// Home rebuilds these controls and not the channel inventory.
class _NativeControlsGate extends HookWidget {
  const _NativeControlsGate({required this.builder});

  final Widget Function(BuildContext context, bool nativeControlsVisible)
  builder;

  @override
  Widget build(BuildContext context) {
    return builder(context, useNativeRouteControlsVisible(context));
  }
}

/// Keeps a bar the keyboard covers out of screen reader and keyboard focus
/// traversal. Only this leaf rebuilds as the keyboard moves.
class _HiddenUnderKeyboard extends StatelessWidget {
  const _HiddenUnderKeyboard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final covered = MediaQuery.viewInsetsOf(context).bottom > 0;
    return ExcludeSemantics(
      excluding: covered,
      child: ExcludeFocus(excluding: covered, child: child),
    );
  }
}

/// A tab that keeps its conversation while another tab is shown. Hidden, it
/// pauses and owns no toolbar controls or Back. Its pane holds the keyboard
/// insets, so what happens in the shown tab costs it nothing.
class _HiddenTab extends StatelessWidget {
  const _HiddenTab({required this.hidden, required this.child});

  final bool hidden;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final pane = DuoToolbarScope.maybeOf(context);
    final shown = CoveredRouteKeyboardInsets(isCovered: hidden, child: child);
    return TickerMode(
      enabled: !hidden,
      child: PauseWhenCovered(
        enabled: true,
        // Hidden, it holds the keyboard insets it last had.
        child: pane == null
            ? shown
            : DuoToolbarScope(
                strip: pane.strip,
                active: pane.active && !hidden,
                showsAdjacentConversation: pane.showsAdjacentConversation,
                besideConversation: pane.besideConversation,
                contentInsets: pane.contentInsets,
                leadingSlots: pane.leadingSlots,
                child: shown,
              ),
      ),
    );
  }
}

/// The fade under the tab bar. Like Messages' chat, which covers it, a phone
/// Activity chat shows without it, though it shares the bar's stack.
class _TabBarFade extends StatelessWidget {
  const _TabBarFade({
    required this.width,
    required this.hidden,
    required this.tint,
  });

  /// The list pane's width beside a tablet's chat, or null for full width.
  final double? width;
  final bool hidden;
  final Color tint;

  @override
  Widget build(BuildContext context) => Positioned(
    left: 0,
    right: width == null ? 0 : null,
    width: width,
    bottom: 0,
    child: hidden
        ? const SizedBox.shrink()
        : IgnorePointer(
            child: MobileTabFooterBackdrop(
              height: mobileTabFooterBackdropHeight(context),
              tint: tint,
            ),
          ),
  );
}

Widget _newMessageButton(
  List<({String label, String symbol, VoidCallback? onPressed})>
  creationActions,
  bool Function() mayCover,
) => defaultTargetPlatform == TargetPlatform.iOS
    ? IosMessageCreateButton(
        key: const ValueKey('home-bottom-new'),
        actions: creationActions,
        icon: 'compose',
        dividerBefore: const {3},
        accessibilityLabel: 'New message',
        width: mobileTabBarHeight,
        height: mobileTabBarHeight,
        plain: false,
      )
    : AndroidExpandingMenuButton(
        key: const ValueKey('home-bottom-new'),
        label: 'New message',
        actions: creationActions,
        mayOpen: mayCover,
        dividerBefore: const {3},
        width: mobileTabBarHeight,
        height: mobileTabBarHeight,
        trigger: const Icon(BuzzIcons.edit),
        blurBackground: true,
        floating: true,
      );
Widget _activityButton(
  BuildContext context,
  bool hasUnreadInbox,
  bool reducedMotion,
  VoidCallback openInbox,
) => NavigationIconButton(
  icon: IosGlassNavigationIcon.bell,
  materialIcon: BuzzIcons.bell,
  semanticLabel: hasUnreadInbox ? 'Activity, unread items' : 'Activity',
  onPressed: openInbox,
  overlay: ExcludeSemantics(
    child: Center(
      child: AnimatedOpacity(
        opacity: hasUnreadInbox ? 1 : 0,
        duration: reducedMotion
            ? Duration.zero
            : const Duration(milliseconds: 150),
        curve: Curves.easeOut,
        child: SizedBox.square(
          key: const Key('home-inbox-badge'),
          dimension: 24,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                top: 0,
                right: 2,
                child: Container(
                  key: const Key('home-inbox-dot'),
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: context.colors.primary,
                    border: Border.all(
                      color: defaultTargetPlatform == TargetPlatform.android
                          ? context.buzz.surfaceApp
                          : context.controlSurface,
                      width: 2,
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
);
