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

/// Builds Home's tab bar, offstage on iOS while a route covers Home.
///
/// Only iOS hides its native controls under a covering route; Android's New
/// menu opens from this bar. Offstage, the native views leave the screen but
/// stay alive: re-creating them all as the route pops can empty iOS's
/// accessibility tree.
class _NativeControlsOffstage extends HookWidget {
  const _NativeControlsOffstage({required this.builder});

  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) {
    final visible = useNativeRouteControlsVisible(context);
    return Offstage(
      offstage: defaultTargetPlatform == TargetPlatform.iOS && !visible,
      child: builder(context),
    );
  }
}

/// Keep the native menu anchor fixed while the tabs behind it recede.
class _BottomTabRow extends HookWidget {
  const _BottomTabRow({
    required this.tabs,
    required this.extensions,
    required this.newButton,
  });

  final Widget tabs;
  final Widget extensions;
  final Widget Function(ValueChanged<bool>) newButton;

  @override
  Widget build(BuildContext context) {
    final menuOpen = useState(false);
    final hidden = menuOpen.value;
    final reduced = reduceMotionOf(context);
    final duration = reduced
        ? Duration.zero
        : const Duration(milliseconds: 200);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Flexible(
          child: ExcludeFocus(
            excluding: hidden,
            child: IgnorePointer(
              ignoring: hidden,
              child: AnimatedOpacity(
                opacity: hidden ? 0 : 1,
                duration: duration,
                curve: Curves.easeOut,
                child: AnimatedScale(
                  scale: hidden && !reduced ? 0.9 : 1,
                  duration: duration,
                  curve: Curves.easeOutCubic,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(child: tabs),
                      extensions,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: Grid.xs),
        newButton((visible) => menuOpen.value = visible),
      ],
    );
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
              opacities: defaultTargetPlatform == TargetPlatform.iOS
                  ? const [0, 0.01, 0.04, 0.10, 0.25, 1]
                  : const [0, 0.03, 0.12, 0.34, 0.7, 1],
            ),
          ),
  );
}
