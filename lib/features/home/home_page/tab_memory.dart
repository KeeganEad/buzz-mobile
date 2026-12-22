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

ValueChanged<MobileTab> _tabSelectionHandler({
  required MobileTab currentTab,
  required bool chatShown,
  required bool activityChatShown,
  required bool searchSelected,
  required bool wide,
  required ValueNotifier<bool> openedOnHome,
  required ConversationPaneController conversations,
  required ConversationPaneController activityConversations,
  required ConversationPaneController searchConversations,
  required Map<MobileTab, ValueNotifier<int>> reselections,
  required bool Function(_Intent) mayDisturb,
  required bool Function(MobileTab) switchByGesture,
}) {
  bool closeFromTab(ConversationPaneController pane, MobileTab tab) {
    if (!pane.popCompactConversation()) return false;
    // Switching to a different tab already provides the selection click.
    if (tab == currentTab && defaultTargetPlatform == TargetPlatform.android) {
      unawaited(HapticFeedback.selectionClick());
    }
    return true;
  }

  // A tap on a tab: the tab bar, the rail, the native tab bar, the keyboard
  // shortcut and the community menu's Agents. Tapping the tab under an open
  // phone chat returns to that tab's root, as does leaving a chat opened
  // from Home; that closes the chat, so any work in it keeps it.
  void trySelectTab(MobileTab tab) {
    if (chatShown && (tab == currentTab || openedOnHome.value)) {
      if (!mayDisturb(_Show(conversations, null)) ||
          !closeFromTab(conversations, tab)) {
        return;
      }
    } else if (activityChatShown && tab == MobileTab.activity) {
      if (mayDisturb(_Show(activityConversations, null))) {
        closeFromTab(activityConversations, tab);
      }
      return;
    } else if (searchSelected &&
        tab == MobileTab.search &&
        searchConversations.selectedId != null) {
      if (wide) {
        if (!mayDisturb(_Show(searchConversations, null))) return;
        searchConversations.clear();
        reselections[tab]!.value++;
      } else {
        closeFromTab(searchConversations, tab);
      }
    } else if (tab == currentTab) {
      reselections[tab]!.value++;
      return;
    }
    switchByGesture(tab);
  }

  return trySelectTab;
}
