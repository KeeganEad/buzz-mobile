part of '../search_page.dart';

/// Tells the search notifier whether People is on screen
/// ([SearchNotifier.setPeopleShown]), so a failed people search is sent again
/// only while its rows would be seen. People is on screen while all of these
/// hold:
///
/// - [listed]: the active filter lists People;
/// - the Search route is the current one: no route covers it and it is not
///   closing;
/// - tickers run here: on a compact layout a conversation opened from Search
///   covers the page inside the same route, and the pane pauses the page it
///   covers. On a wide layout the conversation opens beside Search, which
///   stays on screen;
/// - the app is in use: not inactive, hidden or paused.
///
/// It reports false when the page goes away.
///
/// [child] is the caller's instance, so what rebuilds this widget does not
/// rebuild the page below it.
class _PeopleOnScreen extends HookConsumerWidget {
  const _PeopleOnScreen({required this.listed, required this.child});

  final bool listed;
  final Widget child;

  static bool _inUse(AppLifecycleState? state) =>
      state == null || state == AppLifecycleState.resumed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final route = ModalRoute.of(context);
    // A route is told when another covers or uncovers it, which rebuilds
    // this. It is not told when it is popped itself: its transition starting
    // back is the sign of that.
    final current = useListenableSelector(
      route?.animation,
      () => route?.isCurrent ?? true,
    );
    final visible = listed && current && TickerMode.valuesOf(context).enabled;
    // Reported as the app's state changes, not from a build: frames stop
    // once the app is hidden, so a rebuild could wait until it is back.
    final inUse = useRef(_inUse(WidgetsBinding.instance.lifecycleState));
    useOnAppLifecycleStateChange((_, state) {
      inUse.value = _inUse(state);
      ref.read(searchProvider.notifier).setPeopleShown(visible && inUse.value);
    });
    useEffect(() {
      // Kept for the disposer: `ref` cannot be read once the page unmounts.
      final search = ref.read(searchProvider.notifier);
      search.setPeopleShown(visible && inUse.value);
      return visible ? () => search.setPeopleShown(false) : null;
    }, [visible]);
    return child;
  }
}
