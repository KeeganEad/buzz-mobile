part of '../profile_sheet_layout.dart';

class _ProfileNavigationHeader extends StatelessWidget {
  const _ProfileNavigationHeader({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final native = NativeProfileSheet.maybeOf(context);
    final compact = context
        .dependOnInheritedWidgetOfExactType<_CompactProfileScope>();
    final expanded = native?.expanded ?? ((compact?.visibility ?? 0) <= 0);
    return Stack(
      children: [
        if (expanded)
          const Positioned.fill(
            child: IgnorePointer(
              child: NavigationBackdrop(
                prefersSoftTopEdge: true,
                child: SizedBox.expand(),
              ),
            ),
          ),
        SafeArea(top: false, bottom: false, child: child),
      ],
    );
  }
}
