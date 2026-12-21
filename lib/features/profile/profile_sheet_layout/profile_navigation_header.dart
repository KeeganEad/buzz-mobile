part of '../profile_sheet_layout.dart';

class _ProfileNavigationHeader extends StatelessWidget {
  const _ProfileNavigationHeader({required this.scroll, required this.child});

  final ScrollController? scroll;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final native = NativeProfileSheet.maybeOf(context);
    final compact = context
        .dependOnInheritedWidgetOfExactType<_CompactProfileScope>();
    final expanded = native?.expanded ?? ((compact?.visibility ?? 0) <= 0);
    const backdrop = NavigationBackdrop(
      prefersSoftTopEdge: true,
      child: SizedBox.expand(),
    );
    final controller = scroll;
    return Stack(
      children: [
        if (expanded)
          Positioned.fill(
            child: IgnorePointer(
              // The portrait shares the header at rest. Cover it only as
              // the profile scrolls underneath the fixed controls.
              child: controller == null
                  ? backdrop
                  : AnimatedBuilder(
                      animation: controller,
                      child: backdrop,
                      builder: (context, child) => Opacity(
                        opacity: controller.hasClients
                            ? (controller.offset / _navigationHeight).clamp(
                                0.0,
                                1.0,
                              )
                            : 0,
                        child: child,
                      ),
                    ),
            ),
          ),
        SafeArea(top: false, bottom: false, child: child),
      ],
    );
  }
}
