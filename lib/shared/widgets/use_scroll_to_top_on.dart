import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

/// Scrolls [controller] back to its top each time [signal] fires, as a tap
/// on the tab already selected does.
void useScrollToTopOn(
  ValueListenable<int>? signal,
  ScrollController controller,
) {
  final context = useContext();
  final reducedMotion = MediaQuery.disableAnimationsOf(context);
  useEffect(() {
    if (signal == null) return null;
    void scrollToTop() {
      if (!controller.hasClients) return;
      final position = controller.position;
      if (position.pixels <= position.minScrollExtent + 0.5) return;
      if (reducedMotion) {
        controller.jumpTo(position.minScrollExtent);
        return;
      }
      unawaited(
        controller.animateTo(
          position.minScrollExtent,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
        ),
      );
    }

    signal.addListener(scrollToTop);
    return () => signal.removeListener(scrollToTop);
  }, [signal, controller, reducedMotion]);
}
