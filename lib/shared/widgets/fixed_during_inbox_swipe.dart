import 'package:flutter/widgets.dart';

import 'inbox_page_offset.dart';

class FixedDuringInboxSwipe extends StatelessWidget {
  const FixedDuringInboxSwipe({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final page = context.dependOnInheritedWidgetOfExactType<InboxPageOffset>();
    if (page == null) return child;
    return AnimatedBuilder(
      animation: page.progress,
      child: child,
      builder: (context, child) {
        final dx =
            (page.progress.value - page.index) *
            (Directionality.of(context) == TextDirection.ltr ? 1 : -1);
        return Transform.translate(
          offset: Offset(dx * page.distance, 0),
          child: child,
        );
      },
    );
  }
}
