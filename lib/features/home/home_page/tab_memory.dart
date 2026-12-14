part of '../home_page.dart';

/// The tabs visited so far, which stay open, paused while hidden, so each
/// keeps its place; and each tab's re-tap signal, which scrolls its page back
/// to the top when a tap on the tab already showing has nothing to close.
({Set<MobileTab> visited, Map<MobileTab, ValueNotifier<int>> reselections})
_useTabMemory(MobileTab current) {
  final visited = useRef(<MobileTab>{}).value..add(current);
  final reselections = useMemoized(
    () => {for (final tab in MobileTab.values) tab: ValueNotifier(0)},
  );
  useEffect(
    () => () {
      for (final signal in reselections.values) {
        signal.dispose();
      }
    },
    [reselections],
  );
  return (visited: visited, reselections: reselections);
}
