import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../widgets/frosted_app_bar.dart';
import '../widgets/frosted_scaffold.dart';
import 'extension_registry.dart';
import 'extension_visibility.dart';

/// The page an extension destination opens: the app's header and back
/// navigation around the extension's own content. It closes when the user
/// hides the destination, leaving the page it opened over, normally Home.
class ExtensionDestinationPage extends HookConsumerWidget {
  const ExtensionDestinationPage({required this.destination, super.key});

  final HostedExtensionDestination destination;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shown = ref.watch(
      extensionDestinationShownProvider.select(
        (shown) => shown[destination.semanticsIdentifier] ?? true,
      ),
    );
    useEffect(() {
      if (shown) return null;
      // After this frame, since a navigator can't change while it builds.
      // The route is looked up only now: reading it in build would rebuild
      // the extension's page whenever a route is pushed over or popped off.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        final route = ModalRoute.of(context);
        final navigator = route?.navigator;
        if (route == null || !route.isActive || navigator == null) return;
        // A covered page hears of the change once uncovered, so it is
        // normally on top by now; otherwise remove it where it is.
        route.isCurrent ? navigator.pop() : navigator.removeRoute(route);
      });
      return null;
    }, [shown]);
    // The same widget each time, so the extension's builder doesn't run
    // again when only this page rebuilds, as its route does on a push or pop
    // over it.
    final content = useMemoized(
      () => Builder(builder: destination.destination.builder),
      [destination],
    );
    final label = destination.destination.label;
    return FrostedScaffold(
      appBar: FrostedAppBar(nativeTitle: label, title: Text(label)),
      body: Padding(
        padding: EdgeInsets.only(top: frostedAppBarHeight(context)),
        // The padding above already clears the status bar, so a scroll view
        // in the extension's page must not add it again.
        child: MediaQuery.removePadding(
          context: context,
          removeTop: true,
          child: content,
        ),
      ),
    );
  }
}
