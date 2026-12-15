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

/// The last tab chosen, which a cold launch reopens.
const _savedTabKey = 'buzz-home-tab.v1';

/// The selected tab, starting on the one chosen last time the app ran, or
/// [fallback] when none was saved or the saved tab no longer exists.
ValueNotifier<MobileTab> _useSelectedTab(WidgetRef ref, MobileTab fallback) {
  final saved = useMemoized(
    () => MobileTab.values
        .asNameMap()[ref.read(savedPrefsProvider).getString(_savedTabKey)],
  );
  return useState(saved ?? fallback);
}

/// Remembers [tab] for the next launch. Preferences update in memory at
/// once, so a failed disk write only means the next launch may open another
/// tab.
void _saveSelectedTab(WidgetRef ref, MobileTab tab) => unawaited(
  ref
      .read(savedPrefsProvider)
      .setString(_savedTabKey, tab.name)
      .catchError((Object _) => false),
);
