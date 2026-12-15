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

/// The selected tab, starting on the one chosen last time the app ran, or
/// [fallback] when none was saved or the saved tab no longer exists. It is
/// saved as the app leaves the foreground, the step before the OS can end it,
/// rather than on every tap.
ValueNotifier<MobileTab> _useSelectedTab(WidgetRef ref, MobileTab fallback) {
  final prefs = ref.read(savedPrefsProvider);
  final saved = useMemoized(
    () => MobileTab.values.asNameMap()[prefs.getString(savedTabKey)],
  );
  final selected = useState(saved ?? fallback);
  useEffect(() {
    // Preferences update in memory at once, so a failed disk write only
    // means the next launch may open another tab.
    void save() {
      final tab = selected.value.name;
      if (prefs.getString(savedTabKey) == tab) return;
      unawaited(
        prefs.setString(savedTabKey, tab).catchError((Object _) => false),
      );
    }

    final lifecycle = AppLifecycleListener(onInactive: save, onHide: save);
    return lifecycle.dispose;
  }, [selected]);
  return selected;
}
